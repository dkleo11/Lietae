import Foundation
import Security

/// AI 助手配置：
/// - 开关 / baseURL / 模型名 → UserDefaults（`@AppStorage` 同一组 key）
/// - API Key → 钥匙串，只存本机、不随备份/同步离开设备
enum AIConfig {
    static let enabledKey = "ai.enabled"
    static let baseURLKey = "ai.baseURL"
    static let modelKey = "ai.model"
    /// 检测模型时解析出的实际 API 前缀（例如 https://api.ginka.cloud/v1）；空 = 还没检测
    static let resolvedBaseKey = "ai.resolvedBase"
    /// 检测到的模型列表（JSON 字符串数组），供设置页直接选择
    static let modelsKey = "ai.models"

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }

    static var baseURL: String {
        (UserDefaults.standard.string(forKey: baseURLKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var model: String {
        (UserDefaults.standard.string(forKey: modelKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var apiKey: String { AIKeychain.read() }

    /// 检测模型时解析出的 API 前缀；空表示还没检测过
    static var resolvedBase: String {
        (UserDefaults.standard.string(forKey: resolvedBaseKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 检测到的模型列表（JSON 字符串数组）
    static var detectedModels: [String] {
        guard let raw = UserDefaults.standard.string(forKey: modelsKey),
              let data = raw.data(using: .utf8),
              let list = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return list
    }

    /// 开关打开 + 三项齐备才算可用；任何一项缺失都不发请求
    static var isConfigured: Bool {
        isEnabled && !baseURL.isEmpty && !model.isEmpty && !apiKey.isEmpty
    }

    /// 拼 `/chat/completions`。
    /// 默认用检测模型时解析出的前缀（例如 https://api.ginka.cloud/v1）；
    /// 还没检测过时退回用户填的 baseURL。传了 base 就按传的算。
    static func chatEndpoint(for base: String? = nil) -> URL? {
        var trimmed = (base ?? (resolvedBase.isEmpty ? baseURL : resolvedBase))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.hasSuffix("/chat/completions") {
            trimmed += "/chat/completions"
        }
        // URL(string:) 对「没写协议」的地址会返回非 nil 的相对 URL（scheme 为 nil），
        // 那种 URL 到 URLSession 才报 unsupported URL；这里直接判无效，让「服务地址无效」文案能命中
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              url.host != nil
        else { return nil }
        return url
    }
}

/// API Key 的钥匙串封装。
enum AIKeychain {
    private static let service = "com.leo.shiji.ai"
    private static let account = "apiKey"

    static func read() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8)
        else { return "" }
        return text
    }

    @discardableResult
    static func save(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            delete()
            return true
        }
        delete()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: trimmed.data(using: .utf8) ?? Data(),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
