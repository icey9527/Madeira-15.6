// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation

/// Madeira Dock: "Steam starts" (Game details › Steam). Madeira can start only one
/// 32-bit program per session, so a game whose 32-bit launcher starts the game
/// (Fallout: New Vegas's FalloutNVLauncher.exe) ends the session at the launcher's
/// Play: the game's code is never made executable. With a program chosen here, the
/// program Steam's launch entry names is kept beside it as "<name>.madeira-launcher"
/// and a copy of the chosen program takes its name, so Valve's client (which still
/// starts the game and checks ownership) starts the game itself. Without a choice
/// the kept launcher is put back. Both happen at a Dock start, while no session runs.
enum DockStartProgram {
    /// The launcher's file while a copy of the chosen program has its name. Not an
    /// .exe, so the Program picker does not list it.
    static let keptSuffix = ".madeira-launcher"
    /// Lists sibling DLLs linked beside a swapped program from a subdirectory.
    private static let dllListSuffix = ".madeira-launcher.dlls"
    /// Tracks the temporary relative symlink created for Ren'Py's `..\..\<stem>.py` lookup.
    private static let pyLinkSuffix = ".madeira-launcher.pylink"
    private static let key = "MadeiraDockStartProgram"

    /// Auto-detects the real Ren'Py runtime executable under `lib/<platform>/<stem>.exe`
    /// when a Steam launch entry points at the root Ren'Py stub launcher (`<stem>.exe`)
    /// alongside `<stem>.py` and a `renpy/` directory. No game names or AppIDs are hardcoded.
    static func detectRenPyProgram(launcher: String, folder: URL, files: FileManager = .default) -> String? {
        guard safe(launcher), launcher.lowercased().hasSuffix(".exe") else { return nil }
        let target = folder.appendingPathComponent(launcher)
        let dir = target.deletingLastPathComponent()
        let stem = target.deletingPathExtension().lastPathComponent
        guard !stem.isEmpty else { return nil }

        let pyURL = dir.appendingPathComponent(stem + ".py")
        var isRenPyDir: ObjCBool = false
        let renpyDir = dir.appendingPathComponent("renpy")
        guard files.fileExists(atPath: pyURL.path),
              files.fileExists(atPath: renpyDir.path, isDirectory: &isRenPyDir),
              isRenPyDir.boolValue else { return nil }

        let candidates = [
            "lib/py3-windows-x86_64",
            "lib/py3-windows-i686",
            "lib/py2-windows-x86_64",
            "lib/py2-windows-i686",
            "lib/windows-x86_64",
            "lib/windows-i686",
        ]
        let exeName = target.lastPathComponent
        for relDir in candidates {
            let relExe = "\(relDir)/\(exeName)"
            if files.fileExists(atPath: dir.appendingPathComponent(relExe).path) {
                let prefix = launcher.contains("/")
                    ? (launcher as NSString).deletingLastPathComponent + "/"
                    : ""
                return prefix + relExe
            }
        }
        return nil
    }

    /// The program (relative to the install folder, "FalloutNV.exe") Steam's launch
    /// entry is swapped for; nil: Steam's own.
    static func chosen(_ appID: Int, defaults: UserDefaults = .standard) -> String? {
        let all = defaults.dictionary(forKey: key) as? [String: String]
        return all?[String(appID)]
    }

    static func setChosen(_ appID: Int, _ program: String?, defaults: UserDefaults = .standard) {
        var all = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        all[String(appID)] = program
        defaults.set(all, forKey: key)
    }

    enum Outcome: Equatable {
        /// Nothing to do: no choice and nothing kept, or the copy is already in place.
        case unchanged
        /// The launcher was kept and the chosen program copied in its place.
        case swapped
        /// The kept launcher was put back.
        case restored
        case failed(String)
    }

