import AppKit

/// Moves an app and its leftovers to the Trash. Apps installed by the App Store or a .pkg belong to the system,
/// so those need an administrator's approval: everything that needs it is handled with a single password prompt.
enum Uninstaller {
    struct Result {
        var moves: [Move] = []
        var bytes: Int64 = 0
        var failed: [(url: URL, reason: String)] = []
        var cancelled = false
        var appRemoved = false
    }
    enum Approval: Equatable { case approved, cancelled, failed(String) }
    enum Need { case none, takeOwnership, adminMove }

    // MARK: What needs approval

    /// Moving a folder needs write access to the folder itself and to the one it is in.
    /// Only plain permission errors (EACCES) count: privacy blocks (EPERM) aren't solved by a password.
    static func need(_ u: URL) -> Need {
        func denied(_ path: String) -> Bool { access(path, W_OK) != 0 && errno == EACCES }
        if denied(u.deletingLastPathComponent().path) { return .adminMove }
        var s = stat()
        guard lstat(u.path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR else { return .none }
        return denied(u.path) ? .takeOwnership : .none
    }

    static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// Hands the items to the current user, so they can be trashed, put back, and emptied without another password.
    /// Never follows symbolic links.
    static func script(own: [URL], move: [(from: URL, to: URL)]) -> String {
        var lines: [String] = []
        let all = own + move.map(\.from)
        if !all.isEmpty {
            let paths = all.map { shellQuote($0.path) }.joined(separator: " ")
            lines.append("/usr/sbin/chown -RhP \(getuid()):\(getgid()) \(paths)")
            lines.append("/bin/chmod -RP u+rwX \(paths)")
        }
        for m in move { lines.append("/bin/mv -n \(shellQuote(m.from.path)) \(shellQuote(m.to.path))") }
        return lines.joined(separator: "; ")
    }

    // MARK: Run

    /// The app goes first: if it can't be removed, its data is left alone.
    @MainActor static func run(app: URL, leftovers: [URL], trash: URL = Places.home.appendingPathComponent(".Trash"),
                               approve: (String) -> Approval) -> Result {
        var r = Result()
        let fm = FileManager.default
        let urls = [app] + leftovers.filter { fm.fileExists(atPath: $0.path) }
        let needs = urls.map { ($0, need($0)) }
        let own = needs.filter { $0.1 == .takeOwnership }.map(\.0)
        let move = needs.filter { $0.1 == .adminMove }.map { (from: $0.0, to: trash.appendingPathComponent(trashName($0.0, in: trash))) }
        let sizes = Dictionary(urls.map { ($0, Sizer.size(of: $0)) }, uniquingKeysWith: { a, _ in a })

        var note: String?
        if !own.isEmpty || !move.isEmpty {
            switch approve(script(own: own, move: move)) {
            case .approved: break
            case .cancelled: r.cancelled = true; return r
            case .failed(let m): note = m   // some of it may have worked: carry on and report what is left
            }
        }
        for u in urls {
            if let m = move.first(where: { $0.from == u }) {
                if !fm.fileExists(atPath: u.path) { r.moves.append(Move(from: u.path, to: m.to.path)); r.bytes += sizes[u] ?? 0 }
                else { r.failed.append((u, note ?? "macOS didn't allow it")) }
            } else {
                var out: NSURL?
                do {
                    try fm.trashItem(at: u, resultingItemURL: &out)
                    if let o = out as URL? { r.moves.append(Move(from: u.path, to: o.path)) }
                    r.bytes += sizes[u] ?? 0
                } catch { r.failed.append((u, note ?? error.localizedDescription)) }
            }
            if u == app {
                guard r.failed.isEmpty else { return r }
                r.appRemoved = true
            }
        }
        return r
    }

    /// A name that is free in the Trash, in Finder's style.
    static func trashName(_ u: URL, in trash: URL) -> String {
        let name = u.lastPathComponent
        var s = stat()
        guard lstat(trash.appendingPathComponent(name).path, &s) == 0 else { return name }
        let base = u.deletingPathExtension().lastPathComponent, ext = u.pathExtension
        return "\(base) \(UUID().uuidString.prefix(8))" + (ext.isEmpty ? "" : ".\(ext)")
    }

    // MARK: Asking the user

    /// Shows macOS's own administrator prompt. Spyglass never sees or keeps the password.
    @MainActor static func askAdministrator(_ command: String, prompt: String) -> Approval {
        func literal(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        var err: NSDictionary?
        NSAppleScript(source: "do shell script \(literal(command)) with prompt \(literal(prompt)) with administrator privileges")?.executeAndReturnError(&err)
        guard let err else { return .approved }
        if err[NSAppleScript.errorNumber] as? Int == -128 { return .cancelled }
        return .failed(err[NSAppleScript.errorMessage] as? String ?? "macOS didn't allow it")
    }

    /// Readable only with Full Disk Access.
    static var hasFullDiskAccess: Bool {
        let fd = open(Places.library.appendingPathComponent("Application Support/com.apple.TCC/TCC.db").path, O_RDONLY)
        guard fd >= 0 else { return false }
        close(fd); return true
    }

    static func openFullDiskAccessSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
    }

    /// Asks for Full Disk Access the first time only. Returns false if the user went to grant it (uninstall again afterwards).
    @MainActor static func askForFullDiskAccessOnce() -> Bool {
        let key = "askedFullDiskAccess"
        guard !hasFullDiskAccess, !UserDefaults.standard.bool(forKey: key) else { return true }
        UserDefaults.standard.set(true, forKey: key)
        let a = NSAlert()
        a.messageText = "Allow Spyglass to remove apps completely?"
        a.informativeText = "macOS protects other apps and their data. Turn on Spyglass under Full Disk Access once and it can remove everything an app leaves behind. Without it, some files may stay.\n\nSpyglass asks this only once. You can change it later in Settings › Library."
        a.addButton(withTitle: "Open System Settings")
        a.addButton(withTitle: "Continue Without")
        guard a.runModal() == .alertFirstButtonReturn else { return true }
        openFullDiskAccessSettings()
        return false
    }
}
