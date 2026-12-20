// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 125hz
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import SwiftUI
import UIKit
import UniformTypeIdentifiers

// First-run setup for JIT, Steam sign-in, Madeira Dock, Wine Mono and the Visual C++
// runtime (docs/LIBRARY.md).
// On a new install, and once after an update that raises the setup revision
// (`madeiraOnboardingRevision` in UserDefaults, which iOS removes with the app,
// is below OnboardingRules.revision), the library opens a full-screen setup: welcome, JIT,
// Steam sign-in, Valve's client components for Madeira Dock (only when Dock is
// available), Wine Mono (only when this device has none), Microsoft's Visual C++ runtime
// (only while the prefix lacks it), done. After an update, only the pages added since the
// revision this device last saw are shown. Every step can be skipped. Settings › JIT or
// Settings › Steam can reopen it in full. env.MADEIRA_ONBOARDING = 0 never opens it.
//
// The JIT page offers three ways in (in-app pairing on iOS 27, a pairing
// file from a computer, StikDebug), each with its own numbered steps. It stores
// only the chosen method and, when selected, pairs on this device through
// OnDevicePairing or imports the pairing file through JITCoordinator.
// Sign-in goes through SteamSignIn (the
// token stays in its Keychain store) and the components through
// MadeiraDockModel.prepareClient(), which downloads and verifies files without
// starting Wine; the Visual C++ runtime through VCRedistModel.install(), which takes the
// DLLs out of Microsoft's installers on the device. Setup starts no Wine session and
// changes no JIT pool, engine switch or launch configuration.
// Log tag: [onboarding] (no account names, tokens or paths).

// MARK: - Rules (Foundation and MadeiraConfig only; tests/host/check-onboarding.py compiles this part)

enum OnboardingRules {
    /// The setup revision this device last finished or skipped. Raise `revision` in a
    /// release whose setup every existing install should see once.
    static let revisionKey = "madeiraOnboardingRevision"
    /// 1 was the first setup, stored as `madeiraOnboardingDone` (no longer read); 2 adds
    /// Install LocalDevVPN, on-device pairing and the Madeira JIT shortcut; 3 adds the
    /// Wine Mono download.
    static let revision = 4

    /// `env.MADEIRA_ONBOARDING = 0` (madeira.cfg or the environment) never opens
    /// setup and hides "Run setup again". On by default.
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_ONBOARDING") }

    enum Step: String, CaseIterable {
        case welcome, localDevVPN = "localdevvpn", jit, signIn = "sign-in", dockClient = "dock-client",
             wineMono = "wine-mono", vcRedist = "vc-redist", done

        /// The revision whose setup first had this page.
        var introduced: Int {
            switch self {
            case .localDevVPN: return 2
            case .wineMono: return 3
            case .vcRedist: return 4
            default: return 1
            }
        }
    }

    /// LocalDevVPN comes first when it is not installed (`localDevVPN`): every JIT way
    /// reaches this device through it. JIT is always offered. Sign-in is offered when
    /// Steam sign-in is enabled, or when Madeira Dock is available (Dock needs a
    /// sign-in). Valve's client components are offered only when Dock is available,
    /// Wine Mono only when this device has none (`wineMono`), the Visual C++ runtime only
    /// when the prefix does not have it yet (`vcRedist`). With `since` (the revision this
    /// device last saw, after an update) only the pages added after it are offered.
    static func steps(signIn: Bool, dock: Bool, localDevVPN: Bool = false, wineMono: Bool = false,
                      vcRedist: Bool = false, since: Int = 0) -> [Step] {
        var list: [Step] = [.welcome]
        if localDevVPN { list.append(.localDevVPN) }
        list.append(.jit)
        if signIn || dock { list.append(.signIn) }
        if dock { list.append(.dockClient) }
        if wineMono { list.append(.wineMono) }
        if vcRedist { list.append(.vcRedist) }
        list.append(.done)
        return since > 0 ? list.filter { $0 == .welcome || $0 == .done || $0.introduced > since } : list
    }

    /// Whether there is anything to set up between the welcome and done pages.
    static func hasSetup(_ steps: [Step]) -> Bool {
        steps.contains(.jit) || steps.contains(.signIn) || steps.contains(.dockClient) || steps.contains(.wineMono)
            || steps.contains(.vcRedist)
    }

    /// Whether setup opens by itself when the library appears.
    static func shouldShow(seen: Int, enabled: Bool, steps: [Step]) -> Bool {
        enabled && seen < revision && hasSetup(steps)
    }

    /// The page after `step`, or nil when setup is finished.
    static func next(after step: Step, in steps: [Step]) -> Step? {
        guard let index = steps.firstIndex(of: step), index + 1 < steps.count else { return nil }
        return steps[index + 1]
    }

