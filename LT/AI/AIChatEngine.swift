import CoreData
import Foundation

struct AIBubble: Identifiable {
    enum Kind {
        case user
        case assistant
        case note
    }

    let id = UUID()
    let kind: Kind
    let text: String
}

/// 会话状态机：发消息 → 只读工具自动执行 → 写工具出清单 → 用户确认 → 单事务落库 → 收尾总结。
@MainActor
final class AIChatEngine: ObservableObject {
    enum Phase: Equatable {
        case idle
        case working(String)
        case confirming
        case executing
        case failed(String)
    }

    @Published var bubbles: [AIBubble] = []
    @Published var phase: Phase = .idle
    @Published private(set) var actions: [AIAction] = []
    @Published var showingConfirm = false

    private let context: NSManagedObjectContext
    private var history: [AIMessage] = []
    /// 待确认清单对应的原始工具调用（按 call id 存）：编辑细节时用它重建 AIAction
    private var pendingCalls: [String: AIToolCall] = [:]
    private var task: Task<Void, Never>?
    /// 确认执行的任务（与主循环 task 分开存：清空聊天/面板关闭时要能取消收尾阶段的它）
    private var executeTask: Task<Void, Never>?
    private var lastUserText = ""

    init(context: NSManagedObjectContext) {
        self.context = context
        let saved = AIChatStore.load()
        bubbles = saved.bubbles
        history = saved.messages
    }

    var isBusy: Bool {
        switch phase {
        case .working, .executing, .confirming:
            return true
        case .idle, .failed:
            return false
        }
    }

    var phaseText: String {
        switch phase {
        case .idle: return ""
        case .working(let text): return text
        case .confirming: return "等待确认"
        case .executing: return "正在执行修改…"
        case .failed: return ""
        }
    }

    // MARK: - 发送

    func send(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isBusy else { return }
        bubbles.append(AIBubble(kind: .user, text: text))
        lastUserText = text
        history.append(AIMessage(role: .user, content: text))
        persist()
        phase = .idle
        run()
    }

    func retry() {
        guard !isBusy, !lastUserText.isEmpty else { return }
        if let last = bubbles.last, last.kind == .user {
            bubbles.removeLast()
        }
        // 重试：去掉历史里最后一条用户消息，再按原样重发
        if let index = history.lastIndex(where: { $0.role == .user }) {
            history.removeSubrange(index..<history.count)
        }
        send(lastUserText)
    }

    // MARK: - 主循环

    private func run() {
        task?.cancel()
        task = Task { [weak self] in await self?.loop() }
    }

