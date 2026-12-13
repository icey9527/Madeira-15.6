// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 125hz
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import SwiftUI

// Steam games in the library (docs/LIBRARY.md, "Steam setup", and
// docs/STEAM_LIBRARY.md): the games Steam has installed in the prefix, which is
// Madeira Dock's own discovery (MadeiraDock.games: Steam's
// appmanifest_<appid>.acf records in the client's library and the other C:
// libraries its libraryfolders.vdf lists), and the account's owned games that
// are not installed yet (SteamOwnedLibrary), which can be installed here.
// Play starts an installed game through Madeira Dock's launch path
// (ContentView.startDock), so Valve's own client signs in, checks the licence
// and starts it. No program names are involved: a game is its App ID.
// Log tag: [steam-games] (App IDs and counts only).

// MARK: - Rules (Foundation only; tests/host/check-onboarding.py compiles this part)

enum SteamGamesRules {
    /// One game of the section: installed by Steam, owned by the account, or both.
    struct Item: Identifiable, Equatable {
        let id: Int
        var name: String
        var installed: DockGame?
        var owned: SteamOwnedGame?
    }

    /// What a game's card says about it.
    enum Status: Equatable {
        case notInstalled, partlyInstalled, installed, updateAvailable
        case queued, downloading(Int), paused, failed

        /// The card's state pill, or nil for an installed game: its card shows only
        /// the pills of any library game (32-bit or 64-bit, graphics API, install
        /// size), and a newer build adds "Update" to them.
        var badge: String? {
            #if os(iOS)
            switch self {
            case .notInstalled: return L("Not installed")
            case .partlyInstalled: return L("Not fully installed")
            case .installed: return nil
            case .updateAvailable: return L("Update")
            case .queued: return L("Waiting")
            case .downloading(let percent): return String(format: L("Downloading %@"), "\(percent)%")
            case .paused: return L("Paused")
            case .failed: return L("Download failed")
            }
            #else
            switch self {
            case .notInstalled: return "Not installed"
            case .partlyInstalled: return "Not fully installed"
            case .installed: return nil
            case .updateAvailable: return "Update"
            case .queued: return "Waiting"
            case .downloading(let percent): return "Downloading \(percent)%"
            case .paused: return "Paused"
            case .failed: return "Download failed"
            }
            #endif
        }

        /// Whether the card shows the installed game's library pills.
        var showsFormat: Bool { self == .installed || self == .updateAvailable }
    }

    /// A download's state, as far as the status needs it.
    enum Transfer: Equatable { case queued, active(percent: Int), paused, failed }

    static func status(installed: DockGame?, transfer: Transfer?, updateAvailable: Bool) -> Status {
        if let transfer {
            switch transfer {
            case .queued: return .queued
            case .active(let percent): return .downloading(max(0, min(100, percent)))
            case .paused: return .paused
            case .failed: return .failed
            }
        }
        guard let installed else { return .notInstalled }
        if !installed.installed { return .partlyInstalled }
        return updateAvailable ? .updateAvailable : .installed
    }

    /// The games of both lists by App ID, installed ones first (each group by
    /// name), filtered by the library's search text. A game Steam installed
    /// but the account does not list (or that is listed before the library
    /// loaded) keeps the name of its install record.
    static func items(installed: [DockGame], owned: [SteamOwnedGame], search: String) -> [Item] {
        var byID: [Int: Item] = [:]
        for game in owned { byID[game.id] = Item(id: game.id, name: game.name, installed: nil, owned: game) }
        for game in installed {
            if var item = byID[game.id] { item.installed = game; byID[game.id] = item }
            else { byID[game.id] = Item(id: game.id, name: game.name, installed: game, owned: nil) }
        }
        let text = search.trimmingCharacters(in: .whitespaces)
        let all = byID.values.filter { text.isEmpty || $0.name.localizedCaseInsensitiveContains(text) }
        return all.sorted {
            let a = $0.installed != nil, b = $1.installed != nil
            if a != b { return a }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    /// The Steam section's groups, as in the fork's sectioned library: games
    /// being downloaded that Steam has no install record for yet, the games
    /// Steam has installed (both listed under the section's title), and the
    /// account's other games (its "Not installed" group). Each keeps `items`'
    /// order.
    struct Groups: Equatable {
        var downloading: [Item] = []
        var installed: [Item] = []
        var notInstalled: [Item] = []
    }

    static func groups(_ items: [Item], downloading: Set<Int>) -> Groups {
        var groups = Groups()
        for item in items {
            if item.installed != nil { groups.installed.append(item) }
            else if downloading.contains(item.id) { groups.downloading.append(item) }
            else { groups.notInstalled.append(item) }
        }
        return groups
    }

    /// What a game's library entry records, for the library's Sort by menu:
    /// when Madeira last started it, its size, and its place in the library.
    struct Recorded: Equatable {
        var lastPlayed: Date?
        var bytes: Int64?
        var position: Int
    }

    /// Installed games in the library's Sort by order ("played", "name",
    /// "added" or "size"), compared as the library compares the games you
    /// added. A game without a library entry yet (never opened, or installed
    /// by Steam's client) sorts as never played, of unknown size and, for
    /// "added", after the games that have one; ties go by name.
    static func sorted(_ items: [Item], by sort: String, recorded: [Int: Recorded]) -> [Item] {
        func byName(_ a: Item, _ b: Item) -> Bool {
            let order = a.name.localizedStandardCompare(b.name)
            return order == .orderedSame ? a.id < b.id : order == .orderedAscending
        }
        return items.sorted { a, b in
            let ra = recorded[a.id], rb = recorded[b.id]
            switch sort {
            case "added":
                if ra?.position != rb?.position { return (ra?.position ?? -1) > (rb?.position ?? -1) }
            case "played":
                if ra?.lastPlayed != rb?.lastPlayed { return (ra?.lastPlayed ?? .distantPast) > (rb?.lastPlayed ?? .distantPast) }
            case "size":
                if ra?.bytes != rb?.bytes { return (ra?.bytes ?? -1) > (rb?.bytes ?? -1) }
            default:
                break
            }
            return byName(a, b)
        }
    }

    /// Whether the library shows the Steam section: Dock is available, and there is
    /// a game to show, a sign-in whose library is on its way, or (with the owned
    /// library on) a signed-out account the section invites to sign in.
    static func showsSection(dock: Bool, library: Bool = false, signedIn: Bool, count: Int) -> Bool {
        dock && (count > 0 || signedIn || library)
    }

    /// Whether the section shows its "Sign in to Steam" card instead of the account's games.
    static func showsSignIn(library: Bool, signedIn: Bool) -> Bool { library && !signedIn }

    /// Why Play is not offered yet, or nil when Dock can be asked to start the game.
    /// Valve's client still decides at launch.
    static func blocker(installed: Bool, client: Bool, signedIn: Bool, updating: Bool = false) -> String? {
        #if os(iOS)
        if !installed { return L("Steam does not list this game as fully installed yet.") }
        if updating { return L("This game is being downloaded. Play is available when it is done.") }
        if !client { return L("Madeira Dock needs Valve's client components. Download them in Settings › Steam › Madeira Dock.") }
        if !signedIn { return L("Sign in to Steam in Settings › Steam to play.") }
        #else
        if !installed { return "Steam does not list this game as fully installed yet." }
        if updating { return "This game is being downloaded. Play is available when it is done." }
        if !client { return "Madeira Dock needs Valve's client components. Download them in Settings › Steam › Madeira Dock." }
        if !signedIn { return "Sign in to Steam in Settings › Steam to play." }
        #endif
        return nil
    }

    /// Steam's public store artwork for an App ID (no account data).
    static func cover(_ appID: Int) -> URL? {
        guard appID > 0 else { return nil }
        return URL(string: "https://cdn.cloudflare.steamstatic.com/steam/apps/\(appID)/library_600x900.jpg")
    }

    static let assetBase = "https://shared.akamai.steamstatic.com/store_item_assets/steam/apps/"

    /// A store artwork file name is a relative path of plain characters.
    static func safeAssetName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 256 && !name.hasPrefix("/") && !name.contains("..") &&
            name.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-/".unicodeScalars.contains($0)) }
    }

    /// Artwork candidates for an App ID, in order: the capsule named in the
    /// game's product info (newer apps publish it only under a hashed folder),
    /// the legacy path, the same for a demo's full game, then the header image.
    /// A card tries them one after another.
    static func artwork(appID: Int, owned: (Int) -> SteamOwnedGame?) -> [URL] {
        var urls: [URL] = []
        func add(_ url: URL?) { if let url, !urls.contains(url) { urls.append(url) } }
        func asset(_ id: Int, _ name: String?) -> URL? {
            guard let name, safeAssetName(name) else { return nil }
            return URL(string: assetBase + "\(id)/" + name)
        }
        func direct(_ id: Int) {
            add(asset(id, owned(id)?.libraryCapsule))
            add(cover(id))
        }
        direct(appID)
        if let parent = owned(appID)?.parentID, parent != appID { direct(parent) }
        add(asset(appID, owned(appID)?.headerImage))
        return urls
    }
}

/// "Start with: The game" on a Steam game's Game details page: the game's own
/// program runs in Wine without Steam, which suits games that do not need Steam
/// (DRM-free ones). Which program is Steam's own launch configuration for the app
/// (its product info's `config.launch`), never a list of program names; when that
/// names nothing that can run here, the user picks one of the install folder's
/// programs. Madeira Dock stays the default.
enum SteamDirectStart {
    /// LibraryEntry.steamStart for this start; nil there is Madeira Dock.
    static let mode = "game"

    /// What "The game" starts: the program, relative to the install folder and
    /// spelt as on disk, its arguments, and its working folder (nil: the program's
    /// own folder; "": the install folder).
    struct Choice: Equatable {
        var program: String
        var arguments: String
        var folder: String?
        var launchIndex: UInt32? = nil
    }

    /// Launch types Steam gives entries that are not the game itself.
    static let otherKinds: Set<String> = ["server", "editor", "vr", "othervr", "openvroverlay", "osvr", "manual"]

