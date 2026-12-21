import AVFoundation
import AppKit
import Foundation
import OSLog
import SwiftUI
import UniformTypeIdentifiers

struct BackendSnapshot: Decodable, Sendable {
    var health: HealthPayload
    var paths: AppPaths
    var projects: [ProjectSummary]
}

private enum BackendLoadOutcome: Sendable {
    case success(BackendSnapshot)
    case failure(String)
}

private enum ImportedMediaRegistrationOutcome: Sendable {
    case success(ProjectSummary, projectData: Data?)
    case failure(String)
}

private enum RecordingFilePreparationOutcome: Sendable {
    case success(URL)
    case failure(String)
}

private enum ProjectFileLoadOutcome: Sendable {
    case success(Data)
    case failure(String)
}

private struct ProjectRegistrationFailure: LocalizedError, Sendable {
    var message: String
    var errorDescription: String? { message }
}

private enum LocalProjectPersistenceOutcome: Sendable {
    case success(projectURL: URL, projectData: Data)
    case failure(String)
}

private enum CapturedProjectRegistrationOutcome: Sendable {
    case indexed(ProjectSummary)
    case locallyPersisted(ProjectSummary)
    case failed(String)

    var summary: ProjectSummary? {
        switch self {
        case .indexed(let summary), .locallyPersisted(let summary):
            summary
        case .failed:
            nil
        }
    }

    var needsScreenshotIndexRetry: Bool {
        if case .locallyPersisted = self { return true }
        return false
    }
}

private nonisolated func serviceJSONObject<T: Encodable>(for value: T) -> Any? {
    guard let data = try? JSONEncoder().encode(value) else { return nil }
    return try? JSONSerialization.jsonObject(with: data)
}

private nonisolated func canonicalMediaIdentity(for url: URL) -> String {
    let resolvedURL = url.resolvingSymlinksInPath().standardizedFileURL
    if let attributes = try? FileManager.default.attributesOfItem(atPath: resolvedURL.path),
       let volumeNumber = attributes[.systemNumber] as? NSNumber,
       let fileNumber = attributes[.systemFileNumber] as? NSNumber {
        return "file:\(volumeNumber.uint64Value):\(fileNumber.uint64Value)"
    }
    let isCaseSensitive = try? resolvedURL.resourceValues(
        forKeys: [.volumeSupportsCaseSensitiveNamesKey]
    ).volumeSupportsCaseSensitiveNames
    let path = isCaseSensitive == false ? resolvedURL.path.lowercased() : resolvedURL.path
    return "path:\(path)"
}

@MainActor
final class AppModel: ObservableObject {
    var selectedSection: AppSection {
        get { appShell.state.selectedSection }
        set { sendAppShell(.sectionSelected(newValue)) }
    }
    @Published private(set) var captureState: CaptureState = .setup(.recording)
    struct RecordingNotice {
        let editorID: UUID?
        let url: URL
        let message: String
    }
    @Published var recordingNotice: RecordingNotice?
    var paths: AppPaths? {
        get { appShell.state.paths }
        set { sendAppShell(.pathsChanged(newValue)) }
    }
    var projects: [ProjectSummary] {
        get { appShell.state.projects }
        set {
            noteLocalProjectReplacement(from: appShell.state.projects, to: newValue)
            sendAppShell(.projectsReplaced(newValue))
        }
    }
    var currentVideoURL: URL? {
        get { appShell.state.currentVideoURL }
        set { sendAppShell(.currentVideoURLChanged(newValue)) }
    }
    var currentScreenshotURL: URL? {
        get { appShell.state.currentScreenshotURL }
        set { sendAppShell(.currentScreenshotURLChanged(newValue)) }
    }
    var lastEditorSession: EditorSession? {
        appShell.state.lastEditorSession
    }
    var statusMessage: String {
        get { appShell.state.statusMessage }
        set { sendAppShell(.statusChanged(newValue)) }
    }
    var serviceHealth: HealthPayload? {
        appShell.state.serviceHealth
    }
    var backendLoadPhase: LoadPhase {
        appShell.state.backendLoadPhase
    }
    var includeMicrophone: Bool {
        get { captureOptions.state.includeMicrophone }
        set { captureOptions.send(.microphoneEnabledChanged(newValue)) }
    }
    var includeSystemAudio: Bool {
        get { captureOptions.state.includeSystemAudio }
        set { captureOptions.send(.systemAudioChanged(newValue)) }
    }
    var includeCamera: Bool {
        get { captureOptions.state.includeCamera }
        set {
            captureOptions.send(.cameraEnabledChanged(newValue))
            if newValue {
                prewarmSelectedFacecamIfNeeded()
                requestWindow(.showCameraBubble)
            } else {
                cancelFacecamPrewarm()
                requestWindow(.closeCameraBubble)
            }
        }
    }
    var cameraCaptureSession: AVCaptureSession? {
        facecamRecorder.captureSession
    }
    func prepareCameraIfNeeded() {
        prewarmSelectedFacecamIfNeeded()
    }
    var showCursor: Bool {
        get { captureOptions.state.showCursor }
        set { captureOptions.send(.cursorVisibilityChanged(newValue)) }
    }
    var showClicks: Bool {
        get { captureOptions.state.showClicks }
        set { captureOptions.send(.clickVisibilityChanged(newValue)) }
    }
    var createZoomsAutomatically: Bool {
        get { appShell.settings.state.createZoomsAutomatically }
        set { appShell.settings.send(.autoZoomPreferenceChanged(newValue)) }
    }
    var autoZoomAnimationPreset: TimelineZoomAnimationPreset {
        get { appShell.settings.state.autoZoomAnimationPreset }
        set { appShell.settings.send(.autoZoomAnimationPresetChanged(newValue)) }
    }
    /// Whether to play a synthesised click sound on every mouse button press during recording.
    var mouseClickSoundsEnabled: Bool {
        get { recordingPreferences.load().mouseClickSoundsEnabled }
        set { recordingPreferences.setMouseClickSoundsEnabled(newValue) }
    }
    /// Whether to play a soft tap sound on every key-down event during recording.
    var keyboardSoundsEnabled: Bool {
        get { recordingPreferences.load().keyboardSoundsEnabled }
        set { recordingPreferences.setKeyboardSoundsEnabled(newValue) }
    }
    var microphoneDevices: [CaptureDeviceInfo] {
        get { captureOptions.state.microphoneDevices }
        set {
            captureOptions.send(.devicesRefreshed(
                microphones: newValue,
                cameras: captureOptions.state.cameraDevices
            ))
        }
    }
    var cameraDevices: [CaptureDeviceInfo] {
        get { captureOptions.state.cameraDevices }
        set {
            captureOptions.send(.devicesRefreshed(
                microphones: captureOptions.state.microphoneDevices,
                cameras: newValue
            ))
        }
    }
    var selectedMicrophoneDeviceID: String? { captureOptions.state.selectedMicrophoneDeviceID }
    var selectedCameraDeviceID: String? { captureOptions.state.selectedCameraDeviceID }
    var screenRecordingPermissionState: ScreenRecordingPermissionState {
        appShell.onboarding.state.screenRecordingPermissionState
    }
    var accessibilityPermissionState: AccessibilityPermissionState {
        appShell.onboarding.state.accessibilityPermissionState
    }
    var microphoneCaptureAuthorization: CaptureMediaAuthorizationState {
        captureMediaAuthorizationState(for: .audio)
    }
    var cameraCaptureAuthorization: CaptureMediaAuthorizationState {
        captureMediaAuthorizationState(for: .video)
    }
    var onboardingStatusMessage: String {
        appShell.onboarding.state.statusMessage
    }

    private var activeScreenStartedAt: Date?
    private var activeFacecamStartedAt: Date?
    private var activeFacecamURL: URL?
    private var facecamPrewarmTask: Task<Void, Never>?
    private var cameraSetupID: UUID?
    private var backendRefreshTask: Task<Bool, Never>?
    private var backendRefreshGeneration = 0
    private var projectMutationVersion = 0
    private var projectMutationVersionsByPath: [String: Int] = [:]
    private var locallyPersistedProjectPaths: Set<String> = []
    private var capturePreflightTask: Task<Void, Never>?
    private var capturePreflightGeneration = 0
    private var pendingRecordingOptions: RecordingCaptureOptions?
    private var recordingFilePreparationTask: Task<Void, Never>?
    private var captureDeviceRefreshTask: Task<Void, Never>?
    private var captureDeviceRefreshGeneration = 0
    private var sourceRefreshGeneration = 0
    private var mediaImportTasksByPath: [String: Task<Void, Never>] = [:]
    private var mediaImportRequestIDsByPath: [String: UUID] = [:]
    @Published private(set) var isCapturePreflightRunning = false
    @Published private(set) var isTerminationPending = false
    @Published private(set) var activeRecordingStartDate: Date? = nil
    /// Kept as an attributed string so emphasis added in the script editor is
    /// carried through to the private teleprompter overlay.
    @Published var teleprompterScript = NSAttributedString(string: "")
    @Published private(set) var shortcutPreferences: ShortcutPreferences = .defaultPreferences
    @Published private(set) var isShortcutRecorderActive = false
    @Published private(set) var shortcutRegistrationRetryGeneration = 0
    private var quickTargetTask: Task<Void, Never>?
    private var quickTargetGeneration = 0
    private var lastQuickScreenshotSession: EditorSession?
    private let copyCapturedScreenshot: @MainActor (URL) throws -> Void
    private let quickCaptureTargetContext: @MainActor () -> QuickCaptureTargetContext
    @Published private(set) var isDragRecordingPending = false
    private var shortcutRecorderActivationCount = 0
    private var displayFlashWindows: [NSWindow] = []
    private let countdownOverlayController: RecordingCountdownOverlayController
    private let teleprompterOverlayController = TeleprompterOverlayController()
    private let captureUIHideDelayNanoseconds: UInt64

