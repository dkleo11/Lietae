import SwiftUI

struct PlanScreen: View {
    var body: some View {
        NavigationStack {
            MonthBoard(month: Date(), isRoot: true)
        }
    }
}

// MARK: - 月视图（年视图也会推送同一个视图）

struct MonthBoard: View {
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "date", ascending: true)])
    private var planItems: FetchedResults<PlanItem>

    @State private var month: Date
    private let isRoot: Bool

    init(month: Date, isRoot: Bool) {
        _month = State(initialValue: LTData.monthStart(of: month))
        self.isRoot = isRoot
    }

    private var today: Date { LTData.startOfDay(Date()) }

    private var monthCells: [Date?] {
        let cal = LTData.iso
        let range = cal.range(of: .day, in: .month, for: month) ?? Range(1...1)
        let firstWd = cal.component(.weekday, from: month)
        let offset = (firstWd + 7 - 2) % 7
        var cells: [Date?] = Array(repeating: nil, count: offset)
        for d in range {
            cells.append(LTData.addDays(month, d - 1))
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
                monthGrid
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
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                AIEntryButton()
            }
            if isRoot {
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
                month = LTData.addMonths(month, -1)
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
                        month = LTData.monthStart(of: Date())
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
                    month = LTData.addMonths(month, 1)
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

    // MARK: - 月历

    private var monthGrid: some View {
        let stats = dayStats()
        return VStack(spacing: 10) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 7), spacing: 8) {
                ForEach(Fmt.weekdayShort, id: \.self) { w in
                    Text(w)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(monthCells.enumerated()), id: \.offset) { _, cell in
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
        SectionCard(title: "周计划") {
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
        SectionCard(title: "📋 月计划") {
            PeriodNoteEditor(
                anchor: month,
                scope: "month-plan",
                placeholder: "这个月想完成什么…",
                minHeight: 76
            )
        }
    }

    private var monthSummaryCard: some View {
        SectionCard(title: "📝 本月总结") {
            PeriodNoteEditor(
                anchor: month,
                scope: "month-summary",
                placeholder: "月底在这里回顾这个月…",
                minHeight: 76
            )
        }
    }

    private func slashDate(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Fmt.zh
        f.dateFormat = "M/d"
        return f.string(from: d)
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