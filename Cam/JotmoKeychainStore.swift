import Foundation
import Security

protocol JotmoSessionStoring: Sendable {
    func loadSession(environment: JotmoEnvironment) -> JotmoSession?
    func saveSession(_ session: JotmoSession) throws
    func deleteSession(environment: JotmoEnvironment)
    func deviceUniqueCode() -> String
}

final class JotmoKeychainStore: JotmoSessionStoring, @unchecked Sendable {
    static let shared = JotmoKeychainStore()

    private let service = "com.tison.dualcam.jotmo-session"
    private let deviceCodeAccount = "device-unique-code"
    private let lock = NSLock()

    private func accountKey(for environment: JotmoEnvironment) -> String {
        "session-\(environment.rawValue)"
    }

    func loadSession(environment: JotmoEnvironment) -> JotmoSession? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = readData(account: accountKey(for: environment)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let session = try? decoder.decode(JotmoSession.self, from: data),
              session.userId > 0,
              !session.accessToken.isEmpty,
              !session.refreshToken.isEmpty,
              session.environment == environment else { return nil }
        return session
    }

    func saveSession(_ session: JotmoSession) throws {
        lock.lock()
        defer { lock.unlock() }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(session)
        try writeData(data, account: accountKey(for: session.environment))
    }

    func deleteSession(environment: JotmoEnvironment) {
        lock.lock()
        defer { lock.unlock() }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: accountKey(for: environment)
        ]
        SecItemDelete(query as CFDictionary)
    }

    func deviceUniqueCode() -> String {
        lock.lock()
        defer { lock.unlock() }
        if let data = readData(account: deviceCodeAccount),
           let value = String(data: data, encoding: .utf8),
           !value.isEmpty {
            return value
        }
        let generated = "arkcam-ios-" + UUID().uuidString.lowercased()
        try? writeData(Data(generated.utf8), account: deviceCodeAccount)
        return generated
    }

    private func readData(account: String) -> Data? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    private func writeData(_ data: Data, account: String) throws {
        let baseQuery: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrSynchronizable: false
        ]
        let status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = baseQuery
            attributes.forEach { addQuery[$0.key] = $0.value }
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw CamError.message("无法保存即我登录会话到钥匙串（\(addStatus)）")
            }
        } else if status != errSecSuccess {
            throw CamError.message("无法更新即我登录会话（\(status)）")
        }
    }
}