    /// "Step n of m" for the pages between welcome and done; nil on those two.
    static func position(of step: Step, in steps: [Step]) -> (number: Int, count: Int)? {
        let middle = steps.filter { $0 != .welcome && $0 != .done }
        guard let index = middle.firstIndex(of: step) else { return nil }
        return (index + 1, middle.count)
    }
}

// MARK: - Setup model

@MainActor final class OnboardingModel: ObservableObject {
    static let shared = OnboardingModel()
    typealias Step = OnboardingRules.Step

    @Published var presented = false
    @Published private(set) var step: Step = .welcome
    /// Considered once per app run, when the library first appears.
    private var considered = false

    static var enabled: Bool { OnboardingRules.enabled }
    /// 0 on a new install, and on one that finished setup before revisions (revision 1).
    static var seen: Int { UserDefaults.standard.integer(forKey: OnboardingRules.revisionKey) }

    /// LocalDevVPN was missing when setup opened, so its page is offered. Fixed for that
    /// run of setup: installing it on the way does not renumber the steps.
    private var offerLocalDevVPN = false
    /// The same for Wine Mono: offered when this device had none when setup opened.
    private var offerWineMono = !WineMonoModel.available
    /// The same for the Visual C++ runtime (VCRedist.swift): offered, when its switch is on,
    /// while the device does not hold the pinned runtime.
    private var offerVCRedist = false
    /// The revision this device had seen when setup opened by itself after an update (only
    /// the pages added since are shown); 0 for a new install and for Run setup again.
    @Published private(set) var since = 0
    var steps: [Step] { steps(since: since) }
    private func steps(since: Int) -> [Step] {
        OnboardingRules.steps(signIn: SteamSignIn.isEnabled, dock: MadeiraDock.enabled, localDevVPN: offerLocalDevVPN,
                              wineMono: offerWineMono, vcRedist: offerVCRedist, since: since)
    }
    private static func vcRedistOffered() -> Bool {
        guard VCRedistModel.enabled else { return false }
        VCRedistModel.shared.refresh()
        return !VCRedistModel.shared.complete
    }
    /// Setup can be opened: enabled, and something to set up.
    var available: Bool { Self.enabled && OnboardingRules.hasSetup(steps(since: 0)) }

    private init() {}

    /// The library appeared: open setup once on a new install, and once after an update
    /// that raised the setup revision.
    func presentIfNeeded() {
        guard !considered else { return }
        considered = true
        offerWineMono = !WineMonoModel.available
        offerVCRedist = Self.vcRedistOffered()
        guard OnboardingRules.shouldShow(seen: Self.seen, enabled: Self.enabled, steps: steps(since: Self.seen)) else { return }
        open(reason: "revision \(Self.seen)->\(OnboardingRules.revision)", since: Self.seen)
    }

    /// Settings › Steam › Run setup again.
    func rerun() { open(reason: "settings", since: 0) }

    private func open(reason: String, since: Int) {
        // Never over a running session.
        guard available, LibraryModel.shared.current == nil, wine_process_is_running() == 0 else { return }
        offerLocalDevVPN = !LocalDevVPN.isInstalled
        offerWineMono = !WineMonoModel.available
        offerVCRedist = Self.vcRedistOffered()
        self.since = since
        LogStore.shared.log("[onboarding] shown reason=\(reason) steps=\(steps.map(\.rawValue).joined(separator: ","))")
        go(.welcome)
        presented = true
    }

    func go(_ next: Step) {
        step = next
        LogStore.shared.log("[onboarding] step=\(next.rawValue)")
    }

    func next() {
        guard let following = OnboardingRules.next(after: step, in: steps) else { finish(); return }
        go(following)
    }

    /// "Skip setup" on the welcome page: done, and not shown again.
    func skip() {
        UserDefaults.standard.set(OnboardingRules.revision, forKey: OnboardingRules.revisionKey)
        LogStore.shared.log("[onboarding] skipped")
        close()
    }

    func finish() {
        UserDefaults.standard.set(OnboardingRules.revision, forKey: OnboardingRules.revisionKey)
        LogStore.shared.log("[onboarding] done")
        close()
    }

    private func close() {
        EndedSessionSurface.hide(reason: "setup-closed")
        presented = false
    }
}

// MARK: - Setup screens

struct OnboardingView: View {
    @ObservedObject private var model = OnboardingModel.shared
    @ObservedObject private var jit = JITCoordinator.shared
    @ObservedObject private var pairing = OnDevicePairing.shared
    @ObservedObject private var signIn = SteamSignInModel.shared
    @ObservedObject private var dock = MadeiraDockModel.shared
    @ObservedObject private var shortcut = JITNetworkShortcut.shared
    @ObservedObject private var mono = WineMonoModel.shared
    @ObservedObject private var redist = VCRedistModel.shared
    @State private var showSignIn = false
    @State private var importingPairingFile = false
    @State private var pairingImportError: String?
    @State private var jitPath: JITSetupPath?
    /// Asked again whenever Madeira comes back to the front (from the App Store, say).
    @State private var localDevVPNInstalled = LocalDevVPN.isInstalled
    @State private var sharingShortcut = false
    @Environment(\.scenePhase) private var scenePhase

