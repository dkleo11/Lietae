import CoreData
import SwiftUI

// >>> TimelineTodoDayFilter
/// 时间线某一日待办卡的筛选与分页（纯数据逻辑，不依赖 SwiftUI，方便独立单测）。
/// 归属先按「当前显示日」决定：一次性看 dueDate；循环今天看本轮/结束态，历史/未来按周期序列。
/// 是否完成也按「显示日那一轮」算（TodoItem.isDone(on:)）：
///   - 一次性：isDone；
///   - 循环：今天看 doneThisRound，其它日期看 lastDoneDate 是否落在显示日；
/// 不能拿全局 isDone 一刀切——循环的 isDone 还兼作「本轮已撤销」标记，
/// 且今天这一轮完成不应该把明天/下一轮的循环待办一起藏掉。
enum TimelineTodoDayFilter {
    /// 当前显示日的全部待办（含已完成，供卡头 done/total 进度计数），按有效截止时刻排序。
    static func dayTodos(_ allTodos: [TodoItem], on d: Date) -> [TodoItem] {
        let today = LTData.isSameDay(d, Date())
        let past = !today && d < LTData.startOfDay(Date())
        let dayEnd = LTData.addDays(d, 1)
        let list = allTodos.filter { t in
            if t.repeatRule == nil {
                guard let due = t.dueDate else { return false }
                return LTData.isSameDay(due, d)
            }
            if today {
                // 今天：本轮已勾的仍归入当天（卡头进度用，展示前由 pending 排掉）；
                // 已越过循环结束日的不再出现
                if t.doneThisRound { return true }
                // 例外：撤销了最后一轮（isSkipAfterEnd）——没有下一轮可画，但这一轮仍没补勾；
                // 不保留就会从三区、今日卡一起消失且再也勾不回来（审查 P1-3）
                if t.isRepeatEnded { return t.isSkipAfterEnd }
                guard let next = t.nextDueDate else { return false }
                return next <= dayEnd
            }
            if past {
                // 历史日：只显示当天勾过的那一轮（只存最近一次完成时刻，更早的无法回溯）
                return t.isDone(on: d)
            }
            // 未来日：按周期序列推算，哪天有一轮就画在哪天（12.4 起每 3 天 → 12.7 也出现）
            return t.repeatOccurrence(on: d) != nil
        }
        return list.sorted { a, b in
            let ea = effectiveDue(a, day: d), eb = effectiveDue(b, day: d)
            // 带具体时刻的在前（按时刻正序）；无时刻的按创建先后排后
            if ea.0 != eb.0 { return ea.0 }
            if ea.0 { return ea.1 < eb.1 }
            return (a.createdAt ?? .distantPast) < (b.createdAt ?? .distantPast)
        }
    }

    /// 待办卡实际展示的待办：排除已完成（按显示日与循环发生次判断）。
    /// 已完成不占 8 条展示上限，也不计入「还有 N 条」。
    static func pending(_ dayTodos: [TodoItem], on d: Date) -> [TodoItem] {
        dayTodos.filter { !$0.isDone(on: d) }
    }

    /// 待办卡 8 条展示上限与「还有 N 条」计数（传入的已是未完成列表）。
    static func page(_ pending: [TodoItem], limit: Int = 8) -> (visible: [TodoItem], remaining: Int) {
        let visible = Array(pending.prefix(limit))
        return (visible, pending.count - visible.count)
    }

    /// 有效截止（是否带时刻, 时刻）：一次性看 dueDate；循环看当天那一轮，没有则看本轮 nextDueDate
    static func effectiveDue(_ t: TodoItem, day: Date) -> (Bool, Date) {
        if t.repeatRule != nil {
            // 撤销了最后一轮：没有「下一轮」可画；今日卡只保留这条待补勾，不显示时刻
            if t.isSkipAfterEnd, LTData.isSameDay(day, Date()) {
                return (false, t.createdAt ?? .distantPast)
            }
            // 本轮被撤销过：今天卡里该画的是「下一轮」的时刻，
            // 不能退回 repeatOccurrence 算出的、刚被撤销的那一轮（会显示成过去时间）
            if t.skippedThisRound, LTData.isSameDay(day, Date()), let next = t.nextDueDate {
                return (next != LTData.startOfDay(next), next)
            }
            let due = t.repeatOccurrence(on: day) ?? t.effectiveDue
            if let due {
                return (due != LTData.startOfDay(due), due)
            }
            return (false, t.createdAt ?? .distantPast)
        }
        if let due = t.effectiveDue {
            return (due != LTData.startOfDay(due), due)
        }
        return (false, t.createdAt ?? .distantPast)
    }
}
// <<< TimelineTodoDayFilter

