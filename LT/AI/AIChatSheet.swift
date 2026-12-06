import CoreData
import SwiftUI

// MARK: - 入口

/// 左上角 AI 入口：星形按钮 → 对话面板
struct AIEntryButton: View {
    @State private var showChat = false

    var body: some View {
        Button {
            showChat = true
        } label: {
            Image(systemName: "sparkles")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.accentColor)
        }
        .accessibilityLabel("AI 助手")
        .sheet(isPresented: $showChat) {
            AIChatSheet()
        }
    }
}

// MARK: - 对话面板

struct AIChatSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var engine: AIChatEngine
    @StateObject private var speech = SpeechRecognizer()
    @State private var draft = ""
    @State private var speechBase = ""
    @State private var showClearHistory = false
    /// 订阅设置项：从设置页开启/选好模型返回后，面板要立即从「尚未开启」切到对话界面
    /// （AIConfig.isConfigured 是静态读 UserDefaults，SwiftUI 不会追踪它）
    @AppStorage(AIConfig.enabledKey) private var aiEnabled = false
    @AppStorage(AIConfig.baseURLKey) private var aiBaseURL = ""
    @AppStorage(AIConfig.modelKey) private var aiModel = ""

    init() {
        _engine = StateObject(wrappedValue: AIChatEngine(context: PersistenceController.shared.container.viewContext))
    }

    var body: some View {
        NavigationStack {
            Group {
                if aiEnabled && !aiBaseURL.isEmpty && !aiModel.isEmpty && !AIConfig.apiKey.isEmpty {
                    chatBody
                } else {
                    setupBody
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("AI 助手")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showClearHistory = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel("清空聊天记录")
                    .disabled(engine.bubbles.isEmpty)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .sheet(isPresented: $engine.showingConfirm, onDismiss: {
                // 下滑关闭确认清单 = 取消这批修改（confirm() 已先把 phase 改成 .executing，不会误取消）
                if engine.phase == .confirming { engine.cancelPending() }
            }) {
                AIConfirmSheet(
                    engine: engine,
                    onExecute: { engine.confirm($0) },
                    onCancel: { engine.cancelPending() }
                )
            }
            // 听写：partial 是全量替换，拼回录音开始前已有的文字
            .onChange(of: speech.transcript) { _, text in
                if speech.isRecording {
                    draft = speechBase + text
                }
            }
            .onDisappear {
                speech.stop()
                if engine.phase == .confirming {
                    // 有未确认清单：先补 tool 结果再关，否则下一轮请求会带不完整的 tool_calls 被服务端拒
                    engine.cancelPending()
                } else if engine.phase == .executing {
                    // 执行事务在主线程同步完成，不能中途取消；收尾请求随面板一起丢掉，不影响已写入的数据
                } else if engine.isBusy {
                    engine.cancelCurrent()
                } else {
                    engine.dismissPendingIfNeeded()
                }
            }
            .confirmationDialog("清空聊天记录？", isPresented: $showClearHistory, titleVisibility: .visible) {
                Button("清空", role: .destructive) {
                    engine.clearChat()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("会删除本机保存的对话内容，下次打开从头开始。已写入的时间记录、待办与计划不受影响。")
            }
        }
    }

    // MARK: 对话

    private var chatBody: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 10) {
                        if engine.bubbles.isEmpty {
                            emptyState
                        }
                        ForEach(engine.bubbles) { bubble in
                            bubbleRow(bubble).id(bubble.id)
                        }
                        if case .working(let text) = engine.phase {
                            workingRow(text).id("working")
                        } else if engine.phase == .executing {
                            // 执行中不给「取消」：单事务同步写，取消只会让界面与数据不一致
                            statusRow(icon: "gear", text: engine.phaseText, color: .secondary).id("executing")
                        }
                        if case .failed(let message) = engine.phase {
                            errorRow(message).id("error")
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(14)
                }
                .onChange(of: engine.bubbles.count) { _, _ in
                    withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                .onChange(of: engine.phase) { _, _ in
                    withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                }
            }

            Divider()
            if speech.isRecording {
                statusRow(icon: "waveform", text: "正在聆听…再点一次麦克风结束", color: .red)
            } else if let issue = speech.issue {
                statusRow(icon: "exclamationmark.triangle", text: issue, color: .secondary)
            }
            inputBar
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 40))
                .foregroundStyle(Color.accentColor.opacity(0.7))
            Text("AI 助手")
                .font(.headline)
            Text("用一句话记录时间、安排待办、调整计划。\n执行前会先列出修改清单，确认后才写入。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 48)
    }

    @ViewBuilder
    private func bubbleRow(_ bubble: AIBubble) -> some View {
        switch bubble.kind {
        case .user:
            HStack {
                Spacer(minLength: 48)
                Text(bubble.text)
                    .font(.subheadline)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 16)
                            .fill(Color.accentColor.opacity(0.18))
                    )
            }
        case .assistant:
            HStack {
                Text(bubble.text)
                    .font(.subheadline)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 16)
                            .fill(Color(uiColor: .secondarySystemGroupedBackground))
                    )
                    .textSelection(.enabled)
                Spacer(minLength: 48)
            }
        case .note:
            Text(bubble.text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
        }
    }

    private func workingRow(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("取消") { engine.cancelCurrent() }
                .font(.footnote)
        }
        .padding(.horizontal, 4)
    }

    private func errorRow(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                Text(message)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .font(.footnote)
            .foregroundStyle(.red)
            Button("重试") { engine.retry() }
                .font(.footnote)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.red.opacity(0.08))
        )
    }

    private func statusRow(icon: String, text: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
            Text(text)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .font(.footnote)
        .foregroundStyle(color)
        .padding(.horizontal, 16)
        .padding(.top, 6)
    }

    private var inputBar: some View {
        HStack(spacing: 10) {
            TextField("试试「记 30 分钟学习」…", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...4)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 18)
                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                )
                .disabled(isWorking)

            Button {
                if speech.isRecording {
                    speech.stop()
                } else {
                    speechBase = draft
                    speech.start()
                }
            } label: {
                Image(systemName: speech.isRecording ? "stop.circle.fill" : "mic.circle.fill")
                    .font(.title2)
                    .foregroundStyle(speech.isRecording ? Color.red : Color.secondary.opacity(0.55))
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(speech.isRecording ? "停止录音" : "语音输入")

            Button(action: sendDraft) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title2)
                    .foregroundStyle(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                     ? Color.secondary.opacity(0.4) : Color.accentColor)
            }
            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isWorking)
            .accessibilityLabel("发送")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var isWorking: Bool {
        switch engine.phase {
        case .working, .executing, .confirming: return true
        case .idle, .failed: return false
        }
    }

    private func sendDraft() {
        let text = draft
        draft = ""
        engine.send(text)
    }

    // MARK: 未配置

    private var setupBody: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "sparkles")
                .font(.system(size: 40))
                .foregroundStyle(Color.accentColor.opacity(0.7))
            Text("AI 助手尚未开启")
                .font(.headline)
            Text("先在设置里填写服务地址与 API Key，点「检测可用模型」后从列表里选择一个模型。\n开启后，对话内容会发送到你配置的 API 服务。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            NavigationLink {
                AISettingsScreen()
            } label: {
                Text("打开 AI 设置")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - 确认清单

struct AIConfirmSheet: View {
    @ObservedObject var engine: AIChatEngine
    let onExecute: ([AIAction]) -> Void
    let onCancel: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var excluded: Set<String> = []
    /// 正在编辑细节的那一项
    @State private var editing: AIAction?

    /// 直接从引擎读：编辑后 summary 变了，清单要跟着刷新（传值快照不会更新）
    private var actions: [AIAction] { engine.actions }
    private var selected: [AIAction] { actions.filter { !excluded.contains($0.id) } }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(actions) { action in
                        HStack(spacing: 10) {
                            Button {
                                toggle(action)
                            } label: {
                                row(action)
                            }
                            .buttonStyle(.plain)
                            if engine.isEditable(action) {
                                Button {
                                    editing = action
                                } label: {
                                    Image(systemName: "pencil")
                                        .font(.footnote)
                                        .foregroundStyle(Color.accentColor)
                                        .frame(width: 30, height: 30)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("修改这项的细节")
                            }
                        }
                    }
                } footer: {
                    Text("点行可暂时划掉；点铅笔可修改分类、时间、备注等细节。任一项失败会整体回滚，数据不会半改。")
                }
            }
            .navigationTitle("待确认的修改")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("取消") {
                        onCancel()
                        dismiss()
                    }
                }
            }
            .sheet(item: $editing) { action in
                let args = engine.arguments(for: action.id)
                AIActionEditor(
                    engine: engine,
                    action: action,
                    args: args,
                    categoryOptions: engine.categoryNames(),
                    initialCategory: engine.categoryName(matching: (args["category"] as? String) ?? "") ?? "",
                    initialSpan: engine.eventSpan(for: action.id)
                )
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    onExecute(selected)
                    dismiss()
                } label: {
                    Text("执行 \(selected.count) 项修改")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(selected.isEmpty)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(.ultraThinMaterial)
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func toggle(_ action: AIAction) {
        if excluded.contains(action.id) {
            excluded.remove(action.id)
        } else {
            excluded.insert(action.id)
        }
    }

    private func row(_ action: AIAction) -> some View {
        let isExcluded = excluded.contains(action.id)
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: isExcluded ? "circle" : "checkmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(isExcluded ? Color.secondary : Color.accentColor)
            Text(action.summary)
                .font(.subheadline)
                .foregroundStyle(isExcluded ? Color.secondary : Color.primary)
                .strikethrough(isExcluded)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 2)
    }
}

