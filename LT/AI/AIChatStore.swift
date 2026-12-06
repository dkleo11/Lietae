import Foundation

/// 会话落盘：关面板/杀进程后，下次打开还能接着聊。
/// 只存本机 Application Support，不进 iCloud、不进备份。
enum AIChatStore {
    private struct StoredBubble: Codable {
        let kind: String
        let text: String
    }

    private struct StoredCall: Codable {
        let id: String
        let name: String
        let arguments: String
    }

    private struct StoredMessage: Codable {
        let role: String
        let content: String?
        let toolCalls: [StoredCall]
        let toolCallID: String?
    }

    private struct StoredChat: Codable {
        let bubbles: [StoredBubble]
        let messages: [StoredMessage]
    }

    private static var fileURL: URL? {
        let fm = FileManager.default
        guard let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let folder = dir.appendingPathComponent("Lietae", isDirectory: true)
        if !fm.fileExists(atPath: folder.path) {
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        return folder.appendingPathComponent("ai-chat.json")
    }

    static func load() -> (bubbles: [AIBubble], messages: [AIMessage]) {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url),
              let chat = try? JSONDecoder().decode(StoredChat.self, from: data)
        else { return ([], []) }

        let bubbles = chat.bubbles.map { stored -> AIBubble in
            let kind: AIBubble.Kind
            switch stored.kind {
            case "user": kind = .user
            case "assistant": kind = .assistant
            default: kind = .note
            }
            return AIBubble(kind: kind, text: stored.text)
        }
        var messages = chat.messages.map { stored -> AIMessage in
            AIMessage(
                role: AIMessage.Role(rawValue: stored.role) ?? .assistant,
                content: stored.content,
                toolCalls: stored.toolCalls.map {
                    AIToolCall(id: $0.id, name: $0.name, arguments: $0.arguments)
                },
                toolCallID: stored.toolCallID
            )
        }
        messages = sanitize(messages)
        return (bubbles, messages)
    }

    static func save(bubbles: [AIBubble], messages: [AIMessage]) {
        guard let url = fileURL else { return }
        let storedBubbles = bubbles.suffix(60).map { bubble -> StoredBubble in
            let kind: String
            switch bubble.kind {
            case .user: kind = "user"
            case .assistant: kind = "assistant"
            case .note: kind = "note"
            }
            return StoredBubble(kind: kind, text: bubble.text)
        }
        var storedMessages = messages.suffix(40)
        // 截断点若落在 assistant 与其 tool 结果之间，开头的孤儿 tool 消息必须丢掉，
        // 否则下次 load 出来的历史以 tool 开头，请求会因缺少前导 assistant 被服务端拒
        while let first = storedMessages.first, first.role == .tool {
            storedMessages.removeFirst()
        }
        let storedMessagesMapped = storedMessages.map { message -> StoredMessage in
            StoredMessage(
                role: message.role.rawValue,
                content: message.content,
                toolCalls: message.toolCalls.map {
                    StoredCall(id: $0.id, name: $0.name, arguments: $0.arguments)
                },
                toolCallID: message.toolCallID
            )
        }
        let chat = StoredChat(bubbles: Array(storedBubbles), messages: Array(storedMessagesMapped))
        guard let data = try? JSONEncoder().encode(chat) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func clear() {
        guard let url = fileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// 上次会话可能在工具调用中间被强杀：补齐缺失的 tool 结果，避免下一轮请求
    /// 因 tool_call_id 不完整被服务端拒绝。
    private static func sanitize(_ messages: [AIMessage]) -> [AIMessage] {
        var result: [AIMessage] = []
        for message in messages {
            result.append(message)
            guard message.role == .assistant, !message.toolCalls.isEmpty else { continue }
            let answered = Set(
                result.filter { $0.role == .tool }.compactMap(\.toolCallID)
            )
            for call in message.toolCalls where !answered.contains(call.id) {
                result.append(AIMessage(
                    role: .tool,
                    content: AIPrompt.json(["ok": false, "error": "上次会话在确认前结束，这项修改没有执行"]),
                    toolCallID: call.id
                ))
            }
        }
        // 先按条数截断，再无条件去掉开头的孤儿 tool 消息：
        // 存档本身最多 40 条（save 用 suffix(40)），只把去头逻辑放在 >40 分支里等于永远不执行
        if result.count > 40 {
            result.removeFirst(result.count - 40)
        }
        while let first = result.first, first.role == .tool {
            result.removeFirst()
        }
        return result
    }
}
