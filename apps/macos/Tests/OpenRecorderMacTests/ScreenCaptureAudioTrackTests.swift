@preconcurrency import AVFoundation
@preconcurrency import ScreenCaptureKit
import XCTest
@testable import OpenRecorderMac

@MainActor
final class ScreenCaptureAudioTrackTests: XCTestCase {
    func testTemporaryBackupCleanupNeverRemovesOtherAudio() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let directory = root.appendingPathComponent("Audio Sources")
        let backup = try ScreenCaptureAudioTrack(directory: directory, name: "system", outputType: .audio, recoveryOnly: true)
        try Data().write(to: backup.audioURL)
        backup.discardTemporaryBackup()
        XCTAssertFalse(files.fileExists(atPath: directory.path))

        let shared = try ScreenCaptureAudioTrack(directory: directory, name: "system", outputType: .audio, recoveryOnly: true)
        let microphone = try ScreenCaptureAudioTrack(directory: directory, name: "microphone", outputType: .microphone)
        try Data("retained".utf8).write(to: microphone.audioURL)
        shared.discardTemporaryBackup()
        microphone.discardTemporaryBackup()
        XCTAssertEqual(try Data(contentsOf: microphone.audioURL), Data("retained".utf8))
        try files.removeItem(at: microphone.audioURL)
        let existing = try ScreenCaptureAudioTrack(directory: directory, name: "system", outputType: .audio, recoveryOnly: true)
        existing.discardTemporaryBackup()
        XCTAssertTrue(files.fileExists(atPath: directory.path))
    }

    func testSystemAudioBackupRestoresDecodedTailBeyondBothPictures() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = try ScreenCaptureAudioTrack(
            directory: directory, name: "system", outputType: .audio, recoveryOnly: true
        )
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false
        ))
        let pcm = try makeTone(format: format, frameCount: 4800)
        let start = CMClockGetTime(CMClockGetHostTimeClock()).seconds - 3
        for packet in 0..<30 {
            let buffer = try sample(pcm: pcm, start: start + Double(packet) / 10)
            recorder.sampleQueue.sync { recorder.append(buffer) }
            try await Task.sleep(for: .milliseconds(2))
        }
        await recorder.finish()
        let backupAudio = try await recorder.result()
        XCTAssertEqual(backupAudio.url.pathExtension, "m4a")
        XCTAssertFalse(FileManager.default.fileExists(atPath: recorder.reportURL.path))

        let source = try await AudioSynchronizationTests.makeMovie(in: directory)
        let url = directory.appendingPathComponent("native.mp4")
        let early = try XCTUnwrap(AVAssetExportSession(asset: source, presetName: AVAssetExportPresetPassthrough))
        early.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: 1, preferredTimescale: 600))
        try await early.export(to: url, as: .mp4)
        let backup = directory.appendingPathComponent("backup.mp4")
        let picture = AVURLAsset(url: directory.appendingPathComponent("video.mov"))
        let export = try XCTUnwrap(AVAssetExportSession(asset: picture, presetName: AVAssetExportPresetPassthrough))
        try await export.export(to: backup, as: .mp4)
        let warnings = try await NativeScreenRecorder.finalizeVideo(
            at: url, backup: backup, sources: [backupAudio], needsSystemAudio: true, startedAt: backupAudio.startedAt
        )
        XCTAssertTrue(warnings.isEmpty, warnings.description)
        try verifyRecoveredTone(at: url)
        let saved = AVURLAsset(url: url)
        let videoTracks = try await saved.loadTracks(withMediaType: .video)
        let video = try XCTUnwrap(videoTracks.first)
        let end = try await video.load(.timeRange).end.seconds
        XCTAssertGreaterThanOrEqual(end, 1.99)
        let duration = try await saved.load(.duration)
        XCTAssertEqual(duration.seconds, 3, accuracy: 0.05)

        // Simulate a file containing all three seconds of audio but just
        // the first second of picture, with no remaining independent audio.
        let combined = AVMutableComposition()
        let originalTracks = try await picture.loadTracks(withMediaType: .video)
        let audio = AVURLAsset(url: backupAudio.url)
        let audioTracks = try await audio.loadTracks(withMediaType: .audio)
        for track in [try XCTUnwrap(originalTracks.first), try XCTUnwrap(audioTracks.first)] {
            let target = try XCTUnwrap(combined.addMutableTrack(withMediaType: track.mediaType,
                                                               preferredTrackID: kCMPersistentTrackID_Invalid))
            var range = try await track.load(.timeRange)
            if track.mediaType == .video { range.duration = CMTime(seconds: 1, preferredTimescale: 600) }
            try target.insertTimeRange(range, of: track, at: .zero)
        }
        let longAudio = directory.appendingPathComponent("long-audio.mp4")
        let save = try XCTUnwrap(AVAssetExportSession(asset: combined, presetName: AVAssetExportPresetPassthrough))
        try await save.export(to: longAudio, as: .mp4)
        let second = try XCTUnwrap(AVAssetExportSession(asset: picture, presetName: AVAssetExportPresetPassthrough))
        try await second.export(to: backup, as: .mp4)
        let messages = try await NativeScreenRecorder.finalizeVideo(
            at: longAudio, backup: backup, sources: [], needsSystemAudio: true, startedAt: backupAudio.startedAt
        )
        XCTAssertTrue(messages.isEmpty, messages.description)
        try verifyRecoveredTone(at: longAudio)
    }

    private func verifyRecoveredTone(at url: URL) throws {
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4800))
        for time in [0.5, 1.5, 2.5] {
            file.framePosition = AVAudioFramePosition(rate * time)
            try file.read(into: pcm)
            XCTAssertEqual(pcm.frameLength, 4800)
            let samples = try XCTUnwrap(pcm.floatChannelData)[0]
            let signal = (0..<Int(pcm.frameLength)).reduce(0.0) { sum, index in
                sum + Double(samples[index]) * sin(Double(index) * 2 * .pi * 440 / rate)
            }
            XCTAssertGreaterThan(abs(signal) / 2400, 0.12, "Expected the 440 Hz tone at \(time)s")
        }
    }

    func testThreeMinuteIntegerMicrophoneCaptureKeepsEveryFrame() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = try ScreenCaptureAudioTrack(directory: directory, name: "three-minutes", outputType: .microphone)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44_100, channels: 2, interleaved: true))
        // Each 100 ms packet contains the same 44 cycles of the 440 Hz tone.
        let pcm = try makeTone(format: format, frameCount: 4410)
        for packet in 0..<1800 {
            let buffer = try sample(pcm: pcm, start: 100 + Double(packet) / 10)
            recorder.sampleQueue.sync { recorder.append(buffer) }
            // Feed faster than real time without making disk throughput the test.
            try await Task.sleep(for: .milliseconds(2))
        }
        await recorder.finish()
        _ = try await recorder.result()
        let file = try AVAudioFile(forReading: recorder.audioURL)
        XCTAssertEqual(file.length, 7_938_000)
        try verifyTone(file: file, frame: 0)
        try verifyTone(file: file, frame: 44_100 * 60)
        try verifyTone(file: file, frame: 44_100 * 120)
        try verifyTone(file: file, frame: file.length - 4410)
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: recorder.reportURL)) as? [String: Any])
        XCTAssertEqual(report["droppedBuffers"] as? Int, 0)
        XCTAssertEqual(report["timestampDuration"] as? Double ?? 0, 180, accuracy: 0.001)
    }

    func testNativePlanarFloatAndMonoIntegerFormats() async throws {
        for (common, rate, channels, interleaved) in [(AVAudioCommonFormat.pcmFormatFloat32, 48_000.0, AVAudioChannelCount(2), false),
                                                     (.pcmFormatInt32, 96_000.0, 1, true)] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let recorder = try ScreenCaptureAudioTrack(directory: directory, name: "native-format", outputType: .microphone)
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: common, sampleRate: rate, channels: channels, interleaved: interleaved))
            let pcm = try makeTone(format: format, frameCount: Int(rate / 10))
            let buffer = try sample(pcm: pcm, start: 100)
            recorder.sampleQueue.sync { recorder.append(buffer) }
            await recorder.finish()
            _ = try await recorder.result()
            let file = try AVAudioFile(forReading: recorder.audioURL)
            XCTAssertEqual(file.length, AVAudioFramePosition(rate / 10))
            try verifyTone(file: file, frame: 0)
        }
    }

    func testScarlettStyleTwentyFourBitSamplesRemainIntact() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = try ScreenCaptureAudioTrack(directory: directory, name: "aligned-24-bit", outputType: .microphone)
        let frames = 48_000
        var asbd = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsAlignedHigh,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2,
            mBitsPerChannel: 24, mReserved: 0)
        var rawDescription: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &rawDescription), noErr)
        let description = try XCTUnwrap(rawDescription)
        let angularFrequency = 2.0 * Double.pi * 440.0 / 48_000.0
        var bytes = [Int32](repeating: 0, count: frames * 2)
        for frame in 0..<frames {
            let waveform = sin(Double(frame) * angularFrequency)
            let sample = waveform * 0.2
            let quantized = Int32(sample * 8_388_607.0)
            bytes[frame * 2] = quantized << 8
        }
        var rawBlock: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: bytes.count * MemoryLayout<Int32>.size, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: bytes.count * MemoryLayout<Int32>.size,
            flags: 0, blockBufferOut: &rawBlock), noErr)
        let block = try XCTUnwrap(rawBlock)
        XCTAssertEqual(bytes.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                offsetIntoDestination: 0, dataLength: $0.count)
        }, noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
            presentationTimeStamp: CMTime(seconds: 100, preferredTimescale: 48_000), decodeTimeStamp: .invalid)
        var sampleSize = 8
        var rawSample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
            formatDescription: description, sampleCount: frames, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
            sampleBufferOut: &rawSample), noErr)
        let sample = try XCTUnwrap(rawSample)
        recorder.sampleQueue.sync { recorder.append(sample) }
        await recorder.finish()
        _ = try await recorder.result()
        let file = try AVAudioFile(forReading: recorder.audioURL)
        XCTAssertEqual(file.length, AVAudioFramePosition(frames))
        let decoded = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1024))
        try file.read(into: decoded)
        let channels = try XCTUnwrap(decoded.floatChannelData)
        for frame in 0..<Int(decoded.frameLength) {
            let expectedSample = sin(Double(frame) * angularFrequency) * 0.2
            let expected = Float(expectedSample)
            XCTAssertEqual(channels[0][frame], expected, accuracy: 0.0002)
            XCTAssertEqual(channels[1][frame], 0, accuracy: 0.00001)
        }
    }

    private func makeTone(format: AVAudioFormat, frameCount: Int) throws -> AVAudioPCMBuffer {
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)))
        pcm.frameLength = AVAudioFrameCount(frameCount)
        let buffers = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
        let angularFrequency = 2.0 * Double.pi * 440.0 / format.sampleRate
        for frame in 0..<frameCount {
            for channel in 0..<Int(format.channelCount) {
                let tone: Double
                if channel == 0 {
                    tone = sin(Double(frame) * angularFrequency) * 0.2
                } else {
                    tone = 0
                }
                let target = format.isInterleaved ? 0 : channel
                let index = format.isInterleaved ? frame * Int(format.channelCount) + channel : frame
                let data = try XCTUnwrap(buffers[target].mData)
                switch format.commonFormat {
                case .pcmFormatInt16: data.assumingMemoryBound(to: Int16.self)[index] = Int16(tone * 32768)
                case .pcmFormatInt32: data.assumingMemoryBound(to: Int32.self)[index] = Int32(tone * 2147483648)
                case .pcmFormatFloat32: data.assumingMemoryBound(to: Float.self)[index] = Float(tone)
                default: XCTFail("Unsupported fixture format")
                }
            }
        }
        return pcm
    }

    private func sample(pcm: AVAudioPCMBuffer, start: Double) throws -> CMSampleBuffer {
        let format = pcm.format
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(format.sampleRate)),
            presentationTimeStamp: CMTime(seconds: start, preferredTimescale: Int32(format.sampleRate)), decodeTimeStamp: .invalid)
        var buffer: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription,
            sampleCount: Int(pcm.frameLength), sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &buffer), noErr)
        let result = try XCTUnwrap(buffer)
        XCTAssertEqual(CMSampleBufferSetDataBufferFromAudioBufferList(result, blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: pcm.audioBufferList), noErr)
        XCTAssertEqual(CMSampleBufferSetDataReady(result), noErr)
        return result
    }

    private func verifyTone(file: AVAudioFile, frame: AVAudioFramePosition) throws {
        file.framePosition = frame
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1024))
        try file.read(into: buffer)
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for i in 0..<Int(buffer.frameLength) {
            let expected = Float(sin(Double(i) * 2 * .pi * 440 / file.processingFormat.sampleRate) * 0.2)
            XCTAssertEqual(channels[0][i], expected, accuracy: 0.0001)
            if file.processingFormat.channelCount == 2 { XCTAssertEqual(channels[1][i], 0, accuracy: 0.00001) }
        }
    }
}
