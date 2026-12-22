import SwiftUI
import CoreData
import UIKit

/// 日页 iPad 双栏布局常量（compact 不使用）
private enum DayLayout {
    static let leftRatio: CGFloat = 0.38
    static let rightRatio: CGFloat = 0.62
    static let timelineMaxWidth: CGFloat = 640
}

struct PlanDayView: View {
    let date: Date

    @Environment(\.managedObjectContext) private var context
    @Environment(\.horizontalSizeClass) private var hSize
    @FetchRequest private var items: FetchedResults<PlanItem>
    /// 当天带具体时刻的提醒事项（待办）：时间轴里以黄色块显示。
    /// date 是 let 参数、不是 @State，所以 predicate 可以按天绑定：
    /// 只取「循环待办 + 当天到期的一次性待办」，避免 body 热路径遍历全库待办（白屏事故的教训）。
    @FetchRequest
    private var allTodos: FetchedResults<TodoItem>

    @State private var newPoint = ""
    @State private var note: DailyNote?
    /// 晨间/夜晚批注的渲染源：必须走 @State，直接绑 Core Data 属性时占位文案不会消失
    @State private var morningDraft = ""
    @State private var eveningDraft = ""
    @State private var dayEvents: [TimeEvent] = []
    @State private var loaded = false
    @State private var planEditorTarget: PlanEditorTarget?
    /// 时间轴上点黄色待办块 → 编辑这条提醒事项
    @State private var editingTodo: TodoItem?
    @State private var scrollTimelineRequest = 0
    /// 今日实时渲染源：计时中的「已记 / 未记录 / 覆盖率 / 当前时刻线」必须随时间走。
    /// 只触发 body 重算，不写库；2 秒一刷，肉眼是连续增长。
    @State private var now = Date()
    private let liveTicker = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    /// 非 TimeEvent 的原地修改（如计划要点勾选、拖动改时间）也要重绘本页的聚合视图
    @State private var rowRefresh = 0
    /// 计划完成后行内只重绘 PlanPointRow（@ObservedObject），顶部「计划 x/y」是在本视图算的，
    /// 必须让本视图真的失效才会重数。行内通过 onDoneChange 回调把它 +1。
    @State private var planDoneTick = 0
    /// 未排时段条目的手动排序面板
    @State private var showOrderSheet = false

    init(date: Date) {
        self.date = date
        let d = LTData.startOfDay(date)
        let dayEnd = LTData.addDays(d, 1)
        _items = FetchRequest(
            sortDescriptors: [
                NSSortDescriptor(key: "hour", ascending: true),
                NSSortDescriptor(key: "text", ascending: true),
            ],
            predicate: NSPredicate(format: "date >= %@ AND date < %@", d as NSDate, dayEnd as NSDate)
        )
        // 时间轴只用到「循环待办（任意一天都可能有一轮）+ 当天到期的一次性待办」，
        // 在 SQL 层先筛掉绝大部分无关待办；timedTodos 里再按时刻/完成态精确过滤
        _allTodos = FetchRequest(
            sortDescriptors: [NSSortDescriptor(key: "createdAt", ascending: true)],
            predicate: NSPredicate(
                format: "repeatRule != nil OR (dueDate >= %@ AND dueDate < %@)",
                d as NSDate, dayEnd as NSDate
            )
        )
    }

    private var isToday: Bool { LTData.isSameDay(date, Date()) }

    private var recordedSeconds: TimeInterval {
        // 当天并集口径：并行记录不重复计
        LTData.recordedSeconds(on: date, events: dayEvents)
    }

    private var slices: [CategorySlice] {
        // 按当天裁剪：跨零点事件只计入当天内的部分
        LTData.aggregateDay(date, events: dayEvents)
    }

    private var unscheduledItems: [PlanItem] {
        // 口径统一走 isScheduled：只有 startMinute 与 hour 都为 -1 才算未排时段，
        // 避免同步/导入产生 hour 与 startMinute 不一致时，同一条计划在未排列表与时间轴重复出现。
        // 展示顺序走手动排序值升序；旧数据按文字兜底（并列时顺序仍然确定，不会随重算跳动）
        items.filter { !$0.isScheduled }.sorted {
            if $0.sortOrder != $1.sortOrder { return $0.sortOrder < $1.sortOrder }
            return $0.text < $1.text
        }
    }

    // MARK: - 顶部摘要

    private var planDone: Int {
        // 先引用刷新令牌再重数：勾选/取消在行内完成，只有建立这条依赖，
        // 顶部摘要的「计划 x/y」才会在回调触发时立即重算
        let _ = planDoneTick
        return items.reduce(0) { $0 + ($1.isDone ? 1 : 0) }
    }

    /// 记录覆盖比例：今天按「从零点到现在」算，往日按整天算
    private var coverage: Double {
        let elapsed: TimeInterval = isToday
            ? max(3600, now.timeIntervalSince(LTData.startOfDay(date)))
            : 86400
        return min(1, recordedSeconds / elapsed)
    }

    private var coveragePercent: Int { Int((coverage * 100).rounded()) }

    /// 新建计划块的默认起点：9 点起第一个空闲整点，全忙则回到 9 点
    private var suggestedStartMinute: Int {
        let scheduled = items.filter { $0.isScheduled }
        for hour in 9...23 {
            let start = hour * 60
            let end = start + 60
            let busy = scheduled.contains {
                $0.startMinuteResolved < end && $0.endMinuteResolved > start
            }
            if !busy { return start }
        }
        return 9 * 60
    }

    /// 当天带具体时刻的提醒事项：一次性看 dueDate、循环看当天那一轮；
    /// 只取未完成的（完成后从时间轴消失），00:00 视为「只选了日期」不算具体时刻。
    /// 循环待办的撤销态与时间线今日卡/待办页同口径（审查 P1-2）：
    /// 普通撤销不再把被撤的那一轮画到当天，只有下一轮恰好落在当天时按下一轮时刻画；
    /// 撤销最后一轮（循环已结束的残留态）没有「下一轮」，退回被撤那轮的真实时刻保留，不虚构时刻。
    private var timedTodos: [TimedTodo] {
        allTodos.compactMap { t in
            if t.repeatRule == nil {
                guard !t.isDone, let due = t.dueDate, LTData.isSameDay(due, date) else { return nil }
                guard let m = Self.timedMinute(of: due) else { return nil }
                return TimedTodo(todo: t, minute: m)
            }
            // 循环待办：本轮已勾（含已勾完的最后一轮）都不再画
            guard !t.doneThisRound else { return nil }
            // 循环已结束：撤销了最后一轮的残留态（isSkipAfterEnd）没有下一轮可画，
            // 与时间线今日卡一致要保留、可点开补勾；按被撤那轮的真实时刻（displayDue = lastDoneDate）
            // 落块，那一刻不在本日（次日之后还没补勾）就不画——日轴按小时定位，不给它虚构一个时刻。
            // 只选了日期（00:00）的同样不进按小时定位的时间轴。
            if t.isRepeatEnded {
                guard t.isSkipAfterEnd,
                      let due = t.displayDue, LTData.isSameDay(due, date),
                      let m = Self.timedMinute(of: due) else { return nil }
                return TimedTodo(todo: t, minute: m)
            }
            // 本轮被撤销（普通跳过）：锚点还是被撤掉的那一轮，repeatOccurrence 会把它算到本日，
            // 不能再按旧那轮画（会与时间线今日卡/待办页的「推到下一轮」矛盾）。
            // 真正待做的是下一轮（nextDueDate），落在本日就按下一轮时刻画
            //（hour 规则的同日下一轮、次轮当天页）；其余日子只跳过被撤掉的那一轮，
            // 再往后的轮次仍按周期序列画（与时间线未来日卡同源）。
            if t.skippedThisRound {
                if let next = t.nextDueDate, LTData.isSameDay(next, date),
                   let m = Self.timedMinute(of: next) {
                    return TimedTodo(todo: t, minute: m)
                }
                guard let occ = t.repeatOccurrence(on: date) else { return nil }
                // 被撤掉的那一轮 = 锚点（lastDoneDate）所在的轮次，它当天不再以未完成的样子出现
                if let last = t.lastDoneDate, LTData.isSameDay(occ, last) { return nil }
                guard let m = Self.timedMinute(of: occ) else { return nil }
                return TimedTodo(todo: t, minute: m)
            }
            // 普通循环待办：当天这一轮、本轮未勾、循环未结束
            guard let occ = t.repeatOccurrence(on: date),
                  let m = Self.timedMinute(of: occ) else { return nil }
            return TimedTodo(todo: t, minute: m)
        }
    }

    /// 时刻 → 当天分钟数；0 点整（只选日期）返回 nil
    private static func timedMinute(of date: Date) -> Int? {
        let c = LTData.iso.dateComponents([.hour, .minute], from: date)
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        return m == 0 ? nil : m
    }