    /// A path from Steam's launch configuration in slash form (bin/game.exe), or nil
    /// for anything that could leave the install folder or is not a plain name: an
    /// absolute path, a drive, "..", a control or reserved character. "." parts go.
    static func relativePath(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\", with: "/")
        guard !text.hasPrefix("/"), text.utf8.count <= 512,
              !text.unicodeScalars.contains(where: { $0.value < 0x20 || "<>:\"|?*".unicodeScalars.contains($0) }) else { return nil }
        var parts: [Substring] = []
        for part in text.split(separator: "/") where part != "." {
            if part == ".." { return nil }
            parts.append(part)
        }
        return parts.joined(separator: "/")
    }

    /// `relative` found under `root` one name at a time, exactly or else without case
    /// (as Windows finds it): its spelling on disk, or nil when a name is missing, the
    /// last one is not of the kind asked for, or the result leaves `root`.
    static func onDisk(_ relative: String, in root: URL, directory: Bool) -> String? {
        let fm = FileManager.default
        var url = root
        var spelled: [String] = []
        for part in relative.split(separator: "/").map(String.init) {
            guard let names = try? fm.contentsOfDirectory(atPath: url.path),
                  let name = names.first(where: { $0 == part }) ?? names.first(where: { $0.caseInsensitiveCompare(part) == .orderedSame })
            else { return nil }
            url.appendPathComponent(name)
            spelled.append(name)
        }
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue == directory else { return nil }
        let base = root.resolvingSymlinksInPath().path
        let target = url.resolvingSymlinksInPath().path
        guard target == base ? directory : target.hasPrefix(base + "/") else { return nil }
        return spelled.joined(separator: "/")
    }

    /// The launch entry "The game" starts. Candidates are the Windows entries (no
    /// platform list, or one naming Windows) outside beta branches and of a kind that is
    /// the game itself; Steam's default comes first ("default", then no type or "none",
    /// then the other options), each in Steam's order with a 64-bit entry before one
    /// for any architecture before a 32-bit one. The first candidate whose program is a
    /// Windows program (.exe) inside the install folder, and whose working folder (when
    /// it names one) exists there, is taken.
    static func choose(_ options: [SteamLaunchOption], installFolder root: URL) -> Choice? {
        func rank(_ option: SteamLaunchOption) -> Int? {
            let type = option.type.lowercased()
            guard option.betaKey.isEmpty, !otherKinds.contains(type),
                  option.requiredDLC == nil || option.requiredDLC == "" || option.requiredDLC == "0",
                  option.oslist.isEmpty || option.oslist.lowercased().contains("windows") else { return nil }
            let kind: Int
            if type == "default" { kind = 0 } else if type.isEmpty || type == "none" { kind = 1 } else { kind = 2 }
            let arch: Int
            if option.osarch == "64" { arch = 0 } else if option.osarch.isEmpty { arch = 1 } else { arch = 2 }
            return kind * 3 + arch
        }
        var ranked: [(rank: Int, index: Int, option: SteamLaunchOption)] = []
        for (index, option) in options.enumerated() {
            if let value = rank(option) { ranked.append((rank: value, index: index, option: option)) }
        }
        ranked.sort { a, b in a.rank != b.rank ? a.rank < b.rank : a.index < b.index }
        let spaces = CharacterSet.whitespaces
        for entry in ranked {
            let option = entry.option
            guard let path = relativePath(option.executable), !path.isEmpty,
                  URL(fileURLWithPath: path).pathExtension.lowercased() == "exe",
                  let program = onDisk(path, in: root, directory: false) else { continue }
            var folder: String? = nil
            if !option.workingDir.trimmingCharacters(in: spaces).isEmpty {
                guard let relative = relativePath(option.workingDir) else { continue }
                if relative.isEmpty {
                    folder = ""
                } else {
                    guard let found = onDisk(relative, in: root, directory: true) else { continue }
                    folder = found
                }
            }
            return Choice(program: program, arguments: option.arguments.trimmingCharacters(in: spaces), folder: folder,
                          launchIndex: option.index)
        }
        return nil
    }

    /// The install folder's Windows programs for the Program picker: every .exe up to
    /// six folders deep (linked folders are not followed), at most 400, sorted.
    static func programs(in root: URL) -> [String] {
        let fm = FileManager.default
        var found: [String] = []
        func walk(_ url: URL, _ prefix: String, _ depth: Int) {
            guard depth <= 6, let names = try? fm.contentsOfDirectory(atPath: url.path) else { return }
            for name in names.sorted() where !name.hasPrefix(".") && found.count < 400 {
                let child = url.appendingPathComponent(name)
                let relative = prefix.isEmpty ? name : prefix + "/" + name
                var isDirectory: ObjCBool = false
                guard fm.fileExists(atPath: child.path, isDirectory: &isDirectory) else { continue }
                if isDirectory.boolValue {
                    if (try? fm.destinationOfSymbolicLink(atPath: child.path)) == nil { walk(child, relative, depth + 1) }
                } else if child.pathExtension.lowercased() == "exe" {
                    found.append(relative)
                }
            }
        }
        walk(root, "", 0)
        return found.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The program a Steam game's library pills describe (32-bit or 64-bit, graphics
    /// API), found as "The game" finds it: the user's pick while it is installed, else
    /// Steam's launch configuration, else the install folder's only program; nil when
    /// none is known (the card then shows only the install size).
    static func program(picked: String?, options: [SteamLaunchOption]?, installFolder root: URL) -> String? {
        if let picked, !picked.isEmpty, let found = onDisk(picked, in: root, directory: false) { return found }
        if let options, let choice = choose(options, installFolder: root) { return choice.program }
        let found = programs(in: root)
        return found.count == 1 ? found[0] : nil
    }

    /// Why Play is not offered for "The game" yet, or nil. No Steam client or sign-in
    /// is involved; the game's own program must be chosen.
    static func blocker(installed: Bool, program: String?, updating: Bool = false) -> String? {
        #if os(iOS)
        if !installed { return L("Steam does not list this game as fully installed yet.") }
        if updating { return L("This game is being downloaded. Play is available when it is done.") }
        if (program ?? "").isEmpty { return L("Choose the program to start in Game details › Steam › Program.") }
        #else
        if !installed { return "Steam does not list this game as fully installed yet." }
        if updating { return "This game is being downloaded. Play is available when it is done." }
        if (program ?? "").isEmpty { return "Choose the program to start in Game details › Steam › Program." }
        #endif
        return nil
    }
}

// MARK: - Model

/// The games Steam has installed in the prefix (Dock's discovery, off the main
/// thread), with the build each Madeira-managed install records.
@MainActor final class SteamGamesModel: ObservableObject {
    static let shared = SteamGamesModel()
    @Published private(set) var games: [DockGame] = []
    /// `buildid` of each install in Madeira's own library folder, by App ID.
    @Published private(set) var builds: [Int: Int] = [:]
    /// The language each of those install records names (`UserConfig.language`).
    @Published private(set) var languages: [Int: String] = [:]
    /// The depots each of those install records holds.
    @Published private(set) var depots: [Int: Set<Int>] = [:]
    /// The DLC each of those install records names (`dlcappid`), with their bytes.
    @Published private(set) var installedDLC: [Int: [Int: Int64]] = [:]
    /// The beta branch each of those install records names (`BetaKey`); none for public.
    @Published private(set) var branches: [Int: String] = [:]
    private var scanning = false
    /// A refresh was asked for while a scan ran (an install record was just
    /// written): scan again once it ends.
    private var rescan = false
    private var lastCount = -1

    /// The last scan's result, kept so the next launch's first page already has the installed games (their pills, sizes
    /// and update badges) and the scan only confirms it.
    private struct Snapshot: Codable { var games: [DockGame]; var builds: [Int: Int] }
    private static let snapshotKey = "madeiraSteamInstalledSnapshot.v1"

    private init() {
        guard LibraryGridArm.enabled, MadeiraDock.enabled,
              let data = UserDefaults.standard.data(forKey: Self.snapshotKey),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else { return }
        games = snapshot.games; builds = snapshot.builds; lastCount = snapshot.games.count
    }

    /// Reads the install records again, off the main thread.
    func refresh() {
        guard MadeiraDock.enabled else { return }
        guard !scanning else { rescan = true; return }
        scanning = true
        let drive = MadeiraDock.drive
        Task.detached(priority: .utility) {
            let found = MadeiraDock.games(drive: drive)
            var builds: [Int: Int] = [:], languages: [Int: String] = [:], depots: [Int: Set<Int>] = [:]
            var dlc: [Int: [Int: Int64]] = [:], branches: [Int: String] = [:]
            for game in found where SteamInstallPaths.isManaged(library: game.library) && game.installed {
                let steamApps = drive.appendingPathComponent(game.library, isDirectory: true)
                if let build = SteamInstallFiles.buildID(appID: game.id, steamApps: steamApps) {
                    builds[game.id] = build
                }
                languages[game.id] = SteamInstallFiles.language(appID: game.id, steamApps: steamApps)
                depots[game.id] = SteamInstallFiles.depots(appID: game.id, steamApps: steamApps)
                dlc[game.id] = SteamInstallFiles.installedDLC(appID: game.id, steamApps: steamApps)
                branches[game.id] = SteamInstallFiles.betaKey(appID: game.id, steamApps: steamApps)
            }
            let recorded = builds, recordedLanguages = languages, recordedDepots = depots, recordedDLC = dlc
            let recordedBranches = branches
            await MainActor.run {
                self.scanning = false
                let again = self.rescan
                self.rescan = false
                if self.games != found { self.games = found }
                if self.builds != recorded { self.builds = recorded }
                if LibraryGridArm.enabled {
                    let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
                    if let data = try? encoder.encode(Snapshot(games: found, builds: recorded)),
                       data != UserDefaults.standard.data(forKey: Self.snapshotKey) {
                        UserDefaults.standard.set(data, forKey: Self.snapshotKey)
                    }
                }
                if self.languages != recordedLanguages { self.languages = recordedLanguages }
                if self.depots != recordedDepots { self.depots = recordedDepots }
                if self.installedDLC != recordedDLC { self.installedDLC = recordedDLC }
                if self.branches != recordedBranches { self.branches = recordedBranches }
                if found.count != self.lastCount {
                    self.lastCount = found.count
                    LogStore.shared.log("[steam-games] installed=\(found.count) ready=\(found.filter(\.installed).count)")
                }
                if again { self.refresh() }
            }
        }
    }
}

// MARK: - Library section

private struct SteamGameSelection: Identifiable { let id: Int }

/// The library's Steam section, laid out as the fork's sectioned library: under
/// the **Steam** title the games being downloaded and the games Steam has
/// installed in the prefix (the title collapses them), then the account's
/// other games under **Not installed**, which folds on its own. The library's
/// **Other games** section (LibraryView) follows. An installed game opens its
/// Game details page (the library's own, LibraryDetail, with the Steam section
/// below), where Play starts it through Madeira Dock; a game that is not
/// installed opens its download sheet. Cards follow the library's layout, and
/// installed games its Sort by choice. Pull down on the library to read the
/// install records and the account's library again.
struct SteamGamesSection: View {
    /// Which half the library asks for: the installed games under the Steam
    /// title, the Not installed group, or both together (the old layout).
    enum Part { case all, installed, notInstalled }
    let search: String
    /// The library's layout and Sort by choices and its width (LibraryView).
    var layout = "cards"
    var sort = "played"
    var width: CGFloat = 390
    var part: Part = .all
    /// Opens a game's Game details page (LibraryView's details sheet).
    let open: (LibraryEntry) -> Void
    @ObservedObject private var model = SteamGamesModel.shared
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @ObservedObject private var library = LibraryModel.shared
    @Environment(\.scenePhase) private var scenePhase
    // Collapsed state of the installed games (the Steam title) and of Not installed.
    @AppStorage("madeiraLibraryHideInstalled") private var hideInstalled = false
    @AppStorage("madeiraSteamShowUninstalled") private var showUninstalled = true
    @State private var selected: SteamGameSelection?
    @State private var showSignIn = false
    @State private var showWorkshop = false

