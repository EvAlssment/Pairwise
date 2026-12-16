import AppKit
import SwiftUI

private enum ReadinessViewState: Equatable {
    case notChecked
    case checking
    case ready(Int)
    case unavailable(String)

    var symbol: String {
        switch self {
        case .notChecked: "network"
        case .checking: "arrow.triangle.2.circlepath"
        case .ready: "checkmark.circle.fill"
        case .unavailable: "exclamationmark.triangle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .notChecked: Theme.textMuted
        case .checking: Theme.accent
        case .ready: Theme.online
        case .unavailable: Theme.attention
        }
    }

    var message: String {
        switch self {
        case .notChecked: "Check the configured API and call media service before troubleshooting a call."
        case .checking: "Checking API and media readiness…"
        case .ready(let milliseconds): "API and media ready · \(milliseconds) ms"
        case .unavailable(let message): message
        }
    }
}

enum PairDeskSettingsSection: String, CaseIterable, Identifiable {
    case general = "General"
    case audio = "Audio"
    case screenShare = "Screen Share"
    case camera = "Camera"
    case privacy = "Privacy"
    case permissions = "Permissions"

    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .audio: "waveform"
        case .screenShare: "display"
        case .camera: "video"
        case .privacy: "eye.slash"
        case .permissions: "hand.raised"
        }
    }
}

struct SettingsView: View {
    @ObservedObject var store: AppStore
    @ObservedObject var rtc: RTCService
    @ObservedObject var loginItem: LoginItemManager
    @ObservedObject private var permissions = PermissionManager.shared
    @ObservedObject private var privacyVeil: PrivacyVeilPreferences
    @StateObject private var microphoneTest: MicrophoneTestController
    @StateObject private var speakerTest: SpeakerTestController
    @StateObject private var cameraTest: CameraPreviewTestController
    private let mediaTests: SettingsMediaTests
    @State private var selection: PairDeskSettingsSection?
    @State private var readinessState: ReadinessViewState = .notChecked