    var body: some View {
        Group {
            if hSize == .regular {
                regularContent
            } else {
                compactContent
            }
        }
        .navigationTitle(Fmt.fullDay(date))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if !loaded {
                let n = LTData.ensureDailyNote(on: date, in: context)
                note = n
                morningDraft = n.morning      // DailyNote 的 morning/evening 是非可选 String
                eveningDraft = n.evening
                loaded = true
            }
            reloadEvents()
        }
        .sheet(item: $planEditorTarget) { t in
            PlanBlockEditor(target: t)
        }
        .sheet(item: $editingTodo) { t in
            TodoEditor(todo: t)
        }
        .sheet(isPresented: $showOrderSheet) {
            PlanOrderSheet(items: unscheduledItems)
        }
        .onReceive(liveTicker) { _ in
            if isToday { now = Date() }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .NSManagedObjectContextObjectsDidChange, object: context)) { change in
            // 本页的 dayEvents 是 onAppear 手动取的数组，新增/编辑/删除记录后
            // 「时间轴」和「今日时间」不会自动重拉——这里只对 TimeEvent 的增删改重取
            let keys = [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSDeletedObjectsKey]
            var timeEventTouched = false
            var boardInputTouched = false
            for key in keys {
                guard let set = change.userInfo?[key] as? NSSet else { continue }
                let objs = set.allObjects
                if objs.contains(where: { $0 is TimeEvent }) { timeEventTouched = true }
                // 只有计划/待办的原地修改才需要重算时间轴分道；
                // 日志等其它对象的 save（每个字符都会触发）不再引起整页重算
                if objs.contains(where: { $0 is PlanItem || $0 is TodoItem }) { boardInputTouched = true }
            }
            if timeEventTouched {
                reloadEvents()
            } else if boardInputTouched {
                rowRefresh &+= 1   // 计划要点勾选、拖动改时间等原地修改：重绘时间轴分道
            }
        }
    }

    // MARK: - compact（iPhone 单列，保持原样）

    private var compactContent: some View {
        ScrollViewReader { proxy in
            List {
                planInputSection
                unscheduledRows
                timelineSection
                todayTimeSection
                morningSection
                eveningSection
            }
            .safeAreaInset(edge: .top) {
                summaryBar {
                    withAnimation { proxy.scrollTo("timeline", anchor: .top) }
                }
            }
        }
    }

    // MARK: - regular（iPad 左右双栏：左=计划要点+日志，右=时间轴+今日时间）

    private var regularContent: some View {
        VStack(spacing: 0) {
            summaryBar { scrollTimelineRequest += 1 }
            GeometryReader { geo in
                HStack(alignment: .top, spacing: 0) {
                    List {
                        planInputSection
                        unscheduledRows
                        morningSection
                        eveningSection
                    }
                    .frame(width: geo.size.width * DayLayout.leftRatio)

                    ScrollViewReader { proxy in
                        List {
                            timelineSection
                            todayTimeSection
                        }
                        .readableContent(maxWidth: DayLayout.timelineMaxWidth)
                        .onChange(of: scrollTimelineRequest) { _, _ in
                            withAnimation { proxy.scrollTo("timeline", anchor: .top) }
                        }
                    }
                    .frame(width: geo.size.width * DayLayout.rightRatio)
                }
            }
        }
    }

    // MARK: - 分区（compact / regular 共用）

    private var planInputSection: some View {
        Section {
            HStack(spacing: 10) {
                CompletionCircle(done: false, size: 20)
                TextField("添加一条日计划要点…", text: $newPoint)
                    .onSubmit(addPoint)
                if !newPoint.isEmpty {
                    Button(action: addPoint) {
                        Image(systemName: "arrow.up.circle.fill")
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                }
            }
        } header: {
            HStack(spacing: 8) {
                Label("日计划要点", systemImage: "square.and.pencil")
                Spacer(minLength: 0)
                // 未排时段 ≥2 条时才出现排序入口：一条没有可调的顺序，已排时段的先后由时间轴决定
                if unscheduledItems.count >= 2 {
                    Button {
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
            }
            .textCase(nil)
        } footer: {
            if items.isEmpty && newPoint.isEmpty {
                Text("写下今天要做的事，完成后逐条勾选。")
            }
        }
    }

    @ViewBuilder
    private var unscheduledRows: some View {
        if !unscheduledItems.isEmpty {
            ForEach(unscheduledItems) { item in
                PlanPointRow(
                    item: item,
                    showsHour: false,
                    // 日页行：点圆圈右边的白色行打开该条编辑；圆圈仍是独立完成按钮
                    editsOnRowTap: true,
                    // 勾选后 +1：顶部摘要「计划 x/y」是父视图算的，行内重绘不会让它失效
                    onDoneChange: { planDoneTick &+= 1 }
                ) {
                    planEditorTarget = PlanEditorTarget(
                        date: date,
                        existing: item,
                        defaultStart: suggestedStartMinute
                    )
                }
                // 行内容自己铺满整张白底卡片（内部 padding 还原原 List inset），
                // 这样圆圈右边一直到卡片右缘（含原右侧 inset）都是编辑命中区
                .listRowInsets(EdgeInsets())
            }
            .onDelete { indexSet in
                deletePoints(unscheduledItems, indexSet)
            }
        }
    }

    private var timelineSection: some View {
        Section {
            DayTimelineBoard(
                date: date,
                plans: items.filter { $0.isScheduled },
                todos: timedTodos,
                events: dayEvents,
                now: now,
                isToday: isToday,
                refreshToken: rowRefresh,
                onEditPlan: { item in
                    planEditorTarget = PlanEditorTarget(
                        date: date,
                        existing: item,
                        defaultStart: suggestedStartMinute
                    )
                },
                onEditTodo: { todo in
                    editingTodo = todo
                }
            )
            .listRowInsets(EdgeInsets(top: 4, leading: 6, bottom: 12, trailing: 6))
            .listRowSeparator(.hidden)
        } header: {
            HStack(spacing: 8) {
                Label("时间轴", systemImage: "clock")
                Spacer(minLength: 0)
                Button {
                    planEditorTarget = PlanEditorTarget(
                        date: date,
                        existing: nil,
                        defaultStart: suggestedStartMinute
                    )
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("添加计划块")
            }
            .textCase(nil)
        } footer: {
            Text("左侧为计划块，长按高亮后可拖动调整时间；右侧细线为当天的实况记录，按分类着色。记录的新增与修改请到「时间线」页。黄色块为当天指定时刻的提醒事项。")
        }
        .id("timeline")
    }

    private var todayTimeSection: some View {
        Section {
            if dayEvents.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "hourglass")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Text(isToday ? "今天还没有时间记录，可到「时间线」开始记录" : "这天没有时间记录")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(slices) { s in
                    TargetRow(slice: s)
                }
                HStack(spacing: 10) {
                    Image(systemName: "timer")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Text("合计")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Text(Fmt.duration(recordedSeconds))
                        .font(.subheadline.monospacedDigit().weight(.medium))
                }
                if let unrecorded = unrecordedSeconds {
                    HStack(spacing: 10) {
                        Image(systemName: "hourglass")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                        Text(isToday ? "未记录（到当前时间）" : "未记录")
                            .font(.subheadline)
                            .foregroundStyle(.tertiary)
                        Spacer()
                        Text(Fmt.duration(unrecorded))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        } header: {
            Label("今日时间", systemImage: "chart.bar.fill")
        }
    }

    private var morningSection: some View {
        Section {
            NoteTextEditor(placeholder: "写下今天的重点与状态…",
                           minHeight: 80, font: .subheadline, text: morningBinding)
        } header: {
            Label("晨间日志", systemImage: "sun.haze")
        }
    }

    private var eveningSection: some View {
        Section {
            NoteTextEditor(placeholder: "今天做了什么、明天注意什么…",
                           minHeight: 80, font: .subheadline, text: eveningBinding)
        } header: {
            Label("夜晚总结", systemImage: "moon.stars")
        }
    }

    // MARK: - 顶部摘要（横贯两栏）

    @ViewBuilder
    private func summaryBar(onTap: @escaping () -> Void) -> some View {
        Button(action: onTap) {
            HStack(spacing: 6) {
                Text("计划 \(planDone)/\(items.count)")
                    .monospacedDigit()
                Text("·").foregroundStyle(.tertiary)
                Text("已记 \(Fmt.duration(recordedSeconds))")
                    .monospacedDigit()
                Text("·").foregroundStyle(.tertiary)
                Text("覆盖 \(coveragePercent)%")
                    .monospacedDigit()
                Spacer(minLength: 8)
                Image(systemName: "arrow.down.to.line")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .background(Color(uiColor: .secondarySystemGroupedBackground))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 数据

    private var unrecordedSeconds: TimeInterval? {
        guard isToday else { return nil }
        // 起点取「当天 0 点」与「首条记录开始」的较大者：
        // 含跨零点事件时不能把昨天的部分算进今天（曾导致未记录偏大数小时）
        let dayStart = LTData.startOfDay(date)
        let start = max(dayStart, min(dayEvents.first?.start ?? now, now))
        return max(0, now.timeIntervalSince(start) - recordedSeconds)
    }

    private func reloadEvents() {
        // 含跨零点事件（与该天有交集即取）
        dayEvents = LTData.fetchEvents(overlappingDay: date, in: context)
    }

    private func addPoint() {
        let text = newPoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let item = PlanItem(context: context)
        item.id = UUID()
        item.date = LTData.startOfDay(date)
        item.text = text
        item.isDone = false
        item.clearSchedule()
        // 追加到当天末尾：当天已有条目的最大排序值 +1（当天还没有条目时为 0）。
        // 走 sortOrderAtEnd 的饱和加法：极端 sortOrder 数据下不会溢出 trap
        item.sortOrder = PlanItem.sortOrderAtEnd(of: Array(items))
        LTData.save(context)
        newPoint = ""
        Haptics.light()
    }

    private func deletePoints(_ list: [PlanItem], _ indexSet: IndexSet) {
        for i in indexSet {
            context.delete(list[i])
        }
        LTData.save(context)
    }

    private var morningBinding: Binding<String> {
        Binding(
            get: { morningDraft },
            set: { v in
                morningDraft = v      // 先改渲染源 → 占位文案当帧消失
                // 数据被清空/备份覆盖导入时，note 可能已被删除：裸访问已删对象会抛 fulfill-a-fault
                guard let note, !note.isDeleted, note.managedObjectContext != nil else { return }
                note.morning = v
                LTData.save(context)
            }
        )
    }

    private var eveningBinding: Binding<String> {
        Binding(
            get: { eveningDraft },
            set: { v in
                eveningDraft = v
                guard let note, !note.isDeleted, note.managedObjectContext != nil else { return }
                note.evening = v
                LTData.save(context)
            }
        )
    }
}

// MARK: - 分钟级纵向时间轴（左：计划块 / 右：实况记录）

/// 时间轴几何：每小时 54pt，全天固定 24×54pt，跟随 List 自身滚动
private struct BoardMetrics {
    static let hourHeight: CGFloat = 54
    static let scaleWidth: CGFloat = 46
    static let columnGap: CGFloat = 6
    static let totalHeight: CGFloat = hourHeight * 24

    let width: CGFloat

    /// 整点刻度列之后是计划区起点
    var planOriginX: CGFloat { Self.scaleWidth + Self.columnGap }
    /// 计划区约占剩余宽度的 82%：记录侧只是一条细线，余量全部留给计划块文字
    var planRegionWidth: CGFloat { max(80, (width - planOriginX) * 0.82) }
    var dividerX: CGFloat { planOriginX + planRegionWidth + 3 }
    var recordOriginX: CGFloat { planOriginX + planRegionWidth + 7 }
    var recordRegionWidth: CGFloat { max(40, width - recordOriginX - 2) }
}

/// 时间轴左栏一个块（计划或提醒事项）的分道结果
private struct AxisBlock: Identifiable {
    enum Kind {
        case plan(PlanItem)
        case todo(TodoItem)
    }
    let kind: Kind
    let start: Int
    let end: Int
    let lane: Int
    let laneCount: Int

    /// 用 objectID 的 URI 做稳定标识：每 2s 的 now 刷新不会重建块、拖动态不丢
    var id: String {
        switch kind {
        case .plan(let p): return "p-" + p.objectID.uriRepresentation().absoluteString
        case .todo(let t): return "t-" + t.objectID.uriRepresentation().absoluteString
        }
    }
}

/// 右栏一段实况记录（按分类合并全天重叠区间后的分钟区间）
private struct RecordSpan: Identifiable {
    /// 稳定 id：运行中记录只有 to 随时间变、from 稳定，
    /// 避免每 2 秒 now 刷新时 ForEach 把整组记录块删掉重建
    var id: String { "\(event.objectID.uriRepresentation().absoluteString)-\(Int(from))" }
    let from: Double
    let to: Double
    let color: Color
    let lane: Int
    /// 归并区间里的代表事件：点击块打开编辑器改这条记录
    let event: TimeEvent
}

/// 当天带具体时刻的提醒事项（时间轴上的黄色块）
struct TimedTodo: Identifiable {
    let todo: TodoItem
    /// 当天分钟数（0…1439）
    let minute: Int
    /// 分道占位时长：块本身不显示时间范围，只按 30 分钟参与重叠判断
    var endMinute: Int { min(1440, minute + 30) }
    var id: String { "t-" + todo.objectID.uriRepresentation().absoluteString }
}

struct DayTimelineBoard: View {
    let date: Date
    let plans: [PlanItem]
    let todos: [TimedTodo]
    let events: [TimeEvent]
    let now: Date
    let isToday: Bool
    /// 保存后由父视图递增，确保 @FetchRequest 重算后分道归属同步刷新
    let refreshToken: Int
    let onEditPlan: (PlanItem) -> Void
    let onEditTodo: (TodoItem) -> Void

    /// 单点计划拖动预览到的分钟：驱动左侧时间轴显示移动到的 HH:mm
    @State private var singlePointPreviewMinute: Int?

    private var nowMinute: Int {
        let comps = LTData.iso.dateComponents([.hour, .minute], from: now)
        return (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
    }

    var body: some View {
        GeometryReader { geo in
            let m = BoardMetrics(width: geo.size.width)
            let layouts = axisLayouts()
            let spans = recordSpans()
            ZStack(alignment: .topLeading) {
                hourGrid(m)
                hourLabels()
                singlePointTimeHint(m)
                columnDivider(m)
                if spans.isEmpty {
                    recordEmptyState(m)
                }
                recordBlocks(m, spans)
                blockViews(m, layouts)
                if isToday {
                    currentTimeLine(m)
                }
            }
            .frame(width: geo.size.width, height: BoardMetrics.totalHeight, alignment: .topLeading)
            .clipped()
        }
        .frame(height: BoardMetrics.totalHeight)
        .accessibilityElement(children: .contain)
    }

    // MARK: 网格与刻度

    @ViewBuilder
    private func hourGrid(_ m: BoardMetrics) -> some View {
        ForEach(0..<24, id: \.self) { h in
            Rectangle()
                .fill(Color.secondary.opacity(0.12))
                .frame(width: m.width, height: 0.5)
                .offset(x: 0, y: CGFloat(h) * BoardMetrics.hourHeight)
        }
    }

    @ViewBuilder
    private func hourLabels() -> some View {
        ForEach(0..<24, id: \.self) { h in
            Text(Fmt.hourLabel(h))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(
                    isToday && LTData.iso.component(.hour, from: now) == h
                        ? Color.accentColor
                        : Color.secondary.opacity(0.7)
                )
                .frame(width: BoardMetrics.scaleWidth - 4, alignment: .leading)
                .offset(x: 8, y: CGFloat(h) * BoardMetrics.hourHeight + 3)
        }
    }

    @ViewBuilder
    private func singlePointTimeHint(_ m: BoardMetrics) -> some View {
        if let minute = singlePointPreviewMinute {
            // 拖动预览时在左侧刻度列显示移动到的精确 HH:mm，随预览分钟实时更新；
            // 松手落库用同一个 minute，因此预览文案与持久化时刻一致。
            Text(Fmt.minuteLabel(minute))
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(Color.black.opacity(0.85))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(width: m.planOriginX - BoardMetrics.columnGap - 4, height: 16)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color(uiColor: .systemYellow).opacity(0.95))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(Color(uiColor: .systemYellow), lineWidth: 0.8)
                )
                .offset(x: 2, y: CGFloat(minute) / 60 * BoardMetrics.hourHeight - 8)
                .allowsHitTesting(false)
                .zIndex(200)
                .accessibilityHidden(true)
        }
    }

    private func columnDivider(_ m: BoardMetrics) -> some View {
        Rectangle()
            .fill(Color.secondary.opacity(0.16))
            .frame(width: 1, height: BoardMetrics.totalHeight)
            .offset(x: m.dividerX)
    }

    /// 今天的当前时刻：在对应分钟处画 1pt 强调色横线（贯穿计划与记录两栏）
    private func currentTimeLine(_ m: BoardMetrics) -> some View {
        let y = CGFloat(nowMinute) / 60 * BoardMetrics.hourHeight
        let startX = m.planOriginX
        let width = max(0, m.recordOriginX + m.recordRegionWidth - startX)
        return ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(Color.accentColor)
                .frame(width: width, height: 1)
                .offset(x: startX, y: y)
            Circle()
                .fill(Color.accentColor)
                .frame(width: 7, height: 7)
                .offset(x: startX - 5, y: y - 3)
        }
        .allowsHitTesting(false)
    }

    // MARK: 计划块（左栏，重叠并排）

    /// 贪心分道：计划块与提醒事项块统一排序，重叠的归入同一簇，簇内逐条取第一个空闲 lane，
    /// lane 宽度 = 区宽 / 簇内 lane 数。互不重叠的块各自独占整行宽度。
    private func axisLayouts() -> [AxisBlock] {
        struct Entry {
            let start: Int
            let end: Int
            let kind: AxisBlock.Kind
        }
        var entries: [Entry] = []
        for p in plans.filter({ $0.isScheduled }) {
            let s = max(0, min(1439, p.startMinuteResolved))
            let e = min(1440, max(s + 1, p.endMinuteResolved))
            // 渲染最小高度 26pt ≈ 29 分钟：分道按视觉占位算，
            // 否则首尾相接的两个 15 分钟块会落在同一 lane 上叠压
            let visualEnd = min(1440, max(e, s + 29))
            entries.append(Entry(start: s, end: visualEnd, kind: .plan(p)))
        }
        for t in todos {
            entries.append(Entry(start: t.minute, end: t.endMinute, kind: .todo(t.todo)))
        }
        guard !entries.isEmpty else { return [] }
        entries.sort {
            if $0.start != $1.start { return $0.start < $1.start }
            return $0.end < $1.end
        }

        var out: [AxisBlock] = []
        var cluster: [Entry] = []
        var clusterEnd = Int.min

        func flushCluster() {
            guard !cluster.isEmpty else { return }
            var laneEnds: [Int] = []
            var rows: [(entry: Entry, lane: Int)] = []
            for entry in cluster {
                var lane = 0
                while lane < laneEnds.count && entry.start < laneEnds[lane] { lane += 1 }
                if lane == laneEnds.count {
                    laneEnds.append(entry.end)
                } else {
                    laneEnds[lane] = entry.end
                }
                rows.append((entry, lane))
            }
            let laneCount = max(1, laneEnds.count)
            for row in rows {
                out.append(AxisBlock(
                    kind: row.entry.kind,
                    start: row.entry.start,
                    end: row.entry.end,
                    lane: row.lane,
                    laneCount: laneCount
                ))
            }
            cluster.removeAll(keepingCapacity: true)
        }

        for entry in entries {
            if entry.start >= clusterEnd {
                flushCluster()
                clusterEnd = entry.end
            } else {
                clusterEnd = max(clusterEnd, entry.end)
            }
            cluster.append(entry)
        }
        flushCluster()
        return out
    }

    @ViewBuilder
    private func blockViews(_ m: BoardMetrics, _ layouts: [AxisBlock]) -> some View {
        ForEach(layouts) { layout in
            switch layout.kind {
            case .plan(let item):
                PlanBlockCard(
                    item: item,
                    lane: layout.lane,
                    laneCount: layout.laneCount,
                    originX: m.planOriginX,
                    columnWidth: m.planRegionWidth,
                    hourHeight: BoardMetrics.hourHeight,
                    onEdit: { onEditPlan(item) }
                )
            case .todo(let todo):
                TodoBlockCard(
                    todo: todo,
                    minute: layout.start,
                    lane: layout.lane,
                    laneCount: layout.laneCount,
                    originX: m.planOriginX,
                    columnWidth: m.planRegionWidth,
                    hourHeight: BoardMetrics.hourHeight,
                    onPreviewMinute: { minute in singlePointPreviewMinute = minute },
                    onEdit: { onEditTodo(todo) }
                )
            }
        }
    }

    // MARK: 实况记录（右栏，全天连续定位）

    /// 沿用按分类合并重叠区间的口径，但坐标改为全天分钟（不再按小时切段）；
    /// 并行记录沿用两层 lane 逻辑。
    private func recordSpans() -> [RecordSpan] {
        let dayStart = LTData.startOfDay(date)
        // 日长必须走 Calendar（夏令时切换日不是 86400 秒）
        let dayEnd = LTData.addDays(dayStart, 1)
        let todayStart = LTData.startOfDay(Date())

        var groups: [String: [(from: Double, to: Double, color: Color, event: TimeEvent)]] = [:]
        var order: [String] = []
        for e in events {
            let rawStart = e.start ?? dayStart
            let rawEnd: Date
            if let end = e.end {
                rawEnd = end
            } else if isToday {
                rawEnd = min(max(rawStart, now), dayEnd)
            } else if dayStart > todayStart {
                rawEnd = rawStart          // 未来某天的进行中记录：尚无跨度
            } else {
                rawEnd = dayEnd            // 往日未收尾的记录：铺到当天结束
            }
            let from = max(0, rawStart.timeIntervalSince(dayStart) / 60)
            let to = min(1440, rawEnd.timeIntervalSince(dayStart) / 60)
            guard to > from else { continue }
            // 按分类 id 归并重叠区间：不同父分类下的同名子分类不能混成一组；
            // 无分类的事件用自身 id 兜底
            let key = e.category?.id?.uuidString ?? "uncat-\(e.id?.uuidString ?? "none")"
            if groups[key] == nil {
                order.append(key)
                groups[key] = []
            }
            groups[key]?.append((from, to, e.tint, e))
        }

        var merged: [(from: Double, to: Double, color: Color, event: TimeEvent)] = []
        for key in order {
            let list = (groups[key] ?? []).sorted { $0.from < $1.from }
            guard let first = list.first else { continue }
            var curFrom = first.from
            var curTo = first.to
            var curColor = first.color
            var curEvent = first.event
            for seg in list.dropFirst() {
                if seg.from <= curTo {
                    curTo = max(curTo, seg.to)
                } else {
                    merged.append((curFrom, curTo, curColor, curEvent))
                    curFrom = seg.from
                    curTo = seg.to
                    curColor = seg.color
                    curEvent = seg.event
                }
            }
            merged.append((curFrom, curTo, curColor, curEvent))
        }

        merged.sort { $0.from < $1.from }
        var laneEnds: [Double] = [-1, -1]
        var spans: [RecordSpan] = []
        for m in merged {
            // 两条 lane 各自维护结束时刻，优先放第一条空闲的。
            // 旧写法只看 lane 0 的空闲，lane 1 里的并行记录会叠画在同一位置。
            let lane: Int
            if m.from >= laneEnds[0] {
                lane = 0
            } else if m.from >= laneEnds[1] {
                lane = 1
            } else {
                lane = 1   // 两层都忙：并入第二层（极端三层并行时视觉重叠，不做更多层）
            }
            laneEnds[lane] = max(laneEnds[lane], m.to)
            spans.append(RecordSpan(from: m.from, to: m.to, color: m.color,
                                    lane: lane, event: m.event))
        }
        return spans
    }

    @ViewBuilder
    private func recordBlocks(_ m: BoardMetrics, _ spans: [RecordSpan]) -> some View {
        let lineWidth: CGFloat = 5.5
        // 并行记录紧挨着并排（线宽 + 间距），而不是把整条记录区等分成几个很宽的槽位：
        // 单条记录时就是贴着分栏线的一条竖线，与时间线页的横向时间条同一套视觉语言。
        let lanePitch: CGFloat = 12
        ForEach(spans) { span in
            // 按分类色画细竖线，与时间线页的横向时间块条同源，只是把方向转成纵向。
            // 只读：记录的编辑入口统一在「时间线」页，计划页里点不中、也改不动记录。
            Capsule(style: .continuous)
                .fill(span.color)
                .frame(
                    width: lineWidth,
                    height: max(3, CGFloat(span.to - span.from) / 60 * BoardMetrics.hourHeight)
                )
                .offset(
                    x: m.recordOriginX + 2 + CGFloat(span.lane) * lanePitch,
                    y: CGFloat(span.from) / 60 * BoardMetrics.hourHeight
                )
                .allowsHitTesting(false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    "\(span.event.category?.name ?? "未分类")，\(Fmt.minuteRange(Int(span.from), Int(span.to)))"
                )
        }
    }

    @ViewBuilder
    private func recordEmptyState(_ m: BoardMetrics) -> some View {
        // 空态也走同一条竖线口径：分栏线旁一条浅灰细线，不画整块虚线框
        Rectangle()
            .fill(Color.secondary.opacity(0.18))
            .frame(width: 4, height: BoardMetrics.totalHeight - 8)
            .offset(x: m.recordOriginX + 2, y: 4)
        Text("未记录")
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .frame(width: m.recordRegionWidth, alignment: .leading)
            .offset(x: m.recordOriginX + 12, y: 12)
    }
}

// MARK: - 单个计划块（点击编辑、长按高亮后拖动整块或拖底边改时长）

/// 计划块「长按达标后才能拖」的纯逻辑策略。
/// UIKit 手势识别器 + `PlanBlockGestureTracker` 驱动阶段，
/// 阈值、命中与夹取吸附口径集中放在这里，便于独立测试直接抽取验证。
private struct PlanBlockDragSession: Equatable {
    /// 长按已持续到阈值：驱动块高亮，也是进入拖动的唯一门禁
    var isArmed = false
    /// 本次拖动是整块移动还是改时长（长按达标后按按下位置确定，拖动中不变）
    var mode: PlanBlockDragMode?
    /// 整块拖动中的连续位移预览（点）：拖动跟手，松手才按 5 分钟吸附写库
    var moveTranslation: CGFloat = 0
    /// 整块拖动按 5 分钟吸附的增量（分钟），用于块内时间文字与松手换算
    var moveMinutes = 0
    /// 拖底边改时长的连续高度预览（点）
    var resizeTranslation: CGFloat = 0
    /// 拖底边按 5 分钟吸附的增量（分钟）
    var resizeMinutes = 0
}

private enum PlanBlockDragMode: Equatable {
    case move
    case resize
}

private enum PlanBlockDragPolicy {
    /// 长按达标阈值：到期前手势不产生任何位移，普通纵滑仍由外层 List 滚动接管
    static let longPressDuration: TimeInterval = 0.4
    /// 长按允许的手指抖动半径；超过即长按失败、交还 List 滚动
    static let longPressMaxDistance: CGFloat = 10
    /// 短按编辑允许的抖动半径；超过即不算点击（与旧拖动实现口径一致）
    static let tapMaxDistance: CGFloat = 6
    /// 块底 12pt 内按下 = 拉伸，其余 = 整块移动
    static let resizeEdgeHeight: CGFloat = 12
    static let snapMinutes = 5
    /// 仅 PlanBlockCard 已排计划使用的时长下限：1 分钟（普通事件/待办与编辑器不受影响）
    static let minDurationMinutes = 1
    /// 1 分钟块视觉高度约 1pt 时的最小触摸热区，保证长按可命中
    static let minHitHeight: CGFloat = 26

    /// 1 分钟对应的视觉高度（54pt/小时下约 0.9pt ≈ 1px）
    static func minimumVisualHeight(hourHeight: CGFloat) -> CGFloat {
        hourHeight / 60 * CGFloat(minDurationMinutes)
    }

    /// 按下瞬间的块高（无拖动预览），与 previewHeight 的基准口径一致：
    /// 视觉最低到 1 分钟，不把 1 分钟块的时长/高度强制拉长
    static func baseHeight(realHeight: CGFloat, hourHeight: CGFloat) -> CGFloat {
        max(minimumVisualHeight(hourHeight: hourHeight), realHeight - 1.5)
    }

    /// 触摸热区高度：细到约 1pt 的 1 分钟块也扩到至少 26pt 以支持长按
    static func hitHeight(visualHeight: CGFloat) -> CGFloat {
        max(minHitHeight, visualHeight)
    }

    /// 块底 12pt 内按下 = 拉伸，其余 = 整块移动。
    /// 1 分钟等超矮块（视觉高 < 12pt）的热区向下扩大，按扩大后的命中区上下半分：
    /// 上半移动、下半拉伸（下半同时覆盖视觉块底部与块下方扩出的热区）。
    static func mode(
        startLocationY: CGFloat,
        baseHeight: CGFloat,
        hitHeight: CGFloat? = nil
    ) -> PlanBlockDragMode {
        let hit = hitHeight.map { max($0, baseHeight) } ?? baseHeight
        if baseHeight < resizeEdgeHeight && hit > baseHeight {
            return startLocationY > hit / 2 ? .resize : .move
        }
        return startLocationY > baseHeight - resizeEdgeHeight ? .resize : .move
    }

    /// 按 5 分钟吸附：位移（点）→ 分钟增量
    static func snappedMinutes(translation: CGFloat, hourHeight: CGFloat) -> Int {
        guard hourHeight > 0 else { return 0 }
        return Int((translation / hourHeight * 60 / CGFloat(snapMinutes)).rounded()) * snapMinutes
    }

    /// 拖动改时长允许的最小增量：往下最多缩到总共 1 分钟（仍禁止 end<=start）
    static func resizeLowerMinute(durationMinutes: Int) -> Int {
        min(0, minDurationMinutes - max(minDurationMinutes, durationMinutes))
    }

    /// 落库前统一夹取：start ∈ 0…1439，end ∈ start+1…1440。
    /// start=1439 时 end 只能是 1440；任何 end<=start 的输入都会被抬到至少 1 分钟。
    static func clampedSchedule(startMinute: Int, endMinute: Int) -> (start: Int, end: Int) {
        let s = max(0, min(1439, startMinute))
        let e = max(s + minDurationMinutes, min(1440, endMinute))
        return (s, min(1440, e))
    }

    /// 由手势阶段生成会话：
    /// - 长按未达标：返回空会话（不高亮、不产生任何位移）；
    /// - 长按达标但尚未移动：仅 isArmed = true（高亮、等待拖动）；
    /// - 长按达标后的拖动：按按下位置确定整块移动/底边拉伸并夹取、吸附。
    static func dragSession(
        longPressSucceeded: Bool,
        dragStartLocationY: CGFloat?,
        translation: CGSize?,
        startMinute: Int,
        durationMinutes: Int,
        baseEndMinute: Int,
        hourHeight: CGFloat,
        realHeight: CGFloat
    ) -> PlanBlockDragSession {
        guard longPressSucceeded else { return PlanBlockDragSession() }
        var session = PlanBlockDragSession()
        session.isArmed = true
        guard let startY = dragStartLocationY, let translation else { return session }
        let base = baseHeight(realHeight: realHeight, hourHeight: hourHeight)
        let mode = mode(
            startLocationY: startY,
            baseHeight: base,
            hitHeight: hitHeight(visualHeight: base)
        )
        session.mode = mode
        switch mode {
        case .move:
            let lowerPoint = -CGFloat(startMinute) / 60 * hourHeight
            let upperPoint = CGFloat(max(0, 1440 - durationMinutes - startMinute)) / 60 * hourHeight
            let clamped = max(lowerPoint, min(upperPoint, translation.height))
            session.moveTranslation = clamped
            session.moveMinutes = snappedMinutes(translation: clamped, hourHeight: hourHeight)
        case .resize:
            let upperPoint = CGFloat(max(0, 1440 - baseEndMinute)) / 60 * hourHeight
            let lowerMinute = resizeLowerMinute(durationMinutes: durationMinutes)
            let upperMinute = 1440 - baseEndMinute
            let lowerPoint = CGFloat(lowerMinute) / 60 * hourHeight
            let clamped = max(lowerPoint, min(upperPoint, translation.height))
            session.resizeTranslation = clamped
            let snapped = snappedMinutes(translation: clamped, hourHeight: hourHeight)
            // 5 分钟吸附后再按 1 分钟下限/24:00 边界夹一次，禁止 end<=start
            session.resizeMinutes = max(lowerMinute, min(upperMinute, snapped))
        }
        return session
    }
}

/// 一次触摸的阶段状态机（不依赖 SwiftUI 顺序手势的 updating 回调）。
///
/// 背景：`LongPressGesture.sequenced(before: DragGesture)` 的 `.updating`
/// 只在拖动真正产生位移后才回调；手指停住不动时 `.first(true)` /
/// `.second(true, nil)` 不会驱动视图刷新，所以「长按达标即高亮」不能用它。
/// UIKit 长按识别器在阈值到达时直接把状态切到 `.began`，再由本状态机决定
/// 高亮（armed）、同一次触摸继续拖动（dragging）、松手提交或取消复位。
private struct PlanBlockGestureTracker {
    enum Phase: Equatable {
        case idle
        case holding
        case armed
        case dragging
        case failed
    }

    enum MoveResult: Equatable {
        case none
        case failed
        case dragging(startLocalY: CGFloat, translation: CGSize)
    }

    enum EndResult: Equatable {
        case none
        case tap
        case commit(startLocalY: CGFloat, translation: CGSize)
        /// 长按已达标但松手前没有拖动：复位高亮，不编辑、不提交
        case noop
    }

    private(set) var phase: Phase = .idle
    private(set) var startLocalY: CGFloat = 0
    private(set) var startWindowPoint: CGPoint = .zero
    private(set) var currentWindowPoint: CGPoint = .zero

    var isArmedOrDragging: Bool { phase == .armed || phase == .dragging }

    var translation: CGSize {
        CGSize(
            width: currentWindowPoint.x - startWindowPoint.x,
            height: currentWindowPoint.y - startWindowPoint.y
        )
    }

    private var distance: CGFloat {
        hypot(translation.width, translation.height)
    }

    mutating func began(localPoint: CGPoint, windowPoint: CGPoint) -> Bool {
        guard phase == .idle else { return false }
        phase = .holding
        startLocalY = localPoint.y
        startWindowPoint = windowPoint
        currentWindowPoint = windowPoint
        return true
    }

    /// 触摸持续时间到阈值即进入 armed（高亮、可拖），不要求发生任何位移。
    /// 未到阈值返回 false 且保持 holding；移动超出容差则进入 failed。
    mutating func armIfReady(elapsed: TimeInterval) -> Bool {
        guard phase == .holding, elapsed >= PlanBlockDragPolicy.longPressDuration else { return false }
        guard distance <= PlanBlockDragPolicy.longPressMaxDistance else {
            phase = .failed
            return false
        }
        phase = .armed
        return true
    }

    mutating func moved(windowPoint: CGPoint) -> MoveResult {
        currentWindowPoint = windowPoint
        switch phase {
        case .holding:
            guard distance <= PlanBlockDragPolicy.longPressMaxDistance else {
                phase = .failed
                return .failed
            }
            return .none
        case .armed, .dragging:
            phase = .dragging
            return .dragging(startLocalY: startLocalY, translation: translation)
        case .idle, .failed:
            return .none
        }
    }

    mutating func ended(windowPoint: CGPoint, elapsed: TimeInterval) -> EndResult {
        currentWindowPoint = windowPoint
        let previous = phase
        phase = .idle
        switch previous {
        case .holding:
            let isTap = elapsed < PlanBlockDragPolicy.longPressDuration
                && distance <= PlanBlockDragPolicy.tapMaxDistance
            return isTap ? .tap : .noop
        case .armed:
            return .noop
        case .dragging:
            return .commit(startLocalY: startLocalY, translation: translation)
        case .idle, .failed:
            return .none
        }
    }

    /// 触摸被系统取消：返回是否需要清空高亮/预览（只有已 arm 或拖动中才需要）
    mutating func cancelled() -> Bool {
        let wasActive = isArmedOrDragging
        phase = .idle
        return wasActive
    }

    mutating func reset() {
        phase = .idle
    }
}

/// 只有一个时刻的单点计划（时间轴上的黄色时刻块）拖动策略：
/// 没有时长、没有底边拉伸，只有时刻按 15 分钟步长吸附移动。
private struct SinglePointDragSession: Equatable {
    /// 长按已到阈值：驱动块高亮
    var isArmed = false
    /// 拖动预览到的分钟（nil = 尚无位移预览；松手时以它为准落库）
    var previewMinute: Int?
    /// 相对原时刻的分钟增量
    var minuteDelta = 0
    /// 吸附后的纵向预览偏移（点）
    var previewTranslation: CGFloat = 0
}

private enum SinglePointDragPolicy {
    /// 单点计划时刻吸附步长：15 分钟
    static let snapMinutes = 15
    /// 00:00 在待办里表示「只选日期」不进时间轴，因此单点计划最早 00:15
    static let minMinute = 15
    /// 最晚 23:45，再下一档 24:00 不是当天有效时刻
    static let maxMinute = 1425

    /// 拖动位移（点）→ 最近 15 分钟整点档，并夹在 00:15…23:45
    static func snappedMinute(startMinute: Int, translation: CGFloat, hourHeight: CGFloat) -> Int {
        guard hourHeight > 0 else { return max(minMinute, min(maxMinute, startMinute)) }
        let raw = CGFloat(startMinute) + translation / hourHeight * 60
        let snapped = Int((raw / CGFloat(snapMinutes)).rounded()) * snapMinutes
        return max(minMinute, min(maxMinute, snapped))
    }

    /// 由手势阶段生成会话：未长按达标为空；达标未移动只高亮；
    /// 移动后给出 15 分钟吸附后的预览分钟（与松手落库值完全一致）。
    static func dragSession(
        longPressSucceeded: Bool,
        translation: CGSize?,
        startMinute: Int,
        hourHeight: CGFloat
    ) -> SinglePointDragSession {
        guard longPressSucceeded else { return SinglePointDragSession() }
        var session = SinglePointDragSession()
        session.isArmed = true
        guard let translation else { return session }
        let minute = snappedMinute(
            startMinute: startMinute,
            translation: translation.height,
            hourHeight: hourHeight
        )
        session.previewMinute = minute
        session.minuteDelta = minute - startMinute
        session.previewTranslation = CGFloat(minute - startMinute) / 60 * hourHeight
        return session
    }

    /// 把日期保留年月日、只改时/分（秒归零），用于把单点计划持久化到预览时刻。
    static func movedDate(_ date: Date, toMinute minute: Int, calendar: Calendar = .current) -> Date {
        let cal = calendar.date(
            bySettingHour: minute / 60,
            minute: minute % 60,
            second: 0,
            of: date
        )
        return cal ?? date
    }
}

private struct PlanBlockCard: View {
    @Environment(\.managedObjectContext) private var context
    /// @ObservedObject：setSchedule / isDone 原地修改时块几何与样式立即重渲染，
    /// 不必等 @FetchRequest 的通知把整页重算
    @ObservedObject var item: PlanItem

    let lane: Int
    let laneCount: Int
    let originX: CGFloat
    let columnWidth: CGFloat
    let hourHeight: CGFloat
    let onEdit: () -> Void

    /// 长按达标后的手势会话（@State：UIKit 识别器/定时器回调可直接写；
    /// 结束/取消由 handleGestureEnded / handleGestureReset 显式复位，高亮与预览不残留）
    @State private var dragSession = PlanBlockDragSession()

    /// 整块拖动中的连续位移预览（点）：拖动跟手，松手才按 5 分钟吸附写库
    private var moveTranslation: CGFloat { dragSession.moveTranslation }
    /// 拖动中按 5 分钟吸附的增量（分钟），用于块内时间文字与松手换算
    private var moveMinutes: Int { dragSession.moveMinutes }
    /// 拖底边改时长的连续高度预览（点）
    private var resizeTranslation: CGFloat { dragSession.resizeTranslation }
    /// 拖底边按 5 分钟吸附的增量（分钟）
    private var resizeMinutes: Int { dragSession.resizeMinutes }

    private var startMinute: Int {
        max(0, min(1439, item.startMinuteResolved))
    }

    private var baseEndMinute: Int {
        // PlanBlockCard 已排计划按 1 分钟下限读回：startMinute 原始字段存在时以 endMinute 原值为准，
        // 避免拖动落库的 1 分钟块被旧的 min-5 兜底撑成 5 分钟；仍夹在 start+1…1440
        let rawEnd: Int
        if item.startMinute >= 0 {
            rawEnd = Int(item.endMinute)
        } else {
            rawEnd = item.endMinuteResolved
        }
        return min(1440, max(startMinute + PlanBlockDragPolicy.minDurationMinutes, rawEnd))
    }

    private var durationMinutes: Int {
        max(PlanBlockDragPolicy.minDurationMinutes, baseEndMinute - startMinute)
    }

    private var realHeight: CGFloat {
        CGFloat(durationMinutes) / 60 * hourHeight
    }

    private var previewStart: Int {
        max(0, min(1440 - durationMinutes, startMinute + moveMinutes))
    }

    private var previewEnd: Int {
        max(previewStart + PlanBlockDragPolicy.minDurationMinutes,
            min(1440, previewStart + durationMinutes + resizeMinutes))
    }

    private var previewHeight: CGFloat {
        max(PlanBlockDragPolicy.minimumVisualHeight(hourHeight: hourHeight),
            realHeight + resizeTranslation - 1.5)
    }

    /// 1 分钟块视觉约 1pt；手势层用至少 26pt 的热区接住长按，不把块高强制拉长
    private var hitHeight: CGFloat {
        PlanBlockDragPolicy.hitHeight(visualHeight: previewHeight)
    }

    private var laneWidth: CGFloat {
        max(28, (columnWidth - 2) / CGFloat(max(1, laneCount)))
    }

    private var blockWidth: CGFloat {
        max(22, laneWidth - 2)
    }

    private var baseY: CGFloat {
        // 23:5x 开始的块按真实高度会越过时间轴底部被裁成一条细线：按真实高度上夹到可见区域
        // （用 realHeight 而不是 previewHeight，拖动拉伸时块顶不会跟着动）
        let raw = CGFloat(startMinute) / 60 * hourHeight
        let visualHeight = max(PlanBlockDragPolicy.minimumVisualHeight(hourHeight: hourHeight), realHeight)
        return min(raw, BoardMetrics.totalHeight - visualHeight)
    }

    var body: some View {
        content
            .frame(width: blockWidth, height: previewHeight, alignment: .topLeading)
            .background(blockBackground)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                // 不用 SwiftUI sequenced 手势：它的 updating 在手指停住时不会回调，
                // 长按达标也不会出高亮。UIKit 长按识别器在阈值到达即进入 .began，
                // 回调 onBegan 立即把 isArmed 置真；同一次触摸的后续移动继续走 onChanged。
                // 1 分钟块视觉约 1pt，覆盖层扩到 hitHeight（至少 26pt）并上下居中，
                // 这样紧贴 00:00 / 24:00 的块也有一半热区落在可见区域内，长按可命中。
                PlanBlockGestureOverlay(
                    onBegan: handleGestureBegan,
                    onChanged: handleGestureChanged,
                    onEnded: handleGestureEnded,
                    onReset: handleGestureReset,
                    onTap: onEdit
                )
                .frame(width: blockWidth, height: hitHeight, alignment: .center)
                .accessibilityHidden(true)
            }
            .opacity(item.isDone ? 0.6 : 1)
            .scaleEffect(dragSession.isArmed ? 1.04 : 1)
            .animation(.easeOut(duration: 0.12), value: dragSession.isArmed)
            .onChange(of: dragSession.isArmed) { _, armed in
                if armed { Haptics.light() }
            }
            .offset(x: originX + CGFloat(lane) * laneWidth,
                    y: baseY + moveTranslation)
            .zIndex(dragSession.isArmed || moveTranslation != 0 || resizeTranslation != 0 ? 100 : Double(lane))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(item.text)，\(Fmt.minuteRange(previewStart, previewEnd))")
            .accessibilityHint("轻点编辑，长按后拖动调整时间，拖底边调整时长")
            .accessibilityAction { onEdit() }
    }

    @ViewBuilder
    private var content: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(item.text)
                .font(.footnote.weight(.medium))
                .foregroundStyle(item.isDone ? Color.secondary : Color.primary)
                .strikethrough(item.isDone, color: .secondary)
                .lineLimit(realHeight >= 30 ? 2 : 1)
                .minimumScaleFactor(0.8)
            if realHeight >= 30 {
                Text(Fmt.minuteRange(previewStart, previewEnd))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var blockBackground: some View {
        let armed = dragSession.isArmed
        return RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(
                item.isDone
                    ? Color.secondary.opacity(armed ? 0.30 : 0.10)
                    : Color.accentColor.opacity(armed ? 0.36 : 0.14)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        item.isDone
                            ? Color.secondary.opacity(armed ? 0.95 : 0.22)
                            : Color.accentColor.opacity(armed ? 1.0 : 0.30),
                        lineWidth: armed ? 2 : 0.8
                    )
            )
            .shadow(color: armed ? Color.accentColor.opacity(0.45) : .clear,
                    radius: armed ? 6 : 0)
    }

    // MARK: 手势

    /// 长按阈值到达（手指原地不动也算）：仅置 armed 高亮，此时还没有位移预览。
    private func handleGestureBegan(_: CGFloat) {
        dragSession = makeDragSession(
            longPressSucceeded: true,
            dragStartY: nil,
            translation: nil
        )
    }

    /// 长按达标后同一次触摸继续移动：按按下位置决定整块移动/底边拉伸并预览。
    private func handleGestureChanged(_ startY: CGFloat, _ translation: CGSize) {
        dragSession = makeDragSession(
            longPressSucceeded: true,
            dragStartY: startY,
            translation: translation
        )
    }

    /// 松手：按最终位移吸附写库，并清空高亮与预览。
    private func handleGestureEnded(_ startY: CGFloat, _ translation: CGSize) {
        let session = makeDragSession(
            longPressSucceeded: true,
            dragStartY: startY,
            translation: translation
        )
        dragSession = PlanBlockDragSession()
        commitDrag(session)
    }

    /// 长按后原地松手 / 系统取消：只复位高亮与预览，不写库也不触发编辑。
    private func handleGestureReset() {
        dragSession = PlanBlockDragSession()
    }

    private func makeDragSession(
        longPressSucceeded: Bool,
        dragStartY: CGFloat?,
        translation: CGSize?
    ) -> PlanBlockDragSession {
        PlanBlockDragPolicy.dragSession(
            longPressSucceeded: longPressSucceeded,
            dragStartLocationY: dragStartY,
            translation: translation,
            startMinute: startMinute,
            durationMinutes: durationMinutes,
            baseEndMinute: baseEndMinute,
            hourHeight: hourHeight,
            realHeight: realHeight
        )
    }

    private func commitDrag(_ session: PlanBlockDragSession) {
        guard let mode = session.mode else { return }
        // 云同步可能已删除这条计划：对象脱离 context 后写入会被静默丢弃
        guard item.managedObjectContext != nil else { return }
        switch mode {
        case .move:
            let shift = session.moveMinutes
            guard shift != 0 else { return }
            let newStart = max(0, min(1440 - durationMinutes, startMinute + shift))
            let clamped = PlanBlockDragPolicy.clampedSchedule(
                startMinute: newStart,
                endMinute: newStart + durationMinutes
            )
            applySchedule(startMinute: clamped.start, endMinute: clamped.end)
            LTData.save(context)
            Haptics.light()
        case .resize:
            let delta = session.resizeMinutes
            guard delta != 0 else { return }
            let newEnd = max(startMinute + PlanBlockDragPolicy.minDurationMinutes,
                             min(1440, baseEndMinute + delta))
            let clamped = PlanBlockDragPolicy.clampedSchedule(
                startMinute: startMinute,
                endMinute: newEnd
            )
            applySchedule(startMinute: clamped.start, endMinute: clamped.end)
            LTData.save(context)
            Haptics.light()
        }
    }

    /// PlanBlockCard 拖动落库：直接写入同一组字段，但下限用 1 分钟。
    /// 不能走 PlanItem.setSchedule：它把 start 夹到 1435、end 至少 start+5，
    /// 会把刚拖出来的 1 分钟块撑回 5 分钟，1439 的单分钟块也会被推回 1435。
    private func applySchedule(startMinute: Int, endMinute: Int) {
        let clamped = PlanBlockDragPolicy.clampedSchedule(
            startMinute: startMinute,
            endMinute: endMinute
        )
        item.startMinute = Int16(clamped.start)
        item.endMinute = Int16(clamped.end)
        item.hour = Int16(clamped.start / 60)
    }
}

// MARK: - 提醒事项块（黄色，不显示时间范围）

private struct TodoBlockCard: View {
    @Environment(\.managedObjectContext) private var context
    @ObservedObject var todo: TodoItem
    /// 当天分钟数（决定纵向位置）
    let minute: Int
    let lane: Int
    let laneCount: Int
    let originX: CGFloat
    let columnWidth: CGFloat
    let hourHeight: CGFloat
    /// 拖动预览分钟（nil = 结束/取消，清掉左侧时间提示）
    let onPreviewMinute: ((Int?) -> Void)?
    let onEdit: () -> Void

    /// 单体计划拖动会话（@State：UIKit 回调直接写；结束/取消显式复位）
    @State private var dragSession = SinglePointDragSession()

    private var laneWidth: CGFloat {
        max(28, (columnWidth - 2) / CGFloat(max(1, laneCount)))
    }

    private var blockWidth: CGFloat {
        max(22, laneWidth - 2)
    }

    /// 预览时按吸附后的时刻移动块；未拖动时用原时刻
    private var previewMinute: Int {
        dragSession.previewMinute ?? minute
    }

    /// 23:5x 的块按固定 26pt 高会超出时间轴底部被裁掉，纵向上夹到可见区域内
    private var blockY: CGFloat {
        min(CGFloat(min(max(0, previewMinute), 1439)) / 60 * hourHeight,
            hourHeight * 24 - 26)
    }

    var body: some View {
        let armed = dragSession.isArmed
        Text(todo.title)
            .font(.footnote.weight(.medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 5)
            .frame(width: blockWidth, height: 26, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(uiColor: .systemYellow).opacity(armed ? 0.48 : 0.32))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        Color(uiColor: .systemYellow).opacity(armed ? 1.0 : 0.85),
                        lineWidth: armed ? 2 : 0.8
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                // 与蓝色计划块同一套 UIKit 长按识别器：轻点编辑，长按达标后同一次触摸拖动；
                // 单点计划只有时刻可移动：SinglePointDragPolicy.snapMinutes = 15 分钟吸附，没有 resize。
                PlanBlockGestureOverlay(
                    onBegan: handleGestureBegan,
                    onChanged: handleGestureChanged,
                    onEnded: handleGestureEnded,
                    onReset: handleGestureReset,
                    onTap: onEdit
                )
                .frame(width: blockWidth, height: 26, alignment: .center)
                .accessibilityHidden(true)
            }
            .scaleEffect(armed ? 1.04 : 1)
            .animation(.easeOut(duration: 0.12), value: armed)
            .onChange(of: dragSession.isArmed) { _, newArmed in
                if newArmed { Haptics.light() }
            }
            .offset(x: originX + CGFloat(lane) * laneWidth, y: blockY)
            .zIndex(armed || dragSession.previewMinute != nil ? 100 : Double(lane))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                dragSession.previewMinute.map { "提醒事项，\(todo.title)，\(Fmt.minuteLabel($0))" }
                    ?? "提醒事项，\(todo.title)"
            )
            .accessibilityHint("轻点编辑，长按后拖动调整时间")
            .accessibilityAction { onEdit() }
    }

    // MARK: 手势

    private func handleGestureBegan(_: CGFloat) {
        dragSession = makeDragSession(translation: nil)
    }

    private func handleGestureChanged(_: CGFloat, _ translation: CGSize) {
        let session = makeDragSession(translation: translation)
        dragSession = session
        onPreviewMinute?(session.previewMinute)
    }

    private func handleGestureEnded(_: CGFloat, _ translation: CGSize) {
        let session = makeDragSession(translation: translation)
        dragSession = SinglePointDragSession()
        onPreviewMinute?(nil)
        commitDrag(session)
    }

    private func handleGestureReset() {
        dragSession = SinglePointDragSession()
        onPreviewMinute?(nil)
    }

    private func makeDragSession(translation: CGSize?) -> SinglePointDragSession {
        SinglePointDragPolicy.dragSession(
            longPressSucceeded: true,
            translation: translation,
            startMinute: minute,
            hourHeight: hourHeight
        )
    }

    /// 松手持久化：与左侧提示/块预览用的是同一个 session.previewMinute，保证显示与落库一致。
    private func commitDrag(_ session: SinglePointDragSession) {
        guard let newMinute = session.previewMinute, newMinute != minute else { return }
        // 云同步可能已删除这条待办：对象脱离 context 后写入会被静默丢弃
        guard todo.managedObjectContext != nil, let due = todo.dueDate else { return }
        if let rule = todo.repeatRule, rule.hasPrefix("hour:"), let last = todo.lastDoneDate {
            // 小时循环的下一轮从上次完成时刻滚动：等量平移锚点，钟点随预览移动
            todo.lastDoneDate = last.addingTimeInterval(TimeInterval(session.minuteDelta) * 60)
        } else if todo.isSkipAfterEnd, let last = todo.lastDoneDate {
            todo.lastDoneDate = SinglePointDragPolicy.movedDate(last, toMinute: newMinute)
        } else {
            todo.dueDate = SinglePointDragPolicy.movedDate(due, toMinute: newMinute)
        }
        LTData.save(context)
        Haptics.light()
    }
}

// MARK: - 时间轴计划块手势（UIKit：阈值到达即回调 .began，不依赖拖动更新）

/// UIKit 一侧只负责「触摸生命周期 + 精确定时」；阶段判定交给纯状态机 PlanBlockGestureTracker。
/// 用自定义 UIGestureRecognizer 而不是 SwiftUI `LongPressGesture.sequenced(before:)`：
/// 后者在手指未移动时不会调用 updating，长按达标后也没有可用的零位移 drag 值。
private final class PlanBlockPressDragRecognizer: UIGestureRecognizer {
    var onBegan: ((CGFloat) -> Void)?
    var onChanged: ((CGFloat, CGSize) -> Void)?
    var onEnded: ((CGFloat, CGSize) -> Void)?
    var onReset: (() -> Void)?
    var onTap: (() -> Void)?
    /// 开始识别前再确认一次：外层列表正在滚动时不能抢成长按（普通纵滑优先）
    var canBegin: (() -> Bool)?

    private var tracker = PlanBlockGestureTracker()
    private var armWorkItem: DispatchWorkItem?
    private var touchStartTime: TimeInterval = 0
    private var isTrackingTouch = false
    private var trackedTouch: UITouch?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        // 拖动中再加一指（另一只手指/手掌误触）不能把当前手势打断
        guard !isTrackingTouch else { return }
        guard touches.count == 1, let touch = touches.first, let view else {
            state = .failed
            return
        }
        isTrackingTouch = true
        trackedTouch = touch
        touchStartTime = CACurrentMediaTime()
        tracker = PlanBlockGestureTracker()
        guard tracker.began(
            localPoint: touch.location(in: view),
            windowPoint: touch.location(in: nil)
        ) else {
            isTrackingTouch = false
            trackedTouch = nil
            state = .failed
            return
        }
        scheduleArm(after: PlanBlockDragPolicy.longPressDuration)
    }

    private func trackedTouch(in touches: Set<UITouch>) -> UITouch? {
        guard let tracked = trackedTouch, touches.contains(where: { $0 === tracked }) else { return nil }
        return tracked
    }

    private func scheduleArm(after delay: TimeInterval) {
        armWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.armIfReady() }
        armWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// 定时器到点：不要求任何位移/事件，直接按阈值判定 armed 并回调高亮。
    private func armIfReady() {
        guard isTrackingTouch, state == .possible else { return }
        let elapsed = CACurrentMediaTime() - touchStartTime
        guard tracker.armIfReady(elapsed: elapsed) else {
            if tracker.phase == .holding {
                scheduleArm(after: max(0.001, PlanBlockDragPolicy.longPressDuration - elapsed))
            } else if tracker.phase == .failed {
                cancelArm()
                isTrackingTouch = false
                state = .failed
            }
            return
        }
        if canBegin?() == false {
            cancelArm()
            tracker.reset()
            isTrackingTouch = false
            state = .failed
            return
        }
        state = .began
        onBegan?(tracker.startLocalY)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard isTrackingTouch, let touch = trackedTouch(in: touches) else { return }
        switch tracker.moved(windowPoint: touch.location(in: nil)) {
        case .none:
            break
        case .failed:
            cancelArm()
            isTrackingTouch = false
            trackedTouch = nil
            state = .failed
        case .dragging(let startY, let translation):
            if state == .began { state = .changed }
            onChanged?(startY, translation)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard isTrackingTouch, let touch = trackedTouch(in: touches) else { return }
        cancelArm()
        isTrackingTouch = false
        trackedTouch = nil
        let elapsed = CACurrentMediaTime() - touchStartTime
        switch tracker.ended(windowPoint: touch.location(in: nil), elapsed: elapsed) {
        case .tap:
            state = .failed
            onTap?()
        case .commit(let startY, let translation):
            state = .ended
            onEnded?(startY, translation)
        case .noop:
            // armed 后原地松手是 .began → .ended；定时器迟到时仍 .possible → .failed
            if state == .began || state == .changed {
                state = .ended
            } else {
                state = .failed
            }
            onReset?()
        case .none:
            state = .failed
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        guard isTrackingTouch, trackedTouch(in: touches) != nil else { return }
        cancelArm()
        isTrackingTouch = false
        trackedTouch = nil
        let wasActive = tracker.cancelled()
        if wasActive {
            state = .cancelled
            onReset?()
        } else {
            state = .failed
        }
    }

    override func reset() {
        super.reset()
        cancelArm()
        isTrackingTouch = false
        trackedTouch = nil
        tracker.reset()
    }

    private func cancelArm() {
        armWorkItem?.cancel()
        armWorkItem = nil
    }
}

/// 覆盖在计划块上的透明 UIKit 手势层：和 SwiftUI 手势相比，它能精确给出
/// 「阈值到达（.began）」「拖动中（.changed）」「松手/取消」三个时点，
/// 并通过 delegate 与上层 List 的滚动 pan 共存；长按达标后才锁住外层滚动。
private struct PlanBlockGestureOverlay: UIViewRepresentable {
    let onBegan: (CGFloat) -> Void
    let onChanged: (CGFloat, CGSize) -> Void
    let onEnded: (CGFloat, CGSize) -> Void
    let onReset: () -> Void
    let onTap: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isUserInteractionEnabled = true
        view.isAccessibilityElement = false
        let recognizer = PlanBlockPressDragRecognizer()
        recognizer.delegate = context.coordinator
        recognizer.cancelsTouchesInView = false
        let coordinator = context.coordinator
        recognizer.onBegan = { [weak coordinator, weak view] startY in
            guard let coordinator, let view else { return }
            coordinator.handleBegan(startY, in: view)
        }
        recognizer.onChanged = { [weak coordinator] startY, translation in
            coordinator?.parent.onChanged(startY, translation)
        }
        recognizer.onEnded = { [weak coordinator] startY, translation in
            guard let coordinator else { return }
            coordinator.unlockScroll()
            coordinator.parent.onEnded(startY, translation)
        }
        recognizer.onReset = { [weak coordinator] in
            guard let coordinator else { return }
            coordinator.unlockScroll()
            coordinator.parent.onReset()
        }
        recognizer.onTap = { [weak coordinator] in
            coordinator?.parent.onTap()
        }
        recognizer.canBegin = { [weak coordinator, weak view] in
            guard let coordinator, let view else { return false }
            return !coordinator.isEnclosingScrollViewDragging(view)
        }
        view.addGestureRecognizer(recognizer)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.tearDown()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: PlanBlockGestureOverlay
        private weak var lockedScrollView: UIScrollView?
        private var didDisableScroll = false

        init(_ parent: PlanBlockGestureOverlay) {
            self.parent = parent
        }

        func handleBegan(_ startY: CGFloat, in view: UIView) {
            lockScroll(from: view)
            parent.onBegan(startY)
        }

        func unlockScroll() {
            if didDisableScroll {
                lockedScrollView?.isScrollEnabled = true
            }
            lockedScrollView = nil
            didDisableScroll = false
        }

        func tearDown() {
            unlockScroll()
        }

        func isEnclosingScrollViewDragging(_ view: UIView) -> Bool {
            guard let scroll = enclosingScrollView(of: view) else { return false }
            return scroll.isDragging || scroll.isDecelerating
        }

        private func lockScroll(from view: UIView) {
            guard lockedScrollView == nil, let scroll = enclosingScrollView(of: view) else { return }
            lockedScrollView = scroll
            didDisableScroll = scroll.isScrollEnabled
            if scroll.isScrollEnabled {
                scroll.isScrollEnabled = false
            }
        }

        private func enclosingScrollView(of view: UIView) -> UIScrollView? {
            var current: UIView? = view
            while let candidate = current {
                if let scroll = candidate as? UIScrollView { return scroll }
                current = candidate.superview
            }
            return nil
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // 长按前不能挡住外层 List 的滚动 pan；阈值到达后 lockScroll 会禁用滚动，
            // 所以拖动阶段 pan 不会再抢。
            otherGestureRecognizer is UIPanGestureRecognizer
                || otherGestureRecognizer.view is UIScrollView
        }
    }
}

// MARK: - 计划编辑策略 / 删除（仅时间线 i 入口启用）

// >>> PlanInfoActions
/// 计划编辑保存时的时段策略：
/// - 时间线 i 入口打开未排计划（preservesUnscheduled = true）且未打开「安排时段」时，
///   仅改文字/日期也保持未排时段，绝不自动排时间；
/// - 「修改时段…」等原有入口（preservesUnscheduled = false）与新建计划仍按原行为写入时段。
enum PlanEditSchedulePolicy {
    enum Action: Equatable {
        case preserveUnscheduled
        case set(startMinute: Int, endMinute: Int)
    }

    static func action(
        existingIsScheduled: Bool?,
        preservesUnscheduled: Bool,
        scheduleEnabled: Bool,
        startMinute: Int,
        endMinute: Int
    ) -> Action {
        if existingIsScheduled == false, preservesUnscheduled, !scheduleEnabled {
            return .preserveUnscheduled
        }
        return .set(startMinute: startMinute, endMinute: endMinute)
    }
}

/// 删除整条计划对象（不是 clearSchedule 只移除时间安排），随后保存。
/// remove/save 可注入以便独立测试验证删除的是整条对象且顺序正确。
enum PlanDeleteAction {
    @discardableResult
    static func run(
        _ item: PlanItem,
        in context: NSManagedObjectContext,
        remove: (PlanItem, NSManagedObjectContext) -> Void = { item, ctx in ctx.delete(item) },
        save: (NSManagedObjectContext) -> Void = { ctx in LTData.save(ctx) }
    ) -> Bool {
        guard !item.isDeleted, item.managedObjectContext != nil else { return false }
        remove(item, context)
        save(context)
        return true
    }
}
// <<< PlanInfoActions

// >>> PlanPointRowEditPolicy
/// 计划要点行点击策略（日页 #6）：
/// - 日页 unscheduledRows 开启 editsOnRowTap 后，点圆圈右边的白色行打开该条编辑；
/// - 时间线今日计划卡等旧入口不开启，点行仍是切换完成；
/// - 左侧圆圈是独立按钮，永远只切换完成，不弹编辑面板。
enum PlanPointRowTapAction: Equatable {
    case toggleDone
    case editPlan
}

enum PlanPointRowEditPolicy {
    static func rowTap(editsOnRowTap: Bool) -> PlanPointRowTapAction {
        editsOnRowTap ? .editPlan : .toggleDone
    }

    static func circleTap() -> PlanPointRowTapAction {
        .toggleDone
    }

    /// 日页行编辑复用时间线 ⓘ 的保持未排模式：未排计划仅改文字/日期不会自动排时间
    static func preservesUnscheduled(isScheduled: Bool) -> Bool {
        !isScheduled
    }

    /// 日页行点击编辑不启用删除（删除仍只从时间线 ⓘ 入口二次确认）
    static func allowsDelete() -> Bool {
        false
    }
}
// <<< PlanPointRowEditPolicy

// MARK: - 要点行

struct PlanPointRow: View {
    @Environment(\.managedObjectContext) private var context
    /// @ObservedObject：isDone 原地修改时行要立即重渲染。
    /// 用 `let item` 时 @FetchRequest 只在增删时通知，勾选后圆点/划线要等整页重算才变（时间线卡片上尤其明显）。
    @ObservedObject var item: PlanItem
    var showsHour: Bool = false
    /// 时间线里只读展示时传 false：长按菜单不出现「安排时间」（那里没有排时段的面板）
    var allowsSchedule: Bool = true
    /// 仅时间线计划卡传 true：行尾显示 ⓘ 编辑按钮（复用计划编辑器，可确认删除）；其它页面保持原样
    var allowsInfoEdit: Bool = false
    /// 日计划页要点行传 true：点圆圈右边的白色行打开该条编辑；左侧圆圈仍是独立完成按钮。
    /// 默认 false 保持时间线卡等旧入口「点整行切换完成」的原交互。
    var editsOnRowTap: Bool = false
    /// 勾选/取消完成后的回调。放在 `onSchedule` 之前：日页仍用尾随闭包传 `onSchedule`，
    /// 若把它排在最后，尾随闭包会误绑到这个可选回调上。
    /// 为什么需要它：行内用 @ObservedObject 只重绘本行，父视图里算的「已完成/总数」
    /// （时间线计划卡、日页顶部「计划 x/y」）不会因此失效——必须由父视图自己 +1 刷新令牌。
    var onDoneChange: () -> Void = {}
    let onSchedule: () -> Void

    /// 「修改日期」面板：点菜单时先按当前日期初始化选中值
    @State private var moveDate = Date()
    /// 行内面板路由：同一个 View 上挂两个 `.sheet` 会被 SwiftUI 吞掉（只认第一个），
    /// 所以「修改日期」与「修改时段」合并成一个 `.sheet(item:)`，按这个枚举分发。
    @State private var rowSheet: PlanRowSheet?
    /// 本次呈现的是哪个分支的快照：`onDismiss` 触发时 `rowSheet` 已被系统置空，
    /// 只有靠这份快照才能区分「改日期」（onDismiss 里落库）与「改时段」（绝不落库）。
    @State private var presentedRoute: PlanRowSheet?
    /// 保存时先只挂起目标日、收起面板；真正落库放到 onDismiss，
    /// 保证 sheet 关完、承载它的行才因改日期离开本页
    @State private var pendingMoveDay: Date?

    /// 行内面板类型：只做路由，具体内容由 `.sheet(item:)` 分发。
    /// 「修改时段」的编辑目标**随条目一起携带**——它只在这个 View 的生命周期里短暂存在，
    /// 不能另存 `@State`：时间线卡片里这行会被重建/重算，独立状态可能属于另一个实例，
    /// 求值时目标为 nil 就只剩一个没有内容的空 sheet。
    private enum PlanRowSheet: Identifiable {
        case date
        case block(PlanEditorTarget)

        var id: String {
            switch self {
            case .date: return "date"
            case .block: return "block"
            }
        }
    }

    var body: some View {
        Group {
            if editsOnRowTap {
                editableRow
            } else {
                legacyRow
            }
        }
        .contextMenu {
            // 日页与时间线页共用这一行：两处都能改时段、改日期。
            // 「修改时段…」放在最前，且不受 allowsSchedule 影响：时间线卡只是隐藏旧的
            // 「安排时间」入口（那里没有排时段的面板），不该屏蔽这个新入口
            Button {
                // 与「修改日期」同一套延迟机制：菜单动作里先算好编辑目标（含默认起点），
                // 收起动画结束后的下一帧再置位弹面板，避免 sheet 被 contextMenu 收起吞掉。
                // 只跳一个主线程 runloop（不再用固定 250ms）：置位随下一帧提交，
                // 既避开菜单收起的同一事务，又不给行被回收留出可静默丢失置位的窗口
                //
                // 显式互斥（审查 P2-2）：两个分支共用一个 onDismiss，pendingMoveDay 是唯一的跨分支通道。
                // 若改日期那次 onDismiss 因行被移除而未触发，残留的目标日会被本面板收起时静默落库。
                // 这里先清掉它，把「时段分支不带改日期残留」从约定变成显式保证。
                //
                // 编辑目标（含默认起点）与路由条目一起算好、一起塞进 `rowSheet`：
                // 目标不再是独立状态，就没有「路由到了、目标却是 nil」的窗口
                let target = PlanEditorTarget(
                    date: item.date ?? LTData.startOfDay(Date()),
                    existing: item,
                    // 已排：从原开始时刻起改；未排：默认当前整点开始，时长沿用编辑器的 60 分钟
                    defaultStart: item.isScheduled ? item.startMinuteResolved : currentHourMinute
                )
                pendingMoveDay = nil
                DispatchQueue.main.async {
                    presentedRoute = .block(target)
                    rowSheet = .block(target)
                }
            } label: {
                Label("修改时段…", systemImage: "calendar.badge.clock")
            }
            Button {
                // 上下文菜单收起后再弹面板：菜单动作里同步弹 sheet 会被收起动画吞掉。
                // 只跳一个主线程 runloop（不再用固定 250ms）：置位随下一帧提交，
                // 既避开菜单收起的同一事务，又不给行被回收留出可静默丢失置位的窗口
                moveDate = LTData.startOfDay(item.date ?? Date())
                DispatchQueue.main.async {
                    presentedRoute = .date
                    rowSheet = .date
                }
            } label: {
                Label("修改日期", systemImage: "calendar")
            }
            if allowsSchedule {
                Button {
                    onSchedule()
                } label: {
                    Label(showsHour ? "改时间" : "安排时间", systemImage: "clock")
                }
            }
            Button {
                guard item.managedObjectContext != nil else { return }
                item.isDone.toggle()
                LTData.save(context)
                onDoneChange()   // 菜单勾选与点行同一口径：父视图计数要刷新
            } label: {
                Label(item.isDone ? "标记未完成" : "标记完成", systemImage: "circle")
            }
        }
        // 一个视图只挂这一个 `.sheet`：改日期 / 改时段都从这里分发（挂两个会被 SwiftUI 吞掉）。
        // onDismiss 只在面板真的收起后触发：改日期分支的落库仍放在这里，时序与原来一致
        .sheet(item: $rowSheet, onDismiss: handleRowSheetDismiss) { sheet in
            switch sheet {
            case .date:
                NavigationStack {
                    Form {
                        Section {
                            DatePicker("日期", selection: $moveDate, displayedComponents: .date)
                        } footer: {
                            if item.isScheduled {
                                Text("已排时段会原样保留（\(Fmt.minuteRange(item.startMinuteResolved, item.endMinuteResolved))），只改它属于哪一天。")
                            } else {
                                Text("计划会移到所选日期，仍留在未安排时段的列表里。")
                            }
                        }
                    }
                    .navigationTitle("修改日期")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("取消") { rowSheet = nil }
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("保存") { moveToDate() }
                                .fontWeight(.semibold)
                        }
                    }
                }
            case .block(let target):
                // 编辑目标随条目一起来到这里，不需要额外的状态兜底：
                // 面板内容与路由是同一份值，时间线卡里这行被重算时也拿得到目标
                PlanBlockEditor(target: target)
            }
        }
    }

    /// 旧入口（时间线今日计划卡等）：点整行切换完成，保持原交互
    private var legacyRow: some View {
        HStack(spacing: 10) {
            CompletionCircle(done: item.isDone, size: 21)
                .onTapGesture { toggleDone() }
            rowDetails
        }
        .contentShape(Rectangle())
        .onTapGesture { handleRowTap() }
    }

    /// 日计划页要点行：左侧圆圈是独立按钮只切换完成；
    /// 圆圈右边一直到白底卡片右缘（含原右侧 List inset，用内部 padding 还原）都是编辑命中区。
    private var editableRow: some View {
        HStack(spacing: 0) {
            Button(action: toggleDone) {
                CompletionCircle(done: item.isDone, size: 21)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.isDone ? "标记未完成" : "标记完成")
            .padding(.leading, 16)
            .padding(.vertical, 11)

            rowDetails
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 10)
                .padding(.trailing, 16)
                .padding(.vertical, 11)
                .contentShape(Rectangle())
                .onTapGesture { handleRowTap() }
        }
    }

    /// 文字 + 右侧徽标 / ⓘ 按钮（两种行模式共用）
    private var rowDetails: some View {
        HStack(spacing: 10) {
            Text(item.text)
                .strikethrough(item.isDone, color: .secondary)
                .foregroundStyle(item.isDone ? .secondary : .primary)
            Spacer(minLength: 4)
            // showsHour 是「这个上下文要显示时刻」的开关；再用 item.isScheduled 兜底：
            // 行内改完时段后本条立即有徽标，不必等父视图（时间线卡）自己重算 showsHour
            if showsHour || item.isScheduled {
                Button(action: onSchedule) {
                    Text(item.isScheduled
                         ? Fmt.minuteRange(item.startMinuteResolved, item.endMinuteResolved)
                         : "")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color(uiColor: .tertiarySystemFill)))
                }
                .buttonStyle(.plain)
            }
            if allowsInfoEdit {
                // Button 自带手势优先于行上的 onTapGesture，点 ⓘ 不会误勾选完成
                Button {
                    let target = PlanEditorTarget(
                        date: item.date ?? LTData.startOfDay(Date()),
                        existing: item,
                        defaultStart: item.isScheduled ? item.startMinuteResolved : currentHourMinute,
                        allowsDelete: true,
                        preservesUnscheduled: !item.isScheduled
                    )
                    pendingMoveDay = nil
                    DispatchQueue.main.async {
                        presentedRoute = .block(target)
                        rowSheet = .block(target)
                    }
                } label: {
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
    }

    /// 行点击统一路由：旧入口切换完成；日页开启行编辑后打开该条编辑
    private func handleRowTap() {
        switch PlanPointRowEditPolicy.rowTap(editsOnRowTap: editsOnRowTap) {
        case .toggleDone:
            toggleDone()
        case .editPlan:
            openEditor()
        }
    }

    private func toggleDone() {
        // 行内对象可能已被同步/清空删除，脱离 context 后写入会静默丢失
        guard item.managedObjectContext != nil else { return }
        item.isDone.toggle()
        LTData.save(context)
        onDoneChange()   // 通知父视图：卡头/摘要栏的完成计数要跟着重算
        Haptics.light()
    }

    /// 日页行点击编辑：复用时间线 ⓘ 的保持未排口径（未排仅改文字不排时间），但不启用删除
    private func openEditor() {
        let target = PlanEditorTarget(
            date: item.date ?? LTData.startOfDay(Date()),
            existing: item,
            defaultStart: item.isScheduled ? item.startMinuteResolved : currentHourMinute,
            allowsDelete: PlanPointRowEditPolicy.allowsDelete(),
            preservesUnscheduled: PlanPointRowEditPolicy.preservesUnscheduled(isScheduled: item.isScheduled)
        )
        pendingMoveDay = nil
        DispatchQueue.main.async {
            presentedRoute = .block(target)
            rowSheet = .block(target)
        }
    }

    /// 未排条目改时段的默认起点：当前整点（分钟数）。时长由 PlanBlockEditor 的
    /// 现有默认给（开始 + 60 分钟），这里不重复算
    private var currentHourMinute: Int {
        let comps = LTData.iso.dateComponents([.hour], from: Date())
        return (comps.hour ?? 0) * 60
    }

    /// 面板完全收起后的善后：改时段分支没有需要清理的临时状态（编辑目标已随 sheet 条目一起释放）；
    /// 改日期分支的目标日挂在 pendingMoveDay 上，落库仍交给 commitPendingMove（时序不变）。
    /// 用呈现时记下的 presentedRoute 区分分支：时段面板收起时绝不去碰 pendingMoveDay，
    /// 即便有历史残留也不会借这一次收起静默落库（审查 P2-2 的显式互斥）。
    private func handleRowSheetDismiss() {
        let route = presentedRoute
        presentedRoute = nil
        guard case .date? = route else { return }   // 时段分支：不触发 commitPendingMove
        commitPendingMove()
    }

    /// 只改 date：hour / startMinute / endMinute（时段）与完成态一律不动，
    /// 未排时段的条目保持未排，sortOrder 仅在目标日撞号时才顺延到末尾。
    /// 这里不直接写库：改日期会让这一行立刻离开本页数据（日页按天过滤、时间线按天过滤），
    /// 若和关闭 sheet 在同一事务里写 date，承载面板的行会先被销毁，sheet 时序未定义。
    /// 所以只挂起目标日并先收起面板，真正落库交给 onDismiss（commitPendingMove）。
    private func moveToDate() {
        // 云同步 / 清空可能已删掉这条：脱离 context 后写入会被静默丢弃
        guard item.managedObjectContext != nil else {
            rowSheet = nil
            return
        }
        let newDay = LTData.startOfDay(moveDate)
        if let current = item.date, LTData.isSameDay(current, newDay) {
            rowSheet = nil
            return
        }
        pendingMoveDay = newDay
        rowSheet = nil
    }

    /// 面板完全收起后才落库：此时行还在，写完 date 行才消失，不会再出现
    /// 「呈现 sheet 的视图随保存同一事务被移除」的时序问题。
    /// 取消 / 下滑关闭不会挂起目标日，这里直接返回。
    private func commitPendingMove() {
        guard let newDay = pendingMoveDay else { return }
        pendingMoveDay = nil
        // 面板开着这段时间里，云同步 / 清空也可能删掉了这条
        guard item.managedObjectContext != nil else { return }
        item.date = newDay
        item.sortOrder = item.sortOrderAfterMoving(to: newDay, in: context)
        LTData.save(context)
        Haptics.light()
    }
}

// MARK: - 计划块编辑器（分钟级、可新建 / 可改时间 / 可移除安排）

struct PlanEditorTarget: Identifiable {
    let id = UUID()
    let date: Date
    let existing: PlanItem?
    let defaultStart: Int
    /// 仅时间线计划行 ⓘ 入口为 true：编辑器显示「删除这条计划」并可二次确认
    let allowsDelete: Bool
    /// 与 allowsDelete 同入口：未排计划默认保持未排，仅改文字不自动排时间
    let preservesUnscheduled: Bool

    init(date: Date, existing: PlanItem?, defaultStart: Int,
         allowsDelete: Bool = false, preservesUnscheduled: Bool = false) {
        self.date = date
        self.existing = existing
        self.defaultStart = defaultStart
        self.allowsDelete = allowsDelete
        self.preservesUnscheduled = preservesUnscheduled
    }
}

struct PlanBlockEditor: View {
    @Environment(\.managedObjectContext) private var context
    @Environment(\.dismiss) private var dismiss

    let target: PlanEditorTarget

    @State private var text: String
    /// 这条计划属于哪一天（可改：时段只存分钟数，换日期不换时刻）
    @State private var dayDate: Date
    @State private var startDate: Date
    @State private var endDate: Date
    @FocusState private var focused: Bool
    /// 时间线 ⓘ 入口编辑未排计划时的「安排时段」开关：默认关，仅改文字不自动排时间
    @State private var scheduleEnabled: Bool
    @State private var confirmDelete = false

    init(target: PlanEditorTarget) {
        self.target = target
        // 已有条目用它自己的日期兜底：理论上等于 target.date，防止跨页复用时错天
        let day = LTData.startOfDay(target.existing?.date ?? target.date)
        var startMinute = max(0, min(1435, target.defaultStart))
        var endMinute = min(1440, startMinute + 60)
        if let existing = target.existing, existing.isScheduled {
            startMinute = max(0, min(1435, existing.startMinuteResolved))
            endMinute = max(startMinute + 5, min(1440, existing.endMinuteResolved))
        }
        _text = State(initialValue: target.existing?.text ?? "")
        _dayDate = State(initialValue: day)
        _startDate = State(initialValue: day.addingTimeInterval(TimeInterval(startMinute * 60)))
        _endDate = State(initialValue: day.addingTimeInterval(TimeInterval(endMinute * 60)))
        // 未排计划 + 时间线 ⓘ 入口：默认不排时段；其余原有入口都保持打开（按原行为排时段）
        let keepsUnscheduled = target.existing.map { !$0.isScheduled && target.preservesUnscheduled } ?? false
        _scheduleEnabled = State(initialValue: !keepsUnscheduled)
    }

    /// 时间线 ⓘ 入口编辑未排计划：可保持未排时段，不强制排时间
    private var canKeepUnscheduled: Bool {
        guard let existing = target.existing else { return false }
        return !existing.isScheduled && target.preservesUnscheduled
    }

    /// 开始时刻（分钟，0…1435；保存时留出至少 5 分钟给结束）
    private var startMinuteValue: Int {
        let comps = LTData.iso.dateComponents([.hour, .minute], from: startDate)
        return max(0, min(1435, (comps.hour ?? 0) * 60 + (comps.minute ?? 0)))
    }

    /// 结束时刻：picker 选到 00:00 视为当天 24:00（1440）
    private var endMinuteValue: Int {
        let comps = LTData.iso.dateComponents([.hour, .minute], from: endDate)
        let m = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        return m == 0 ? 1440 : m
    }

    private var durationMinutes: Int {
        max(5, endMinuteValue - startMinuteValue)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("这段时间要做什么…", text: $text, axis: .vertical)
                        .lineLimit(1...4)
                        .focused($focused)
                } header: {
                    Text("计划内容")
                } footer: {
                    if scheduleEnabled {
                        Text("会出现在 \(Fmt.fullDay(dayDate)) 的时间轴上。")
                    } else {
                        Text("会出现在 \(Fmt.fullDay(dayDate)) 的计划列表里，不安排具体时段。")
                    }
                }

                Section {
                    DatePicker("日期", selection: $dayDate, displayedComponents: .date)
                    if canKeepUnscheduled {
                        Toggle("安排时段", isOn: $scheduleEnabled)
                    }
                    if scheduleEnabled {
                        DatePicker("开始", selection: $startDate, displayedComponents: .hourAndMinute)
                        DatePicker("结束", selection: $endDate, displayedComponents: .hourAndMinute)
                    }
                } header: {
                    Text("日期与时段")
                } footer: {
                    if scheduleEnabled {
                        Text("时长 \(durationMinutes) 分钟")
                    } else {
                        Text("保持未排时段，仅修改内容不会自动安排时间。")
                    }
                }

                if let existing = target.existing, existing.isScheduled {
                    Section {
                        Button(role: .destructive) {
                            guard existing.managedObjectContext != nil else { dismiss(); return }
                            existing.clearSchedule()
                            LTData.save(context)
                            Haptics.light()
                            dismiss()
                        } label: {
                            Text("移除时间安排")
                        }
                    } footer: {
                        Text("计划会回到未安排时段列表，可随时再排时间。")
                    }
                }

                if target.allowsDelete, let existing = target.existing {
                    Section {
                        Button(role: .destructive) {
                            confirmDelete = true
                        } label: {
                            Label("删除这条计划", systemImage: "trash")
                                .foregroundStyle(.red)
                        }
                        .tint(.red)
                        .confirmationDialog(
                            "删除后无法恢复，确认删除？",
                            isPresented: $confirmDelete,
                            titleVisibility: .visible
                        ) {
                            Button("删除", role: .destructive) { deleteExisting(existing) }
                            Button("取消", role: .cancel) {}
                        }
                    } footer: {
                        Text("删除会移除整条计划，不只是移除时间安排。")
                    }
                }
            }
            .navigationTitle(target.allowsDelete ? "编辑计划" : "排计划")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") { save() }
                        .fontWeight(.semibold)
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { focused = true }
            .onChange(of: startDate) { _, newValue in
                // 开始时间越过结束时间时，把结束顺延到开始 + 5 分钟
                let comps = LTData.iso.dateComponents([.hour, .minute], from: newValue)
                let s = max(0, (comps.hour ?? 0) * 60 + (comps.minute ?? 0))
                if endMinuteValue < s + 5 {
                    endDate = date(forMinute: min(1440, s + 15))
                }
            }
            .onChange(of: endDate) { _, _ in
                if endMinuteValue < startMinuteValue + 5 {
                    endDate = date(forMinute: min(1440, startMinuteValue + 5))
                }
            }
        }
    }

    private func date(forMinute minute: Int) -> Date {
        let day = LTData.startOfDay(dayDate)
        return day.addingTimeInterval(TimeInterval(max(0, min(1440, minute)) * 60))
    }

    private func save() {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        var start = startMinuteValue
        var end = endMinuteValue
        start = min(start, 1435)
        if end < start + 5 { end = min(1440, start + 5) }
        end = max(start + 5, min(1440, end))

        let item: PlanItem
        if let existing = target.existing {
            // 云同步删除后对象已脱离 context（isDeleted 仍为 false，managedObjectContext 为 nil）：
            // 写入只会打印 Core Data 错误并静默丢弃，别让用户以为保存成功
            guard existing.managedObjectContext != nil else { dismiss(); return }
            item = existing
        } else {
            // 新建即已排时段的条目也要有当天末尾的 sortOrder：
            // 之后「移除时间安排」回到未排列表时不会与当天其它条目撞 0。
            // 在插入前取 max + 1（口径与日页 addPoint 一致，不会把自身默认 0 算进最大值；
            // 极端 sortOrder 数据的饱和加法见 PlanItem.sortOrderAtEnd）
            let nextOrder = PlanItem.sortOrderAtEnd(of: LTData.fetchPlanItems(on: dayDate, in: context))
            item = PlanItem(context: context)
            item.id = UUID()
            item.isDone = false
            item.sortOrder = nextOrder
        }
        item.text = value
        // 日期统一写当天 0 点：改日期只换「属于哪一天」；未排条目保持未排时修正排序值防撞号
        let newDay = LTData.startOfDay(dayDate)
        let dayChanged = item.date.map { !LTData.isSameDay($0, newDay) } ?? true
        item.date = newDay
        if !item.isScheduled, target.preservesUnscheduled, dayChanged {
            item.sortOrder = item.sortOrderAfterMoving(to: newDay, in: context)
        }
        switch PlanEditSchedulePolicy.action(
            existingIsScheduled: target.existing?.isScheduled,
            preservesUnscheduled: target.preservesUnscheduled,
            scheduleEnabled: scheduleEnabled,
            startMinute: start,
            endMinute: end
        ) {
        case .preserveUnscheduled:
            break   // 未排计划仅改文字/日期：保持未排时段，不自动排时间
        case .set(let s, let e):
            item.setSchedule(startMinute: s, endMinute: e)
        }
        LTData.save(context)
        Haptics.success()
        dismiss()
    }

    /// 删除整条计划（不是移除时间安排）：仅时间线 ⓘ 入口可达，二次确认后调用
    private func deleteExisting(_ existing: PlanItem) {
        let deleted = PlanDeleteAction.run(existing, in: context)
        if deleted { Haptics.success() }
        dismiss()
    }
}

