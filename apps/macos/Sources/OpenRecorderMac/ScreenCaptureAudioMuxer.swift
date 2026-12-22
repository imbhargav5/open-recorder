@preconcurrency import AVFoundation
import Foundation

/// Preserve SCK's encoded video while replacing its combined audio with audio
/// encoded from each source's native CMSampleBuffer format and timestamps.
@MainActor
enum ScreenCaptureAudioMuxer {
    static func export(videoURL: URL, sources: [ScreenCaptureAudioTrack.Result],
                       videoStartedAt: Date, to finalURL: URL) async throws {
        let videoAsset = AVURLAsset(url: videoURL)
        guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first else {
            throw Failure.missingVideo
        }
        let videoRange = try await videoTrack.load(.timeRange)
        let audioComposition = AVMutableComposition()
        let audioAssets = sources.map { AVURLAsset(url: $0.url) }
        var passthrough = false
        for (source, asset) in zip(sources, audioAssets) {
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw Failure.missingAudio }
            var range = try await track.load(.timeRange)
            let offset = CMTime(seconds: source.startedAt.timeIntervalSince(videoStartedAt), preferredTimescale: 48_000)
            var start = range.start + offset
            if start < .zero {
                let trim = CMTimeMinimum(.zero - start, range.duration)
                range.start = range.start + trim
                range.duration = range.duration - trim
                start = .zero
            }
            guard range.duration > .zero else { continue }
            guard let target = audioComposition.addMutableTrack(withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid) else { throw Failure.missingAudio }
            try target.insertTimeRange(range, of: track, at: start)
            if sources.count == 1, let format = try await track.load(.formatDescriptions).first {
                passthrough = CMFormatDescriptionGetMediaSubType(format) == kAudioFormatMPEG4AAC
            }
        }
        guard !audioComposition.tracks.isEmpty else { throw Failure.missingAudio }

        let mixedURL = finalURL.deletingPathExtension().appendingPathExtension("m4a")
        defer { try? FileManager.default.removeItem(at: mixedURL) }
        let audioEnd = audioComposition.duration
        let duration = CMTimeMaximum(videoRange.end, audioEnd)
        let composition: AVMutableComposition
        if passthrough {
            // A single native or recovery AAC track is already ready for MP4.
            composition = audioComposition
        } else {
            try await mix(audioComposition, to: mixedURL)
            let mixedAsset = AVURLAsset(url: mixedURL)
            guard let track = try await mixedAsset.loadTracks(withMediaType: .audio).first else { throw Failure.missingAudio }
            composition = AVMutableComposition()
            guard let audio = composition.addMutableTrack(withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid) else { throw Failure.cannotExport }
            let range = try await track.load(.timeRange)
            try audio.insertTimeRange(range, of: track, at: range.start)
        }
        guard let video = composition.addMutableTrack(withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid) else { throw Failure.cannotExport }
        try video.insertTimeRange(videoRange, of: videoTrack, at: videoRange.start)
        video.preferredTransform = try await videoTrack.load(.preferredTransform)
        // A static capture can stop producing complete frames before the sound
        // ends. Hold the last frame when possible. AVFoundation cannot split
        // a reordered group of pictures in a passthrough export. In that case
        // keep the original frame timing and the complete, longer audio track.
        if duration > videoRange.end, try await !videoTrack.load(.requiresFrameReordering) {
            let interval = try await videoTrack.load(.minFrameDuration)
            if interval.isNumeric, interval > .zero {
                let last = CMTimeMinimum(interval, videoRange.duration)
                let start = videoRange.end - last
                video.scaleTimeRange(CMTimeRange(start: start, duration: last), toDuration: duration - start)
            }
        }
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw Failure.cannotExport
        }
        export.timeRange = CMTimeRange(start: .zero, duration: duration)
        try await export.export(to: finalURL, as: .mp4)

        // Never replace the source on the strength of container duration alone.
        let saved = AVURLAsset(url: finalURL)
        let tolerance = CMTime(seconds: 0.08, preferredTimescale: 48_000)
        guard try await saved.load(.isPlayable),
              let picture = try await saved.loadTracks(withMediaType: .video).first,
              let sound = try await saved.loadTracks(withMediaType: .audio).first,
              try await picture.load(.timeRange).end + tolerance >= videoRange.end,
              try await sound.load(.timeRange).end + tolerance >= audioEnd else { throw Failure.cannotExport }
        guard await hasAudioSamples(at: finalURL, through: audioEnd) else { throw Failure.cannotExport }
    }

    /// Validate the last packets, including valid digital silence, before the
    /// only copy of a recording is replaced. Read at most a short tail.
    @concurrent
    static func hasAudioSamples(at url: URL, through end: CMTime) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return false }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM
        ])
        guard reader.canAdd(output) else { return false }
        reader.add(output)
        let length = CMTimeMinimum(end, CMTime(seconds: 0.25, preferredTimescale: 48_000))
        reader.timeRange = CMTimeRange(start: end - length, duration: length)
        guard reader.startReading() else { return false }
        defer { reader.cancelReading() }
        let tolerance = CMTime(seconds: 0.08, preferredTimescale: 48_000)
        while let buffer = output.copyNextSampleBuffer() {
            if buffer.numSamples > 0, buffer.presentationTimeStamp + buffer.duration + tolerance >= end {
                return true
            }
        }
        return false
    }

    private static func mix(_ composition: AVMutableComposition, to url: URL) async throws {
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw Failure.cannotExport
        }
        let mix = AVMutableAudioMix()
        mix.inputParameters = composition.tracks.map { track in
            let parameter = AVMutableAudioMixInputParameters(track: track)
            parameter.setVolume(1, at: .zero)
            return parameter
        }
        export.audioMix = mix
        try await export.export(to: url, as: .m4a)
    }

    private enum Failure: LocalizedError {
        case missingVideo, missingAudio, cannotExport
        var errorDescription: String? {
            "Could not finalize the recording audio. The original capture and separate audio sources have been preserved."
        }
    }
}
