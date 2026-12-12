import Foundation
import Security

protocol PlanCredentialStore: Sendable {
  func read(_ key: String) throws -> Data?
  func insert(_ data: Data, for key: String) throws
  func write(_ data: Data, for key: String) throws
}

struct PlanKeychain: PlanCredentialStore {
  let service: String

  private func keychainQuery(_ key: String) throws -> [CFString: Any] {
    guard !service.isEmpty else { throw MobileAIError.invalidConfiguration }
    return [
      kSecClass: kSecClassGenericPassword, kSecAttrService: service,
      kSecAttrAccount: key, kSecUseDataProtectionKeychain: true,
    ]
  }

  func read(_ key: String) throws -> Data? {
    var query = try keychainQuery(key)
    query[kSecReturnData] = true
    query[kSecMatchLimit] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = result as? Data else {
      throw MobileAIError.keychainFailure(status)
    }
    return data
  }

  func insert(_ data: Data, for key: String) throws {
    var query = try keychainQuery(key)
    query[kSecValueData] = data
    query[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let status = SecItemAdd(query as CFDictionary, nil)
    guard status == errSecSuccess else { throw MobileAIError.keychainFailure(status) }
  }

  func write(_ data: Data, for key: String) throws {
    let query = try keychainQuery(key)
    let status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
    if status == errSecItemNotFound {
      try insert(data, for: key)
    } else if status != errSecSuccess {
      throw MobileAIError.keychainFailure(status)
    }
  }
}

extension PlanCredentialStore {
  func hostID() throws -> String {
    let key = "chatgpt-plan-host"
    if let data = try read(key), let id = String(data: data, encoding: .utf8) {
      return id
    }
    let id = "urn:uuid:\(UUID().uuidString.lowercased())"
    do {
      try insert(Data(id.utf8), for: key)
    } catch MobileAIError.keychainFailure(errSecDuplicateItem) {
      guard let data = try read(key), let existing = String(data: data, encoding: .utf8)
      else {
        throw MobileAIError.keychainFailure(errSecDuplicateItem)
      }
      return existing
    }
    return id
  }
}
