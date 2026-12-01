import Foundation
import Security

/// Where Nora lives and the token that lets this phone talk to her.
/// Set by scanning the QR the PC shows (noraglasses://connect?server=...&token=...) or by pasting.
enum Settings {
  static let defaultServer = "https://agentic.norrita.com/api/v1"

  static var server: String {
    get { UserDefaults.standard.string(forKey: "server") ?? defaultServer }
    set { UserDefaults.standard.set(newValue, forKey: "server") }
  }

  static let defaultBridge = "https://glasses.wonderbazar.in"

  /// The PC's glasses bridge (bridge/glasses_bridge.py through the Cloudflare tunnel).
  static var bridge: String {
    get { UserDefaults.standard.string(forKey: "bridge") ?? defaultBridge }
    set { UserDefaults.standard.set(newValue, forKey: "bridge") }
  }

  static var token: String? {
    get { Keychain.read("relayToken") }
    set { if let v = newValue, !v.isEmpty { Keychain.write("relayToken", v) } else { Keychain.delete("relayToken") } }
  }

  static var relayURL: URL? {
    URL(string: server.replacingOccurrences(of: "https://", with: "wss://")
      .replacingOccurrences(of: "http://", with: "ws://") + "/nora/relay")
  }

  /// Handles noraglasses://connect?server=...&token=... Returns true when it was a connect link.
  @discardableResult
  static func handle(_ url: URL) -> Bool {
    guard url.scheme == "noraglasses", url.host == "connect",
          let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return false }
    if let s = items.first(where: { $0.name == "server" })?.value, s.hasPrefix("http") { server = s }
    if let b = items.first(where: { $0.name == "bridge" })?.value, b.hasPrefix("http") { bridge = b }
    if let t = items.first(where: { $0.name == "token" })?.value, !t.isEmpty { token = t }
    return true
  }
}

enum Keychain {
  private static let service = "com.norrita.noraglasses"

  static func write(_ key: String, _ value: String) {
    delete(key)
    let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                            kSecAttrAccount as String: key, kSecValueData as String: Data(value.utf8),
                            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
    SecItemAdd(q as CFDictionary, nil)
  }

  static func read(_ key: String) -> String? {
    let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                            kSecAttrAccount as String: key, kSecReturnData as String: true,
                            kSecMatchLimit as String: kSecMatchLimitOne]
    var out: AnyObject?
    guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
    return String(data: d, encoding: .utf8)
  }

  static func delete(_ key: String) {
    let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                            kSecAttrAccount as String: key]
    SecItemDelete(q as CFDictionary)
  }
}
