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
    private static let key = "MadeiraDockStartProgram"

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
        let swapping = program.map { $0.lowercased() != launcher.lowercased() } ?? false
        do {
            guard swapping, let program else {
                // No choice (or Steam's own program): the kept launcher goes back.
                guard files.fileExists(atPath: kept.path) else { return .unchanged }
                removeLinkedDLLs(manifest: dllList, folder: target.deletingLastPathComponent(), files: files)
                if files.fileExists(atPath: target.path) { try files.removeItem(at: target) }
                try files.moveItem(at: kept, to: target)
                return .restored
            }
            guard safe(program) else { return .failed("\(program) is outside the game's folder") }
            let source = folder.appendingPathComponent(program)
            guard files.fileExists(atPath: source.path) else { return .failed("\(program) is not in the game's folder") }
            let linked = linkSiblingDLLs(from: source, to: target, manifest: dllList, files: files)
            if files.fileExists(atPath: target.path) {
                if files.fileExists(atPath: kept.path) {
                    // Already swapped: a copy of this program, or of an earlier choice.
                    if files.contentsEqual(atPath: target.path, andPath: source.path) {
                        return linked > 0 ? .swapped : .unchanged
                    }
                    removeLinkedDLLs(manifest: dllList, folder: target.deletingLastPathComponent(), files: files)
                    try files.removeItem(at: target)
                    _ = linkSiblingDLLs(from: source, to: target, manifest: dllList, files: files)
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
            if files.fileExists(atPath: dstPath) { continue }
            let srcPath = srcDir.appendingPathComponent(name).path
            do {
                try files.createSymbolicLink(atPath: dstPath, withDestinationPath: srcPath)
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

    /// A relative path that stays inside the folder.
    private static func safe(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.split(separator: "/").contains("..")
    }
}
