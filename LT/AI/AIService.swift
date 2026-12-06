import Foundation

// MARK: - 错误

/// 三层显式错误：网络 / API / 输出与校验。界面直接展示 `message`，不静默兜底。
enum AIError: LocalizedError {
    case notConfigured
    case network(String)
    case api(String)
    case output(String)
    case validation(String)
    case applyFailed(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "AI 助手尚未开启或未填写服务地址、模型与 API Key"
        case .network(let msg):
            return msg
        case .api(let msg):
            return msg
        case .output(let msg):
            return msg
        case .validation(let msg):
            return msg
        case .applyFailed(let msg):
            return "已回滚，数据未变。\(msg)"
        }
    }
}

// MARK: - 消息

struct AIToolCall {
    let id: String
    let name: String
    /// 原始 JSON 字符串（模型给什么就是什么，交给工具层解析校验）
    let arguments: String
}

struct AIMessage {
    enum Role: String {
        case system, user, assistant, tool
    }

    var role: Role
    var content: String?
    var toolCalls: [AIToolCall]
    var toolCallID: String?

    init(role: Role, content: String? = nil, toolCalls: [AIToolCall] = [], toolCallID: String? = nil) {
        self.role = role
        self.content = content
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
    }

    var json: [String: Any] {
        var body: [String: Any] = ["role": role.rawValue]
        body["content"] = content ?? ""
        if !toolCalls.isEmpty {
            body["tool_calls"] = toolCalls.map { call in
                [
                    "id": call.id,
                    "type": "function",
                    "function": ["name": call.name, "arguments": call.arguments],
                ] as [String: Any]
            }
        }
        if let toolCallID {
            body["tool_call_id"] = toolCallID
        }
        return body
    }
}

struct AICompletion {
    let message: AIMessage
    let finishReason: String?
}

// MARK: - 客户端

