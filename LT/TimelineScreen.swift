import SwiftUI

struct TimelineScreen: View {
    @Environment(\.managedObjectContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "start", ascending: false)], animation: .default)
    private var allEvents: FetchedResults<TimeEvent>
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "order", ascending: true)])
    private var categories: FetchedResults<TimeCategory>
    @FetchRequest(sortDescriptors: [
        NSSortDescriptor(key: "isDone", ascending: true),
        NSSortDescriptor(key: "createdAt", ascending: true),
    ])
    private var allTodos: FetchedResults<TodoItem>
    /// 计划要点：时间线要显示当天「日计划要点」（来自「计划」页的日页），
    /// predicate 不能按 @State day 绑定，所以取全量、在视图里按天过滤（一天几条，量很小）
    @FetchRequest(sortDescriptors: [
        NSSortDescriptor(key: "hour", ascending: true),
        NSSortDescriptor(key: "text", ascending: true),
    ])
    private var allPlans: FetchedResults<PlanItem>

    @State private var day = LTData.startOfDay(Date())
    /// 周视图：当前展示的周（周一 0 点）；横向分页滑动 / 箭头切换
    @State private var weekStart = LTData.monday(of: Date())
    /// 上一次已知的「今天」：用来判断跨天（App 挂后台过夜后回前台，day 还停在昨天）
    @State private var lastKnownToday = LTData.startOfDay(Date())
    @State private var editorTarget: EditorTarget?
    /// 加号弹出的「选分类开始计时」面板
    @State private var showStartPicker = false
    /// 时间线排序：true=正序（0点→24点），false=倒序（24点→0点）
    @State private var ascending = true
    /// 结束计时后强制重算 body：@FetchRequest 不会因属性原地修改（end: nil → Date）刷新视图
    @State private var runningTick = 0
    /// regular（iPad 侧栏）走双栏；compact（iPhone）保持单列
    @Environment(\.horizontalSizeClass) private var hSize

    private var dayEvents: [TimeEvent] {
        // 与当天有交集的记录（含跨零点事件的后半段），按开始时间排序（方向由 ascending 控制）
        let dayStart = day
        let dayEnd = LTData.addDays(dayStart, 1)
        let list = allEvents
            .filter { e in
                guard let s = e.start else { return false }
                let end = e.end ?? s
                return s < dayEnd && (e.end == nil || end >= dayStart)
            }
            .sorted { ($0.start ?? .distantPast) < ($1.start ?? .distantPast) }
        return ascending ? list : list.reversed()
    }

    private var running: TimeEvent? {
        allEvents.first { $0.end == nil }
    }

    /// 当日待办：当天截止的待办（含循环待办今天该做的，勾过的也显示算进度）；
    /// 按有效截止时刻正序：一次性看 dueDate，循环看本轮 nextDueDate（原 dueDate 日期是旧的，
    /// 直接拿它排序会把旧日期+17:00 排到今天+16:00 前面，与徽标显示对不上）
    private var dayTodos: [TodoItem] {
        let list = allTodos.filter { t in
            if t.repeatRule == nil {
                guard let due = t.dueDate else { return false }
                return LTData.isSameDay(due, day)
            }
            // 循环待办：只在「今天」显示（历史日不回溯）
            guard isToday else { return false }
            if t.doneThisRound { return true }
            // 已越过循环结束日：不再出现在当日待办（本轮已勾过的由上一行保留完成态）
            if t.isRepeatEnded { return false }
            guard let next = t.nextDueDate else { return false }
            return next <= LTData.addDays(day, 1)
        }
        return list.sorted { a, b in
            let ea = effectiveDue(a), eb = effectiveDue(b)
            // 带具体时刻的在前（按时刻正序）；无时刻的按创建先后排后
            if ea.0 != eb.0 { return ea.0 }
            if ea.0 { return ea.1 < eb.1 }
            return (a.createdAt ?? .distantPast) < (b.createdAt ?? .distantPast)
        }
    }

    /// 有效截止（是否带时刻, 时刻）：一次性看 dueDate；循环看本轮 nextDueDate
    private func effectiveDue(_ t: TodoItem) -> (Bool, Date) {
        if let due = t.effectiveDue {
            return (due != LTData.startOfDay(due), due)
        }
        return (false, t.createdAt ?? .distantPast)
    }

    private var isToday: Bool { LTData.isSameDay(day, Date()) }

    // MARK: - 周视图辅助

    /// 本周的周一（翻页上限：不能前进到含未来的周）
    private var currentWeekStart: Date { LTData.monday(of: Date()) }

    /// 是否正展示本周
    private var isThisWeek: Bool { weekStart == currentWeekStart }

    /// 是否可以点「下一周」：现在允许查看未来周，箭头常亮
    private var canGoNextWeek: Bool { true }

    /// 切换上/下周；选中日跟随到新周的同一格（未来周也可以看，不再限制在本周内）
    private func shiftWeek(_ n: Int) {
        let target = LTData.addDays(weekStart, 7 * n)
        // 星期偏移必须按日历算（`/ 86400` 在夏令时切换周会差一天）
        let offset = max(0, min(6, LTData.iso.dateComponents([.day], from: weekStart, to: day).day ?? 0))
        weekStart = target
        day = LTData.addDays(target, offset)
        Haptics.selection()
    }

    /// 回到本周今天
    private func backToToday() {
        weekStart = currentWeekStart
        day = LTData.startOfDay(Date())
        lastKnownToday = day
        Haptics.selection()
    }

    /// 跨天校正：App 一直挂后台过夜，回前台时 day 还停在昨天 —— 页面会变成「当日待办」、
    /// 「开始」按钮消失，用户以为 App 坏了。午夜 `NSCalendarDayChanged` 与回前台各校正一次。
    /// 只在原来就停在「今天」时跟着走到新今天；用户正在看历史/未来日就不动他。
    private func syncTodayIfNeeded() {
        let now = LTData.startOfDay(Date())
        guard !LTData.isSameDay(now, lastKnownToday) else { return }
        let wasOnToday = LTData.isSameDay(day, lastKnownToday)
        lastKnownToday = now
        guard wasOnToday else { return }
        day = now
        weekStart = LTData.monday(of: now)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    weekBar
                    if let r = running {
                        RunningCard(event: r, onStop: stopAndPick)
                    }
                    dayPlanCard
                    dayTodoCard
                    if hSize == .regular {
                        wideColumns
                    } else {
                        compactContent
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .floatingTabCompensation(140, regular: 24)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            // 跨天校正：回前台 / 系统发午夜通知各校正一次（挂后台过夜后「今天」要跟着走）
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { syncTodayIfNeeded() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
                syncTodayIfNeeded()
            }
            .navigationTitle("时间线")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    AIEntryButton()
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        editorTarget = EditorTarget(
                            event: nil,
                            prefillStart: nil,
                            prefillEnd: nil,
                            prefillNote: ""
                        )
                    } label: {
                        Image(systemName: "plus.circle.fill")
                    }
                }
            }
            .sheet(item: $editorTarget) { target in
                EventEditor(target: target)
            }
            .sheet(isPresented: $showStartPicker) {
                StartCategoryPicker { c in
                    start(c)
                    showStartPicker = false
                }
                .presentationDetents([.medium, .large])
            }
        }
    }

    // MARK: - 当天「日计划要点」（来自「计划」页的日页）

    /// 选中这天在「计划」页写的日计划要点：排了小时的按时刻在前，未排时段（hour = -1）的排后面
    private var dayPlans: [PlanItem] {
        allPlans
            .filter { p in
                guard let d = p.date else { return false }
                return LTData.isSameDay(d, day)
            }
            .sorted { a, b in
                let aScheduled = a.hour >= 0
                let bScheduled = b.hour >= 0
                if aScheduled != bScheduled { return aScheduled }
                return a.hour < b.hour
            }
    }

    /// 计划要点卡：在时间线上直接看、直接勾，不用再切到「计划」页
    @ViewBuilder
    private var dayPlanCard: some View {
        let points = dayPlans
        if !points.isEmpty {
            let done = points.filter { $0.isDone }.count
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(isToday ? "今日计划" : "当日计划")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(done)/\(points.count)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                ForEach(points.prefix(6)) { p in
                    // 只读展示：长按菜单保留「标记完成」，不出现「安排时间」（时间线没有排时段面板）
                    PlanPointRow(item: p, showsHour: p.hour >= 0, allowsSchedule: false, onSchedule: {})
                }
                if points.count > 6 {
                    Text("还有 \(points.count - 6) 条，去「计划」页查看")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            )
        }
    }

    // MARK: - 当日待办卡

    /// 当天截止的待办 + 完成进度（点行切换完成状态）
    @ViewBuilder
    private var dayTodoCard: some View {
        let todos = dayTodos
        if !todos.isEmpty {
            let done = todos.filter { $0.isDone || $0.doneThisRound }.count
            let visible = Array(todos.prefix(8))
            let remaining = todos.count - visible.count
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(isToday ? "今日待办" : "当日待办")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(done)/\(todos.count)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                ForEach(visible) { todo in
                    TodoRow(todo: todo, showsDue: false)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(.spring(response: 0.32, dampingFraction: 0.55)) {
                                todo.toggleDone()
                                LTData.save(context)
                            }
                            Haptics.success()
                        }
                }
                if remaining > 0 {
                    Text("还有 \(remaining) 条，去「待办」页处理")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            )
        }
    }

    // MARK: - iPad 双栏 / iPhone 单列

    /// iPad（regular）：周条与「正在记录」卡已横贯页顶，这里排下方双栏。
    /// 左栏 38% = 开始/结束入口 + 24h 色块条；右栏 62% = 记录流水（含未记录段与补录）
    private var wideColumns: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 14) {
                startControl
                blockBar
            }
            .containerRelativeFrame(.horizontal) { width, _ in width * 0.38 }

            flowList
                .readableContent(maxWidth: 640)
        }
    }

    /// iPhone（compact）：单列
    @ViewBuilder
    private var compactContent: some View {
        startControl
        blockBar
        flowList
    }

    // MARK: - 周视图条（一整周：周一→周日）

    /// 顶部周条：左右箭头 / 横滑切周，7 个日格（周几 + 日期 + 当天色块概览），点格选日
    private var weekBar: some View {
        VStack(spacing: 10) {
            // 行 1：上周箭头 + 周区间标题（+回今天） + 排序菜单 + 下周箭头
            HStack(spacing: 10) {
                Button {
                    shiftWeek(-1)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(Color(uiColor: .secondarySystemGroupedBackground)))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .accessibilityLabel("上一周")

                Spacer()

                VStack(spacing: 1) {
                    Text(weekTitle)
                        .font(.headline)
                    if isThisWeek {
                        Text("本周")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                HStack(spacing: 8) {
                    if !isThisWeek {
                        Button {
                            backToToday()
                        } label: {
                            Text("回本周")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                                .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                    }
                    // 正序 / 倒序切换
                    Menu {
                        Button {
                            ascending = true
                        } label: {
                            Label("正序（0点 → 24点）", systemImage: ascending ? "checkmark" : "arrow.up.arrow.down")
                        }
                        Button {
                            ascending = false
                        } label: {
                            Label("倒序（24点 → 0点）", systemImage: !ascending ? "checkmark" : "arrow.up.arrow.down")
                        }
                    } label: {
                        Image(systemName: ascending ? "arrow.up.arrow.down" : "arrow.down.arrow.up")
                            .font(.caption.weight(.semibold))
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(Color.accentColor.opacity(0.14)))
                            .foregroundStyle(Color.accentColor)
                    }
                    Button {
                        shiftWeek(1)
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 34, height: 34)
                            .background(Circle().fill(Color(uiColor: .secondarySystemGroupedBackground)))
                    }
                    .buttonStyle(.plain)
                    .disabled(!canGoNextWeek)
                    .foregroundStyle(canGoNextWeek ? .primary : .tertiary)
                    .accessibilityLabel("下一周")
                }
            }

            // 行 2：一周一页的水平分页条（iOS 17 原生 paging）。
            // 用系统滚动做跟手 + 松手吸附，替代原来「三层并排 + 手算 offset」的写法：
            // 那种写法拖过一周宽会露白、松手同时归零 offset 和换周会闪跳、速度阈值还会一甩翻 2–3 周。
            WeekStrip(
                currentWeekStart: currentWeekStart,
                weekStart: weekStart,
                selectedDay: day,
                onPickDay: { d in
                    guard !LTData.isSameDay(d, day) else { return }
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        day = LTData.startOfDay(d)
                        // 点到相邻周的格子时同步把所在周拉到中央
                        if d < weekStart || d >= LTData.addDays(weekStart, 7) {
                            weekStart = LTData.monday(of: d)
                        }
                    }
                    Haptics.selection()
                },
                onChangeWeek: { index in
                    let target = LTData.addDays(currentWeekStart, 7 * index)
                    // 保持选中日期的星期偏移（翻周时选中「周三」就还在周三；按日历算，避免夏令时差一天）
                    let offset = max(0, min(6, LTData.iso.dateComponents([.day], from: weekStart, to: day).day ?? 0))
                    weekStart = target
                    day = LTData.addDays(target, offset)
                    Haptics.selection()
                }
            )
            .frame(height: 66)
        }
        .padding(.horizontal, 2)
    }

    /// 周区间标题：「11月24日 – 11月30日」
    private var weekTitle: String {
        let s = Fmt.dayTitle(weekStart)
        let e = Fmt.dayTitle(LTData.addDays(weekStart, 6))
        return "\(s) – \(e)"
    }

    // MARK: - 开始 / 结束

    /// 计时入口：只在「今天」显示（历史日不能开始计时），点开按分类层级选事项；
    /// 有记录时页顶的 RunningCard 负责显示「结束」。
    @ViewBuilder
    private var startControl: some View {
        if isToday, running == nil {
            Button {
                showStartPicker = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "play.fill")
                        .font(.footnote)
                    Text("开始")
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 14)
                        .fill(Color.accentColor.opacity(0.14))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(Color.accentColor.opacity(0.32), lineWidth: 1)
                )
                .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("开始计时")
        }
    }

    private func start(_ c: TimeCategory) {
        if let r = running {
            r.end = max(Date(), r.start ?? Date())
        }
        let e = TimeEvent(context: context)
        e.id = UUID()
        e.start = Date()
        e.note = ""
        e.category = c
        LTData.save(context)
        Haptics.light()
        // 开始计时后跳回本周今天，时间线立即显示新记录
        weekStart = currentWeekStart
        day = LTData.startOfDay(Date())
    }

    /// 结束当前记录，随即弹出分类层级，选下一个要做的事（关掉面板就只是结束）。
    /// 切换场景按真实时刻结算（不强制 60 秒最短），否则新记录的开始会与上一条结尾重叠
    private func stopAndPick() {
        if let r = running {
            r.end = max(Date(), r.start ?? Date())
            LTData.save(context)
            runningTick &+= 1 // 触发 body 重算，RunningCard 立即消失
            Haptics.success()
        }
        showStartPicker = true
    }

    // MARK: - 时间块条

    private var blockBar: some View {
        // 跨零点事件按当天边界裁剪，色块不会画出 24h 条外
        let dayEnd = LTData.addDays(day, 1)
        let items = dayEvents.map { e in
            let s = max(e.start ?? Date(), day)
            let enRaw = e.end ?? (isToday ? Date() : dayEnd)
            let en = min(enRaw, dayEnd)
            return BlockItem(
                start: s,
                end: max(s, en),
                color: e.tint
            )
        }
        return VStack(spacing: 6) {
            DayBlockBar(dayStart: day, items: items, now: isToday ? Date() : nil)
            HStack {
                Text("0 点")
                Spacer()
                Text("12 点")
                Spacer()
                Text("24 点")
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
    }

    // MARK: - 流水列表

    private var flowList: some View {
        let entries = flowEntries
        if entries.isEmpty {
            return AnyView(
                VStack(spacing: 10) {
                    Image(systemName: "hourglass")
                        .font(.largeTitle)
                        .foregroundStyle(.tertiary)
                    Text("这一天还没有记录")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    // 未来日没有「开始」按钮，提示改成补录/排计划，避免指到不存在的按钮
                    Text(isToday ? "点上面的「开始」记录，或点右上角 + 补录"
                                 : day > LTData.startOfDay(Date()) ? "未来的一天：点右上角 + 补录，或在「计划」页排安排"
                                 : "点右上角 + 补录这一天的记录")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 48)
                .background(
                    RoundedRectangle(cornerRadius: 16)
                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                )
            )
        }
        return AnyView(
            VStack(spacing: 8) {
                ForEach(entries) { entry in
                    switch entry {
                    case .event(let e):
                        EventRow(event: e)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                editorTarget = EditorTarget(
                                    event: e,
                                    prefillStart: nil,
                                    prefillEnd: nil,
                                    prefillNote: ""
                                )
                            }
                    case .gap(let start, let end, let open):
                        GapRow(start: start, end: end, isOpenTail: open) {
                            editorTarget = EditorTarget(
                                event: nil,
                                prefillStart: start,
                                prefillEnd: end,
                                prefillNote: ""
                            )
                        }
                    }
                }
            }
        )
    }

    private var flowEntries: [FlowEntry] {
        var entries: [FlowEntry] = []
        var prevEnd: Date?
        for e in dayEvents {
            let s = e.start ?? Date()
            let en = e.end ?? Date()
            if let p = prevEnd, s > p {
                entries.append(.gap(start: p, end: s, open: false))
            }
            entries.append(.event(e))
            prevEnd = en
        }
        // 尾部空档：只在查看今天时提示「未记录中」（open = true，时长随时间走）
        if isToday, let p = prevEnd, Date().timeIntervalSince(p) > 60 {
            entries.append(.gap(start: p, end: Date(), open: true))
        }
        return entries
    }
}

