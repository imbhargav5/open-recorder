@preconcurrency import AVFoundation
import Foundation
import os

let facecamLog = Logger(subsystem: "dev.openrecorder.app", category: "facecam")

enum FacecamRecorderError: LocalizedError {
    case cameraUnavailable
    case cannotAddCameraInput
    case cannotAddMovieOutput
    case recordingFailed(String)

    var errorDescription: String? {
        switch self {
        case .cameraUnavailable:
            "The selected camera is not available."
        case .cannotAddCameraInput:
            "The selected camera cannot be used for recording."
        case .cannotAddMovieOutput:
            "Facecam recording output is unavailable."
        case .recordingFailed(let message):
            message
        }
    }
}

/// AVFoundation may send a terminal callback before either the start
/// callback or the user's Stop command. Keep both outcomes for that file.
final class FacecamRecording: Sendable {
    let start = CaptureSignal<Date>()
    let finish = CaptureSignal<URL?>()

    func complete(_ result: Result<URL?, Error>) {
        switch result {
        case .success:
            start.resolve(.failure(FacecamRecorderError.recordingFailed("Camera stopped before recording started.")))
        case .failure(let error):
            start.resolve(.failure(error))
        }
        finish.resolve(result)
    }
}

@MainActor
final class FacecamRecorder: NSObject, AVCaptureFileOutputRecordingDelegate {
    private var session: AVCaptureSession?
    private var movieOutput: AVCaptureMovieFileOutput?
    private var preparedCameraDeviceID: String?
    private var recording: FacecamRecording?
    private var preparationGeneration = 0

    var isRecording: Bool {
        movieOutput?.isRecording == true
    }

    var isPrepared: Bool {
        session?.isRunning == true && movieOutput != nil
    }

    var captureSession: AVCaptureSession? {
        session
    }

    func prepare(cameraDeviceID: String?) async throws {
        if preparedCameraDeviceID == cameraDeviceID,
           let session,
           session.isRunning {
            return
        }

        cleanup()
        let generation = preparationGeneration
        let (session, output) = try buildSession(cameraDeviceID: cameraDeviceID)
        facecamLog.notice("prepare(gen=\(generation)) building session for device=\(cameraDeviceID ?? "default", privacy: .public)")

        await Task.detached(priority: .userInitiated) {
            session.startRunning()
        }.value

        guard generation == preparationGeneration else {
            // A newer prepare()/cleanup() call superseded this one while we were
            // suspended on startRunning() — stop the now-orphaned session instead of
            // letting it silently overwrite (and outlive) the current one.
            facecamLog.notice("prepare(gen=\(generation)) superseded by gen=\(self.preparationGeneration); stopping orphaned session")
            session.stopRunning()
            return
        }

        self.session = session
        self.movieOutput = output
        self.preparedCameraDeviceID = cameraDeviceID
        facecamLog.notice("prepare(gen=\(generation)) completed, session running=\(session.isRunning, privacy: .public)")
    }

    func start(outputURL: URL, cameraDeviceID: String?) async throws -> Date {
        facecamLog.notice("start() requested for device=\(cameraDeviceID ?? "default", privacy: .public), isPrepared=\(self.isPrepared, privacy: .public)")
        if preparedCameraDeviceID != cameraDeviceID || session == nil || movieOutput == nil {
            try await prepare(cameraDeviceID: cameraDeviceID)
        } else if let session, !session.isRunning {
            await Task.detached(priority: .userInitiated) {
                session.startRunning()
            }.value
        }

        guard let output = movieOutput else {
            facecamLog.error("start() aborting: movieOutput is nil after prepare()")
            throw FacecamRecorderError.cannotAddMovieOutput
        }

        let timeout = FacecamRecorderError.recordingFailed("Camera did not start recording in time.")
        if let recording {
            return try await recording.start.wait(timeout: .seconds(8), failure: timeout)
        }
        try Task.checkCancellation()

        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let recording = FacecamRecording()
        self.recording = recording
        output.startRecording(to: outputURL, recordingDelegate: self)
        do {
            return try await recording.start.wait(timeout: .seconds(8), failure: timeout)
        } catch {
            if self.recording === recording { cancel() }
            throw error
        }
    }

