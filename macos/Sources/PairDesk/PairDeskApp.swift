import SwiftUI
import AppKit
import Combine
import Sparkle

@MainActor
final class AppRuntime {
    static let shared = AppRuntime()
    let store = AppStore()
    let loginItem = LoginItemManager()
    private let instanceLock = PairDeskInstanceLock()
    private var started = false
    var suppressInitialWindow = true

    func acquireSingleInstance() -> PairDeskInstanceLock.Acquisition {
        let acquisition = instanceLock.acquire()
        guard case .acquired = acquisition else { return acquisition }
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? "app.internal.pairdesk"
        let processIdentifier = ProcessInfo.processInfo.processIdentifier
        let anotherInstanceIsRunning = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .contains { $0.processIdentifier != processIdentifier }
        guard anotherInstanceIsRunning else { return .acquired }
        instanceLock.release()
        return .alreadyRunning
    }

    func start() {
        guard !started else { return }
        started = true
        loginItem.prepareInstalledApp()
        Task { await store.restore() }
    }
}

@main
struct PairDeskApp: App {
    @NSApplicationDelegateAdaptor(PairDeskDelegate.self) private var delegate
    @StateObject private var store = AppRuntime.shared.store
    @StateObject private var loginItem = AppRuntime.shared.loginItem
    var body: some Scene {
        // The menu bar and every other window are AppKit (StatusBarController,
        // AppWindows); only the sign-in window is a SwiftUI scene.
        Window("PairDesk", id: "main") {
            RootView(store: store).environmentObject(loginItem).preferredColorScheme(.dark)
                .background(InitialWindowHider())
        }
        .windowStyle(.hiddenTitleBar).windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    AppWindows.shared.showSettings(store: store, loginItem: loginItem)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .newItem) {
                Button("Stop Remote Control") { store.rtc.revokeControl() }.keyboardShortcut(.escape, modifiers: [.control, .option])
            }
        }
    }
}

@MainActor
final class PairDeskDelegate: NSObject, NSApplicationDelegate {
    private static let reopenNotification = Notification.Name("app.internal.pairdesk.reopen-menu")
    var store: AppStore { AppRuntime.shared.store }
    private var statusBar: StatusBarController?
    private var subscriptions = Set<AnyCancellable>()
    private var incomingCallPresenter: IncomingCallPresenter?
    private var sharedScreenPresenter: SharedScreenPresenter?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !isAutomationLaunch {
            switch AppRuntime.shared.acquireSingleInstance() {
            case .acquired:
                break
            case .alreadyRunning:
                NSLog("PairDesk is already running; leaving the existing menu-bar instance active.")
                NSApp.terminate(nil)
                return
            case .failed(let error):
                NSLog("PairDesk could not acquire its single-instance lock: %@", error.localizedDescription)
                let alert = NSAlert()
                alert.alertStyle = .critical
                alert.messageText = "PairDesk couldn’t start"
                alert.informativeText = "PairDesk could not establish its single-instance lock. Check that your user account can write to Application Support, then try again."
                alert.runModal()
                NSApp.terminate(nil)
                return
            }
        }

        // Accessory mode and LSUIElement keep calling in the menu bar. Like
        // Tuple, the Dock icon appears only while a call is active, so the
        // call is reachable with Cmd-Tab and the icon is a reminder it's on,
        // unless Settings keeps it there all the time.
        NSApp.setActivationPolicy(.accessory)
        #if DEBUG
        if let directory = ProcessInfo.processInfo.environment["PAIRDESK_SNAPSHOT_DIR"] {
            UISnapshots.render(to: URL(fileURLWithPath: directory, isDirectory: true))
            exit(0)
        }
        #endif
        let store = self.store
        let rtc = store.rtc
        statusBar = StatusBarController(store: store, rtc: rtc, loginItem: AppRuntime.shared.loginItem)
        #if DEBUG
        if ProcessInfo.processInfo.environment["PAIRDESK_PANEL_CHECK"] != nil, let statusBar {
            PanelCheck.run(store: store, statusBar: statusBar)
            return
        }
        if ProcessInfo.processInfo.environment["PAIRDESK_SETTINGS_CHECK"] != nil ||
            ProcessInfo.processInfo.arguments.contains("--settings-preview") {
            AppWindows.shared.showSettings(store: store, loginItem: AppRuntime.shared.loginItem)
            return
        }
        #endif

