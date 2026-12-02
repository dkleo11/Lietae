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

    private var weekRangeText: String {
        "\(Fmt.dayTitle(week)) – \(Fmt.dayTitle(LTData.addDays(week, 6)))"
    }

    var body: some View {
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
        .navigationTitle("第 \(LTData.weekNumber(of: week)) 周")
        .navigationBarTitleDisplayMode(.inline)
        .readableContent(maxWidth: 820)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Text(weekRangeText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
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
            if a.hour != b.hour { return a.hour < b.hour }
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
                    placeholder: "这周的关键安排、大块目标…"
                )
            } header: {
                Label("周计划", systemImage: "square.and.pencil")
            } footer: {
                Text("周一更新一次，这一周的安排都写在这里")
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
                    placeholder: "周日回顾这一周：完成了多少、卡在哪…"
                )
            } header: {
                Label("本周总结", systemImage: "square.and.text.pencil")
            }
        }
    }
}
