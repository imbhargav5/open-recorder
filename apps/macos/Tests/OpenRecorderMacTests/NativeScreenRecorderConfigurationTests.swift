import CoreGraphics
import CoreVideo
import XCTest
@preconcurrency import ScreenCaptureKit
@testable import OpenRecorderMac

@MainActor
final class NativeScreenRecorderConfigurationTests: XCTestCase {
    func testRecoveryOnlySubscribesToRequestedAudioSources() {
        for microphone in [false, true] {
            for system in [false, true] {
                let options = RecordingCaptureOptions(
                    includeMicrophone: microphone, microphoneDeviceID: nil, includeSystemAudio: system,
                    includeCamera: false, cameraDeviceID: nil, showCursor: true, showClicks: false
                )
                let outputs = NativeScreenRecorder.audioOutputs(for: options)
                XCTAssertEqual(outputs.contains(.microphone), microphone)
                XCTAssertEqual(outputs.contains(.audio), system)
                XCTAssertEqual(outputs.count, (microphone ? 1 : 0) + (system ? 1 : 0))
            }
        }
    }

    func testStreamConfigurationRoundsOddVideoDimensionsUpToEvenValues() {
        let configuration = NativeScreenRecorder.makeStreamConfiguration(
            width: 873,
            height: 581,
            sourceRect: CGRect(x: 436, y: 364, width: 873, height: 581),
            options: RecordingCaptureOptions(
                includeMicrophone: false,
                microphoneDeviceID: nil,
                includeSystemAudio: false,
                includeCamera: false,
                cameraDeviceID: nil,
                showCursor: false,
                showClicks: false
            )
        )

        XCTAssertEqual(configuration.width, 874)
        XCTAssertEqual(configuration.height, 582)
        XCTAssertEqual(configuration.sourceRect, CGRect(x: 436, y: 364, width: 873, height: 581))
    }

    func testStreamConfigurationCapturesSystemAudioWhenEnabled() {
        let configuration = NativeScreenRecorder.makeStreamConfiguration(
            width: 1920,
            height: 1080,
            sourceRect: nil,
            options: RecordingCaptureOptions(
                includeMicrophone: false,
                microphoneDeviceID: nil,
                includeSystemAudio: true,
                includeCamera: false,
                cameraDeviceID: nil,
                showCursor: true,
                showClicks: false
            )
        )

        XCTAssertTrue(configuration.capturesAudio)
        XCTAssertEqual(configuration.width, 1920)
        XCTAssertEqual(configuration.height, 1080)
        XCTAssertFalse(configuration.captureMicrophone)
        XCTAssertNil(configuration.microphoneCaptureDeviceID)
        XCTAssertEqual(configuration.sampleRate, 48_000)
        XCTAssertEqual(configuration.channelCount, 2)
        XCTAssertFalse(configuration.excludesCurrentProcessAudio)
        XCTAssertFalse(configuration.showsCursor)
        XCTAssertFalse(configuration.showMouseClicks)
        XCTAssertEqual(configuration.pixelFormat, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertEqual(configuration.colorMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        XCTAssertEqual(configuration.sourceRect, .zero)
    }

    func testStreamConfigurationCapturesSelectedMicrophoneWhenEnabled() {
        let configuration = NativeScreenRecorder.makeStreamConfiguration(
            width: 1280,
            height: 720,
            sourceRect: nil,
            options: RecordingCaptureOptions(
                includeMicrophone: true,
                microphoneDeviceID: "external-mic",
                includeSystemAudio: false,
                includeCamera: false,
                cameraDeviceID: nil,
                showCursor: true,
                showClicks: false
            )
        )

        XCTAssertFalse(configuration.capturesAudio)
        XCTAssertTrue(configuration.captureMicrophone)
        XCTAssertEqual(configuration.microphoneCaptureDeviceID, "external-mic")
    }

    func testStreamConfigurationLeavesSystemAudioOffByDefault() {
        let configuration = NativeScreenRecorder.makeStreamConfiguration(
            width: 1280,
            height: 720,
            sourceRect: CGRect(x: 20, y: 30, width: 640, height: 360),
            options: RecordingCaptureOptions(
                includeMicrophone: false,
                microphoneDeviceID: "ignored-device",
                includeSystemAudio: false,
                includeCamera: false,
                cameraDeviceID: nil,
                showCursor: false,
                showClicks: true
            )
        )

        XCTAssertFalse(configuration.capturesAudio)
        XCTAssertEqual(configuration.width, 1280)
        XCTAssertEqual(configuration.height, 720)
        XCTAssertFalse(configuration.captureMicrophone)
        XCTAssertNil(configuration.microphoneCaptureDeviceID)
        XCTAssertFalse(configuration.showsCursor)
        XCTAssertTrue(configuration.showMouseClicks)
        XCTAssertEqual(configuration.pixelFormat, kCVPixelFormatType_32BGRA)
        XCTAssertEqual(configuration.sourceRect, CGRect(x: 20, y: 30, width: 640, height: 360))
    }

    func testStreamConfigurationCapturesSystemAudioAndMicrophoneTogether() {
        let configuration = NativeScreenRecorder.makeStreamConfiguration(
            width: 1280,
            height: 720,
            sourceRect: nil,
            options: RecordingCaptureOptions(
                includeMicrophone: true,
                microphoneDeviceID: "built-in-microphone",
                includeSystemAudio: true,
                includeCamera: false,
                cameraDeviceID: nil,
                showCursor: false,
                showClicks: false
            )
        )

        XCTAssertTrue(configuration.capturesAudio)
        XCTAssertTrue(configuration.captureMicrophone)
        XCTAssertEqual(configuration.microphoneCaptureDeviceID, "built-in-microphone")
    }

    func testStreamConfigurationAllowsDefaultMicrophoneSelection() {
        let configuration = NativeScreenRecorder.makeStreamConfiguration(
            width: 1280,
            height: 720,
            sourceRect: nil,
            options: RecordingCaptureOptions(
                includeMicrophone: true,
                microphoneDeviceID: nil,
                includeSystemAudio: false,
                includeCamera: false,
                cameraDeviceID: nil,
                showCursor: false,
                showClicks: false
            )
        )

        XCTAssertTrue(configuration.captureMicrophone)
        XCTAssertNil(configuration.microphoneCaptureDeviceID)
    }
}