    /// MADEIRA_LIBRARY_COLLAPSE=0: the section titles do not collapse.
    static var collapsible: Bool { MadeiraConfig.flag("MADEIRA_LIBRARY_COLLAPSE") }
    private var libraryEnabled: Bool { SteamOwnedLibrary.enabled }

    /// Whether the library shows this section, and with it the sectioned
    /// layout (the games you added then sit under Other games).
    /// True when the account has installed or downloading games: the library
    /// then shows them first and its own games after; otherwise its own games
    /// come first and the Steam section (sign-in, Not installed) follows.
    @MainActor static var hasInstalled: Bool {
        let library = SteamOwnedLibrary.enabled, account = SteamOwnedLibrary.shared
        let owned = library ? account.owned : []
        let items = SteamGamesRules.items(installed: SteamGamesModel.shared.games, owned: owned, search: "")
        let groups = SteamGamesRules.groups(items, downloading: Set(account.downloads.keys))
        return !groups.installed.isEmpty || !groups.downloading.isEmpty
    }

    @MainActor static var shown: Bool {
        let library = SteamOwnedLibrary.enabled, account = SteamOwnedLibrary.shared
        let owned = library ? account.owned : []
        let total = SteamGamesRules.items(installed: SteamGamesModel.shared.games, owned: owned, search: "").count
        return SteamGamesRules.showsSection(dock: MadeiraDock.enabled, library: library,
                                            signedIn: library && account.signedIn, count: total)
    }

    /// Pull to refresh on the library: the install records again and, when
    /// signed in, the account's library.
    @MainActor static func refresh() async {
        SteamGamesModel.shared.refresh()
        if SteamOwnedLibrary.enabled && SteamOwnedLibrary.shared.signedIn {
            await SteamOwnedLibrary.shared.refreshLibrary(interactive: true)
        }
        // The GOG section refreshes with the same pull (GOGGames.swift).
        if GOGLibrary.enabled && GOGLibrary.shared.signedIn {
            await GOGLibrary.shared.refreshLibrary(interactive: true)
        }
        // The itch.io section refreshes with the same pull (ItchGames.swift).
        if ItchLibrary.enabled && ItchLibrary.shared.signedIn {
            await ItchLibrary.shared.refreshLibrary(interactive: true)
        }
        // The Epic Games section refreshes with the same pull (EpicGames.swift).
        if EpicLibrary.enabled && EpicLibrary.shared.signedIn {
            await EpicLibrary.shared.refreshLibrary(interactive: true)
        }
        // The EA app section refreshes with the same pull (EAGames.swift).
        if EALibrary.enabled && EALibrary.shared.signedIn {
            await EALibrary.shared.refreshLibrary(interactive: true)
        }
    }

    /// "已更新 12:34" — the same clock the log uses.
    static func updatedLabel(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_Hans_CN")
        f.dateFormat = Calendar.current.isDateInToday(date) ? "已更新 HH:mm" : "已更新 M月d日 HH:mm"
        return f.string(from: date)
    }

    /// Sort by data from the Steam games' library entries.
    private var recorded: [Int: SteamGamesRules.Recorded] {
        var result: [Int: SteamGamesRules.Recorded] = [:]
        for (position, entry) in library.entries.enumerated() {
            if let appID = entry.steamAppID {
                result[appID] = SteamGamesRules.Recorded(lastPlayed: entry.lastPlayed, bytes: entry.folderBytes, position: position)
            }
        }
        return result
    }

    var body: some View {
        let owned = libraryEnabled ? steam.owned : []
        let signedIn = libraryEnabled && steam.signedIn
        let items = SteamGamesRules.items(installed: model.games, owned: owned, search: search)
        let groups = SteamGamesRules.groups(items, downloading: Set(steam.downloads.keys))
        let installed = SteamGamesRules.sorted(groups.installed, by: sort, recorded: recorded)
        let collapsible = Self.collapsible
        Group {
            if Self.shown {
                VStack(alignment: .leading, spacing: 14) {
                    if part != .notInstalled {
                    LibrarySectionHeader(title: "Steam", count: installed.count,
                                         collapsed: collapsible ? $hideInstalled : nil) {
                        // 下拉也能刷新，但手势只有滚到最顶部才生效，而且刷新完没有
                        // 任何反馈；这里给一个明确的按钮和「上次更新」时间。
                        if let updated = steam.libraryUpdated, !steam.refreshing {
                            Text(SteamGamesSection.updatedLabel(updated))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if steam.refreshing {
                            ProgressView().accessibilityLabel("正在刷新 Steam 游戏库")
                        } else {
                            Button {
                                Task { await SteamGamesSection.refresh() }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("刷新 Steam 游戏库")
                        }
                        // 展示已安装游戏的 Steam 创意工坊项目。
                        if SteamOwnedLibrary.workshopEnabled && signedIn && !installed.isEmpty {
                            Button { showWorkshop = true } label: {
                                Label("创意工坊", systemImage: "square.stack.3d.up").font(.subheadline)
                            }
                            .accessibilityLabel("Steam 创意工坊")
                        }
                    }
                    // Signed out: the account's games need a sign-in; say so here rather
                    // than hiding the section until someone finds Settings › Steam.
                    if SteamGamesRules.showsSignIn(library: libraryEnabled, signedIn: steam.signedIn) {
                        SteamSignInCard { showSignIn = true }
                    }
                    // Saves that differ on the two sides wait for a choice on the game's page.
                    // A line here, not an alert: an alert would close a page that is open.
                    if SteamOwnedLibrary.cloudEnabled, !steam.cloudUndecided.isEmpty {
                        let names = steam.cloudUndecided.compactMap { id in model.games.first { $0.id == id }?.name }
                        Label("Steam Cloud：\(names.joined(separator: "、")) 的存档与本设备不一致。请打开游戏详情选择要保留的版本。",
                              systemImage: "exclamationmark.icloud")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    if let waiting = steam.cloudWaitingFor {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在同步 \(model.games.first { $0.id == waiting }?.name ?? "该游戏") 的 Steam Cloud 存档，完成后将自动启动…")
                        }.font(.footnote).foregroundStyle(.secondary)
                    }
                    if hideInstalled && collapsible {
                        EmptyView()
                    } else if !groups.downloading.isEmpty || !installed.isEmpty {
                        LibraryCells(items: groups.downloading + installed, layout: layout, width: width) { item, list, dense in
                            cell(item, list: list, dense: dense)
                        }
                    } else if signedIn && !steam.refreshing && groups.notInstalled.isEmpty && search.isEmpty {
                        Text(steam.libraryUpdated == nil ? "下拉或点刷新，载入 Steam 游戏库。"
                             : "这个 Steam 库里没有找到 Windows 游戏。").foregroundStyle(.secondary)
                    }
                    }
                    if part != .installed && signedIn && !groups.notInstalled.isEmpty {
                        Button {
                            withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .easeInOut(duration: 0.2)) { showUninstalled.toggle() }
                        } label: {
                            HStack {
                                Text("未安装").font(.headline)
                                Text("\(groups.notInstalled.count)").font(.subheadline).foregroundStyle(.secondary)
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                                    .rotationEffect(.degrees(showUninstalled ? 90 : 0)).foregroundStyle(.secondary)
                            }.contentShape(Rectangle()).frame(minHeight: 44)
                        }.buttonStyle(.plain)
                            .accessibilityValue(showUninstalled ? L("Shown") : L("Hidden"))
                        if showUninstalled {
                            LibraryCells(items: groups.notInstalled, layout: layout, width: width) { item, list, dense in
                                cell(item, list: list, dense: dense)
                            }
                        }
                    }
                }
            } else {
                // Nothing to show yet: an empty placeholder keeps the scan below running.
                Color.clear.frame(height: 0).accessibilityHidden(true)
            }
        }
        // The library reappears after every session, so this also rereads after a game.
        .onAppear {
            model.refresh()
            if libraryEnabled { steam.start(); steam.reconcileSession() }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                model.refresh()
                if libraryEnabled { steam.reconcileSession(); steam.refreshAfterForeground() }
            }
        }
        .sheet(item: $selected) { selection in
            SteamGameSheet(appID: selection.id) { entry in
                // Let the download sheet finish dismissing before presenting the details page.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { open(entry) }
            }
        }
        .sheet(isPresented: $showSignIn) { SteamSignInView() }
        .sheet(isPresented: $showWorkshop) { SteamWorkshopHub() }
        .alert("Steam", isPresented: Binding(get: { steam.error != nil }, set: { if !$0 { steam.error = nil } })) {
            Button("好", role: .cancel) { steam.error = nil }
        } message: { Text(steam.error ?? "") }
    }

