import SwiftUI

struct PlanWeekView: View {
    let week: Date // 周一

    @FetchRequest private var planItems: FetchedResults<PlanItem>

    init(week: Date) {
        self.week = LTData.monday(of: week)
        let start = LTData.monday(of: week)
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

    private var weekRangeText: String {
        "\(Fmt.dayTitle(week)) – \(Fmt.dayTitle(LTData.addDays(week, 6)))"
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
