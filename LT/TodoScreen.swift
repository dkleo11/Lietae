import CoreData
import SwiftUI

struct TodoScreen: View {
    @Environment(\.managedObjectContext) private var context
    @FetchRequest(sortDescriptors: [
        NSSortDescriptor(key: "isDone", ascending: true),
        NSSortDescriptor(key: "createdAt", ascending: false),
    ])
    private var todos: FetchedResults<TodoItem>

    @State private var editorPresented = false
    /// 正在编辑的待办（非 nil 时弹编辑器）；nil = 新建
    @State private var editing: TodoItem?
    @State private var showDone = false
    /// 勾选完成时那一行的 UUID，用来播放完成动画
    @State private var animatingID: UUID?
    /// 时间敏感的列表每 30 秒重算一次：否则页面开着不动时，
    /// 到点该出现的一次性待办、循环提醒的下一轮，永远不会自己冒出来
    @State private var now = Date()
    private let clock = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    /// 今天（或逾期）该做的：一次性待办（未完成且今天/逾期/无日期）+ 循环待办本轮未勾的
    private var active: [TodoItem] {
        todos.filter { t in
            if t.repeatRule != nil { return t.isDueForList }
            guard !t.isDone else { return false }
            guard let due = t.dueDate else { return true }   // 无日期 = 随时可做
            // 按整日比较：今天晚些时候的具体时刻也算「今天」，新建时不会因为时间还没到就从列表消失；
            // 未来日期（明天及以后）仍不挤列表
            return LTData.startOfDay(due) <= LTData.startOfDay(now)
        }
        // 按有效截止时刻升序、无日期的排最后：
        // 不再沿用 @FetchRequest 的「isDone 升序」——循环待办撤销后 isDone 会残留 true 到下一轮为止，
        // 按它排会把这条沉到列表最底部，看着像丢了（审查 P2-1）。
        // 撤销了最后一轮的那条 displayDue 退回被撤掉的那一轮（过期日），因此排在最前，符合「还没做」。
        .sorted { a, b in
            let da = a.displayDue ?? .distantFuture
            let db = b.displayDue ?? .distantFuture
            if da != db { return da < db }
            return (a.createdAt ?? .distantPast) > (b.createdAt ?? .distantPast)
        }
    }

    /// 已完成区：一次性待办按 isDone；循环待办只有「已结束且最后一轮已完成」才进这里——
    /// 这类条目没有「下一轮」可去，不收进来就会在待办/将来/已完成三区全无（审查 P2-2）。
    /// 未结束的循环待办完成后仍只进「将来」预告下一次（见 upcoming），到期自动回「待办」区，三区互不重复。
    private var done: [TodoItem] {
        todos.filter { t in
            if t.repeatRule == nil { return t.isDone }
            return t.isRepeatEnded && t.doneThisRound
        }
    }

    /// 将来区：一次性待办 = 未完成且截止日在今天之后（按整日比较）；
    /// 循环待办 = 下一轮（nextDueDate）还没到的那条，含「本轮刚完成 / 刚撤销」后推到下一轮的情形，
    /// 行尾显示下一次日期/时刻；这样未来日期的待办（以及循环的下一次）在待办页始终看得见。
    /// 与 active 互斥：active 只收 nextDue <= 现在 的循环待办与今天/逾期的一次性待办。
    private var upcoming: [TodoItem] {
        let today = LTData.startOfDay(now)
        // 循环分支的「还没到」用实时 Date()，与 active 里 isDueForList 同一口径：
        // now 每 30 秒才刷新一次，若用 now 判断，刚到期的条目可能在刷新间隙同时出现在两区。
        let current = Date()
        return todos
            .filter { t in
                guard !t.isDone || t.repeatRule != nil else { return false }
                if t.repeatRule == nil {
                    guard let due = t.dueDate else { return false }
                    return LTData.startOfDay(due) > today
                }
                // 循环待办：只要没到循环结束日、下一轮还没到，就进「将来」。
                // 刚完成本轮时 doneThisRound == true、nextDueDate 已是下一轮，同样落在这里：
                // 用户看到的是下一次日期/时刻，而不是一条停在「已完成」里的旧条目。
                // hour 类同一天多轮：doneThisRound 与 nextDueDate > now 是同一个判据
                //（lastDone + N 小时 > now），到期那一刻两区判定同时翻转，不会出现消失窗口。
                guard !t.isRepeatEnded, let next = t.nextDueDate else { return false }
                return next > current
            }
            .sorted { a, b in
                let ea = a.effectiveDue ?? .distantFuture
                let eb = b.effectiveDue ?? .distantFuture
                if ea != eb { return ea < eb }
                return (a.createdAt ?? .distantPast) < (b.createdAt ?? .distantPast)
            }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    // 新增待办放在待办栏目里，不再占右上角工具栏
                    Button {
                        editorPresented = true
                    } label: {
                        Label("新待办", systemImage: "plus.circle.fill")
                    }

                    if active.isEmpty {
                        Text("暂无待办，可点「新待办」添加。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(active) { todo in
                        // 只有点前面的圆圈才切换完成态；行本身留给右滑与长按
                        TodoRow(todo: todo, animating: animatingID == todo.id,
                                onEdit: { editing = todo }, onToggle: { toggle(todo) })
                            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                                Button { editing = todo } label: { Label("编辑", systemImage: "pencil") }
                                    .tint(.blue)
                            }
                            .contextMenu { editMenu(todo) }
                    }
                    .onDelete { indexSet in
                        delete(at: indexSet, in: active)
                    }
                } header: {
                    Text("待办 · \(active.count)")
                }