    private func cell(_ item: SteamGamesRules.Item, list: Bool, dense: Bool) -> some View {
        Button { select(item) } label: { SteamGameCell(item: item, list: list, dense: dense) }
            .libraryCardButtonStyle(grid: !list)
    }

    /// An installed game (by Madeira's download or by Steam's client) opens its
    /// Game details page; any other game opens its download sheet.
    private func select(_ item: SteamGamesRules.Item) {
        if let installed = item.installed {
            open(LibraryModel.shared.steamEntry(installed, title: item.name))
        } else {
            selected = SteamGameSelection(id: item.id)
        }
    }
}

/// The signed-out Steam section's invitation to sign in.
struct SteamSignInCard: View {
    var signIn: () -> Void
    var body: some View {
        Button(action: signIn) {
            HStack(spacing: 14) {
                Image(systemName: "person.crop.circle.badge.plus").font(.system(size: 30)).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 4) {
                    Text("登录 Steam").font(.headline)
                    Text("在此查看你的 Steam 游戏，并直接在 Madeira 中安装，无需离开应用。")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }.padding(14)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
        }.buttonStyle(.plain)
    }
}

// MARK: - Artwork

/// A game's artwork: its candidates in turn until one loads.
struct SteamGameArtwork: View {
    let appID: Int
    /// A game that is not downloaded: no controller glyph while the artwork loads (the
    /// card draws its download glyph instead), and a soft circle of blur in the middle
    /// of the art for that glyph to sit on.
    var notDownloaded = false
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @State private var index = 0

    var body: some View {
        let urls = SteamGamesRules.artwork(appID: appID) { steam.game($0) }
        GeometryReader { geometry in
            ZStack {
                Color(uiColor: .secondarySystemFill)
                if !notDownloaded {
                    Image(systemName: "gamecontroller.fill").font(.largeTitle).foregroundStyle(.secondary)
                }
                AsyncImage(url: index < urls.count ? urls[index] : nil) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                            .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                            .overlay { if notDownloaded { SteamArtworkBlurSpot(image: image, size: geometry.size) } }
                    case .failure:
                        Color.clear.onAppear { if index + 1 < urls.count { index += 1 } }
                    default:
                        Color.clear
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height).clipped()
        }
        .accessibilityHidden(true)
        .task(id: appID) { index = 0 }
    }
}

/// A soft circle of progressive blur in the middle of a game's artwork, under a
/// not-downloaded game's download glyph. There is no variable blur for views, so
/// it stacks copies of the same loaded image, each blurred more and masked to a
/// smaller radial fade: the blur ramps from the centre out to the sharp artwork
/// with no edge. Sizes follow the artwork's shorter side, so a list thumbnail gets
/// the same look as a grid card.
private struct SteamArtworkBlurSpot: View {
    let image: Image
    let size: CGSize
    /// (blur radius, fade radius) as fractions of the shorter side, outermost first.
    // Madeira-15.6: one layer instead of three. ~170 not-downloaded cards each
    // carried three live blurs, and scrolling the library dropped frames.
    private static let steps: [(blur: CGFloat, radius: CGFloat)] = [(0.015, 0.45)]

    var body: some View {
        let side = min(size.width, size.height)
        ZStack {
            ForEach(Self.steps.indices, id: \.self) { i in
                image.resizable().scaledToFill()
                    .frame(width: size.width, height: size.height).clipped()
                    .blur(radius: side * Self.steps[i].blur, opaque: true)
                    .mask {
                        RadialGradient(stops: [.init(color: .black, location: 0), .init(color: .black.opacity(0.85), location: 0.35),
                                               .init(color: .black.opacity(0.35), location: 0.7), .init(color: .clear, location: 1)],
                                       center: .center, startRadius: 0, endRadius: side * Self.steps[i].radius)
                    }
            }
        }
        .drawingGroup()
        .allowsHitTesting(false)
    }
}

// MARK: - Cards

private func formatBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
}

extension SteamOwnedLibrary.Download {
    var transfer: SteamGamesRules.Transfer {
        switch state {
        case .queued: return .queued
        case .active: return .active(percent: Int(progress.fraction * 100))
        case .paused: return .paused
        case .failed: return .failed
        }
    }
}

/// A game's card, or its row in the library's list layouts (as the fork's
/// library rows: artwork, name, state and playtime, or the download's progress).
struct SteamGameCell: View {
    let item: SteamGamesRules.Item
    var list = false
    var dense = false
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @ObservedObject private var games = SteamGamesModel.shared
    @ObservedObject private var library = LibraryModel.shared

    var body: some View {
        let download = steam.downloads[item.id]
        let status = SteamGamesRules.status(installed: item.installed, transfer: download?.transfer,
                                            updateAvailable: steam.updateAvailable(appID: item.id, installedBuild: games.builds[item.id],
                                                                                   installedBranch: games.branches[item.id]))
        // An installed game's format (bits, graphics API, size) is kept on its library entry.
        let entry = library.entries.first { $0.steamAppID == item.id }
        let notDownloaded = item.installed?.installed != true && download == nil
        Group {
            if list && dense {
                // One short row per game.
                HStack(spacing: 10) {
                    SteamGameArtwork(appID: item.id, notDownloaded: notDownloaded).frame(width: 28, height: 42)
                        .overlay { if notDownloaded { notDownloadedFace(.caption) } }
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                        if let download { SteamDownloadStatus(download: download) }
                        else if let summary = steam.playtime[item.id]?.summary {
                            Text(summary).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 6)
                    pills(status, entry).fixedSize()
                }.padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
            } else if list {
                HStack(spacing: 14) {
                    SteamGameArtwork(appID: item.id, notDownloaded: notDownloaded).frame(width: 48, height: 72)
                        .overlay { overlay(download) }
                        .overlay { if notDownloaded { notDownloadedFace(.title3) } }
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 8) {
                        Text(item.name).font(.headline).lineLimit(2)
                        if let download { SteamDownloadStatus(download: download) } else { pills(status, entry) }
                        if download == nil, let summary = steam.playtime[item.id]?.summary {
                            Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }.padding(10).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    SteamGameArtwork(appID: item.id, notDownloaded: notDownloaded).aspectRatio(2.0 / 3.0, contentMode: .fit)
                        .overlay { overlay(download) }
                        .overlay { if notDownloaded { notDownloadedFace(.largeTitle) } }
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .modifier(LibraryCardArtworkPress { pressed, bounds in
                            AmbientGlowItem(id: "steam-\(item.id)", seed: item.id, art: .steam(item.id), dimmed: notDownloaded,
                                            pressed: pressed, bounds: bounds)
                        })
                    Text(item.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                    pills(status, entry)
                    if let played = steam.playtime[item.id]?.played {
                        Text(played).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }.padding(4)
            }
        }
        .foregroundStyle(.primary)
        .accessibilityElement(children: .combine)
        // Read once per install folder, build and picked program, and again when Steam's
        // launch configuration arrives (LibraryModel.refreshSteamMetadata).
        .task(id: "\(status.showsFormat) \(item.installed?.windowsInstallPath ?? "") \(games.builds[item.id] ?? 0) " +
                  "\(entry?.steamProgram ?? "") \(steam.game(item.id)?.launches != nil)", priority: .utility) {
            if status.showsFormat, let game = item.installed { await library.refreshSteamMetadata(game, title: item.name) }
        }
    }

    /// An installed game shows the pills of any library game (bits, graphics API,
    /// size, and "Update" when a newer build exists); any other state its badge.
    @ViewBuilder private func pills(_ status: SteamGamesRules.Status, _ entry: LibraryEntry?) -> some View {
        if status.showsFormat, let entry {
            LibraryBadges(entry: entry, note: status.badge).foregroundStyle(.secondary)
        } else if let text = status.badge {
            badge(text)
        }
    }

    private func badge(_ text: String) -> some View {
        let display: String
        if text.hasPrefix("Downloading "), text.hasSuffix("%") {
            display = String(format: L("Downloading %@"), String(text.dropFirst("Downloading ".count)))
        } else {
            display = text
        }
        return Text(LocalizedStringKey(display))
            .font(.caption2.weight(.medium)).lineLimit(1)
            .padding(.horizontal, 5).padding(.vertical, 4)
            .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            .foregroundStyle(.secondary)
    }

    /// A game that is not downloaded: its artwork dimmed with black, which darkens it
    /// in light and dark mode alike (fading it instead lightened it in light mode and
    /// let the placeholder controller show through the art), under an iCloud-style
    /// download glyph at half opacity. The artwork blurs softly under the glyph
    /// (SteamArtworkBlurSpot).
    private func notDownloadedFace(_ font: Font) -> some View {
        ZStack {
            Color.black.opacity(0.4)
            Image(systemName: "icloud.and.arrow.down").font(font.weight(.medium))
                .foregroundStyle(.white.opacity(0.5))
        }
    }

    @ViewBuilder private func overlay(_ download: SteamOwnedLibrary.Download?) -> some View {
        if let download {
            ZStack {
                Color.black.opacity(0.45)
                switch download.state {
                case .active:
                    ProgressView(value: download.progress.fraction).progressViewStyle(.circular).tint(.white)
                case .queued: Image(systemName: "clock").font(.title2).foregroundStyle(.white)
                case .paused: Image(systemName: "pause.circle.fill").font(.title).foregroundStyle(.white)
                case .failed: Image(systemName: "exclamationmark.triangle.fill").font(.title2).foregroundStyle(.yellow)
                }
            }
        }
    }
}

/// Progress, speed and the state of one download.
struct SteamDownloadStatus: View {
    let download: SteamOwnedLibrary.Download
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: download.progress.fraction)
            Text(caption).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            if let source { source.font(.caption).foregroundStyle(.secondary) }
        }
    }
    /// Where the bytes come from while downloading: the PC on this network
    /// (Steam's local network game transfers) or Steam's servers.
    private var source: Label<Text, Image>? {
        let p = download.progress
        guard case .active = download.state, p.phase == .downloading else { return nil }
        if let pc = p.pcName {
            if p.pcDropped { return Label("From Steam's servers (\(pc) stopped answering)", systemImage: "cloud") }
            let sent = p.pcBytes > 0 ? String(localized: " · \(formatBytes(Int64(p.pcBytes))) so far") : ""
            return Label("From \(pc) on this network\(sent)", systemImage: "desktopcomputer")
        }
        return Label("From Steam's servers", systemImage: "cloud")
    }
    private var caption: String {
        let p = download.progress
        switch download.state {
        case .queued: return L("Waiting to start…")
        case .paused: return p.totalBytes > 0 ? String(format: L("Paused at %@"), "\(Int(p.fraction * 100))%") : L("Paused")
        case .failed(let message): return message
        case .active:
            switch p.phase {
            case .preparing:
                switch p.step {
                case .start: return L("Preparing download…")
                case .fileList: return L("Getting the game's file list from Steam…")
                case .files: return L("Looking over the game's files…")
                }
            case .checking:
                let done = p.checkTotal > 0 ? Int(Double(p.checkDone) / Double(p.checkTotal) * 100) : 0
                return String(format: L("Checking files already there: %@ · %@ of %@"), "\(done)%", formatBytes(Int64(p.checkDone)), formatBytes(Int64(p.checkTotal)))
            case .finishing: return L("Finishing…")
            case .downloading:
                var parts = ["\(Int(p.fraction * 100))%", String(format: L("%@ of %@"), formatBytes(Int64(p.doneBytes)), formatBytes(Int64(p.totalBytes)))]
                // Files already on the drive are checked, not downloaded again.
                if p.reusedBytes > 0 { parts.append(String(format: L("%@ already there"), formatBytes(Int64(p.reusedBytes)))) }
                if p.bytesPerSecond > 0 {
                    parts.append("\(formatBytes(Int64(p.bytesPerSecond)))/s")
                    let left = Double(p.totalBytes - min(p.doneBytes, p.totalBytes)) / p.bytesPerSecond
                    // Unknown while files on the drive are still being checked.
                    if left.isFinite, left > 60, p.reusedBytes == 0 { parts.append(String(localized: "about \(Int(left / 60) + 1) min left")) }
                }
                return parts.joined(separator: " · ")
            }
        }
    }
}

