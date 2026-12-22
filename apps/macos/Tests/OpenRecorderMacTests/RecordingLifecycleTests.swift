@preconcurrency import AVFoundation
@preconcurrency import ScreenCaptureKit
import XCTest
@testable import OpenRecorderMac

@MainActor
final class RecordingLifecycleTests: XCTestCase {
    func testCameraFailureBeforeStartUnblocksBothCallbacks() async throws {
        let camera = FacecamRecording()
        camera.complete(.failure(FacecamRecorderError.cameraUnavailable))
        camera.start.resolve(.success(Date()))
        do {
            _ = try await camera.start.wait(timeout: .seconds(1), failure: NativeScreenRecorderError.noVideo)
            XCTFail("A late start cannot resurrect a failed camera")
        } catch FacecamRecorderError.cameraUnavailable {}
        do {
            _ = try await camera.finish.wait(timeout: .seconds(1), failure: NativeScreenRecorderError.noVideo)
            XCTFail("A failed camera cannot report a saved URL")
        } catch FacecamRecorderError.cameraUnavailable {}
    }

    func testCameraFinishingBeforeStopRetainsTheFinalizedFile() async throws {
        let camera = FacecamRecording()
        let url = URL(fileURLWithPath: "/tmp/facecam.mov")
        let start = Date()
        camera.start.resolve(.success(start))
        camera.complete(.success(url))
        camera.complete(.failure(CancellationError()))
        let actual = try await camera.start.wait(timeout: .seconds(1), failure: NativeScreenRecorderError.noVideo)
        let saved = try await camera.finish.wait(timeout: .seconds(1), failure: NativeScreenRecorderError.noVideo)
        XCTAssertEqual(actual, start)
        XCTAssertEqual(saved, url)
    }

    func testEarlyFinishUnblocksStartAndDuplicateCallbacksAreIgnored() async throws {
        let delegate = RecordingOutputDelegate()
        let config = SCRecordingOutputConfiguration()
        config.outputURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        let output = SCRecordingOutput(configuration: config, delegate: delegate)
        delegate.recordingOutputDidFinishRecording(output)
        delegate.recordingOutputDidStartRecording(output)
        delegate.recordingOutput(output, didFailWithError: CancellationError())
        do {
            try await delegate.waitForStart()
            XCTFail("A finished stream cannot start")
        } catch NativeScreenRecorderError.noVideo {}
        try await delegate.waitForFinish()
        XCTAssertTrue(delegate.hasFinished)
    }

    func testCallbackBeforeOrDuringRegistrationCannotBeLost() async throws {
        for index in 0..<100 {
            let signal = CaptureSignal<Int>()
            DispatchQueue.global().async {
                signal.resolve(.success(index))
                signal.resolve(.failure(CancellationError()))
            }
            let value = try await signal.wait(timeout: .seconds(1), failure: NativeScreenRecorderError.noVideo)
            XCTAssertEqual(value, index)
        }
    }

    func testMissingCallbackTimesOutAndIgnoresLateSuccess() async throws {
        let signal = CaptureSignal<Void>.begin { _ in }
        do {
            try await signal.wait(timeout: .milliseconds(10), failure: NativeScreenRecorderError.finishTimedOut)
            XCTFail("Expected a timeout")
        } catch NativeScreenRecorderError.finishTimedOut {}
        signal.resolve(.success(()))
        XCTAssertFalse(signal.succeeded)
    }

    func testCancelledCallbackWaitFailsPromptly() async throws {
        let signal = CaptureSignal<Void>()
        let task = Task {
            try await signal.wait(timeout: .seconds(3), failure: NativeScreenRecorderError.finishTimedOut)
        }
        task.cancel()
        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
    }