// MARK: - 未排时段排序面板

/// 拖动手动排序：List + `.onMove`，并用 `.environment(\.editMode, .constant(.active))`
/// 让拖拽把手常显（不需要用户再点「编辑」）。
/// 拖动松手后按 0,1,2… 重写 sortOrder 并立刻落库，日页与时间线「今日计划」卡看到的是同一顺序。
/// 行数据取进入面板那一刻的快照（@State rows）：拖拽过程中不跟随 @FetchRequest 重排，
/// 松手写库后本地数组已是最终顺序，界面不会跳。
/// 非 private：时间线页的「今日计划」卡也复用这个面板（同一个 sortOrder 口径）。
struct PlanOrderSheet: View {
    @Environment(\.managedObjectContext) private var context
    @Environment(\.dismiss) private var dismiss

    @State private var rows: [PlanItem]

    init(items: [PlanItem]) {
        _rows = State(initialValue: items)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 4) {
                // 说明文字放在 List 上方：放进 List 行会被最小行高撑出一圈空白
                Text("按住右侧把手拖动，调整未排时段的先后顺序。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)

                List {
                    ForEach(rows) { item in
                        HStack(spacing: 10) {
                            CompletionCircle(done: item.isDone, size: 20)
                            Text(item.text)
                                .foregroundStyle(item.isDone ? Color.secondary : Color.primary)
                        }
                    }
                    .onMove(perform: move)
                }
                .environment(\.editMode, .constant(.active))
            }
            .navigationTitle("调整顺序")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }

    /// 拖动结果立刻落库：整组按新顺序重写 sortOrder（0,1,2…）
    private func move(from source: IndexSet, to destination: Int) {
        rows.move(fromOffsets: source, toOffset: destination)
        for (index, item) in rows.enumerated() {
            // 云同步 / 清空可能已删掉某条：脱离 context 后写入会被静默丢弃
            guard item.managedObjectContext != nil else { continue }
            item.sortOrder = Int32(index)
        }
        LTData.save(context)
        Haptics.light()
    }
}