// MARK: - 单项细节编辑

/// 修改一条待确认项的细节参数（分类 / 时间 / 备注 / 循环 / 完成状态等）。
/// 保存时重新走 AIToolRegistry.planWrite 的同一套校验，报错原样显示在表单里。
struct AIActionEditor: View {
    @ObservedObject var engine: AIChatEngine
    let action: AIAction
    /// 原始工具参数（编辑基线：未在表单出现的键保持不变）
    let args: [String: Any]
    let categoryOptions: [String]
    /// update_event 时现有记录的真实时间（args 没带时间时表单按它回填）
    let initialSpan: (start: Date, end: Date?)?
    /// 原始 args 里到底带了哪些时间键：保存时只回写「原本就有」或「用户真的改了」的字段，
    /// 否则只改日期/备注的一次编辑会顺手把时刻也写回去
    private let hadDateArg: Bool
    private let hadStartArg: Bool
    private let hadEndArg: Bool
    private let initialDay: Date
    private let initialStart: Date
    private let initialEnd: Date

    @Environment(\.dismiss) private var dismiss
    @State private var errorText: String?

    // 分类与时间（事件 / 计划共用 day）
    @State private var categoryName: String
    @State private var day: Date
    @State private var start: Date
    @State private var end: Date
    @State private var editTiming: Bool
    @State private var note: String
    @State private var editNote: Bool

