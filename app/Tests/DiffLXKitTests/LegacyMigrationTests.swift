import XCTest
@testable import DiffLXKit

final class LegacyMigrationTests: XCTestCase {
    func testOldBundleIDs() {
        XCTAssertEqual(LegacyMigration.oldBundleID(for: "io.github.difflx.app"), "io.github.dmlx.app")
        XCTAssertEqual(LegacyMigration.oldBundleID(for: "io.github.difflx.app.dev"), "io.github.dmlx.app.dev")
    }

    func testMovesTheOldDataFolderOnlyWhenTheNewOneIsMissing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("dMLX"), new = root.appendingPathComponent("diffLX")
        try FileManager.default.createDirectory(at: old.appendingPathComponent("results"), withIntermediateDirectories: true)
        try Data("db".utf8).write(to: old.appendingPathComponent("app.sqlite"))

        XCTAssertTrue(LegacyMigration.moveDataFolder(from: old, to: new))
        XCTAssertEqual(try Data(contentsOf: new.appendingPathComponent("app.sqlite")), Data("db".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))

        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try Data("png".utf8).write(to: new.appendingPathComponent("results/img_1.png"))
        XCTAssertFalse(LegacyMigration.moveDataFolder(from: old, to: new), "a diffLX folder with images is kept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
    }

    /// 0.1.0 made the new folder (tips) before moving the old one; a Mac that ran it gets its dMLX data back.
    func testReplacesANewFolderNobodyUsed() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let old = root.appendingPathComponent("dMLX"), new = root.appendingPathComponent("diffLX")
        try fm.createDirectory(at: old.appendingPathComponent("results"), withIntermediateDirectories: true)
        try Data("png".utf8).write(to: old.appendingPathComponent("results/img_old.png"))
        // What 0.1.0's first launch leaves: tips, an empty results folder and a database with no chats.
        try fm.createDirectory(at: new.appendingPathComponent("tips/.tipkit"), withIntermediateDirectories: true)
        try fm.createDirectory(at: new.appendingPathComponent("results/workflows"), withIntermediateDirectories: true)
        let store = try Store(path: new.appendingPathComponent("app.sqlite"))
        _ = store
        XCTAssertTrue(LegacyMigration.isUnused(new))

        XCTAssertTrue(LegacyMigration.moveDataFolder(from: old, to: new))
        XCTAssertTrue(fm.fileExists(atPath: new.appendingPathComponent("results/img_old.png").path))
        XCTAssertFalse(fm.fileExists(atPath: old.path))
    }

    func testANewFolderWithAChatIsUsed() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try Store(path: root.appendingPathComponent("app.sqlite"))
        try store.save(Session(title: "Poster"))
        XCTAssertFalse(LegacyMigration.isUnused(root))
    }

    func testCopiesOldSettingsOnceWithoutOverwriting() throws {
        let suite = "difflx.tests.\(UUID().uuidString)", oldDomain = "difflx.tests.old.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); defaults.removePersistentDomain(forName: oldDomain) }
        defaults.setPersistentDomain(["onboardingCompleted": true, "appearance": "dark"], forName: oldDomain)
        defaults.set("light", forKey: "appearance")

        LegacyMigration.copySettings(from: oldDomain, into: defaults)
        XCTAssertTrue(defaults.bool(forKey: "onboardingCompleted"))
        XCTAssertEqual(defaults.string(forKey: "appearance"), "light")
        XCTAssertNil(defaults.persistentDomain(forName: oldDomain))

        defaults.setPersistentDomain(["late": 1], forName: oldDomain)
        LegacyMigration.copySettings(from: oldDomain, into: defaults)
        XCTAssertNil(defaults.object(forKey: "late"), "copied once only")
    }
}