    enum JITSetupPath: String {
        case onDevice = "in-app", pairingFile = "pairing-file", stikDebug = "stikdebug"
        /// After a way in is set up (iOS 27): the Madeira JIT shortcut, on its own page.
        case shortcut
    }

    private var device: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }

    var body: some View {
        AppNavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let position = OnboardingRules.position(of: model.step, in: model.steps), position.count > 1 {
                        Text("第 \(position.number) 步，共 \(position.count) 步")
                            .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    }
                    switch model.step {
                    case .welcome: welcome
                    case .localDevVPN: localDevVPNPage
                    case .jit: jitPage
                    case .signIn: signInPage
                    case .dockClient: dockClientPage
                    case .wineMono: wineMonoPage
                    case .vcRedist: vcRedistPage
                    case .done: donePage
                    }
                }
                .padding(24).frame(maxWidth: 560, alignment: .leading).frame(maxWidth: .infinity)
                .animation(.default, value: jitPath)
                .animation(.default, value: pairing.phase)
            }
            .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        }
        .interactiveDismissDisabled()
        .sheet(isPresented: $showSignIn) { SteamSignInView() }
        .fileImporter(isPresented: $importingPairingFile,
                      allowedContentTypes: [.propertyList, .data]) { result in
            switch result {
            case .success(let url):
                jit.importPairingFile(url)
                if jit.pairingImported {
                    jit.method = .builtIn
                    pairingImportError = nil
                    LogStore.shared.log("[onboarding] JIT method=built-in pairing=imported")
                }
            case .failure(let failure):
                pairingImportError = failure.localizedDescription
                LogStore.shared.log("[onboarding] pairing import failed")
            }
        }
        .onAppear {
            jit.refreshPairingStatus()
            signIn.refresh()
            dock.refresh()
            localDevVPNInstalled = LocalDevVPN.isInstalled
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { localDevVPNInstalled = LocalDevVPN.isInstalled }
        }
    }

    private func header(_ title: LocalizedStringKey, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: symbol).font(.system(size: 44)).foregroundStyle(.tint).accessibilityHidden(true)
            Text(title).font(.title.bold()).accessibilityAddTraits(.isHeader)
        }
    }

    private func primary(_ title: LocalizedStringKey, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 36)
        }.buttonStyle(.borderedProminent).controlSize(.large)
    }

    private func secondary(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(title, action: action).frame(maxWidth: .infinity, minHeight: 44)
    }

    private func point(_ number: Int, _ text: LocalizedStringKey, done: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            ZStack {
                if done {
                    Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(.green)
                } else {
                    Text("\(number)").font(.subheadline.weight(.bold))
                }
            }
            .frame(width: 26, height: 26)
            .background((done ? Color.green : Color.accentColor).opacity(0.15), in: Circle()).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(done ? .secondary : .primary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(done ? Text("完成") : Text(""))
    }

    // MARK: Pages

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 20) {
            Image(systemName: "gamecontroller.fill").font(.system(size: 52)).foregroundStyle(.tint).accessibilityHidden(true)
            if model.since > 0 {
                // After an update: only the pages added since this device last ran setup.
                Text("Madeira 新功能").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                Text("上次运行设置向导后，Madeira 新增了需要配置的内容：").font(.title3)
            } else {
                Text("欢迎使用 Madeira").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                Text("Madeira 可在你的 \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone").")
                    .font(.title3)
                Text("只需完成几个可选步骤即可开始使用：").foregroundStyle(.secondary)
            }
            let offered = offeredSetupSteps
            ForEach(offered.indices, id: \.self) { index in point(index + 1, offered[index]) }
            primary("开始使用", symbol: "arrow.right") { model.next() }.padding(.top, 8)
            secondary("跳过设置") { model.skip() }
        }
    }

    private var offeredSetupSteps: [LocalizedStringKey] {
        let pages = model.steps
        var offered: [LocalizedStringKey] = []
        if pages.contains(.localDevVPN) { offered.append("Install LocalDevVPN, which Madeira enables JIT through.") }
        if pages.contains(.jit) { offered.append("Choose how Madeira enables JIT.") }
        if pages.contains(.signIn) { offered.append("Sign in to Steam in Madeira.") }
        if pages.contains(.dockClient) { offered.append("Download Valve's Steam client components for Madeira Dock.") }
        if pages.contains(.wineMono) { offered.append("Download Wine Mono, for games built on .NET Framework.") }
        if pages.contains(.vcRedist) { offered.append("Install Microsoft's Visual C++ runtime, which many games need.") }
        return offered
    }

    /// LocalDevVPN first, offered only when it was missing: every JIT way reaches this
    /// device through it. LocalDevVPN.isInstalled asks iOS whether an app handles
    /// localdevvpn:// (canOpenURL; the scheme is declared in Info.plist), so nothing opens.
    private var localDevVPNPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            header("安装 LocalDevVPN", symbol: "network")
            Text("Madeira 通过 LocalDevVPN 启用 JIT。LocalDevVPN 是一款免费 App，可为 Madeira 提供连接这台 \(device) 的网络通道。请先从 App Store 安装，然后返回此处。")
                .fixedSize(horizontal: false, vertical: true)
            if localDevVPNInstalled {
                Label("已安装 LocalDevVPN", systemImage: "checkmark.circle.fill")
                    .font(.headline).foregroundStyle(.green)
                primary("继续", symbol: "arrow.right") { model.next() }
            } else {
                primary("获取 LocalDevVPN", symbol: "arrow.down.app") {
                    LogStore.shared.log("[onboarding] LocalDevVPN app-store")
                    UIApplication.shared.open(LocalDevVPN.appStore)
                }
                secondary("我稍后再做") { model.next() }
            }
        }
    }

    // JIT: pick one of three ways in, then follow its numbered steps.

    private var pairedOnDevice: Bool { jit.pairingImported && jit.pairingSource == .onDevice }
    private var fileImported: Bool { jit.pairingImported && jit.pairingSource == .imported }

    @ViewBuilder private var jitPage: some View {
        switch jitPath {
        case nil: jitChoices
        case .onDevice: onDeviceGuide
        case .pairingFile: pairingFileGuide
        case .stikDebug: stikDebugGuide
        case .shortcut: shortcutPage
        }
    }

    private var jitChoices: some View {
        VStack(alignment: .leading, spacing: 18) {
            header("设置 JIT", symbol: "bolt.fill")
            Text("JIT 可让 Madeira 运行 Windows 代码。请选择让这台 \(device) 启用 JIT 的方式。")
            VStack(spacing: 12) {
                jitChoice("In-app", symbol: "iphone.radiowaves.left.and.right",
                          detail: !OnDevicePairing.isSupported ? LocalizedStringKey("Needs iOS 27 or later.")
                              : pairedOnDevice ? LocalizedStringKey("Paired on this \(device).")
                              : LocalizedStringKey("Pair this \(device) with Madeira in Settings. No computer needed."),
                          done: pairedOnDevice, enabled: OnDevicePairing.isSupported) { choose(.onDevice) }
                jitChoice("In-app with pairing file", symbol: "doc.badge.plus",
                          detail: fileImported ? LocalizedStringKey("Pairing file imported.") : LocalizedStringKey("Use a pairing file made on a computer."),
                          done: fileImported) { choose(.pairingFile) }
                jitChoice("StikDebug", symbol: "ant",
                          detail: "Enable JIT with the StikDebug app.",
                          done: jit.method == .stikDebug) { choose(.stikDebug) }
            }
            secondary("我稍后再做") { model.next() }
        }
    }

    private var onDeviceGuide: some View {
        VStack(alignment: .leading, spacing: 18) {
            header("在此 \(device) 上配对", symbol: "iphone.radiowaves.left.and.right")
            VStack(alignment: .leading, spacing: 14) {
                point(1, "Turn on Wi-Fi, then tap **Start pairing** and allow Local Network access.",
                      done: pairing.phase != .idle || pairedOnDevice)
                point(2, "Open Settings › Privacy & Security › Developer Mode, scroll down and tap **Pair with \(OnDevicePairing.hostName)**.",
                      done: pairing.isShowingPin || pairedOnDevice)
                point(3, "Enter the code Madeira shows. It's also in the banner at the top of the screen and in a notification.",
                      done: pairedOnDevice)
            }
            if pairedOnDevice {
                Label("已在这台 \(device) 上完成配对", systemImage: "checkmark.circle.fill")
                    .font(.headline).foregroundStyle(.green)
                vpnNote
                primary("继续", symbol: "arrow.right") { useBuiltIn() }
                secondary("重新配对") { startPairing() }
            } else {
                primary("开始配对", symbol: "dot.radiowaves.left.and.right") { startPairing() }
                    .disabled(pairing.active)
                OnDevicePairingPanel()
            }
            secondary("返回选项") { leaveGuide() }
        }
    }

    private var pairingFileGuide: some View {
        VStack(alignment: .leading, spacing: 18) {
            header("使用配对文件", symbol: "doc.badge.plus")
            VStack(alignment: .leading, spacing: 14) {
                point(1, "On a computer, make this \(device)'s pairing file with the [StikDebug pairing-file guide](https://github.com/StikDebug/StikDebug-Guide/blob/main/pairing_file.md).",
                      done: fileImported)
                point(2, "Save it to Files or AirDrop it to this \(device).", done: fileImported)
                point(3, "Tap **Choose pairing file** and pick it.", done: fileImported)
            }
            Label("配对文件保存在这台 \(device) 的钥匙串中。", systemImage: "lock.fill")
                .font(.subheadline).foregroundStyle(.secondary)
            if fileImported {
                Label("已导入配对文件", systemImage: "checkmark.circle.fill")
                    .font(.headline).foregroundStyle(.green)
                vpnNote
                primary("继续", symbol: "arrow.right") { useBuiltIn() }
                secondary("选择其他配对文件") { importPairingFile() }
            } else {
                primary("选择配对文件", symbol: "folder") { importPairingFile() }
            }
            if let error = pairingImportError ?? jit.error {
                Label(error, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
            }
            secondary("返回选项") { leaveGuide() }
        }
    }

    private var stikDebugGuide: some View {
        VStack(alignment: .leading, spacing: 18) {
            header("使用 StikDebug", symbol: "ant")
            VStack(alignment: .leading, spacing: 14) {
                point(1, "Install [StikDebug](https://github.com/StikDebug/StikDebug/releases/latest) and import this \(device)'s pairing file into it.")
                point(2, "Install and connect [LocalDevVPN](https://apps.apple.com/us/app/localdevvpn/id6755608044).")
                point(3, "When you play, Madeira opens StikDebug to enable JIT, then comes back.")
            }
            primary("使用 StikDebug", symbol: "arrow.right") {
                jit.method = .stikDebug
                LogStore.shared.log("[onboarding] JIT method=StikDebug")
                finishJIT()
            }
            secondary("返回选项") { leaveGuide() }
        }
    }

    /// Only on iOS 26: from iOS 27 the Connect automatically page that follows the guide
    /// covers LocalDevVPN.
    @ViewBuilder private var vpnNote: some View {
        if !JITShortcutFile.supported { vpnNoteLabel }
    }

    private var vpnNoteLabel: some View {
        Label {
            Text("开始游戏前，请先连接 [LocalDevVPN](https://apps.apple.com/us/app/localdevvpn/id6755608044)。Madeira 会通过它启用 JIT。")
        } icon: {
            Image(systemName: "network")
        }
        .font(.subheadline).foregroundStyle(.secondary)
    }

    private func jitChoice(_ title: LocalizedStringKey, symbol: String, detail: LocalizedStringKey, done: Bool, enabled: Bool = true,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: symbol).font(.title2).foregroundStyle(.tint).frame(width: 36)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline).foregroundStyle(.primary)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if done {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                }
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.5)
    }

    private func choose(_ way: JITSetupPath) {
        pairingImportError = nil
        LogStore.shared.log("[onboarding] JIT way=\(way.rawValue)")
        jitPath = way
    }

    private func leaveGuide() {
        if pairing.active { pairing.cancel() }
        jitPath = nil
    }

    private func startPairing() {
        pairingImportError = nil
        LogStore.shared.log("[onboarding] JIT in-app pairing started")
        pairing.start()
    }

    private func importPairingFile() {
        pairingImportError = nil
        importingPairingFile = true
    }

    private func useBuiltIn() {
        jit.method = .builtIn
        LogStore.shared.log("[onboarding] JIT method=built-in")
        finishJIT()
    }

    /// A way in is set up: the Madeira JIT shortcut's page on iOS 27, else the next step.
    private func finishJIT() {
        if JITShortcutFile.supported, JITShortcutFile.url != nil {
            jitPath = .shortcut
        } else {
            model.next()
        }
    }

    /// The Madeira JIT shortcut (iOS 27; JITShortcutFile), on its own page so the JIT
    /// guides fit on one screen. Add it from its iCloud link (straight to Add Shortcut)
    /// or, with no internet connection, the local copy through the share sheet; then turn
    /// it on.
    /// It drives LocalDevVPN with LocalDevVPN's own Shortcuts action.
    private var shortcutPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            header("自动连接", symbol: "bolt.horizontal.circle")
            Text("使用 \(JITNetworkShortcut.name) 快捷指令时，点按“启用 JIT”即可自动连接 LocalDevVPN。如果没有 Wi-Fi，快捷指令会暂时关闭蜂窝数据；游戏启动后会恢复蜂窝数据和之前使用的 VPN。")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 14) {
                point(1, "Install [LocalDevVPN](https://apps.apple.com/us/app/localdevvpn/id6755608044).",
                      done: LocalDevVPN.isInstalled)
                point(2, "Tap **Add the shortcut**, then **Add Shortcut** in Shortcuts.")
                point(3, "Turn on **Use it for JIT**.", done: shortcut.enabled)
            }
            Button {
                LogStore.shared.log("[jit-shortcut] add: iCloud link")
                UIApplication.shared.open(JITShortcutFile.iCloudLink)
            } label: {
                Label("添加快捷指令", systemImage: "plus.square.on.square")
                    .font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 36)
            }
            .buttonStyle(.bordered).controlSize(.large)
            if let url = JITShortcutFile.url {
                // Phase 2 (iOS 15.6): ShareLink（16+）→ UIActivityViewController sheet
                Button {
                    sharingShortcut = true
                } label: {
                    Text("没有网络连接？请先添加本地副本，然后在弹出的分享菜单中选择“快捷指令”App。")
                        .font(.footnote).frame(maxWidth: .infinity)
                }
                .sheet(isPresented: $sharingShortcut) {
                    if let url = JITShortcutFile.url {
                        ActivityShareSheet(items: [url])
                    }
                }
            }
            Toggle("将其用于 JIT", isOn: $shortcut.enabled)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            primary("继续", symbol: "arrow.right") {
                LogStore.shared.log("[onboarding] JIT shortcut on=\(shortcut.enabled ? 1 : 0)")
                model.next()
            }
        }
    }

    private var signInPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            header("登录 Steam", symbol: "person.crop.circle.badge.checkmark")
            Text(model.steps.contains(.dockClient)
                 ? L("When you start a game with Madeira Dock, Madeira hands this sign-in to Valve's own Steam client, which signs in and checks your license.")
                 : L("Madeira keeps a Steam sign-in so it can start your Steam games with your own account."))
            VStack(alignment: .leading, spacing: 10) {
                Label("你的密码只会发送给 Steam，不会被保存。", systemImage: "lock.fill")
                Label("登录状态会保存在本设备的钥匙串中，直到你退出登录。", systemImage: "iphone")
            }.font(.subheadline).foregroundStyle(.secondary)
            if let name = signIn.accountName {
                Label("已登录为 \(name)", systemImage: "checkmark.circle.fill").font(.headline).foregroundStyle(.green)
                primary("继续", symbol: "arrow.right") { model.next() }
                secondary("使用其他账户") {
                    LogStore.shared.log("[onboarding] sign-in replaced")
                    signIn.signOut(); showSignIn = true
                }
            } else {
                primary("登录 Steam", symbol: "person.crop.circle") { showSignIn = true }
                secondary("稍后设置") { model.next() }
            }
        }
    }

    private var dockClientPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            header("准备 Madeira Dock", symbol: "shippingbox")
            Text("Madeira Dock 可通过 Valve 自家的 Steam 客户端启动已安装的 Steam 游戏，无需打开 Steam 桌面窗口。它需要客户端组件，Madeira 会从 Valve 下载这些组件。")
            if dock.clientInstalled {
                Label("Valve 客户端组件已安装。", systemImage: "checkmark.circle.fill")
                    .font(.headline).foregroundStyle(.green)
                primary("继续", symbol: "arrow.right") { model.next() }
            } else {
                Text("从 Valve 更新服务器下载，大小约 84 MB（含 Steam 视频组件依赖的 FFmpeg 运行库），并使用固定的 SHA-256 校验值验证。此过程不会启动 Windows 会话。")
                    .font(.subheadline).foregroundStyle(.secondary)
                if dock.preparing {
                    HStack(spacing: 12) { ProgressView(); Text(dock.progress).foregroundStyle(.secondary) }
                } else {
                    if let error = dock.error {
                        Label(error, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
                    }
                    primary(dock.error == nil ? LocalizedStringKey("Download components") : LocalizedStringKey("Try again"), symbol: "arrow.down.circle.fill") {
                        LogStore.shared.log("[onboarding] components download")
                        dock.prepareClient()
                    }
                }
                // A running download continues; Settings › Steam › Madeira Dock shows it.
                secondary("稍后设置") { model.next() }
            }
        }
    }

    /// Wine Mono, offered when this device has none: games built on .NET Framework need it.
    /// The download continues if the page is left; Settings › .NET Framework shows it.
    private var wineMonoPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            header("添加 .NET Framework 支持", symbol: "shippingbox.and.arrow.backward")
            Text("部分 Windows 游戏基于 Microsoft .NET Framework 开发。Madeira 使用 Wine Mono 运行它们；Wine Mono 是 Wine 项目的开源 .NET 运行时。")
            if mono.installed {
                Label("已安装 Wine Mono。", systemImage: "checkmark.circle.fill")
                    .font(.headline).foregroundStyle(.green)
                primary("继续", symbol: "arrow.right") { model.next() }
            } else {
                Text("Madeira 会从 WineHQ 下载 Wine Mono，下载大小约 42 MB，安装后约占用 130 MB。大多数游戏不需要它，也可以稍后在“设置”中安装。")
                    .font(.subheadline).foregroundStyle(.secondary)
                switch mono.phase {
                case .downloading(let f), .installing(let f):
                    VStack(alignment: .leading, spacing: 8) {
                        ProgressView(value: f)
                        Text(mono.status).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                    }
                case .idle:
                    if let error = mono.error {
                        Label(error, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
                    }
                    primary(mono.error == nil ? LocalizedStringKey("Download Wine Mono") : LocalizedStringKey("Try again"), symbol: "arrow.down.circle.fill") {
                        LogStore.shared.log("[onboarding] Wine Mono download")
                        mono.install()
                    }
                }
                secondary("稍后设置") { model.next() }
            }
        }
    }

    /// Microsoft's Visual C++ runtime (VCRedist.swift), offered while the device does not
    /// have the pinned version. The download is checked against pinned sums and the DLLs are
    /// taken out of the installers on the device: no Windows session, nothing restarts. Leaving
    /// the page keeps the download going; Settings › Visual C++ runtimes shows it.
    private var vcRedistPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            header("Install the Visual C++ runtime", symbol: "puzzlepiece.extension.fill")
            Text("Many Windows games are built with Microsoft Visual C++ and need its 2015-2022 runtime. Madeira downloads Microsoft's own installers and takes the runtime out of them, for 64-bit and 32-bit games alike. Games find it at their next start.")
            if redist.complete {
                Label("The Visual C++ 2015-2022 runtime is installed.", systemImage: "checkmark.circle.fill")
                    .font(.headline).foregroundStyle(.green)
                primary("Continue", symbol: "arrow.right") { model.next() }
            } else {
                Text("About \(VCRedistPin.totalMegabytes) MB from Microsoft's download servers, checked against pinned SHA-256 sums. No Windows session runs for this. The files stay as Microsoft shipped them, under Microsoft's licence terms for the redistributable.")
                    .font(.subheadline).foregroundStyle(.secondary)
                switch redist.phase {
                case .downloading(let f), .installing(let f):
                    VStack(alignment: .leading, spacing: 8) {
                        ProgressView(value: f)
                        Text(redist.status).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                    }
                case .idle:
                    if let error = redist.error {
                        Label(error, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
                    }
                    primary(redist.error == nil ? LocalizedStringKey("Download and install") : LocalizedStringKey("Try again"), symbol: "arrow.down.circle.fill") {
                        LogStore.shared.log("[onboarding] Visual C++ runtime install")
                        redist.install()
                    }
                }
                secondary("Set up later") { model.next() }
            }
        }
    }

    private var donePage: some View {
        VStack(alignment: .leading, spacing: 18) {
            header("一切就绪", symbol: "checkmark.seal.fill")
            if model.steps.contains(.jit) {
                Text("你可以在“设置”›“JIT”中更改 JIT 方式或导入配对文件。")
            }
            if model.steps.contains(.dockClient) {
                Text("“设置”›“Steam”›“Madeira Dock”会列出 Madeira 的 drive_c 中已安装的 Steam 游戏，并可直接启动这些游戏。")
            }
            if model.steps.contains(.wineMono) {
                Text("前往“设置”›“.NET Framework”可下载或移除 Wine Mono。")
            }
            if model.steps.contains(.vcRedist) {
                Text("前往“设置”›“Visual C++ 运行库”可重新安装或移除 Microsoft 运行库。")
            }
            Text("你可以在“设置”›“JIT”或“设置”›“Steam”中重新运行此设置向导。")
                .foregroundStyle(.secondary)
            primary("前往游戏库", symbol: "square.grid.2x2.fill") { model.finish() }
        }
    }
}