    // 待办
    @State private var title: String
    @State private var editTitle: Bool
    @State private var dueMode: Int
    @State private var due: Date
    @State private var dueHasTime: Bool
    @State private var repeatMode: Int
    @State private var repeatUnit: Int
    @State private var repeatEvery: Int
    @State private var repeatEndOn: Bool
    @State private var repeatEnd: Date
    @State private var doneMode: Int

    // 计划
    @State private var text: String
    @State private var editText: Bool
    @State private var editDate: Bool
    @State private var planTimeMode: Int
    @State private var planStart: Date
    @State private var planEnd: Date
    @State private var planDoneMode: Int
    @State private var sortText: String

    // 周/月计划批注
    @State private var periodScope: String
    @State private var periodText: String

    private static let units = ["hour", "day", "week", "month", "year"]
    private static let unitNames = ["小时", "天", "周", "月", "年"]

    init(engine: AIChatEngine, action: AIAction, args: [String: Any],
         categoryOptions: [String], initialCategory: String,
         initialSpan: (start: Date, end: Date?)?) {
        self.engine = engine
        self.action = action
        self.args = args
        self.categoryOptions = categoryOptions
        self.initialSpan = initialSpan
        self.hadDateArg = args["date"] != nil
        self.hadStartArg = args["start"] != nil
        self.hadEndArg = args["end"] != nil

        let now = Date()
        let span = initialSpan
        let argStart = Self.parseHHMM(args["start"] as? String)
        let argEnd = Self.parseHHMM(args["end"] as? String)
        let startDate = argStart ?? span?.start ?? now
        let endDate = argEnd ?? span?.end ?? startDate.addingTimeInterval(1800)
        self.initialStart = startDate
        self.initialEnd = endDate
        let dayDate = Self.parseDay(args["date"] as? String)
            ?? span.map { LTData.startOfDay($0.start) }
            ?? now
        self.initialDay = LTData.startOfDay(dayDate)

        _categoryName = State(initialValue: initialCategory)
        _day = State(initialValue: dayDate)
        _start = State(initialValue: startDate)
        _end = State(initialValue: endDate)
        _editTiming = State(initialValue: args["date"] != nil || args["start"] != nil || args["end"] != nil)
        _note = State(initialValue: (args["note"] as? String) ?? "")
        _editNote = State(initialValue: args["note"] != nil)

        _title = State(initialValue: (args["title"] as? String) ?? "")
        _editTitle = State(initialValue: args["title"] != nil)
        let clearDue = (args["clearDue"] as? Bool) ?? false
        let dueRaw = args["due"] as? String
        _dueMode = State(initialValue: clearDue ? 2 : (dueRaw == nil ? 0 : 1))
        let dueDate = Self.parseDue(dueRaw)
        _due = State(initialValue: dueDate ?? now.addingTimeInterval(3600))
        _dueHasTime = State(initialValue: {
            guard let d = dueDate else { return false }
            let c = Calendar.current.dateComponents([.hour, .minute], from: d)
            return (c.hour ?? 0) != 0 || (c.minute ?? 0) != 0
        }())
        let repeatDict = args["repeat"] as? [String: Any]
        let clearRepeat = (args["clearRepeat"] as? Bool) ?? false
        _repeatMode = State(initialValue: clearRepeat ? 2 : (repeatDict == nil ? 0 : 1))
        _repeatUnit = State(initialValue: Self.units.firstIndex(of: (repeatDict?["unit"] as? String) ?? "day") ?? 1)
        _repeatEvery = State(initialValue: (repeatDict?["every"] as? NSNumber)?.intValue ?? 1)
        let repeatEndRaw = repeatDict?["end"] as? String
        _repeatEndOn = State(initialValue: repeatEndRaw != nil)
        _repeatEnd = State(initialValue: Self.parseDay(repeatEndRaw) ?? now.addingTimeInterval(86400 * 30))
        _doneMode = State(initialValue: ((args["done"] as? Bool).map { $0 ? 1 : 2 }) ?? 0)

        _text = State(initialValue: (args["text"] as? String) ?? "")
        _editText = State(initialValue: args["text"] != nil)
        _editDate = State(initialValue: args["date"] != nil)
        let startMinute = (args["startMinute"] as? NSNumber)?.intValue
        let endMinute = (args["endMinute"] as? NSNumber)?.intValue
        let clearSchedule = (args["clearSchedule"] as? Bool) ?? false
        _planTimeMode = State(initialValue: clearSchedule ? 2 : ((startMinute == nil && endMinute == nil) ? 0 : 1))
        _planStart = State(initialValue: Self.timeFromMinutes(startMinute ?? 540, day: dayDate))
        _planEnd = State(initialValue: Self.timeFromMinutes(endMinute ?? min(1440, (startMinute ?? 540) + 60), day: dayDate))
        _planDoneMode = State(initialValue: ((args["isDone"] as? Bool).map { $0 ? 1 : 2 }) ?? 0)
        _sortText = State(initialValue: ((args["sortOrder"] as? NSNumber)?.intValue).map { String($0) } ?? "")
        _periodScope = State(initialValue: (args["scope"] as? String) ?? "month-plan")
        _periodText = State(initialValue: (args["text"] as? String) ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                switch action.tool {
                case "create_event":
                    eventSections(updating: false)
                case "update_event":
                    eventSections(updating: true)
                case "create_todo":
                    createTodoSections
                case "update_todo":
                    updateTodoSections
                case "toggle_todo":
                    Section {
                        Picker("勾选状态", selection: $doneMode) {
                            Text("按当前状态取反").tag(0)
                            Text("设为已完成").tag(1)
                            Text("设为未完成").tag(2)
                        }
                    }
                case "create_plan_item":
                    createPlanSections
                case "update_plan_item":
                    updatePlanSections
                case "set_period_note":
                    periodSections
                default:
                    Section {
                        Text("这项修改没有可编辑的参数。")
                            .foregroundStyle(.secondary)
                    }
                }

                if let errorText {
                    Section {
                        Text(errorText)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .navigationTitle("修改细节")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") { save() }
                        .fontWeight(.semibold)
                }
            }
        }
        .onAppear {
            // create_event 必须有分类：没给就默认第一个，避免保存时报「请选择分类」
            if action.tool == "create_event", categoryName.isEmpty, let first = categoryOptions.first {
                categoryName = first
            }
        }
    }

