#if os(macOS)
import Foundation
import CryptoKit
import Security

/// An owner is provisioned on the server with a public key. Never send the signing key.
struct LocalOwner {
    let id: String
    private let key: Curve25519.Signing.PrivateKey
    var configuration: String {
        "GHOST_OWNER_ID=\(id)\nGHOST_OWNER_PUBLIC_KEY=\(key.publicKey.rawRepresentation.base64EncodedString())"
    }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.zephyracle.ghosttag.owner.v1",
         kSecAttrAccount as String: "archive-signing-key",
         kSecAttrSynchronizable as String: false]
    }

    enum OwnerError: LocalizedError {
        case keychain(OSStatus)
        var errorDescription: String? {
            switch self {
            case .keychain(let code): "无法读取或保存本机管理员身份，请检查登录钥匙串（\(code)）。"
            }
        }
    }

    static func load(create: Bool = false) throws -> LocalOwner? {
        var request = query
        request[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound {
            guard create else { return nil }
            let owner = LocalOwner(id: UUID().uuidString.lowercased(), key: .init())
            var item = query
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            item[kSecAttrLabel as String] = "鬼抓人 · 本机管理员"
            item[kSecValueData as String] = Data(owner.id.utf8) + owner.key.rawRepresentation
            let result = SecItemAdd(item as CFDictionary, nil)
            guard result == errSecSuccess else { throw OwnerError.keychain(result) }
            return owner
        }
        guard status == errSecSuccess, let raw = value as? Data, raw.count == 68,
              let id = String(data: raw.prefix(36), encoding: .utf8), UUID(uuidString: id) != nil else {
            throw OwnerError.keychain(status)
        }
        return try LocalOwner(id: id, key: .init(rawRepresentation: raw.suffix(32)))
    }

    func authorize(_ request: inout URLRequest) throws {
        let stamp = String(Int(Date().timeIntervalSince1970))
        let nonce = UUID().uuidString.lowercased()
        let bodyHash = Data(SHA256.hash(data: request.httpBody ?? Data())).base64EncodedString()
        guard let url = request.url, let host = url.host?.lowercased() else { throw URLError(.badURL) }
        let authority = host + (url.port.flatMap { $0 == 443 ? nil : ":\($0)" } ?? "")
        let message = ["ghost-archive-v1", authority, id, stamp, nonce, bodyHash].joined(separator: "\n")
        let signature = try key.signature(for: Data(message.utf8)).base64EncodedString()
        request.setValue("GhostOwner " + [id, stamp, nonce, signature].joined(separator: "."), forHTTPHeaderField: "Authorization")
    }
}
#endif
