@preconcurrency import AVFoundation
import Foundation

extension NativeScreenRecorder {
    private struct AudioSource {
        let source: ScreenCaptureAudioTrack.Result
        let start: Double
        let end: Double

        init?(_ source: ScreenCaptureAudioTrack.Result, relativeTo origin: Date) async {
            guard let range = await NativeScreenRecorder.range(.audio, in: AVURLAsset(url: source.url)),
                  await ScreenCaptureAudioMuxer.hasAudioSamples(at: source.url, through: range.end) else { return nil }
            let offset = source.startedAt.timeIntervalSince(origin)
            self.source = source
            start = max(0, range.start.seconds + offset)
            end = range.end.seconds + offset
            guard end > start else { return nil }
        }
    }

    private static func range(_ type: AVMediaType, in asset: AVURLAsset) async -> CMTimeRange? {
        guard let track = try? await asset.loadTracks(withMediaType: type).first,
              let range = try? await track.load(.timeRange),
              range.end.isNumeric, range.duration.isNumeric, range.duration > .zero else { return nil }
        return range
    }

    private static func videoEnd(in asset: AVURLAsset) async -> Double? {
        guard (try? await asset.load(.isPlayable)) == true else { return nil }
        return await range(.video, in: asset)?.end.seconds
    }

    /// Choose picture and audio independently. A complete audio stream may
    /// outlast both video tracks, or the native file may contain no audio at all.
    @discardableResult
    static func finalizeVideo(
        at url: URL, backup: URL?, sources: [ScreenCaptureAudioTrack.Result],
        needsSystemAudio: Bool, startedAt: Date,
        needsMicrophone: Bool = false, interrupted: Bool = false
    ) async throws -> [String] {
        let native = AVURLAsset(url: url)
        let nativeEnd = await videoEnd(in: native)
        var picture = url
        var videoEnd = nativeEnd
        if let backup, let end = await Self.videoEnd(in: AVURLAsset(url: backup)),
           nativeEnd.map({ end > $0 + (interrupted ? 0 : 0.5) }) ?? true {
            picture = backup
            videoEnd = end
        }
        guard let videoEnd else { throw NativeScreenRecorderError.noVideo }

        var warnings: [String] = []
        if interrupted {
            warnings.append("Screen capture was interrupted. Check the end of the saved video.")
        }
        var audio: [AudioSource] = []
        for source in sources {
            guard source.outputType == .microphone ? needsMicrophone : needsSystemAudio else { continue }
            if let track = await AudioSource(source, relativeTo: startedAt) { audio.append(track) }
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