    // MARK: 表单（按工具拆分）

    @ViewBuilder
    private func eventSections(updating: Bool) -> some View {
        Section {
            Picker("分类", selection: $categoryName) {
                if updating {
                    Text("不修改").tag("")
                }
                ForEach(categoryOptions, id: \.self) { name in
                    Text(name).tag(name)
                }
            }
        } header: {
            Text("分类")
        }

        Section {
            if updating {
                Toggle("修改日期与时间", isOn: $editTiming)
            }
            if editTiming || !updating {
                DatePicker("日期", selection: $day, displayedComponents: .date)
                DatePicker("开始", selection: $start, displayedComponents: [.hourAndMinute])
                DatePicker("结束", selection: $end, displayedComponents: [.hourAndMinute])
            }
        } header: {
            Text("时间")
        } footer: {
            Text("跨零点的记录请拆成两条。")
        }

        Section {
            if updating {
                Toggle("修改备注", isOn: $editNote)
            }
            if editNote || !updating {
                TextField("备注（写事项本身，如「洗碗」）", text: $note, axis: .vertical)
                    .lineLimit(1...3)
            }
        } header: {
            Text("备注")
        }
    }

    private var createTodoSections: some View {
        Group {
            Section {
                TextField("标题", text: $title, axis: .vertical)
                    .lineLimit(1...2)
            } header: {
                Text("待办")
            }
            Section {
                Toggle("设置到期时间", isOn: Binding(
                    get: { dueMode == 1 },
                    set: { dueMode = $0 ? 1 : 0 }
                ))
                if dueMode == 1 {
                    DatePicker("到期", selection: $due,
                               displayedComponents: dueHasTime ? [.date, .hourAndMinute] : .date)
                    Toggle("含具体时刻", isOn: $dueHasTime)
                }
            } header: {
                Text("到期")
            }
            Section {
                Toggle("循环提醒", isOn: Binding(
                    get: { repeatMode == 1 },
                    set: { repeatMode = $0 ? 1 : 0 }
                ))
                if repeatMode == 1 {
                    repeatFields
                }
            } header: {
                Text("循环")
            }
        }
    }

