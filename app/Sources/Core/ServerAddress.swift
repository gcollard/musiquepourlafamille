import Foundation

/// Turns what someone typed into a server URL. Plain HTTP is refused except on the local network.
enum ServerAddress {
    enum Problem: LocalizedError, Equatable {
        case invalid
        case insecure

        var errorDescription: String? {
            switch self {
            case .invalid: "L’adresse du serveur n’est pas valide."
            case .insecure: "La connexion doit être sécurisée : utilisez une adresse en https://."
            }
        }
    }

    static func parse(_ input: String) throws -> URL {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }

        var parts = URLComponents(string: text)
        while parts?.path.hasSuffix("/") == true { parts?.path.removeLast() }

        guard let components = parts,
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty,
              components.query == nil, components.fragment == nil,
              components.user == nil,
              let url = components.url
        else { throw Problem.invalid }

        if scheme == "http", !isLocal(host) { throw Problem.insecure }
        return url
    }

    static func isLocal(_ host: String) -> Bool {
        let host = host.lowercased()
        if host == "localhost" || host.hasSuffix(".local") { return true }

        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { UInt8($0) }
        guard parts.count == 4, octets.count == 4 else { return false }
        switch (octets[0], octets[1]) {
        case (127, _), (10, _), (192, 168), (172, 16...31): return true
        default: return false
        }
    }
}