    func testCancelledAndExpiredWaitersDoNotFinishTheWriter() async throws {
        let signal = CaptureSignal<Int>()
        let survivor = Task {
            try await signal.wait(timeout: .seconds(3), failure: NativeScreenRecorderError.noVideo)
        }
        let cancelled = Task {
            try await signal.wait(timeout: .seconds(3), failure: NativeScreenRecorderError.noVideo)
        }
        do {
            _ = try await signal.wait(timeout: .milliseconds(20), failure: NativeScreenRecorderError.finishTimedOut)
            XCTFail("Expected just this wait to time out")
        } catch NativeScreenRecorderError.finishTimedOut {}
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("Expected a cancelled wait")
        } catch is CancellationError {}
        signal.resolve(.success(7))
        let other = try await survivor.value
        let retry = try await signal.wait(timeout: .seconds(1), failure: NativeScreenRecorderError.noVideo)
        XCTAssertEqual(other, 7)
        XCTAssertEqual(retry, 7)
    }

    func testDisconnectedAreaNeverFallsBackToAnUnrelatedScreen() throws {
        var area = CaptureArea(x: 1, y: 20, width: 250, height: 250, displayID: 456)
        XCTAssertThrowsError(try NativeScreenRecorder.areaDisplayID(for: area, sourceDisplayID: 123, available: [123]))
        XCTAssertEqual(try NativeScreenRecorder.areaDisplayID(for: area, sourceDisplayID: nil, available: [123, 456]), 456)
        area.displayID = nil
        XCTAssertThrowsError(try NativeScreenRecorder.areaDisplayID(for: area, sourceDisplayID: 456, available: [123]))
        XCTAssertEqual(try NativeScreenRecorder.areaDisplayID(for: area, sourceDisplayID: nil, available: [123]), 123)
    }

    func testUnsuccessfulStagingDoesNotDeleteExistingMovie() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("existing.mp4")
        let staged = directory.appendingPathComponent(".partial.mp4")
        let old = Data("existing".utf8)
        try old.write(to: output)
        XCTAssertThrowsError(try CaptureController.commitRecording(from: staged, to: output))
        XCTAssertEqual(try Data(contentsOf: output), old)
        let new = Data("new".utf8)
        try new.write(to: staged)
        try CaptureController.commitRecording(from: staged, to: output)
        XCTAssertEqual(try Data(contentsOf: output), new)
    }

    func testRecoveryKeepsSystemAudioWhenNativeVideoEndsEarly() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try await AudioSynchronizationTests.makeMovie(in: directory)
        let url = directory.appendingPathComponent("native.mp4")
        let early = try XCTUnwrap(AVAssetExportSession(asset: source, presetName: AVAssetExportPresetPassthrough))
        early.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: 1, preferredTimescale: 600))
        try await early.export(to: url, as: .mp4)
        let backup = directory.appendingPathComponent("recovery.mp4")
        let silentVideo = AVURLAsset(url: directory.appendingPathComponent("video.mov"))
        let exporter = try XCTUnwrap(AVAssetExportSession(asset: silentVideo, presetName: AVAssetExportPresetPassthrough))
        try await exporter.export(to: backup, as: .mp4)

        let original = try Data(contentsOf: url)
        let warnings = try await NativeScreenRecorder.finalizeVideo(
            at: url, backup: backup, sources: [], needsSystemAudio: true, startedAt: Date()
        )
        XCTAssertTrue(warnings.contains { $0.contains("Audio ended") })
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let preserved = try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix("Original capture ") })
        XCTAssertEqual(try Data(contentsOf: preserved), original)
        let result = AVURLAsset(url: url)
        let duration = try await result.load(.duration)
        let audio = try await result.loadTracks(withMediaType: .audio)
        XCTAssertEqual(duration.seconds, 2, accuracy: 0.04)
        XCTAssertEqual(audio.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        // A broken backup must never invalidate a playable native movie.
        try Data("invalid".utf8).write(to: backup)
        try await NativeScreenRecorder.finalizeVideo(at: url, backup: backup, sources: [],
                                                     needsSystemAudio: true, startedAt: Date())
    }

    func testInterruptedOrMissingAudioDeliversVideoAndPreservesOriginal() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await AudioSynchronizationTests.makeMovie(in: directory)
        let video = AVURLAsset(url: directory.appendingPathComponent("video.mov"))
        for corrupt in [false, true] {
            let native = directory.appendingPathComponent("native.mp4")
            if corrupt {
                try Data("incomplete".utf8).write(to: native)
            } else {
                let short = try XCTUnwrap(AVAssetExportSession(asset: video, presetName: AVAssetExportPresetPassthrough))
                short.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: 1, preferredTimescale: 600))
                try await short.export(to: native, as: .mp4)
            }
            let original = try Data(contentsOf: native)
            let backup = directory.appendingPathComponent("backup.mp4")
            let export = try XCTUnwrap(AVAssetExportSession(asset: video, presetName: AVAssetExportPresetPassthrough))
            try await export.export(to: backup, as: .mp4)
            let warnings = try await NativeScreenRecorder.finalizeVideo(
                at: native, backup: backup, sources: [], needsSystemAudio: true, startedAt: Date(), interrupted: corrupt
            )
            XCTAssertTrue(warnings.contains { $0.contains("System audio could not be recovered") })
            XCTAssertEqual(warnings.contains { $0.contains("interrupted") }, corrupt)
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            let saved = files.filter { $0.lastPathComponent.hasPrefix("Original capture ") }
            XCTAssertTrue(try saved.contains { try Data(contentsOf: $0) == original })
            let result = AVURLAsset(url: native)
            let duration = try await result.load(.duration)
            XCTAssertEqual(duration.seconds, 2, accuracy: 0.04)
            try FileManager.default.removeItem(at: native)
        }
    }

    func testCompleteHeaderDoesNotHideMissingOrUndecodableVideo() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        _ = try await AudioSynchronizationTests.makeMovie(in: directory)
        let movie = AVURLAsset(url: directory.appendingPathComponent("video.mov"))
        let fixture = directory.appendingPathComponent("complete.mp4")
        let export = try XCTUnwrap(AVAssetExportSession(asset: movie, presetName: AVAssetExportPresetPassthrough))
        export.shouldOptimizeForNetworkUse = true
        try await export.export(to: fixture, as: .mp4)
        let tracks = try await AVURLAsset(url: fixture).loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let first = try XCTUnwrap(track.makeSampleCursorAtFirstSampleInDecodeOrder()).currentSampleStorageRange
        let last = try XCTUnwrap(track.makeSampleCursorAtLastSampleInDecodeOrder()).currentSampleStorageRange
        let complete = try Data(contentsOf: fixture)
        let payload = Int(first.offset)..<Int(last.offset + last.length)
        guard payload.lowerBound >= 0, payload.upperBound <= complete.count else {
            return XCTFail("Expected self-contained sample data")
        }
        var corrupt = complete
        corrupt.resetBytes(in: payload)
        let truncated = Data(complete.prefix(Int(last.offset)))

        // A successful finish callback and a full-length track do not prove
        // the picture is readable. Never discard the only playable copy.
        for (damage, interrupted) in [(truncated, false), (corrupt, false), (corrupt, true)] {
            let primary = directory.appendingPathComponent("primary.mp4")
            let backup = directory.appendingPathComponent("backup.mp4")
            try damage.write(to: primary)
            try complete.write(to: backup)
            let warnings = try await NativeScreenRecorder.finalizeVideo(
                at: primary, backup: backup, sources: [], needsSystemAudio: false,
                startedAt: Date(), interrupted: interrupted
            )
            XCTAssertEqual(try Data(contentsOf: primary), complete)
            XCTAssertEqual(warnings.contains { $0.contains("interrupted") }, interrupted)
            XCTAssertFalse(files.fileExists(atPath: backup.path))
            try files.removeItem(at: primary)
        }

        // Conversely, a longer backup with unreadable pictures must never
        // displace a shorter, healthy recording.
        let primary = directory.appendingPathComponent("short.mp4")
        let backup = directory.appendingPathComponent("long.mp4")
        let short = try XCTUnwrap(AVAssetExportSession(asset: movie, presetName: AVAssetExportPresetPassthrough))
        short.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: 1, preferredTimescale: 600))
        try await short.export(to: primary, as: .mp4)
        let original = try Data(contentsOf: primary)
        try corrupt.write(to: backup)
        try await NativeScreenRecorder.finalizeVideo(
            at: primary, backup: backup, sources: [], needsSystemAudio: false, startedAt: Date()
        )
        XCTAssertEqual(try Data(contentsOf: primary), original)
    }

    func testFailedRecoveryDoesNotReplaceEitherInput() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let primary = directory.appendingPathComponent("primary.mp4")
        let backup = directory.appendingPathComponent("backup.mp4")
        try Data("primary".utf8).write(to: primary)
        try Data("backup".utf8).write(to: backup)
        do {
            try await NativeScreenRecorder.finalizeVideo(
                at: primary, backup: backup, sources: [], needsSystemAudio: true, startedAt: Date(), interrupted: true
            )
            XCTFail("An unreadable pair must not be committed")
        } catch NativeScreenRecorderError.noVideo {}
        XCTAssertEqual(try Data(contentsOf: primary), Data("primary".utf8))
        XCTAssertEqual(try Data(contentsOf: backup), Data("backup".utf8))
    }

    func testVideoTrackUsesFirstFrameClockAndFinishesOnSampleQueue() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let track = ScreenCaptureVideoTrack(url: url)
        let origin = CMClockGetTime(CMClockGetHostTimeClock()) - CMTime(seconds: 1, preferredTimescale: 600)
        let expected = try XCTUnwrap(CaptureMediaClock.date(for: origin, clock: CMClockGetHostTimeClock()))
        for index in 0..<3 {
            var pixels: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &pixels), kCVReturnSuccess)
            let image = try XCTUnwrap(pixels)
            CVPixelBufferLockBaseAddress(image, [])
            memset(CVPixelBufferGetBaseAddress(image), 0, CVPixelBufferGetDataSize(image))
            CVPixelBufferUnlockBaseAddress(image, [])
            var description: CMVideoFormatDescription?
            XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image,
                                                                         formatDescriptionOut: &description), noErr)
            let interval = CMTime(value: 1, timescale: 30)
            var timing = CMSampleTimingInfo(duration: interval,
                presentationTimeStamp: origin + CMTimeMultiply(interval, multiplier: Int32(index)), decodeTimeStamp: .invalid)
            var rawBuffer: CMSampleBuffer?
            XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image,
                formatDescription: try XCTUnwrap(description), sampleTiming: &timing, sampleBufferOut: &rawBuffer), noErr)
            let buffer = try XCTUnwrap(rawBuffer)
            track.sampleQueue.sync { track.append(buffer) }
        }
        let actual = try await track.waitForFirstFrame()
        XCTAssertEqual(actual.timeIntervalSince(expected), 0, accuracy: 0.01)
        async let first: Void = track.finish()
        async let second: Void = track.finish()
        _ = try await (first, second)
        try await track.finish()
        let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
    }

    func testFinishingBeforeFirstFrameFailsWithoutWaitingForTimeout() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        let track = ScreenCaptureVideoTrack(url: url)
        do {
            try await track.finish()
            XCTFail("Empty track should fail")
        } catch NativeScreenRecorderError.noVideo {}
        do {
            _ = try await track.waitForFirstFrame()
            XCTFail("Closing an empty writer must also unblock startup")
        } catch NativeScreenRecorderError.noVideo {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testCursorSidecarKeepsTheOriginalPayloadOnDisk() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let payload = CursorTelemetryPayload(width: 720, height: 450,
            samples: [.init(x: 8, y: 20, timestamp: 67, cursorType: "arrow")],
            clicks: [.init(x: 8, y: 20, timestamp: 70, button: "left", clickCount: 1)])
        let written = await payload.save(to: url)
        XCTAssertEqual(written, url)
        XCTAssertEqual(try CursorTelemetryPayload.load(from: url), payload)
    }

    func testPreviewSizingUsesTileBoundsAndNeverUpscales() {
        XCTAssertEqual(SourcePreviews.thumbnailSize(for: CGSize(width: 3840, height: 2160), isWindow: false),
                       CGSize(width: 1040, height: 585))
        XCTAssertEqual(SourcePreviews.thumbnailSize(for: CGSize(width: 1000, height: 2000), isWindow: true),
                       CGSize(width: 175, height: 350))
        XCTAssertEqual(SourcePreviews.thumbnailSize(for: CGSize(width: 100, height: 150), isWindow: true),
                       CGSize(width: 100, height: 150))
    }
}