    private var updateTodoSections: some View {
        Group {
            Section {
                Toggle("修改标题", isOn: $editTitle)
                if editTitle {
                    TextField("标题", text: $title, axis: .vertical)
                        .lineLimit(1...2)
                }
            } header: {
                Text("标题")
            }
            Section {
                Picker("到期", selection: $dueMode) {
                    Text("不修改").tag(0)
                    Text("设置到期时间").tag(1)
                    Text("清除到期时间").tag(2)
                }
                if dueMode == 1 {
                    DatePicker("到期", selection: $due,
                               displayedComponents: dueHasTime ? [.date, .hourAndMinute] : .date)
                    Toggle("含具体时刻", isOn: $dueHasTime)
                }
            } header: {
                Text("到期")
            }
            Section {
                Picker("循环", selection: $repeatMode) {
                    Text("不修改").tag(0)
                    Text("设置循环").tag(1)
                    Text("改为一次性").tag(2)
                }
                if repeatMode == 1 {
                    repeatFields
                }
            } header: {
                Text("循环")
            }
        }
    }

    @ViewBuilder
    private var repeatFields: some View {
        Picker("单位", selection: $repeatUnit) {
            ForEach(0..<Self.units.count, id: \.self) { index in
                Text(Self.unitNames[index]).tag(index)
            }
        }
        Stepper("间隔：每 \(repeatEvery) \(Self.unitNames[repeatUnit])",
                value: $repeatEvery, in: 1...365)
        Toggle("结束日期", isOn: $repeatEndOn)
        if repeatEndOn {
            DatePicker("结束于", selection: $repeatEnd, displayedComponents: .date)
        }
    }

