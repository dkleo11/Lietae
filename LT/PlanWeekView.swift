import SwiftUI

/// 周视图：一周一页的水平分页滚动（与时间线周条同一套 iOS 17 `.scrollTargetBehavior(.paging)`），
/// 滑动切换上/下周，跟手与松手吸附交给系统；页面内容见 `WeekBoard`。
struct PlanWeekView: View {
    /// 进入时展示的周（周一），分页索引 0 的锚点
    private let anchorWeek: Date
    /// 当前展示周的周一
    @State private var week: Date
    /// 当前页索引（相对锚点周的周偏移），由 `.scrollPosition` 双向绑定
    @State private var scrollIndex: Int?
    /// 跨天/回前台的渲染刷新令牌（「本周」「今天」高亮用）
    @Environment(\.scenePhase) private var scenePhase
    @State private var dayTick = 0
    /// 可回看 2 年、可前看 2 年（与时间线周条一致）
    private let earliestIndex = -104
    private let latestIndex = 104

    init(week: Date) {
        let start = LTData.monday(of: week)
        anchorWeek = start
        _week = State(initialValue: start)
    }

    private func week(at index: Int) -> Date {
        LTData.addDays(anchorWeek, 7 * index)
    }

    /// 当前展示周相对锚点周的偏移
    private var currentIndex: Int {
        let weeks = LTData.iso.dateComponents([.weekOfYear], from: anchorWeek, to: week).weekOfYear ?? 0
        return min(latestIndex, max(earliestIndex, weeks))
    }

    private var isThisWeek: Bool {
        LTData.isSameDay(week, LTData.monday(of: Date()))
    }

    /// 换周统一入口：夹取到分页范围内（与月视图 setMonth 同口径）
    private func setWeek(_ w: Date) {
        let start = LTData.monday(of: w)
        let weeks = LTData.iso.dateComponents([.weekOfYear], from: anchorWeek, to: start).weekOfYear ?? 0
        week = week(at: min(latestIndex, max(earliestIndex, weeks)))
    }

    private var weekRangeText: String {
        "\(Fmt.dayTitle(week)) – \(Fmt.dayTitle(LTData.addDays(week, 6)))"
    }

    var body: some View {
        VStack(spacing: 0) {
            weekNav
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 4)
            weekPager
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("第 \(LTData.weekNumber(of: week)) 周")
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            dayTick &+= 1
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { dayTick &+= 1 }
        }
        .readableContent(maxWidth: 820)
    }

    // MARK: - 周切换（箭头 + 回本周，与月视图 monthNav 同款布局）

    private var weekNav: some View {
        // 布局：[◀] Spacer [日期范围] Spacer [回本周胶囊] [▶]（胶囊仅非本周时出现）
        HStack(spacing: 10) {
            Button {
                setWeek(LTData.addDays(week, -7))
                Haptics.selection()
            } label: {
                navCircle("chevron.left")
            }
            .buttonStyle(.plain)

            Spacer(minLength: 12)

            Text(weekRangeText)
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.85)

            Spacer(minLength: 12)

            HStack(spacing: 8) {
                if !isThisWeek {
                    Button {
                        setWeek(Date())
                        Haptics.selection()
                    } label: {
                        Text("回本周")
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
                    setWeek(LTData.addDays(week, 7))
                    Haptics.selection()
                } label: {
                    navCircle("chevron.right")
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 2)
    }

    private func navCircle(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color.primary)
            .frame(width: 34, height: 34)
            .background(Circle().fill(Color(uiColor: .secondarySystemGroupedBackground)))
            .contentShape(Circle())
    }

    // MARK: - 周分页

    private var weekPager: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(earliestIndex...latestIndex, id: \.self) { index in
                    WeekBoard(week: week(at: index))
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
        // 手指滑到某一页 → 换周
        .onChange(of: scrollIndex) { _, new in
            guard let new, new != currentIndex else { return }
            week = week(at: new)
            Haptics.selection()
        }
        // 外部换周（箭头 / 回本周）：把分页动画跟过去
        .onChange(of: currentIndex) { _, new in
            guard scrollIndex != new else { return }
            withAnimation(.snappy(duration: 0.3)) { scrollIndex = new }
        }
    }
}

