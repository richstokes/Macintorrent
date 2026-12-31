import Foundation
import Observation
import Security

/// Where the app keeps its data. MACINTORRENT_DATA_DIR gives a throwaway profile for development.
nonisolated enum AppEnvironment {
    static let override = ProcessInfo.processInfo.environment["MACINTORRENT_DATA_DIR"]

    static let dataDirectory: URL = {
        let url = override.map { URL(filePath: $0, directoryHint: .isDirectory) }
            ?? URL.applicationSupportDirectory.appending(path: "com.richstokes.macintorrent", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static let libraryFile = dataDirectory.appending(path: "library.json")
    static let blocklistCache = dataDirectory.appending(path: "blocklist.cache")
    static let preferencesFile = dataDirectory.appending(path: "preferences.json")
}

@Observable
final class SettingsStore {
    var preferences: Preferences {
        didSet {
            guard preferences != oldValue else { return }
            if preferences.proxyAuthenticates && !oldValue.proxyAuthenticates && proxyPassword.isEmpty {
                proxyPassword = Keychain.get(account: "proxy")
            }
            changed()
        }
    }

    /// Read from the keychain only when a proxy needs it, so nobody sees a needless prompt.
    var proxyPassword: String {
        didSet {
            guard proxyPassword != oldValue else { return }
            Keychain.set(proxyPassword, account: "proxy")
            changed()
        }
    }

    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private var pending: Task<Void, Never>?

    init() {
        let loaded = (try? Data(contentsOf: AppEnvironment.preferencesFile)).map(Preferences.decode) ?? Preferences()
        preferences = loaded
        proxyPassword = loaded.proxyAuthenticates ? Keychain.get(account: "proxy") : ""
    }

    /// Coalesces typing in a text field into one save and one engine update.
    private func changed() {
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            save()
            onChange?()
        }
    }

    func save() {
        try? preferences.encoded().write(to: AppEnvironment.preferencesFile, options: .atomic)
    }

    func resetToDefaults() {
        preferences = Preferences()
        proxyPassword = ""
        // It may never have been read, in which case the line above changed nothing.
        Keychain.set("", account: "proxy")
    }
}

nonisolated enum Keychain {
    /// Throwaway profiles don't get to see or change the real password.
    private static let service = AppEnvironment.override == nil ? "com.richstokes.macintorrent" : "com.richstokes.macintorrent.dev"

    private static func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    static func get(account: String) -> String {
        var item: CFTypeRef?
        let request = query(account).merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 }
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func set(_ value: String, account: String) {
        SecItemDelete(query(account) as CFDictionary)
        guard !value.isEmpty else { return }
        SecItemAdd(query(account).merging([kSecValueData: Data(value.utf8)]) { $1 } as CFDictionary, nil)
    }
}
