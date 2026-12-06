import SwiftUI

/// 季度计划：把一季度的三个月各自摆一张「月计划」卡。
///
/// 关键口径：这里沿用与「月计划」页**完全相同**的 anchor（该月月初）+ scope（`month-plan`），
/// 所以两处编辑的是同一份 PeriodNote，任一处改完另一处立即看到，天然双向同步。
/// 不新建季度专用 scope；季度计划也不发任何通知（通知系统根本不读本页）。
struct PlanQuarterView: View {
    let quarter: Int
    let year: Date

    /// 季度首月月初（季度 1 = 1 月）
    private var startMonth: Date {
        LTData.monthStart(of: LTData.addMonths(LTData.yearStart(of: year), (quarter - 1) * 3))
    }

    private var months: [Date] {
        (0..<3).map { LTData.addMonths(startMonth, $0) }
    }

    /// 页内第一行的时间说明，如「2026 年 Q1 · 1–3 月」
    private var rangeText: String {
        let y = LTData.iso.component(.year, from: startMonth)
        return "\(y) 年 Q\(quarter) · \(quarter * 3 - 2)–\(quarter * 3) 月"
    }

    private func monthTitle(_ m: Date) -> String {
        "\(LTData.iso.component(.month, from: m)) 月 · 月计划"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Text(rangeText)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)

                ForEach(months, id: \.self) { m in
                    SectionCard(title: monthTitle(m), systemImage: "list.bullet.clipboard") {
                        PeriodNoteEditor(
                            anchor: m,
                            scope: "month-plan",
                            placeholder: "这个月想完成什么…",
                            minHeight: 76
                        )
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .readableContent(maxWidth: 820)
            .floatingTabCompensation(28, regular: 24)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("季度计划")
        .navigationBarTitleDisplayMode(.inline)
    }
}
