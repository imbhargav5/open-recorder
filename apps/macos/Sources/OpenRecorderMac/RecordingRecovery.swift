@preconcurrency import AVFoundation
import Foundation

extension NativeScreenRecorder {
    private struct AudioSource {
        let source: ScreenCaptureAudioTrack.Result
        let start: Double
        let end: Double

        init?(_ source: ScreenCaptureAudioTrack.Result, relativeTo origin: Date) async {
            let asset = AVURLAsset(url: source.url)
            guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
                  let range = await NativeScreenRecorder.validRange(of: track),
                  await ScreenCaptureAudioMuxer.hasAudioSamples(at: source.url, through: range.end) else { return nil }
            let offset = source.startedAt.timeIntervalSince(origin)
            self.source = source
            start = max(0, range.start.seconds + offset)
            end = range.end.seconds + offset
            guard end > start else { return nil }
        }
    }

    nonisolated private static func validRange(of track: AVAssetTrack) async -> CMTimeRange? {
        guard let range = try? await track.load(.timeRange),
              range.end.isNumeric, range.duration.isNumeric, range.duration > .zero else { return nil }
        return range
    }

    @concurrent
    private static func videoEnd(at url: URL, after minimum: Double = 0, verifyFrame: Bool) async -> Double? {
        let asset = AVURLAsset(url: url)
        guard (try? await asset.load(.isPlayable)) == true,
              let track = try? await asset.loadTracks(withMediaType: .video).first,
              let range = await validRange(of: track), range.end.seconds > minimum else { return nil }

        // An intact MP4 header can advertise frames beyond EOF.
        if let sample = track.makeSampleCursorAtLastSampleInDecodeOrder()?.currentSampleStorageRange,
           sample.offset >= 0, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            guard sample.length > 0, sample.length <= Int64(size) - sample.offset else { return nil }
            if !verifyFrame { return range.end.seconds }
        }

        // A full-length file can still contain unreadable samples.
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 64, height: 64)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.08, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = .zero
        let last = range.end - CMTime(value: 1, timescale: range.end.timescale)
        guard (try? await generator.image(at: last)) != nil else { return nil }
        return range.end.seconds
    }

    /// Choose picture and audio independently. A complete audio stream may
    /// outlast both video tracks, or the native file may contain no audio at all.
    @discardableResult
    static func finalizeVideo(
        at url: URL, backup: URL?, sources: [ScreenCaptureAudioTrack.Result],
        needsSystemAudio: Bool, startedAt: Date,
        needsMicrophone: Bool = false, interrupted: Bool = false
    ) async throws -> [String] {
        // A clean callback does not prove that the encoded frames are intact.
        // Check the picture before discarding a backup, in parallel with sound.
        async let checkedPrimary = Self.videoEnd(at: url, verifyFrame: interrupted || backup != nil)
        var audio: [AudioSource] = []
        for source in sources {
            guard source.outputType == .microphone ? needsMicrophone : needsSystemAudio else { continue }
            if let track = await AudioSource(source, relativeTo: startedAt) { audio.append(track) }
        }

        let nativeEnd = await checkedPrimary
        var picture = url
        var videoEnd = nativeEnd
        let minimum = nativeEnd.map { $0 + (interrupted ? 0 : 0.5) } ?? 0
        if let backup, let end = await Self.videoEnd(at: backup, after: minimum, verifyFrame: true) {
            picture = backup
            videoEnd = end
        }
        guard let videoEnd else { throw NativeScreenRecorderError.noVideo }

        var warnings: [String] = []
        if interrupted {
            warnings.append("Screen capture was interrupted. Check the end of the saved video.")
        }
        let missingMic = needsMicrophone && !audio.contains { $0.source.outputType == .microphone }
        let missingSystem = needsSystemAudio && !audio.contains { $0.source.outputType == .audio }
        // A native recording mixes its inputs. Never add that mix to an
        // independent track or the same input will be heard twice.
        if needsSystemAudio || needsMicrophone,
           let mix = await AudioSource(.init(url: url, startedAt: startedAt), relativeTo: startedAt) {
            let separateEnd = audio.map(\.end).max() ?? 0
            let separateStart = audio.map(\.start).min() ?? 0
            // Prefer the unmodified system recording when it covers the same
            // interval. AAC encoder padding can add a packet to the backup.
            let coversBackup = mix.end + 0.04 >= separateEnd && mix.start <= separateStart + 0.04
            let coversPicture = mix.start <= 0.04 && mix.end + 0.04 >= videoEnd
            if missingMic || missingSystem {
                if audio.isEmpty || coversBackup { audio = [mix] }
                if needsMicrophone {
                    warnings.append("A separate audio source failed. Check the sound in the saved recording.")
                }
            } else if !needsMicrophone && (coversBackup || (coversPicture && separateStart > 0.15)) {
                audio = [mix]
            }
            if audio.first?.source.url != url && (mix.end > separateEnd + 0.15 || mix.start + 0.15 < separateStart) {
                warnings.append("The original recording has additional audio. It has been kept for recovery.")
            }
        } else if missingMic || missingSystem {
            let name = missingMic && missingSystem ? "Microphone and system audio" :
                (missingMic ? "Microphone audio" : "System audio")
            warnings.append("\(name) could not be recovered.")
        }

        // Allow small differences in AAC packet boundaries and camera clocks.
        // Recorded digital silence has valid samples and counts as coverage.
        if audio.contains(where: { $0.end + 0.15 < videoEnd }) {
            warnings.append("Audio ended before the video. The end of this recording may be silent.")
        }
        if audio.contains(where: { $0.start > 0.5 }) {
            warnings.append("Audio started late. Check the beginning of this recording.")
        }
        let merged = url.deletingLastPathComponent().appendingPathComponent(".audio-mux-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: merged) }
        let unchanged = audio.count == 1 && audio[0].source.url == picture && audio[0].end <= videoEnd + 0.04
        if !audio.isEmpty, !unchanged {
            do {
                try await ScreenCaptureAudioMuxer.export(
                    videoURL: picture, sources: audio.map(\.source), videoStartedAt: startedAt, to: merged
                )
                picture = merged
            } catch {
                warnings.append("Audio could not be combined. The available source files have been kept.")
            }
        }
        if picture != url {
            // Incomplete recovery must leave the original accessible, even if
            // the primary file could not be read during finalization.
            let files = FileManager.default
            if !warnings.isEmpty, files.fileExists(atPath: url.path) {
                let name = "Original capture \(UUID().uuidString).mp4"
                _ = try files.replaceItemAt(url, withItemAt: picture, backupItemName: name,
                                            options: .withoutDeletingBackupItem)
                warnings.append("The original file is next to the recording as \(name).")
            } else {
                try CaptureController.commitRecording(from: picture, to: url)
            }
        }
        if let backup { try? FileManager.default.removeItem(at: backup) }
        return warnings
    }
}