// MARK: - Game language

/// Tells the pages that show a game's language that a choice changed
/// (SteamLanguage keeps the choices).
final class SteamGameLanguageChoices: ObservableObject {
    static let shared = SteamGameLanguageChoices()

    @MainActor func choose(_ appID: Int, _ code: String?) {
        SteamLanguage.chooseForGame(UInt32(appID), code)
        objectWillChange.send()
    }
}

/// Game language on a Steam game's pages: Default follows Settings › Steam ›
/// Game language; the list is the languages the game supports (all of them
/// when the cached library does not say).
struct SteamGameLanguagePicker: View {
    let appID: Int
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @ObservedObject private var choices = SteamGameLanguageChoices.shared

    var body: some View {
        let game = steam.game(appID)
        let supported = Set((game?.languages ?? []) + (game?.depotLanguages ?? []))
        let current = SteamLanguage.gameChoice(UInt32(appID))
        let options = SteamLanguage.all.filter { supported.isEmpty || supported.contains($0.code) || $0.code == current }
        Picker("游戏语言", selection: Binding(get: { current ?? "" },
                                                   set: { choices.choose(appID, $0.isEmpty ? nil : $0) })) {
            Text("默认（\(SteamLanguage.name(SteamLanguage.download))）").tag("")
            ForEach(options, id: \.code) { Text($0.name).tag($0.code) }
        }
        .pickerStyle(.menu)
    }
}

// MARK: - Version (Steam branches)

/// Tells the pages that show a game's version that the choice or the kept beta
/// code changed (SteamBranch keeps them).
final class SteamBranchChoices: ObservableObject {
    static let shared = SteamBranchChoices()
    @MainActor func choose(_ appID: Int, _ name: String) { SteamBranch.choose(name, for: appID); objectWillChange.send() }
    @MainActor func forgetCode(_ appID: Int) { SteamBranch.setCode(nil, branches: [], for: appID); objectWillChange.send() }
    @MainActor func changed() { objectWillChange.send() }
}

struct SteamBranchPicker: View {
    let appID: Int
    var installedBranch: String?
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @ObservedObject private var choices = SteamBranchChoices.shared
    @State private var askingCode = false
    @State private var code = ""
    @State private var checking = false
    @State private var codeResult: String?

