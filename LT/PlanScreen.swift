import SwiftUI

/// 当前月历网格的实际高度（月历分页显式高度用，见 MonthBoard.gridHeight）
private struct MonthGridHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct PlanScreen: View {
    /// 通知点击之后要推入的页面（日 / 周 / 月），消费后清空
    @ObservedObject private var router = LTRouter.shared
    @State private var deepLink: PlanDeepLink?

    var body: some View {
        NavigationStack {
            MonthBoard(month: Date(), isRoot: true)
                .navigationDestination(item: $deepLink) { link in
                    switch link.kind {
                    case .day:
                        PlanDayView(date: link.date)
                    case .week:
                        PlanWeekView(week: link.date)
                    case .month:
                        MonthBoard(month: link.date, isRoot: false)
                    }
                }
        }
        .onAppear { consumeDeepLink() }
        .onChange(of: router.planLink) { _, _ in consumeDeepLink() }
    }

    /// 切标签页 / 冷启动时把待处理的跳转请求接过来；
    /// 稍等 0.2 秒，等 PlanScreen 真正挂到屏幕上再推页，否则 push 可能被吞掉
    private func consumeDeepLink() {
        guard let link = router.planLink else { return }
        router.planLink = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            deepLink = link
        }
    }
}

// MARK: - 月视图（年视图也会推送同一个视图）

