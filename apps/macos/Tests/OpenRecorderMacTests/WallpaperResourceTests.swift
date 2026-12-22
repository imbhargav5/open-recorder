import AVFoundation
import ImageIO
import XCTest
@testable import OpenRecorderMac

final class WallpaperResourceTests: XCTestCase {
    func testEveryWallpaperAndThumbnailDecodesByPersistedPresetName() throws {
        for preset in BackgroundPresets.wallpapers + BackgroundPresets.videoLoops {
            let restored = try JSONDecoder().decode(WallpaperPreset.self, from: JSONEncoder().encode(preset))
            var urls = [try XCTUnwrap(restored.thumbURL, preset.id)]
            if !preset.isVideo { urls.append(try XCTUnwrap(restored.fullURL, preset.id)) }
            for url in urls {
                try autoreleasepool {
                    let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil), preset.id)
                    let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                   kCGImageSourceThumbnailMaxPixelSize: 64] as CFDictionary
                    XCTAssertNotNil(CGImageSourceCreateThumbnailAtIndex(source, 0, options), preset.id)
                }
            }
        }
    }

    @MainActor
    func testBundledVideoLoopsRemainPlayableAtFullHD() async throws {
        for preset in BackgroundPresets.videoLoops {
            let url = try XCTUnwrap(preset.fullURL, preset.id)
            let asset = AVURLAsset(url: url)
            let playable = try await asset.load(.isPlayable)
            XCTAssertTrue(playable, preset.id)
            let generator = AVAssetImageGenerator(asset: asset)
            let frame = try await generator.image(at: .zero).image
            XCTAssertEqual(frame.width, 1920)
            XCTAssertEqual(frame.height, 1080)
        }
    }
}
