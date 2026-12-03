import SwiftUI

struct TodoScreen: View {
    @Environment(\.managedObjectContext) private var context
    @FetchRequest(sortDescriptors: [
        NSSortDescriptor(key: "isDone", ascending: true),
        NSSortDescriptor(key: "createdAt", ascending: false),
    ])
    private var todos: FetchedResults<TodoItem>

    @State private var editorPresented = false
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
            return due <= now                              // 今天/逾期才出现，未来日期不挤列表
        }
    }

    /// 已完成区：一次性待办看 isDone，循环待办看「本轮是否勾过」——
    /// 循环待办的 isDone 恒为 false，只看 isDone 的话勾完就从列表里彻底消失，像数据丢了
    private var done: [TodoItem] {
        todos.filter { $0.isDone || $0.doneThisRound }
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
                        TodoRow(todo: todo, animating: animatingID == todo.id)
                            .onTapGesture { toggle(todo) }
                    }
                    .onDelete { indexSet in
                        delete(at: indexSet, in: active)
                    }
                } header: {
                    Text("待办 · \(active.count)")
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
                                TodoRow(todo: todo)
                                    // 已完成的行也能点：一次性待办撤销完成、循环待办撤销本轮
                                    .onTapGesture { toggle(todo) }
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
            .onReceive(clock) { _ in now = Date() }
            .sheet(isPresented: $editorPresented) {
                TodoEditor()
            }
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

    private var dueText: (String, Color)? {
        guard let due = todo.effectiveDue else { return nil }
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
        guard let due = todo.effectiveDue, due != LTData.startOfDay(due) else { return nil }
        return Fmt.clock(due)
    }

    /// 行显示用的完成态：一次性看 isDone，循环看本轮是否勾过
    private var doneNow: Bool { todo.isDone || todo.doneThisRound }

    var body: some View {
        let done = doneNow || animating
        HStack(spacing: 10) {
            ZStack {
                CompletionCircle(done: done, size: 21)
                if animating {
                    CompletionCircle(done: true, size: 21)
                        .scaleEffect(1.35)
                        .opacity(0)
                }
            }
            .scaleEffect(animating ? 1.18 : 1)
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
                if let (text, color) = dueText, !todo.isDone, showsDue {
                    Text(text)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(color)
                }
            }
        }
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(animating ? Color.accentColor.opacity(0.12) : Color.clear)
        )
        .contentShape(Rectangle())
    }
}

// MARK: - 新建待办

struct TodoEditor: View {
    @Environment(\.managedObjectContext) private var context
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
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

    private let repeatUnits = [("hour", "小时"), ("day", "天"), ("week", "周"), ("month", "月"), ("year", "年")]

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
                        }
                    }
                } header: {
                    Text("循环")
                } footer: {
                    if hasRepeat {
                        Text("开启后，每隔指定时间重复提醒。")
                    }
                }
            }
            .navigationTitle("新待办")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") { save() }
                        .fontWeight(.semibold)
                        .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { titleFocused = true }
        }
    }

    private func save() {
        // 中文输入法：先收起焦点提交组合文字再读值
        titleFocused = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            let todo = TodoItem(context: context)
            todo.id = UUID()
            todo.title = text
            todo.isDone = false
            todo.createdAt = Date()
            // 截止日：只选日期 → 当天 0 点；开了具体时间 → 日期 + 小时分钟合成
            if hasDate {
                let d = LTData.startOfDay(dueDate)
                if hasTime {
                    let cal = Calendar.current
                    let dc = cal.dateComponents([.hour, .minute], from: dueTime)
                    todo.dueDate = cal.date(bySettingHour: dc.hour ?? 0,
                                            minute: dc.minute ?? 0,
                                            second: 0, of: d) ?? d
                } else {
                    todo.dueDate = d
                }
            } else {
                todo.dueDate = nil
            }
            let n = max(1, repeatEvery)
            todo.repeatRule = hasRepeat ? "\(repeatUnit):\(n)" : nil
            todo.lastDoneDate = nil
            // 循环结束日：只在「循环开启 + 结束日期开关打开」时写入（只选日期 → 当天 0 点）；
            // 其余情况一律 nil，表示永不结束
            todo.repeatEndDate = (hasRepeat && hasRepeatEnd) ? LTData.startOfDay(repeatEndDate) : nil
            LTData.save(context)
            Haptics.success()
            dismiss()
        }
    }
}