// MARK: - Settings › Steam

/// The library's Steam settings: the signed-in account, Sign in / Sign out
/// (SteamSignIn; the token stays in its Keychain store), Madeira Dock's sheet
/// and "Run setup again".
struct SteamSettingsSection: View {
    /// Opens Steam sign-in or Madeira Dock. LibraryView presents the sheet from the
    /// Settings Form: a sheet attached to this section closed again as soon as it
    /// slid up whenever the Form rebuilt its rows.
    let open: (SettingsSheet) -> Void
    @ObservedObject private var signIn = SteamSignInModel.shared
    @ObservedObject private var dock = MadeiraDockModel.shared
    @ObservedObject private var onboarding = OnboardingModel.shared
    @ObservedObject private var cloud = SteamCloudSetting.shared
    @State private var confirmSignOut = false
    /// Settings › Steam › Game language (SteamLanguage); "" follows the device.
    @State private var language = SteamLanguage.chosen ?? ""
    /// Settings › Steam › 下载服务器：自动 / 指定地区。
    @State private var serverMode: ServerMode = ServerMode(SteamServerChoice.current)
    @State private var regionCell = SteamServerChoice.current.cellID.map(Int.init) ?? 47
    /// Settings › Steam › 同一网络中的 PC 下载 (SteamLANSetting)。
    @State private var lanOn = SteamLANSetting.enabled
    /// 固定 PC 地址；空值时由 Steam 自动查找。
    @State private var lanHost = SteamLANSetting.host