    private func loop() async {
        guard AIConfig.isConfigured else {
            phase = .failed(AIError.notConfigured.localizedDescription)
            return
        }
        do {
            for round in 0..<4 {
                try Task.checkCancellation()
                phase = .working(round == 0 ? "正在思考…" : "正在查询数据…")

                let completion = try await AIService.shared.complete(
                    messages: requestMessages(),
                    tools: AIToolRegistry.definitions
                )
                let assistant = completion.message
                history.append(assistant)

                if assistant.toolCalls.isEmpty {
                    let text = assistant.content ?? ""
                    guard !text.isEmpty else {
                        throw AIError.output("模型没有返回内容")
                    }
                    bubbles.append(AIBubble(kind: .assistant, text: text))
                    persist()
                    phase = .idle
                    return
                }

                var writeCalls: [AIToolCall] = []
                var readResults: [(AIToolCall, [String: Any])] = []
                for call in assistant.toolCalls {
                    guard let spec = AIToolRegistry.spec(call.name) else {
                        throw AIError.output("不存在的工具：\(call.name)")
                    }
                    if spec.isWrite {
                        writeCalls.append(call)
                    } else {
                        let result = try AIToolRegistry.runRead(call, in: context)
                        readResults.append((call, result))
                    }
                }
                for (call, result) in readResults {
                    history.append(AIMessage(
                        role: .tool,
                        content: AIPrompt.json(result),
                        toolCallID: call.id
                    ))
                }
                persist()

                if !writeCalls.isEmpty {
                    guard writeCalls.count <= 20 else {
                        throw AIError.validation("一次修改超过 20 条，请分两轮")
                    }
                    let planned = try writeCalls.map {
                        try AIToolRegistry.planWrite($0, in: context, now: Date())
                    }
                    pendingCalls = Dictionary(writeCalls.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    actions = planned
                    phase = .confirming
                    showingConfirm = true
                    return
                }
            }
            throw AIError.output("助手没有给出可执行的方案，请换个说法")
        } catch is CancellationError {
            closeDanglingToolCalls()
            phase = .idle
        } catch {
            closeDanglingToolCalls()
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            phase = .failed(message)
        }
    }

    // MARK: - 确认执行

    func confirm(_ selected: [AIAction]) {
        // 只接受「确认中」的一次提交：按钮双击 / sheet 收尾回调重入时 phase 已不在 confirming，
        // 再跑一遍 apply 会把 create_event / create_todo / create_plan 重复落库
        guard phase == .confirming, !actions.isEmpty else {
            showingConfirm = false
            return
        }
        showingConfirm = false
        let all = actions
        guard !selected.isEmpty else {
            cancelPending()
            return
        }
        let selectedIDs = Set(selected.map(\.id))
        let excluded = all.filter { !selectedIDs.contains($0.id) }
        phase = .executing
        actions = []
        pendingCalls = [:]

        executeTask?.cancel()
        executeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // 清空聊天/面板关闭已取消：别再把这一批写进库、也别重建存档
            guard !Task.isCancelled else {
                phase = .idle
                return
            }
            do {
                let results = try AIExecutor.apply(selected, in: context)
                for (action, data) in zip(selected, results) {
                    history.append(AIMessage(role: .tool, content: AIPrompt.json(data), toolCallID: action.id))
                }
                for action in excluded {
                    history.append(AIMessage(
                        role: .tool,
                        content: AIPrompt.json(["ok": false, "error": "用户取消了这项修改"]),
                        toolCallID: action.id
                    ))
                }
                let executedNote = excluded.isEmpty
                    ? "已执行 \(selected.count) 项修改"
                    : "已执行 \(selected.count) 项修改（\(excluded.count) 项已划掉）"
                bubbles.append(AIBubble(kind: .note, text: executedNote))
                persist()

                guard !Task.isCancelled else {
                    phase = .idle
                    return
                }
                phase = .working("正在整理结果…")
                do {
                    let completion = try await AIService.shared.complete(
                        messages: requestMessages(),
                        tools: nil
                    )
                    if let text = completion.message.content, !text.isEmpty {
                        history.append(completion.message)
                        bubbles.append(AIBubble(kind: .assistant, text: text))
                    }
                } catch {
                    // 收尾失败不影响已完成的修改：界面上已经有本地汇总
                }
                guard !Task.isCancelled else {
                    phase = .idle
                    return
                }
                persist()
                phase = .idle
            } catch {
                // 取消不是失败：不要弹红色错误条（数据已由 apply 的事务语义保证要么全成、要么全回滚）
                if Task.isCancelled {
                    phase = .idle
                    return
                }
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                phase = .failed(message)
            }
        }
    }

    func cancelPending() {
        // 重入保护：已取消过（actions 空）就只收起清单，不要重复追加「已取消」气泡与 tool 结果
        guard !actions.isEmpty else {
            showingConfirm = false
            return
        }
        showingConfirm = false
        pendingCalls = [:]
        for action in actions {
            history.append(AIMessage(
                role: .tool,
                content: AIPrompt.json(["ok": false, "error": "用户取消了这项修改"]),
                toolCallID: action.id
            ))
        }
        actions = []
        bubbles.append(AIBubble(kind: .note, text: "已取消，未做任何修改"))
        persist()
        phase = .idle
    }

    func cancelCurrent() {
        task?.cancel()
        task = nil
        executeTask?.cancel()
        executeTask = nil
        closeDanglingToolCalls()
        actions = []
        pendingCalls = [:]
        showingConfirm = false
        phase = .idle
        bubbles.append(AIBubble(kind: .note, text: "已取消"))
        persist()
    }

    // MARK: - 历史维护

    /// 关面板时调用：有未确认的修改就丢弃（并补 tool 结果），再落盘
    func dismissPendingIfNeeded() {
        if showingConfirm {
            cancelPending()
        }
        persist()
    }

    /// 左上角「清空聊天记录」：连本地存档一起删，下次从头开始
    func clearChat() {
        task?.cancel()
        task = nil
        executeTask?.cancel()
        executeTask = nil
        actions = []
        pendingCalls = [:]
        showingConfirm = false
        phase = .idle
        bubbles = []
        history = []
        AIChatStore.clear()
    }

    // MARK: - 待确认项编辑

    /// 分类候选（编辑表单用，未归档）
    func categoryNames() -> [String] {
        LTData.fetchCategories(in: context).filter { !$0.isArchived }.map(\.hierarchicalName)
    }

    /// 把分类 id 或层级名归一化成层级名（编辑表单回填用）
    func categoryName(matching raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        let all = LTData.fetchCategories(in: context)
        if let uuid = UUID(uuidString: raw), let category = all.first(where: { $0.id == uuid }) {
            return category.hierarchicalName
        }
        return all.first(where: { $0.hierarchicalName == raw })?.hierarchicalName
    }