    /// Puts the chosen program (nil: none) in place of `launcher`, the program Steam's
    /// launch entry names; both are relative to `folder`, the game's install folder.
    static func apply(launcher: String, program: String?, folder: URL, files: FileManager = .default) -> Outcome {
        guard safe(launcher) else { return .failed("Steam's launch entry \(launcher) is outside the game's folder") }
        let target = folder.appendingPathComponent(launcher)
        let kept = URL(fileURLWithPath: target.path + keptSuffix)
        let dllList = URL(fileURLWithPath: target.path + dllListSuffix)
        let pyList = URL(fileURLWithPath: target.path + pyLinkSuffix)
        let swapping = program.map { $0.lowercased() != launcher.lowercased() } ?? false
        do {
            guard swapping, let program else {
                // No choice (or Steam's own program): the kept launcher goes back.
                guard files.fileExists(atPath: kept.path) else {
                    removePyLink(manifest: pyList, files: files)
                    return .unchanged
                }
                removeLinkedDLLs(manifest: dllList, folder: target.deletingLastPathComponent(), files: files)
                removePyLink(manifest: pyList, files: files)
                if files.fileExists(atPath: target.path) { try files.removeItem(at: target) }
                try files.moveItem(at: kept, to: target)
                return .restored
            }
            guard safe(program) else { return .failed("\(program) is outside the game's folder") }
            let source = folder.appendingPathComponent(program)
            guard files.fileExists(atPath: source.path) else { return .failed("\(program) is not in the game's folder") }
            let linked = linkSiblingDLLs(from: source, to: target, manifest: dllList, files: files)
            let pyLinked = linkRenPyBootstrap(from: source, to: target, manifest: pyList, files: files)
            if files.fileExists(atPath: target.path) {
                if files.fileExists(atPath: kept.path) {
                    // Already swapped: a copy of this program, or of an earlier choice.
                    if files.contentsEqual(atPath: target.path, andPath: source.path) {
                        return (linked > 0 || pyLinked) ? .swapped : .unchanged
                    }
                    removeLinkedDLLs(manifest: dllList, folder: target.deletingLastPathComponent(), files: files)
                    removePyLink(manifest: pyList, files: files)
                    try files.removeItem(at: target)
                    _ = linkSiblingDLLs(from: source, to: target, manifest: dllList, files: files)
                    _ = linkRenPyBootstrap(from: source, to: target, manifest: pyList, files: files)
                } else {
                    try files.moveItem(at: target, to: kept)
                }
            }
            try files.copyItem(at: source, to: target)
            return .swapped
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// When a swapped program lives in a subdirectory (e.g. Ren'Py's lib/windows-i686/python.exe),
    /// Wine searches the launcher's directory for its sibling DLLs (python27.dll, SDL2.dll, etc.).
    /// Link any missing sibling DLLs beside the target and record them so restore cleans them up.
    @discardableResult
    private static func linkSiblingDLLs(from source: URL, to target: URL, manifest: URL, files: FileManager) -> Int {
        let srcDir = source.deletingLastPathComponent().standardizedFileURL
        let dstDir = target.deletingLastPathComponent().standardizedFileURL
        guard srcDir.path != dstDir.path else { return 0 }
        guard let items = try? files.contentsOfDirectory(atPath: srcDir.path) else { return 0 }
        var created = (try? String(contentsOf: manifest, encoding: .utf8))?
            .split(separator: "\n").map(String.init) ?? []
        let existing = Set(created.map { $0.lowercased() })
        var added = 0
        for name in items where name.lowercased().hasSuffix(".dll") {
            let dstPath = dstDir.appendingPathComponent(name).path
            if files.fileExists(atPath: dstPath) || isSymbolicLink(atPath: dstPath, files: files) { continue }
            let srcURL = srcDir.appendingPathComponent(name)
            let relDest = relativePath(from: dstDir, to: srcURL)
            do {
                try files.createSymbolicLink(atPath: dstPath, withDestinationPath: relDest)
                if !existing.contains(name.lowercased()) { created.append(name) }
                added += 1
            } catch {
                fputs("[dock-program] failed to link \(name) from \(srcDir.lastPathComponent): \(error.localizedDescription)\n", stderr)
            }
        }
        if !created.isEmpty {
            try? created.joined(separator: "\n").write(to: manifest, atomically: true, encoding: .utf8)
        }
        return added
    }

    private static func removeLinkedDLLs(manifest: URL, folder: URL, files: FileManager) {
        if let text = try? String(contentsOf: manifest, encoding: .utf8) {
            for line in text.split(separator: "\n") {
                let name = String(line)
                guard !name.isEmpty, !name.contains("/"), name != "..", name != "." else { continue }
                let path = folder.appendingPathComponent(name).path
                if let attrs = try? files.attributesOfItem(atPath: path),
                   attrs[.type] as? FileAttributeType == .typeSymbolicLink {
                    try? files.removeItem(atPath: path)
                }
            }
        }
        try? files.removeItem(at: manifest)
    }

    /// Ren'Py's `lib/<platform>/<stem>.exe` resolves its bootstrap script as `<exe_dir>\..\..\<stem>.py`.
    /// When swapped into the game root, that points two directories above the game folder.
    /// Create a tracked relative symlink there pointing back to `<game_root>/<stem>.py` so any Ren'Py game launches cleanly.
    @discardableResult
    private static func linkRenPyBootstrap(from source: URL, to target: URL, manifest: URL, files: FileManager) -> Bool {
        let srcDir = source.deletingLastPathComponent().standardizedFileURL
        let dstDir = target.deletingLastPathComponent().standardizedFileURL
        guard srcDir.path != dstDir.path else { return false }
        let stem = target.deletingPathExtension().lastPathComponent
        let pyFile = dstDir.appendingPathComponent(stem + ".py")
        var isDir: ObjCBool = false
        let renpyDir = dstDir.appendingPathComponent("renpy")
        guard files.fileExists(atPath: pyFile.path),
              files.fileExists(atPath: renpyDir.path, isDirectory: &isDir),
              isDir.boolValue else { return false }

        let parent2 = dstDir.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL
        let linkURL = parent2.appendingPathComponent(stem + ".py")
        let relDest = relativePath(from: parent2, to: pyFile)

        if isSymbolicLink(atPath: linkURL.path, files: files) {
            if (try? files.destinationOfSymbolicLink(atPath: linkURL.path)) == relDest {
                try? linkURL.path.write(to: manifest, atomically: true, encoding: .utf8)
                return false
            }
            try? files.removeItem(at: linkURL)
        } else if files.fileExists(atPath: linkURL.path) {
            // Never overwrite a real file outside the game folder.
            return false
        }

        do {
            try files.createSymbolicLink(atPath: linkURL.path, withDestinationPath: relDest)
            try? linkURL.path.write(to: manifest, atomically: true, encoding: .utf8)
            fputs("[dock-program] linked Ren'Py bootstrap \(linkURL.lastPathComponent) -> \(relDest)\n", stderr)
            return true
        } catch {
            fputs("[dock-program] failed to link Ren'Py bootstrap \(stem).py: \(error.localizedDescription)\n", stderr)
            return false
        }
    }

    private static func removePyLink(manifest: URL, files: FileManager) {
        if let path = try? String(contentsOf: manifest, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           !path.isEmpty,
           isSymbolicLink(atPath: path, files: files) {
            try? files.removeItem(atPath: path)
        }
        try? files.removeItem(at: manifest)
    }

    private static func isSymbolicLink(atPath path: String, files: FileManager) -> Bool {
        (try? files.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    private static func relativePath(from: URL, to: URL) -> String {
        let a = from.standardizedFileURL.pathComponents
        let b = to.standardizedFileURL.pathComponents
        var shared = 0
        while shared < a.count, shared < b.count, a[shared] == b[shared] { shared += 1 }
        let ups = Array(repeating: "..", count: a.count - shared)
        return (ups + b[shared...]).joined(separator: "/")
    }

    /// A relative path that stays inside the folder.
    private static func safe(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.split(separator: "/").contains("..")
    }
}