struct TimelineScreen: View {
    @Environment(\.managedObjectContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @FetchRequest(
        sortDescriptors: [NSSortDescriptor(key: "start", ascending: false)],
        predicate: NSPredicate(format: "end == nil"),
        animation: .default
    )
    private var runningEvents: FetchedResults<TimeEvent>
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
    /// 日分页锚点：初始「今天」，页索引 = 相对锚点的天偏移（±728 天，与周条 ±104 周对齐）
    private let anchorDay = LTData.startOfDay(Date())
    /// 当前日页索引（相对锚点的天偏移），由 .scrollPosition 双向绑定
    @State private var dayScrollIndex: Int?
    /// 周视图：当前展示的周（周一 0 点）；横向分页滑动 / 箭头切换
    @State private var weekStart = LTData.monday(of: Date())
    /// 上一次已知的「今天」：用来判断跨天（App 挂后台过夜后回前台，day 还停在昨天）
    @State private var lastKnownToday = LTData.startOfDay(Date())
    @State private var editorTarget: EditorTarget?
    /// 长按日卡里的待办 → 编辑（非 nil 时弹待办编辑器）
    @State private var editingTodo: TodoItem?
    /// 计划卡右上角「+」：非 nil 时弹「新增计划」小面板（值里带目标日期与初始排序值）
    @State private var addingPlanDay: DayAddTarget?
    /// 待办卡右上角「+」：非 nil 时弹现成的 TodoEditor（默认截止日 = 目标日期）
    @State private var addingTodoDay: DayAddTarget?
    /// 今日计划卡的「调整顺序」：未排时段条目的手动排序面板（与计划页共用 PlanOrderSheet）
    @State private var showOrderSheet = false
    @State private var orderItems: [PlanItem] = []
    /// 加号弹出的「选分类开始计时」面板
    @State private var showStartPicker = false
    /// 刚结束上一条记录的时刻：紧接着选下一项时，新记录从这一刻开始，
    /// 消除「点结束」到「选下一项」之间几秒钟的未记录空档
    @State private var pendingChainStart: Date?
    /// 计划卡/待办卡的完成计数刷新令牌。行内勾选走 @ObservedObject 只重绘本行，
    /// 而「已勾/总数」是在本视图（卡头）算的；不引用这个值，卡头计数会一直停在旧值，
    /// 要等别的状态变化（或重启）才重数。行内回调、待办卡点击各把它 +1。
    @State private var cardCountTick = 0
    /// 时间线排序：true=正序（0点→24点），false=倒序（24点→0点）。
    /// 用 @AppStorage 持久化（键 lt.timelineAscending，默认 true = 正序）：
    /// 原来只放在 @State 里，切到倒序后杀掉 App 再进就变回正序。
    /// 所有读它的地方（dayEvents 的排序、flowEntries 的未记录空档方向）都读同一个属性，
    /// 切换菜单（正序/倒序）的文案与勾选标记不用改。
    @AppStorage("lt.timelineAscending") private var ascending = true
    /// 结束计时后强制重算 body：@FetchRequest 不会因属性原地修改（end: nil → Date）刷新视图
    @State private var runningTick = 0
    /// 时间敏感内容（当日待办的到期态、当前时间指示）每 30 秒重算一次；
    /// 原来只在有其它状态变化时才重绘，页面放着不动「到点该出现的待办」不会自己冒出来
    @State private var nowTick = Date()
    private let clock = Timer.publish(every: 30, on: .main, in: .common).autoconnect()
    /// regular（iPad 侧栏）走双栏；compact（iPhone）保持单列
    @Environment(\.horizontalSizeClass) private var hSize

    private func dayEvents(_ events: [TimeEvent]) -> [TimeEvent] {
        // events 已由 TimelineDayEventQuery 按开始时间升序从 Core Data 取出。
        return ascending ? events : Array(events.reversed())
    }

    private var running: TimeEvent? {
        runningEvents.first
    }

    private func isToday(_ d: Date) -> Bool { LTData.isSameDay(d, Date()) }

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

    /// 当前选中日相对锚点的天偏移（分页索引），夹取到 ±728 天
    private var dayOffset: Int {
        let n = LTData.iso.dateComponents([.day], from: anchorDay, to: day).day ?? 0
        return min(728, max(-728, n))
    }

    /// 分页滚到某一页 → 提交换日；跨周时同步周条（选中框由 selectedDay 驱动自动跟随）
    private func commitDay(at offset: Int) {
        let target = LTData.addDays(anchorDay, offset)
        guard !LTData.isSameDay(target, day) else { return }
        day = target
        if target < weekStart || target >= LTData.addDays(weekStart, 7) {
            weekStart = LTData.monday(of: target)
        }
        Haptics.selection()
    }

    /// 日分页器：周条以下整块区域左右分页，一页一天。
    /// 与计划页周视图同款 iOS 17 原生 paging——跟手、松手吸附、拖动中相邻日内容随手可见，
    /// 动画是系统滚动原生行为，随时可被打断。纵向滚动由每页自己的 ScrollView 负责。
    private var dayPager: some View {
        // 在 body 直接求值的这一层读一次刷新令牌，建立本视图的依赖：
        // 各日页内容由 LazyHStack 的子视图懒构建（dayPlanCard/dayTodoCard 在那里才求值），
        // 卡头计数又是在本视图的 @State 上算的——令牌 +1 时本视图 body 必须重新求值才会重数。
        let _ = cardCountTick
        return ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(-728...728, id: \.self) { offset in
                    dayPage(LTData.addDays(anchorDay, offset))
                        .containerRelativeFrame(.horizontal)
                        .id(offset)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollIndicators(.hidden)
        .scrollPosition(id: $dayScrollIndex, anchor: .center)
        .onAppear { dayScrollIndex = dayOffset }
        // 手指滚到某一页 → 换日（日期、周条选中框、跨周联动一起走）
        .onChange(of: dayScrollIndex) { _, new in
            guard let new else { return }
            commitDay(at: new)
        }
        // 外部换日（点周条日期 / 翻周箭头 / 回本周 / 跨天校正 / 开始计时归位）：分页跟过去
        .onChange(of: dayOffset) { _, new in
            guard dayScrollIndex != new else { return }
            withAnimation(.snappy(duration: 0.3)) { dayScrollIndex = new }
        }
    }

    /// 一页 = 一天的完整内容（正在记录卡 / 计划要点 / 当日待办 / 开始入口 / 色块条 / 流水）
    private func dayPage(_ d: Date) -> some View {
        TimelineDayEventQuery(day: d) { events in
            ScrollView {
                VStack(spacing: 14) {
                    if let r = running {
                        RunningCard(event: r, onStop: stopAndPick)
                    }
                    dayPlanCard(d)
                    dayTodoCard(d)
                    if hSize == .regular {
                        wideColumns(d, events: events)
                    } else {
                        compactContent(d, events: events)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .floatingTabCompensation(140, regular: 24)
            }
        }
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
            VStack(spacing: 0) {
                weekBar
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 8)
                dayPager
            }
            .background(Color(uiColor: .systemGroupedBackground))
            // 跨天校正：回前台 / 系统发午夜通知各校正一次（挂后台过夜后「今天」要跟着走）
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { syncTodayIfNeeded() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
                syncTodayIfNeeded()
            }
            .onReceive(clock) { _ in nowTick = Date() }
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
            .sheet(isPresented: $showStartPicker, onDismiss: {
                // 关面板不选 = 这段空档真实存在，保持未记录
                pendingChainStart = nil
            }) {
                StartCategoryPicker { c in
                    start(c)
                    showStartPicker = false
                }
                .presentationDetents([.medium, .large])
            }
            .sheet(item: $editingTodo) { todo in
                // 时间线入口开启删除：先走既有 EventKit unmap 再删 Core Data；循环待办确认明示删整条循环
                TodoEditor(todo: todo, allowsDelete: true)
            }
            // 计划卡 / 待办卡右上角的「+」：在当前选中日上新增一条（与顶部工具栏的补录 + 互不相干）
            .sheet(item: $addingPlanDay) { target in
                PlanQuickAddSheet(day: target.day, sortOrder: target.planSortOrder)
            }
            .sheet(item: $addingTodoDay) { target in
                // 时间线日卡 + 打开即默认指定时间（值 = 所选日 + 当前时分），只选日期的可关掉
                TodoEditor(dueDate: target.day, defaultHasTime: true)
            }
            // 今日计划卡「调整顺序」：复用计划页同一面板，拖完即写 sortOrder，两处顺序同步
            .sheet(isPresented: $showOrderSheet) {
                PlanOrderSheet(items: orderItems)
            }
        }
    }

    // MARK: - 当天「日计划要点」（来自「计划」页的日页）

    /// 选中这天在「计划」页写的日计划要点：排了时段的按时刻在前，未排时段的排后面
    private func dayPlans(_ d: Date) -> [PlanItem] {
        allPlans
            .filter { p in
                guard let pd = p.date else { return false }
                return LTData.isSameDay(pd, d)
            }
            .sorted { a, b in
                let aScheduled = a.isScheduled
                let bScheduled = b.isScheduled
                if aScheduled != bScheduled { return aScheduled }
                if a.startMinuteResolved != b.startMinuteResolved {
                    return a.startMinuteResolved < b.startMinuteResolved
                }
                // 未排时段的条目按手动排序值，同值再按文字兜底
                if !aScheduled, a.sortOrder != b.sortOrder { return a.sortOrder < b.sortOrder }
                return a.text < b.text
            }
    }

    /// 计划要点卡：在时间线上直接看、直接勾，不用再切到「计划」页。
    /// 空日期也保留标题行（右上角 + 是新增入口；整卡隐藏会让空日期完全没有添加入口）。
    private func dayPlanCard(_ d: Date) -> some View {
        let points = dayPlans(d)
        // 引用刷新令牌：勾选/取消发生在 PlanPointRow 内部，它只重绘自己；
        // 这里重数前先读一次 Tick 建立依赖，回调 +1 后卡头计数立即刷新
        let _ = cardCountTick
        let done = points.filter { $0.isDone }.count
        // 未排时段 ≥2 条才给排序入口：一条没有可调的顺序，已排时段的先后由时间轴决定。
        // dayPlans 已按 sortOrder→text 排好，这里过滤后顺序不变，与计划页看到的一致。
        let unscheduled = points.filter { !$0.isScheduled }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(isToday(d) ? "今日计划" : "当日计划")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if unscheduled.count >= 2 {
                    Button {
                        orderItems = unscheduled
                        showOrderSheet = true
                    } label: {
                        Text("调整顺序")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                            .foregroundStyle(Color.accentColor)
                            .fixedSize()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("调整未排时段的顺序")
                }
                // 计数只在有数据时显示；空日期的 0/0 由下方空态提示表达
                if !points.isEmpty {
                    Text("\(done)/\(points.count)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                // 新增计划要点：44pt 命中区，样式与标题行同系（secondary/footnote）
                Button {
                    addingPlanDay = DayAddTarget(
                        day: LTData.startOfDay(d),
                        // 追加到当天末尾：与计划页/计划块编辑器同一口径（最大值 +1，含 Int32 饱和加法）
                        planSortOrder: PlanItem.sortOrderAtEnd(of: unscheduled)
                    )
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("新增计划")
            }
            if points.isEmpty {
                Text("暂无计划，点 + 添加")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(points.prefix(6)) { p in
                    // 只读展示：长按菜单保留「标记完成」，不出现「安排时间」（时间线没有排时段面板）
                    PlanPointRow(
                        item: p,
                        showsHour: p.isScheduled,
                        allowsSchedule: false,
                        allowsInfoEdit: true,
                        // 勾选/取消后 +1：本卡卡头的 done/总数在父视图算，行内重绘不会让它失效
                        onDoneChange: { cardCountTick &+= 1 },
                        onSchedule: {}
                    )
                }
                if points.count > 6 {
                    Text("还有 \(points.count - 6) 条，可在「计划」页查看")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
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

    // MARK: - 当日待办卡

    /// 当天截止的待办 + 完成进度（点行切换完成状态；非今天的日卡只读，长按可编辑）。
    /// 空日期也保留标题行：右上角 + 用于在当前选中日新增一条待办。
    private func dayTodoCard(_ d: Date) -> some View {
        let all = TimelineTodoDayFilter.dayTodos(Array(allTodos), on: d)
        let todos = TimelineTodoDayFilter.pending(all, on: d)
        let today = isToday(d)
        // 同计划卡：点击勾选发生在 TodoRow/本视图手势里，先读一次 Tick 建立依赖重数
        let _ = cardCountTick
        let done = all.filter { $0.isDone(on: d) }.count
        let page = TimelineTodoDayFilter.page(todos)
        let visible = page.visible
        let remaining = page.remaining
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(today ? "今日待办" : "当日待办")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                // 计数只在有数据时显示；空日期的 0/0 由下方空态提示表达
                if !all.isEmpty {
                    Text("\(done)/\(all.count)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                // 新增待办：44pt 命中区；默认截止日 = 当前选中日，保存后立刻出现在这张卡里
                Button {
                    addingTodoDay = DayAddTarget(day: LTData.startOfDay(d))
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("新增待办")
            }
            if todos.isEmpty {
                Text(all.isEmpty ? "暂无待办，点 + 添加" : "已全部完成")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(visible) { todo in
                    // showsDue: false —— 卡头已写明「今日/当日」，行尾不再重复日期；
                    // 指定了时刻的待办由 TodoRow 的 timeBadge 单独显示「14:30」，保存后立即可见
                    TodoRow(todo: todo, showsDue: false, doneOverride: today ? nil : todo.isDone(on: d), onEdit: { editingTodo = todo })
                        .contentShape(Rectangle())
                        .onTapGesture {
                            // 点行勾选只对今天有意义：未来/历史日卡上勾的是「今天这一轮」，不算
                            guard today else { return }
                            withAnimation(.spring(response: 0.32, dampingFraction: 0.55)) {
                                todo.toggleDone()
                                LTData.save(context)
                            }
                            cardCountTick &+= 1   // 本卡卡头 done/总数由本视图算，勾选后立即重数
                            Haptics.success()
                            // 与待办页一致：一次性待办勾选即时回写系统提醒（循环待办不回写、关同步不打扰）
                            if todo.repeatRule == nil, EventKitSync.shared.autoSync {
                                Task { await EventKitSync.shared.pushTodo(todo) }
                            }
                        }
                        .contextMenu {
                            Button { editingTodo = todo } label: { Label("编辑", systemImage: "pencil") }
                        }
                }
                if remaining > 0 {
                    Text("还有 \(remaining) 条，可在「待办」页处理")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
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

    // MARK: - iPad 双栏 / iPhone 单列

    /// iPad（regular）：周条与「正在记录」卡已横贯页顶，这里排下方双栏。
    /// 左栏 38% = 开始/结束入口 + 24h 色块条；右栏 62% = 记录流水（含未记录段与补录）
    private func wideColumns(_ d: Date, events: [TimeEvent]) -> some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 14) {
                startControl(d)
                blockBar(d, events: events)
            }
            .containerRelativeFrame(.horizontal) { width, _ in width * 0.38 }

            flowList(d, events: events)
                .readableContent(maxWidth: 640)
        }
    }

    /// iPhone（compact）：单列
    @ViewBuilder
    private func compactContent(_ d: Date, events: [TimeEvent]) -> some View {
        startControl(d)
        blockBar(d, events: events)
        flowList(d, events: events)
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
                        // SF Symbols 从未提供 `arrow.down.arrow.up`；正/倒序统一用合法的排序图标，
                        // 状态由 Menu 内的勾选表达，避免逐帧「no such symbol」fault。
                        Image(systemName: "arrow.up.arrow.down")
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
    private func startControl(_ d: Date) -> some View {
        if isToday(d), running == nil {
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
        let now = Date()
        // 链式开始：从上一条的结束时刻接续（10 分钟内选下一项才算接续，
        // 更久视为用户中途离开，空档保留为未记录）
        let chainStart: Date
        if let pending = pendingChainStart, now.timeIntervalSince(pending) <= 600 {
            chainStart = pending
        } else {
            chainStart = now
        }
        pendingChainStart = nil
        let e = TimeEvent(context: context)
        e.id = UUID()
        e.start = chainStart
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
            // 记下这次结束的真实时刻：紧接着选中的下一项从这一刻开始（见 start(_:)）
            pendingChainStart = r.end
            LTData.save(context)
            runningTick &+= 1 // 触发 body 重算，RunningCard 立即消失
            Haptics.success()
        }
        showStartPicker = true
    }

    // MARK: - 时间块条

    private func blockBar(_ d: Date, events: [TimeEvent]) -> some View {
        // 今天：色块条要随时间走——计时中的色块宽度、以及「此刻」指示线，
        // 原来只在生成视图那一刻算一次，会停在开始计时的位置不动。
        Group {
            if isToday(d) {
                TimelineView(.periodic(from: .now, by: 2)) { ctx in
                    blockBarContent(d, now: ctx.date, events: events)
                }
            } else {
                blockBarContent(d, now: nil, events: events)
            }
        }
    }

    private func blockBarContent(_ d: Date, now: Date?, events: [TimeEvent]) -> some View {
        // 跨零点事件按当天边界裁剪，色块不会画出 24h 条外
        let dayEnd = LTData.addDays(d, 1)
        let items = dayEvents(events).map { e in
            let s = max(e.start ?? Date(), d)
            let enRaw = e.end ?? (now ?? dayEnd)
            let en = min(enRaw, dayEnd)
            return BlockItem(
                start: s,
                end: max(s, en),
                color: e.tint
            )
        }
        return VStack(spacing: 6) {
            DayBlockBar(dayStart: d, items: items, now: now)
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

    private func flowList(_ d: Date, events: [TimeEvent]) -> some View {
        let entries = flowEntries(d, events: events)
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
                    Text(isToday(d) ? "点「开始」记录，或点右上角 + 补录"
                                 : d > LTData.startOfDay(Date()) ? "未来的日期：可点右上角 + 补录，或在「计划」页安排"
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

    /// 流水列表：把一天里所有「没有记录的时间」也按位置排进流水——
    /// 首段（0 点 → 首条记录）、记录之间的空档、尾段（末条记录 → 24 点 / 今天走到此刻），
    /// 一律展示为「未记录」并可直接补录。
    /// 注意：dayEvents 的方向由 ascending 决定，旧写法直接沿它遍历判空档，
    /// 倒序时空档判断全部失效（整段未记录消失）；这里先还原升序构建、最后统一反转。
    private func flowEntries(_ d: Date, events: [TimeEvent]) -> [FlowEntry] {
        // 未来日：时间还没到，不铺「未记录」段，只列已有记录
        if d > LTData.startOfDay(Date()) {
            return dayEvents(events).map { .event($0) }
        }

        // 查询结果本身升序；构造空档时统一使用升序，最终再按用户偏好反转。
        let ordered = events
        let dayEnd = LTData.addDays(d, 1)

        var entries: [FlowEntry] = []
        // 从当天 0 点开始排：首条记录之前的时间也算未记录
        var cursor = d
        for e in ordered {
            let s = e.start ?? d
            let en = e.end ?? Date()
            if s > cursor {
                entries.append(.gap(start: cursor, end: s, open: false))
            }
            entries.append(.event(e))
            cursor = max(cursor, en)
        }
        // 尾部空档：今天补到此刻（时长随时间自己走）；历史日补到 24 点
        let tailEnd = isToday(d) ? Date() : dayEnd
        if tailEnd.timeIntervalSince(cursor) > 60 {
            entries.append(.gap(start: cursor, end: tailEnd, open: isToday(d)))
        }
        return ascending ? entries : Array(entries.reversed())
    }
}

// MARK: - 日卡「+」新增

/// 日卡加号的目标：Date 本身不满足 Identifiable，包一层供 `.sheet(item:)` 使用
private struct DayAddTarget: Identifiable {
    let id = UUID()
    /// 新增条目所属的日期（当天 0 点）
    let day: Date
    /// 新增计划要点时的初始 sortOrder（当天未排时段条目的最大值 + 1，没有则为 0）
    var planSortOrder: Int32 = 0
}

/// 时间线日页「今日计划 / 当日计划」卡右上角 + 弹出的新增面板：
/// 自包含的小 sheet（标题 + 一行文本 + 取消/保存），保存即写入当前选中日的一条计划要点。
private struct PlanQuickAddSheet: View {
    @Environment(\.managedObjectContext) private var context
    @Environment(\.dismiss) private var dismiss
    /// 要新增到哪一天（已在父视图归一到 0 点）
    let day: Date
    /// 预计算好的初始排序值：追加到当天未排时段条目的末尾
    let sortOrder: Int32

    @State private var text = ""
    @FocusState private var focused: Bool
    /// 保存进行中标志：第一次点「保存」立刻置 true，异步窗口内的重复点击直接丢弃，
    /// 保证同一个 sheet 会话最多只插入一条计划
    @State private var saving = false

    private var trimmed: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("要做什么…", text: $text)
                        .focused($focused)
                } footer: {
                    Text("保存后出现在这一天的时间线计划卡里，可在「计划」页安排具体时段。")
                }
            }
            .navigationTitle("新增计划")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") { save() }
                        .fontWeight(.semibold)
                        // 空文本或保存进行中都不允许再触发
                        .disabled(trimmed.isEmpty || saving)
                }
            }
            // 新建即聚焦：少点一次
            .onAppear { focused = true }
        }
        // 单行输入不需要全屏；medium 半屏即可（键盘弹出时系统会整体上移）
        .presentationDetents([.medium])
    }

    private func save() {
        // 连点守卫：点击立即置位并在按钮上禁用，之后的重复调用一律忽略
        guard !saving else { return }
        saving = true
        // 中文输入法：先收起焦点提交组合文字，再读值（与 TodoEditor 同款处理）
        focused = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty else {
                // 兜底：文本为空则解锁，让用户补字后再点（正常路径按钮已禁用，走不到这里）
                saving = false
                return
            }
            let p = PlanItem(context: context)
            p.date = LTData.startOfDay(day)
            p.text = s
            p.isDone = false
            // 未排时段口径：hour / startMinute / endMinute 全为 -1（与计划页新增一致）
            p.hour = -1
            p.startMinute = -1
            p.endMinute = -1
            p.sortOrder = sortOrder
            LTData.save(context)
            Haptics.success()
            // 关闭 sheet，本会话不再接受保存；视图销毁后 saving 随之释放
            dismiss()
        }
    }
}

/// 每个懒加载日期页只从 Core Data 读取与该日有交集的记录。
/// 避免时间线首页在 SwiftUI 每次布局时反复遍历整个历史记录库。
private struct TimelineDayEventQuery<Content: View>: View {
    @FetchRequest private var events: FetchedResults<TimeEvent>
    private let content: ([TimeEvent]) -> Content

    init(day: Date, @ViewBuilder content: @escaping ([TimeEvent]) -> Content) {
        let dayEnd = LTData.addDays(day, 1)
        let request = NSFetchRequest<TimeEvent>(entityName: "TimeEvent")
        request.sortDescriptors = [NSSortDescriptor(key: "start", ascending: true)]
        // 同一条件沿用原有 dayEvents 语义：跨日记录保留；进行中的记录也保留。
        request.predicate = NSPredicate(
            format: "start < %@ AND (end == nil OR end >= %@)",
            dayEnd as NSDate,
            day as NSDate
        )
        _events = FetchRequest(fetchRequest: request, animation: .default)
        self.content = content
    }

    var body: some View {
        content(Array(events))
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
                    // 计时中的记录：时长必须像顶部 RunningCard 一样每秒自走。
                    // 原来直接用一次性求值的 event.duration（end ?? Date()），行不重绘，
                    // 数字永远停在开始那一刻（表现为「刚点开始，下面的记录一直是 0 秒」）。
                    if event.end == nil {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Text(Fmt.duration(Date().timeIntervalSince(event.start ?? Date())))
                                .font(.subheadline.monospacedDigit())
                                .frame(minWidth: 60, alignment: .trailing)
                                .foregroundStyle(event.tint)
                        }
                    } else {
                        Text(Fmt.duration(event.duration))
                            .font(.subheadline.monospacedDigit())
                            .frame(minWidth: 60, alignment: .trailing)
                            .foregroundStyle(.secondary)
                    }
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
    // @ObservedObject：编辑计时中记录的分类/备注时，顶部卡片要跟着变（普通 let 不重绘）
    @ObservedObject var event: TimeEvent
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
                    Text("子分类可点击进入二级菜单")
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
                    rowLabel(parent, sub: "直接记录在此分类",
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
