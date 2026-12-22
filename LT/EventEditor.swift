import CoreData
import SwiftUI

struct EditorTarget: Identifiable {
    let id = UUID()
    let event: TimeEvent?
    let prefillStart: Date?
    let prefillEnd: Date?
    let prefillNote: String
}

/// 编辑器保存后的结果提示：有冲突改动时展示明细，点「好」再关闭编辑器
private struct EditorSaveNotice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    /// 「好」后是否关闭编辑器（保存失败时留在面板里让用户重试）
    let dismissOnOK: Bool
}

/// 合并确认与保存结果共用一个 alert 出口，避免同一视图挂多个 alert 时互相顶掉
private enum EditorAlert: Identifiable {
    case merge(TimeEvent)
    case notice(EditorSaveNotice)

    var id: String {
        switch self {
        case .merge(let event):
            return "merge-\(event.id?.uuidString ?? event.objectID.uriRepresentation().absoluteString)"
        case .notice(let notice):
            return "notice-\(notice.id.uuidString)"
        }
    }
}

struct EventEditor: View {
    @Environment(\.managedObjectContext) private var context
    @Environment(\.dismiss) private var dismiss

    let target: EditorTarget

    @State private var category: TimeCategory?
    @State private var start: Date
    @State private var end: Date
    @State private var note: String
    @State private var confirmDelete = false
    @State private var showSplitSheet = false
    /// 待合并的相邻记录（非 nil 时弹出合并确认）
    @State private var pendingMerge: TimeEvent?
    /// 合并确认 / 保存完成报告 / 保存失败提示共用的 alert 状态
    @State private var activeAlert: EditorAlert?

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "order", ascending: true)])
    private var categories: FetchedResults<TimeCategory>

    /// 层级顺序：顶级（按 order）→ 其子分类（按 sortedChildren），过滤归档
    private var hierarchicalCategories: [(category: TimeCategory, isSub: Bool)] {
        let active = categories.filter { !$0.isArchived }
        var out: [(TimeCategory, Bool)] = []
        for top in active.filter({ !$0.isSubcategory }) {
            out.append((top, false))
            for child in top.sortedChildren where !child.isArchived {
                out.append((child, true))
            }
        }
        return out
    }

    private let isNew: Bool
    /// 编辑的是正在计时的事件（end == nil）：保存时保持计时中，不能写入结束时间
    private let wasRunning: Bool
    /// 相邻记录（并入上一条 / 下一条）：init 里用一次 fetch 取本记录前后 1 天窗口内已结束的其它记录
    private let previousEvent: TimeEvent?
    private let nextEvent: TimeEvent?

    init(target: EditorTarget) {
        self.target = target
        self.isNew = target.event == nil
        self.wasRunning = (target.event != nil && target.event?.end == nil)
        if let e = target.event {
            _category = State(initialValue: e.category)
            _start = State(initialValue: e.start ?? Date())
            _end = State(initialValue: e.end ?? Date())
            _note = State(initialValue: e.note)
        } else {
            let s = target.prefillStart ?? Date().addingTimeInterval(-1800)
            let en = target.prefillEnd ?? Date()
            _category = State(initialValue: nil)
            _start = State(initialValue: s)
            _end = State(initialValue: en > s ? en : s.addingTimeInterval(1800))
            _note = State(initialValue: target.prefillNote)
        }

        // 相邻记录只认已结束的（计时中的记录不能合并）。
        // 口径按「时间线上的上下一条」来定，而不是按「整段结束/开始」来定：
        // - 上一条 = 起点不晚于本记录起点的那条里最晚的一条（起点相同也算，并行记录同样是相邻行）
        // - 下一条 = 起点晚于本记录起点中最早的一条
        // 旧写法要求下一条 `start > 本记录终点`，于是「下一条落在本记录时段内部」
        // （例如忘了结束、后一段记在窗口内又记了一条）会被判成没有下一条，按钮变灰：
        // 用户明明看到时间轴上紧跟着一条记录，却点不动合并。
        if let e = target.event, e.end != nil, let s = e.start, let en = e.end,
           let ctx = e.managedObjectContext {
            let request = NSFetchRequest<TimeEvent>(entityName: "TimeEvent")
            request.predicate = NSPredicate(
                format: "end != nil AND start != nil AND start >= %@ AND start <= %@",
                LTData.addDays(s, -1) as NSDate,
                LTData.addDays(max(en, s), 1) as NSDate
            )
            let others = ((try? ctx.fetch(request)) ?? [])
                .filter { $0 !== e && $0.start != nil && $0.end != nil }
                .sorted { a, b in
                    let as_ = a.start ?? .distantPast
                    let bs = b.start ?? .distantPast
                    if as_ != bs { return as_ < bs }
                    // 起点相同也要稳定排序（否则同一份数据两次打开可能换人）
                    return (a.id?.uuidString ?? "") < (b.id?.uuidString ?? "")
                }
            self.previousEvent = others.last { ($0.start ?? .distantPast) <= s }
            self.nextEvent = others.first { ($0.start ?? .distantFuture) > s }
        } else {
            self.previousEvent = nil
            self.nextEvent = nil
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("分类") {
                    // 层级列表：顶级在前，其子分类缩进跟随后；选中行打勾
                    ForEach(hierarchicalCategories, id: \.category.objectID) { entry in
                        let c = entry.category
                        let selected = c == category
                        Button {
                            category = c
                            Haptics.selection()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: c.icon)
                                    .font(.footnote)
                                    .frame(width: 26, height: 26)
                                    .background(Circle().fill(c.tint.opacity(0.16)))
                                    .foregroundStyle(c.tint)
                                Text(entry.isSub ? c.hierarchicalName : c.name)
                                    .font(entry.isSub ? .subheadline : .body)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if selected {
                                    Image(systemName: "checkmark")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(c.tint)
                                }
                            }
                            .padding(.leading, entry.isSub ? 20 : 0)
                            // Button + .buttonStyle(.plain)：命中区域只等于实际绘制内容，
                            // 中间 Spacer 和行尾空白点不动。撑成整行矩形才能「点哪都选中」。
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                Section("时间") {
                    // 只编辑时/分，秒数保留在绑定里（见 timeOnly 绑定）
                    DatePicker("开始", selection: startBinding, displayedComponents: [.hourAndMinute])
                    if wasRunning {
                        // 计时中的事件不显示结束选择器，避免保存时被写入结束时间
                        HStack {
                            Text("结束")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("计时中（至今）")
                                .foregroundStyle(.tint)
                        }
                    } else {
                        // 时长只读展示：只保留查看，仍不提供调节（改时长靠改开始/结束时间）
                        HStack {
                            Text("时长")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(Fmt.duration(max(0, end.timeIntervalSince(start))))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        DatePicker("结束", selection: endBinding, displayedComponents: [.hourAndMinute])
                    }
                }

                Section("备注") {
                    TextField("这段时间在做什么（可不填）", text: $note, axis: .vertical)
                        .lineLimit(1...3)
                }

                if !isNew && !wasRunning {
                    Section("拆分") {
                        Button {
                            showSplitSheet = true
                        } label: {
                            Label("拆分为多段", systemImage: "scissors")
                        }
                        .disabled(splitMaxSegments < 2)
                        if splitMaxSegments < 2 {
                            Text("总时长不足 2 分钟，无法拆分。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if !isNew && !wasRunning {
                    Section {
                        Button {
                            requestMerge(previousEvent)
                        } label: {
                            // 可合并时才用蓝色；不可合并（无相邻记录）保持系统灰，避免看着能点却没反应
                            Label("并入上一条", systemImage: "arrow.triangle.merge")
                                .foregroundStyle(previousEvent == nil ? Color.secondary : Color.blue)
                        }
                        .tint(.blue)
                        .disabled(previousEvent == nil)
                        Button {
                            requestMerge(nextEvent)
                        } label: {
                            Label("并入下一条", systemImage: "arrow.triangle.merge")
                                .foregroundStyle(nextEvent == nil ? Color.secondary : Color.blue)
                        }
                        .tint(.blue)
                        .disabled(nextEvent == nil)
                    } header: {
                        Text("合并")
                    } footer: {
                        Text("合并后以本记录的分类和备注为准，另一条会被删除。")
                    }
                }

                if !isNew {
                    Section {
                        Button(role: .destructive) {
                            confirmDelete = true
                        } label: {
                            Label("删除这条记录", systemImage: "trash")
                                .foregroundStyle(.red)
                        }
                        .tint(.red)
                        .confirmationDialog(
                            "删除后无法恢复，确认删除？",
                            isPresented: $confirmDelete,
                            titleVisibility: .visible
                        ) {
                            Button("删除", role: .destructive) { deleteRecord() }
                            Button("取消", role: .cancel) {}
                        }
                    }
                }
            }
            .navigationTitle(isNew ? "补录" : "编辑记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") { save() }
                        .fontWeight(.semibold)
                }
            }
            .sheet(isPresented: $showSplitSheet) {
                EventSplitPanel(start: start, end: end) { points in
                    performSplit(points)
                }
            }
            .alert(item: $activeAlert) { alert in
                switch alert {
                case .merge:
                    return Alert(
                        title: Text("合并记录"),
                        message: Text(mergeMessage),
                        primaryButton: .destructive(Text("合并")) { applyMerge() },
                        secondaryButton: .cancel(Text("取消")) { pendingMerge = nil }
                    )
                case .notice(let notice):
                    return Alert(
                        title: Text(notice.title),
                        message: Text(notice.message),
                        dismissButton: .default(Text("好")) {
                            if notice.dismissOnOK { dismiss() }
                        }
                    )
                }
            }
        }
    }

    // MARK: - 时间绑定（保留秒）

    /// 只把 DatePicker 选出的时/分合并回原 Date，年月日与秒一律沿用原值：
    /// 几秒长的记录被编辑后，秒数不会被「只显示时分」的选择器抹成整分钟
    private func timeOnly(_ source: Binding<Date>) -> Binding<Date> {
        Binding(
            get: { source.wrappedValue },
            set: { picked in
                let cal = Calendar.current
                let original = source.wrappedValue
                let day = cal.dateComponents([.year, .month, .day], from: original)
                let time = cal.dateComponents([.hour, .minute], from: picked)
                var comps = DateComponents()
                comps.year = day.year
                comps.month = day.month
                comps.day = day.day
                comps.hour = time.hour
                comps.minute = time.minute
                comps.second = cal.component(.second, from: original)
                source.wrappedValue = cal.date(from: comps) ?? picked
            }
        )
    }

    private var startBinding: Binding<Date> { timeOnly($start) }
    private var endBinding: Binding<Date> { timeOnly($end) }

    // MARK: - 保存

    private func save() {
        // 表单打开期间记录可能被云同步删除：对象已脱离 context 时任何写入都会被 Core Data 静默丢弃。
        // 此时若继续走重叠裁剪，会只裁掉别的记录、本记录却写不进去（半截状态）。
        if let e = target.event, e.managedObjectContext == nil {
            dismiss()
            return
        }
        if wasRunning {
            // 编辑备注/分类/开始时间不改变计时中状态（end 保持 nil），不参与覆盖裁切
            persistRunning(target.event)
            return
        }
        let newStart = start
        let newEnd = max(end, start)
        do {
            // 手动保存的时段原样优先：同一笔事务内裁切/拆分/移除冲突记录并写回本记录
            let report = try EventConflictResolver.saveTakingPriority(
                target: target.event,
                newStart: newStart,
                newEnd: newEnd,
                category: category,
                note: note,
                in: context,
                onDelete: { uuid in EventKitSync.shared.unmapEvent(uuid.uuidString) }
            )
            Haptics.success()
            if report.hasChanges {
                // 保存已落库，再列出哪些记录被更动及保留/覆盖结果；点「好」关闭面板
                activeAlert = .notice(EditorSaveNotice(
                    title: "已保存",
                    message: saveReportMessage(report),
                    dismissOnOK: true
                ))
            } else {
                dismiss()
            }
        } catch EventConflictError.targetUnavailable {
            // 目标对象已被删除（如云同步合并）：不写、不建新对象、不保存，直接关闭
            dismiss()
        } catch {
            activeAlert = .notice(EditorSaveNotice(
                title: "保存失败",
                message: "本次修改未保存，已全部回滚，请重试。",
                dismissOnOK: false
            ))
        }
    }

    /// 计时中的记录只更新表单字段，保持 end == nil；保存失败回滚，避免半截写入
    private func persistRunning(_ event: TimeEvent?) {
        guard let e = event, e.managedObjectContext === context, !e.isDeleted else {
            dismiss()
            return
        }
        e.start = start
        e.note = note
        e.category = category
        guard commitOrRollback() else { return }
        Haptics.success()
        dismiss()
    }

    /// 编辑器内所有写入共用同一提交口径：一次 save 成功，失败整笔回滚且留在面板提示
    @discardableResult
    private func commitOrRollback() -> Bool {
        do {
            try context.save()
            return true
        } catch {
            context.rollback()
            activeAlert = .notice(EditorSaveNotice(
                title: "保存失败",
                message: "本次修改未保存，已全部回滚，请重试。",
                dismissOnOK: false
            ))
            return false
        }
    }

    /// 保存后提示正文：新时段 + 每条被更动记录的旧时段与保留结果
    private func saveReportMessage(_ report: EventConflictReport) -> String {
        var lines: [String] = []
        let savedLabel = Self.eventLabel(categoryName: category?.name, note: note)
        lines.append("本记录新时段：\(savedLabel) \(stamp(report.start))–\(stamp(report.end))")
        lines.append("以下重叠记录已按本记录优先调整：")
        for change in report.changes {
            let who = Self.eventLabel(categoryName: change.categoryName, note: change.note)
            let oldRange: String
            if let oldEnd = change.originalEnd {
                oldRange = "\(stamp(change.originalStart))–\(stamp(oldEnd))"
            } else {
                oldRange = "\(stamp(change.originalStart)) 起计时中"
            }
            let result: String
            if change.keptRanges.isEmpty {
                result = change.originalEnd == nil
                    ? "已移除（无剩余正时长）"
                    : "已移除（完全覆盖）"
            } else if change.keptRanges.count >= 2 {
                let parts = change.keptRanges
                    .map { "\(stamp($0.start))–\(stamp($0.end))" }
                    .joined(separator: " 与 ")
                result = "已拆分为 \(parts)（保留原分类与备注）"
            } else if change.originalEnd == nil {
                result = "已在 \(stamp(change.keptRanges[0].end)) 结束（不续计）"
            } else {
                let kept = change.keptRanges[0]
                result = "已调整为 \(stamp(kept.start))–\(stamp(kept.end))"
            }
            lines.append("· \(who) \(oldRange) → \(result)")
        }
        return lines.joined(separator: "\n")
    }

    /// 提示文案里的时刻：同一自然日只写时分，跨日补上日期
    private func stamp(_ date: Date) -> String {
        if LTData.isSameDay(date, start) { return Fmt.clock(date) }
        return "\(Fmt.dayTitle(date)) \(Fmt.clock(date))"
    }

    private static func eventLabel(categoryName: String?, note: String) -> String {
        let name = categoryName ?? "未分类"
        return note.isEmpty ? "「\(name)」" : "「\(name)／\(note)」"
    }

    // MARK: - 合并

    /// 点合并入口：先弹系统确认，确认后才改库
    private func requestMerge(_ other: TimeEvent?) {
        guard let other else { return }
        pendingMerge = other
        activeAlert = .merge(other)
    }

    private var mergeMessage: String {
        guard let o = pendingMerge, let os = o.start, let oe = o.end else { return "" }
        let name = o.category?.name ?? "未分类"
        let label = o.note.isEmpty ? "「\(name)」" : "「\(name)／\(o.note)」"
        return "将把\(label)的 \(Fmt.clock(os))–\(Fmt.clock(oe)) 并入本记录，确认？"
    }

    /// 以本记录为准合并：保留本对象（id/分类/备注不变），时间取两条并集，相邻记录删除
    private func applyMerge() {
        // 两个对象都可能被云同步删除：本记录脱离 context 时写属性会被静默丢弃，
        // 而相邻记录已被 delete —— 会只剩「删掉了一条、本记录没变」的半截结果
        guard let current = target.event, current.managedObjectContext === context, !current.isDeleted,
              let o = pendingMerge, o.managedObjectContext === context, !o.isDeleted,
              let os = o.start, let oe = o.end else {
            pendingMerge = nil
            dismiss()
            return
        }
        let mergedStart = min(start, os)
        let mergedEnd = max(end, oe)
        let neighborUUID = o.id?.uuidString
        current.start = mergedStart
        current.end = mergedEnd
        current.note = note
        current.category = category
        // 表单状态与写入后的记录保持一致
        start = mergedStart
        end = mergedEnd
        // 同一笔 save 内改本记录并删除相邻记录；失败整笔回滚，避免「删了一条、另一条没变」
        context.delete(o)
        guard commitOrRollback() else {
            pendingMerge = nil
            return
        }
        // 落库成功后再清系统日历映射（顺手记墓碑）：否则同步会把它当新事件导回来；失败则映射不丢
        if let neighborUUID { EventKitSync.shared.unmapEvent(neighborUUID) }
        pendingMerge = nil
        Haptics.success()
        dismiss()
    }

    private func deleteRecord() {
        guard let e = target.event else {
            dismiss()
            return
        }
        guard e.managedObjectContext === context, !e.isDeleted else {
            dismiss()
            return
        }
        let uuid = e.id?.uuidString
        context.delete(e)
        guard commitOrRollback() else { return }
        // 落库成功后再清同步映射（顺手记墓碑）：否则这条记录若来自系统日历导入，下次同步会被导回来
        if let uuid { EventKitSync.shared.unmapEvent(uuid) }
        Haptics.success()
        dismiss()
    }

    // MARK: - 拆分

    /// 至少每段 1 分钟，故段数上限 = 总分钟数，且最多 6 段
    private var splitMaxSegments: Int {
        min(6, max(0, Int(end.timeIntervalSince(start) / 60)))
    }

    /// 把一条记录拆成多段：原记录保留第一段，其后每段新建一条，最后只保存一次。
    /// 原记录 id 不变（保留 EventKitSync 映射），新段各自生成新 UUID。
    private func performSplit(_ points: [Date]) {
        guard !wasRunning, let e = target.event,
              e.managedObjectContext === context, !e.isDeleted,
              let firstCut = points.first else {
            dismiss()
            return
        }
        // 面板按编辑器当前状态计算分割点；先把表单值落到原记录，保证各段与预览一致
        e.start = start
        e.note = note
        e.category = category
        e.end = firstCut

        var previous = firstCut
        for next in Array(points.dropFirst()) + [end] {
            let segment = TimeEvent(context: context)
            segment.id = UUID()
            segment.start = previous
            segment.end = next
            segment.note = note
            segment.category = category
            previous = next
        }

        // 原记录改动与新增分段同笔提交；失败回滚，不留下拆了一半的分段
        guard commitOrRollback() else { return }
        Haptics.success()
        dismiss()
    }
}

// MARK: - 拆分面板

/// 只负责选段数与分割点，确认后交给 EventEditor 统一落库。
fileprivate struct EventSplitPanel: View {
    @Environment(\.dismiss) private var dismiss

    private let start: Date
    private let end: Date
    private let maxSegments: Int
    private let onConfirm: ([Date]) -> Void

    @State private var splitCount: Int
    @State private var splitPoints: [Date]

    init(start: Date, end: Date, onConfirm: @escaping ([Date]) -> Void) {
        self.start = start
        self.end = end
        self.onConfirm = onConfirm

        let total = max(60, end.timeIntervalSince(start))
        let limit = max(2, min(6, Int(total / 60)))
        self.maxSegments = limit

        _splitCount = State(initialValue: 2)
        _splitPoints = State(initialValue: Self.initialPoints(
            count: 2, start: start, end: end
        ))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Stepper(value: countBinding, in: 2...maxSegments) {
                        Text("段数：\(splitCount)")
                    }
                } footer: {
                    Text("可选 2–\(maxSegments) 段，每段不少于 1 分钟。")
                }

                Section("分割点") {
                    ForEach(splitPoints.indices, id: \.self) { index in
                        DatePicker(
                            "分割点 \(index + 1)",
                            selection: pointBinding(index),
                            displayedComponents: [.hourAndMinute]
                        )
                    }
                }

                Section("预览") {
                    ForEach(0..<splitCount, id: \.self) { index in
                        let bounds = segmentBounds(index)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("第 \(index + 1) 段")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            HStack {
                                Text("\(Fmt.clock(bounds.start)) – \(Fmt.clock(bounds.end))")
                                    .monospacedDigit()
                                Spacer()
                                Text(Fmt.duration(bounds.end.timeIntervalSince(bounds.start)))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("拆分记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("拆分") {
                        onConfirm(Self.normalized(splitPoints, start: start, end: end))
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }

    /// 段数变化时同步重建均匀分割点（一次到位，避免数组与段数短暂不匹配）
    private var countBinding: Binding<Int> {
        Binding(
            get: { splitCount },
            set: { newValue in
                let value = min(max(2, newValue), maxSegments)
                guard value != splitCount else { return }
                splitCount = value
                splitPoints = Self.initialPoints(count: value, start: start, end: end)
            }
        )
    }

    /// 单个分割点：选择后保持原事件 start 所在日期，并按前后相邻边界 ±60 秒即时钳制
    private func pointBinding(_ index: Int) -> Binding<Date> {
        Binding(
            get: {
                splitPoints.indices.contains(index) ? splitPoints[index] : start
            },
            set: { newValue in
                guard splitPoints.indices.contains(index) else { return }
                let picked = anchored(newValue)
                let lower = (index == 0 ? start : splitPoints[index - 1])
                    .addingTimeInterval(60)
                let upper = (index == splitPoints.count - 1 ? end : splitPoints[index + 1])
                    .addingTimeInterval(-60)
                let clamped = min(max(picked, lower), max(lower, upper))
                if splitPoints[index] != clamped {
                    splitPoints[index] = clamped
                }
            }
        )
    }

    /// 第 index 段（0 起）的起止：第一段从原 start 开始，最后一段到原 end 结束
    private func segmentBounds(_ index: Int) -> (start: Date, end: Date) {
        let lower: Date
        if index == 0 {
            lower = start
        } else {
            lower = splitPoints.indices.contains(index - 1) ? splitPoints[index - 1] : start
        }
        let upper: Date
        if index >= splitCount - 1 || !splitPoints.indices.contains(index) {
            upper = end
        } else {
            upper = splitPoints[index]
        }
        return (lower, upper)
    }

    // MARK: 分割点计算

    /// 初始分割点：优先用「均匀分布 + 四舍五入到分钟」；
    /// 时长只比 count 分钟多一点点时分钟取整会挤掉最小间隔，退回按秒精确均分
    private static func initialPoints(count: Int, start: Date, end: Date) -> [Date] {
        let rounded = normalized(
            evenlyDivided(count: count, start: start, end: end),
            start: start,
            end: end
        )
        if isValid(rounded, start: start, end: end) {
            return rounded
        }
        return exactDivided(count: count, start: start, end: end)
    }

    /// 在 start…end 内均匀取 count-1 个点，四舍五入到分钟
    private static func evenlyDivided(count: Int, start: Date, end: Date) -> [Date] {
        guard count > 1 else { return [] }
        let total = max(60, end.timeIntervalSince(start))
        return (1..<count).map { index in
            let offset = total * Double(index) / Double(count)
            return minuteRounded(start.addingTimeInterval(offset))
        }
    }

    /// 按秒精确均分：每段先保底 60 秒，剩余时长再平均摊到各段
    private static func exactDivided(count: Int, start: Date, end: Date) -> [Date] {
        guard count > 1 else { return [] }
        let total = max(60, end.timeIntervalSince(start))
        let slack = max(0, total - Double(count) * 60)
        return (1..<count).map { index in
            start.addingTimeInterval(
                Double(index) * 60 + slack * Double(index) / Double(count)
            )
        }
    }

    /// 分割点是否严格递增，且与起止、相邻点都至少间隔 60 秒
    private static func isValid(_ points: [Date], start: Date, end: Date) -> Bool {
        guard !points.isEmpty else { return false }
        var previous = start
        for point in points {
            if point.timeIntervalSince(previous) < 60 { return false }
            previous = point
        }
        return end.timeIntervalSince(previous) >= 60
    }

    private static func minuteRounded(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded() * 60)
    }

    /// 保证分割点严格递增、与起止及相邻分割点至少间隔 60 秒
    private static func normalized(_ points: [Date], start: Date, end: Date) -> [Date] {
        guard !points.isEmpty else { return [] }
        var out = points
        for index in out.indices {
            let lower = (index == 0 ? start : out[index - 1]).addingTimeInterval(60)
            if out[index] < lower { out[index] = lower }
        }
        for index in out.indices.reversed() {
            let upper = (index == out.count - 1 ? end : out[index + 1]).addingTimeInterval(-60)
            if out[index] > upper { out[index] = upper }
        }
        return out
    }

    /// 把 DatePicker 选出的时:分锚回原事件 start 所在的那一天；
    /// 跨零点的事件若选出的时刻早于开始时刻，视为次日，否则午夜后的分割点无法表示
    private func anchored(_ time: Date) -> Date {
        let candidate = Self.combine(dayFrom: start, timeFrom: time)
        let calendar = Calendar.current
        let crossesMidnight = calendar.startOfDay(for: end) > calendar.startOfDay(for: start)
        if crossesMidnight && candidate < start {
            return calendar.date(byAdding: .day, value: 1, to: candidate) ?? candidate
        }
        return candidate
    }

    /// 把 DatePicker 选出的时:分拼回原事件 start 所在的那一天
    private static func combine(dayFrom day: Date, timeFrom time: Date) -> Date {
        let calendar = Calendar.current
        let dayParts = calendar.dateComponents([.year, .month, .day], from: day)
        let timeParts = calendar.dateComponents([.hour, .minute], from: time)
        var comps = DateComponents()
        comps.year = dayParts.year
        comps.month = dayParts.month
        comps.day = dayParts.day
        comps.hour = timeParts.hour
        comps.minute = timeParts.minute
        comps.second = 0
        return calendar.date(from: comps) ?? time
    }
}
