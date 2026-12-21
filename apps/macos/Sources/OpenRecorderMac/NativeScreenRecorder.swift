@preconcurrency import AVFoundation
import AppKit
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

enum NativeScreenRecorderError: LocalizedError {
    case missingDisplay
    case missingWindow
    case windowIdentityChanged(expected: String?, actual: String?)
    case selfCaptureUnsupported
    case unsupportedSource
    case recordingOutputUnavailable
    case noVideo
    case finishTimedOut

    var errorDescription: String? {
        switch self {
        case .missingDisplay:
            return "The selected display is no longer available. Refresh sources and pick again."
        case .missingWindow:
            return "The selected window is no longer available. Refresh sources and pick again."
        case .windowIdentityChanged(let expected, let actual):
            let expectedLabel = expected ?? "the selected window"
            let actualLabel = actual.map { " (now belongs to \($0))" } ?? ""
            return "The selected window has been replaced\(actualLabel). Refresh sources and pick \(expectedLabel) again."
        case .selfCaptureUnsupported:
            return "Open Recorder windows are excluded from recordings."
        case .unsupportedSource:
            return "Selected-area video recording requires a valid area selection."
        case .noVideo:
            return "ScreenCaptureKit did not deliver a playable screen recording."
        case .finishTimedOut:
            return "ScreenCaptureKit did not finish saving the recording in time."
        case .recordingOutputUnavailable:
            return "ScreenCaptureKit recording output is not available on this macOS version."
        }
    }
}

@MainActor
final class NativeScreenRecorder: NSObject {
    private var stream: SCStream?
    private var recordingOutput: SCRecordingOutput?
    private var recordingDelegate: RecordingOutputDelegate?
    private var fallbackVideoTrack: ScreenCaptureVideoTrack?
    private var fallbackVideoURL: URL?
    private var needsSystemAudio = false
    private var audioTracks: [ScreenCaptureAudioTrack] = []
    private var captureURL: URL?
    private var mediaStartedAt: Date?

    func start(
        source: CaptureSource,
        outputURL: URL,
        options: RecordingCaptureOptions
    ) async throws -> Date {
        let content = try await CaptureController.shareableContent(excludingDesktopWindows: false)
        try Task.checkCancellation()
        let filterAndSize = try makeFilter(for: source, from: content)

        let configuration = Self.makeStreamConfiguration(
            width: filterAndSize.width,
            height: filterAndSize.height,
            sourceRect: filterAndSize.sourceRect,
            options: options
        )

        let outputConfiguration = SCRecordingOutputConfiguration()
        outputConfiguration.outputURL = outputURL
        outputConfiguration.outputFileType = .mp4
        outputConfiguration.videoCodecType = .h264
        let recordingDelegate = RecordingOutputDelegate()
        let recordingOutput = SCRecordingOutput(configuration: outputConfiguration, delegate: recordingDelegate)
        let stream = SCStream(
            filter: filterAndSize.filter,
            configuration: configuration,
            delegate: nil
        )

        let fallbackURL = outputURL.deletingLastPathComponent().appendingPathComponent(".screen-fallback-\(UUID().uuidString).mp4")
        let fallbackVideoTrack = ScreenCaptureVideoTrack(url: fallbackURL)
        // SCRecordingOutput is not an SCStream output; this parallel writer is
        // safe and lets us recover when Apple's recorder finalizes too early.
        try stream.addStreamOutput(fallbackVideoTrack, type: .screen, sampleHandlerQueue: fallbackVideoTrack.sampleQueue)
        self.fallbackVideoTrack = fallbackVideoTrack
        self.fallbackVideoURL = fallbackURL
        try stream.addRecordingOutput(recordingOutput)

        // SCRecordingOutput combines audio internally. Preserve each SCK source
        // independently using its native format, then replace that combined audio.
        if options.includeMicrophone {
            let directory = outputURL.deletingLastPathComponent().appendingPathComponent("Audio Sources")
            for type in options.includeSystemAudio ? [SCStreamOutputType.microphone, .audio] : [.microphone] {
                let track = try ScreenCaptureAudioTrack(directory: directory,
                    name: outputURL.deletingPathExtension().lastPathComponent.trimmingCharacters(in: CharacterSet(charactersIn: ".")) + (type == .microphone ? "-microphone" : "-system"), outputType: type)
                try stream.addStreamOutput(track, type: type, sampleHandlerQueue: track.sampleQueue)
                audioTracks.append(track)
            }
        }
        captureURL = outputURL
        needsSystemAudio = options.includeSystemAudio

        self.stream = stream
        self.recordingOutput = recordingOutput
        self.recordingDelegate = recordingDelegate

        do {
            let started = CaptureSignal.begin { stream.startCapture(completionHandler: $0) }
            try await started.wait(timeout: .seconds(8), failure: NativeScreenRecorderError.noVideo)
            try await recordingDelegate.waitForStart()
            let startedAt = try await fallbackVideoTrack.waitForFirstFrame()
            mediaStartedAt = startedAt
            for track in audioTracks { try await track.waitForFirstSamples() }
            try Task.checkCancellation()
            return startedAt
        } catch {
            try? await stopCapture(stream)
            try? await fallbackVideoTrack.finish()
            try? FileManager.default.removeItem(at: fallbackURL)
            for track in audioTracks { await track.finish() }
            clearSession()
            throw error
        }
    }