    private func buildSession(cameraDeviceID: String?) throws -> (AVCaptureSession, AVCaptureMovieFileOutput) {
        let device = try cameraDevice(cameraDeviceID)
        let input = try AVCaptureDeviceInput(device: device)
        let session = AVCaptureSession()
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        if session.canSetSessionPreset(.high) {
            session.sessionPreset = .high
        }

        guard session.canAddInput(input) else {
            throw FacecamRecorderError.cannotAddCameraInput
        }
        session.addInput(input)

        let output = AVCaptureMovieFileOutput()
        guard session.canAddOutput(output) else {
            throw FacecamRecorderError.cannotAddMovieOutput
        }
        session.addOutput(output)

        return (session, output)
    }

    func stop() async throws -> URL? {
        guard let recording else {
            cleanup()
            return nil
        }
        if let output = movieOutput, output.isRecording {
            output.stopRecording()
        }
        // isRecording can turn false before the file has been finalized.
        do {
            let url = try await recording.finish.wait(
                timeout: .seconds(30),
                failure: FacecamRecorderError.recordingFailed("Camera did not finish saving in time.")
            )
            if self.recording === recording { cleanup() }
            return url
        } catch {
            // A cancelled observer must leave the delegate and other waiters intact.
            if !(error is CancellationError), self.recording === recording { cleanup() }
            throw error
        }
    }

    /// On a failed or missing callback, even a non-empty MOV can be an
    /// unfinished header. Only link a file with an actual decodable frame.
    static func isPlayableMovie(at url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard (try? await asset.load(.isPlayable)) == true,
              let track = try? await asset.loadTracks(withMediaType: .video).first,
              let range = try? await track.load(.timeRange),
              range.duration.isNumeric, range.duration > .zero else { return false }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 64, height: 64)
        return (try? await generator.image(at: range.start)) != nil
    }

    func cancel() {
        if movieOutput?.isRecording == true {
            movieOutput?.stopRecording()
        }
        cleanup()
    }

    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didStartRecordingTo fileURL: URL,
        from connections: [AVCaptureConnection]
    ) {
        Task { @MainActor in
            guard self.movieOutput === output else { return }
            self.recording?.start.resolve(.success(Date()))
        }
    }

    @available(macOS 15.2, *)
    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didStartRecordingTo fileURL: URL,
        startPTS: CMTime,
        from connections: [AVCaptureConnection]
    ) {
        Task { @MainActor in
            guard self.movieOutput === output else { return }
            let origin = self.session?.synchronizationClock.flatMap {
                CaptureMediaClock.date(for: startPTS, clock: $0)
            }
            self.recording?.start.resolve(.success(origin ?? Date()))
        }
    }

    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        Task { @MainActor in
            guard self.movieOutput === output else { return }
            self.finishRecording(outputFileURL: outputFileURL, error: error)
        }
    }

    private func finishRecording(outputFileURL: URL, error: Error?) {
        let isSuccess: Bool
        if let error = error as NSError? {
            let successfullyFinished = error.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool
                ?? (error.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? NSNumber)?.boolValue
                ?? false
            isSuccess = successfullyFinished
        } else {
            isSuccess = true
        }

        let result: Result<URL?, Error>
        if isSuccess {
            result = .success(outputFileURL)
        } else if let error {
            result = .failure(FacecamRecorderError.recordingFailed(error.localizedDescription))
        } else {
            result = .success(outputFileURL)
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: outputFileURL.path)[.size] as? Int64) ?? -1
        facecamLog.notice("finishRecording url=\(outputFileURL.lastPathComponent, privacy: .public) isSuccess=\(isSuccess, privacy: .public) fileSize=\(fileSize, privacy: .public) error=\(error?.localizedDescription ?? "none", privacy: .public)")

        recording?.complete(result)
        releaseSession()
    }

    private func cameraDevice(_ deviceID: String?) throws -> AVCaptureDevice {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
            mediaType: .video,
            position: .unspecified
        )
        if let deviceID,
           let device = discovery.devices.first(where: { $0.uniqueID == deviceID }) {
            return device
        }
        if let device = AVCaptureDevice.default(for: .video) ?? discovery.devices.first {
            return device
        }
        throw FacecamRecorderError.cameraUnavailable
    }

    private func cleanup() {
        recording?.complete(.failure(CancellationError()))
        recording = nil
        releaseSession()
    }

    private func releaseSession() {
        preparationGeneration += 1
        if let session, session.isRunning {
            session.stopRunning()
        }
        session = nil
        movieOutput = nil
        preparedCameraDeviceID = nil
    }
}