// MARK: - 流水条目

enum FlowEntry: Identifiable {
    case event(TimeEvent)
    /// open = 走到此刻的尾部空档（时长要随时间自己走）
    case gap(start: Date, end: Date, open: Bool)

    var id: String {
        switch self {
        case .event(let e): return "e-\(e.id?.uuidString ?? e.objectID.uriRepresentation().absoluteString)"
        case .gap(let s, _, _): return "g-\(s.timeIntervalSince1970)"
        }
    }
}

struct EventRow: View {
    // @ObservedObject：note 等属性原地修改时立即重渲染（@FetchRequest 只在增删时刷新）
    @ObservedObject var event: TimeEvent

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            // 时间列：固定宽度，只显示开始时间，结束时间放第二行小字
            VStack(alignment: .leading, spacing: 1) {
                Text(Fmt.clock(event.start ?? Date()))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                if let end = event.end {
                    Text(Fmt.clock(end))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                } else {
                    Text("至今")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(event.tint)
                }
            }
            .frame(width: 62, alignment: .leading)

            // 分类列 + 时长列 + 备注
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    CategoryDot(color: event.tint, size: 9)
                    Text(event.category?.name ?? "未分类")
                        .font(.body)
                    Spacer(minLength: 8)
                    Text(Fmt.duration(event.duration))
                        .font(.subheadline.monospacedDigit())
                        .frame(minWidth: 60, alignment: .trailing)
                        .foregroundStyle(event.end == nil ? event.tint : .secondary)
                }
                if !event.note.isEmpty {
                    Text(event.note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(event.end == nil ? event.tint.opacity(0.5) : .clear, lineWidth: 1)
        )
    }
}

