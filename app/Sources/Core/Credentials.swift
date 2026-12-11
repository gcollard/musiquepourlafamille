import CryptoKit
import Foundation
import Security

struct Credentials: Codable, Equatable, Sendable {
    let serverURL: URL
    let username: String
    let password: String
    /// Kept with the credentials so that cover art URLs stay the same between launches.
    let salt: String

    init(serverURL: URL, username: String, password: String, salt: String = Credentials.newSalt()) {
        self.serverURL = serverURL
        self.username = username
        self.password = password
        self.salt = salt
    }

    /// md5(password + salt), how the Subsonic API (and the import service) authenticate without sending the password.
    var token: String {
        Insecure.MD5.hash(data: Data((password + salt).utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    static func newSalt() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }
}

protocol CredentialStore: Sendable {
    func load() -> Credentials?
    func save(_ credentials: Credentials) throws
    func clear()
}

struct KeychainCredentialStore: CredentialStore {
    struct SaveError: LocalizedError {
        let status: OSStatus
        var errorDescription: String? { "Impossible d’enregistrer la connexion (erreur \(status))." }
    }

    var service = "com.codelion.musiquepourlafamille.server"

    private var baseQuery: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service]
    }

    func load() -> Credentials? {
        var query = baseQuery
        query[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data
        else { return nil }
        return try? JSONDecoder().decode(Credentials.self, from: data)
    }

    func save(_ credentials: Credentials) throws {
        clear()
        var query = baseQuery
        query[kSecValueData] = try JSONEncoder().encode(credentials)
        // Readable while the phone is locked (needed for background playback), never copied to another device.
        query[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw SaveError(status: status) }
    }

    func clear() {
        SecItemDelete(baseQuery as CFDictionary)
    }
}