    enum ServerMode: Hashable {
        case auto, region

        init(_ choice: SteamServerChoice) {
            switch choice {
            case .auto: self = .auto
            case .region: self = .region
            }
        }
    }

    /// Shown when Steam sign-in or Madeira Dock is available.
    static var shown: Bool { SteamSignIn.isEnabled || MadeiraDock.enabled }

    private func saveServerChoice() {
        let choice: SteamServerChoice
        switch serverMode {
        case .auto: choice = .auto
        case .region: choice = .region(regionCell)
        }
        choice.save()
    }

    var body: some View {
        Section {
            if let name = signIn.accountName {
                LabeledContent15("登录为", value: name)
                Button("退出 Steam 登录", role: .destructive) { confirmSignOut = true }
            } else {
                Button { open(.steamSignIn) } label: { Label("登录 Steam", systemImage: "person.crop.circle.badge.plus") }
            }
            Picker("游戏语言", selection: $language) {
                Text("设备语言（\(SteamLanguage.name(SteamLanguage.device))）").tag("")
                ForEach(SteamLanguage.all, id: \.code) { Text($0.name).tag($0.code) }
            }
            .pickerStyleNavigationLink15()
            .onChange(of: language) { value in SteamLanguage.choose(value.isEmpty ? nil : value) }
            Picker("下载服务器", selection: $serverMode) {
                Text("自动（Valve 分配）").tag(ServerMode.auto)
                Text("指定下载地区").tag(ServerMode.region)
            }
            .onChange(of: serverMode) { _ in saveServerChoice() }
            if serverMode == .region {
                Picker("下载地区", selection: $regionCell) {
                    ForEach(SteamServerChoice.regions, id: \.cell) { region in
                        Text(region.name).tag(region.cell)
                    }
                }
                .onChange(of: regionCell) { _ in saveServerChoice() }
            }
            Text("“自动”使用 Steam 分配的下载地区；“指定下载地区”按 Steam 客户端地区编号请求服务器。此设置只影响后续下载。")
                .font(.caption).foregroundStyle(.secondary)
            // 关闭时不会在开始游戏前检查或传输 Steam Cloud 存档。
            if SteamOwnedLibrary.enabled {
                Toggle("Steam Cloud 存档", isOn: $cloud.on)
                Toggle("从同一网络中的 PC 下载", isOn: $lanOn)
                    .onChange(of: lanOn) { value in SteamLANSetting.enabled = value }
                if lanOn {
                    LabeledContent15("PC 地址") {
                        TextField("自动查找", text: $lanHost)
                            .keyboardType(.decimalPad)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                            .foregroundStyle(lanHost.isEmpty || SteamLANSetting.isValidAddress(lanHost) ? Color.primary : Color.red)
                    }
                    .onChange(of: lanHost) { value in
                        let trimmed = value.trimmingCharacters(in: .whitespaces)
                        if trimmed.isEmpty || SteamLANSetting.isValidAddress(trimmed) { SteamLANSetting.host = trimmed }
                    }
                }
            }
            if MadeiraDock.enabled {
                Button { open(.dock) } label: { Label("Madeira Dock", systemImage: "shippingbox") }
                if let status = dock.status {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
            }
            if onboarding.available {
                Button { onboarding.rerun() } label: { Label("重新运行设置向导", systemImage: "wand.and.stars") }
            }
        } header: {
            Text("Steam")
        } footer: {
            Text("游戏语言：Steam 下载安装的语言，也是 Steam 通知游戏使用的语言。游戏不支持该语言时会使用英文；已安装游戏会保持原语言，直到你在游戏页面选择下载。\n\n同一网络中的 PC 下载：优先从同一网络中已安装且已更新该游戏的 PC 传输，其余文件再从 Steam 服务器下载。PC 端 Steam 需登录同一账号，并在“设置”›“下载”中启用“通过本地网络传输游戏文件”；下载或运行游戏时不会提供传输。Madeira 会通过 Steam 查找 PC；找不到时可填写它在本地网络中的 IP 地址。\n\nMadeira 会将 Steam 登录令牌保存在本设备的钥匙串中，仅供本设备使用。退出登录后会删除该令牌。")
        }
        .confirmationDialog("要退出 Steam 登录吗？", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("退出登录", role: .destructive) { signIn.signOut() }
        }
        .onAppear { signIn.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: SteamSignIn.didChange)) { _ in signIn.refresh() }
    }
}

// MARK: - Madeira Dock in the library

extension LibraryEntry {
    static let dockSessionID = UUID(uuidString: "5D0C4A3E-2B7F-4C61-9E0A-6B1D2F3C4E5A")!

    /// A Dock start from the library runs as a library session (full-screen
    /// view, starting screen, in-game menu, one session per run) with this
    /// entry. It is a desktop session: explorer's virtual desktop runs the
    /// host. It is never saved to the library.
    static func dockSession(title: String, width: Int, height: Int) -> LibraryEntry {
        var entry = LibraryEntry(title: title.isEmpty ? "Madeira Dock" : title, relativePath: "windows/system32/explorer.exe", bits: 64)
        entry.id = dockSessionID; entry.desktop = true; entry.resolution = "\(width)x\(height)"
        entry.graphicsAPI = "Madeira Dock"
        return entry
    }
}
