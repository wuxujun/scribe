import Foundation
import Security

/// Keychain 访问错误类型（描述中不包含任何敏感密钥内容）。
public enum KeychainError: Error, Sendable, Equatable, LocalizedError {
    /// 底层 Security 框架返回非预期状态码。
    case unhandledStatus(OSStatus)
    /// 读取到的数据无法解码为 UTF-8 字符串。
    case invalidData

    public var errorDescription: String? {
        switch self {
        case let .unhandledStatus(status):
            return "Keychain 操作失败 (OSStatus: \(status))"
        case .invalidData:
            return "Keychain 数据解码失败"
        }
    }
}

/// Keychain 密钥存储抽象协议（用于解耦系统 Security 框架与单元测试替身）。
///
/// 约束：
/// - 所有实现必须线程安全（`Sendable`）；
/// - 严禁在日志或错误描述中输出任何密钥原文。
public protocol KeychainStoring: Sendable {
    /// 读取指定账号对应的密钥；不存在时返回 `nil`。
    func read(account: String) throws -> String?
    /// 保存或更新指定账号对应的密钥。
    func save(_ value: String, account: String) throws
    /// 删除指定账号对应的密钥（若不存在则静默成功）。
    func delete(account: String) throws
}

/// 基于 macOS Security 框架的系统 Keychain 存储实现。
///
/// 使用 `kSecClassGenericPassword`，`kSecAttrService` 默认采用应用 Bundle ID。
public final class SystemKeychainStore: KeychainStoring {
    /// Keychain 服务标识（默认应用 Bundle ID）。
    public let service: String

    /// 初始化系统 Keychain 存储。
    /// - Parameter service: `kSecAttrService` 值，默认为 `Bundle.main.bundleIdentifier ?? "com.scribe.app"`。
    public init(service: String = Bundle.main.bundleIdentifier ?? "com.scribe.app") {
        self.service = service
    }

    public func read(account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data,
                  let string = String(data: data, encoding: .utf8) else {
                throw KeychainError.invalidData
            }
            return string
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainError.unhandledStatus(status)
        }
    }

    public func save(_ value: String, account: String) throws {
        guard let data = value.data(using: .utf8) else {
            throw KeychainError.invalidData
        }

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw KeychainError.unhandledStatus(addStatus)
            }
            return
        }

        throw KeychainError.unhandledStatus(updateStatus)
    }

    public func delete(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unhandledStatus(status)
        }
    }
}

/// 内存 Keychain 替身（用于单元测试与 SwiftUI Preview，避免触碰真实系统钥匙串）。
public final class InMemoryKeychainStore: KeychainStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String]

    public init(initialValues: [String: String] = [:]) {
        self.storage = initialValues
    }

    public func read(account: String) throws -> String? {
        lock.withLock { storage[account] }
    }

    public func save(_ value: String, account: String) throws {
        lock.withLock { storage[account] = value }
    }

    public func delete(account: String) throws {
        lock.withLock { _ = storage.removeValue(forKey: account) }
    }

    /// 测试辅助：读取当前存储的全部账号键名。
    public var storedAccounts: Set<String> {
        lock.withLock { Set(storage.keys) }
    }
}
