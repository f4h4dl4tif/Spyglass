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
        _ = sh("/bin/chmod -R u+rwX \(Uninstaller.shellQuote(dir.path)); /bin/rm -rf \(Uninstaller.shellQuote(dir.path))")
    }

    private func makeApp(_ name: String, in sub: String = "apps", locked: Bool) throws -> URL {
        let u = dir.appendingPathComponent(sub).appendingPathComponent(name)
        try fm.createDirectory(at: u.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: u.appendingPathComponent("Contents/Info.plist"))
        if locked { try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: u.path) }
        return u
    }
    private func sh(_ c: String) -> Uninstaller.Approval {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", c]
        try! p.run(); p.waitUntilExit()
        return p.terminationStatus == 0 ? .approved : .failed("exit \(p.terminationStatus)")
    }
    private func cleanTrash(_ r: Uninstaller.Result) { for m in r.moves { try? fm.removeItem(atPath: m.to) } }

    func testProtectedAppIsRemovedWithOneApproval() throws {
        let app = try makeApp("It's \"Odd\" $HOME `x` \\ App.app", locked: true)
        let extra = try makeApp("Left over", in: "support", locked: true)
        XCTAssertThrowsError(try fm.trashItem(at: app, resultingItemURL: nil))   // what 1.2.1 did
        var asked = 0
        let r = Uninstaller.run(app: app, leftovers: [extra]) { asked += 1; return sh($0) }
        defer { cleanTrash(r) }
        XCTAssertEqual(asked, 1)
        XCTAssertTrue(r.appRemoved); XCTAssertTrue(r.failed.isEmpty); XCTAssertEqual(r.moves.count, 2)
        XCTAssertFalse(fm.fileExists(atPath: app.path)); XCTAssertFalse(fm.fileExists(atPath: extra.path))
    }
    func testOrdinaryAppNeedsNoApproval() throws {
        let app = try makeApp("Plain-\(UUID().uuidString).app", locked: false)
        let r = Uninstaller.run(app: app, leftovers: []) { _ in XCTFail("asked for approval"); return .cancelled }
        defer { cleanTrash(r) }
        XCTAssertTrue(r.appRemoved)
    }
    func testCancellingRemovesNothing() throws {
        let app = try makeApp("Keep.app", locked: true), data = try makeApp("Data", in: "support", locked: false)
        let r = Uninstaller.run(app: app, leftovers: [data]) { _ in .cancelled }
        XCTAssertTrue(r.cancelled); XCTAssertFalse(r.appRemoved); XCTAssertTrue(r.moves.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: app.path)); XCTAssertTrue(fm.fileExists(atPath: data.path))
    }
    func testDataIsKeptWhenTheAppCantBeRemoved() throws {
        let app = try makeApp("Stuck.app", locked: true), data = try makeApp("Data", in: "support", locked: false)
        let r = Uninstaller.run(app: app, leftovers: [data]) { _ in .failed("no") }
        XCTAssertFalse(r.appRemoved); XCTAssertEqual(r.failed.first?.reason, "no")
        XCTAssertTrue(fm.fileExists(atPath: data.path))
    }
    func testAppInAProtectedFolderIsMovedByTheApprovedCommand() throws {
        let app = try makeApp("Util.app", in: "Utilities", locked: false)
        let parent = app.deletingLastPathComponent()
        try fm.createDirectory(at: trash.appendingPathComponent("Util.app"), withIntermediateDirectories: true)   // name already taken
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent.path)
        // Unlock the parent just for the command, standing in for administrator rights.
        let r = Uninstaller.run(app: app, leftovers: [], trash: trash) { sh("/bin/chmod 755 \(Uninstaller.shellQuote(parent.path)); " + $0) }
        XCTAssertTrue(r.appRemoved); XCTAssertEqual(try fm.contentsOfDirectory(atPath: trash.path).count, 2)
    }
    func testLinkedFilesOutsideTheAppAreUntouched() throws {
        let outside = dir.appendingPathComponent("outside"); try Data().write(to: outside)
        try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: outside.path)
        let app = try makeApp("Link.app", locked: false)
        try fm.createSymbolicLink(at: app.appendingPathComponent("l"), withDestinationURL: outside)
        XCTAssertEqual(sh(Uninstaller.script(own: [app], move: [])), .approved)
        XCTAssertEqual(try fm.attributesOfItem(atPath: outside.path)[.posixPermissions] as? Int, 0o400)
    }
}
