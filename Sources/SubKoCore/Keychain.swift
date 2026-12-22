import Foundation
import Security

/// API 키를 macOS 키체인에만 보관한다. 파일이나 로그에는 남기지 않는다.
public enum Keychain {
    static let service = "com.subko.app"
    public static let claudeAccount = "anthropic-api-key"

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    public static func read(_ account: String) -> String? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    public static func save(_ value: String, account: String) -> Bool {
        SecItemDelete(query(account) as CFDictionary)
        guard !value.isEmpty else { return true }
        var request = query(account)
        request[kSecValueData as String] = Data(value.utf8)
        return SecItemAdd(request as CFDictionary, nil) == errSecSuccess
    }

    /// 환경 변수 → 키체인 순으로 Claude API 키를 찾는다.
    public static func claudeAPIKey() -> String? {
        if let env = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"], !env.isEmpty { return env }
        return read(claudeAccount)
    }
}
