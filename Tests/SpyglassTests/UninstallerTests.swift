import XCTest
@testable import Spyglass

/// Uses throwaway folders that refuse to be moved, like apps installed by the App Store or a .pkg.
@MainActor final class UninstallerTests: XCTestCase {
    private var dir: URL!, trash: URL!
    private let fm = FileManager.default

    override func setUp() async throws {
        dir = fm.temporaryDirectory.appendingPathComponent("SpyglassTests-\(UUID().uuidString)")
        trash = dir.appendingPathComponent("trash")
        try fm.createDirectory(at: trash, withIntermediateDirectories: true)
    }
    override func tearDown() async throws {
        _ = sh("/bin/chmod -R u+rwX \(quote(dir.path)); /bin/rm -rf \(quote(dir.path))")
    }

    private func makeApp(_ name: String, in sub: String = "apps", locked: Bool) throws -> URL {
        let u = dir.appendingPathComponent(sub).appendingPathComponent(name)
        try fm.createDirectory(at: u.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: u.appendingPathComponent("Contents/Info.plist"))
        if locked { try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: u.path) }
        return u
    }
    private func sh(_ c: String) -> Bool {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", c]
        try! p.run(); p.waitUntilExit(); return p.terminationStatus == 0
    }
    private func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    /// Stands in for Finder with an approved password: unlocks each item and moves it.
    private func fakeFinder(_ urls: [URL]) -> Uninstaller.FinderReply {
        .done(trashed: urls.map { u in
            let to = trash.appendingPathComponent(u.lastPathComponent).path
            XCTAssertTrue(sh("/bin/chmod u+w \(quote(u.path)); /bin/mv \(quote(u.path)) \(quote(to))"))
            return to
        })
    }
    private func cleanTrash(_ r: Uninstaller.Result) { for m in r.moves { try? fm.removeItem(atPath: m.to) } }

    func testProtectedAppUsesOneFinderRequest() throws {
        let app = try makeApp("Odd.app", locked: true), extra = try makeApp("Left over", in: "support", locked: true)
        XCTAssertThrowsError(try fm.trashItem(at: app, resultingItemURL: nil))
        var asked: [[URL]] = []
        let r = Uninstaller.run(app: app, leftovers: [extra]) { asked.append($0); return self.fakeFinder($0) }
        XCTAssertEqual(asked, [[app, extra]])
        XCTAssertTrue(r.appRemoved); XCTAssertTrue(r.failed.isEmpty); XCTAssertEqual(r.moves.map(\.from), [app.path, extra.path])
    }
    func testOrdinaryAppNeedsNoFinder() throws {
        let app = try makeApp("Plain-\(UUID().uuidString).app", locked: false)
        let r = Uninstaller.run(app: app, leftovers: []) { _ in XCTFail("asked Finder"); return .cancelled }
        defer { cleanTrash(r) }
        XCTAssertTrue(r.appRemoved)
    }
    func testCancellingRemovesNothing() throws {
        let app = try makeApp("Keep.app", locked: true), data = try makeApp("Data", in: "support", locked: false)
        let r = Uninstaller.run(app: app, leftovers: [data]) { _ in .cancelled }
        XCTAssertTrue(r.cancelled); XCTAssertFalse(r.appRemoved); XCTAssertTrue(r.moves.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: data.path))
    }
    func testDataIsKeptWhenFinderSaysDoneButTheAppIsStillThere() throws {
        let app = try makeApp("Stuck.app", locked: true), data = try makeApp("Data", in: "support", locked: false)
        let r = Uninstaller.run(app: app, leftovers: [data]) { _ in .done(trashed: []) }
        XCTAssertFalse(r.appRemoved); XCTAssertEqual(r.failed.count, 1)
        XCTAssertTrue(fm.fileExists(atPath: data.path))
    }
    /// Evernote's containers: a second Finder request meant a second password and a permission error.
    func testProtectedLeftoversNeverCauseASecondFinderRequest() throws {
        let app = try makeApp("App.app", locked: true)
        let data = dir.appendingPathComponent("protected"); try Data().write(to: data)
        try fm.setAttributes([.immutable: true], ofItemAtPath: data.path)
        defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: data.path) }
        var asked: [[URL]] = []
        let r = Uninstaller.run(app: app, leftovers: [data]) { asked.append($0); return self.fakeFinder($0) }
        XCTAssertEqual(asked, [[app]])
        XCTAssertTrue(r.appRemoved); XCTAssertFalse(r.cancelled); XCTAssertEqual(r.failed.map(\.url), [data])
    }
    /// Really asks Finder, with names that would break careless quoting.
    func testFinderTrashesAndPutsBack() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FINDER_TESTS"] == "1", "set FINDER_TESTS=1 to control Finder")
        let id = UUID().uuidString.prefix(6)
        let a = try makeApp("It's \"Odd\" $HOME `x` \\ \(id).app", locked: false), b = try makeApp("Two \(id).app", locked: false)
        guard case .done(let t) = Uninstaller.trashWithFinder([a, b]) else { return XCTFail("Finder refused") }
        XCTAssertEqual(t.count, 2); XCTAssertFalse(Uninstaller.exists(a)); XCTAssertFalse(Uninstaller.exists(b))
        XCTAssertTrue(t.allSatisfy { Uninstaller.exists(URL(fileURLWithPath: $0)) })
        XCTAssertTrue(Uninstaller.putBackWithFinder(URL(fileURLWithPath: t[0]), to: a))
        XCTAssertTrue(Uninstaller.putBackWithFinder(URL(fileURLWithPath: t[1]), to: b))
    }
}