/// 单周页面：周计划批注 + 每日要点 + 本周总结（原 PlanWeekView 主体，按 week 各自 FetchRequest）
private struct WeekBoard: View {
    let week: Date // 周一

    @FetchRequest private var planItems: FetchedResults<PlanItem>

    init(week: Date) {
        self.week = LTData.monday(of: week)
        let start = self.week
        let end = LTData.addDays(start, 7)
        _planItems = FetchRequest(
            sortDescriptors: [
                NSSortDescriptor(key: "isDone", ascending: true),
                NSSortDescriptor(key: "date", ascending: true),
            ],
            predicate: NSPredicate(format: "date >= %@ AND date < %@", start as NSDate, end as NSDate)
        )
    }

    private var days: [Date] {
        (0..<7).map { LTData.addDays(week, $0) }
    }

    private func items(on date: Date) -> [PlanItem] {
        planItems.filter { item in
            guard let d = item.date else { return false }
            return LTData.isSameDay(d, date)
        }
    }

    private func stats(on date: Date) -> (done: Int, total: Int) {
        let items = items(on: date)
        return (items.filter { $0.isDone }.count, items.count)
    }

    /// 日计划要点预览：未完成的优先，取前 2 条
    private func preview(on date: Date) -> [PlanItem] {
        let sorted = items(on: date).sorted { a, b in
            if a.isDone != b.isDone { return !a.isDone }
            if a.startMinuteResolved != b.startMinuteResolved {
                return a.startMinuteResolved < b.startMinuteResolved
            }
            return a.text < b.text
        }
        return Array(sorted.prefix(2))
    }

    private func monthDay(_ d: Date) -> String {
        let c = LTData.iso.dateComponents([.month, .day], from: d)
        return "\(c.month ?? 0)/\(c.day ?? 0)"
    }

    var body: some View {
        List {
            Section {
                PeriodNoteEditor(
                    anchor: week,
                    scope: "week-plan",
                    placeholder: "本周的关键安排与目标…"
                )
            } header: {
                Label("周计划", systemImage: "square.and.pencil")
            } footer: {
                Text("每周一更新，本周的安排都写在这里")
            }

            Section {
                ForEach(days, id: \.self) { d in
                    NavigationLink {
                        PlanDayView(date: d)
                    } label: {
                        let s = stats(on: d)
                        let isToday = LTData.isSameDay(d, Date())
                        let allDone = s.total > 0 && s.done == s.total
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(Fmt.weekday(d))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(isToday ? Color.accentColor : .primary)
                                Text(monthDay(d))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .frame(width: 66, alignment: .leading)

                            VStack(alignment: .leading, spacing: 3) {
                                let preview = preview(on: d)
                                if preview.isEmpty {
                                    Text("—")
                                        .font(.footnote)
                                        .foregroundStyle(.tertiary)
                                } else {
                                    ForEach(preview) { p in
                                        HStack(spacing: 4) {
                                            Text("·")
                                                .foregroundStyle(p.isDone ? .tertiary : .secondary)
                                            if p.isScheduled {
                                                Text(Fmt.minuteLabel(p.startMinuteResolved))
                                                    .font(.caption2.monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                            }
                                            Text(p.text)
                                                .font(.footnote)
                                                .foregroundStyle(p.isDone ? .secondary : .primary)
                                                .strikethrough(p.isDone, color: .secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            if s.total > 0 {
                                Text("\(s.done)/\(s.total)")
                                    .font(.footnote.monospacedDigit())
                                    .foregroundStyle(allDone ? Color.accentColor : .secondary)
                            } else {
                                Text("—")
                                    .font(.footnote)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            } header: {
                Label("每日要点", systemImage: "calendar.day.timeline.left")
            }

            Section {
                PeriodNoteEditor(
                    anchor: week,
                    scope: "week-summary",
                    placeholder: "周日回顾：完成了多少、遇到什么问题…"
                )
            } header: {
                Label("本周总结", systemImage: "square.and.text.pencil")
            }
        }
    }
}
