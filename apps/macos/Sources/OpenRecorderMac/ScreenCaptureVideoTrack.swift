@preconcurrency import AVFoundation
@preconcurrency import ScreenCaptureKit
import Foundation

/// A recovery track for early SCRecordingOutput finalization. All writer
/// state is confined to sampleQueue, including the stop barrier.
final class ScreenCaptureVideoTrack: NSObject, SCStreamOutput, @unchecked Sendable {
    let sampleQueue = DispatchQueue(label: "dev.openrecorder.native-video-track")
    private let url: URL
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private let firstFrame = CaptureSignal<Date>()
    private let finished = CaptureSignal<Void>()
    private var hasFrame = false
    private var closed = false
    private var failure: Error?

    init(url: URL) { self.url = url; super.init() }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard outputType == .screen,
              buffer.isValid, CMSampleBufferDataIsReady(buffer),
              let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: status) == .complete else { return }
        append(buffer, clock: stream.synchronizationClock ?? CMClockGetHostTimeClock())
    }

    // Called on sampleQueue, including by synthetic capture tests.
    func append(_ buffer: CMSampleBuffer, clock: CMClock = CMClockGetHostTimeClock()) {
        guard !closed, failure == nil else { return }
        do {
            let timestamp = buffer.presentationTimeStamp
            guard timestamp.isNumeric, let format = CMSampleBufferGetFormatDescription(buffer) else { return }
            if writer == nil {
                let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
                let dimensions = CMVideoFormatDescriptionGetDimensions(format)
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                    AVVideoCodecKey: AVVideoCodecType.h264,
                    AVVideoWidthKey: max(2, Int(dimensions.width)),
                    AVVideoHeightKey: max(2, Int(dimensions.height))
                ], sourceFormatHint: format)
                input.expectsMediaDataInRealTime = true
                guard writer.canAdd(input) else { throw NSError(domain: "OpenRecorderVideo", code: 1) }
                writer.add(input)
                guard writer.startWriting() else { throw writer.error ?? NSError(domain: "OpenRecorderVideo", code: 2) }
                writer.startSession(atSourceTime: timestamp)
                self.writer = writer; self.input = input
            }
            guard input?.isReadyForMoreMediaData == true else { return }
            guard input?.append(buffer) == true else { throw writer?.error ?? NSError(domain: "OpenRecorderVideo", code: 3) }
            if !hasFrame {
                hasFrame = true
                firstFrame.resolve(.success(CaptureMediaClock.date(for: timestamp, clock: clock) ?? Date()))
            }
        } catch {
            failure = error
            firstFrame.resolve(.failure(error))
        }
    }

    func waitForFirstFrame() async throws -> Date {
        try await firstFrame.wait(timeout: .seconds(3), failure: NativeScreenRecorderError.noVideo)
    }

    func finish() async throws {
        sampleQueue.async {
            guard !self.closed else { return }
            self.closed = true
            guard let writer = self.writer, writer.status == .writing, self.hasFrame else {
                let error = self.failure ?? self.writer?.error ?? NativeScreenRecorderError.noVideo
                if self.writer?.status == .writing { self.writer?.cancelWriting() }
                self.firstFrame.resolve(.failure(error))
                self.finished.resolve(.failure(error))
                return
            }
            self.input?.markAsFinished()
            writer.finishWriting {
                self.sampleQueue.async {
                    if let failure = self.failure ?? self.writer?.error {
                        self.finished.resolve(.failure(failure))
                    } else if self.writer?.status == .completed {
                        self.finished.resolve(.success(()))
                    } else {
                        self.finished.resolve(.failure(NativeScreenRecorderError.noVideo))
                    }
                }
            }
        }
        try await finished.wait(timeout: .seconds(30), failure: NativeScreenRecorderError.finishTimedOut)
    }
}