    private var createPlanSections: some View {
        Group {
            Section {
                DatePicker("日期", selection: $day, displayedComponents: .date)
                TextField("计划内容", text: $text, axis: .vertical)
                    .lineLimit(1...3)
            } header: {
                Text("计划")
            }
            Section {
                Toggle("排时段", isOn: Binding(
                    get: { planTimeMode == 1 },
                    set: { planTimeMode = $0 ? 1 : 0 }
                ))
                if planTimeMode == 1 {
                    DatePicker("开始", selection: $planStart, displayedComponents: [.hourAndMinute])
                    DatePicker("结束", selection: $planEnd, displayedComponents: [.hourAndMinute])
                }
            } header: {
                Text("时段")
            }
        }
    }

    private var updatePlanSections: some View {
        Group {
            Section {
                Toggle("修改内容", isOn: $editText)
                if editText {
                    TextField("计划内容", text: $text, axis: .vertical)
                        .lineLimit(1...3)
                }
                Toggle("修改日期", isOn: $editDate)
                if editDate {
                    DatePicker("日期", selection: $day, displayedComponents: .date)
                }
            } header: {
                Text("内容")
            }
            Section {
                Picker("时段", selection: $planTimeMode) {
                    Text("不修改").tag(0)
                    Text("设置时段").tag(1)
                    Text("清回未排时段").tag(2)
                }
                if planTimeMode == 1 {
                    DatePicker("开始", selection: $planStart, displayedComponents: [.hourAndMinute])
                    DatePicker("结束", selection: $planEnd, displayedComponents: [.hourAndMinute])
                }
            } header: {
                Text("时段")
            }
            Section {
                Picker("完成状态", selection: $planDoneMode) {
                    Text("不修改").tag(0)
                    Text("标记完成").tag(1)
                    Text("标记未完成").tag(2)
                }
                TextField("排序值（可不填）", text: $sortText)
                    .keyboardType(.numberPad)
            } header: {
                Text("其他")
            }
        }
    }