                if !upcoming.isEmpty {
                    Section {
                        ForEach(upcoming) { todo in
                            upcomingRow(todo)
                        }
                        .onDelete { indexSet in
                            delete(at: indexSet, in: upcoming)
                        }
                    } header: {
                        Text("将来 · \(upcoming.count)")
                    }
                }

                if !done.isEmpty {
                    Section {
                        if showDone {
                            // 展开态：第一行是收起按钮，点哪儿展开就从哪儿收起
                            Button {
                                withAnimation { showDone = false }
                            } label: {
                                HStack {
                                    Image(systemName: "chevron.up.circle")
                                        .foregroundStyle(.secondary)
                                    Text("收起已完成")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            ForEach(done) { todo in
                                // 已完成的行也只点圆圈切换：一次性待办撤销完成、循环待办撤销本轮
                                TodoRow(todo: todo, onEdit: { editing = todo },
                                        onToggle: { toggle(todo) })
                                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                                        Button { editing = todo } label: { Label("编辑", systemImage: "pencil") }
                                            .tint(.blue)
                                    }
                                    .contextMenu { editMenu(todo) }
                            }
                            .onDelete { indexSet in
                                delete(at: indexSet, in: done)
                            }
                        } else {
                            Button {
                                withAnimation { showDone = true }
                            } label: {
                                HStack {
                                    Image(systemName: "chevron.down.circle")
                                        .foregroundStyle(.secondary)
                                    Text("查看已完成的 \(done.count) 条")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    } header: {
                        Text("已完成 · \(done.count)")
                    }
                }
            }
            // iPad：整页收窄到可读宽度居中；iPhone 原样
            .readableContent(maxWidth: 640)
            .floatingTabCompensation(0, regular: 24)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("待办")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    AIEntryButton()
                }
            }
            .onReceive(clock) { _ in now = Date() }
            .sheet(isPresented: $editorPresented) {
                TodoEditor()
            }
            .sheet(item: $editing) { todo in
                TodoEditor(todo: todo)
            }
        }
    }

    /// 长按菜单：编辑（补时间、改周期都从这里进）
    private func editMenu(_ todo: TodoItem) -> some View {
        Button { editing = todo } label: { Label("编辑", systemImage: "pencil") }
    }

    /// 「将来」区一行：循环待办只预告下一次，不传 onToggle（圆圈保持空心、整行不点勾）；
    /// 刚完成 / 刚撤销本轮（doneThisRound || skippedThisRound）的行额外给「撤销本轮完成」菜单，
    /// 误勾后不用等到期就能撤回（审查 P2-4）。撤销走与待办区 toggle 同一条动画/写回路径，
    /// 只是入口换成菜单——圆圈依旧不可点，避免提前勾掉下一轮。一次性行保持可勾 + 外层长按编辑。
    @ViewBuilder
    private func upcomingRow(_ todo: TodoItem) -> some View {
        let isRepeat = todo.repeatRule != nil
        let toggleAction: (() -> Void)? = isRepeat ? nil : { toggle(todo) }
        let undoAction: (() -> Void)? = isRepeat && (todo.doneThisRound || todo.skippedThisRound)
            ? { toggle(todo) } : nil
        let row = TodoRow(todo: todo,
                          animating: animatingID == todo.id,
                          doneOverride: isRepeat ? false : nil,
                          onEdit: { editing = todo },
                          onToggle: toggleAction,
                          onUndo: undoAction)
            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                Button { editing = todo } label: { Label("编辑", systemImage: "pencil") }
                    .tint(.blue)
            }
        if undoAction != nil {
            // 撤销菜单由 TodoRow 行内提供（撤销 + 编辑），这里不再叠外层 contextMenu
            row
        } else {
            row.contextMenu { editMenu(todo) }
        }
    }

    private func toggle(_ todo: TodoItem) {
        Haptics.success()
        // 先播完成动画（圆点填充 + 划线 + 轻弹），再写状态让行淡出
        withAnimation(.spring(response: 0.32, dampingFraction: 0.55)) {
            animatingID = todo.id
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            // 动画期间这行可能已被滑动删除：对象失效后继续读写属性会崩，直接放弃这次写入
            guard !todo.isDeleted, todo.managedObjectContext != nil else {
                withAnimation(.easeOut(duration: 0.2)) { animatingID = nil }
                return
            }
            todo.toggleDone()
            LTData.save(context)
            // 循环待办的完成态只在 App 内生效，不回写（见 EventKitSync 说明）；
            // 关掉自动同步时不打扰系统侧
            if todo.repeatRule == nil, EventKitSync.shared.autoSync {
                Task { await EventKitSync.shared.pushTodo(todo) }
            }
            withAnimation(.easeOut(duration: 0.2)) { animatingID = nil }
        }
    }

    private func delete(at offsets: IndexSet, in list: [TodoItem]) {
        for i in offsets {
            // 先清系统同步映射，再删本地对象：否则系统提醒里那条变永久孤儿
            if let uuid = list[i].id?.uuidString { EventKitSync.shared.unmapTodo(uuid) }
            context.delete(list[i])
        }
        LTData.save(context)
    }
}