struct GapRow: View {
    let start: Date
    let end: Date
    /// 是否是「走到此刻」的尾部空档：是的话时长要随时间自己走，
    /// 原来用固定 end（生成视图那一刻）算，页面不动时这段时长永远不增长。
    var isOpenTail: Bool = false
    let onFill: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "hourglass")
                .font(.caption)
                .foregroundStyle(.tertiary)
            Group {
                if isOpenTail {
                    TimelineView(.periodic(from: .now, by: 30)) { ctx in
                        Text("未记录 · \(Fmt.duration(ctx.date.timeIntervalSince(start)))")
                    }
                } else {
                    Text("未记录 · \(Fmt.duration(end.timeIntervalSince(start)))")
                }
            }
            .font(.subheadline)
            .foregroundStyle(.tertiary)
            Spacer()
            Button("补录", action: onFill)
                .font(.caption.weight(.medium))
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(uiColor: .secondarySystemGroupedBackground).opacity(0.55))
        )
    }
}

// MARK: - 正在记录卡片

struct RunningCard: View {
    let event: TimeEvent
    let onStop: () -> Void

    private var tint: Color { event.tint }

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(tint)
                .frame(width: 12, height: 12)
                .overlay(
                    Circle()
                        .strokeBorder(tint.opacity(0.3), lineWidth: 5)
                        .padding(-5)
                        .opacity(0.6)
                )
            VStack(alignment: .leading, spacing: 2) {
                Text(event.category?.name ?? "未分类")
                    .font(.headline)
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text("正在记录 \(Fmt.duration(Date().timeIntervalSince(event.start ?? Date())))")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button(action: onStop) {
                Text("结束")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .tint(tint)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(tint.opacity(0.1))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(tint.opacity(0.35), lineWidth: 1)
        )
    }
}

