import Foundation
import Security

/// diffLX was called dMLX up to 0.1.0b5. A Mac that ran dMLX keeps its data under the old names: the data
/// folder (~/Library/Application Support/dMLX), the settings (io.github.dmlx.app) and the API keys in the
/// Keychain (app.dmlx.*). This moves them to the new names once, so models, chats and keys carry over.
public enum LegacyMigration {
    static let oldFolderName = "dMLX"
    static let oldKeychainPrefix = "app.dmlx."
    static let newKeychainPrefix = "app.difflx."
    private static let settingsCopiedKey = "legacyMigration.settingsCopied"

    /// The old settings domain for a bundle ID: io.github.difflx.app -> io.github.dmlx.app (and .dev).
    public static func oldBundleID(for bundleID: String) -> String {
        bundleID.replacingOccurrences(of: "io.github.difflx.app", with: "io.github.dmlx.app")
    }

    /// Runs before anything reads the data folder or the settings. Never throws: a failed move leaves
    /// the old data where it was, and diffLX starts as on a new Mac.
    public static func run(bundleID: String?, defaults: UserDefaults = .standard) {
        if ProcessInfo.processInfo.environment["DIFFLX_HOME"]?.isEmpty ?? true {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            moveDataFolder(from: support.appendingPathComponent(oldFolderName), to: Store.dataDirectory())
        }
        if let bundleID { copySettings(from: oldBundleID(for: bundleID), into: defaults) }
    }

    /// Moves the old folder to the new place when only the old one exists. Returns whether it moved.
    @discardableResult
    public static func moveDataFolder(from old: URL, to new: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: old.path), !fm.fileExists(atPath: new.path) else { return false }
        do {
            try fm.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: old, to: new)
            return true
        } catch {
            return false
        }
    }

    /// Copies the old settings once, without overwriting a setting diffLX already has.
    public static func copySettings(from oldDomain: String, into defaults: UserDefaults) {
        guard !defaults.bool(forKey: settingsCopiedKey) else { return }
        defer { defaults.set(true, forKey: settingsCopiedKey) }
        guard let old = defaults.persistentDomain(forName: oldDomain) else { return }
        for (key, value) in old where defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
        }
        defaults.removePersistentDomain(forName: oldDomain)
    }

    /// The key a Keychain item had under dMLX, moved to the new service name with `save`. Asked once per
    /// item (macOS may ask the user to allow it, since the old app made the item), so a refusal or a Mac
    /// that never ran dMLX costs nothing later. Returns "" when there is nothing to move.
    public static func adoptKeychainItem(service: String, account: String, defaults: UserDefaults = .standard,
                                         save: (String) throws -> Void) -> String {
        let flag = "legacyMigration.keychain.\(service).\(account)"
        guard service.hasPrefix(newKeychainPrefix), !defaults.bool(forKey: flag) else { return "" }
        defaults.set(true, forKey: flag)
        let oldIdentity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: oldKeychainPrefix + service.dropFirst(newKeychainPrefix.count),
            kSecAttrAccount as String: account,
        ]
        var query = oldIdentity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else {
            return ""
        }
        let value = String(decoding: data, as: UTF8.self)
        guard !value.isEmpty, (try? save(value)) != nil else { return "" }
        SecItemDelete(oldIdentity as CFDictionary)
        return value
    }
}
