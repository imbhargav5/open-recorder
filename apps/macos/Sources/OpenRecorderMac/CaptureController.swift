import AppKit
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

private typealias CGWindowInfoDictionary = [String: Any]

enum CaptureControllerError: LocalizedError {
    case unsupportedSource
    case recordingAlreadyRunning
    case noActiveRecording
    case commandFailed(String)
    case screenRecordingPermissionRequired
    case screenRecordingPermissionUnavailableAfterRequest
    case sourceRefreshTimedOut

    var errorDescription: String? {
        switch self {
        case .unsupportedSource:
            "That source cannot be captured yet."
        case .recordingAlreadyRunning:
            "A recording is already running."
        case .noActiveRecording:
            "No recording is currently running."
        case .commandFailed(let message):
            message
        case .screenRecordingPermissionRequired:
            "Screen Recording permission is required. Enable Open Recorder in System Settings, then quit and reopen the app."
        case .screenRecordingPermissionUnavailableAfterRequest:
            "Screen Recording permission is still unavailable. If Open Recorder is already enabled in System Settings, quit and reopen the app."
        case .sourceRefreshTimedOut:
            "Timed out while checking capture sources. Please try again."
        }
    }
}

/// ScreenCaptureKit can occasionally fail to invoke its source-list callback,
/// especially while the system privacy service is changing state. Keep the
/// continuation single-resume safe and turn that condition into a recoverable
/// source refresh error rather than leaving the capture HUD indefinitely busy.
private final class ShareableContentRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<SCShareableContent, Error>?

    func install(_ continuation: CheckedContinuation<SCShareableContent, Error>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func resolve(_ result: sending Result<SCShareableContent, Error>) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

enum CaptureSourceCatalogState: Equatable {
    case idle
    case loading
    case loaded
    case permissionRequired
    case failed(String)

    var issueMessage: String? {
        switch self {
        case .idle, .loading, .loaded:
            nil
        case .permissionRequired:
            "Screen Recording permission is required to list current screens and windows."
        case .failed(let message):
            message
        }
    }
}

struct WindowSourceMetadata: Equatable {
    var title: String?
    var ownerName: String?
    var bundleIdentifier: String?
    var frame: CGRect
    var layer: Int?
    var alpha: Double?
}

struct WindowSourceDisplayInfo: Equatable {
    var name: String
    var subtitle: String
}

enum ScreencaptureRegionMapper {
    @MainActor
    static func screencaptureArea(from area: CaptureArea) -> CaptureArea {
        screencaptureArea(from: area, primaryDisplayFrame: primaryDisplayFrame())
    }

    static func screencaptureArea(
        from area: CaptureArea,
        primaryDisplayFrame: CGRect
    ) -> CaptureArea {
        CaptureArea(
            x: area.x,
            y: Int((primaryDisplayFrame.maxY - CGFloat(area.y + area.height)).rounded()),
            width: area.width,
            height: area.height,
            displayID: area.displayID
        )
    }

    static func regionArgument(forDisplayBounds bounds: CGRect) -> String? {
        guard !bounds.isEmpty else { return nil }
        return "-R\(Int(bounds.origin.x.rounded())),\(Int(bounds.origin.y.rounded())),\(Int(bounds.width.rounded())),\(Int(bounds.height.rounded()))"
    }

    @MainActor
    private static func primaryDisplayFrame() -> CGRect {
        NSScreen.screens.first { screen in
            screen.frame.origin == .zero
        }?.frame ?? NSScreen.main?.frame ?? NSScreen.screens.first?.frame ?? CGRect(x: 0, y: 0, width: 1920, height: 1080)
    }
}

enum WindowSourceFilter {
    static func displayInfo(
        for metadata: WindowSourceMetadata,
        currentProcessName: String,
        currentApplicationName: String? = nil,
        currentBundleIdentifier: String? = nil
    ) -> WindowSourceDisplayInfo? {
        let title = cleaned(metadata.title)
        let ownerName = cleaned(metadata.ownerName)
        let bundleIdentifier = cleaned(metadata.bundleIdentifier)
        let currentApplicationNames = [
            cleaned(currentProcessName),
            cleaned(currentApplicationName)
        ].compactMap(\.self)

        // Bundle identity wins over names shared by production and nightly.
        if bundleIdentifier == nil, let ownerName,
           currentApplicationNames.contains(where: { ownerName.caseInsensitiveCompare($0) == .orderedSame }) {
            return nil
        }

        if let bundleIdentifier,
           let currentBundleIdentifier = cleaned(currentBundleIdentifier),
           bundleIdentifier.caseInsensitiveCompare(currentBundleIdentifier) == .orderedSame {
            return nil
        }

        if OpenRecorderCaptureExclusion.shouldExcludeApplication(
            bundleIdentifier: bundleIdentifier,
            applicationName: ownerName,
            processID: nil,
            currentProcessID: nil,
            currentBundleIdentifier: currentBundleIdentifier
        ) {
            return nil
        }

        if let layer = metadata.layer, layer != 0 {
            return nil
        }

        if let alpha = metadata.alpha, alpha <= 0.05 {
            return nil
        }

        guard metadata.frame.width >= 96, metadata.frame.height >= 64 else {
            return nil
        }

        guard !isBlockedSystemWindow(title: title, ownerName: ownerName, bundleIdentifier: bundleIdentifier) else {
            return nil
        }

        let titleName = title.flatMap { isBundleLikeIdentifier($0) ? nil : $0 }
        let ownerNameForDisplay = ownerName.flatMap { isBundleLikeIdentifier($0) ? nil : $0 }
        guard let name = titleName ?? ownerNameForDisplay else {
            return nil
        }

        return WindowSourceDisplayInfo(
            name: name,
            subtitle: ownerNameForDisplay ?? "Window"
        )
    }

    private static let blockedOwnerNames: Set<String> = [
        "airplay",
        "airplayxpchelper",
        "control center",
        "coreauthui",
        "dock",
        "loginwindow",
        "notification center",
        "quicklookuiservice",
        "screencapture",
        "screencaptured",
        "screencaptureui",
        "spotlight",
        "systemuiserver",
        "talagent",
        "textinputmenuagent",
        "universalaccessd",
        "wallpaper",
        "window server"
    ]

    private static let blockedTitleNames: Set<String> = [
        "control center",
        "notification center",
        "spotlight"
    ]

    private static let blockedBundlePrefixes: [String] = [
        "com.apple.controlcenter",
        "com.apple.coreauthui",
        "com.apple.dock",
        "com.apple.loginwindow",
        "com.apple.notificationcenterui",
        "com.apple.quicklook.ui.helper",
        "com.apple.screencapture",
        "com.apple.screencaptureui",
        "com.apple.spotlight",
        "com.apple.systemuiserver",
        "com.apple.textinputmenuagent",
        "com.apple.wallpaper",
        "com.apple.windowmanager"
    ]

    private static func isBlockedSystemWindow(
        title: String?,
        ownerName: String?,
        bundleIdentifier: String?
    ) -> Bool {
        if let ownerName, blockedOwnerNames.contains(ownerName.lowercased()) {
            return true
        }

        if let title, blockedTitleNames.contains(title.lowercased()) {
            return true
        }

        if let bundleIdentifier {
            let normalizedBundleIdentifier = bundleIdentifier.lowercased()
            return blockedBundlePrefixes.contains { normalizedBundleIdentifier.hasPrefix($0) }
        }

        return false
    }

    private static func cleaned(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    private static func isBundleLikeIdentifier(_ value: String) -> Bool {
        let parts = value.split(separator: ".")
        guard parts.count >= 3 else {
            return false
        }

        return parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy { character in
                character.isLetter || character.isNumber || character == "-" || character == "_"
            }
        }
    }

}

struct SavedRecording: Sendable {
    let url: URL
    var warnings: [String] = []
}

@MainActor
final class CaptureController: ObservableObject {
    @Published private(set) var sources: [CaptureSource] = []
    @Published private(set) var sourceCatalogState: CaptureSourceCatalogState = .idle
    @Published private(set) var isRecording = false
    @Published private(set) var activeRecordingURL: URL?

    private let screenRecordingPermission: ScreenRecordingPermission
    private var isStarting = false
    private var nativeRecorder: NativeScreenRecorder?
    private var activeStagedRecordingURL: URL?
    private var sourceReloadGeneration = 0
    @Published private(set) var previews: SourcePreviews?

    init(screenRecordingPermission: ScreenRecordingPermission = ScreenRecordingPermission()) {
        self.screenRecordingPermission = screenRecordingPermission
    }

    var screenRecordingPermissionState: ScreenRecordingPermissionState {
        screenRecordingPermission.currentState()
    }

    #if DEBUG || OPEN_RECORDER_TESTING
    func setRecordingForTesting(_ isRecording: Bool) {
        self.isRecording = isRecording
    }

    func setSourcesForTesting(_ sources: [CaptureSource]) {
        self.sources = sources
        sourceCatalogState = .loaded
    }

    func ensureScreenRecordingPermissionForTesting() throws {
        try ensureScreenRecordingPermission()
    }
    #endif

    func reloadSources(requestScreenRecordingPermission: Bool = false) async {
        sourceReloadGeneration += 1
        let generation = sourceReloadGeneration
        sourceCatalogState = .loading
        previews = nil

        guard canLoadPreviewSources(requestScreenRecordingPermission: requestScreenRecordingPermission) else {
            var nextSources = legacyDisplaySources()
            nextSources.append(contentsOf: legacyWindowSources())
            sources = nextSources
            sourceCatalogState = .permissionRequired
            return
        }

        do {
            let content = try await Self.shareableContent(excludingDesktopWindows: true)
            guard generation == sourceReloadGeneration else { return }
            // Startup, shortcuts and recording preflight only need metadata. The
            // picker requests pixels for visible tiles from this same snapshot.
            sources = displaySources(from: content) + windowSources(from: content)
            previews = SourcePreviews(content: content)
            sourceCatalogState = .loaded
        } catch {
            guard generation == sourceReloadGeneration else { return }
            var nextSources = legacyDisplaySources()
            nextSources.append(contentsOf: legacyWindowSources())
            sources = nextSources
            sourceCatalogState = .failed("Couldn’t refresh capture sources. \(error.localizedDescription)")
        }
    }

    func startRecording(
        source: CaptureSource,
        outputURL: URL,
        options: RecordingCaptureOptions
    ) async throws -> Date {
        guard !isRecording, !isStarting else { throw CaptureControllerError.recordingAlreadyRunning }
        isStarting = true
        defer { isStarting = false }

        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try ensureScreenRecordingPermission()
        do {
            return try await startNativeRecording(source: source, outputURL: outputURL, options: options)
        } catch {
            guard isLikelyScreenRecordingPermissionError(error) else { throw error }
            try ensureScreenRecordingPermission()
            return try await startNativeRecording(source: source, outputURL: outputURL, options: options)
        }
    }

    func stopRecording() async throws -> SavedRecording {
        guard let nativeRecorder, let stagedURL = activeStagedRecordingURL, let outputURL = activeRecordingURL else {
            throw CaptureControllerError.noActiveRecording
        }
        // Claim this stop before suspension. Keep isRecording set until the file is committed.
        self.nativeRecorder = nil
        defer {
            activeRecordingURL = nil
            activeStagedRecordingURL = nil
            isRecording = false
        }
        let warnings = try await nativeRecorder.stop()
        try Self.commitRecording(from: stagedURL, to: outputURL)
        return SavedRecording(url: outputURL, warnings: warnings)
    }

    func takeScreenshot(source: CaptureSource, outputURL: URL) throws {
        try ensureScreenRecordingPermission()

        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        var arguments = ["-x"]
        arguments.append(contentsOf: argumentsForSource(source))
        arguments.append(outputURL.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = arguments

        let errorPipe = Pipe()
        process.standardError = errorPipe
        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0,
              FileManager.default.fileExists(atPath: outputURL.path) else {
            let message = String(
                data: errorPipe.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            )?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw CaptureControllerError.commandFailed(message ?? "Screenshot capture failed or was cancelled.")
        }
    }

    private func ensureScreenRecordingPermission() throws {
        switch screenRecordingPermission.requestGrant() {
        case .granted:
            return
        case .promptAlreadyShown:
            throw CaptureControllerError.screenRecordingPermissionUnavailableAfterRequest
        case .promptShownWithoutGrant:
            throw CaptureControllerError.screenRecordingPermissionRequired
        }
    }

    private func hasScreenRecordingPermission() -> Bool {
        screenRecordingPermission.currentState() == .granted
    }

    private func canLoadPreviewSources(requestScreenRecordingPermission: Bool) -> Bool {
        guard !hasScreenRecordingPermission() else {
            return true
        }

        guard requestScreenRecordingPermission else {
            return false
        }

        return screenRecordingPermission.requestGrant(allowRepeatedRequest: true) == .granted
    }

    private func startNativeRecording(
        source: CaptureSource,
        outputURL: URL,
        options: RecordingCaptureOptions
    ) async throws -> Date {
        let recorder = NativeScreenRecorder()
        let stagedURL = stagedRecordingURL(for: outputURL)
        let startedAt = try await recorder.start(
            source: source,
            outputURL: stagedURL,
            options: options
        )
        nativeRecorder = recorder
        activeRecordingURL = outputURL
        activeStagedRecordingURL = stagedURL
        isRecording = true
        return startedAt
    }

    private func stagedRecordingURL(for outputURL: URL) -> URL {
        outputURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(outputURL.deletingPathExtension().lastPathComponent)-\(UUID().uuidString).partial.mp4")
    }

    static func commitRecording(from stagedURL: URL, to outputURL: URL) throws {
        let files = FileManager.default
        if files.fileExists(atPath: outputURL.path) {
            _ = try files.replaceItemAt(outputURL, withItemAt: stagedURL)
        } else {
            try files.moveItem(at: stagedURL, to: outputURL)
        }
    }

    private func isLikelyScreenRecordingPermissionError(_ error: Error) -> Bool {
        if error is NativeScreenRecorderError {
            return false
        }

        let nsError = error as NSError
        let underlyingError = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
        let searchableText = [
            nsError.domain,
            nsError.localizedDescription,
            nsError.localizedFailureReason,
            nsError.localizedRecoverySuggestion,
            underlyingError?.domain,
            underlyingError?.localizedDescription
        ]
            .compactMap { $0 }
            .joined(separator: " ")
            .lowercased()

        let permissionTerms = [
            "permission",
            "screen recording",
            "not authorized",
            "not authorised",
            "denied",
            "declined",
            "tcc"
        ]
        if permissionTerms.contains(where: { searchableText.contains($0) }) {
            return true
        }

        return searchableText.contains("screencapturekit") && !CGPreflightScreenCaptureAccess()
    }

    private func argumentsForSource(_ source: CaptureSource) -> [String] {
        switch source.kind {
        case .display:
            if let displayID = source.displayID,
               let regionArg = ScreencaptureRegionMapper.regionArgument(forDisplayBounds: CGDisplayBounds(displayID)) {
                return [regionArg]
            }
            return source.displayIndex.map { ["-D\($0)"] } ?? []
        case .window:
            return source.windowID.map { ["-l\($0)"] } ?? []
        case .area:
            if let area = source.area {
                let screencaptureArea = ScreencaptureRegionMapper.screencaptureArea(from: area)
                return ["-R\(screencaptureArea.x),\(screencaptureArea.y),\(screencaptureArea.width),\(screencaptureArea.height)"]
            }
            return ["-i", "-s"]
        }
    }

    static func shareableContent(excludingDesktopWindows: Bool) async throws -> SCShareableContent {
        let request = ShareableContentRequest()
        return try await withCheckedThrowingContinuation { continuation in
            request.install(continuation)
            SCShareableContent.getExcludingDesktopWindows(
                excludingDesktopWindows,
                onScreenWindowsOnly: true
            ) { content, error in
                if let error {
                    request.resolve(.failure(error))
                } else if let content {
                    request.resolve(.success(content))
                } else {
                    request.resolve(.failure(CaptureControllerError.unsupportedSource))
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
                request.resolve(.failure(CaptureControllerError.sourceRefreshTimedOut))
            }
        }
    }

    private func displaySources(from content: SCShareableContent) -> [CaptureSource] {
        let screensByID = Dictionary(uniqueKeysWithValues: NSScreen.screens.compactMap { screen -> (UInt32, NSScreen)? in
            guard let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else {
                return nil
            }
            return (displayID, screen)
        })

        var displaySources: [CaptureSource] = []
        for (index, display) in content.displays.enumerated() {
            let displayIndex = index + 1
            let screen = screensByID[display.displayID]
            displaySources.append(CaptureSource(
                id: "display:\(display.displayID)",
                kind: .display,
                name: screen?.localizedName ?? "Display \(displayIndex)",
                subtitle: "\(display.width) x \(display.height)",
                displayIndex: displayIndex,
                displayID: display.displayID,
                windowID: nil,
                area: nil,
                thumbnailData: nil
            ))
        }
        return displaySources
    }

    private func windowSources(from content: SCShareableContent) -> [CaptureSource] {
        let currentProcessName = ProcessInfo.processInfo.processName
        let currentApplicationName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
        let currentBundleIdentifier = Bundle.main.bundleIdentifier
        var windowSources: [CaptureSource] = []
        for window in content.windows {
            let metadata = WindowSourceMetadata(
                title: window.title,
                ownerName: window.owningApplication?.applicationName,
                bundleIdentifier: window.owningApplication?.bundleIdentifier,
                frame: window.frame,
                layer: nil,
                alpha: nil
            )
            guard let displayInfo = WindowSourceFilter.displayInfo(
                for: metadata,
                currentProcessName: currentProcessName,
                currentApplicationName: currentApplicationName,
                currentBundleIdentifier: currentBundleIdentifier
            ) else { continue }

            windowSources.append(CaptureSource(
                id: "window:\(window.windowID)",
                kind: .window,
                name: displayInfo.name,
                subtitle: displayInfo.subtitle,
                displayIndex: nil,
                displayID: nil,
                windowID: window.windowID,
                area: nil,
                thumbnailData: nil,
                ownerBundleID: window.owningApplication?.bundleIdentifier,
                ownerName: window.owningApplication?.applicationName
            ))
        }
        return windowSources
    }

    private func legacyDisplaySources() -> [CaptureSource] {
        NSScreen.screens.enumerated().map { index, screen in
            let displayIndex = index + 1
            let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
                .uint32Value
            let frame = screen.frame
            return CaptureSource(
                id: displayID.map { "display:\($0)" } ?? "display:\(displayIndex)",
                kind: .display,
                name: screen.localizedName,
                subtitle: "\(Int(frame.width)) x \(Int(frame.height))",
                displayIndex: displayIndex,
                displayID: displayID,
                windowID: nil,
                area: nil,
                thumbnailData: nil
            )
        }
    }

    private func legacyWindowSources() -> [CaptureSource] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawWindows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [CGWindowInfoDictionary] else {
            return []
        }

        let currentProcessName = ProcessInfo.processInfo.processName
        let currentApplicationName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
        let currentBundleIdentifier = Bundle.main.bundleIdentifier
        return rawWindows.compactMap { window in
            guard let windowNumber = window[kCGWindowNumber as String] as? NSNumber else {
                return nil
            }
            let windowID = windowNumber.uint32Value
            let ownerName = window[kCGWindowOwnerName as String] as? String
            let ownerPID = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
            let runningApp = ownerPID.flatMap { NSRunningApplication(processIdentifier: pid_t($0)) }
            let bundleID = runningApp?.bundleIdentifier

            let metadata = WindowSourceMetadata(
                title: window[kCGWindowName as String] as? String,
                ownerName: ownerName,
                bundleIdentifier: bundleID,
                frame: legacyWindowFrame(from: window),
                layer: (window[kCGWindowLayer as String] as? NSNumber)?.intValue,
                alpha: (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue
            )
            guard let displayInfo = WindowSourceFilter.displayInfo(
                for: metadata,
                currentProcessName: currentProcessName,
                currentApplicationName: currentApplicationName,
                currentBundleIdentifier: currentBundleIdentifier
            ) else { return nil }

            return CaptureSource(
                id: "window:\(windowID)",
                kind: .window,
                name: displayInfo.name,
                subtitle: displayInfo.subtitle,
                displayIndex: nil,
                displayID: nil,
                windowID: windowID,
                area: nil,
                thumbnailData: nil,
                ownerBundleID: bundleID,
                ownerName: ownerName
            )
        }
    }

    private func legacyWindowFrame(from window: CGWindowInfoDictionary) -> CGRect {
        guard let bounds = window[kCGWindowBounds as String] as? CGWindowInfoDictionary else {
            return .zero
        }

        let x = (bounds["X"] as? NSNumber)?.doubleValue ?? 0
        let y = (bounds["Y"] as? NSNumber)?.doubleValue ?? 0
        let width = (bounds["Width"] as? NSNumber)?.doubleValue ?? 0
        let height = (bounds["Height"] as? NSNumber)?.doubleValue ?? 0
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

/// One cache per refresh. A late completion from an old catalog cannot populate
/// a new tile, even if macOS reuses the window number.
@MainActor
final class SourcePreviews {
    let id = UUID()
    private let content: SCShareableContent
    private let images = NSCache<NSString, CGImage>()

    init(content: SCShareableContent) {
        self.content = content
        images.totalCostLimit = 16 * 1024 * 1024
    }

    func image(for source: CaptureSource) async -> CGImage? {
        let key = source.id as NSString
        if let cached = images.object(forKey: key) { return cached }
        guard !Task.isCancelled else { return nil }

        let filter: SCContentFilter
        let size: CGSize
        switch source.kind {
        case .display:
            guard let display = content.displays.first(where: { $0.displayID == source.displayID }) else { return nil }
            filter = SCContentFilter(display: display, excludingWindows: [])
            size = CGSize(width: display.width, height: display.height)
        case .window:
            guard let window = content.windows.first(where: { $0.windowID == source.windowID }),
                  window.owningApplication?.bundleIdentifier == source.ownerBundleID else { return nil }
            filter = SCContentFilter(desktopIndependentWindow: window)
            size = window.frame.size
        case .area:
            return nil
        }

        let configuration = SCStreamConfiguration()
        let target = Self.thumbnailSize(for: size, isWindow: source.kind == .window)
        configuration.width = Int(target.width)
        configuration.height = Int(target.height)
        configuration.scalesToFit = true
        configuration.preservesAspectRatio = true
        configuration.showsCursor = false
        configuration.shouldBeOpaque = true
        configuration.ignoreShadowsSingleWindow = source.kind == .window
        configuration.ignoreShadowsDisplay = source.kind == .window
        configuration.backgroundColor = NSColor(red: 0.13, green: 0.13, blue: 0.15, alpha: 1).cgColor

        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration),
              !Task.isCancelled else { return nil }
        images.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }

    static func thumbnailSize(for size: CGSize, isWindow: Bool) -> CGSize {
        // The picker shows windows in three columns and a single display at up to 520 pt.
        let bounds = isWindow ? CGSize(width: 560, height: 350) : CGSize(width: 1040, height: 585)
        let scale = min(bounds.width / max(size.width, 1), bounds.height / max(size.height, 1), 1)
        return CGSize(width: max(1, floor(size.width * scale)), height: max(1, floor(size.height * scale)))
    }
}
