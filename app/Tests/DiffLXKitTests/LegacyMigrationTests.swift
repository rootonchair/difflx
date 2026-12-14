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
        XCTAssertFalse(LegacyMigration.moveDataFolder(from: old, to: new), "an existing diffLX folder is kept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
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