    /// 编辑表单回填用：现有记录的时间。
    /// update_event 的 args 常常只带 date 或只带备注，表单必须显示原记录的真实时刻，
    /// 否则用户一保存就把预填的「现在」写回去了。
    func eventSpan(for actionID: String) -> (start: Date, end: Date?)? {
        guard let call = pendingCalls[actionID],
              let data = call.arguments.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data),
              let args = raw as? [String: Any],
              let idRaw = args["id"] as? String,
              let uuid = UUID(uuidString: idRaw)
        else { return nil }
        let req = NSFetchRequest<TimeEvent>(entityName: "TimeEvent")
        req.predicate = NSPredicate(format: "id == %@", uuid as NSUUID)
        req.fetchLimit = 1
        guard let event = (try? context.fetch(req))?.first, let start = event.start else { return nil }
        return (start, event.end)
    }

    /// 这条待确认项是否支持修改细节（删除类没有可改参数）
    func isEditable(_ action: AIAction) -> Bool {
        switch action.tool {
        case "create_event", "update_event", "create_todo", "update_todo",
             "toggle_todo", "create_plan_item", "update_plan_item", "set_period_note":
            return true
        default:
            return false
        }
    }

    /// 待确认项的原始工具参数（编辑表单回填用）
    func arguments(for actionID: String) -> [String: Any] {
        guard let call = pendingCalls[actionID],
              let data = call.arguments.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data),
              let obj = raw as? [String: Any]
        else { return [:] }
        return obj
    }

    /// 用编辑后的参数重建这一项：先走同一套 planWrite 校验（报错原样抛出给编辑表单），
    /// 再替换清单和历史里这条 tool_call 的参数，保证确认后执行/收尾总结用的是编辑后的值。
    @discardableResult
    func revise(actionID: String, arguments: [String: Any]) throws -> AIAction {
        guard phase == .confirming, let call = pendingCalls[actionID] else {
            throw AIError.validation("这条修改已不在待确认列表")
        }
        guard JSONSerialization.isValidJSONObject(arguments),
              let data = try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8)
        else {
            throw AIError.validation("参数格式无效")
        }
        let updated = AIToolCall(id: call.id, name: call.name, arguments: text)
        let action = try AIToolRegistry.planWrite(updated, in: context, now: Date())
        pendingCalls[actionID] = updated
        if let index = actions.firstIndex(where: { $0.id == actionID }) {
            actions[index] = action
        }
        if let messageIndex = history.lastIndex(where: {
            $0.role == .assistant && $0.toolCalls.contains { $0.id == actionID }
        }) {
            history[messageIndex].toolCalls = history[messageIndex].toolCalls.map { c in
                c.id == actionID ? updated : c
            }
        }
        persist()
        return action
    }

    private func persist() {
        AIChatStore.save(bubbles: bubbles, messages: history)
    }

    // MARK: - 历史

    private func requestMessages() -> [AIMessage] {
        let categories = LTData.fetchCategories(in: context)
        var list: [AIMessage] = [AIPrompt.system(now: Date(), categories: categories)]
        list.append(contentsOf: prunedHistory())
        return list
    }

    private func prunedHistory() -> [AIMessage] {
        var list = history
        guard list.count > 16 else { return list }
        // 按「轮」裁剪：从第 count-16 条起向前找最近的 assistant，保证 assistant 与它的 tool 结果不被切开
        // （一次确认执行 ≥16 条写入时，末尾 16 条全是 tool 结果，按条数硬切会把上下文全部丢光）
        var start = list.count - 16
        while start > 0, list[start].role != .assistant {
            start -= 1
        }
        if start > 0 { list.removeFirst(start) }
        while let first = list.first, first.role == .tool {
            list.removeFirst()
        }
        return list
    }

    /// 取消时若某条 assistant 的 tool_calls 缺少结果，补上「已取消」，
    /// 否则下一轮请求会因 tool_call_id 不完整被服务端拒绝。
    /// 不能只看 history.last：读写混合的一轮里只读结果已经先 append，写入的 tool_calls 不一定在末尾。
    private func closeDanglingToolCalls() {
        guard let index = history.lastIndex(where: { $0.role == .assistant && !$0.toolCalls.isEmpty }) else { return }
        let answered = Set(history[(index + 1)...].filter { $0.role == .tool }.compactMap(\.toolCallID))
        for call in history[index].toolCalls where !answered.contains(call.id) {
            history.append(AIMessage(
                role: .tool,
                content: AIPrompt.json(["ok": false, "error": "用户取消了操作"]),
                toolCallID: call.id
            ))
        }
    }
}