    private var periodSections: some View {
        Group {
            Section {
                Picker("范围", selection: $periodScope) {
                    Text("周计划").tag("week-plan")
                    Text("月计划").tag("month-plan")
                }
                DatePicker("归属日期", selection: $day, displayedComponents: .date)
            } header: {
                Text("计划范围")
            } footer: {
                Text("周计划按该周周一开始；月计划按该月 1 号开始。季度计划请分别在三个月各存一份月计划。")
            }
            Section {
                TextField("计划正文", text: $periodText, axis: .vertical)
                    .lineLimit(3...10)
            } header: {
                Text("正文")
            } footer: {
                Text("会整段替换该周 / 该月的计划内容；建议先读取原内容再整理，不要无脑清空重写。")
            }
        }
    }

    // MARK: 保存

    private func save() {
        do {
            let newArgs = try buildArguments()
            // 修改类条目什么都没改就点保存：直接关掉，别让 planWrite 报「没有要修改的内容」
            if action.tool.hasPrefix("update_") {
                let effectiveKeys = newArgs.keys.filter { $0 != "id" }
                if effectiveKeys.isEmpty { dismiss(); return }
            }
            _ = try engine.revise(actionID: action.id, arguments: newArgs)
            dismiss()
        } catch {
            errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// 在原参数基础上按表单覆盖：没动到的键原样保留，动到的按表单值重写
    private func buildArguments() throws -> [String: Any] {
        var out = args
        switch action.tool {
        case "create_event":
            guard !categoryName.isEmpty else { throw AIError.validation("请选择分类") }
            out["category"] = categoryName
            out["date"] = Self.ymd(day)
            out["start"] = Self.hhmm(start)
            out["end"] = Self.hhmm(end)
            let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedNote.isEmpty { out.removeValue(forKey: "note") } else { out["note"] = trimmedNote }
        case "update_event":
            if categoryName.isEmpty { out.removeValue(forKey: "category") } else { out["category"] = categoryName }
            // 只回写「原本就有」或「用户真的改了」的时间字段：
            // 模型只改日期/备注时，别顺手把时刻也写成表单预填值
            let dayChanged = Self.ymd(day) != Self.ymd(initialDay)
            let startChanged = start != initialStart
            let endChanged = end != initialEnd
            out.removeValue(forKey: "date")
            out.removeValue(forKey: "start")
            out.removeValue(forKey: "end")
            if editTiming {
                if hadDateArg || dayChanged { out["date"] = Self.ymd(day) }
                if hadStartArg || startChanged { out["start"] = Self.hhmm(start) }
                if hadEndArg || endChanged { out["end"] = Self.hhmm(end) }
            }
            if editNote { out["note"] = note } else { out.removeValue(forKey: "note") }
        case "create_todo":
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw AIError.validation("标题不能为空") }
            out["title"] = trimmed
            out.removeValue(forKey: "due")
            if dueMode == 1 { out["due"] = Self.dueString(due, hasTime: dueHasTime) }
            out.removeValue(forKey: "repeat")
            if repeatMode == 1 { out["repeat"] = Self.repeatDict(unit: repeatUnit, every: repeatEvery, endOn: repeatEndOn, end: repeatEnd) }
        case "update_todo":
            out.removeValue(forKey: "title")
            out.removeValue(forKey: "due")
            out.removeValue(forKey: "repeat")
            out.removeValue(forKey: "clearDue")
            out.removeValue(forKey: "clearRepeat")
            if editTitle {
                let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { throw AIError.validation("标题不能为空") }
                out["title"] = trimmed
            }
            if dueMode == 1 { out["due"] = Self.dueString(due, hasTime: dueHasTime) }
            if dueMode == 2 { out["clearDue"] = true }
            if repeatMode == 1 { out["repeat"] = Self.repeatDict(unit: repeatUnit, every: repeatEvery, endOn: repeatEndOn, end: repeatEnd) }
            if repeatMode == 2 { out["clearRepeat"] = true }
        case "toggle_todo":
            out.removeValue(forKey: "done")
            if doneMode == 1 { out["done"] = true }
            if doneMode == 2 { out["done"] = false }
        case "create_plan_item":
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw AIError.validation("计划内容不能为空") }
            out["date"] = Self.ymd(day)
            out["text"] = trimmed
            out.removeValue(forKey: "startMinute")
            out.removeValue(forKey: "endMinute")
            if planTimeMode == 1 {
                out["startMinute"] = Self.minuteOfDay(planStart)
                out["endMinute"] = Self.minuteOfDay(planEnd)
            }
        case "update_plan_item":
            out.removeValue(forKey: "text")
            out.removeValue(forKey: "date")
            out.removeValue(forKey: "startMinute")
            out.removeValue(forKey: "endMinute")
            out.removeValue(forKey: "clearSchedule")
            out.removeValue(forKey: "isDone")
            out.removeValue(forKey: "sortOrder")
            if editText {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { throw AIError.validation("计划内容不能为空") }
                out["text"] = trimmed
            }
            if editDate { out["date"] = Self.ymd(day) }
            if planTimeMode == 1 {
                out["startMinute"] = Self.minuteOfDay(planStart)
                out["endMinute"] = Self.minuteOfDay(planEnd)
            } else if planTimeMode == 2 {
                out["clearSchedule"] = true
            }
            if planDoneMode == 1 { out["isDone"] = true }
            if planDoneMode == 2 { out["isDone"] = false }
            let sortTrimmed = sortText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !sortTrimmed.isEmpty {
                guard let n = Int(sortTrimmed) else { throw AIError.validation("排序值必须是整数") }
                out["sortOrder"] = n
            }
        case "set_period_note":
            guard ["week-plan", "month-plan"].contains(periodScope) else {
                throw AIError.validation("范围只能是周计划或月计划")
            }
            let trimmed = periodText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw AIError.validation("计划正文不能为空") }
            out["scope"] = periodScope
            out["date"] = Self.ymd(day)
            out["text"] = trimmed
        default:
            throw AIError.validation("这项修改没有可编辑的参数")
        }
        return out
    }

    // MARK: 格式转换

    private static func formatter(_ pattern: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = pattern
        return f
    }

    private static let dayFormatter = formatter("yyyy-MM-dd")
    private static let dueFormatter = formatter("yyyy-MM-dd HH:mm")
    private static let timeFormatter = formatter("HH:mm")

    private static func parseDay(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return dayFormatter.date(from: raw) ?? dueFormatter.date(from: raw)
    }

    private static func parseDue(_ raw: String?) -> Date? { parseDay(raw) }

    private static func parseHHMM(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty, let parsed = timeFormatter.date(from: raw) else { return nil }
        let c = Calendar.current.dateComponents([.hour, .minute], from: parsed)
        return Calendar.current.date(bySettingHour: c.hour ?? 0, minute: c.minute ?? 0, second: 0, of: Date())
    }

    private static func timeFromMinutes(_ minutes: Int, day: Date) -> Date {
        let m = max(0, min(1440, minutes))
        return Calendar.current.date(byAdding: .minute, value: m, to: LTData.startOfDay(day)) ?? day
    }

    private static func ymd(_ d: Date) -> String { dayFormatter.string(from: d) }

    private static func hhmm(_ d: Date) -> String { timeFormatter.string(from: d) }

    private static func dueString(_ d: Date, hasTime: Bool) -> String {
        (hasTime ? dueFormatter : dayFormatter).string(from: d)
    }

    private static func minuteOfDay(_ d: Date) -> Int {
        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }

    private static func repeatDict(unit: Int, every: Int, endOn: Bool, end: Date) -> [String: Any] {
        var dict: [String: Any] = [
            "unit": units[max(0, min(units.count - 1, unit))],
            "every": max(1, min(365, every)),
        ]
        if endOn { dict["end"] = ymd(end) }
        return dict
    }
}