/// OpenAI 兼容 `/chat/completions` 客户端。只负责一次请求，不持有会话状态。
struct AIService {
    static let shared = AIService()

    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 90
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
    }

    func complete(
        messages: [AIMessage],
        tools: [[String: Any]]?,
        apiKey: String = AIConfig.apiKey,
        baseURL: String? = nil,
        model: String = AIConfig.model
    ) async throws -> AICompletion {
        guard let url = AIConfig.chatEndpoint(for: baseURL) else {
            throw AIError.api("服务地址无效：\(baseURL ?? AIConfig.baseURL)")
        }
        guard !apiKey.isEmpty, !model.isEmpty else { throw AIError.notConfigured }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        var body: [String: Any] = [
            "model": model,
            "messages": messages.map(\.json),
            "temperature": 0.2,
            "max_tokens": 1200,
            "stream": false,
        ]
        if let tools {
            body["tools"] = tools
            body["tool_choice"] = "auto"
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            // Task.cancel() 走 URLSession 抛的是 URLError(.cancelled)，不是 CancellationError：
            // 必须原样转成 CancellationError，让上层走「已取消」分支，而不是红色错误条 + 重试
            if error.code == .cancelled || Task.isCancelled { throw CancellationError() }
            throw AIError.network(Self.networkMessage(error))
        } catch {
            if (error as NSError).code == NSURLErrorCancelled || Task.isCancelled { throw CancellationError() }
            throw AIError.network(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw AIError.api("服务器返回了无法识别的响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw AIError.api(Self.apiMessage(status: http.statusCode, data: data))
        }

        let decoded: APIResponse
        do {
            decoded = try JSONDecoder().decode(APIResponse.self, from: data)
        } catch {
            let snippet = String(data: data.prefix(300), encoding: .utf8) ?? ""
            throw AIError.output("无法解析模型响应：\(snippet)")
        }
        guard let choice = decoded.choices.first else {
            throw AIError.output("模型响应里没有 choices")
        }
        let msg = choice.message
        let calls = (msg.toolCalls ?? []).map {
            AIToolCall(id: $0.id, name: $0.function.name, arguments: $0.function.arguments)
        }
        let content = msg.content?.trimmingCharacters(in: .whitespacesAndNewlines)
        if calls.isEmpty, content == nil || content?.isEmpty == true {
            throw AIError.output("模型没有返回内容（finish_reason：\(choice.finishReason ?? "未知")）")
        }
        return AICompletion(
            message: AIMessage(
                role: .assistant,
                content: content?.isEmpty == true ? nil : content,
                toolCalls: calls
            ),
            finishReason: choice.finishReason
        )
    }

    /// 设置页「测试连接」：一条最小的普通对话
    func testConnection(baseURL: String, model: String, apiKey: String) async throws -> String {
        let reply = try await complete(
            messages: [AIMessage(role: .user, content: "回复「ok」即可，不要调用工具。")],
            tools: nil,
            apiKey: apiKey,
            baseURL: baseURL,
            model: model
        )
        let text = reply.message.content ?? ""
        return text.isEmpty ? "连接成功" : "连接成功：\(text.prefix(60))"
    }

    // MARK: - 模型检测

    struct ModelDetection {
        let models: [String]
        /// 实际可用的 API 前缀，例如 https://api.ginka.cloud/v1
        let resolvedBase: String
    }

    /// 先探 `/v1/models`，不行再退回 `/models`；成功后把可用前缀与模型列表一起返回。
    /// 用户只需要填域名，不需要知道要不要加 /v1。
    func detectModels(baseURL rawBase: String, apiKey: String) async throws -> ModelDetection {
        var base = rawBase.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard !base.isEmpty else { throw AIError.api("请先填写服务地址") }
        guard !apiKey.isEmpty else { throw AIError.api("请先填写 API Key") }

        var candidates: [String] = []
        if base.contains("/v1") {
            candidates = [base]
        } else {
            candidates = [base + "/v1", base]
        }

        var lastError = "无法获取模型列表"
        for candidate in candidates {
            guard let url = URL(string: candidate + "/models") else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            request.timeoutInterval = 30
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { continue }
                guard http.statusCode == 200 else {
                    lastError = Self.apiMessage(status: http.statusCode, data: data)
                    continue
                }
                struct ModelList: Decodable {
                    struct Item: Decodable { let id: String }
                    let data: [Item]
                }
                let list = try JSONDecoder().decode(ModelList.self, from: data)
                let ids = list.data.map(\.id).sorted()
                guard !ids.isEmpty else {
                    lastError = "服务返回的模型列表是空的"
                    continue
                }
                return ModelDetection(models: ids, resolvedBase: candidate)
            } catch let error as URLError {
                lastError = Self.networkMessage(error)
            } catch {
                lastError = error.localizedDescription
            }
        }
        throw AIError.api(lastError)
    }

    // MARK: - 错误文案

    private static func networkMessage(_ error: URLError) -> String {
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost:
            return "无互联网连接"
        case .timedOut:
            return "请求超时（60 秒）"
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
            return "无法连接服务器"
        case .secureConnectionFailed, .serverCertificateUntrusted:
            return "HTTPS 连接失败"
        default:
            return error.localizedDescription
        }
    }

    private static func apiMessage(status: Int, data: Data) -> String {
        let detail = (try? JSONDecoder().decode(APIErrorBody.self, from: data))
        let message = detail?.error?.message ?? detail?.message
        switch status {
        case 401, 403:
            return "API Key 无效或没有访问权限"
        case 429:
            return "请求过于频繁或额度不足"
        default:
            if let message, !message.isEmpty {
                return "HTTP \(status)：\(message)"
            }
            let raw = String(data: data.prefix(200), encoding: .utf8) ?? ""
            return raw.isEmpty ? "HTTP \(status)" : "HTTP \(status)：\(raw)"
        }
    }
}

// MARK: - 响应解码

private struct APIResponse: Decodable {
    let choices: [Choice]
    let model: String?

    struct Choice: Decodable {
        let message: Message
        let finishReason: String?

        enum CodingKeys: String, CodingKey {
            case message
            case finishReason = "finish_reason"
        }
    }

    struct Message: Decodable {
        let role: String?
        let content: String?
        let toolCalls: [ToolCall]?

        enum CodingKeys: String, CodingKey {
            case role, content
            case toolCalls = "tool_calls"
        }
    }

    struct ToolCall: Decodable {
        let id: String
        let function: Function

        struct Function: Decodable {
            let name: String
            let arguments: String
        }
    }

    enum CodingKeys: String, CodingKey {
        case choices, model
    }
}

private struct APIErrorBody: Decodable {
    struct Detail: Decodable {
        let message: String?
    }

    let error: Detail?
    let message: String?
}