// MARK: - 待办行

struct TodoRow: View {
    @Environment(\.managedObjectContext) private var context
    /// @ObservedObject：isDone 等属性原地修改时行要立即重渲染
    /// （@FetchRequest 只在增删时通知，普通 let 传入会导致时间线卡里点了没反应）
    @ObservedObject var todo: TodoItem
    /// 在时间线当日待办卡里，行尾不再显示「今天/日期」角标
    var showsDue: Bool = true
    /// 刚被勾选：播放完成动画（圆点弹一下 + 背景闪一下）
    var animating: Bool = false
    /// 时间线日卡用：未来/历史日的完成态按「当天那一轮」算，不能沿用今天本轮的状态
    var doneOverride: Bool? = nil
    /// 行尾 ⓘ 按钮的回调（非 nil 时显示）：点它进编辑器，比右滑/长按好发现
    var onEdit: (() -> Void)? = nil
    /// 圆圈点击回调（非 nil 时只有圆圈切换完成态；行本身不再整行点勾）
    var onToggle: (() -> Void)? = nil
    /// 「撤销本轮完成」回调：只在传入时给行挂长按菜单项（原因为「将来」区循环行圆圈不可点，
    /// 误勾后需要撤回本轮，审查 P2-4）。菜单里同时带「编辑」（onEdit 非 nil 时），
    /// 因为行内 contextMenu 会盖住调用方外层那个，二者不叠加。
    var onUndo: (() -> Void)? = nil

    private var dueText: (String, Color)? {
        // displayDue：撤销了「循环最后一轮」时退回被撤掉的那一轮，其余与 effectiveDue 相同
        guard let due = todo.displayDue else { return nil }
        let today = LTData.startOfDay(Date())
        let day = LTData.startOfDay(due)
        // 带具体时间的截止，角标里一并显示时刻（如「今天 14:30」）
        let hasTime = due != day
        let time = hasTime ? " \(Fmt.clock(due))" : ""
        if day < today {
            return (Fmt.dayTitle(day) + time, .red)
        } else if day == today {
            return ("今天" + time, .orange)
        }
        return (Fmt.dayTitle(day) + time, .secondary)
    }