    var body: some View {
        let branches = steam.game(appID)?.branches ?? []
        let unlocked = Set(SteamBranch.unlocked(appID))
        let options = branches.filter { !$0.passwordRequired || unlocked.contains($0.name) }
        let current = SteamBranch.chosen(appID)
        let hasPrivate = branches.contains(where: \.passwordRequired) || !unlocked.isEmpty
        Group {
            if branches.count > 1 || current != SteamAppInfo.publicBranch {
                Picker("Version", selection: Binding(get: { current }, set: { choices.choose(appID, $0) })) {
                    ForEach(options, id: \.name) { Text(Self.label($0)).tag($0.name) }
                    if !options.contains(where: { $0.name == current }) { Text(current).tag(current) }
                }.pickerStyleNavigationLink15()
                if let note = note(current, branches: branches) {
                    Text(note).font(.caption).foregroundStyle(current == SteamAppInfo.publicBranch ? Color.secondary : Color.orange)
                }
                if hasPrivate {
                    if SteamBranch.code(appID) == nil {
                        Button { code = ""; codeResult = nil; askingCode = true } label: { Label("Enter beta code", systemImage: "key") }
                            .disabled(!steam.signedIn || checking)
                    } else { Button("Remove beta code", role: .destructive) { choices.forgetCode(appID) } }
                }
                if checking { LabeledContent15("Checking the beta code") { ProgressView() } }
                if let codeResult { Text(codeResult).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .alert("Beta code", isPresented: $askingCode) {
            TextField("Code", text: $code).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Check") { check() }; Button("Cancel", role: .cancel) {}
        } message: { Text("The code the game's developer gave for a private beta, as in Steam's Betas tab. Steam checks it.") }
    }

    static func label(_ branch: SteamAppInfo.Branch) -> String {
        if branch.name == SteamAppInfo.publicBranch { return L("Public (default)") }
        return branch.description.isEmpty ? branch.name : "\(branch.name) – \(branch.description.prefix(60))"
    }
    private func note(_ current: String, branches: [SteamAppInfo.Branch]) -> String? {
        let installed = installedBranch ?? SteamAppInfo.publicBranch
        if installedBranch != nil, current != installed {
            return current == SteamAppInfo.publicBranch ? String(localized: "Installed: \(installed). Download below goes back to the public build.") :
                String(localized: "Installed: \(installed == SteamAppInfo.publicBranch ? L("public") : installed). Download below switches to \(current).")
        }
        guard current != SteamAppInfo.publicBranch else { return nil }
        if branches.contains(where: { $0.name == current && $0.passwordRequired }), SteamBranch.code(appID) == nil { return L("This beta needs its beta code.") }
        return L("A beta build: it can be unstable, and its saves may not work on the public build.")
    }
    private func check() {
        let typed = code; checking = true; codeResult = nil
        Task { @MainActor in
            defer { checking = false }
            let (opened, problem) = await steam.enterBetaCode(typed, appID: appID)
            if let problem { codeResult = problem }
            else if opened.isEmpty { codeResult = L("Steam did not accept that code for this game.") }
            else { codeResult = String(localized: "Opened: \(opened.joined(separator: ", "))."); if opened.count == 1 { choices.choose(appID, opened[0]) } else { choices.changed() } }
        }
    }
}

// MARK: - DLC

final class SteamDLCChoices: ObservableObject {
    static let shared = SteamDLCChoices()
    @MainActor func set(_ dlcID: Int, on: Bool, for appID: Int) { SteamDLC.setOn(dlcID, on, for: appID); objectWillChange.send() }
}

struct SteamDLCRows: View {
    let appID: Int
    var installedDepots: Set<Int>?
    var installedDLC: [Int: Int64] = [:]
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @ObservedObject private var choices = SteamDLCChoices.shared
    var body: some View {
        let off = SteamDLC.off(appID)
        ForEach(steam.game(appID)?.dlc ?? []) { dlc in
            if dlc.depots.isEmpty {
                LabeledContent15 { Text("No download").foregroundColor(.secondary) } label: {
                    Text(verbatim: dlc.name)
                }
            }
            else {
                Toggle(isOn: Binding(get: { !off.contains(dlc.id) }, set: { choices.set(dlc.id, on: $0, for: appID) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(dlc.name)
                        let note = detail(dlc)
                        if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
        }
    }
    private func detail(_ dlc: SteamOwnedDLC) -> String {
        let size = dlc.downloadBytes > 0 ? String(format: L("About %@"), formatBytes(Int64(clamping: dlc.downloadBytes))) : nil
        guard let installedDepots else { return size ?? "" }
        if let bytes = installedDLC[dlc.id] { return bytes > 0 ? String(format: L("Installed, %@"), formatBytes(bytes)) : L("Installed") }
        if Set(dlc.depots).isSubset(of: installedDepots) { return L("Installed") }
        return size.map { String(format: L("%@, not installed"), $0) } ?? L("Not installed")
    }
}

// MARK: - Download sheet

/// A game the account owns that is not installed: Install, Pause, Resume and
/// Cancel of its download. When the download finishes the sheet's button reads
/// Open, which opens the game's Game details page, where Play starts it.
struct SteamGameSheet: View {
    let appID: Int
    /// Opens the installed game's Game details page (after this sheet closes).
    var open: (LibraryEntry) -> Void
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @ObservedObject private var games = SteamGamesModel.shared
    @Environment(\.dismiss) private var dismiss
    @State private var freeSpace: Int64?
    @State private var partial = false
    @State private var confirmCancel = false
    @ObservedObject private var drives = ExternalDrives.shared
    /// Where a new download goes (Install on); the setting's choice by default.
    @State private var target: String?

    var body: some View {
        let owned = SteamOwnedLibrary.enabled ? steam.owned : []
        let item = SteamGamesRules.items(installed: games.games, owned: owned, search: "").first { $0.id == appID }
        AppNavigationView {
            Form {
                if let item {
                    Section {
                        HStack(spacing: 20) {
                            SteamGameArtwork(appID: appID).frame(width: 120, height: 180)
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                            VStack(alignment: .leading, spacing: 12) {
                                Text(item.name).font(.title2.bold())
                                if let summary = steam.playtime[appID]?.summary {
                                    Text(summary).font(.subheadline).foregroundStyle(.secondary)
                                }
                                primaryAction(item)
                            }
                        }.padding(.vertical, 24)
                            .listRowBackground(
                                SteamGameArtwork(appID: appID).blur(radius: 4)
                                    .overlay(Color(uiColor: .secondarySystemGroupedBackground).opacity(0.55))
                                    .clipped()
                            )
                    }
                    if let download = steam.downloads[appID] {
                        Section("下载") {
                            SteamDownloadStatus(download: download)
                            Button("取消下载", role: .destructive) { confirmCancel = true }
                            if case .failed = download.state {
                                Text("已下载的部分会保留。请重试，即可从中断处继续。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Section {
                        let choices = drives.steamTargets
                        if choices.count > 1, item.owned != nil, !games.games.contains(where: { $0.id == appID }) {
                            Picker("安装位置", selection: Binding(get: { target ?? steam.library(for: appID) }, set: { target = $0 })) {
                                ForEach(choices, id: \.library) { Text($0.name).tag($0.library) }
                            }
                            .disabled(steam.downloads[appID] != nil || partial)
                        }
                        if item.installed == nil { SteamGameLanguagePicker(appID: appID) }
                        if item.installed == nil { SteamBranchPicker(appID: appID) }
                        if item.installed == nil, let game = steam.game(appID) {
                            if let bytes = game.downloadBytes {
                                LabeledContent15("下载大小", value: "约 " + formatBytes(Int64(clamping: bytes)))
                            }
                            if let bytes = game.installBytes {
                                LabeledContent15("安装后占用", value: "约 " + formatBytes(Int64(clamping: bytes)))
                            }
                            if game.downloadBytes == nil && game.installBytes == nil {
                                Text("Steam 没有给出这款游戏的大小。刷新 Steam 游戏库后再看一次。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if let freeSpace { LabeledContent15("目标位置可用空间", value: formatBytes(freeSpace)) }
                        Text(SteamGameSheet.downloadNote)
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if item.installed == nil, SteamOwnedLibrary.dlcEnabled, let dlc = steam.game(appID)?.dlc, !dlc.isEmpty {
                        Section {
                            SteamDLCRows(appID: appID)
                        } header: {
                            Text("DLC")
                        } footer: {
                            Text("DLC you own downloads with the game, as in Steam. Turn one off to leave its files out; a change applies when the download next starts or resumes. The sizes above are the game's alone.")
                        }
                    }
                    Section {
                        Link(destination: URL(string: "https://store.steampowered.com/app/\(appID)/")!) {
                            Label("在 Steam 商店中查看", systemImage: "safari")
                        }
                    }
                } else {
                    EmptyStateView("游戏不可用", systemImage: "questionmark.square.dashed",
                                           description: Text("刷新 Steam 游戏库后重试。"))
                }
            }
            .navigationTitle("Steam").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .task(id: "\(String(describing: steam.downloads[appID]?.state))\(target ?? "")") {
                partial = steam.hasPartialDownload(appID)
                freeSpace = SteamOwnedLibrary.drive.appendingPathComponent(target ?? steam.library(for: appID)).freeSpace
            }
            .task(id: appID) { await steam.refreshBranches(appID) }
            .confirmationDialog("确定要取消此次下载吗？已下载的文件也会被删除。", isPresented: $confirmCancel, titleVisibility: .visible) {
                Button("取消下载", role: .destructive) {
                    steam.cancelInstall(appID, installed: games.games.contains { $0.id == appID })
                }
                Button("继续下载", role: .cancel) {}
            }
        }
    }

    static var downloadNote: String {
        L("Games download directly from Steam with your account, to this iPhone or to the drive picked under Install on. You can leave Madeira while it downloads: on iOS 26 and later iOS shows the download's progress and keeps it going; on earlier versions it pauses after a short while and continues when you return. A download pauses while a game is running and continues afterwards.")
    }

    @ViewBuilder private func primaryAction(_ item: SteamGamesRules.Item) -> some View {
        if let installed = item.installed {
            // The download finished (or Steam's client installed the game): its Game details page.
            Button {
                let entry = LibraryModel.shared.steamEntry(installed, title: item.name)
                dismiss(); open(entry)
            } label: {
                HStack(spacing: 10) { Image(systemName: "play.fill"); Text("打开").fontWeight(.semibold) }.frame(minWidth: 100, minHeight: 30)
            }.buttonStyle(.borderedProminent)
        } else if let download = steam.downloads[appID] {
            switch download.state {
            case .active, .queued:
                Button { steam.pause(appID) } label: { steamActionLabel("暂停", symbol: "pause.fill") }
                    .buttonStyle(.bordered)
            case .paused:
                Button { steam.install(appID) } label: { steamActionLabel("继续", symbol: "arrow.down.circle.fill") }
                    .buttonStyle(.borderedProminent)
            case .failed:
                Button { steam.install(appID) } label: { steamActionLabel("重试", symbol: "arrow.clockwise") }
                    .buttonStyle(.borderedProminent)
            }
        } else if item.owned != nil {
            Button { steam.install(appID, library: partial ? nil : target) } label: {
                steamActionLabel(partial ? LocalizedStringKey("Resume download") : LocalizedStringKey("Install"), symbol: "arrow.down.circle.fill")
            }.buttonStyle(.borderedProminent).disabled(!steam.signedIn)
        }
    }
}

/// Explicit glyph and title: a Label inside a bordered button in a Form row
/// renders title-only, so the icon is drawn directly.
func steamActionLabel(_ title: LocalizedStringKey, symbol: String) -> some View {
    HStack(spacing: 8) {
        Image(systemName: symbol)
        Text(title).fontWeight(.semibold)
    }.frame(minWidth: 100, minHeight: 30)
}

// MARK: - Game details: Steam Cloud

/// The Steam Cloud section of a Steam game's Game details page: how the
/// account's cloud saves compare with the saves in the prefix, and the
/// download of cloud saves. A save that differs on the two sides is never
/// replaced without the user choosing it here (docs/STEAM_CLOUD.md).
/// The session menu's "Upload saves and close Madeira" (SteamOwnedLibrary.uploadForQuit).
struct SteamCloudQuitRow: View {
    let appID: Int
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @State private var confirmReplace = false

    private var working: Bool { if case .working = steam.cloudQuit { return true }; if case .done = steam.cloudQuit { return true }; return false }

    private func run(replaceCloud: Bool) {
        Task {
            await steam.uploadForQuit(appID, replaceCloud: replaceCloud)
            guard case .done(let count) = steam.cloudQuit else { return }
            LogStore.shared.log("[steam-cloud] app=\(appID) quit-upload done files=\(count): closing Madeira")
            try? await Task.sleep(nanoseconds: 1_200_000_000)   // long enough to read the result
            exit(0)
        }
    }

    var body: some View {
        if SteamOwnedLibrary.cloudQuitEnabled, steam.signedIn {
            VStack(alignment: .leading, spacing: 8) {
                Button { run(replaceCloud: false) } label: { Label("上传存档并关闭 Madeira", systemImage: "icloud.and.arrow.up") }
                    .disabled(working)
                switch steam.cloudQuit {
                case .working(let text):
                    HStack(spacing: 10) { ProgressView(); Text(text).font(.callout) }
                case .done(let count):
                    Label(count == 0 ? L("Steam Cloud is already up to date. Closing…")
                          : count == 1 ? L("Uploaded 1 save. Closing…")
                          : String(localized: "Uploaded \(count) saves. Closing…"),
                          systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.green)
                case .failed(let message):
                    Text("未上传，Madeira 将保持打开：\(message)").font(.callout).foregroundStyle(.orange)
                case .conflict(let count):
                    Text("未上传：\(count) 个存档在 Steam Cloud 中也已被修改（由其他设备更改，或本设备无同步记录）。上传将会替换云端副本。")
                        .font(.callout).foregroundStyle(.orange)
                    Button("替换 Steam Cloud 存档并关闭", role: .destructive) { confirmReplace = true }
                        .confirmationDialog("要用此设备上的存档替换 Steam Cloud 中的存档吗？", isPresented: $confirmReplace, titleVisibility: .visible) {
                            Button("替换云端存档", role: .destructive) { run(replaceCloud: true) }
                            Button("取消", role: .cancel) { }
                        } message: { Text("所有设备上的 Steam Cloud 存档都会被覆盖。覆盖前会先将现有副本备份到“文件”›Madeira›Steam Cloud Backups。") }
                case nil:
                    EmptyView()
                }
                Text("请先在游戏中保存进度。此操作会将该游戏的存档上传到 Steam Cloud，然后关闭 Madeira；开始上传时，本次会话中的 Steam 将退出登录。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// Whether Steam Cloud saves sync: Settings › Steam Cloud saves, kept in madeira.cfg as
/// env.MADEIRA_STEAM_CLOUD (on unless it is 0; docs/STEAM_CLOUD.md). Turning it back on
/// syncs the installed games at once.
@MainActor final class SteamCloudSetting: ObservableObject {
    static let shared = SteamCloudSetting()
    @Published var on = SteamSignIn.flag("MADEIRA_STEAM_CLOUD", default: true) {
        didSet {
            guard on != oldValue else { return }
            MadeiraConfig.set("env.MADEIRA_STEAM_CLOUD", on ? nil : "0")
            SteamLog.event("[steam-cloud] setting on=\(on ? 1 : 0)")
            if on { SteamOwnedLibrary.shared.cloudTurnedOn() } else { SteamOwnedLibrary.shared.cloudTurnedOff() }
        }
    }
}

struct SteamCloudSection: View {
    let appID: Int
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @State private var confirmCloud = false
    @State private var confirmDevice = false

    private static func when(_ seconds: UInt64) -> String {
        seconds == 0 ? L("unknown date") : Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(date: .abbreviated, time: .shortened)
    }
    private static func size(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .file)
    }
    private static func saves(_ count: Int) -> String { count == 1 ? L("1 save") : String(localized: "\(count) saves") }

    var body: some View {
        if SteamOwnedLibrary.cloudEnabled {
            Section {
                rows
            } header: {
                Text("Steam Cloud")
            } footer: {
                Text("存档会在 Madeira 启动时以及打开此页面时与 Steam Cloud 同步，游玩期间不会同步。结束游戏时，可在游戏菜单中选择“上传存档并关闭 Madeira”；否则，本次游玩产生的存档会在下次启动 Madeira 时上传。两端内容不一致或本设备缺失的存档都不会在未经确认的情况下被覆盖；同步过程中被替换的存档会备份到“文件”›Madeira›Steam Cloud Backups。")
            }
        }
    }

    @ViewBuilder private var rows: some View {
        let state = steam.cloud[appID]
        if !steam.signedIn {
            Text("登录 Steam 后即可使用 Steam Cloud。").foregroundStyle(.secondary)
        } else if let state {
            switch state.phase {
            case .checking:
                HStack(spacing: 10) { ProgressView(); Text("正在检查 Steam Cloud…").foregroundStyle(.secondary) }
            case .downloading(let done, let total):
                ProgressView(value: Double(done), total: Double(max(total, 1))) { Text("正在下载：\(done)/\(total)") }
            case .uploading(let done, let total):
                ProgressView(value: Double(done), total: Double(max(total, 1))) { Text("正在上传：\(done)/\(total)") }
            case .failed(let message):
                Text(message).font(.callout).foregroundStyle(.orange)
                Button("重试") { Task { await steam.syncCloud(appID) } }
            case .ready:
                ready(state)
            }
        } else {
            Text("尚未同步。").foregroundStyle(.secondary)
                .task { await steam.syncCloud(appID) }
            Button("立即同步") { Task { await steam.syncCloud(appID) } }
        }
    }

    @ViewBuilder private func ready(_ state: SteamCloudState) -> some View {
        let audit = state.audit
        let conflicts = state.conflicts
        let same = audit.count(.same)
        if audit.entries.isEmpty {
            Text("这款游戏在 Steam Cloud 和本设备上都没有存档。").foregroundStyle(.secondary)
        }
        if !conflicts.isEmpty {
            let missing = conflicts.filter { $0.kind == .cloudOnly }.count
            Label(missing == conflicts.count
                  ? (missing == 1 ? L("1 save synced here before is missing on this device") : String(localized: "\(missing) saves synced here before are missing on this device"))
                  : (conflicts.count == 1 ? L("1 save differs between Steam Cloud and this device") : String(localized: "\(conflicts.count) saves differ between Steam Cloud and this device")),
                  systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            ForEach(conflicts) { entry in
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.name).font(.subheadline.weight(.medium))
                    Text("Steam Cloud：\(Self.when(entry.cloudTime)) · \(Self.size(entry.cloudSize))\(entry.kind != .cloudOnly && entry.cloudTime > entry.localTime ? " · 较新" : "")")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(entry.kind == .cloudOnly ? L("This device: missing (it was synced here before)")
                         : entry.localTime > entry.cloudTime ? String(localized: "This device: \(Self.when(entry.localTime)) · \(Self.size(entry.localSize)) · newer")
                         : String(localized: "This device: \(Self.when(entry.localTime)) · \(Self.size(entry.localSize))"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("在你选择保留哪一份之前，不会更改任何内容。")
                .font(.caption).foregroundStyle(.secondary)
            Button("保留 Steam Cloud 中的存档…") { confirmCloud = true }
                .confirmationDialog("要在此设备上使用 Steam Cloud 中的 \(Self.saves(conflicts.count)) 吗？本设备上的现有副本会先备份到“文件”›Madeira›Steam Cloud Backups。",
                                    isPresented: $confirmCloud, titleVisibility: .visible) {
                    Button("使用 Steam Cloud 存档", role: .destructive) { Task { await steam.resolveCloud(appID, useCloud: true) } }
                    Button("取消", role: .cancel) {}
                }
            Button("保留此设备上的存档…") { confirmDevice = true }
                .confirmationDialog("要保留此设备上的存档版本（\(Self.saves(conflicts.count))）吗？如果选择此项，所有设备上的 Steam Cloud 对应存档都会被替换。云端原有副本会先备份到“文件”›Madeira›Steam Cloud Backups。此设备上缺失的存档仍会保持缺失，Steam Cloud 中的副本则会保留。",
                                    isPresented: $confirmDevice, titleVisibility: .visible) {
                    Button("保留此设备上的存档", role: .destructive) { Task { await steam.resolveCloud(appID, useCloud: false) } }
                    Button("取消", role: .cancel) {}
                }
        } else if !audit.entries.isEmpty {
            let waiting = audit.count(.differ) + audit.count(.cloudOnly) + audit.count(.localOnly)
            if waiting == 0 {
                Label("已同步", systemImage: "checkmark.icloud").foregroundStyle(.secondary)
            } else {
                // One-sided leftovers: a file deleted on one side, or automatic sync turned off.
                LabeledContent15("未同步", value: Self.saves(waiting))
            }
        }
        if same > 0 { LabeledContent15("两端相同", value: "\(same)") }
        if let problem = state.problem {
            Text(problem).font(.callout).foregroundStyle(.orange)
        }
        if let last = state.lastDownload, last.files > 0 {
            Text("已下载 \(Self.saves(last.files))。"
                 + (last.backedUp > 0 ? "本设备上被替换的 \(Self.saves(last.backedUp)) 已备份。" : ""))
                .font(.caption).foregroundStyle(.secondary)
        }
        if let last = state.lastUpload, last > 0 {
            Text("已上传 \(Self.saves(last))。").font(.caption).foregroundStyle(.secondary)
        }
        Button("立即同步") { Task { await steam.syncCloud(appID) } }
    }
}

// MARK: - Game details: the Steam section

/// The Steam section of a Steam game's Game details page (LibraryDetail): how
/// the game starts (Madeira Dock, the default, with its per-launch pool choice and
/// one-time installs; or The game, its own program without Steam, SteamDirectStart),
/// its update, a repair of its files and Uninstall.
/// One row of Game details › Steam › Installed DLC.
struct InstalledDLC: Identifiable, Equatable {
    let id: Int
    let bytes: Int64
}

struct SteamEntrySection: View {
    @Binding var entry: LibraryEntry
    /// The game was uninstalled: the page closes without saving.
    var uninstalled: () -> Void
    @ObservedObject private var dock = MadeiraDockModel.shared
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @ObservedObject private var games = SteamGamesModel.shared
    @ObservedObject private var languageChoices = SteamGameLanguageChoices.shared
    @ObservedObject private var dlcChoices = SteamDLCChoices.shared
    @ObservedObject private var branchChoices = SteamBranchChoices.shared
    @State private var confirmUninstall = false
    @State private var freeSpace: Int64?
    /// "The game": the install folder's programs (the Program picker) and whether
    /// Steam's launch configuration is being read.
    @State private var programs: [String] = []
    @State private var resolving = false
    /// Madeira Dock's "Steam starts" choice (DockStartProgram); nil: Steam's own program.
    @State private var dockProgram: String?
    /// The DLC Steam's install record lists for this game (app ID, bytes), and their names.
    @State private var installedDLC: [InstalledDLC]?
    @State private var dlcNames: [Int: String] = [:]

    var body: some View {
        let appID = entry.steamAppID ?? 0
        let installed = games.games.first { $0.id == appID }
        let download = steam.downloads[appID]
        // Madeira manages (updates, repairs, removes) only what it downloaded into Dock's own library folder.
        let managed = installed.map { SteamInstallPaths.isManaged(library: $0.library) } ?? false
        let downloads = SteamOwnedLibrary.enabled && managed
        let direct = entry.startsSteamGameDirectly
        Section {
            Picker("启动方式", selection: Binding(get: { direct ? SteamDirectStart.mode : "dock" }, set: { choose($0) })) {
                Text("Madeira Dock").tag("dock")
                Text("游戏").tag(SteamDirectStart.mode)
            }
            if direct {
                // The game's own program, from Steam's launch configuration or chosen here.
                if resolving && entry.steamProgram == nil {
                    LabeledContent15("程序") { ProgressView() }
                } else if programs.isEmpty && entry.steamProgram == nil {
                    Text("未在此游戏的安装文件夹中找到 Windows 程序。")
                        .font(.caption).foregroundStyle(.orange)
                } else {
                    Picker("程序", selection: Binding(get: { entry.steamProgram ?? "" }, set: { pick($0) })) {
                        if entry.steamProgram == nil { Text("选择…").tag("") }
                        ForEach(pickerPrograms, id: \.self) { Text($0).tag($0) }
                    }
                    if entry.steamProgramSource == "steam" {
                        if (entry.steamProgramArguments ?? "").isEmpty {
                            Text("使用 Steam 中此游戏的启动配置。").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("使用 Steam 中此游戏的启动配置及其参数。").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                if !dock.clientInstalled {
                    Text("Madeira Dock 需要 Valve 的客户端组件。请前往“设置”›“Steam”›“Madeira Dock”下载。")
                        .font(.caption).foregroundStyle(.orange)
                }
                // 允许选择 Steam 实际启动的程序，以适配会自行关闭启动器的游戏。
                Picker("Steam 启动程序", selection: Binding(get: { dockProgram ?? "" }, set: { pickDockProgram($0) })) {
                    Text("Steam 默认选择").tag("")
                    ForEach(dockPrograms, id: \.self) { Text($0).tag($0) }
                }.pickerStyle(.menu)
                if dockProgram != nil {
                    Text("Madeira 会在下次 Dock 启动时，用此程序替换 Steam 默认启动程序；启动器会保留，恢复默认选择后会还原。游戏仍由 Valve 客户端启动并验证许可证。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("如果游戏启动器会在启动游戏时关闭 Madeira（例如 Fallout: New Vegas），请选择游戏本身的程序。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("本次启动使用较小的 JIT 内存池（512 MB）", isOn: $dock.compactPool)
                // The game's One-time installs choice (Madeira Dock, DockInstallers).
                if DockInstallers.choiceEnabled, dock.installPrograms[appID] != nil {
                    Picker("一次性安装项", selection: Binding(get: { dock.installRunNext[appID] ?? true },
                                                                   set: { dock.setRunsInstallers(appID, $0) })) {
                        Text("下次启动时运行").tag(true)
                        Text("跳过").tag(false)
                    }.pickerStyle(.menu)
                    DockInstallRequestRows(dock: dock, appID: appID, name: entry.title)
                }
            }
            if let download {
                SteamDownloadStatus(download: download)
                switch download.state {
                case .active, .queued: Button("暂停更新") { steam.pause(appID) }
                case .paused, .failed: Button("继续更新") { steam.install(appID) }
                }
            } else if downloads, steam.updateAvailable(appID: appID, installedBuild: games.builds[appID], installedBranch: games.branches[appID]) {
                Button { steam.install(appID) } label: { Label("有可用更新 — 下载", systemImage: "arrow.down.circle") }
                    .disabled(!steam.signedIn)
            }
            if managed, let recorded = games.languages[appID] {
                if downloads { SteamGameLanguagePicker(appID: appID) }
                LabeledContent15("已安装语言", value: SteamLanguage.name(recorded))
                if downloads, download == nil,
                   let wanted = steam.game(appID)?.languageToDownload(recorded: recorded, installedDepots: games.depots[appID] ?? []) {
                    Button { steam.repair(appID) } label: {
                        Label("下载 \(SteamLanguage.name(wanted)) 版本", systemImage: "character.bubble")
                    }.disabled(!steam.signedIn)
                    Text("添加此游戏的 \(SteamLanguage.name(wanted)) 内容，并让 Steam 以该语言启动游戏。当前语言的文件会保留。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if downloads {
                let installedBranch = games.branches[appID] ?? SteamAppInfo.publicBranch
                SteamBranchPicker(appID: appID, installedBranch: installedBranch)
                let chosen = SteamBranch.chosen(appID)
                if download == nil, chosen != installedBranch {
                    Button { steam.install(appID) } label: {
                        Label(chosen == SteamAppInfo.publicBranch ? "下载公开版本" : "下载 \(chosen)", systemImage: "arrow.triangle.branch")
                    }.disabled(!steam.signedIn)
                    Text("已存在的相同文件会保留，只下载有差异的内容。Steam 随后会以此版本启动游戏。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if downloads, SteamOwnedLibrary.dlcEnabled, let owned = steam.game(appID)?.dlc, !owned.isEmpty {
                let installedDepots = games.depots[appID] ?? []
                let installedDLC = games.installedDLC[appID] ?? [:]
                DisclosureGroup("已拥有的 DLC（\(owned.count)）") {
                    SteamDLCRows(appID: appID, installedDepots: installedDepots, installedDLC: installedDLC)
                    Text("关闭的 DLC 会从下次更新或修复中排除；文件会保留，直到卸载游戏。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if download == nil, let missing = steam.game(appID)?.dlcToDownload(installedDepots: installedDepots, installedDLC: Set(installedDLC.keys)),
                   !missing.isEmpty {
                    Button { steam.repair(appID) } label: {
                        Label(missing.count == 1 ? "下载 DLC：\(missing[0].name)" : "下载 \(missing.count) 个 DLC", systemImage: "puzzlepiece.extension")
                    }.disabled(!steam.signedIn)
                    Text("将 DLC 文件添加到游戏中。游戏本身的文件也会检查并保留，因此耗时会略长于只下载 DLC。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if downloads, download == nil {
                Button { steam.repair(appID) } label: { Label("修复已安装的文件", systemImage: "arrow.triangle.2.circlepath") }
                    .disabled(!steam.signedIn)
                Text("检查已安装的内容，并从当前 Steam 版本下载缺失或已更改的文件。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            LabeledContent15("应用 ID", value: String(appID))
            if let dlc = installedDLC {
                if dlc.isEmpty {
                    LabeledContent15("已安装 DLC", value: "无")
                } else {
                    DisclosureGroup {
                        ForEach(dlc) { item in
                            LabeledContent15 {
                                Text(item.bytes > 0 ? formatBytes(item.bytes) : "").foregroundColor(.secondary)
                            } label: {
                                Text(verbatim: dlcNames[item.id] ?? "DLC \(item.id)")
                            }
                        }
                    } label: {
                        LabeledContent15("已安装 DLC", value: String(dlc.count))
                    }
                }
            }
            if let freeSpace { LabeledContent15("安装位置可用空间", value: formatBytes(freeSpace)) }
            if let status = dock.status {
                VStack(alignment: .leading, spacing: 4) {
                    Text("上次 Dock 启动结果").font(.caption).foregroundStyle(.secondary)
                    Text(status).font(.footnote)
                }
            }
            if managed, download == nil {
                Button("卸载", role: .destructive) { confirmUninstall = true }
            }
        } header: {
            Text("Steam")
        } footer: {
            if direct {
                Text("游戏会直接在 Wine 中启动自身程序，不经过 Steam。适用于无需 Steam 即可运行的游戏（无 DRM）。如果游戏需要 Steam 或需要通过 Steam 验证许可证，则无法通过此方式启动，请改用 Madeira Dock。")
            } else {
                Text("Madeira Dock 会通过 Valve 自家的 Steam 客户端启动游戏，无需打开 Steam 桌面窗口。Valve 客户端会登录你的账户，并判断游戏是否可以运行。")
            }
        }
        .onAppear { dock.refresh(); games.refresh(); dockProgram = DockStartProgram.chosen(appID) }
        .task(id: "\(String(describing: download?.state)) \(installed?.library ?? steam.library(for: appID))") {
            freeSpace = SteamOwnedLibrary.drive.appendingPathComponent(installed?.library ?? steam.library(for: appID)).freeSpace
        }
        .task(id: "\(entry.steamStart ?? "dock") \(installed?.installed == true) \(download == nil)") { await resolveProgram() }
        .task(id: "\(installed?.installed == true) \(download == nil) \(games.builds[appID] ?? 0)") { await loadDLC() }
        .task(id: appID) { if downloads { await steam.refreshBranches(appID) } }
        .confirmationDialog("确定要卸载 \(entry.title) 吗？此设备上下载的文件将被删除，存储在其他位置的存档会保留。",
                            isPresented: $confirmUninstall, titleVisibility: .visible) {
            Button("卸载", role: .destructive) {
                if let installed { steam.uninstall(installed) }
                uninstalled()
            }
        }
    }

    /// "Steam starts" rows: the folder's programs, and a kept choice that is not among them.
    private var dockPrograms: [String] {
        guard let chosen = dockProgram, !programs.contains(chosen) else { return programs }
        return [chosen] + programs
    }

    /// Madeira Dock's "Steam starts": the next Dock start puts the program in place
    /// (or the kept launcher back for Steam's choice).
    private func pickDockProgram(_ program: String) {
        guard let appID = entry.steamAppID else { return }
        let next: String? = program.isEmpty ? nil : program
        guard next != dockProgram else { return }
        dockProgram = next
        DockStartProgram.setChosen(appID, next)
        LogStore.shared.log("[dock-start-program] app=\(appID) chosen=\(next ?? "steam")")
    }

    /// The Program picker's rows: the folder's programs, and a kept choice that is not among them.
    private var pickerPrograms: [String] {
        guard let chosen = entry.steamProgram, !programs.contains(chosen) else { return programs }
        return [chosen] + programs
    }

    /// Start with: Madeira Dock (stored as no choice, the default) or The game.
    private func choose(_ mode: String) {
        let next: String? = mode == SteamDirectStart.mode ? mode : nil
        guard next != entry.steamStart else { return }
        entry.steamStart = next
        LogStore.shared.log("[steam-start] app=\(entry.steamAppID ?? 0) mode=\(next == nil ? "dock" : "game")")
    }

    /// The Program picker's choice; it is kept over Steam's launch configuration.
    private func pick(_ program: String) {
        guard !program.isEmpty, program != entry.steamProgram else { return }
        entry.steamProgram = program
        entry.steamProgramArguments = nil
        entry.steamProgramFolder = nil
        entry.steamProgramSource = "choice"
        LogStore.shared.log("[steam-start] app=\(entry.steamAppID ?? 0) program=choice")
    }

    /// Game details › Steam › Installed DLC: the install record's DLC depots, by DLC app.
    private func loadDLC() async {
        guard let appID = entry.steamAppID, let game = games.games.first(where: { $0.id == appID }), game.installed else {
            installedDLC = nil
            return
        }
        let steamApps = MadeiraDock.drive.appendingPathComponent(game.library, isDirectory: true)
        let found = await Task.detached(priority: .utility) {
            SteamInstallFiles.installedDLC(appID: appID, steamApps: steamApps)
        }.value
        let list = found.map { InstalledDLC(id: $0.key, bytes: $0.value) }.sorted { $0.id < $1.id }
        installedDLC = list
        LogStore.shared.log("[steam-dlc] app=\(appID) installed-dlc=\(list.count)")
        guard !list.isEmpty else { return }
        dlcNames = await steam.names(ofDLC: list.map(\.id), gameAppID: appID)
    }

    /// "The game": lists the install folder's programs and, unless the user picked one that
    /// is still there, takes Steam's launch configuration for the app (SteamDirectStart.choose);
    /// failing that, the only program when there is exactly one.
    private func resolveProgram() async {
        guard let appID = entry.steamAppID else { return }
        let folder = LibraryModel.drive.appendingPathComponent(entry.relativePath, isDirectory: true)
        let found = await Task.detached(priority: .userInitiated) { SteamDirectStart.programs(in: folder) }.value
        programs = found
        // Madeira Dock's "Steam starts" needs only the list.
        guard entry.startsSteamGameDirectly else { return }
        if entry.steamProgramSource == "choice", let program = entry.steamProgram, found.contains(program) { return }
        resolving = true
        let options = await steam.launchOptions(appID: appID) ?? []
        resolving = false
        guard entry.startsSteamGameDirectly, entry.steamAppID == appID else { return }
        let choice = await Task.detached(priority: .userInitiated) { SteamDirectStart.choose(options, installFolder: folder) }.value
        if let choice {
            entry.steamProgram = choice.program
            entry.steamProgramArguments = choice.arguments.isEmpty ? nil : choice.arguments
            entry.steamProgramFolder = choice.folder
            entry.steamProgramSource = "steam"
        } else if let program = entry.steamProgram, found.contains(program) {
            // Kept: an earlier choice that is still installed.
        } else if found.count == 1 {
            entry.steamProgram = found[0]
            entry.steamProgramArguments = nil; entry.steamProgramFolder = nil
            entry.steamProgramSource = "only"
        } else {
            entry.steamProgram = nil
            entry.steamProgramArguments = nil; entry.steamProgramFolder = nil
            entry.steamProgramSource = nil
        }
        LogStore.shared.log("[steam-start] app=\(appID) launch-entries=\(options.count) programs=\(found.count) source=\(entry.steamProgramSource ?? "none")")
    }
}