    init(store: AppStore, rtc: RTCService, loginItem: LoginItemManager,
         initialSection: PairDeskSettingsSection = .general, mediaTests: SettingsMediaTests? = nil,
         privacyVeil: PrivacyVeilPreferences? = nil) {
        self.store = store
        self.rtc = rtc
        self.loginItem = loginItem
        self.privacyVeil = privacyVeil ?? .shared
        let mediaTests = mediaTests ?? SettingsMediaTests()
        self.mediaTests = mediaTests
        _microphoneTest = StateObject(wrappedValue: mediaTests.microphone)
        _speakerTest = StateObject(wrappedValue: mediaTests.speaker)
        _cameraTest = StateObject(wrappedValue: mediaTests.camera)
        _selection = State(initialValue: initialSection)
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 10) {
                    Image(systemName: "rectangle.on.rectangle")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 30, height: 30)
                        .background(Theme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("PairDesk").font(.system(size: 14, weight: .semibold))
                        Text("Settings").font(.system(size: 11)).foregroundStyle(Theme.textMuted)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("PREFERENCES")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Theme.textMuted)
                        .padding(.horizontal, 10).padding(.bottom, 4)
                    ForEach(PairDeskSettingsSection.allCases) { section in
                        SettingsSidebarRow(
                            section: section,
                            isSelected: selection == section
                        ) {
                            selection = section
                        }
                    }
                }

                Spacer(minLength: 0)
                Text("PAIRDESK · TEAM CALLS")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.textMuted.opacity(0.7))
                    .padding(.horizontal, 10)
            }
            .padding(18)
            .frame(maxHeight: .infinity, alignment: .topLeading)
            .frame(width: 205)
            .background(Theme.surfaceRaised.opacity(0.32))

            Rectangle().fill(Color.primary.opacity(0.08)).frame(width: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    sectionContent
                }
                .frame(maxWidth: 620, alignment: .leading)
                .padding(30)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .background(Theme.surface)
        }
        .frame(minWidth: 850, minHeight: 580)
        .tint(Theme.accent)
        .task {
            rtc.refreshAudioDevices()
            while !Task.isCancelled {
                permissions.refresh()
                do { try await Task.sleep(for: .seconds(2)) } catch { break }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions.refresh()
            rtc.refreshAudioDevices()
        }
        .onChange(of: permissions.camera) { _, isAuthorized in
            guard isAuthorized else { return }
            Task { await rtc.refreshCameraDevices() }
        }
        .onDisappear {
            mediaTests.stop()
        }
        .onChange(of: selection) { _, _ in mediaTests.stop() }
        .onChange(of: rtc.selectedAudioOutputID) { _, _ in speakerTest.stop() }
        .onChange(of: store.activeRoom?.id) { _, roomID in
            guard roomID != nil else { return }
            mediaTests.stop()
        }
        .onChange(of: rtc.isCameraEnabled) { _, enabled in
            if enabled { cameraTest.stop() }
        }
    }

    @ViewBuilder
    private var sectionContent: some View {
        switch selection ?? .general {
        case .general: generalSection
        case .audio: audioSection
        case .screenShare: screenShareSection
        case .camera: cameraSection
        case .privacy: privacySection
        case .permissions: permissionsSection
        }
    }

    private var generalSection: some View {
        SettingsPage(title: "General", subtitle: "Set how PairDesk behaves when you start it and join calls.") {
            SettingsCard {
                Toggle("Start PairDesk when I log in", isOn: Binding(
                    get: { loginItem.enabled }, set: { loginItem.setEnabled($0) }
                ))
                Divider()
                Toggle(isOn: $store.alwaysShowDockIcon) {
                    Text("Keep PairDesk in the Dock")
                    Text("When this is off, the Dock icon appears only during a call.")
                        .font(.caption).foregroundStyle(Theme.textMuted)
                }
                Divider()
                Toggle("Join calls muted", isOn: $store.startCallsMuted)
                Divider()
                Toggle("Play call sounds", isOn: $store.playCallSounds)
                if loginItem.needsApproval {
                    Divider()
                    HStack {
                        Label("macOS needs approval for automatic startup", systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(Theme.attention)
                        Spacer()
                        Button("Open Login Items") { loginItem.openSettings() }
                    }
                }
            }
            SettingsCard {
                Label("PairDesk", systemImage: "rectangle.on.rectangle").font(.headline)
                Text("Your team, calls, screen sharing, and collaboration controls are available from the menu bar.")
                    .font(.callout).foregroundStyle(Theme.textMuted)
            }
            SettingsCard {
                HStack(alignment: .center, spacing: 14) {
                    Image(systemName: "arrow.down.circle")
                        .foregroundStyle(Theme.accent)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Software updates").font(.headline)
                        Text("PairDesk checks for signed updates automatically. Current version: \(installedVersionLabel).")
                            .font(.callout).foregroundStyle(Theme.textMuted)
                    }
                    Spacer(minLength: 8)
                    Button("Check now") { PairDeskUpdater.shared.checkForUpdates() }
                }
            }
            SettingsCard {
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: readinessState.symbol)
                        .foregroundStyle(readinessState.tint)
                        .frame(width: 22)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Team server").font(.headline)
                        Text(ServerReadinessCheck.displayAddress(store.serverAddress))
                            .font(.callout.monospaced())
                            .foregroundStyle(Theme.textMuted)
                            .textSelection(.enabled)
                        Text(readinessState.message)
                            .font(.callout)
                            .foregroundStyle(readinessState.tint)
                        if ServerReadinessCheck.isLocalOnly(store.serverAddress) {
                            Label("Local-only address: teammates cannot reach this server.", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(Theme.attention)
                        }
                    }
                    Spacer(minLength: 8)
                    Button {
                        runReadinessCheck()
                    } label: {
                        if readinessState == .checking {
                            ProgressView().controlSize(.small)
                                .frame(minWidth: 92)
                        } else {
                            Text("Test connection").frame(minWidth: 92)
                        }
                    }
                    .disabled(readinessState == .checking)
                    .accessibilityHint("Checks whether the configured PairDesk API and its media service are ready.")
                }
            }
        }
    }

    private func runReadinessCheck() {
        readinessState = .checking
        Task {
            do {
                let check = try await ServerReadinessCheck.run(server: store.serverAddress)
                if check.result.ok && check.result.media == true {
                    readinessState = .ready(check.milliseconds)
                } else if check.result.dependency == "media" {
                    readinessState = .unavailable("Server reachable, but the media service is not ready.")
                } else if check.result.dependency == "storage" {
                    readinessState = .unavailable("Server reachable, but its database is not ready.")
                } else {
                    readinessState = .unavailable("The team server is not ready for calls.")
                }
            } catch {
                readinessState = .unavailable("Could not reach the configured team server. Check the address and network.")
            }
        }
    }

    private var installedVersionLabel: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "development"
        let build = info["CFBundleVersion"] as? String ?? "local"
        return "\(version) (build \(build))"
    }

    private var audioSection: some View {
        SettingsPage(title: "Audio", subtitle: "Choose your call devices and check them before a call. PairDesk never turns on your microphone at launch.") {
            SettingsCard {
                SettingsRow(title: "Microphone", detail: rtc.audioInputDevices.isEmpty
                    ? "No microphone detected. Check the connection or macOS sound settings."
                    : (rtc.savedAudioInputUnavailable
                        ? "Saved microphone unavailable; using the system default."
                        : (rtc.isMicrophoneEnabled ? "Microphone is active for this call." : "Microphone stays off until you turn it on.")),
                            symbol: "mic") {
                    if rtc.audioInputDevices.isEmpty {
                        Text("No microphone detected")
                            .font(.callout).foregroundStyle(Theme.textMuted)
                            .frame(maxWidth: 250, alignment: .leading)
                    } else {
                        Picker("Microphone", selection: Binding(
                            get: { rtc.selectedAudioInputID }, set: { rtc.selectAudioInput($0) }
                        )) {
                            ForEach(rtc.audioInputDevices) { device in Text(device.title).tag(device.id) }
                        }
                        .labelsHidden().frame(maxWidth: 250)
                    }
                }
                Divider()
                SettingsRow(title: "Speaker", detail: rtc.audioOutputDevices.isEmpty
                    ? "No output device detected. Check the connection or macOS sound settings."
                    : (rtc.savedAudioOutputUnavailable
                        ? "Saved speaker unavailable; using the system default."
                        : "Audio follows your selected output device."), symbol: "hifispeaker") {
                    if rtc.audioOutputDevices.isEmpty {
                        Text("No output device detected")
                            .font(.callout).foregroundStyle(Theme.textMuted)
                            .frame(maxWidth: 250, alignment: .leading)
                    } else {
                        Picker("Speaker", selection: Binding(
                            get: { rtc.selectedAudioOutputID }, set: { rtc.selectAudioOutput($0) }
                        )) {
                            ForEach(rtc.audioOutputDevices) { device in Text(device.title).tag(device.id) }
                        }
                        .labelsHidden().frame(maxWidth: 250)
                    }
                }
            }
            SettingsCard {
                HStack {
                    VStack(alignment: .leading, spacing: 5) {
                        Label("Speaker check", systemImage: "speaker.wave.2")
                            .font(.headline)
                        Text(speakerTest.isPlaying
                             ? "A short test tone is playing through your selected speaker."
                             : "Play a short local tone to confirm the selected output device works.")
                            .font(.callout).foregroundStyle(Theme.textMuted)
                    }
                    Spacer()
                    Button(speakerTest.isPlaying ? "Stop sound" : "Test speaker") {
                        if speakerTest.isPlaying { speakerTest.stop() }
                        else {
                            speakerTest.play(
                                deviceID: rtc.selectedAudioOutputID,
                                isDefault: rtc.audioOutputDevices.first(where: { $0.id == rtc.selectedAudioOutputID })?.isDefault ?? false
                            )
                        }
                    }
                    .disabled(store.activeRoom != nil || rtc.audioOutputDevices.isEmpty)
                }
                if let message = speakerTest.message {
                    Text(message).font(.caption).foregroundStyle(Theme.attention)
                }
            }
            SettingsCard {
                HStack {
                    VStack(alignment: .leading, spacing: 5) {
                        Label("Microphone check", systemImage: "waveform")
                            .font(.headline)
                        Text(microphoneTest.isRunning
                             ? "Say a few words and watch the input meter. Audio stays on this Mac and is discarded."
                             : (store.activeRoom == nil
                                ? "Start a local test to confirm your selected microphone is picking up sound."
                                : "End the call to test your microphone separately."))
                            .font(.callout).foregroundStyle(Theme.textMuted)
                    }
                    Spacer()
                    VStack(alignment: .leading, spacing: 5) {
                        Text(microphoneTest.isRunning ? "INPUT LEVEL" : "TEST OFF")
                            .font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.textMuted)
                        GeometryReader { proxy in
                            Capsule().fill(Theme.surfaceRaised)
                                .overlay(alignment: .leading) {
                                    Capsule().fill(microphoneTest.isRunning ? Theme.online : Theme.textMuted.opacity(0.35))
                                        .frame(width: proxy.size.width * min(max(microphoneTest.level, 0), 1))
                                }
                        }
                        .frame(width: 130, height: 8)
                        Text(microphoneTest.isRunning
                             ? (microphoneTest.level > 0.025 ? "Sound detected" : "Speak to test")
                             : "Test off")
                            .font(.caption2).foregroundStyle(Theme.textMuted)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Microphone test input level")
                    .accessibilityValue(microphoneTest.level > 0.025 ? "Sound detected" : "No sound detected")
                    Button(microphoneTest.isRunning ? "Stop test" :
                        (permissions.microphone ? "Test microphone" : permissions.microphoneAuthorization.actionTitle)) {
                        toggleMicrophoneTest()
                    }
                    .disabled(store.activeRoom != nil || (!permissions.microphone && microphoneTest.isRunning))
                }
                if let message = microphoneTest.message {
                    Text(message).font(.caption).foregroundStyle(Theme.attention)
                }
            }
            Text("Both tests run on this Mac. No test audio is recorded or sent; the microphone check is separate from your in-call mute control.")
                .font(.caption).foregroundStyle(Theme.textMuted)
        }
    }

    private var screenShareSection: some View {
        SettingsPage(title: "Screen sharing", subtitle: "Choose the maximum screen quality. Adaptive quality can lower the stream when the network needs it.") {
            SettingsCard {
                Toggle("Adapt quality to network conditions", isOn: Binding(
                    get: { rtc.adaptiveQualityEnabled }, set: { rtc.setAdaptiveQualityEnabled($0) }
                ))
                Divider()
                VStack(alignment: .leading, spacing: 10) {
                    Text("Maximum quality").font(.headline)
                    Picker("Maximum quality", selection: Binding(
                        get: { rtc.screenShareQuality }, set: { rtc.setScreenShareQuality($0) }
                    )) {
                        ForEach(ScreenShareQuality.allCases) { quality in
                            Text(quality.title).tag(quality)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text("All presets target 30 fps. Changes apply to an active share and set the maximum for your next share.")
                        .font(.caption).foregroundStyle(Theme.textMuted)
                }
            }
            SettingsCard {
                Toggle("Review privacy choices before each share", isOn: $privacyVeil.reviewBeforeSharing)
                Text("Saved hidden-app and notification preferences are applied automatically. Enable review to customize apps or hide individual windows for a share.")
                    .font(.callout).foregroundStyle(Theme.textMuted)
                Button("Edit hidden apps and notification settings…") { selection = .privacy }
                    .buttonStyle(QuietButtonStyle())
            }
            SettingsCard {
                Label("Source selection", systemImage: "rectangle.dashed")
                    .font(.headline)
                Text("Choose a display, window, or region when you start sharing. Window shares show only that selected window and are view-only.")
                    .font(.callout).foregroundStyle(Theme.textMuted)
            }
        }
    }

    private var cameraSection: some View {
        SettingsPage(title: "Camera", subtitle: "Check framing and permission here. Your camera stays off in calls until you turn it on.") {
            SettingsCard {
                SettingsRow(title: "Preferred camera", detail: rtc.cameraDeviceNotice ?? cameraStatus,
                            symbol: "video") {
                    Picker("Preferred camera", selection: Binding(
                        get: { rtc.selectedCameraID ?? "" },
                        set: { id in if !id.isEmpty { Task { await rtc.selectCamera(id) } } }
                    )) {
                        if rtc.cameraDevices.isEmpty {
                            Text(permissions.camera ? "No camera found" : "Allow camera access to list devices").tag("")
                        }
                        ForEach(rtc.cameraDevices) { device in Text(device.name).tag(device.id) }
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 10) {
                    Text("Camera quality").font(.headline)
                    Picker("Camera quality", selection: Binding(
                        get: { rtc.cameraVideoQuality }, set: { rtc.setCameraVideoQuality($0) }
                    )) {
                        ForEach(CameraVideoQuality.allCases) { quality in Text(quality.title).tag(quality) }
                    }
                    .pickerStyle(.segmented)
                    Text("30 fps · quality applies the next time you turn video on. Actual capture depends on your camera and network.")
                        .font(.caption).foregroundStyle(Theme.textMuted)
                }
                Divider()
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: permissions.camera ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(permissions.camera ? Theme.online : Theme.textMuted)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Camera access").font(.headline)
                        Text("Permission is requested when you start a local preview or turn video on in a call.")
                            .font(.callout).foregroundStyle(Theme.textMuted)
                    }
                    Spacer()
                    Button(permissions.camera ? "System Settings" : permissions.cameraAuthorization.actionTitle) {
                        if permissions.camera { permissions.open("Privacy_Camera") }
                        else { Task { await permissions.requestCamera() } }
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("Camera check", systemImage: "video")
                                .font(.headline)
                            Text(cameraTest.isRunning
                                 ? "Live preview only. It stays on this Mac and is not shared."
                                 : "Start a local preview to check your selected camera before a call.")
                                .font(.callout).foregroundStyle(Theme.textMuted)
                        }
                        Spacer()
                        Button(cameraTest.isRunning ? "Stop preview" :
                            (permissions.camera ? "Test camera" : permissions.cameraAuthorization.actionTitle)) {
                            toggleCameraTest()
                        }
                        .disabled(store.activeRoom != nil || rtc.isCameraEnabled)
                    }
                    if let preview = cameraTest.previewSession {
                        CameraPreviewSurface(session: preview)
                            .frame(height: 210)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    if let message = cameraTest.message {
                        Text(message).font(.caption).foregroundStyle(Theme.attention)
                    }
                }
            }
        }
    }

    private func toggleMicrophoneTest() {
        if microphoneTest.isRunning {
            microphoneTest.stop()
            return
        }
        guard permissions.microphone else {
            let generation = mediaTests.generation
            Task {
                await permissions.requestMicrophone()
                permissions.refresh()
                if permissions.microphone, mediaTests.generation == generation { startMicrophoneTest() }
            }
            return
        }
        startMicrophoneTest()
    }

    private func startMicrophoneTest() {
        microphoneTest.start(
            deviceID: rtc.selectedAudioInputID,
            isDefault: rtc.audioInputDevices.first(where: { $0.id == rtc.selectedAudioInputID })?.isDefault ?? false
        )
    }

    private func toggleCameraTest() {
        if cameraTest.isRunning {
            cameraTest.stop()
            return
        }
        guard permissions.camera else {
            let generation = mediaTests.generation
            Task {
                await permissions.requestCamera()
                permissions.refresh()
                if permissions.camera, mediaTests.generation == generation { cameraTest.start(cameraID: rtc.selectedCameraID) }
            }
            return
        }
        cameraTest.start(cameraID: rtc.selectedCameraID)
    }

    private var privacySection: some View {
        SettingsPage(title: "Privacy veil", subtitle: "Keep selected apps out of a shared display. PairDesk applies these exclusions only after you choose a display in Apple's sharing picker.") {
            SettingsCard {
                if #available(macOS 15.2, *) {
                    if privacyVeil.applications.isEmpty {
                        ContentUnavailableView("No hidden apps", systemImage: "eye", description: Text("Add apps such as Messages or a password manager. Their windows will be excluded when you share a display."))
                            .frame(maxWidth: .infinity, minHeight: 130)
                            .multilineTextAlignment(.center)
                    } else {
                        ForEach(privacyVeil.applications) { app in
                            HStack(spacing: 12) {
                                Image(systemName: "eye.slash.fill").foregroundStyle(Theme.attention)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(app.name).font(.headline)
                                    Text(app.bundleIdentifier).font(.caption.monospaced()).foregroundStyle(Theme.textMuted)
                                }
                                Spacer()
                                Button(role: .destructive) { privacyVeil.remove(app) } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.plain).help("Remove \(app.name) from hidden apps")
                            }
                            .padding(.vertical, 5)
                            if app.id != privacyVeil.applications.last?.id { Divider() }
                        }
                    }
                    HStack(spacing: 16) {
                        Text("App exclusions hide every window of that app. To share just one window, choose Window when you share.")
                            .font(.caption).foregroundStyle(Theme.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button { privacyVeil.addApplicationsFromPanel() } label: {
                            Label("Add apps", systemImage: "plus")
                        }
                        .buttonStyle(PrimaryButtonStyle())
                        .fixedSize()
                    }
                } else {
                    Label("App hiding requires macOS 15.2 or later", systemImage: "info.circle")
                    Text("You can still share a specific window instead of a full display.")
                        .font(.callout).foregroundStyle(Theme.textMuted)
                }
            }
            SettingsCard {
                if #available(macOS 15.2, *) {
                    Toggle("Hide notification banners while sharing a display", isOn: $privacyVeil.hideNotificationBanners)
                        .font(.headline)
                    Text("PairDesk excludes Notification Center from the selected display before capture starts. If macOS does not expose Notification Center for filtering, the display share is cancelled. This setting does not change macOS Focus or affect window shares.")
                        .font(.callout).foregroundStyle(Theme.textMuted)
                } else {
                    Label("Notification hiding requires macOS 15.2 or later", systemImage: "info.circle")
                    if privacyVeil.hideNotificationBanners {
                        Button("Turn off notification hiding") { privacyVeil.hideNotificationBanners = false }
                            .buttonStyle(QuietButtonStyle())
                    }
                    Text("No screen is shared with this filter on older versions.")
                        .font(.callout).foregroundStyle(Theme.textMuted)
                }
                if privacyVeil.hideNotificationBanners {
                    Text("Remote control stays available unless you also hide another app. PairDesk will stop sharing if Notification Center starts while its filter is unavailable.")
                        .font(.caption).foregroundStyle(Theme.attention)
                }
            }
            Text("App and notification settings apply to the next display share. After the Apple picker, you can hide individual visible windows for that share; the window selection is not saved. PairDesk stops sharing if a protected app opens or closes.")
                .font(.caption).foregroundStyle(Theme.textMuted).fixedSize(horizontal: false, vertical: true)
            SettingsCard {
                Label("Browser tabs", systemImage: "safari").font(.headline)
                Text("macOS shares or excludes windows and apps, not individual browser tabs. Hide the whole browser app, or share a different window.")
                    .font(.callout).foregroundStyle(Theme.textMuted)
            }
            if !rtc.privacyVeilAppNames.isEmpty || !rtc.privacyVeilWindowNames.isEmpty {
                SettingsCard {
                    Label("Currently hidden", systemImage: "eye.slash.fill").font(.headline)
                    if !rtc.privacyVeilAppNames.isEmpty {
                        Text("Apps: \(rtc.privacyVeilAppNames.joined(separator: ", "))")
                            .font(.callout).foregroundStyle(Theme.textMuted)
                    }
                    if !rtc.privacyVeilWindowNames.isEmpty {
                        Text("Windows: \(rtc.privacyVeilWindowNames.joined(separator: ", "))")
                            .font(.callout).foregroundStyle(Theme.textMuted)
                    }
                    Text("Remote control is disabled while protected content is hidden.")
                        .font(.caption).foregroundStyle(Theme.textMuted)
                }
            }
            if rtc.privacyVeilNotificationsHidden {
                SettingsCard {
                    Label("Notification banners hidden", systemImage: "bell.slash.fill").font(.headline)
                    Text("Notification Center is excluded from this display share on this Mac.")
                        .font(.callout).foregroundStyle(Theme.textMuted)
                }
            }
        }
    }

    private var permissionsSection: some View {
        SettingsPage(title: "Permissions", subtitle: "Each permission is requested only when you use its feature. You can still join calls and view shares without optional access.") {
            SettingsCard {
                permissionRow("Microphone", detail: "Needed to speak on a call.", granted: permissions.microphone,
                              allowTitle: permissions.microphoneAuthorization.actionTitle,
                              allow: { Task { await permissions.requestMicrophone() } }, settings: { permissions.open("Privacy_Microphone") })
                Divider()
                permissionRow("Camera", detail: "Optional video, turned on only by you.", granted: permissions.camera,
                              allowTitle: permissions.cameraAuthorization.actionTitle,
                              allow: { Task { await permissions.requestCamera() } }, settings: { permissions.open("Privacy_Camera") })
                Divider()
                permissionRow("Accessibility", detail: "Optional remote mouse and keyboard control on your Mac.", granted: permissions.accessibility,
                              allowTitle: permissions.accessibilityPromptRequested ? "Open Settings" : "Allow",
                              allow: { permissions.requestAccessibility() }, settings: { permissions.open("Privacy_Accessibility") })
                if !permissions.accessibility {
                    Text("macOS applies this permission to the exact PairDesk copy. Current copy: \(Bundle.main.bundleURL.path)")
                        .font(.caption).foregroundStyle(Theme.textMuted).textSelection(.enabled)
                }
                Divider()
                SettingsRow(title: "Screen sharing", detail: "Choose a display or window in Apple's picker each time. No separate broad screen-recording permission is used.", symbol: "display") {
                    Text("Per share").font(.callout).foregroundStyle(Theme.textMuted)
                }
            }
            HStack {
                Text("Permission status refreshes automatically when you return from System Settings.")
                    .font(.caption).foregroundStyle(Theme.textMuted)
                Spacer()
                Button("Check again") { permissions.refresh() }
            }
        }
    }

    private var cameraStatus: String {
        if !permissions.camera {
            return "Allow camera access to list devices. PairDesk only turns the camera on when you start a local preview or video."
        }
        if rtc.cameraDevices.isEmpty { return "No camera found. Voice and screen sharing remain available." }
        return rtc.isCameraEnabled ? "Camera is on for this call." : "Camera is off. Turn it on from the call controls."
    }

    private func permissionRow(_ title: String, detail: String, granted: Bool, allowTitle: String = "Allow",
                               allow: @escaping () -> Void, settings: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(granted ? Theme.online : Theme.textMuted)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(Theme.textMuted)
            }
            Spacer()
            Button(granted ? "System Settings" : allowTitle) { granted ? settings() : allow() }
        }
        .padding(.vertical, 5)
    }
}