    /// 截止日里的具体时刻（如 14:30）：时间线当日卡里（不显示日期角标时）单独显示
    private var timeBadge: String? {
        // 撤销了最后一轮：没有「下一次」可显示，日卡里也不再画时刻
        //（否则会把上一轮的钟点当成今天的时刻画出来）
        guard !todo.isSkipAfterEnd else { return nil }
        guard let due = todo.displayDue, due != LTData.startOfDay(due) else { return nil }
        return Fmt.clock(due)
    }

    /// 行显示用的完成态：日卡传入 doneOverride（未来/历史日按当天算）则用它；
    /// 否则一次性看 isDone，循环看本轮是否勾过——循环待办的 isDone 是「本轮已撤销」
    /// 标记而不是完成态（见 skippedThisRound），直接读会把撤销的那一轮画成勾上。
    private var doneNow: Bool {
        doneOverride ?? (todo.repeatRule != nil ? todo.doneThisRound : todo.isDone)
    }

    /// 完成圆圈（含勾选动画叠加层）：只画视觉，命中区由调用方决定
    private func completionCircle(done: Bool) -> some View {
        ZStack {
            CompletionCircle(done: done, size: 21)
            if animating {
                CompletionCircle(done: true, size: 21)
                    .scaleEffect(1.35)
                    .opacity(0)
            }
        }
        .scaleEffect(animating ? 1.18 : 1)
    }

    var body: some View {
        let done = doneNow || animating
        row(done: done)
    }

    /// 行内容 + 可选的「撤销本轮完成」长按菜单：只有调用方传入 onUndo 时才挂 contextMenu
    ///（不传时保持旧行为，菜单仍由调用方外层挂，两个 contextMenu 不叠加）。
    /// 菜单里补「编辑」一项，因为行内 contextMenu 会盖住外层那个，否则这两行会丢编辑入口。
    @ViewBuilder
    private func row(done: Bool) -> some View {
        let content = HStack(spacing: 10) {
            if let onToggle {
                // 命中区放大到 38×38 但圆圈视觉不变；不传 onToggle 时（时间线日卡）保持整行点勾
                completionCircle(done: done)
                    .frame(width: 38, height: 38)
                    .contentShape(Circle())
                    .onTapGesture { onToggle() }
            } else {
                completionCircle(done: done)
            }
            Text(todo.title)
                .strikethrough(done, color: .secondary)
                .foregroundStyle(done ? .secondary : .primary)
            Spacer()
            HStack(spacing: 6) {
                // 时间线当日卡里：不显示日期角标，但带具体时间的显示时刻
                if !showsDue, let t = timeBadge {
                    Text(t)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if let r = todo.repeatText {
                    Label(r, systemImage: "repeat")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.tint)
                }
                // 循环待办撤销本轮时 isDone = true 只是「跳过这一轮」的标记，不是完成：
                // 仍要显示下一次的日期/时刻（需求 4）；一次性待办保持「已完成就不显示日期」。
                if let (text, color) = dueText, showsDue,
                   (!todo.isDone || todo.repeatRule != nil) {
                    Text(text)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(color)
                }
            }
            // ⓘ 编辑按钮：Button 自带手势优先于行上的 onTapGesture，不会误触发勾选
            if let onEdit {
                Button(action: onEdit) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("编辑")
            }
        }
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(animating ? Color.accentColor.opacity(0.12) : Color.clear)
        )
        .contentShape(Rectangle())
        if let onUndo {
            content.contextMenu {
                Button(action: onUndo) {
                    Label("撤销本轮完成", systemImage: "arrow.uturn.backward")
                }
                if let onEdit {
                    Button(action: onEdit) { Label("编辑", systemImage: "pencil") }
                }
            }
        } else {
            content
        }
    }
}

// MARK: - 待办删除（仅时间线编辑入口启用）

// >>> TodoDeleteActions
/// 待办删除确认文案：循环待办必须明示删除整条循环，不只是本轮。
enum TodoDeleteCopy {
    static func title(isRepeating: Bool) -> String {
        isRepeating ? "删除整条循环待办？" : "删除后无法恢复，确认删除？"
    }

    static func message(isRepeating: Bool) -> String? {
        isRepeating ? "将删除整条循环及之后所有轮次，不只是本轮，且无法恢复。" : nil
    }
}