        PairDeskUpdater.shared.start()

        // @Published emits before the value lands; each handler hops once so
        // it reads the new state.
        store.$activeRoom.map { $0 != nil }.combineLatest(store.$alwaysShowDockIcon)
            .map { DockIcon.activationPolicy(inCall: $0, alwaysShown: $1) }.removeDuplicates()
            .sink { DockIcon.apply($0) }.store(in: &subscriptions)
        incomingCallPresenter = IncomingCallPresenter(store: store)
        sharedScreenPresenter = SharedScreenPresenter(store: store)
        store.$activeRoom.map { $0?.id }.removeDuplicates().sink { id in
            guard id == nil else { return }
            Task { @MainActor in
                AppWindows.shared.close("camera-gallery")
                AppWindows.shared.close("share")
                AppWindows.shared.close("transcript")
            }
        }.store(in: &subscriptions)
        AppRuntime.shared.start()
    }

    private var isAutomationLaunch: Bool {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        return environment["PAIRDESK_SNAPSHOT_DIR"] != nil ||
            environment["PAIRDESK_PANEL_CHECK"] != nil ||
            environment["PAIRDESK_SETTINGS_CHECK"] != nil ||
            ProcessInfo.processInfo.arguments.contains("--settings-preview")
        #else
        return false
        #endif
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard store.activeRoom != nil else { return .terminateNow }
        Task { await store.leave(); sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    /// A Dock click opens the panel, as in Tuple.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        statusBar?.showPopover()
        return false
    }
}

/// A menu bar app with a Dock icon during calls, or always if asked.
enum DockIcon {
    static func activationPolicy(inCall: Bool, alwaysShown: Bool) -> NSApplication.ActivationPolicy {
        inCall || alwaysShown ? .regular : .accessory
    }

    /// Showing or hiding the Dock icon deactivates the app, so without this
    /// the Settings window loses focus as its own toggle is clicked. Other
    /// changes happen without the person asking and never take focus.
    @MainActor
    static func apply(_ policy: NSApplication.ActivationPolicy) {
        let settings = AppWindows.shared.keyWindow("settings")
        NSApp.setActivationPolicy(policy)
        guard let settings else { return }
        Task { @MainActor in
            NSApp.activate(ignoringOtherApps: true)
            settings.makeKeyAndOrderFront(nil)
        }
    }
}

@MainActor
final class PairDeskUpdater {
    static let shared = PairDeskUpdater()

    private let controller = SPUStandardUpdaterController(
        startingUpdater: false,
        updaterDelegate: nil,
        userDriverDelegate: nil
    )

    func start() { controller.startUpdater() }

    func checkForUpdates() { controller.checkForUpdates(nil) }
}

enum PairDeskInstancePolicy {
    static func isSameInstalledCopy(existingBundleIdentifier: String?,
                                    existingBundleURL: URL?,
                                    currentBundleIdentifier: String?,
                                    currentBundleURL: URL) -> Bool {
        guard let currentBundleIdentifier, !currentBundleIdentifier.isEmpty,
              existingBundleIdentifier == currentBundleIdentifier,
              let existingBundleURL else { return false }
        return existingBundleURL.resolvingSymlinksInPath().standardizedFileURL ==
            currentBundleURL.resolvingSymlinksInPath().standardizedFileURL
    }
}

private struct InitialWindowHider: NSViewRepresentable {
    func makeNSView(context: Context) -> InitialWindowView { InitialWindowView() }
    func updateNSView(_ nsView: InitialWindowView, context: Context) {}
}
@MainActor
private final class InitialWindowView: NSView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        AppWindows.shared.register("main", window)
        guard AppRuntime.shared.suppressInitialWindow else { return }
        AppRuntime.shared.suppressInitialWindow = false
        DispatchQueue.main.async { window.orderOut(nil) }
    }
}