private struct SettingsMenuChoice: Identifiable {
    let id: String
    let title: String
}

private struct SettingsMenuPicker: View {
    let title: String
    let choices: [SettingsMenuChoice]
    @Binding var selection: String

    private var selectedTitle: String {
        choices.first(where: { $0.id == selection })?.title ?? choices.first?.title ?? "Choose…"
    }

    var body: some View {
        Menu {
            ForEach(choices) { choice in
                Button {
                    selection = choice.id
                } label: {
                    if choice.id == selection {
                        Label(choice.title, systemImage: "checkmark")
                    } else {
                        Text(choice.title)
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Text(selectedTitle).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.textMuted)
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(width: 250, alignment: .trailing)
            .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.08)))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 250, alignment: .trailing)
        .accessibilityLabel("\(title): \(selectedTitle)")
    }
}

private struct SettingsSidebarRow: View {
    let section: PairDeskSettingsSection
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: section.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 18)
                Text(section.rawValue)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                Spacer(minLength: 0)
            }
            .foregroundStyle(isSelected ? Color.white : Theme.textMuted)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(
                isSelected ? Theme.accent.opacity(0.9) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(section.rawValue)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct SettingsPage<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.largeTitle.bold())
            Text(subtitle).font(.callout).foregroundStyle(Theme.textMuted).fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 8)
            content
        }
    }
}

private struct SettingsCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) { content }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surfaceRaised.opacity(0.48), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct SettingsRow<Control: View>: View {
    let title: String
    let detail: String
    let symbol: String
    @ViewBuilder var control: Control

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 16)).foregroundStyle(Theme.accent).frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.caption).foregroundStyle(Theme.textMuted).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            control
        }
        .padding(.vertical, 5)
    }
}