/// 统一删除顺序：先清 EventKit 映射（顺手记墓碑），再删 Core Data 对象，最后保存。
/// unmap/remove/save 可注入，独立测试据此验证先后顺序；生产路径由调用方传真实实现。
enum TodoDeleteAction {
    @discardableResult
    static func run(
        _ todo: TodoItem,
        in context: NSManagedObjectContext,
        unmap: (String) -> Void,
        remove: (TodoItem, NSManagedObjectContext) -> Void = { item, ctx in ctx.delete(item) },
        save: (NSManagedObjectContext) -> Void = { ctx in LTData.save(ctx) }
    ) -> Bool {
        guard !todo.isDeleted, todo.managedObjectContext != nil else { return false }
        if let uuid = todo.id?.uuidString { unmap(uuid) }
        remove(todo, context)
        save(context)
        return true
    }
}
// <<< TodoDeleteActions

// MARK: - 新建 / 编辑待办

struct TodoEditor: View {
    /// nil = 新建；非 nil = 编辑这条待办（回填后保存时原地更新）
    let todo: TodoItem?
    /// 仅时间线日卡入口传 true：显示「删除待办」；待办页/日页黄色块编辑保持无删除入口
    let allowsDelete: Bool
    @Environment(\.managedObjectContext) private var context
    @Environment(\.dismiss) private var dismiss

    @State private var title: String
    @State private var hasDate = false
    @State private var dueDate = Date()
    /// 是否指定具体时间（小时:分钟）；只选日期时存当天 0 点
    @State private var hasTime = false
    @State private var dueTime = Date()
    @State private var hasRepeat = false
    @State private var repeatEvery = 1
    @State private var repeatUnit = "day"   // hour / day / week
    /// 循环结束日：关闭 = 永不结束（存 nil）
    @State private var hasRepeatEnd = false
    @State private var repeatEndDate = Calendar.current.date(byAdding: .month, value: 1, to: Date()) ?? Date()
    @FocusState private var titleFocused: Bool
    /// 保存进行中标志：第一次点「保存」立刻置 true 并禁用按钮，
    /// 异步收键盘窗口内的重复点击直接丢弃，保证同一个编辑器会话最多只创建/更新一条待办
    @State private var saving = false
    /// 删除确认弹窗（仅 allowsDelete 时可用）
    @State private var confirmDelete = false

    private let repeatUnits = [("hour", "小时"), ("day", "天"), ("week", "周"), ("month", "月"), ("year", "年")]