/// 时间线「开始 / 结束」弹出的分类选择面板：按分类层级逐级选择，点选即开始计时
fileprivate struct StartCategoryPicker: View {
    @Environment(\.dismiss) private var dismiss
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "order", ascending: true)])
    private var categories: FetchedResults<TimeCategory>
    /// 点分类开始计时后由父视图关闭面板
    let onStart: (TimeCategory) -> Void

    /// 参与选择的分类（排除归档）
    private var active: [TimeCategory] {
        categories.filter { !$0.isArchived }
    }
    /// 顶级分类（按 order 排序，与分类管理顺序一致）
    private var tops: [TimeCategory] {
        active.filter { !$0.isSubcategory }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(tops, id: \.objectID) { top in
                        topRow(top)
                    }
                } header: {
                    Text("选择要记录的事项")
                } footer: {
                    Text("有子分类的可以点进去选更具体的一项。")
                        .font(.footnote)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("开始计时")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    /// 顶级分类行：有子分类 → 进入二级选择；无子分类 → 直接开始
    @ViewBuilder
    private func topRow(_ top: TimeCategory) -> some View {
        let children = top.sortedChildren.filter { !$0.isArchived }
        if children.isEmpty {
            Button {
                onStart(top)
            } label: {
                rowLabel(top, sub: nil, trailing: Image(systemName: "play.circle"))
            }
            .buttonStyle(.plain)
        } else {
            NavigationLink {
                childList(parent: top)
            } label: {
                rowLabel(top, sub: "\(children.count) 个子分类", trailing: nil)
            }
        }
    }

    /// 二级：父分类下子分类列表，顶部可「直接用父分类」开始
    private func childList(parent: TimeCategory) -> some View {
        let children = parent.sortedChildren.filter { !$0.isArchived }
        return List {
            Section {
                Button {
                    onStart(parent)
                } label: {
                    rowLabel(parent, sub: "不细分，记在这个分类上",
                             trailing: Image(systemName: "play.circle"))
                }
                .buttonStyle(.plain)
            }
            Section {
                ForEach(children, id: \.objectID) { child in
                    Button {
                        onStart(child)
                    } label: {
                        rowLabel(child, sub: nil, trailing: Image(systemName: "play.circle"))
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text(parent.name)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(parent.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    /// 统一的行样式：分类色圆图标 + 名称 + 次要说明 + 尾部标记
    /// 末尾的 `frame(maxWidth:) + contentShape` 是必须的：Button + .buttonStyle(.plain) 时
    /// 命中区域只等于「实际绘制的文字/图标」，中间 Spacer 和行尾空白都点不动（用户报过「只能点图标」）。
    private func rowLabel(_ c: TimeCategory, sub: String?,
                          trailing: Image?) -> some View {
        HStack(spacing: 12) {
            Image(systemName: c.icon)
                .font(.subheadline)
                .frame(width: 30, height: 30)
                .background(Circle().fill(c.tint.opacity(0.16)))
                .foregroundStyle(c.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(c.name)
                    .font(.body)
                    .foregroundStyle(.primary)
                if let sub {
                    Text(sub)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let trailing {
                trailing
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// 周条主体：一周一页的水平分页滚动（iOS 17 原生 `.scrollTargetBehavior(.paging)`）。
/// 跟手与松手吸附都交给系统滚动，避免自己算 offset 的三个老问题：
/// 拖过一周宽会露白、松手时「偏移归零 + 换周」叠加闪跳、速度阈值一甩翻 2–3 周。
private struct WeekStrip: View {
    /// 本周周一（页面索引 0 的锚点）
    let currentWeekStart: Date
    /// 当前展示周的周一
    let weekStart: Date
    /// 当前选中的日期（高亮日格）
    let selectedDay: Date
    let onPickDay: (Date) -> Void
    /// 滚到某一周时回调（相对本周的周偏移：0 = 本周，-1 = 上周）
    let onChangeWeek: (Int) -> Void

    /// 当前页索引（相对本周的周偏移），由 `.scrollPosition` 双向绑定
    @State private var scrollIndex: Int?
    /// 可回看 2 年、可前看 2 年（未来周也允许浏览，只是没有记录）
    private let earliestIndex = -104
    private let latestIndex = 104

    /// 当前周相对本周的偏移
    private var currentIndex: Int {
        let weeks = LTData.iso.dateComponents([.weekOfYear], from: currentWeekStart, to: weekStart).weekOfYear ?? 0
        return min(latestIndex, max(earliestIndex, weeks))
    }

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(earliestIndex...latestIndex, id: \.self) { index in
                    weekRow(LTData.addDays(currentWeekStart, 7 * index))
                        .containerRelativeFrame(.horizontal)
                        .id(index)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollIndicators(.hidden)
        .scrollPosition(id: $scrollIndex, anchor: .center)
        .onAppear { scrollIndex = currentIndex }
        // 手指滚到某一页 → 通知上层换周
        .onChange(of: scrollIndex) { _, new in
            guard let new, new != currentIndex else { return }
            onChangeWeek(new)
        }
        // 外部改周（箭头按钮 / 回本周 / 点相邻周的日格）：把分页跟过去
        .onChange(of: currentIndex) { _, new in
            guard scrollIndex != new else { return }
            withAnimation(.snappy(duration: 0.3)) { scrollIndex = new }
        }
    }

    /// 一周的 7 个日格（等宽均分，宽度由 containerRelativeFrame 给）
    private func weekRow(_ start: Date) -> some View {
        HStack(spacing: 6) {
            ForEach(0..<7, id: \.self) { i in
                cell(LTData.addDays(start, i))
            }
        }
    }

    /// 单个日格（与主视图同款式，只保留周几 + 日期 + 今天小点；不放色块条）
    private func cell(_ d: Date) -> some View {
        let selected = LTData.isSameDay(d, selectedDay)
        let isToday = LTData.isSameDay(d, Date())
        return VStack(spacing: 4) {
            Text(Fmt.weekdayShort[(LTData.iso.component(.weekday, from: d) + 5) % 7])
                .font(.caption2)
                .foregroundStyle(isToday ? Color.accentColor : .secondary)
            Text(String(LTData.iso.component(.day, from: d)))
                .font(.subheadline.weight(selected ? .bold : .regular).monospacedDigit())
                .foregroundStyle(isToday ? Color.accentColor : .primary)
            Circle()
                .fill(isToday ? Color.accentColor : .clear)
                .frame(width: 4, height: 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(selected ? Color.accentColor.opacity(0.14) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(selected ? Color.accentColor.opacity(0.5) : .clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture { onPickDay(d) }
    }
}