    private func clearSession() {
        stream = nil
        recordingOutput = nil
        recordingDelegate = nil
        fallbackVideoTrack = nil
        fallbackVideoURL = nil
        audioTracks = []
        captureURL = nil
        mediaStartedAt = nil
        needsSystemAudio = false
    }

    static func makeStreamConfiguration(
        width: Int,
        height: Int,
        sourceRect: CGRect?,
        options: RecordingCaptureOptions
    ) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = evenVideoDimension(width)
        configuration.height = evenVideoDimension(height)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        configuration.queueDepth = 8
        // SCK's click indicator requires BGRA. Otherwise deliver the same
        // video-range 4:2:0 as the H.264 output to both encoders.
        if options.showClicks {
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
        } else {
            configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            configuration.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        }
        // Record without cursor capture here; playback and export reapply the saved cursor preference after capture.
        configuration.showsCursor = false
        // These format settings apply to system audio. ScreenCaptureKit delivers
        // microphone samples in the selected device's native format.
        configuration.capturesAudio = options.includeSystemAudio
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        configuration.excludesCurrentProcessAudio = false
        configuration.captureMicrophone = options.includeMicrophone
        configuration.microphoneCaptureDeviceID = options.includeMicrophone ? options.microphoneDeviceID : nil
        configuration.shouldBeOpaque = true
        configuration.captureDynamicRange = .SDR
        configuration.showMouseClicks = options.showClicks
        if let sourceRect {
            configuration.sourceRect = sourceRect
        }
        return configuration
    }

    private static func evenVideoDimension(_ value: Int) -> Int {
        let clamped = max(value, 2)
        return clamped.isMultiple(of: 2) ? clamped : clamped + 1
    }

    func stop() async throws {
        guard let stream, let recordingDelegate, let fallbackVideoTrack,
              let captureURL, let fallbackVideoURL, let mediaStartedAt else { return }
        defer { clearSession() }

        var stopError: Error?
        do {
            try await stopCapture(stream)
        } catch {
            // SCK may already have stopped after an interruption (-3808).
            if !Self.isAlreadyStoppedStreamError(error), !recordingDelegate.hasFinished {
                stopError = error
            }
        }

        // Each writer owns a separate serial queue. Drain them while SCK is
        // closing the MP4, even on an error path.
        async let backup: Void = fallbackVideoTrack.finish()
        await withTaskGroup(of: Void.self) { group in
            for track in audioTracks { group.addTask { await track.finish() } }
        }
        if let stopError { throw stopError }
        try await recordingDelegate.waitForFinish()

        let backupReady = (try? await backup) != nil
        var sources: [ScreenCaptureAudioTrack.Result] = []
        for track in audioTracks { sources.append(try await track.result()) }
        try await Self.finalizeVideo(
            at: captureURL, backup: backupReady ? fallbackVideoURL : nil,
            sources: sources, needsSystemAudio: needsSystemAudio, startedAt: mediaStartedAt
        )
        try? FileManager.default.removeItem(at: fallbackVideoURL)
    }

    /// Audio can outlast a prematurely finalized video track, so comparing
    /// container durations can miss a truncated recording.
    private static func videoDuration(_ url: URL) async -> Double? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let duration = try? await track.load(.timeRange).duration.seconds,
              duration.isFinite, duration > 0 else { return nil }
        return duration
    }

    static func finalizeVideo(
        at url: URL, backup: URL?, sources: [ScreenCaptureAudioTrack.Result],
        needsSystemAudio: Bool, startedAt: Date
    ) async throws {
        let nativeDuration = await videoDuration(url)
        if let backup, let backupDuration = await videoDuration(backup),
           nativeDuration.map({ backupDuration > $0 + 0.5 }) ?? true {
            // System-only audio lives in the native MP4. Mix before replacing
            // it so recovery never silently discards the only audio track.
            var audio = sources
            if audio.isEmpty, needsSystemAudio {
                audio = [.init(url: url, startedAt: startedAt)]
            }
            if !audio.isEmpty {
                try await ScreenCaptureAudioMuxer.replaceAudio(in: backup, sources: audio, videoStartedAt: startedAt)
            }
            try CaptureController.commitRecording(from: backup, to: url)
        } else {
            guard nativeDuration != nil else { throw NativeScreenRecorderError.noVideo }
            if !sources.isEmpty {
                try await ScreenCaptureAudioMuxer.replaceAudio(in: url, sources: sources, videoStartedAt: startedAt)
            }
        }
    }

    static func areaDisplayID(for area: CaptureArea, sourceDisplayID: UInt32?,
                              available: [UInt32]) throws -> UInt32 {
        guard let id = area.displayID ?? sourceDisplayID ?? available.first,
              available.contains(id) else { throw NativeScreenRecorderError.missingDisplay }
        return id
    }

    private func makeFilter(
        for source: CaptureSource,
        from content: SCShareableContent
    ) throws -> (filter: SCContentFilter, width: Int, height: Int, sourceRect: CGRect?) {
        switch source.kind {
        case .display:
            guard let displayID = source.displayID,
                  let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw NativeScreenRecorderError.missingDisplay
            }
            let excludedApplications = openRecorderApplications(in: content)
            return (
                SCContentFilter(
                    display: display,
                    excludingApplications: excludedApplications,
                    exceptingWindows: []
                ),
                max(display.width, 640),
                max(display.height, 360),
                nil
            )

        case .window:
            guard let window = resolveWindow(for: source, in: content) else {
                throw NativeScreenRecorderError.missingWindow
            }
            try verifyWindowIdentity(source: source, window: window)
            guard !isOpenRecorderApplication(window.owningApplication) else {
                throw NativeScreenRecorderError.selfCaptureUnsupported
            }
            let width = max(Int(window.frame.width), 640)
            let height = max(Int(window.frame.height), 360)
            return (
                SCContentFilter(desktopIndependentWindow: window),
                width,
                height,
                nil
            )

        case .area:
            guard let area = source.area else {
                throw NativeScreenRecorderError.unsupportedSource
            }
            let displayID = try Self.areaDisplayID(for: area, sourceDisplayID: source.displayID,
                                                   available: content.displays.map(\.displayID))
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw NativeScreenRecorderError.missingDisplay
            }
            guard area.width > 0, area.height > 0 else { throw NativeScreenRecorderError.unsupportedSource }

            let sourceRect = sourceRect(for: area, display: display)
            let excludedApplications = openRecorderApplications(in: content)
            return (
                SCContentFilter(
                    display: display,
                    excludingApplications: excludedApplications,
                    exceptingWindows: []
                ),
                max(Int(sourceRect.width.rounded()), 2),
                max(Int(sourceRect.height.rounded()), 2),
                sourceRect
            )
        }
    }

    private func openRecorderApplications(in content: SCShareableContent) -> [SCRunningApplication] {
        content.applications.filter { application in
            isOpenRecorderApplication(application)
        }
    }

    private func isOpenRecorderApplication(_ application: SCRunningApplication?) -> Bool {
        guard let application else {
            return false
        }

        return OpenRecorderCaptureExclusion.shouldExcludeApplication(
            bundleIdentifier: application.bundleIdentifier,
            applicationName: application.applicationName,
            processID: application.processID
        )
    }

    private func resolveWindow(for source: CaptureSource, in content: SCShareableContent) -> SCWindow? {
        if let windowID = source.windowID,
           let window = content.windows.first(where: { $0.windowID == windowID }) {
            if let expectedBundleID = source.ownerBundleID,
               let actualBundleID = window.owningApplication?.bundleIdentifier,
               expectedBundleID != actualBundleID {
                if let recovered = findWindowByIdentity(source: source, in: content) {
                    return recovered
                }
                return window
            }
            return window
        }

        return findWindowByIdentity(source: source, in: content)
    }

    private func findWindowByIdentity(source: CaptureSource, in content: SCShareableContent) -> SCWindow? {
        guard let bundleID = source.ownerBundleID else {
            return nil
        }
        let matches = content.windows.filter {
            $0.owningApplication?.bundleIdentifier == bundleID && $0.title == source.name
        }
        return matches.count == 1 ? matches.first : nil
    }

    private func verifyWindowIdentity(source: CaptureSource, window: SCWindow) throws {
        guard let expectedBundleID = source.ownerBundleID else {
            return
        }
        let actualBundleID = window.owningApplication?.bundleIdentifier
        guard expectedBundleID != actualBundleID else {
            return
        }
        throw NativeScreenRecorderError.windowIdentityChanged(
            expected: source.ownerName ?? source.name,
            actual: window.owningApplication?.applicationName
        )
    }

    private func sourceRect(for area: CaptureArea, display: SCDisplay) -> CGRect {
        guard let screen = NSScreen.screen(displayID: display.displayID) else {
            return CGRect(
                x: area.x,
                y: area.y,
                width: max(area.width, 1),
                height: max(area.height, 1)
            )
        }

        let frame = screen.frame
        let scaleX = CGFloat(display.width) / max(frame.width, 1)
        let scaleY = CGFloat(display.height) / max(frame.height, 1)
        let localX = CGFloat(area.x) - frame.minX
        let localBottomY = CGFloat(area.y) - frame.minY
        let width = CGFloat(area.width) * scaleX
        let height = CGFloat(area.height) * scaleY
        let topY = (frame.height - localBottomY - CGFloat(area.height)) * scaleY

        return CGRect(
            x: max(0, localX * scaleX),
            y: max(0, topY),
            width: max(width, 2),
            height: max(height, 2)
        )
    }

    private func stopCapture(_ stream: SCStream) async throws {
        let stopped = CaptureSignal.begin { stream.stopCapture(completionHandler: $0) }
        try await stopped.wait(timeout: .seconds(15), failure: NativeScreenRecorderError.finishTimedOut)
    }

    static func isAlreadyStoppedStreamError(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == "SCStreamErrorDomain" && error.code == -3808
    }
}

final class RecordingOutputDelegate: NSObject, SCRecordingOutputDelegate, @unchecked Sendable {
    private let start = CaptureSignal<Void>()
    private let finish = CaptureSignal<Void>()

    var hasFinished: Bool { finish.succeeded }

    func waitForStart() async throws {
        try await start.wait(timeout: .seconds(8), failure: NativeScreenRecorderError.noVideo)
    }

    func waitForFinish() async throws {
        try await finish.wait(timeout: .seconds(30), failure: NativeScreenRecorderError.finishTimedOut)
    }

    func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        start.resolve(.success(()))
    }

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        start.resolve(.failure(NativeScreenRecorderError.noVideo))
        finish.resolve(.success(()))
    }

    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        start.resolve(.failure(error))
        finish.resolve(.failure(error))
    }
}