struct MonthBoard: View {
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "date", ascending: true)])
    private var planItems: FetchedResults<PlanItem>

    @State private var month: Date
    private let isRoot: Bool
    /// 跨天/回前台的渲染刷新令牌：「今天」高亮、本周胶囊要跟着变
    @Environment(\.scenePhase) private var scenePhase
    @State private var dayTick = 0

    /// 月历水平分页：当前页索引（相对本月的月偏移，0 = 本月），由 `.scrollPosition` 双向绑定
    @State private var scrollIndex: Int?
    /// 月历分页的显式高度。横向分页 ScrollView 嵌在纵向 ScrollView 里不会自适应内容高度
    /// （内容会被居中裁掉：表头和底部标记裁掉），必须像时间线周条那样显式给 frame(height:)；
    /// 月份有 5/6 行两种高度，用 PreferenceKey 回传当前月网格实际高度，初值按行数估算
    @State private var gridHeight: CGFloat
    /// 可翻 ±10 年（覆盖年视图跳月范围）
    private static let earliestIndex = -120
    private static let latestIndex = 120

    init(month: Date, isRoot: Bool) {
        let start = LTData.monthStart(of: month)
        let now = LTData.monthStart(of: Date())
        let diff = LTData.iso.dateComponents([.month], from: now, to: start).month ?? 0
        let m = LTData.addMonths(now, min(Self.latestIndex, max(Self.earliestIndex, diff)))
        _month = State(initialValue: m)
        _gridHeight = State(initialValue: 24 + 16 + 70 * CGFloat(Self.weekRows(in: m)))
        self.isRoot = isRoot
    }

    private var today: Date { LTData.startOfDay(Date()) }

    private var currentMonthStart: Date { LTData.monthStart(of: Date()) }

    private func month(at index: Int) -> Date {
        LTData.addMonths(currentMonthStart, index)
    }

    /// month 相对本月、未夹取的月偏移
    private func rawOffset(of m: Date) -> Int {
        LTData.iso.dateComponents([.month], from: currentMonthStart, to: LTData.monthStart(of: m)).month ?? 0
    }

    /// 某个月的月历行数（5 或 6）
    private static func weekRows(in m: Date) -> Int {
        let cal = LTData.iso
        let range = cal.range(of: .day, in: .month, for: m) ?? Range(1...1)
        let firstWd = cal.component(.weekday, from: m)
        let cells = (firstWd + 7 - 2) % 7 + range.count
        return Int(ceil(Double(cells) / 7.0))
    }

    private var currentIndex: Int {
        min(Self.latestIndex, max(Self.earliestIndex, rawOffset(of: month)))
    }

    /// 换月统一入口：夹取到分页范围内，避免 month 落在页范围外时标题/批注与月历展示错位
    private func setMonth(_ m: Date) {
        let idx = rawOffset(of: m)
        month = month(at: min(Self.latestIndex, max(Self.earliestIndex, idx)))
    }

    private func monthCells(for m: Date) -> [Date?] {
        let cal = LTData.iso
        let range = cal.range(of: .day, in: .month, for: m) ?? Range(1...1)
        let firstWd = cal.component(.weekday, from: m)
        let offset = (firstWd + 7 - 2) % 7
        var cells: [Date?] = Array(repeating: nil, count: offset)
        for d in range {
            cells.append(LTData.addDays(m, d - 1))
        }
        while cells.count % 7 != 0 { cells.append(nil) }
        return cells
    }

    private var weekMondays: [Date] {
        let firstMonday = LTData.monday(of: month)
        let lastDay = LTData.addDays(LTData.addMonths(month, 1), -1)
        let lastMonday = LTData.monday(of: lastDay)
        var mondays: [Date] = []
        var cur = firstMonday
        while cur <= lastMonday {
            mondays.append(cur)
            cur = LTData.addDays(cur, 7)
        }
        return mondays
    }

    /// 每天 (完成, 总数)
    private func dayStats() -> [Date: (done: Int, total: Int)] {
        var stats: [Date: (done: Int, total: Int)] = [:]
        for item in planItems {
            guard let d = item.date else { continue }
            let key = LTData.startOfDay(d)
            var s = stats[key] ?? (0, 0)
            s.total += 1
            if item.isDone { s.done += 1 }
            stats[key] = s
        }
        return stats
    }

    private var isViewingThisMonth: Bool {
        LTData.isSameMonth(month, Date())
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                monthNav
                monthPager
                weekChips
                monthPlanCard
                monthSummaryCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .readableContent(maxWidth: 820)
            .floatingTabCompensation(28, regular: 24)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(isRoot ? "计划" : "月计划")
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            dayTick &+= 1
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { dayTick &+= 1 }
        }
        .toolbar {
            if isRoot {
                ToolbarItem(placement: .topBarLeading) {
                    AIEntryButton()
                }
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        PlanYearView(year: LTData.yearStart(of: Date()))
                    } label: {
                        Image(systemName: "calendar")
                    }
                }
            }
        }
    }

    // MARK: - 月份切换

    private var monthNav: some View {
        // 布局：[◀] Spacer [月份标题] Spacer [回本月胶囊] [▶]（胶囊仅在非本月时出现，与右箭头间距 8）
        HStack(spacing: 10) {
            Button {
                setMonth(LTData.addMonths(month, -1))
                Haptics.selection()
            } label: {
                navCircle("chevron.left", dim: false)
            }
            .buttonStyle(.plain)

            Spacer(minLength: 12)

            Text(Fmt.monthTitle(month))
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.85)

            Spacer(minLength: 12)

            HStack(spacing: 8) {
                if !isViewingThisMonth {
                    Button {
                        setMonth(LTData.monthStart(of: Date()))
                        Haptics.selection()
                    } label: {
                        Text("回本月")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                            .foregroundStyle(Color.accentColor)
                            .fixedSize()
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    setMonth(LTData.addMonths(month, 1))
                    Haptics.selection()
                } label: {
                    navCircle("chevron.right", dim: false)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 2)
    }

    private func navCircle(_ symbol: String, dim: Bool) -> some View {
        Image(systemName: symbol)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(dim ? Color.secondary : Color.primary)
            .frame(width: 34, height: 34)
            .background(Circle().fill(Color(uiColor: .secondarySystemGroupedBackground)))
            .contentShape(Circle())
    }

    // MARK: - 月历（水平分页，滑动切换上下月）

    /// 月历卡片：一月一页的水平分页滚动（与时间线周条同一套 iOS 17 `.scrollTargetBehavior(.paging)`），
    /// 跟手与松手吸附交给系统；滑动换月与箭头/回本月双向同步，两个 onChange 互 guard 一次防回环。
    private var monthPager: some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: 0) {
                ForEach(Self.earliestIndex...Self.latestIndex, id: \.self) { index in
                    monthGrid(for: month(at: index))
                        .containerRelativeFrame(.horizontal)
                        .background {
                            // 只在当前页放高度探针：换月时高度（5/6 行）跟随
                            if index == currentIndex {
                                GeometryReader { geo in
                                    Color.clear.preference(key: MonthGridHeightKey.self, value: geo.size.height)
                                }
                            }
                        }
                        .id(index)
                }
            }
            .scrollTargetLayout()
        }
        .frame(height: gridHeight)
        .scrollTargetBehavior(.paging)
        .scrollIndicators(.hidden)
        .scrollPosition(id: $scrollIndex, anchor: .center)
        .onAppear { scrollIndex = currentIndex }
        // 手指滑到某一页 → 换月
        .onChange(of: scrollIndex) { _, new in
            guard let new, new != currentIndex else { return }
            month = month(at: new)
            Haptics.selection()
        }
        // 外部换月（箭头按钮 / 回本月）：把分页动画跟过去
        .onChange(of: currentIndex) { _, new in
            guard scrollIndex != new else { return }
            withAnimation(.snappy(duration: 0.3)) { scrollIndex = new }
        }
        // 当前月网格实际高度回传（修正估算初值；动态字体也能跟）
        .onPreferenceChange(MonthGridHeightKey.self) { h in
            if h > 0, abs(h - gridHeight) > 0.5 { gridHeight = h }
        }
    }

    private func monthGrid(for m: Date) -> some View {
        let stats = dayStats()
        return VStack(spacing: 10) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 7), spacing: 8) {
                ForEach(Fmt.weekdayShort, id: \.self) { w in
                    Text(w)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(monthCells(for: m).enumerated()), id: \.offset) { _, cell in
                    if let date = cell {
                        NavigationLink {
                            PlanDayView(date: date)
                        } label: {
                            MonthCell(date: date, isToday: LTData.isSameDay(date, today), stats: stats[date])
                        }
                        .buttonStyle(.plain)
                    } else {
                        Color.clear.frame(height: 62)
                    }
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        )
    }

    // MARK: - 周入口

    private var weekChips: some View {
        SectionCard(title: "周计划", systemImage: "calendar.badge.clock") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(weekMondays, id: \.self) { monday in
                        NavigationLink {
                            PlanWeekView(week: monday)
                        } label: {
                            let n = LTData.weekNumber(of: monday)
                            let isCurrent = LTData.isSameDay(monday, LTData.monday(of: Date()))
                            VStack(spacing: 2) {
                                Text("第 \(n) 周")
                                    .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                Text("\(slashDate(monday)) – \(slashDate(LTData.addDays(monday, 6)))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(isCurrent ? Color.accentColor.opacity(0.12) : Color(uiColor: .tertiarySystemFill))
                            )
                            .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
                .padding(.trailing, 14)
            }
        }
    }

    // MARK: - 月计划 / 月总结

    private var monthPlanCard: some View {
        SectionCard(title: "月计划", systemImage: "list.bullet.clipboard") {
            PeriodNoteEditor(
                anchor: month,
                scope: "month-plan",
                placeholder: "这个月想完成什么…",
                // 外部整卡高度约为修前两倍：卡片固定 chrome 52pt（上 12 + 标题行 18 + 间距 10 + 下 12）
                // + 文本框 204pt = 256pt = 2 × 修前 128pt（52 + 76）；只加高此卡，宽度不变。
                minHeight: 204
            )
        }
    }

    private var monthSummaryCard: some View {
        SectionCard(title: "本月总结", systemImage: "square.and.pencil") {
            PeriodNoteEditor(
                anchor: month,
                scope: "month-summary",
                placeholder: "月底回顾这个月…",
                minHeight: 76
            )
        }
    }

    /// 周胶囊的日期标签；DateFormatter 创建开销大（每次 body 会被调 4–6 次），缓存成静态。
    /// 只在主线程使用（DateFormatter 非线程安全）；时区用 autoupdatingCurrent，
    /// 缓存 formatter 否则会冻结创建时的时区快照（出行换时区后标签停在旧时区）。
    private static let slashFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Fmt.zh
        f.dateFormat = "M/d"
        f.timeZone = .autoupdatingCurrent
        return f
    }()

    private func slashDate(_ d: Date) -> String {
        Self.slashFormatter.string(from: d)
    }
}

// MARK: - 月历格子

struct MonthCell: View {
    let date: Date
    let isToday: Bool
    let stats: (done: Int, total: Int)?

    private var doneAll: Bool {
        if let s = stats, s.total > 0, s.done == s.total { return true }
        return false
    }

    var body: some View {
        VStack(spacing: 3) {
            Text("\(LTData.iso.component(.day, from: date))")
                .font(.body.weight(isToday ? .bold : .regular))
                .frame(width: 27, height: 27)
                .background(
                    Circle().fill(isToday ? Color.accentColor.opacity(0.18) : .clear)
                )
                .overlay(
                    Circle().strokeBorder(isToday ? Color.accentColor.opacity(0.55) : .clear, lineWidth: 1.2)
                )
                .foregroundStyle(isToday ? Color.accentColor : .primary)
            if let s = stats, s.total > 0 {
                Text("\(s.done)/\(s.total)")
                    .font(.system(size: 9, weight: .medium).monospacedDigit())
                    .foregroundStyle(doneAll ? Color(hex: "#34C759") : .secondary)
            } else {
                Text(" ")
                    .font(.system(size: 9))
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 62)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(uiColor: .systemGroupedBackground).opacity(0.001))
        )
        .contentShape(Rectangle())
    }
}