import AppKit

/// Moves an app and its leftovers to the Trash.
///
/// Apps from the App Store or a .pkg belong to the system, and macOS (App Management) stops other apps from changing
/// them even with an administrator's password. Finder is allowed to, so those items are handed to Finder, which shows
/// its own password prompt.
enum Uninstaller {
    struct Result {
        var moves: [Move] = []
        var bytes: Int64 = 0
        var failed: [(url: URL, reason: String)] = []
        var cancelled = false
        var appRemoved = false
    }
    /// `trashed` is in the same order as the items asked for; empty if Finder didn't say where they went.
    enum FinderReply { case done(trashed: [String]), cancelled, failed(String) }

    /// Moving a folder needs write access to the folder itself and to the one it is in.
    /// Only ownership (EACCES) counts: Finder can't get past privacy blocks (EPERM) either.
    static func needsFinder(_ u: URL) -> Bool {
        func denied(_ path: String) -> Bool { access(path, W_OK) != 0 && errno == EACCES }
        if denied(u.deletingLastPathComponent().path) { return true }
        var s = stat()
        guard lstat(u.path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR else { return false }
        return denied(u.path)
    }

    /// The app goes first: if it can't be removed, its data is left alone.
    @MainActor static func run(app: URL, leftovers: [URL], finder: ([URL]) -> FinderReply) -> Result {
        var r = Result()
        let extras = leftovers.filter(exists)
        let sizes = Dictionary(([app] + extras).map { ($0, Sizer.size(of: $0)) }, uniquingKeysWith: { a, _ in a })

        func trashDirectly(_ u: URL) -> Bool {
            var out: NSURL?
            guard (try? FileManager.default.trashItem(at: u, resultingItemURL: &out)) != nil else { return false }
            if let o = out as URL? { r.moves.append(Move(from: u.path, to: o.path)) }
            r.bytes += sizes[u] ?? 0
            return true
        }
        /// What counts is whether each item is really gone, not what Finder reports.
        func trashWithFinder(_ urls: [URL]) {
            guard !urls.isEmpty else { return }
            var trashed: [String] = [], reason = "Finder couldn't move it to the Trash"
            switch finder(urls) {
            case .done(let t): trashed = t
            case .cancelled: r.cancelled = true; reason = "Cancelled"
            case .failed(let m): reason = m
            }
            for (i, u) in urls.enumerated() {
                if exists(u) { r.failed.append((u, reason)); continue }
                if trashed.count == urls.count { r.moves.append(Move(from: u.path, to: trashed[i])) }
                r.bytes += sizes[u] ?? 0
            }
        }

        // One Finder request, so one password prompt, for the app and every leftover that needs it.
        var rest = extras
        if needsFinder(app) {
            trashWithFinder([app] + extras.filter(needsFinder))
            rest = extras.filter { exists($0) && !needsFinder($0) }
        } else if !trashDirectly(app) { trashWithFinder([app]) }
        guard !exists(app) else { return r }
        r.appRemoved = true
        // Never send these to Finder: for data macOS protects (such as containers) it asks for the password again,
        // then shows a permission error.
        for u in rest where !trashDirectly(u) { r.failed.append((u, "protected by macOS")) }
        return r
    }

    /// True for anything at this path, including a broken link.
    static func exists(_ u: URL) -> Bool { var s = stat(); return lstat(u.path, &s) == 0 }

    /// Asks an app to quit and waits for it. Finder won't trash an app that is open.
    @MainActor static func quit(bundleID: String) -> Bool {
        guard !bundleID.isEmpty else { return true }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        let pids = running.map(\.processIdentifier).filter { $0 > 0 }
        running.forEach { $0.terminate() }
        for _ in 0..<50 where pids.contains(where: { kill($0, 0) == 0 }) { Thread.sleep(forTimeInterval: 0.1) }
        return !pids.contains { kill($0, 0) == 0 }
    }

    // MARK: Protected leftovers

    /// Readable only with Full Disk Access.
    static var hasFullDiskAccess: Bool {
        let fd = open(Places.library.appendingPathComponent("Application Support/com.apple.TCC/TCC.db").path, O_RDONLY)
        guard fd >= 0 else { return false }
        close(fd); return true
    }

    /// The first time some leftovers are protected, offers Full Disk Access. Never asks again.
    @MainActor static func offerFullDiskAccessOnce(app: String, left: Int) {
        let key = "askedFullDiskAccess"
        guard left > 0, !hasFullDiskAccess, !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        let a = NSAlert()
        a.messageText = "\(app) was uninstalled, but \(left) protected item\(left == 1 ? " was" : "s were") left"
        a.informativeText = "macOS protects other apps' data. Turning on Spyglass under Full Disk Access lets it clean up more of what apps leave behind. This is optional, and Spyglass won't ask again."
        a.addButton(withTitle: "Open System Settings"); a.addButton(withTitle: "Not Now")
        if a.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!) }
    }

    // MARK: Finder

    static func literal(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }

    static func trashScript(_ urls: [URL]) -> String {
        // Items are named by text, not alias: sending an alias makes macOS check Spyglass's own right to change the app
        // and warn that it was prevented from doing so.
        """
        set p to {\(urls.map { "(POSIX file \(literal($0.path))) as text" }.joined(separator: ", "))}
        set out to {}
        with timeout of 900 seconds
            tell application "Finder"
                set l to {}
                repeat with x in p
                    set end of l to item (x as text)
                end repeat
                set r to delete l
                if class of r is not list then set r to {r}
                repeat with x in r
                    set end of out to URL of x
                end repeat
            end tell
        end timeout
        return out
        """
    }

    /// macOS asks once whether Spyglass may control Finder. Spyglass never sees the password typed into Finder's prompt.
    @MainActor static func trashWithFinder(_ urls: [URL]) -> FinderReply {
        var err: NSDictionary?
        let d = NSAppleScript(source: trashScript(urls))?.executeAndReturnError(&err)
        if let err { return reply(for: err) }
        guard let d, d.numberOfItems > 0 else { return .done(trashed: []) }
        return .done(trashed: (1...d.numberOfItems).compactMap { d.atIndex($0)?.stringValue.flatMap(URL.init(string:))?.path })
    }

    @MainActor static func reply(for err: NSDictionary) -> FinderReply {
        switch err[NSAppleScript.errorNumber] as? Int {
        case -128: return .cancelled
        case -1743:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
            return .failed("allow Spyglass to control Finder in Privacy & Security › Automation, then try again")
        default: return .failed(err[NSAppleScript.errorMessage] as? String ?? "Finder couldn't move it to the Trash")
        }
    }

    /// Puts a system-owned item back from the Trash; Finder asks for the password.
    @MainActor static func putBackWithFinder(_ item: URL, to dest: URL) -> Bool {
        guard item.lastPathComponent == dest.lastPathComponent, exists(item), !exists(dest) else { return false }
        let src = "with timeout of 900 seconds\nset a to (POSIX file \(literal(item.path))) as text\nset b to (POSIX file \(literal(dest.deletingLastPathComponent().path))) as text\ntell application \"Finder\" to move item a to folder b\nend timeout"
        var err: NSDictionary?
        NSAppleScript(source: src)?.executeAndReturnError(&err)
        return exists(dest)
    }
}