    /// 编辑模式：把已有待办的字段拆回编辑器的开关态。
    /// dueDate：新建时的默认截止日（时间线日卡右上角 + 用它落在当前选中日）；编辑已有待办时忽略。
    /// defaultHasTime：新建且指定了 dueDate 时是否一进来就点亮「指定时间」（时间线日卡 + 传 true，
    /// 用户打开就能改时刻）；待办页「新待办」保持默认 false，只预选日期。
    init(todo: TodoItem? = nil, dueDate: Date? = nil, defaultHasTime: Bool = false, allowsDelete: Bool = false) {
        self.todo = todo
        self.allowsDelete = allowsDelete
        _title = State(initialValue: todo?.title ?? "")
        if let due = todo?.dueDate {
            _hasDate = State(initialValue: true)
            _dueDate = State(initialValue: due)
            _dueTime = State(initialValue: due)
            _hasTime = State(initialValue: due != LTData.startOfDay(due))
        } else if let dueDate {
            // 新建且指定默认日期：预选「指定日期」；defaultHasTime 时同时打开「指定时间」，
            // 时刻用下面合成的「所选日 + 当前时/分」，打开即可见、可改
            _hasDate = State(initialValue: true)
            _dueDate = State(initialValue: dueDate)
            _hasTime = State(initialValue: defaultHasTime)
            // 时刻分量取「当前时刻」，避免用户后来打开「指定时间」时看到退化的 00:00；
            // 与 composedDue 的合成口径一致（当天 0 点 + dueTime 的时/分）
            let day = LTData.startOfDay(dueDate)
            let nowHM = Calendar.current.dateComponents([.hour, .minute], from: Date())
            _dueTime = State(initialValue: Calendar.current.date(
                bySettingHour: nowHM.hour ?? 0,
                minute: nowHM.minute ?? 0,
                second: 0,
                of: day
            ) ?? day)
        }
        if let rule = todo?.repeatRule {
            let parts = rule.split(separator: ":", maxSplits: 1)
            _hasRepeat = State(initialValue: true)
            _repeatUnit = State(initialValue: parts.first.map(String.init) ?? "day")
            _repeatEvery = State(initialValue: max(1, parts.count > 1 ? (Int(parts[1]) ?? 1) : 1))
        }
        if let end = todo?.repeatEndDate {
            _hasRepeatEnd = State(initialValue: true)
            _repeatEndDate = State(initialValue: end)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("待办内容") {
                    TextField("要做什么…", text: $title)
                        .focused($titleFocused)
                }
                Section("截止日期（可选）") {
                    Toggle("指定日期", isOn: $hasDate)
                    if hasDate {
                        DatePicker("日期", selection: $dueDate, displayedComponents: .date)
                        // 具体时间（可选）：不开就只按日期算
                        Toggle("指定时间", isOn: $hasTime)
                        if hasTime {
                            DatePicker("时间", selection: $dueTime, displayedComponents: .hourAndMinute)
                        }
                    }
                }
                Section {
                    Toggle("循环提醒", isOn: $hasRepeat)
                    if hasRepeat {
                        HStack(spacing: 8) {
                            Text("每")
                            // 数字步进框：减 / 数值 / 加
                            HStack(spacing: 0) {
                                Button {
                                    repeatEvery = max(1, repeatEvery - 1)
                                } label: {
                                    Image(systemName: "minus")
                                        .font(.caption.weight(.bold))
                                        .frame(width: 30, height: 30)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                TextField("1", value: $repeatEvery, format: .number)
                                    .keyboardType(.numberPad)
                                    .frame(width: 34)
                                    .multilineTextAlignment(.center)
                                Button {
                                    repeatEvery = min(99, repeatEvery + 1)
                                } label: {
                                    Image(systemName: "plus")
                                        .font(.caption.weight(.bold))
                                        .frame(width: 30, height: 30)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
                            )
                            // 胶囊分段：小时 / 天 / 周
                            Picker("单位", selection: $repeatUnit) {
                                ForEach(repeatUnits, id: \.0) { u in
                                    Text(u.1).tag(u.0)
                                }
                            }
                            .pickerStyle(.segmented)
                            .frame(maxWidth: .infinity)
                            Text("提醒")
                                .foregroundStyle(.secondary)
                        }
                        // 循环结束日：关掉 = 永不结束；开着则到该日之后不再提醒
                        Toggle("结束日期", isOn: $hasRepeatEnd)
                        if hasRepeatEnd {
                            DatePicker("结束于", selection: $repeatEndDate, displayedComponents: .date)
                            // 循环总次数（只读）：按周期从锚点推到结束日
                            HStack {
                                Text("循环次数")
                                Spacer()
                                Text("共 \(repeatCount) 次")
                                    .font(.body.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("循环")
                } footer: {
                    if hasRepeat {
                        Text("开启后，每隔指定时间重复提醒。")
                    }
                }
                if allowsDelete, let existing = todo {
                    Section {
                        Button(role: .destructive) {
                            confirmDelete = true
                        } label: {
                            Label(existing.repeatRule != nil ? "删除整条循环待办" : "删除待办", systemImage: "trash")
                                .foregroundStyle(.red)
                        }
                        .tint(.red)
                        .confirmationDialog(
                            TodoDeleteCopy.title(isRepeating: existing.repeatRule != nil),
                            isPresented: $confirmDelete,
                            titleVisibility: .visible
                        ) {
                            Button("删除", role: .destructive) { deleteTodo() }
                            Button("取消", role: .cancel) {}
                        } message: {
                            if let message = TodoDeleteCopy.message(isRepeating: existing.repeatRule != nil) {
                                Text(message)
                            }
                        }
                    } footer: {
                        if existing.repeatRule != nil {
                            Text("会删除整条循环及之后所有轮次，不只是本轮。")
                        } else {
                            Text("删除后无法恢复。")
                        }
                    }
                }
            }
            .navigationTitle(todo == nil ? "新待办" : "编辑待办")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") { save() }
                        .fontWeight(.semibold)
                        // 空文本或保存进行中都不允许再触发
                        .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || saving)
                }
            }
            // 新建时自动聚焦标题；编辑时不要一进来就弹键盘
            .onAppear { if todo == nil { titleFocused = true } }
        }
    }

    /// 截止日的合成结果：没开日期 → nil；只选日期 → 当天 0 点；开了具体时间 → 日期 + 小时分钟
    private var composedDue: Date? {
        guard hasDate else { return nil }
        let d = LTData.startOfDay(dueDate)
        guard hasTime else { return d }
        let dc = Calendar.current.dateComponents([.hour, .minute], from: dueTime)
        return Calendar.current.date(bySettingHour: dc.hour ?? 0, minute: dc.minute ?? 0, second: 0, of: d) ?? d
    }

    /// 循环单位对应的日历分量
    private var repeatComponent: Calendar.Component? {
        switch repeatUnit {
        case "hour": return .hour
        case "day": return .day
        case "week": return .weekOfYear
        case "month": return .month
        case "year": return .year
        default: return nil
        }
    }

    /// 循环总次数（只读）：锚点 = 上次完成 → 截止日 → 创建时间，新建时用表单合成的截止日；
    /// 从锚点按周期逐次推算，统计不晚于结束日的轮次（首轮算 1 次），上限 9999 防死循环
    private var repeatCount: Int {
        guard hasRepeat, hasRepeatEnd, let component = repeatComponent else { return 0 }
        let anchor: Date
        if let todo {
            anchor = todo.lastDoneDate ?? todo.dueDate ?? todo.createdAt ?? Date()
        } else {
            anchor = composedDue ?? Date()
        }
        let endDay = LTData.startOfDay(repeatEndDate)
        guard LTData.startOfDay(anchor) <= endDay else { return 0 }
        let step = max(1, repeatEvery)
        var count = 0
        var cursor = anchor
        while count < 9999, LTData.startOfDay(cursor) <= endDay {
            count += 1
            guard let next = Calendar.current.date(byAdding: component, value: step, to: cursor),
                  next > cursor else { break }
            cursor = next
        }
        return count
    }

    /// 删除当前待办：只有时间线入口会显示该按钮；统一 helper 保证先 unmap 再删 Core Data
    private func deleteTodo() {
        guard let todo else { dismiss(); return }
        let deleted = TodoDeleteAction.run(todo, in: context, unmap: { uuid in
            EventKitSync.shared.unmapTodo(uuid)
        })
        if deleted { Haptics.success() }
        dismiss()
    }

    private func save() {
        // 连点守卫：点击立即置位并在按钮上禁用，异步收键盘窗口内的第二次点击一律丢弃，
        // 保证同一编辑器会话只创建/更新一条待办（否则连点会双插）
        guard !saving else { return }
        saving = true
        // 中文输入法：先收起焦点提交组合文字再读值
        titleFocused = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                saving = false   // 兜底解锁：正常路径按钮已按空文本禁用，走不到这里
                return
            }
            let n = max(1, repeatEvery)
            let rule = hasRepeat ? "\(repeatUnit):\(n)" : nil
            // 循环结束日：只在「循环开启 + 结束日期开关打开」时写入（只选日期 → 当天 0 点）；
            // 其余情况一律 nil，表示永不结束
            let end = (hasRepeat && hasRepeatEnd) ? LTData.startOfDay(repeatEndDate) : nil

            if let todo, !todo.isDeleted, todo.managedObjectContext != nil {
                // 编辑：原地更新，不碰 id / 创建时间（统计按它们归属）
                let wasRepeating = todo.repeatRule != nil
                todo.title = text
                todo.dueDate = composedDue
                todo.repeatRule = rule
                todo.repeatEndDate = end
                if hasRepeat {
                    if !wasRepeating {
                        // 一次性 → 循环：完成态清零，首轮从新截止日算
                        todo.isDone = false
                        todo.lastDoneDate = nil
                    }
                    // 循环 → 循环：保留上次完成时刻作锚点，下一轮按新周期从那里推
                } else if wasRepeating {
                    // 循环 → 一次性：循环待办 isDone 恒 false，转成未完成的一次性待办
                    todo.isDone = false
                    todo.lastDoneDate = nil
                }
                LTData.save(context)
                // 一次性待办改动即时回写系统提醒（循环待办不回写、关同步不打扰）
                if todo.repeatRule == nil, EventKitSync.shared.autoSync {
                    Task { await EventKitSync.shared.pushTodo(todo) }
                }
                Haptics.success()
                dismiss()
                return
            }

            let todo = TodoItem(context: context)
            todo.id = UUID()
            todo.title = text
            todo.isDone = false
            todo.createdAt = Date()
            todo.dueDate = composedDue
            todo.repeatRule = rule
            todo.lastDoneDate = nil
            todo.repeatEndDate = end
            LTData.save(context)
            Haptics.success()
            dismiss()
        }
    }
}