    let service: RustServiceClient
    let capture: CaptureController
    let appShell = AppShellDriver()
    var captureMachine: CaptureDriver { appShell.capture }
    var captureOptions: CaptureOptionsDriver { appShell.captureOptions }
    var videoExport: VideoExportDriver { appShell.workspace(for: nil).videoExport }
    private let screenRecordingPermission: ScreenRecordingPermission
    private let accessibilityPermission: AccessibilityPermission
    private let onboardingStore: OnboardingStateStore
    private let recordingPreferences: RecordingPreferencesStore
    private let captureSetupPreferencesStore: CaptureSetupPreferencesStore
    private let editorAppearancePreferencesStore: EditorAppearancePreferencesStore
    private let screenSelectionPresenter: ScreenSelectionPresenting
    private let areaSelectionPresenter: AreaSelectionPresenting
    private let screenshotCapture: @MainActor (CaptureSource, URL) throws -> Void
    private let startRecordingCapture: @MainActor (CaptureSource, URL, RecordingCaptureOptions) async throws -> Date
    private let stopRecordingCapture: @MainActor () async throws -> SavedRecording
    private let rememberScreenshot: @Sendable (URL) throws -> Void
    private let trashProjectFile: @MainActor (URL) throws -> Void
    private let forgetProject: @Sendable (String) throws -> Void
    private let loadBackendSnapshot: @Sendable () async throws -> BackendSnapshot
    private let registerImportedMedia: @Sendable (EditorMediaKind, String, Data) throws -> ProjectSummary
    private let registerCapturedMedia: @Sendable (String, Data) throws -> ProjectSummary
    private let prepareRecordingFilePath: @Sendable (String) throws -> PreparedFile
    private let prepareCameraPermission: (@MainActor () async -> Bool)?
    private let prepareFacecamRecording: (@MainActor (String?) async throws -> Void)?
    private let startFacecamRecording: (@MainActor (URL, String?) async throws -> Date)?
    private let stopFacecamRecording: (@MainActor () async throws -> URL?)?
    private let cancelFacecamRecording: (@MainActor () -> Void)?
    private let facecamRecorder = FacecamRecorder()
    private let cursorTelemetryRecorder = CursorTelemetryRecorder()
    private var cameraRecordingEvents: [CameraRecordingEvent] = []
    private let captureDeviceProvider = CaptureDeviceProvider()
    private var nativeWindowCommandHandler: (NativeWindowCommand) -> Void = { _ in }
    private var runRecordingCountdown: @MainActor (CaptureSource) async throws -> Void = { _ in }
    private var storedCaptureSetup = CaptureSetupPreferences.default
    private var hasAttemptedStoredCaptureSetupRestore = false
    init(
        screenRecordingPermission: ScreenRecordingPermission = ScreenRecordingPermission(),
        accessibilityPermission: AccessibilityPermission = AccessibilityPermission(),
        onboardingStore: OnboardingStateStore = .live,
        recordingPreferences: RecordingPreferencesStore = RecordingPreferencesStore(),
        captureSetupPreferencesStore: CaptureSetupPreferencesStore = .ephemeral(),
        editorAppearancePreferencesStore: EditorAppearancePreferencesStore = .ephemeral(),
        screenSelectionPresenter: ScreenSelectionPresenting = ScreenSelectionOverlayController(),
        areaSelectionPresenter: AreaSelectionPresenting = AreaSelectionOverlayController(),
        captureUIHideDelayNanoseconds: UInt64 = 180_000_000,
        screenshotCapture: (@MainActor (CaptureSource, URL) throws -> Void)? = nil,
        copyCapturedScreenshot: (@MainActor (URL) throws -> Void)? = nil,
        quickCaptureTargetContext: @escaping @MainActor () -> QuickCaptureTargetContext = QuickCaptureTargetContext.current,
        startRecordingCapture: (@MainActor (CaptureSource, URL, RecordingCaptureOptions) async throws -> Date)? = nil,
        stopRecording: (@MainActor () async throws -> URL)? = nil,
        prepareCameraPermission: (@MainActor () async -> Bool)? = nil,
        prepareFacecamRecording: (@MainActor (String?) async throws -> Void)? = nil,
        startFacecamRecording: (@MainActor (URL, String?) async throws -> Date)? = nil,
        stopFacecamRecording: (@MainActor () async throws -> URL?)? = nil,
        cancelFacecamRecording: (@MainActor () -> Void)? = nil,
        runRecordingCountdown: (@MainActor (CaptureSource) async throws -> Void)? = nil,
        rememberScreenshot: (@Sendable (URL) throws -> Void)? = nil,
        trashProjectFile: (@MainActor (URL) throws -> Void)? = nil,
        forgetProject: (@Sendable (String) throws -> Void)? = nil,
        loadBackendSnapshot: (@Sendable () async throws -> BackendSnapshot)? = nil,
        registerImportedMedia: (@Sendable (EditorMediaKind, String, Data) throws -> ProjectSummary)? = nil,
        registerCapturedMedia: (@Sendable (String, Data) throws -> ProjectSummary)? = nil,
        prepareRecordingFilePath: (@Sendable (String) throws -> PreparedFile)? = nil
    ) {
        let service = RustServiceClient()
        let capture = CaptureController(screenRecordingPermission: screenRecordingPermission)
        let preferences = recordingPreferences.load()
        self.service = service
        self.screenRecordingPermission = screenRecordingPermission
        self.accessibilityPermission = accessibilityPermission
        self.onboardingStore = onboardingStore
        self.recordingPreferences = recordingPreferences
        self.captureSetupPreferencesStore = captureSetupPreferencesStore
        self.editorAppearancePreferencesStore = editorAppearancePreferencesStore
        self.storedCaptureSetup = captureSetupPreferencesStore.load()
        self.screenSelectionPresenter = screenSelectionPresenter
        self.areaSelectionPresenter = areaSelectionPresenter
        self.captureUIHideDelayNanoseconds = captureUIHideDelayNanoseconds
        self.capture = capture
        self.countdownOverlayController = RecordingCountdownOverlayController()
        self.quickCaptureTargetContext = quickCaptureTargetContext
        self.copyCapturedScreenshot = copyCapturedScreenshot ?? { url in
            guard let image = NSImage(contentsOf: url) else { throw CocoaError(.fileReadCorruptFile) }
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.writeObjects([image]) else { throw CocoaError(.fileWriteUnknown) }
        }
        self.screenshotCapture = screenshotCapture ?? { source, outputURL in
            try capture.takeScreenshot(source: source, outputURL: outputURL)
        }
        self.startRecordingCapture = startRecordingCapture ?? { source, outputURL, options in
            try await capture.startRecording(source: source, outputURL: outputURL, options: options)
        }
        self.stopRecordingCapture = {
            if let stopRecording { return SavedRecording(url: try await stopRecording()) }
            return try await capture.stopRecording()
        }
        self.prepareCameraPermission = prepareCameraPermission
        self.prepareFacecamRecording = prepareFacecamRecording
        self.startFacecamRecording = startFacecamRecording
        self.stopFacecamRecording = stopFacecamRecording
        self.cancelFacecamRecording = cancelFacecamRecording
        self.rememberScreenshot = rememberScreenshot ?? { outputURL in
            let _: PreparedFile = try service.call(
                "rememberScreenshot",
                params: ["path": outputURL.path],
                as: PreparedFile.self
            )
        }
        self.trashProjectFile = trashProjectFile ?? { projectURL in
            var trashedURL: NSURL?
            try FileManager.default.trashItem(at: projectURL, resultingItemURL: &trashedURL)
        }
        self.forgetProject = forgetProject ?? { path in
            let _: ForgetProjectResult = try service.call(
                "forgetProject",
                params: ["path": path],
                as: ForgetProjectResult.self
            )
        }
        self.loadBackendSnapshot = loadBackendSnapshot ?? {
            try service.call("backendSnapshot", as: BackendSnapshot.self)
        }
        self.registerImportedMedia = registerImportedMedia ?? { kind, path, editorStateData in
            let title = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            if let projects = try? service.call("listProjects", as: [ProjectSummary].self),
               let existing = projects.first(where: { project in
                   guard let mediaPath = project.mediaPath,
                         FileManager.default.fileExists(atPath: project.path) else {
                       return false
                   }
                   return canonicalMediaIdentity(for: URL(fileURLWithPath: mediaPath))
                       == canonicalMediaIdentity(for: URL(fileURLWithPath: path))
               }) {
                return existing
            }
            let editorState = (try? JSONSerialization.jsonObject(with: editorStateData)) ?? [:]
            switch kind {
            case .video:
                return try service.call(
                    "registerRecording",
                    params: [
                        "path": path,
                        "sourceName": "Imported Recording",
                        "title": title,
                        "editorState": editorState
                    ],
                    as: ProjectSummary.self
                )
            case .screenshot:
                return try service.call(
                    "registerScreenshot",
                    params: [
                        "path": path,
                        "sourceName": "Imported Screenshot",
                        "title": title,
                        "editorState": editorState
                    ],
                    as: ProjectSummary.self
                )
            }
        }
        self.registerCapturedMedia = registerCapturedMedia ?? { method, paramsData in
            try service.call(method, paramsData: paramsData, as: ProjectSummary.self)
        }
        self.prepareRecordingFilePath = prepareRecordingFilePath ?? { fileName in
            try service.call(
                "prepareRecordingFile",
                params: ["fileName": fileName],
                as: PreparedFile.self
            )
        }
        self.runRecordingCountdown = runRecordingCountdown ?? { [countdownOverlayController] source in
            try await countdownOverlayController.run(for: source)
        }
        self.countdownOverlayController.onCancel = { [weak self] in
            self?.cancelCountdownRecording()
        }
        appShell.configure(
            refreshBackend: { [weak self] in
                self?.refreshBackendState()
            },
            emitWindowCommand: { _ in },
            configureWorkspace: { [weak self] workspace in
                self?.configureEditorWorkspace(workspace)
            }
        )
        captureMachine.configure(
            transitionHandler: { [weak self] transition in
                guard let self else { return }
                self.captureState = transition.state
                self.captureOptions.send(.availabilityChanged(self.canChangeRecordingOptions))
                if let message = transition.statusMessage {
                    self.statusMessage = message
                }
            },
            effectHandlers: CaptureEffectHandlers(
                showHUD: { [weak self] in
                    self?.requestWindow(.showHUD)
                },
                hideHUD: { [weak self] in
                    self?.requestWindow(.hideHUD)
                },
                closeCaptureSetup: { [weak self] in
                    self?.requestWindow(.closeCaptureSetup)
                },
                showSourceSelector: { [weak self] in
                    self?.requestWindow(.showSourceSelector)
                },
                showRecordingSetup: { [weak self] kind in
                    self?.requestWindow(kind == .display ? .showScreenRecordingSetup : .showRecordingSetup)
                },
                dismissScreenSelection: { [weak self] in
                    self?.screenSelectionPresenter.dismiss()
                },
                dismissCaptureWindows: { [weak self] in
                    self?.requestWindow(.hideRecordingSetup)
                },
                hideAppWindowsForCapture: { [weak self] in
                    self?.areaSelectionPresenter.dismiss()
                    self?.requestWindow(.hideAppWindowsForCapture)
                },
                focusActiveCaptureWindow: { [weak self] in
                    self?.focusActiveCaptureWindow()
                },
                flashDisplay: { [weak self] source in
                    self?.flashDisplay(for: source)
                },
                cancelRecordingStart: { [weak self] in
                    self?.countdownOverlayController.dismiss()
                },
                cancelScreenshotCapture: {},
                prepareRecordingFile: { [weak self] source in
                    self?.prepareRecordingFile(for: source)
                },
                runRecordingStart: { [weak self] source, outputURL in
                    await self?.runRecordingStartFlow(source: source, outputURL: outputURL)
                },
                stopRecording: { [weak self] source in
                    await self?.runRecordingStopFlow(source: source)
                },
                runScreenshotCapture: { [weak self] source in
                    await self?.runScreenshotCapture(source: source)
                }
            )
        )
        captureOptions.configure(
            refreshDevices: { [weak self] in
                guard let self else { return ([], []) }
                let microphones = self.captureDeviceProvider.devices(for: .audio)
                let cameras = self.captureDeviceProvider.devices(for: .video)
                return (microphones, cameras)
            },
            requestWindow: { [weak self] action in
                self?.requestWindow(action)
            },
            setStatusMessage: { [weak self] message in
                self?.statusMessage = message
            },
            stateWillChange: { [weak self] in
                self?.objectWillChange.send()
            }
        )
        setCaptureStateMirror(captureState.withPresentation(.hidden))
        NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasConnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.captureOptions.send(.refreshDevicesRequested)
            }
        }
        NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.captureOptions.send(.refreshDevicesRequested)
            }
        }
        appShell.onboarding.configure(
            currentPermissions: { [weak self] in
                guard let self else { return (.requestAvailable, .requestAvailable) }
                return (
                    self.screenRecordingPermission.currentState(),
                    self.accessibilityPermission.currentState()
                )
            },
            currentMediaPermissions: { [weak self] in
                guard let self else { return (.undetermined, .undetermined) }
                return self.onboardingMediaPermissionStates()
            },
            requestScreenPermission: { [weak self] in
                self?.requestScreenRecordingPermission() ?? .promptAlreadyShown
            },
            requestAccessibilityPermission: { [weak self] in
                self?.requestAccessibilityPermission() ?? .promptAlreadyShown
            },
            requestMicrophonePermission: { completion in
                Task { @MainActor in
                    let granted = await AVCaptureDevice.requestAccess(for: .audio)
                    completion(granted)
                }
            },
            requestCameraPermission: { completion in
                Task { @MainActor in
                    let granted = await AVCaptureDevice.requestAccess(for: .video)
                    completion(granted)
                }
            },
            openScreenRecordingSettings: { [weak self] in
                self?.openPrivacySettings()
            },
            openAccessibilitySettings: { [weak self] in
                self?.openAccessibilitySettings()
            },
            openMicrophoneSettings: { [weak self] in
                self?.openMicrophoneSettings()
            },
            openCameraSettings: { [weak self] in
                self?.openCameraSettings()
            },
            persistStep: { [weak self] step in
                self?.onboardingStore.setSavedStep(step)
            },
            relaunchApp: { [weak self] in
                self?.relaunchApplication()
            },
            startFirstRecording: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.beginCapture(.recording)
                }
            },
            completeOnboarding: { [weak self] in
                self?.persistCompletedOnboarding() ?? false
            },
            stateWillChange: { [weak self] in
                self?.objectWillChange.send()
            }
        )
        appShell.settings.configure(
            refreshService: { [weak self] in
                self?.refreshBackendState()
            },
            persistAutoZoomPreference: { [weak self] value in
                self?.recordingPreferences.setCreatesZoomsAutomatically(value)
            },
            persistAutoZoomMaximumDepth: { [weak self] value in
                self?.recordingPreferences.setAutoZoomMaximumDepth(value)
            },
            persistAutoZoomAnimationPreset: { [weak self] preset in
                self?.recordingPreferences.setAutoZoomAnimationPreset(preset)
            },
            persistScreenshotAfterCapture: { [weak self] value in self?.recordingPreferences.setScreenshotAfterCapture(value) },
            persistAdjustsAreaBeforeCapture: { [weak self] value in self?.recordingPreferences.setAdjustsAreaBeforeCapture(value) },
            retryShortcutRegistration: { [weak self] in self?.shortcutRegistrationRetryGeneration += 1 },
            persistShortcuts: { [weak self] shortcuts in
                self?.recordingPreferences.setShortcuts(shortcuts)
                self?.shortcutPreferences = shortcuts
                self?.objectWillChange.send()
            },
            setShortcutRecorderActive: { [weak self] isActive in
                self?.setShortcutRecorderActive(isActive)
            },
            openFolder: { [weak self] path in
                self?.openPath(path)
            },
            openScreenRecordingSettings: { [weak self] in
                self?.openPrivacySettings()
            },
            openAccessibilitySettings: { [weak self] in
                self?.openAccessibilitySettings()
            },
            showOnboarding: { [weak self] in
                self?.showOnboarding()
            },
            stateWillChange: { [weak self] in
                self?.objectWillChange.send()
            }
        )
        self.shortcutPreferences = preferences.shortcuts
        appShell.settings.send(.autoZoomPreferenceSynced(preferences.createsZoomsAutomatically))
        appShell.settings.send(.autoZoomMaximumDepthSynced(preferences.autoZoomMaximumDepth))
        appShell.settings.send(.autoZoomAnimationPresetSynced(preferences.autoZoomAnimationPreset))
        appShell.settings.send(.shortcutsSynced(preferences.shortcuts))
        appShell.settings.send(.capturePreferencesSynced(preferences.screenshotAfterCapture, preferences.adjustsAreaBeforeCapture))
        refreshOnboardingPermissionStates()
        syncAppShellMirror()
        dispatch(.restoreSetup(
            storedCaptureSetup.mode,
            nil,
            preferredSourceKind: storedCaptureSetup.preferredSourceKind
        ))
        NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasConnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshCaptureDevices() }
        }
        NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshCaptureDevices() }
        }
    }

    private func configureEditorWorkspace(_ workspace: EditorWorkspaceDriver) {
        workspace.configure(
            setAppSection: { [weak self] section in
                self?.selectedSection = section
            },
            setStatusMessage: { [weak self] message in
                self?.statusMessage = message
            }
        )
        workspace.screenshot.configureAppearancePersistence { [weak self] preferences in
            self?.editorAppearancePreferencesStore.saveScreenshot(preferences)
        }
        workspace.video.configureAppearancePersistence { [weak self] preferences in
            self?.editorAppearancePreferencesStore.saveVideo(preferences)
        }
        workspace.videoExport.configure(
            renderVideo: { sourceURL, targetURL, options, cancellationToken, edits, progressHandler in
                try await VideoExportRenderer.export(
                    sourceURL: sourceURL,
                    targetURL: targetURL,
                    options: options,
                    cancellationToken: cancellationToken,
                    edits: edits,
                    progressHandler: progressHandler
                )
            },
            temporaryURL: { [weak self] options in
                self?.temporaryVideoExportURL(options: options)
                    ?? FileManager.default.temporaryDirectory
                        .appendingPathComponent("open-recorder-export-\(UUID().uuidString)")
                        .appendingPathExtension(options.format.fileExtension)
            },
            saveDestination: { [weak self] sourceURL, options in
                self?.videoExportSaveDestination(sourceURL: sourceURL, options: options)
            },
            copyFile: { sourceURL, targetURL in
                try ExportFileSafety.install(source: sourceURL, destination: targetURL)
            },
            deleteFile: { url in
                try? FileManager.default.removeItem(at: url)
            },
            revealFile: { url in
                NSWorkspace.shared.activateFileViewerSelecting([url])
            },
            setStatusMessage: { [weak workspace] message in
                guard let workspace else { return }
                workspace.send(.statusUpdated(EditorWorkspaceStatus(
                    message: message,
                    severity: workspace.videoExport.state.phase.editorWorkspaceStatusSeverity
                )))
            }
        )
    }

    private func newScreenshotEditorState() -> ScreenshotEditorState {
        editorAppearancePreferencesStore.loadScreenshot().applying(to: .default)
    }

    private func newVideoEditorState(recordingSession: RecordingSession? = nil) -> ProjectVideoEditorState {
        var state = editorAppearancePreferencesStore.loadVideo().applying(to: .default)
        state.cursorOverlay.isVisible = recordingSession?.showCursorOverlay ?? showCursor
        if recordingSession?.hasRecordedCamera == true {
            state.facecamSettings = (recordingSession?.facecamSettings
                ?? defaultFacecamSettings(enabled: true))
                .clamped
        } else {
            state.facecamSettings = nil
        }
        return state
    }

    private func newProjectEditorState(for kind: EditorMediaKind) -> ProjectEditorState {
        switch kind {
        case .video:
            ProjectEditorState(video: newVideoEditorState())
        case .screenshot:
            ProjectEditorState(screenshot: newScreenshotEditorState())
        }
    }

    func prepareForTermination() async -> Bool {
        guard !isTerminationPending else { return false }
        guard !hasActiveCaptureWork else {
            statusMessage = "Finish or cancel the current capture before quitting."
            focusActiveCaptureWindow()
            return false
        }
        isTerminationPending = true

        while !mediaImportTasksByPath.isEmpty {
            do {
                try await Task.sleep(for: .milliseconds(20))
            } catch {
                isTerminationPending = false
                return false
            }
            guard !hasActiveCaptureWork else {
                isTerminationPending = false
                statusMessage = "Finish or cancel the current capture before quitting."
                focusActiveCaptureWindow()
                return false
            }
        }

        let canTerminate = await appShell.prepareForTermination()
        guard canTerminate else {
            isTerminationPending = false
            requestWindow(
                .showStudio,
                editorSession: appShell.terminationBlockingEditorSession
            )
            return false
        }
        guard !hasActiveCaptureWork,
              mediaImportTasksByPath.isEmpty else {
            isTerminationPending = false
            statusMessage = "Finish or cancel the current capture before quitting."
            focusActiveCaptureWindow()
            return false
        }
        // Keep mutations gated after the final fixed-point check. The app delegate
        // immediately replies to AppKit and the process terminates from this state.
        return true
    }

    private var hasActiveCaptureWork: Bool {
        if capture.isRecording || isCapturePreflightRunning {
            return true
        }
        switch captureState.phase {
        case .countingDownRecording, .startingRecording, .recording, .stoppingRecording, .capturingScreenshot:
            return true
        case .idle, .setup, .sourceSelecting, .choosingMode, .choosingSourceType, .screenSelecting, .selectingSource, .ready, .areaSelecting:
            return false
        }
    }

    private func rejectActionWhileTerminationIsPending() -> Bool {
        guard isTerminationPending else { return false }
        statusMessage = "Open Recorder is finishing pending work before quitting."
        return true
    }

    var captureMode: CaptureMode {
        captureState.mode ?? .recording
    }

    var hudState: HUDState {
        captureState
    }

    var selectedSource: CaptureSource? {
        captureState.source
    }

    var preferredSourceSelectorKind: CaptureSourceKind? {
        captureState.preferredSourceKind ?? captureState.source?.kind
    }

    var recordingPhase: RecordingPhase {
        captureState.recordingPhase
    }

    func setCaptureStateForTesting(_ state: CaptureState) {
        setCaptureStateMirror(state)
    }

    private func setCaptureStateMirror(_ state: CaptureState) {
        captureMachine.setStateForTesting(state)
        captureState = state
        captureOptions.send(.availabilityChanged(canChangeRecordingOptions))
    }

    private func sendAppShell(_ event: AppShellEvent) {
        let previousCommandID = appShell.state.windowCommand?.id
        appShell.send(event)
        syncAppShellMirror()
        if let command = appShell.state.windowCommand,
           command.id != previousCommandID {
            nativeWindowCommandHandler(command)
        }
    }

    private func syncAppShellMirror() {
        objectWillChange.send()
    }

    var captureFlow: CaptureFlow {
        captureState.captureFlow
    }

    var isHUDVisible: Bool {
        captureState.presentation.isVisible
    }

    var canShowCaptureUI: Bool {
        captureState.canShowCaptureUI
    }

    var canChangeRecordingOptions: Bool {
        !isCapturePreflightRunning &&
            captureState.canChangeRecordingOptions(runtimeIsRecording: capture.isRecording)
    }

    func bootstrap() {
        presentOnboardingIfNeeded()
        refreshCaptureDevices()
        Task { await refreshSources() }
        sendAppShell(.bootstrapRequested)
    }

    var canContinueOnboarding: Bool {
        appShell.onboarding.state.canContinue
    }

    func refreshOnboardingPermissionStates() {
        appShell.onboarding.send(.permissionsRefreshed(
            screen: screenRecordingPermission.currentState(),
            accessibility: accessibilityPermission.currentState()
        ))
        let media = onboardingMediaPermissionStates()
        appShell.onboarding.send(.mediaPermissionsRefreshed(microphone: media.microphone, camera: media.camera))
    }

    private func onboardingMediaPermissionStates() -> (microphone: OnboardingMediaPermissionState, camera: OnboardingMediaPermissionState) {
        (onboardingMediaPermissionState(for: .audio), onboardingMediaPermissionState(for: .video))
    }

    private func onboardingMediaPermissionState(for mediaType: AVMediaType) -> OnboardingMediaPermissionState {
        switch AVCaptureDevice.authorizationStatus(for: mediaType) {
        case .authorized:
            .granted
        case .notDetermined:
            .undetermined
        case .denied, .restricted:
            .denied
        @unknown default:
            .denied
        }
    }

    /// Starts a fresh copy of the app once this process has exited, then quits.
    /// macOS often applies a new Screen Recording grant only to a new process.
    func relaunchApplication() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$0\"",
            Bundle.main.bundlePath,
            String(ProcessInfo.processInfo.processIdentifier)
        ]
        do {
            try process.run()
        } catch {
            statusMessage = "Couldn't relaunch Open Recorder. Quit and reopen it to finish setup."
            return
        }
        NSApp.terminate(nil)
    }

    func presentOnboardingIfNeeded() {
        guard !onboardingStore.isCompleted() else {
            return
        }
        showOnboarding()
    }

    func showOnboarding() {
        refreshOnboardingPermissionStates()
        appShell.onboarding.send(.stepRestored(onboardingStore.savedStep() ?? .welcome))
        setCaptureStateMirror(captureState.withPresentation(.hidden))
        requestWindow(.showOnboarding)
    }

    @discardableResult
    func requestOnboardingScreenRecordingPermission() -> ScreenRecordingPermissionRequestOutcome {
        let outcome = requestScreenRecordingPermission()
        appShell.onboarding.send(.screenPermissionRequested(outcome))
        return outcome
    }

    private func requestScreenRecordingPermission() -> ScreenRecordingPermissionRequestOutcome {
        switch screenRecordingPermission.currentState() {
        case .granted:
            return .granted
        case .requestAvailable:
            return screenRecordingPermission.requestGrant()
        case .requestAlreadyShown:
            return .promptAlreadyShown
        }
    }

    @discardableResult
    func requestOnboardingAccessibilityPermission() -> AccessibilityPermissionRequestOutcome {
        let outcome = requestAccessibilityPermission()
        appShell.onboarding.send(.accessibilityPermissionRequested(outcome))
        return outcome
    }

    private func requestAccessibilityPermission() -> AccessibilityPermissionRequestOutcome {
        switch accessibilityPermission.currentState() {
        case .granted:
            return .granted
        case .requestAvailable:
            return accessibilityPermission.requestGrant()
        case .requestAlreadyShown:
            return .promptAlreadyShown
        }
    }

    @discardableResult
    func completeOnboarding() -> Bool {
        refreshOnboardingPermissionStates()
        let canComplete = canContinueOnboarding
        appShell.onboarding.send(.continueRequested)
        return canComplete
    }

    private func persistCompletedOnboarding() -> Bool {
        onboardingStore.setCompleted(true)
        onboardingStore.setSavedStep(nil)
        statusMessage = "Ready"
        setCaptureStateMirror(captureState.withPresentation(.visible))
        requestWindow(.finishOnboarding)
        return true
    }

    @discardableResult
    func refreshBackendState() -> Task<Bool, Never> {
        backendRefreshGeneration += 1
        let generation = backendRefreshGeneration
        let projectVersionAtStart = projectMutationVersion
        backendRefreshTask?.cancel()
        sendAppShell(.backendRefreshStarted)
        appShell.settings.send(.serviceRefreshStarted)

        let loadBackendSnapshot = loadBackendSnapshot
        let load = Task.detached(priority: .userInitiated) {
            do {
                return BackendLoadOutcome.success(try await loadBackendSnapshot())
            } catch {
                return BackendLoadOutcome.failure(error.localizedDescription)
            }
        }
        let task = Task { [weak self] in
            let outcome = await load.value

            guard !Task.isCancelled,
                  let self,
                  generation == self.backendRefreshGeneration else {
                return false
            }

            switch outcome {
            case .success(let snapshot):
                self.locallyPersistedProjectPaths.subtract(snapshot.projects.map(\.path))
                let projects = self.projectsMergingConcurrentMutations(
                    into: snapshot.projects,
                    since: projectVersionAtStart
                )
                self.sendAppShell(.backendRefreshed(
                    paths: snapshot.paths,
                    projects: projects,
                    health: snapshot.health
                ))
                self.projectMutationVersionsByPath = self.projectMutationVersionsByPath.filter {
                    $0.value > projectVersionAtStart
                }
                self.appShell.settings.send(.serviceRefreshSucceeded)
                return true
            case .failure(let message):
                self.sendAppShell(.backendRefreshFailed(message))
                self.appShell.settings.send(.serviceRefreshFailed(message))
                return false
            }
        }
        backendRefreshTask = task
        return task
    }

    func reloadSources() {
        Task {
            await refreshSources()
        }
    }

    func reloadSourcesForPreview() {
        Task {
            await refreshSources(requestScreenRecordingPermission: true)
        }
    }

    func refreshSources(requestScreenRecordingPermission: Bool = false, restoresSelection: Bool = true) async {
        sourceRefreshGeneration += 1
        let generation = sourceRefreshGeneration
        await capture.reloadSources(requestScreenRecordingPermission: requestScreenRecordingPermission)
        guard !Task.isCancelled, generation == sourceRefreshGeneration, restoresSelection else { return }

        if let selectedSource {
            let resolved = resolveSelection(previous: selectedSource, in: capture.sources)
                ?? capture.sources.first(where: { $0.kind == .display })
                ?? capture.sources.first
            dispatch(.refreshSelectedSource(resolved))
        } else if !hasAttemptedStoredCaptureSetupRestore {
            hasAttemptedStoredCaptureSetupRestore = true
            let restoredSource = storedCaptureSetup.sourceReference?.resolve(
                in: capture.sources,
                displayFrames: NSScreen.captureDisplayFramesByID
            ) ?? capture.sources.first(where: { $0.kind == .display }) ?? capture.sources.first
            dispatch(.restoreSetup(
                storedCaptureSetup.mode,
                restoredSource,
                preferredSourceKind: storedCaptureSetup.preferredSourceKind
            ))
            if let restoredSource, isHUDVisible {
                dispatch(.selectSource(restoredSource))
            }
        } else if let defaultSource = capture.sources.first(where: { $0.kind == .display }) ?? capture.sources.first {
            dispatch(.restoreSetup(
                captureMode,
                defaultSource,
                preferredSourceKind: defaultSource.kind
            ))
        }
    }

    private func resolveSelection(previous: CaptureSource?, in sources: [CaptureSource]) -> CaptureSource? {
        guard let previous else {
            return nil
        }
        if previous.kind == .area {
            return previous
        }
        if let match = sources.first(where: { matchesIdentity($0, previous) }) {
            return match
        }
        return nil
    }

    private func matchesIdentity(_ candidate: CaptureSource, _ reference: CaptureSource) -> Bool {
        guard candidate.kind == reference.kind else {
            return false
        }
        switch candidate.kind {
        case .display:
            if let candidateID = candidate.displayID, let referenceID = reference.displayID {
                return candidateID == referenceID
            }
            return candidate.id == reference.id
        case .window:
            if candidate.windowID != nil || reference.windowID != nil {
                return candidate.windowID == reference.windowID
                    && candidate.ownerBundleID == reference.ownerBundleID
            }
            if let bundleID = reference.ownerBundleID,
               candidate.ownerBundleID == bundleID,
               candidate.name == reference.name,
               !candidate.name.isEmpty {
                return true
            }
            return false
        case .area:
            return candidate.id == reference.id
        }
    }

    private func persistCaptureSetup(source: CaptureSource) {
        storedCaptureSetup.mode = captureMode
        storedCaptureSetup.preferredSourceKind = source.kind
        storedCaptureSetup.sourceReference = CaptureSourceReference(source: source)
        saveCaptureSetupPreferences()
    }

    private func saveCaptureSetupPreferences() {
        captureSetupPreferencesStore.save(storedCaptureSetup)
    }

    private func isRecordingSetup(for source: CaptureSource? = nil) -> Bool {
        let isSetupPhase: Bool
        switch captureState.phase {
        case .setup(.recording), .ready(.recording, _):
            isSetupPhase = true
        default:
            isSetupPhase = false
        }
        guard isSetupPhase, let currentSource = captureState.source else { return false }
        return source == nil || currentSource.id == source?.id
    }

    @discardableResult
    private func dispatch(_ event: CaptureEvent) -> CaptureTransition {
        captureMachine.send(event)
    }

    private func prepareRecordingFile(for source: CaptureSource) {
        recordingFilePreparationTask?.cancel()
        statusMessage = "Preparing recording…"
        let fileName = timestampedFileName(prefix: "recording", extension: "mp4")
        let prepareRecordingFilePath = prepareRecordingFilePath
        recordingFilePreparationTask = Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                do {
                    let prepared = try prepareRecordingFilePath(fileName)
                    return RecordingFilePreparationOutcome.success(URL(fileURLWithPath: prepared.path))
                } catch {
                    return RecordingFilePreparationOutcome.failure(error.localizedDescription)
                }
            }.value

            guard !Task.isCancelled, let self else { return }
            self.recordingFilePreparationTask = nil
            self.isCapturePreflightRunning = false
            self.captureOptions.send(.availabilityChanged(self.canChangeRecordingOptions))
            guard self.isRecordingSetup(for: source) else {
                self.pendingRecordingOptions = nil
                return
            }
            switch outcome {
            case .success(let outputURL):
                self.dispatch(.recordingFilePrepared(source, outputURL))
            case .failure(let message):
                self.pendingRecordingOptions = nil
                self.dispatch(.recordingFilePreparationFailed(source, message: message))
            }
        }
    }

    var canStartNewCapture: Bool {
        captureState.canStartNewCapture(runtimeIsRecording: capture.isRecording)
    }

    func beginCapture(_ mode: CaptureMode) {
        guard !rejectActionWhileTerminationIsPending() else { return }
        let transition = dispatch(.beginCapture(mode, runtimeIsRecording: capture.isRecording))
        guard transition.state.mode == mode else { return }
        storedCaptureSetup.mode = mode
        saveCaptureSetupPreferences()
    }

    func setCaptureMode(_ mode: CaptureMode) {
        guard !rejectActionWhileTerminationIsPending() else { return }
        invalidateQuickTargetSelection()
        dispatch(.setCaptureMode(mode))
        storedCaptureSetup.mode = mode
        saveCaptureSetupPreferences()
    }

    func selectSource(_ source: CaptureSource) {
        invalidateQuickTargetSelection()
        let shouldCaptureImmediately = captureMode == .screenshot
        dispatch(.selectSource(source))
        persistCaptureSetup(source: source)
        if shouldCaptureImmediately {
            takeScreenshot()
        }
    }

    func selectInteractiveAreaSource(area: CaptureArea? = nil) {
        dispatch(.selectSource(interactiveAreaSource(area: area)))
    }

    private func interactiveAreaSource(area: CaptureArea? = nil) -> CaptureSource {
        CaptureSource(
            id: "area:interactive",
            kind: .area,
            name: "Selected Area",
            subtitle: area.map { "\($0.width) x \($0.height)" } ?? "Draw area when capture starts",
            displayIndex: nil,
            displayID: area?.displayID,
            windowID: nil,
            area: area,
            thumbnailData: nil
        )
    }

    func chooseSourceType(_ sourceType: CaptureSourceType) {
        switch sourceType {
        case .screen:
            requestSourceSelector(kind: .display)
        case .window:
            requestSourceSelector(kind: .window)
        case .area:
            requestSourceSelector(kind: .area)
        }
    }

    func requestSourceSelector(kind: CaptureSourceKind? = nil) {
        invalidateQuickTargetSelection()
        dispatch(.requestSourceSelector(kind))
    }

    func cancelSourceSelection() {
        dispatch(.cancelSourceSelection)
        requestWindow(.closeSourceSelector)
    }

    func requestScreenSelection() {
        dispatch(.requestScreenSelection)
        presentCurrentScreenSelection()
    }

    func completeScreenSelection(_ source: CaptureSource) {
        dispatch(.completeScreenSelection(source))
    }

    func cancelScreenSelection(message: String? = nil) {
        dispatch(.cancelScreenSelection(message: message))
    }

    private func presentCurrentScreenSelection() {
        guard case .screenSelecting(let mode) = captureState.phase else {
            return
        }

        let currentDisplaySources = capture.sources.filter { $0.kind == .display }
        guard currentDisplaySources.isEmpty else {
            presentScreenSelection(displaySources: currentDisplaySources, mode: mode)
            return
        }

        Task { [weak self] in
            guard let self else { return }
            await self.refreshSources(requestScreenRecordingPermission: true)
            let displaySources = self.capture.sources.filter { $0.kind == .display }
            self.presentScreenSelection(displaySources: displaySources, mode: mode)
        }
    }

    private func presentScreenSelection(displaySources: [CaptureSource], mode: CaptureMode) {
        guard case .screenSelecting(let activeMode) = captureState.phase,
              activeMode == mode else {
            return
        }

        guard !displaySources.isEmpty else {
            cancelScreenSelection(message: "No screens available.")
            return
        }

        screenSelectionPresenter.present(
            displaySources: displaySources,
            onSelect: { [weak self] source in
                self?.completeScreenSelection(source)
            },
            onCancel: { [weak self] in
                self?.cancelScreenSelection()
            }
        )
    }

    func requestInteractiveAreaSelection() {
        guard !rejectActionWhileTerminationIsPending() else { return }
        invalidateQuickTargetSelection()
        if captureMode == .screenshot,
           !ensureScreenRecordingPermissionForCapture() {
            showHUD()
            return
        }
        dispatch(.requestInteractiveAreaSelection)
        presentInteractiveAreaSelection()
    }

    private func presentInteractiveAreaSelection() {
        areaSelectionPresenter.adjustsSelectionBeforeCapture = recordingPreferences.load().adjustsAreaBeforeCapture
        areaSelectionPresenter.present(
            mode: captureMode,
            onSelect: { [weak self] area in
                self?.completeInteractiveAreaSelection(area)
            },
            onCancel: { [weak self] in
                self?.cancelInteractiveAreaSelection()
            }
        )
    }

    func completeInteractiveAreaSelection(_ area: CaptureArea) {
        areaSelectionPresenter.dismiss()
        guard !rejectActionWhileTerminationIsPending() else { return }
        let source = interactiveAreaSource(area: area)
        let shouldCaptureScreenshotImmediately = captureMode == .screenshot
        let shouldRecordImmediately = captureMode == .recording && isDragRecordingPending
        isDragRecordingPending = false

        if captureMode == .screenshot,
           capture.screenRecordingPermissionState != .granted {
            dispatch(.completeInteractiveAreaSelection(source))
            persistCaptureSetup(source: source)
            showHUD()
            reportCaptureBlocker(.screenRecordingPermissionNeedsRestart)
            return
        }
        dispatch(.completeInteractiveAreaSelection(source))
        persistCaptureSetup(source: source)
        if shouldCaptureScreenshotImmediately {
            takeScreenshot()
        } else if shouldRecordImmediately {
            startRecording()
        }
    }

    func cancelInteractiveAreaSelection() {
        areaSelectionPresenter.dismiss()
        isDragRecordingPending = false
        dispatch(.cancelInteractiveAreaSelection)
    }

    func cancelCapture() {
        areaSelectionPresenter.dismiss()
        isDragRecordingPending = false
        invalidateQuickTargetSelection()
        capturePreflightGeneration += 1
        capturePreflightTask?.cancel()
        capturePreflightTask = nil
        recordingFilePreparationTask?.cancel()
        recordingFilePreparationTask = nil
        pendingRecordingOptions = nil
        isCapturePreflightRunning = false
        captureOptions.send(.availabilityChanged(canChangeRecordingOptions))
        dispatch(.cancelCapture)
    }

    @MainActor
    func triggerDeviceScreenshot() { prepareQuickCapture(mode: .screenshot, kind: .display) }

    @MainActor
    func triggerWindowScreenshot() { prepareQuickCapture(mode: .screenshot, kind: .window) }

    @MainActor
    func triggerDeviceScreenRecord() { prepareQuickCapture(mode: .recording, kind: .display) }

    @MainActor
    func triggerWindowScreenRecord() { prepareQuickCapture(mode: .recording, kind: .window) }

    @MainActor
    func triggerDragScreenshot() {
        guard canBeginShortcutCapture() else { return }
        cancelCapture()
        dispatch(.beginCapture(.screenshot, runtimeIsRecording: false))
        requestInteractiveAreaSelection()
    }

    @MainActor
    func triggerDragScreenRecord() {
        guard canBeginShortcutCapture() else { return }
        cancelCapture()
        dispatch(.beginCapture(.recording, runtimeIsRecording: false))
        // Every recording target goes through setup, so inputs can be reviewed before Record.
        isDragRecordingPending = false
        requestInteractiveAreaSelection()
    }

    private func canBeginShortcutCapture() -> Bool {
        guard !rejectActionWhileTerminationIsPending() else { return false }
        guard !capture.isRecording, recordingPhase == .idle else {
            statusMessage = "A recording is in progress. Use the Stop shortcut to finish it."
            return false
        }
        return ensureScreenRecordingPermissionForCapture()
    }

    private func prepareQuickCapture(mode: CaptureMode, kind: CaptureSourceKind) {
        // Preserve the invoking app/display before permissions or setup can activate our UI.
        let context = quickCaptureTargetContext()
        guard canBeginShortcutCapture() else { return }
        cancelCapture()
        dispatch(.beginCapture(mode, runtimeIsRecording: false))
        let generation = quickTargetGeneration
        if capture.sourceCatalogState == .loaded, let target = context.target(in: capture.sources, kind: kind) {
            selectSource(target)
            return
        }
        statusMessage = "Finding capture target…"
        quickTargetTask = Task { [weak self] in
            guard let self else { return }
            await refreshSources(requestScreenRecordingPermission: false, restoresSelection: false)
            guard !Task.isCancelled, generation == quickTargetGeneration,
                  recordingPhase == .idle, !isTerminationPending else { return }
            if let target = context.target(in: capture.sources, kind: kind) {
                selectSource(target)
            } else {
                requestSourceSelector(kind: kind)
                statusMessage = "Choose a \(kind == .window ? "window" : "display") to capture."
            }
            quickTargetTask = nil
        }
    }

    func syncShortcutRegistrationStates(_ states: [CaptureShortcutAction: CaptureShortcutRegistrationState]) {
        appShell.settings.send(.shortcutRegistrationStatesSynced(states))
    }

    private func invalidateQuickTargetSelection() {
        quickTargetGeneration += 1
        quickTargetTask?.cancel()
        quickTargetTask = nil
    }

    var hasQuickScreenshot: Bool { lastQuickScreenshotSession != nil }

    func editLastQuickScreenshot() {
        guard let session = lastQuickScreenshotSession, canStartNewCapture else { return }
        showEditor(for: session)
    }

    func updateShortcutPreferences(_ shortcuts: ShortcutPreferences) {
        self.shortcutPreferences = shortcuts
        self.recordingPreferences.setShortcuts(shortcuts)
        self.appShell.settings.send(.shortcutsSynced(shortcuts))
    }

    func setShortcutRecorderActive(_ isActive: Bool) {
        if isActive {
            shortcutRecorderActivationCount += 1
        } else {
            shortcutRecorderActivationCount = max(0, shortcutRecorderActivationCount - 1)
        }
        let nextIsActive = shortcutRecorderActivationCount > 0
        guard isShortcutRecorderActive != nextIsActive else { return }
        isShortcutRecorderActive = nextIsActive
    }

    func requestWindow(_ action: NativeWindowCommandAction, editorSession: EditorSession? = nil) {
        sendAppShell(.windowCommandRequested(action, editorSession: editorSession))
    }

    func installNativeWindowCommandHandler(_ handler: @escaping (NativeWindowCommand) -> Void) {
        nativeWindowCommandHandler = handler
        if let command = appShell.state.windowCommand {
            nativeWindowCommandHandler(command)
        }
    }

    func showHUD() {
        dispatch(.showHUD)
    }

    func hideHUD() {
        dispatch(.hideHUD)
    }

    func toggleHUDPresentation() {
        if hudState.presentation == .visible {
            hideHUD()
        } else {
            showHUD()
        }
    }

    func showEditor(for session: EditorSession) {
        facecamLog.notice("showEditor(for:) called url=\(session.url.lastPathComponent, privacy: .public)")
        dispatch(.showEditor)
        sendAppShell(.editorSessionShown(session))
    }

    var windowCommand: NativeWindowCommand? {
        appShell.state.windowCommand
    }

    func consumeWindowCommand(_ command: NativeWindowCommand?) -> NativeWindowCommand? {
        guard let command, appShell.state.windowCommand?.id == command.id else {
            return nil
        }
        sendAppShell(.windowCommandConsumed(command.id))
        return command
    }

    private func focusActiveCaptureWindow() {
        switch captureState.phase {
        case .sourceSelecting, .selectingSource:
            requestWindow(.showSourceSelector)
        case .ready(_, let source):
            if source.kind == .display {
                requestWindow(.showHUD)
            } else {
                requestWindow(.showSourceSelector)
            }
        case .areaSelecting:
            areaSelectionPresenter.focus()
        case .choosingSourceType:
            showHUD()
        case .screenSelecting:
            requestWindow(.showHUD)
        case .countingDownRecording, .startingRecording, .recording, .stoppingRecording, .capturingScreenshot:
            setCaptureStateMirror(captureState.withPresentation(.hidden))
        case .idle, .setup, .choosingMode:
            showHUD()
        }
    }

    func toggleRecordingShortcut() {
        guard !rejectActionWhileTerminationIsPending() else { return }
        switch captureState.phase {
        case .setup(.recording):
            if captureState.source == nil {
                showHUD()
                statusMessage = "Choose a capture source, then press Record."
            } else {
                startRecording()
            }
        case .ready(.recording, _):
            startRecording()
        case .countingDownRecording:
            cancelCountdownRecording()
        case .startingRecording:
            dispatch(.recordingStopRequested)
        case .recording:
            stopRecording()
        case .stoppingRecording:
            return
        case .idle,
             .setup,
             .sourceSelecting,
             .choosingMode,
             .choosingSourceType,
             .screenSelecting,
             .selectingSource,
             .ready,
             .areaSelecting,
             .capturingScreenshot:
            guard recordingPhase == .idle else { return }
            cancelCapture()
            beginCapture(.recording)
            showHUD()
        }
    }

    func startRecording() {
        guard !rejectActionWhileTerminationIsPending() else { return }
        guard !isCapturePreflightRunning,
              isRecordingSetup() else {
            return
        }

        capturePreflightTask?.cancel()
        capturePreflightGeneration += 1
        let generation = capturePreflightGeneration
        let options = currentCaptureOptions
        pendingRecordingOptions = options
        isCapturePreflightRunning = true
        captureOptions.send(.availabilityChanged(false))
        statusMessage = "Checking capture readiness…"
        capturePreflightTask = Task { [weak self] in
            guard let self else { return }
            guard self.ensureScreenRecordingPermissionForCapture() else {
                self.finishCapturePreflight(generation: generation)
                return
            }

            if self.captureState.source?.kind != .area {
                await self.refreshSources()
            }
            guard !Task.isCancelled, generation == self.capturePreflightGeneration else {
                self.finishCapturePreflight(generation: generation)
                return
            }

            guard await self.preparePermissions(for: options) else {
                self.finishCapturePreflight(generation: generation)
                return
            }
            guard !Task.isCancelled, generation == self.capturePreflightGeneration else {
                self.finishCapturePreflight(generation: generation)
                return
            }
            if options.includeMicrophone || options.includeCamera {
                await self.refreshCaptureDevicesForPreflight()
            }
            guard !Task.isCancelled, generation == self.capturePreflightGeneration else {
                self.finishCapturePreflight(generation: generation)
                return
            }

            let readiness = self.captureState.readiness(
                availableSources: self.sourcesForReadiness,
                screenRecordingPermissionState: self.capture.screenRecordingPermissionState,
                options: self.captureOptions.state,
                runtimeIsRecording: self.capture.isRecording,
                microphoneAuthorization: self.microphoneCaptureAuthorization,
                cameraAuthorization: self.cameraCaptureAuthorization
            )
            guard readiness.canCapture else {
                if let blocker = readiness.primaryBlocker {
                    self.reportCaptureBlocker(blocker)
                }
                self.finishCapturePreflight(generation: generation)
                return
            }

            guard generation == self.capturePreflightGeneration else { return }
            self.capturePreflightTask = nil
            self.dispatch(.recordingStartRequested)
        }
    }

    private func runRecordingStartFlow(source selectedSource: CaptureSource, outputURL: URL) async {
        var reachedCapture = false
        let setupID = UUID()
        do {
            var options = pendingRecordingOptions ?? currentCaptureOptions
            pendingRecordingOptions = nil
            cameraSetupID = options.includeCamera ? setupID : nil
            defer {
                // A camera can finish preparing after the editor replaced this
                // countdown. Release it only if a new setup hasn't claimed it.
                if cameraSetupID == setupID {
                    cameraSetupID = nil
                    if Task.isCancelled && !reachedCapture { cancelFacecam() }
                }
            }
            facecamLog.notice("runRecordingStartFlow: options.includeCamera=\(options.includeCamera, privacy: .public) deviceID=\(options.cameraDeviceID ?? "default", privacy: .public)")

            if !options.includeCamera, facecamRecorder.isPrepared || facecamRecorder.isRecording {
                // The camera toggle is off for this recording, but something else already
                // spun up a live session (a stray prewarm, a leftover from a previous
                // recording, etc). Never let a recording without includeCamera carry a
                // running camera session or a visible bubble into it.
                facecamLog.error("runRecordingStartFlow: camera was running despite includeCamera=false; forcing it off")
                cancelFacecam()
                requestWindow(.closeCameraBubble)
            }

            if options.includeCamera {
                do {
                    try await prepareFacecam(cameraDeviceID: options.cameraDeviceID)
                } catch {
                    try Task.checkCancellation()
                    facecamLog.error("prepareFacecam threw: \(error.localizedDescription, privacy: .public)")
                    captureOptions.send(.cameraDisabledForCaptureFailure)
                    // .cameraDisabledForCaptureFailure only flips the includeCamera flag —
                    // it doesn't tear down the camera session or close the bubble, so
                    // without this the camera light and preview stay on for a recording
                    // that silently has no facecam in it.
                    cancelFacecam()
                    requestWindow(.closeCameraBubble)
                    options.includeCamera = false
                    options.cameraDeviceID = nil
                    statusMessage = "Recording without facecam: \(error.localizedDescription)"
                }
            }

            try Task.checkCancellation()
            // The floating camera preview is useful while setting up a capture,
            // but it must be gone before the display stream starts. Some capture
            // paths cannot exclude an app-owned floating window, which would put
            // this preview into the screen video in addition to the real facecam
            // track and produce two cameras in the finished recording.
            requestWindow(.closeCameraBubble)
            try await runRecordingCountdown(selectedSource)
            try Task.checkCancellation()

            if !options.includeCamera, facecamRecorder.isPrepared || facecamRecorder.isRecording {
                // Same guard as above, repeated post-countdown: whatever is turning the
                // camera on without includeCamera has shown up mid-countdown before, so a
                // single check before the countdown isn't enough.
                facecamLog.error("post-countdown: camera was running despite includeCamera=false; forcing it off")
                cancelFacecam()
                requestWindow(.closeCameraBubble)
            }

            reachedCapture = true
            dispatch(.recordingStarting(selectedSource))

            activeFacecamURL = nil
            activeFacecamStartedAt = nil
            if options.includeCamera {
                let url = facecamOutputURL(for: outputURL)
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                let cameraDeviceID = options.cameraDeviceID
                do {
                    activeFacecamStartedAt = try await startFacecam(outputURL: url, cameraDeviceID: cameraDeviceID)
                    activeFacecamURL = url
                    facecamLog.notice("startFacecam succeeded, url=\(url.lastPathComponent, privacy: .public)")
                } catch {
                    try Task.checkCancellation()
                    facecamLog.error("startFacecam threw: \(error.localizedDescription, privacy: .public)")
                    captureOptions.send(.cameraDisabledForCaptureFailure)
                    cancelFacecam()
                    requestWindow(.closeCameraBubble)
                    options.includeCamera = false
                    options.cameraDeviceID = nil
                    try? FileManager.default.removeItem(at: url)
                    activeFacecamURL = nil
                    activeFacecamStartedAt = nil
                    statusMessage = "Recording without facecam: \(error.localizedDescription)"
                }
            }

            try Task.checkCancellation()
            cursorTelemetryRecorder.start(for: selectedSource)
            // Start audio feedback (click/keyboard sounds) if user has enabled them.
            let audioFeedback = CaptureAudioFeedback.shared
            let latestPrefs = recordingPreferences.load()
            audioFeedback.mouseClickSoundsEnabled = latestPrefs.mouseClickSoundsEnabled
            audioFeedback.keyboardSoundsEnabled = latestPrefs.keyboardSoundsEnabled
            audioFeedback.startMonitoring()
            let screenStartedAt = try await startRecordingCapture(selectedSource, outputURL, options)
            cursorTelemetryRecorder.alignStart(to: screenStartedAt)
            activeScreenStartedAt = screenStartedAt
            activeRecordingStartDate = screenStartedAt
            cameraRecordingEvents = []
            if options.includeCamera {
                let initialSettings = resolveFacecamSettingsForRecording(source: selectedSource)
                cameraRecordingEvents.append(CameraRecordingEvent(timestamp: 0.0, settings: initialSettings))
            }

            currentVideoURL = outputURL
            currentScreenshotURL = nil
            let shouldStopAfterStart: Bool
            if case .startingRecording(_, let stopRequested) = captureState.phase {
                shouldStopAfterStart = stopRequested
            } else {
                shouldStopAfterStart = false
            }
            let facecamStatusMessage = statusMessage.hasPrefix("Recording without facecam") ? statusMessage : nil
            dispatch(.recordingStarted(selectedSource))
            teleprompterOverlayController.show(script: teleprompterScript, for: selectedSource)
            if let facecamStatusMessage {
                statusMessage = facecamStatusMessage
            }
            if shouldStopAfterStart {
                stopRecording()
            }
        } catch {
            // A canceled countdown may already have been superseded by another
            // setup. Do not let its late completion tear down the new capture.
            if Task.isCancelled && !reachedCapture { return }
            CaptureAudioFeedback.shared.stopMonitoring()
            cursorTelemetryRecorder.stop()
            cancelFacecam()
            if let partialURL = activeFacecamURL {
                try? FileManager.default.removeItem(at: partialURL)
            }
            activeScreenStartedAt = nil
            activeRecordingStartDate = nil
            activeFacecamStartedAt = nil
            activeFacecamURL = nil
            if !Task.isCancelled {
                let message = error is CancellationError ? "Recording canceled." : error.localizedDescription
                restoreRecordingSetup(source: selectedSource, message: message)
            }
        }
    }

    private func cancelCountdownRecording() {
        guard case .countingDownRecording = captureState.phase else { return }
        dispatch(.recordingStopRequested)
    }

    private func restoreRecordingSetup(source: CaptureSource, message: String? = nil) {
        countdownOverlayController.dismiss()
        dispatch(.recordingRestored(source, message: message ?? statusMessage))
    }

    func stopRecording() {
        guard recordingPhase != .idle || capture.isRecording else {
            return
        }
        if recordingPhase == .idle, capture.isRecording {
            dispatch(.recordingStopping(captureState.source))
        } else {
            dispatch(.recordingStopRequested)
        }
    }

    func toggleTeleprompter() {
        guard let source = captureState.source ?? selectedSource else { return }
        teleprompterOverlayController.toggle(script: teleprompterScript, for: source)
    }

    private func runRecordingStopFlow(source: CaptureSource?) async {
        teleprompterOverlayController.dismiss()
        let performanceLog = Logger(subsystem: "dev.openrecorder.app", category: "RecordingLatency")
        let stopStart = ProcessInfo.processInfo.systemUptime
        let editorSessionAtStop = appShell.state.lastEditorSession?.id
        do {
            let capturedFacecamSettings = resolveFacecamSettingsForRecording(source: source)
            // Stop input collection immediately. Finalizing the screen MP4 can
            // take seconds and must not extend mouse, keyboard or camera capture.
            CaptureAudioFeedback.shared.stopMonitoring()
            let telemetry = cursorTelemetryRecorder.stop()
            async let stoppedCamera = stopFacecam()
            let saved = try await stopRecordingCapture()
            let outputURL = saved.url
            let captureStopped = ProcessInfo.processInfo.systemUptime
            async let savedTelemetry = telemetry?.save(to: CursorTelemetryRecorder.telemetryURL(for: outputURL))
            var warnings = saved.warnings
            var facecamURL: URL?
            do {
                facecamURL = try await stoppedCamera
            } catch {
                facecamLog.error("stopFacecam threw: \(error.localizedDescription, privacy: .public)")
            }
            if facecamURL == nil, let expected = activeFacecamURL {
                if await FacecamRecorder.isPlayableMovie(at: expected) {
                    facecamURL = expected
                } else {
                    warnings.append("Camera video could not be attached. Check \(expected.lastPathComponent) in the recording folder.")
                }
            }
            let cursorTelemetryURL = await savedTelemetry
            let telemetrySaved = ProcessInfo.processInfo.systemUptime
            if appShell.state.lastEditorSession?.id == editorSessionAtStop {
                currentVideoURL = outputURL
                currentScreenshotURL = nil
            }

            if FileManager.default.fileExists(atPath: outputURL.path) {
                let totalDuration = await videoDuration(for: outputURL)
                let cameraClips = (facecamURL != nil)
                    ? buildCameraClipsFromRecordingEvents(duration: totalDuration, fallback: capturedFacecamSettings)
                    : []
                let timelineEdits = await initialTimelineEdits(
                    duration: totalDuration,
                    telemetry: cursorTelemetryURL == nil ? nil : telemetry,
                    facecamSettings: capturedFacecamSettings,
                    cameraClips: cameraClips
                )
                let analysisFinished = ProcessInfo.processInfo.systemUptime
                let sourceName = source?.name ?? selectedSource?.name
                let recordingSession = RecordingSessionBuilder.build(
                    screenVideoURL: outputURL,
                    facecamURL: facecamURL,
                    facecamSettings: capturedFacecamSettings,
                    sourceName: sourceName,
                    showCursor: showCursor,
                    cursorTelemetryURL: cursorTelemetryURL,
                    screenStartedAt: activeScreenStartedAt,
                    facecamStartedAt: activeFacecamStartedAt
                )
                let initialVideoState = newVideoEditorState(recordingSession: recordingSession)
                let summary = await registerRecordingProject(
                    outputURL,
                    sourceName: sourceName,
                    timelineEdits: timelineEdits,
                    recordingSession: recordingSession,
                    videoEditorState: initialVideoState
                )
                let registered = ProcessInfo.processInfo.systemUptime
                let title = summary.summary?.title ?? outputURL.deletingPathExtension().lastPathComponent
                // Saving must finish, but a late analysis must not replace a project opened meanwhile.
                if appShell.state.lastEditorSession?.id == editorSessionAtStop {
                    showEditor(for: EditorSession(
                        kind: .video,
                        url: outputURL,
                        title: title,
                        projectPath: summary.summary?.path,
                        recordingSession: recordingSession,
                        timelineEditSnapshot: timelineEdits,
                        videoEditorState: initialVideoState
                    ))
                    let presented = ProcessInfo.processInfo.systemUptime
                    performanceLog.notice("Stop-to-editor dispatch: \(presented - stopStart)s; capture stop: \(captureStopped - stopStart)s; facecam/telemetry: \(telemetrySaved - captureStopped)s; duration/zoom: \(analysisFinished - telemetrySaved)s; registration: \(registered - analysisFinished)s; presentation dispatch: \(presented - registered)s")
                    if warnings.isEmpty {
                        if case .failed(let message) = summary {
                            statusMessage = "Saved \(title), but the editable project could not be created: \(message)"
                        } else {
                            statusMessage = "Saved \(title)"
                        }
                    }
                } else if case .stoppingRecording = captureState.phase {
                    dispatch(.recordingStopped(message: nil))
                }
                if !warnings.isEmpty {
                    if case .failed(let failure) = summary {
                        warnings.append("The editable project could not be created. \(failure)")
                    }
                    let message = warnings.joined(separator: "\n")
                    recordingNotice = RecordingNotice(editorID: lastEditorSession?.id, url: outputURL, message: message)
                    statusMessage = "Saved \(title). \(message)"
                }
            } else {
                dispatch(.recordingStopped(message: "Recording stopped before a file was written."))
            }
        } catch {
            dispatch(.recordingFailed(source, message: error.localizedDescription))
        }
        activeScreenStartedAt = nil
        activeRecordingStartDate = nil
        activeFacecamStartedAt = nil
        activeFacecamURL = nil
    }

    func takeScreenshot() {
        guard !rejectActionWhileTerminationIsPending() else { return }
        guard !capture.isRecording else {
            statusMessage = "Finish or cancel the current capture before starting another."
            focusActiveCaptureWindow()
            return
        }
        guard ensureScreenRecordingPermissionForCapture() else { return }
        let readiness = captureState.readiness(
            availableSources: sourcesForReadiness,
            screenRecordingPermissionState: capture.screenRecordingPermissionState,
            options: captureOptions.state,
            runtimeIsRecording: capture.isRecording,
            microphoneAuthorization: microphoneCaptureAuthorization,
            cameraAuthorization: cameraCaptureAuthorization,
            isChecking: capture.sourceCatalogState == .loading
        )
        guard readiness.canCapture else {
            if let blocker = readiness.primaryBlocker {
                reportCaptureBlocker(blocker)
            } else if readiness.isChecking {
                statusMessage = "Refreshing capture sources…"
            }
            return
        }
        dispatch(.screenshotRequested)
    }

    private func runScreenshotCapture(source selectedSource: CaptureSource) async {
        let afterCapture = recordingPreferences.load().screenshotAfterCapture
        do {
            if captureUIHideDelayNanoseconds > 0 {
                try await Task.sleep(nanoseconds: captureUIHideDelayNanoseconds)
            } else {
                await Task.yield()
            }
            try Task.checkCancellation()
            guard isActiveScreenshotCapture(for: selectedSource) else {
                throw CancellationError()
            }

            let ensuredPaths: AppPaths
            if let paths {
                ensuredPaths = paths
            } else {
                ensuredPaths = try await loadAppPaths()
            }
            try Task.checkCancellation()
            guard isActiveScreenshotCapture(for: selectedSource) else {
                throw CancellationError()
            }
            let outputURL = URL(fileURLWithPath: ensuredPaths.screenshotsDir)
                .appendingPathComponent(timestampedFileName(prefix: "screenshot", extension: "png"))
            try screenshotCapture(selectedSource, outputURL)
            try Task.checkCancellation()
            guard isActiveScreenshotCapture(for: selectedSource) else {
                throw CancellationError()
            }
            let initialScreenshotState = newScreenshotEditorState()
            let registration = await registerScreenshotProject(
                outputURL,
                sourceName: selectedSource.name,
                screenshotEditorState: initialScreenshotState
            )
            try Task.checkCancellation()
            guard isActiveScreenshotCapture(for: selectedSource) else {
                throw CancellationError()
            }
            currentScreenshotURL = outputURL
            currentVideoURL = nil
            let session = EditorSession(
                kind: .screenshot, url: outputURL, title: registration.summary?.title,
                projectPath: registration.summary?.path, screenshotEditorState: initialScreenshotState
            )
            if afterCapture == .edit {
                lastQuickScreenshotSession = nil
                showEditor(for: session)
            } else {
                lastQuickScreenshotSession = session
                if afterCapture == .copy { try copyCapturedScreenshot(outputURL) }
                dispatch(.screenshotSucceeded)
                statusMessage = afterCapture == .copy ? "Screenshot copied" : "Screenshot saved"
                showHUD()
                let message = statusMessage
                let generation = quickTargetGeneration
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    guard let self, generation == quickTargetGeneration, statusMessage == message, recordingPhase == .idle else { return }
                    hideHUD()
                }
            }
            if case .failed(let message) = registration {
                statusMessage = "Captured \(outputURL.lastPathComponent), but the editable project could not be created: \(message)"
            } else if afterCapture == .edit {
                statusMessage = "Captured \(outputURL.lastPathComponent)"
            }
            if registration.needsScreenshotIndexRetry {
                rememberScreenshotInBackground(outputURL)
            }
        } catch is CancellationError {
            if case .capturingScreenshot(let activeSource) = captureState.phase,
               activeSource.id == selectedSource.id {
                restoreScreenshotSetup(source: selectedSource, message: "Screenshot canceled.")
            }
        } catch {
            restoreScreenshotSetup(source: selectedSource, message: error.localizedDescription)
        }
    }

    private func restoreScreenshotSetup(source: CaptureSource, message: String) {
        dispatch(.screenshotRestored(source, message: message))
    }

    private func isActiveScreenshotCapture(for source: CaptureSource) -> Bool {
        if case .capturingScreenshot(let activeSource) = captureState.phase {
            return activeSource.id == source.id
        }
        return false
    }

    private func rememberScreenshotInBackground(_ outputURL: URL) {
        let rememberScreenshot = rememberScreenshot
        DispatchQueue.global(qos: .utility).async {
            try? rememberScreenshot(outputURL)
        }
    }

    private func loadAppPaths() async throws -> AppPaths {
        let service = service
        return try await Task.detached(priority: .utility) {
            try service.call("paths", as: AppPaths.self)
        }.value
    }

    private func registerScreenshotProject(
        _ outputURL: URL,
        sourceName: String?,
        screenshotEditorState: ScreenshotEditorState
    ) async -> CapturedProjectRegistrationOutcome {
        let title = outputURL.deletingPathExtension().lastPathComponent
        let editorState = ProjectEditorState(screenshot: screenshotEditorState)
        do {
            let params: [String: Any] = [
                "path": outputURL.path,
                "sourceName": sourceName ?? "Screenshot",
                "title": title,
                "editorState": jsonObject(for: editorState) ?? [:]
            ]
            let paramsData = try JSONSerialization.data(withJSONObject: params)
            let registerCapturedMedia = registerCapturedMedia
            let summary: ProjectSummary = try await Task.detached(priority: .utility) {
                try registerCapturedMedia("registerScreenshot", paramsData)
            }.value
            upsertProjectSummary(summary)
            return .indexed(summary)
        } catch let registrationError {
            return await persistCapturedProjectLocally(
                title: title,
                recordingURL: nil,
                screenshotURL: outputURL,
                sourceName: sourceName,
                editorState: editorState,
                recordingSession: nil,
                registrationError: registrationError
            )
        }
    }

    private func registerRecordingProject(
        _ outputURL: URL,
        sourceName: String?,
        timelineEdits: TimelineEditSnapshot,
        recordingSession: RecordingSession,
        videoEditorState: ProjectVideoEditorState
    ) async -> CapturedProjectRegistrationOutcome {
        let title = outputURL.deletingPathExtension().lastPathComponent
        let editorState = ProjectEditorState(timelineEdits: timelineEdits, video: videoEditorState)
        do {
            let params: [String: Any] = [
                "path": outputURL.path,
                "sourceName": sourceName ?? "Screen Recording",
                "title": title,
                "editorState": jsonObject(for: editorState) ?? [:],
                "recordingSession": jsonObject(for: recordingSession) ?? [:]
            ]
            let paramsData = try JSONSerialization.data(withJSONObject: params)
            let registerCapturedMedia = registerCapturedMedia
            let summary: ProjectSummary = try await Task.detached(priority: .utility) {
                try registerCapturedMedia("registerRecording", paramsData)
            }.value
            upsertProjectSummary(summary)
            return .indexed(summary)
        } catch let registrationError {
            return await persistCapturedProjectLocally(
                title: title,
                recordingURL: outputURL,
                screenshotURL: nil,
                sourceName: sourceName,
                editorState: editorState,
                recordingSession: recordingSession,
                registrationError: registrationError
            )
        }
    }

    private func persistCapturedProjectLocally(
        title: String,
        recordingURL: URL?,
        screenshotURL: URL?,
        sourceName: String?,
        editorState: ProjectEditorState,
        recordingSession: RecordingSession?,
        registrationError: Error
    ) async -> CapturedProjectRegistrationOutcome {
        let now = ISO8601DateFormatter().string(from: Date())
        let projectsDirectory: URL
        if let paths {
            projectsDirectory = URL(fileURLWithPath: paths.projectsDir, isDirectory: true)
        } else if let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first {
            projectsDirectory = applicationSupport
                .appendingPathComponent(AppVariant.storageDirectoryName, isDirectory: true)
                .appendingPathComponent("Projects", isDirectory: true)
        } else if let mediaURL = screenshotURL ?? recordingURL {
            projectsDirectory = mediaURL.deletingLastPathComponent()
        } else {
            return .failed(registrationError.localizedDescription)
        }
        let newProjectURL = projectsDirectory
            .appendingPathComponent("recovered-\(UUID().uuidString.lowercased())")
            .appendingPathExtension("openrecorder")
        let newRecoveryMarkerURL = newProjectURL.appendingPathExtension("recovery")
        let document = ProjectDocument(
            schemaVersion: 2,
            title: title,
            recordingPath: recordingURL?.path,
            screenshotPath: screenshotURL?.path,
            sourceName: sourceName,
            createdAt: now,
            updatedAt: now,
            editorState: editorState,
            recordingSession: recordingSession
        )

        let documentData: Data
        do {
            documentData = try JSONEncoder().encode(document)
        } catch {
            return .failed("\(registrationError.localizedDescription); local recovery failed: \(error.localizedDescription)")
        }

        let mediaURL = screenshotURL ?? recordingURL
        let targetMediaIdentity = mediaURL.map { canonicalMediaIdentity(for: $0) }
        let persistence = await Task.detached(priority: .utility) {
            do {
                try FileManager.default.createDirectory(
                    at: projectsDirectory,
                    withIntermediateDirectories: true
                )
                if let targetMediaIdentity,
                   let candidates = try? FileManager.default.contentsOfDirectory(
                       at: projectsDirectory,
                       includingPropertiesForKeys: nil,
                       options: [.skipsHiddenFiles]
                   ) {
                    for candidateURL in candidates {
                        guard candidateURL.pathExtension == "recovery" else { continue }
                        let candidateProjectURL = candidateURL.deletingPathExtension()
                        guard candidateProjectURL.pathExtension == "openrecorder",
                              let candidateData = try? Data(contentsOf: candidateProjectURL),
                              let candidateDocument = try? JSONDecoder().decode(
                                  ProjectDocument.self,
                                  from: candidateData
                              ),
                              let candidateMediaPath = candidateDocument.screenshotPath
                                  ?? candidateDocument.recordingPath,
                              canonicalMediaIdentity(for: URL(fileURLWithPath: candidateMediaPath))
                                  == targetMediaIdentity else {
                            continue
                        }
                        return LocalProjectPersistenceOutcome.success(
                            projectURL: candidateProjectURL.resolvingSymlinksInPath().standardizedFileURL,
                            projectData: candidateData
                        )
                    }
                }

                try Data().write(to: newRecoveryMarkerURL, options: .atomic)
                do {
                    try documentData.write(to: newProjectURL, options: .atomic)
                } catch {
                    try? FileManager.default.removeItem(at: newRecoveryMarkerURL)
                    throw error
                }
                return LocalProjectPersistenceOutcome.success(
                    projectURL: newProjectURL.resolvingSymlinksInPath().standardizedFileURL,
                    projectData: documentData
                )
            } catch {
                return LocalProjectPersistenceOutcome.failure(error.localizedDescription)
            }
        }.value

        switch persistence {
        case .success(let projectURL, let persistedData):
            guard let persistedDocument = try? JSONDecoder().decode(
                ProjectDocument.self,
                from: persistedData
            ) else {
                return .failed("\(registrationError.localizedDescription); local recovery project is invalid")
            }
            let summary = ProjectSummary(
                id: "project-local-\(projectURL.deletingPathExtension().lastPathComponent)",
                title: persistedDocument.title,
                path: projectURL.path,
                recordingPath: persistedDocument.recordingPath,
                screenshotPath: persistedDocument.screenshotPath,
                sourceName: persistedDocument.sourceName,
                createdAt: persistedDocument.createdAt,
                updatedAt: persistedDocument.updatedAt,
                lastOpenedAt: persistedDocument.updatedAt,
                missing: false,
                availability: .available
            )
            locallyPersistedProjectPaths.insert(summary.path)
            upsertProjectSummary(summary)
            return .locallyPersisted(summary)
        case .failure(let message):
            return .failed("\(registrationError.localizedDescription); local recovery failed: \(message)")
        }
    }

    @discardableResult
    func openProject(_ project: ProjectSummary) -> Task<Void, Never> {
        guard !rejectActionWhileTerminationIsPending() else { return Task {} }
        return openProjectFile(at: URL(fileURLWithPath: project.path))
    }

    func deleteProject(_ project: ProjectSummary) {
        let projectURL = URL(fileURLWithPath: project.path)
        do {
            if FileManager.default.fileExists(atPath: project.path) {
                try trashProjectFile(projectURL)
            }
            try forgetProject(project.path)
            locallyPersistedProjectPaths.remove(project.path)
            noteLocalProjectMutation(path: project.path)
            sendAppShell(.projectSummaryRemoved(path: project.path))
            statusMessage = "Deleted \(project.title)"
        } catch {
            statusMessage = "Could not delete \(project.title): \(error.localizedDescription)"
        }
    }

    func openProjectFile() {
        guard !rejectActionWhileTerminationIsPending() else { return }
        let panel = NSOpenPanel()
        if let projectType = UTType(filenameExtension: "openrecorder") {
            panel.allowedContentTypes = [projectType]
        }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let projectURL = panel.url else {
            return
        }

        openProjectFile(at: projectURL)
    }

    @discardableResult
    func openEditorFile(at url: URL) -> Task<Void, Never>? {
        guard !rejectActionWhileTerminationIsPending() else { return nil }
        if url.pathExtension.lowercased() == "openrecorder" {
            return openProjectFile(at: url)
        }

        let kind: EditorMediaKind
        if EditorMediaKind.screenshot.supports(url) {
            kind = .screenshot
        } else if EditorMediaKind.video.supports(url) {
            kind = .video
        } else {
            statusMessage = "Unsupported file: \(url.lastPathComponent)"
            return nil
        }

        let resolvedMediaURL = url.resolvingSymlinksInPath().standardizedFileURL
        let standardizedMediaPath = resolvedMediaURL.path
        let mediaIdentity = canonicalMediaIdentity(for: resolvedMediaURL)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardizedMediaPath, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              FileManager.default.isReadableFile(atPath: standardizedMediaPath) else {
            statusMessage = "Could not import \(url.lastPathComponent): the file is missing or unreadable."
            return nil
        }

        if let pendingImport = mediaImportTasksByPath[mediaIdentity] {
            return pendingImport
        }

        if let existingProject = projects.first(where: { project in
            guard let mediaPath = project.mediaPath else { return false }
            return canonicalMediaIdentity(for: URL(fileURLWithPath: mediaPath)) == mediaIdentity
                && FileManager.default.fileExists(atPath: project.path)
        }) {
            return openProject(existingProject)
        }

        statusMessage = "Importing \(url.lastPathComponent)…"
        let registerImportedMedia = registerImportedMedia
        let initialEditorState = newProjectEditorState(for: kind)
        let initialEditorStateData = (try? JSONEncoder().encode(initialEditorState)) ?? Data()
        let requestID = UUID()
        mediaImportRequestIDsByPath[mediaIdentity] = requestID
        let task = Task { [weak self] in
            defer {
                self?.finishMediaImport(path: mediaIdentity, requestID: requestID)
            }
            let outcome = await Task.detached(priority: .userInitiated) {
                do {
                    let summary = try registerImportedMedia(kind, standardizedMediaPath, initialEditorStateData)
                    let projectData = try? Data(contentsOf: URL(fileURLWithPath: summary.path))
                    return ImportedMediaRegistrationOutcome.success(summary, projectData: projectData)
                } catch {
                    return ImportedMediaRegistrationOutcome.failure(error.localizedDescription)
                }
            }.value

            guard !Task.isCancelled, let self else { return }
            switch outcome {
            case .success(let summary, let projectData):
                self.upsertProjectSummary(summary)
                switch kind {
                case .screenshot:
                    self.currentScreenshotURL = url
                    self.currentVideoURL = nil
                case .video:
                    self.currentVideoURL = url
                    self.currentScreenshotURL = nil
                }
                let document = projectData.flatMap { try? JSONDecoder().decode(ProjectDocument.self, from: $0) }
                self.showEditor(for: self.importedEditorSession(
                    kind: kind,
                    url: url,
                    summary: summary,
                    document: document,
                    fallbackEditorState: initialEditorState
                ))
                self.statusMessage = "Opened \(url.lastPathComponent)"
            case .failure(let message):
                let fallback = await self.persistCapturedProjectLocally(
                    title: url.deletingPathExtension().lastPathComponent,
                    recordingURL: kind == .video ? url : nil,
                    screenshotURL: kind == .screenshot ? url : nil,
                    sourceName: kind == .video ? "Imported Recording" : "Imported Screenshot",
                    editorState: initialEditorState,
                    recordingSession: nil,
                    registrationError: ProjectRegistrationFailure(message: message)
                )
                guard let summary = fallback.summary else {
                    if case .failed(let fallbackMessage) = fallback {
                        self.statusMessage = "Could not import \(url.lastPathComponent): \(fallbackMessage)"
                    }
                    return
                }
                let persistedData = await Task.detached(priority: .utility) {
                    try? Data(contentsOf: URL(fileURLWithPath: summary.path))
                }.value
                let document = persistedData
                    .flatMap { try? JSONDecoder().decode(ProjectDocument.self, from: $0) }
                    ?? ProjectDocument(
                    schemaVersion: 2,
                    title: summary.title,
                    recordingPath: summary.recordingPath,
                    screenshotPath: summary.screenshotPath,
                    sourceName: summary.sourceName,
                    createdAt: summary.createdAt,
                    updatedAt: summary.updatedAt,
                    editorState: initialEditorState,
                    recordingSession: nil
                    )
                switch kind {
                case .screenshot:
                    self.currentScreenshotURL = url
                    self.currentVideoURL = nil
                case .video:
                    self.currentVideoURL = url
                    self.currentScreenshotURL = nil
                }
                self.showEditor(for: self.importedEditorSession(
                    kind: kind,
                    url: url,
                    summary: summary,
                    document: document,
                    fallbackEditorState: initialEditorState
                ))
                self.statusMessage = "Opened \(url.lastPathComponent)"
            }
        }
        mediaImportTasksByPath[mediaIdentity] = task
        return task
    }

    private func finishMediaImport(path: String, requestID: UUID) {
        guard mediaImportRequestIDsByPath[path] == requestID else { return }
        mediaImportRequestIDsByPath.removeValue(forKey: path)
        mediaImportTasksByPath.removeValue(forKey: path)
    }

    private func importedEditorSession(
        kind: EditorMediaKind,
        url: URL,
        summary: ProjectSummary,
        document: ProjectDocument?,
        fallbackEditorState: ProjectEditorState
    ) -> EditorSession {
        switch kind {
        case .video:
            return EditorSession(
                kind: .video,
                url: url,
                title: document?.title ?? summary.title,
                projectPath: summary.path,
                recordingSession: document.map { recordingSession(for: $0, recordingURL: url) },
                timelineEditSnapshot: document?.editorState?.timelineEdits ?? .empty,
                videoEditorState: document?.editorState?.video ?? fallbackEditorState.video
            )
        case .screenshot:
            return EditorSession(
                kind: .screenshot,
                url: url,
                title: document?.title ?? summary.title,
                projectPath: summary.path,
                screenshotEditorState: document?.editorState?.screenshot ?? fallbackEditorState.screenshot ?? .default
            )
        }
    }

    @discardableResult
    func openProjectFile(at projectURL: URL) -> Task<Void, Never> {
        statusMessage = "Opening \(projectURL.lastPathComponent)…"
        return Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                do {
                    return ProjectFileLoadOutcome.success(try Data(contentsOf: projectURL))
                } catch {
                    return ProjectFileLoadOutcome.failure(error.localizedDescription)
                }
            }.value

            guard !Task.isCancelled, let self else { return }
            let document: ProjectDocument
            switch outcome {
            case .success(let data):
                do {
                    document = try JSONDecoder().decode(ProjectDocument.self, from: data)
                } catch {
                    self.statusMessage = "Could not open \(projectURL.lastPathComponent): \(error.localizedDescription)"
                    return
                }
            case .failure(let message):
                self.statusMessage = "Could not open \(projectURL.lastPathComponent): \(message)"
                return
            }

            if let screenshotPath = document.screenshotPath {
                let screenshotURL = URL(fileURLWithPath: screenshotPath)
                guard FileManager.default.isReadableFile(atPath: screenshotURL.path) else {
                    self.statusMessage = "Could not open \(document.title): the screenshot file is missing or unreadable."
                    return
                }
                self.currentScreenshotURL = screenshotURL
                self.currentVideoURL = nil
                self.showEditor(for: EditorSession(
                    kind: .screenshot,
                    url: screenshotURL,
                    title: document.title,
                    projectPath: projectURL.path,
                    screenshotEditorState: document.editorState?.screenshot
                ))
                self.statusMessage = "Opened \(document.title)"
            } else if let recordingPath = document.recordingPath {
                let recordingURL = URL(fileURLWithPath: recordingPath)
                guard FileManager.default.isReadableFile(atPath: recordingURL.path) else {
                    self.statusMessage = "Could not open \(document.title): the recording file is missing or unreadable."
                    return
                }
                self.currentVideoURL = recordingURL
                self.currentScreenshotURL = nil
                self.showEditor(for: EditorSession(
                    kind: .video,
                    url: recordingURL,
                    title: document.title,
                    projectPath: projectURL.path,
                    recordingSession: self.recordingSession(for: document, recordingURL: recordingURL),
                    timelineEditSnapshot: document.editorState?.timelineEdits,
                    videoEditorState: document.editorState?.video
                ))
                self.statusMessage = "Opened \(document.title)"
            } else {
                self.statusMessage = "Project has no recording or screenshot path."
            }
        }
    }

    func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func openPath(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    func copyScreenshotToClipboard(_ screenshotURL: URL? = nil) {
        guard let url = screenshotURL ?? currentScreenshotURL,
              let image = NSImage(contentsOf: url) else {
            statusMessage = "No screenshot to copy."
            return
        }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
        statusMessage = "Screenshot copied"
    }

    func autosaveProject(_ snapshot: ProjectAutosaveSnapshot) async throws -> ProjectSummary {
        let paramsData = try JSONEncoder().encode(ProjectUpdateRequest(snapshot: snapshot))
        let service = service
        return try await Task.detached(priority: .utility) {
            try service.call("updateProject", paramsData: paramsData, as: ProjectSummary.self)
        }.value
    }

    func handleProjectAutosaveStatus(_ status: ProjectAutosaveStatus) {
        if case .saved(let summary) = status {
            upsertProjectSummary(summary)
        }
    }

    func exportCurrentRecording(_ recordingURL: URL? = nil, options: VideoExportOptions = .default, edits: TimelineEditSnapshot = .empty) {
        videoExport.export(sourceURL: recordingURL ?? currentVideoURL, options: options, edits: edits)
    }

    func cancelVideoExport() {
        videoExport.cancelExport()
    }

    func retryPendingVideoExportSave() {
        videoExport.retrySave()
    }

    func revealExportedVideoInFinder() {
        videoExport.revealExportedFile()
    }

    func clearVideoExportDialogState() {
        videoExport.clear()
    }

    private func initialTimelineEdits(
        duration: Double,
        telemetry: CursorTelemetryPayload?,
        facecamSettings: FacecamSettings? = nil,
        cameraClips: [TimelineCameraClip] = []
    ) async -> TimelineEditSnapshot {
        var zooms: [TimelineZoomRegion] = []
        if createZoomsAutomatically, let telemetry {
            let preset = autoZoomAnimationPreset
            let maximumZoom = appShell.settings.state.autoZoomMaximumDepth
            // The just-saved samples are already in memory. Reopening the sidecar
            // for a long recording would decode the entire file a second time.
            zooms = await Task.detached(priority: .userInitiated) {
                AutoZoomGenerator.generate(from: telemetry, duration: duration, preset: preset,
                    cameraSettings: facecamSettings, maximumZoom: maximumZoom, cameraClips: cameraClips)
            }.value
        }
        return TimelineEditSnapshot(
            zoomRegions: zooms,
            cameraClips: cameraClips
        )
    }

    func recordCameraEventDuringRecording() {
        guard capture.isRecording || recordingPhase == .recording,
              let startedAt = activeScreenStartedAt else { return }
        let elapsed = max(0, Date().timeIntervalSince(startedAt))
        let settings = resolveFacecamSettingsForRecording(source: captureState.source)
        if let last = cameraRecordingEvents.last, last.settings == settings { return }
        cameraRecordingEvents.append(CameraRecordingEvent(timestamp: elapsed, settings: settings))
    }

    private func buildCameraClipsFromRecordingEvents(duration: Double, fallback: FacecamSettings) -> [TimelineCameraClip] {
        guard duration.isFinite, duration > 0 else { return [] }
        guard !cameraRecordingEvents.isEmpty else {
            return [TimelineCameraClip(span: TimelineSpan(start: 0, end: duration), settings: fallback)]
        }

        var clips: [TimelineCameraClip] = []
        for i in 0..<cameraRecordingEvents.count {
            let event = cameraRecordingEvents[i]
            let startTime = min(event.timestamp, duration)
            let nextTime: Double = (i + 1 < cameraRecordingEvents.count)
                ? min(cameraRecordingEvents[i + 1].timestamp, duration)
                : duration
            if nextTime - startTime > 0.05 {
                clips.append(TimelineCameraClip(
                    span: TimelineSpan(start: startTime, end: nextTime),
                    settings: event.settings
                ))
            }
        }
        return clips.isEmpty ? [TimelineCameraClip(span: TimelineSpan(start: 0, end: duration), settings: fallback)] : clips
    }

    private func videoDuration(for url: URL) async -> Double {
        let asset = AVURLAsset(url: url)
        let duration = try? await asset.load(.duration)
        let seconds = duration?.seconds ?? 0
        return seconds.isFinite && seconds > 0 ? seconds : 0
    }

    private func resolveFacecamSettingsForRecording(source: CaptureSource?) -> FacecamSettings {
        let shapeString = UserDefaults.standard.string(forKey: "camera_bubble_shape") ?? "circle"
        let diameter = UserDefaults.standard.double(forKey: "camera_bubble_diameter")
        let resolvedDiameter = diameter > 0 ? diameter : 220.0

        var resolvedAnchor: FacecamAnchor = .bottomRight

        if let bubbleWindow = NSApp?.windows.first(where: { $0.title == "Camera Preview" }) {
            let windowFrame = bubbleWindow.frame
            let targetScreen: NSScreen = {
                if let source,
                   let screen = NSScreen.screens.first(where: { "\($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] ?? "")" == source.id }) {
                    return screen
                }
                return bubbleWindow.screen ?? NSScreen.main ?? NSScreen.screens.first ?? NSScreen()
            }()

            let screenBounds = targetScreen.frame
            if screenBounds.width > 0 && screenBounds.height > 0 {
                let relX = (windowFrame.midX - screenBounds.minX) / screenBounds.width
                let relYFromTop = (screenBounds.maxY - windowFrame.midY) / screenBounds.height
                resolvedAnchor = FacecamAnchor.from(relX: relX, relYFromTop: relYFromTop)
            }
        }

        let screenLength = (NSScreen.main?.frame.height ?? 1080.0)
        let sizePercent = max(10.0, min(65.0, (resolvedDiameter / screenLength) * 100.0))

        return FacecamSettings(
            enabled: true,
            shape: shapeString,
            size: sizePercent,
            cornerRadius: shapeString == "circle" ? 100 : (shapeString == "square" ? 16 : 12),
            borderWidth: 0,
            borderColor: "#FFFFFF",
            margin: 4,
            anchor: resolvedAnchor.rawValue
        )
    }

    private func recordingSession(for document: ProjectDocument, recordingURL: URL) -> RecordingSession {
        if let recordingSession = document.recordingSession {
            return recordingSession
        }

        let facecamURL = facecamOutputURL(for: recordingURL)
        let existingFacecamURL = FileManager.default.fileExists(atPath: facecamURL.path) ? facecamURL : nil
        let telemetryURL = CursorTelemetryRecorder.telemetryURL(for: recordingURL)
        let existingTelemetryURL = FileManager.default.fileExists(atPath: telemetryURL.path) ? telemetryURL : nil
        let videoState = document.editorState?.video

        return RecordingSession(
            screenVideoPath: recordingURL.path,
            facecamVideoPath: existingFacecamURL?.path,
            facecamOffsetMs: nil,
            facecamSettings: videoState?.facecamSettings ?? defaultFacecamSettings(enabled: existingFacecamURL != nil),
            sourceName: document.sourceName,
            showCursorOverlay: videoState?.cursorOverlay.isVisible ?? true,
            cursorTelemetryPath: existingTelemetryURL?.path
        )
    }

    private func upsertProjectSummary(_ summary: ProjectSummary) {
        if !summary.id.hasPrefix("project-local-") {
            locallyPersistedProjectPaths.remove(summary.path)
        }
        noteLocalProjectMutation(path: summary.path)
        sendAppShell(.projectSummaryUpserted(summary))
    }

    private func noteLocalProjectMutation(path: String) {
        projectMutationVersion += 1
        projectMutationVersionsByPath[path] = projectMutationVersion
    }

    private func noteLocalProjectReplacement(
        from previousProjects: [ProjectSummary],
        to nextProjects: [ProjectSummary]
    ) {
        let previousByPath = Dictionary(previousProjects.map { ($0.path, $0) }, uniquingKeysWith: { _, latest in latest })
        let nextByPath = Dictionary(nextProjects.map { ($0.path, $0) }, uniquingKeysWith: { _, latest in latest })
        let changedPaths = Set(previousByPath.keys).union(nextByPath.keys).filter {
            previousByPath[$0] != nextByPath[$0]
        }
        guard !changedPaths.isEmpty else { return }
        projectMutationVersion += 1
        for path in changedPaths {
            projectMutationVersionsByPath[path] = projectMutationVersion
        }
    }

    private func projectsMergingConcurrentMutations(
        into refreshedProjects: [ProjectSummary],
        since version: Int
    ) -> [ProjectSummary] {
        let changedPaths = Set(projectMutationVersionsByPath.compactMap { path, mutationVersion in
            mutationVersion > version ? path : nil
        }).union(locallyPersistedProjectPaths)
        guard !changedPaths.isEmpty else { return refreshedProjects }

        let locallyChangedProjects = projects.filter { changedPaths.contains($0.path) }
        let unchangedRefreshedProjects = refreshedProjects.filter { !changedPaths.contains($0.path) }
        return locallyChangedProjects + unchangedRefreshedProjects
    }

    private func jsonObject<T: Encodable>(for value: T) -> Any? {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(value) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    var isVideoExporting: Bool {
        videoExport.state.isExporting
    }

    var videoExportPhase: VideoExportPhase {
        videoExport.state.phase
    }

    var videoExportProgress: Double {
        videoExport.state.progress
    }

    var videoExportError: String? {
        videoExport.state.errorMessage
    }

    var exportedVideoURL: URL? {
        videoExport.state.exportedURL
    }

    private func temporaryVideoExportURL(options: VideoExportOptions) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("open-recorder-export-\(UUID().uuidString)")
            .appendingPathExtension(options.format.fileExtension)
    }

    private func videoExportSaveDestination(sourceURL: URL, options: VideoExportOptions) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [options.format.contentType]
        panel.nameFieldStringValue = suggestedVideoExportFileName(for: sourceURL, options: options)
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    private func suggestedVideoExportFileName(for sourceURL: URL, options: VideoExportOptions) -> String {
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        let cropSuffix = options.cropSelection == nil ? "" : "-crop"
        return "\(baseName)-\(options.fileNameSuffix)\(cropSuffix).\(options.format.fileExtension)"
    }

    func openPrivacySettings() {
        let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        )
        if let url {
            NSWorkspace.shared.open(url)
        }
    }

    func openMicrophoneSettings() {
        openPrivacyPane("Privacy_Microphone")
    }

    func openCameraSettings() {
        openPrivacyPane("Privacy_Camera")
    }

    func openAccessibilitySettings() {
        openPrivacyPane("Privacy_Accessibility")
    }

    @discardableResult
    func refreshCaptureDevices() -> Task<Void, Never> {
        captureDeviceRefreshGeneration += 1
        let generation = captureDeviceRefreshGeneration
        captureDeviceRefreshTask?.cancel()
        captureOptions.send(.deviceRefreshStarted)
        let provider = captureDeviceProvider
        // Discovery can overlap SwiftUI's first layout. Waiting for a main
        // actor task to launch the worker serializes these two startup costs.
        let discovery = Task.detached(priority: .userInitiated) {
            (provider.devices(for: .audio), provider.devices(for: .video))
        }
        let task = Task { [weak self] in
            let devices = await discovery.value
            guard !Task.isCancelled,
                  let self,
                  generation == self.captureDeviceRefreshGeneration else {
                return
            }
            self.captureOptions.send(.devicesRefreshed(
                microphones: devices.0,
                cameras: devices.1
            ))
            self.captureDeviceRefreshTask = nil
        }
        captureDeviceRefreshTask = task
        return task
    }

    private func refreshCaptureDevicesForPreflight() async {
        var refreshTask = refreshCaptureDevices()
        await refreshTask.value
        while !Task.isCancelled,
              captureOptions.state.deviceLoadPhase == .loading,
              let latestRefreshTask = captureDeviceRefreshTask {
            refreshTask = latestRefreshTask
            await refreshTask.value
        }
    }

    func requestMicrophoneSelection(refreshDevices: Bool = true) {
        if refreshDevices {
            refreshCaptureDevices()
        }
        captureOptions.send(.microphoneSelectionRequested)
    }

    func requestCameraSelection(refreshDevices: Bool = true) {
        if refreshDevices {
            refreshCaptureDevices()
        }
        captureOptions.send(.cameraSelectionRequested)
    }

    func cancelMicrophoneSelection() {
        requestWindow(.closeMicrophoneSelector)
    }

    func cancelCameraSelection() {
        requestWindow(.closeCameraSelector)
    }

    func selectMicrophoneDevice(_ deviceID: String?) {
        captureOptions.send(.microphoneSelected(deviceID))
    }

    func selectCameraDevice(_ deviceID: String?) {
        facecamLog.notice("selectCameraDevice(\(deviceID ?? "default", privacy: .public)) called")
        captureOptions.send(.cameraSelected(deviceID))
        prewarmSelectedFacecamIfNeeded()
        requestWindow(.showCameraBubble)
        requestWindow(.closeCameraSelector)
    }

    func selectNoMicrophoneInput() {
        disableMicrophone()
        requestWindow(.closeMicrophoneSelector)
    }

    func selectNoCameraInput() {
        disableCamera()
        requestWindow(.closeCameraSelector)
    }

    func disableMicrophone() {
        captureOptions.send(.microphoneDisabled)
    }

    func toggleSystemAudio() {
        captureOptions.send(.availabilityChanged(canChangeRecordingOptions))
        captureOptions.send(.systemAudioToggled)
        if captureOptions.state.includeSystemAudio && capture.screenRecordingPermissionState != .granted {
            _ = requestScreenRecordingPermission()
        }
    }

    func disableCamera() {
        captureOptions.send(.cameraDisabled)
        cancelFacecamPrewarm()
        requestWindow(.closeCameraBubble)
    }

    var selectedMicrophoneDeviceName: String {
        captureOptions.state.selectedMicrophoneDeviceName
    }

    var selectedCameraDeviceName: String {
        captureOptions.state.selectedCameraDeviceName
    }

    private var currentCaptureOptions: RecordingCaptureOptions {
        captureOptions.state.recordingOptions
    }

    private func captureMediaAuthorizationState(for mediaType: AVMediaType) -> CaptureMediaAuthorizationState {
        switch AVCaptureDevice.authorizationStatus(for: mediaType) {
        case .authorized:
            .authorized
        case .notDetermined:
            .undetermined
        case .denied, .restricted:
            .denied
        @unknown default:
            .denied
        }
    }

    private var sourcesForReadiness: [CaptureSource] {
        if capture.sourceCatalogState == .idle, let selectedSource {
            return [selectedSource]
        }
        return capture.sources
    }

    @discardableResult
    private func ensureScreenRecordingPermissionForCapture() -> Bool {
        if capture.screenRecordingPermissionState == .granted {
            return true
        }

        if capture.screenRecordingPermissionState == .requestAvailable {
            _ = requestScreenRecordingPermission()
            refreshOnboardingPermissionStates()
        }

        let state = capture.screenRecordingPermissionState
        guard state == .granted else {
            reportCaptureBlocker(
                state == .requestAvailable
                    ? .screenRecordingPermissionRequired
                    : .screenRecordingPermissionNeedsRestart
            )
            return false
        }
        return true
    }

    private func reportCaptureBlocker(_ blocker: CaptureBlocker) {
        statusMessage = blocker.message
        if blocker.recoveryAction == .waitForCurrentCapture {
            focusActiveCaptureWindow()
        } else {
            showHUD()
        }
    }

    private func finishCapturePreflight(generation: Int) {
        guard generation == capturePreflightGeneration else { return }
        capturePreflightTask = nil
        pendingRecordingOptions = nil
        isCapturePreflightRunning = false
        captureOptions.send(.availabilityChanged(canChangeRecordingOptions))
    }

    private func preparePermissions(for options: RecordingCaptureOptions) async -> Bool {
        if options.includeMicrophone {
            let status = AVCaptureDevice.authorizationStatus(for: .audio)
            if status == .notDetermined {
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                if !granted {
                    statusMessage = "Microphone permission is required for narration."
                    return false
                }
            } else if status == .denied || status == .restricted {
                statusMessage = "Microphone permission is denied."
                openMicrophoneSettings()
                return false
            }
        }

        if options.includeCamera {
            guard await prepareCameraPermissionForFacecam() else { return false }
        }

        return true
    }

    private func prepareCameraPermissionForFacecam() async -> Bool {
        if let prepareCameraPermission {
            return await prepareCameraPermission()
        }

        let status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .notDetermined {
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            if !granted {
                statusMessage = "Camera permission is required for facecam."
                return false
            }
        } else if status == .denied || status == .restricted {
            statusMessage = "Camera permission is denied."
            openCameraSettings()
            return false
        }
        return true
    }

    private func prewarmSelectedFacecamIfNeeded() {
        cameraSetupID = nil
        let options = currentCaptureOptions
        facecamPrewarmTask?.cancel()
        facecamPrewarmTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled,
                  await self.prepareCameraPermissionForFacecam(), !Task.isCancelled else { return }
            do {
                if let prepare = self.prepareFacecamRecording {
                    try await prepare(options.cameraDeviceID)
                } else {
                    try await self.facecamRecorder.prepare(cameraDeviceID: options.cameraDeviceID)
                }
                if !Task.isCancelled {
                    self.facecamPrewarmTask = nil
                    self.objectWillChange.send()
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.statusMessage = "Camera warmup failed: \(error.localizedDescription)"
            }
        }
    }

    private func prepareFacecam(cameraDeviceID: String?) async throws {
        if let prewarmTask = facecamPrewarmTask {
            facecamPrewarmTask = nil
            prewarmTask.cancel()
            // Task.cancel() is cooperative and FacecamRecorder.prepare() never checks
            // isCancelled, so the prewarm's in-flight prepare() call keeps running. Wait
            // for it to actually finish before calling prepare() again below, otherwise
            // the two calls race on FacecamRecorder's session/movieOutput: each builds its
            // own AVCaptureSession, and whichever assignment lands last silently orphans
            // the other (still-running) session — leaving the camera light stuck on and
            // recording through a session that may never have been fully wired up.
            await prewarmTask.value
        }
        try Task.checkCancellation()
        if let prepareFacecamRecording {
            try await prepareFacecamRecording(cameraDeviceID)
        } else {
            try await facecamRecorder.prepare(cameraDeviceID: cameraDeviceID)
        }
    }

    private func startFacecam(outputURL: URL, cameraDeviceID: String?) async throws -> Date {
        if let startFacecamRecording {
            return try await startFacecamRecording(outputURL, cameraDeviceID)
        }
        return try await facecamRecorder.start(outputURL: outputURL, cameraDeviceID: cameraDeviceID)
    }

    private func stopFacecam() async throws -> URL? {
        if let stopFacecamRecording {
            return try await stopFacecamRecording()
        }
        return try await facecamRecorder.stop()
    }

    private func cancelFacecam() {
        cameraSetupID = nil
        if let cancelFacecamRecording {
            cancelFacecamRecording()
        } else {
            facecamRecorder.cancel()
        }
    }

    private func cancelFacecamPrewarm() {
        facecamPrewarmTask?.cancel()
        facecamPrewarmTask = nil
        cancelFacecam()
    }

    private func facecamOutputURL(for screenURL: URL) -> URL {
        screenURL
            .deletingPathExtension()
            .appendingPathExtension("facecam.mov")
    }

    private func openPrivacyPane(_ pane: String) {
        if let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?\(pane)"
        ) {
            NSWorkspace.shared.open(url)
        }
    }

    private func flashDisplay(for source: CaptureSource) {
        guard let displayID = source.displayID,
              let screen = NSScreen.screen(displayID: displayID) else {
            return
        }

        let window = NSWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.contentView = NSHostingView(rootView: DisplayFlashOverlay())
        displayFlashWindows.append(window)
        window.orderFrontRegardless()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self, window] in
            window.close()
            self?.displayFlashWindows.removeAll { $0 === window }
        }
    }
}

private struct DisplayFlashOverlay: View {
    var body: some View {
        let flashColor = Theme.accent
        Rectangle()
            .stroke(flashColor, lineWidth: 6)
            .padding(10)
            .background(flashColor.opacity(0.10))
            .ignoresSafeArea()
    }
}
