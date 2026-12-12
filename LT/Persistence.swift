import CoreData
import SwiftUI

// MARK: - 实体类

@objc(TimeCategory) final class TimeCategory: NSManagedObject {
    override func willSave() { stampSyncUpdatedAt() }
}
@objc(TimeEvent) final class TimeEvent: NSManagedObject {
    override func willSave() { stampSyncUpdatedAt() }
}
@objc(PlanItem) final class PlanItem: NSManagedObject {
    override func willSave() { stampSyncUpdatedAt() }
}
@objc(TodoItem) final class TodoItem: NSManagedObject {
    override func willSave() { stampSyncUpdatedAt() }
}
@objc(DailyNote) final class DailyNote: NSManagedObject {
    override func willSave() { stampSyncUpdatedAt() }
}
@objc(PeriodNote) final class PeriodNote: NSManagedObject {
    override func willSave() { stampSyncUpdatedAt() }
}

extension TimeCategory: Identifiable {}
extension TimeEvent: Identifiable {}
extension PlanItem: Identifiable {}
extension TodoItem: Identifiable {}
extension DailyNote: Identifiable {}
extension PeriodNote: Identifiable {}

extension NSManagedObject {
    /// 云同步打戳：对象被保存（新增或属性变化）时更新 updatedAt，LWW 合并用它判新旧。
    /// - 用 primitive 读写避免触发变更通知死循环；刚打过戳（第二次 willSave 轮次）就跳过；
    /// - 合并远端数据 / 导入备份时，CloudSync 会往 context.userInfo 放 bypass 标志，
    ///   此时跳过打戳、保留远端/备份自带的时间戳（否则本机时间恒新，远端修改永远判负）。
    func stampSyncUpdatedAt() {
        guard !isDeleted else { return }
        if let ctx = managedObjectContext,
           ctx.userInfo[CloudSync.stampBypassUserInfoKey] != nil { return }
        let now = Date()
        if let old = primitiveValue(forKey: "updatedAt") as? Date {
            // 与旧值几乎相同（刚打过）→ 跳过；时钟回拨（old 在未来）→ 也重打，
            // 但取 max(now, old+ε) 保单调：时间戳永不倒退（冻结在未来会毒化整条 LWW 链），
            // 回拨窗口内每次编辑至少前进 1ms，编辑先后关系仍正确
            let delta = now.timeIntervalSince(old)
            guard delta > 0.001 || delta < -0.001 else { return }
            let stamp = max(now, old.addingTimeInterval(0.001))
            setPrimitiveValue(stamp, forKey: "updatedAt")
            return
        }
        setPrimitiveValue(now, forKey: "updatedAt")
    }
}

// MARK: - 属性

extension TimeCategory {
    @NSManaged var id: UUID?
    /// 最后修改时刻（云同步 LWW 判新）；旧库轻量迁移补列后为 nil，首次保存时补戳
    @NSManaged var updatedAt: Date?
    @NSManaged var name: String
    @NSManaged var colorHex: String
    @NSManaged var icon: String
    @NSManaged var isArchived: Bool
    @NSManaged var order: Int32
    /// 每日目标时长（秒），0 = 不设目标
    @NSManaged var dailyTarget: Int32
    @NSManaged var events: NSSet?
    /// 父分类（nil = 顶级分类）；两级层级，子分类不能再挂子分类
    @NSManaged var parent: TimeCategory?
    /// 子分类集合
    @NSManaged var children: NSSet?

    var tint: Color { Color(hex: colorHex) }
    var targetSeconds: TimeInterval { TimeInterval(dailyTarget) }

    /// 是否为子分类
    var isSubcategory: Bool { parent != nil }
    /// 顶级祖先（两级层级下：子分类的父，或自身）
    var topLevelParent: TimeCategory { parent ?? self }
    /// 按 order → name → id 排好序的子分类（稳定全序）。
    /// 只按 order 排时，同父下新建的子分类 order 可能全是同一个值（历史数据 / 外部导入），
    /// Swift 的 sorted 不是稳定排序，每次重算（例如编辑任意一条记录后列表刷新）
    /// 顺序都可能变；末尾用 id 兜底成全序，任何情况下顺序都一致。
    var sortedChildren: [TimeCategory] {
        ((children as? Set<TimeCategory>) ?? []).sorted { a, b in
            if a.order != b.order { return a.order < b.order }
            if a.name != b.name { return a.name < b.name }
            let aid = a.id?.uuidString ?? String(describing: a.objectID)
            let bid = b.id?.uuidString ?? String(describing: b.objectID)
            return aid < bid
        }
    }
    /// 层级显示名：子分类显示「父·子」，顶级显示自身名
    var hierarchicalName: String {
        if let p = parent { return "\(p.name)·\(name)" }
        return name
    }

    convenience init(context: NSManagedObjectContext) {
        let entity = NSEntityDescription.entity(forEntityName: "TimeCategory", in: context)!
        self.init(entity: entity, insertInto: context)
        id = UUID()
        name = "新分类"
        colorHex = "#8E8E93"
        icon = "circle"
        isArchived = false
        order = 1000
        dailyTarget = 0
    }
}

extension TimeEvent {
    @NSManaged var id: UUID?
    @NSManaged var updatedAt: Date?
    @NSManaged var note: String
    @NSManaged var start: Date?
    @NSManaged var end: Date?
    @NSManaged var category: TimeCategory?

    var tint: Color { category?.tint ?? Color(hex: "#8E8E93") }
    var duration: TimeInterval {
        max(0, (end ?? Date()).timeIntervalSince(start ?? Date()))
    }

    convenience init(context: NSManagedObjectContext) {
        let entity = NSEntityDescription.entity(forEntityName: "TimeEvent", in: context)!
        self.init(entity: entity, insertInto: context)
        id = UUID()
        note = ""
        start = Date()
        end = nil
        category = nil
    }
}

extension PlanItem {
    @NSManaged var id: UUID?
    @NSManaged var updatedAt: Date?
    @NSManaged var date: Date?
    @NSManaged var text: String
    @NSManaged var isDone: Bool
    /// 安排到哪个小时（0…23），-1 = 未安排具体时间；由 startMinute 派生双写，供通知/备份/云同步等旧口径使用
    @NSManaged var hour: Int16
    /// 开始时刻（当天 0 点起的分钟数，0…1439），-1 = 未安排具体时间。
    /// 分钟级时间轴用它精确定位计划块；旧数据只有 hour，读取走 startMinuteResolved 兜底。
    @NSManaged var startMinute: Int16
    /// 结束时刻（当天 0 点起的分钟数，startMinute+5…1440），-1 = 未安排具体时间
    @NSManaged var endMinute: Int16
    /// 手动排列顺序（日计划页「调整顺序」用；同一天内数值小的在前）。
    /// 旧库轻量迁移默认 0，未排时段的条目在 sortOrder 相同时再按文字排序兜底。
    @NSManaged var sortOrder: Int32

    /// 兼容旧数据的开始分钟：没有 startMinute 时按整数小时兜底
    var startMinuteResolved: Int {
        if startMinute >= 0 { return Int(startMinute) }
        if hour >= 0 { return Int(hour) * 60 }
        return -1
    }

    /// 兼容旧数据的结束分钟：默认一小时，至少 5 分钟
    var endMinuteResolved: Int {
        if startMinute >= 0 {
            let s = Int(startMinute)
            // startMinute 极端值 1439 时 s+5 会越过 1440，外层必须再夹一次
            return min(1440, max(s + 5, Int(max(0, endMinute))))
        }
        if hour >= 0 { return min(1440, Int(hour) * 60 + 60) }
        return -1
    }

    /// 是否安排了具体时段（分钟级）
    var isScheduled: Bool { startMinuteResolved >= 0 }

    /// 统一写入时段：同时维护 hour（整数小时）保持旧口径可用
    func setSchedule(startMinute sm: Int, endMinute em: Int) {
        // startMinute 上限 1435：s+5 才能不越过 1440（曾允许 1439 → 写入 endMinute=1444 的越界数据）
        let s = max(0, min(1435, sm))
        let e = max(s + 5, min(1440, em))
        startMinute = Int16(s)
        endMinute = Int16(e)
        hour = Int16(s / 60)
    }

    /// 清回「未安排时段」
    func clearSchedule() {
        startMinute = -1
        endMinute = -1
        hour = -1
    }

    /// 当天末尾的排序值：当天已有条目的最大 sortOrder +1（当天没有条目时为 0）。
    /// 新建条目（日页输入框、计划块编辑器）都按这个口径排到当天末尾。
    /// sortOrder 是 Int32：云同步 / 导入用 Int32(clamping:) 夹过值，极端数据可能已是 Int32.max，
    /// 这里做饱和加法（超过 Int32.max - 1 就钳在 Int32.max），避免 +1 溢出 trap。
    static func sortOrderAtEnd(of items: [PlanItem]) -> Int32 {
        let maxOrder = items.map { $0.sortOrder }.max() ?? -1
        return maxOrder >= Int32.max - 1 ? Int32.max : maxOrder + 1
    }

    /// 改日期时用的排序值：目标日期已有同序号的未排时段条目时排到当天末尾，
    /// 没有撞号就保持原 sortOrder 不变（只换日期不该打乱原有顺序）。
    /// 已排时段按时刻排序、sortOrder 不参与，原样返回。
    func sortOrderAfterMoving(to day: Date, in context: NSManagedObjectContext) -> Int32 {
        guard !isScheduled else { return sortOrder }
        let siblings = LTData.fetchPlanItems(on: day, in: context)
            .filter { !$0.isScheduled && $0.objectID != objectID }
        guard siblings.contains(where: { $0.sortOrder == sortOrder }) else { return sortOrder }
        return Self.sortOrderAtEnd(of: siblings)
    }

    convenience init(context: NSManagedObjectContext) {
        let entity = NSEntityDescription.entity(forEntityName: "PlanItem", in: context)!
        self.init(entity: entity, insertInto: context)
        id = UUID()
        date = Date()
        text = ""
        isDone = false
        hour = -1
        startMinute = -1
        endMinute = -1
        sortOrder = 0
    }
}

extension TodoItem {
    @NSManaged var id: UUID?
    @NSManaged var updatedAt: Date?
    @NSManaged var title: String
    @NSManaged var isDone: Bool
    @NSManaged var createdAt: Date?
    @NSManaged var dueDate: Date?
    /// 周期规则："hour:N"=每 N 小时，"day:N"=每 N 天，"week:N"=每 N 周，"month:N"=每 N 月，"year:N"=每 N 年；nil=一次性
    @NSManaged var repeatRule: String?
    /// 上一次勾选完成的日期（周期待办用它推算下次应完成日）
    @NSManaged var lastDoneDate: Date?
    /// 循环结束日：nil = 永不结束。只在 repeatRule 非 nil 时有意义；
    /// 由编辑器写入「只选日期」的当天 0 点，比较时按整日口径（见 isRepeatEnded）
    @NSManaged var repeatEndDate: Date?

    /// 周期说明文案（如「每 3 天」「每周」），非周期返回 nil
    var repeatText: String? {
        guard let rule = repeatRule, let sep = rule.firstIndex(of: ":") else { return nil }
        let kind = String(rule[..<sep])
        let n = Int(String(rule[rule.index(after: sep)...])) ?? 1
        switch kind {
        case "hour": return n == 1 ? "每小时" : "每 \(n) 小时"
        case "day": return n == 1 ? "每天" : "每 \(n) 天"
        case "week": return n == 1 ? "每周" : "每 \(n) 周"
        case "month": return n == 1 ? "每月" : "每 \(n) 个月"
        case "year": return n == 1 ? "每年" : "每 \(n) 年"
        default: return nil
        }
    }

    /// 本轮是否已被「撤销完成」：循环待办撤销本轮时保留 lastDoneDate 作周期序列锚点
    /// （旧写法置 nil 会让 nextDueDate 退回几个月前的首轮 dueDate，序列倒退、还马上变成逾期），
    /// 改用已有的 isDone = true 记下「这一轮跳过」这一个状态位：
    ///   - 不进今天列表（isDueForList = false）、不算完成进度（doneThisRound = false）；
    ///   - 下一轮仍按「锚点 + 周期」算（nextDueDate），落在待办页「将来」区与时间线未来日卡；
    ///   - 标记只在「下一轮还没到」期间有效：下一轮时刻一到自动失效，重新回到今天的待办，
    ///     否则撤销一次就永久跳过，之后再也不提醒。
    /// 只借用 isDone 这一个已有布尔位，不新增 Core Data 字段（避免迁移与云同步风险）。
    /// 循环待办的 isDone 因此不再恒 false，但读 isDone 的路径都按 repeatRule 分支
    ///（EventKit 回写 / 通知调度 / 计划页循环分支均只认 doneThisRound），一次性待办语义不变。
    var skippedThisRound: Bool {
        guard repeatRule != nil, isDone, lastDoneDate != nil else { return false }
        guard let next = nextDueDate else { return false }
        return next > Date()
    }

    /// 周期待办当前周期是否已勾过（已勾则本轮不再出现在待办里）。
    /// 撤销本轮时 lastDoneDate 保留作锚点、另由 skippedThisRound 记「本轮已撤销」，
    /// 所以这里必须先排除撤销态，否则撤销后到下一轮之间的整段又会被算成「已完成」。
    var doneThisRound: Bool {
        guard repeatRule != nil, !skippedThisRound else { return false }
        return lastDoneCountsForRound
    }

    /// 只看锚点（lastDoneDate）是否还算「当前这一轮里勾过」，不含撤销标记。
    /// doneThisRound 对外语义与 toggleDone「撤销后再勾是否跨轮」共用这一份口径：
    /// 同日/同一小时窗内再勾 = 恢复本轮完成（锚点不动）；跨日再勾 = 按现在完成（锚点改成现在）。
    private var lastDoneCountsForRound: Bool {
        guard repeatRule != nil, let last = lastDoneDate else { return false }
        let cal = Calendar.current
        let parts = repeatRule!.split(separator: ":", maxSplits: 1)
        let kind = parts.first.map(String.init) ?? ""
        let n = parts.count > 1 ? (Int(parts[1]) ?? 1) : 1
        switch kind {
        case "hour":
            // 本轮已勾 = 最近 N 小时内勾过（与 nextDueDate 的 N 对齐，之前固定 -1h 是错的）。
            // 判据是 last > now − N小时，等价于 last + N小时 > now；原式误写成
            // last − N小时 > now（对任何过去的完成恒 false，每小时待办勾完永远显示未勾——已修正，勿改回）。
            // date(byAdding:) 对 Date 理论上不返回 nil，兜底 last 时结果为 false（安全方向）
            return (cal.date(byAdding: .hour, value: n, to: last) ?? last) > Date()
        case "week":
            // 周界与全 App 统一用 ISO 周一开头：Calendar.current 在 zh_CN 下周日开头，
            // 周日勾的「每周」待办会一路算「本周已勾」到下周六，与周统计的切周点错位
            return LTData.iso.isDate(last, equalTo: Date(), toGranularity: .weekOfYear)
        case "month":
            return cal.isDate(last, equalTo: Date(), toGranularity: .month)
        case "year":
            return cal.isDate(last, equalTo: Date(), toGranularity: .year)
        default:
            return LTData.isSameDay(last, Date())
        }
    }

    /// 首轮截止日（dueDate）是否带**明确时刻**：编辑器「只选日期」存当天 0 点，
    /// 时/分都为 0 就按纯日期处理。带明确时刻的循环待办，后续每一轮都该落回这个钟点
    ///（见 nextDueDate）：否则「每 3 天 17:00」在 10:54 勾完成，下一轮就被带偏成 10:54，
    /// 之后每轮都漂在勾选时刻上（条目名「今日17:00」与实际时刻对不上）。
    private var repeatHasDueClock: Bool {
        guard let rule = repeatRule, let sep = rule.firstIndex(of: ":") else { return false }
        // hour 类按「上次完成 + N 小时」滚动对齐，钟点是相对量，不能被钉回首轮时刻
        if String(rule[..<sep]) == "hour" { return false }
        guard let due = dueDate else { return false }
        let comps = Calendar.current.dateComponents([.hour, .minute], from: due)
        return (comps.hour ?? 0) != 0 || (comps.minute ?? 0) != 0
    }

    /// 把 date 的「时/分」换成 reference 的时/分（秒归 0），**年月日不动**。
    /// 日期部分先取分量再重建，跨 DST 由 Calendar 处理（当天不存在的钟点由 cal.date(from:) 顺延或返回 nil，
    /// nil 时调用方退回未对齐的值，宁可不改也不丢日期）。
    private static func clockAligned(_ date: Date, clockOf reference: Date,
                                     calendar cal: Calendar) -> Date? {
        var comps = cal.dateComponents([.year, .month, .day], from: date)
        let clock = cal.dateComponents([.hour, .minute], from: reference)
        comps.hour = clock.hour
        comps.minute = clock.minute
        comps.second = 0
        return cal.date(from: comps)
    }

    /// 下次应完成日：从未勾过的，截止日就是首轮；勾过则从上次完成往后推。
    /// 首轮截止日带明确时刻（非 0 点）时，推出来的下一轮要把时/分落回 dueDate 的钟点：
    /// 例 dueDate = 12/12 17:00、day:3，10:54 勾完成 → 下一轮 12/15 17:00（不是 12/15 10:54），
    /// 18:30 勾完成 → 仍是 12/15 17:00。日期仍按「上次完成 + 周期」用 Calendar 推（跨月/跨年/跨 DST 不按秒数），
    /// 只换钟点，所以勾得早/晚都不影响「哪天」。
    /// 纯日期（dueDate 存当天 0 点）维持旧口径：锚点 + 周期、保留完成时刻，不要改成对齐钟点。
    /// hour 类周期也不套这一层：每 N 小时必须从上次完成时刻往前滚（见 lastDoneCountsForRound 的「勿改回」注释）。
    var nextDueDate: Date? {
        guard let rule = repeatRule, let sep = rule.firstIndex(of: ":") else { return dueDate }
        if lastDoneDate == nil { return dueDate }
        let kind = String(rule[..<sep])
        let n = Int(String(rule[rule.index(after: sep)...])) ?? 1
        let base = lastDoneDate ?? Date()
        let cal = Calendar.current
        let advanced: Date
        switch kind {
        case "hour": advanced = cal.date(byAdding: .hour, value: n, to: base) ?? base
        case "day": advanced = cal.date(byAdding: .day, value: n, to: base) ?? base
        case "week": advanced = cal.date(byAdding: .weekOfYear, value: n, to: base) ?? base
        case "month": advanced = cal.date(byAdding: .month, value: n, to: base) ?? base
        case "year": advanced = cal.date(byAdding: .year, value: n, to: base) ?? base
        default: return dueDate
        }
        if repeatHasDueClock, let due = dueDate,
           let aligned = TodoItem.clockAligned(advanced, clockOf: due, calendar: cal) {
            return aligned
        }
        return advanced
    }

    /// 有效截止时刻：循环待办看本轮 nextDueDate（首轮即 dueDate），一次性看 dueDate。
    /// 排序与行尾时间角标统一用它——勾过一次后 dueDate 还是旧首轮日期，直接显示会出现
    /// 「徽标写 11月28日 17:00，却排在今天 16:00 后面」这种错位。
    var effectiveDue: Date? {
        if repeatRule != nil { return nextDueDate }
        return dueDate
    }

    /// 行尾角标 / 日卡时刻该显示的截止：循环已结束（isRepeatEnded）时已经没有「下一轮」可显示，
    /// 退回锚点那一轮（lastDoneDate：被撤销的完成 / 补勾的最后一轮）；
    /// 其余情况与 effectiveDue 一致（循环看下一轮、一次性看 dueDate）。
    var displayDue: Date? {
        if isRepeatEnded { return lastDoneDate ?? effectiveDue }
        return effectiveDue
    }

    /// 循环是否已结束：算出的「下一轮」落在结束日之后 → 不再到期。
    /// 一次性待办（repeatRule == nil）与「永不结束」（repeatEndDate == nil）恒为 false。
    /// 结束日由编辑器存当天 0 点、只精确到日期，所以按**整日**比较：
    /// 下一轮落在结束日当天仍算有效（当天下午该提醒的那轮不该因为 0 点边界被误判成已结束）。
    /// 只影响「是否还会到期」，不影响 doneThisRound（已经勾过的那一轮仍显示完成态）。
    var isRepeatEnded: Bool {
        guard repeatRule != nil, let end = repeatEndDate else { return false }
        guard let next = nextDueDate else { return false }
        return LTData.startOfDay(next) > LTData.startOfDay(end)
    }

    /// 撤销了「循环最后一轮」：本轮被跳过、算出的下一轮又已越过结束日。
    /// 这种条目没有「下一次」可退，但也不该整条消失——isDone 还留着跳过标记，
    /// 要是待办页三区与时间线今日卡一起不画，用户再也勾不回来，标记就永久残留
    ///（审查 P1-3）。所以待办页把它留在「待办」区、时间线今日卡照画（见 isDueForList / dayTodos），
    /// 点圆圈即补勾这一轮（toggleDone 撤销态分支）。也覆盖「skip 到点失效后才越过结束日」的残留态：
    /// 那时 skippedThisRound 已经是 false，只剩 isDone 与结束日，同样不能让它消失。
    var isSkipAfterEnd: Bool {
        guard repeatRule != nil, isRepeatEnded else { return false }
        // isDone = 上一轮被撤销的标记；doneThisRound 为 true 说明这一轮已经补勾完成，不算「未完成」
        return isDone && !doneThisRound
    }

    /// 今天（或逾期）需要出现在待办列表里
    var isDueForList: Bool {
        if repeatRule == nil { return !isDone }
        // 撤销了「循环最后一轮」：没有下一轮了，但这一轮还没补勾——留在「待办」区，别整条消失
        if isRepeatEnded { return isSkipAfterEnd }
        if doneThisRound { return false }
        // 本轮被撤销过：下一轮还没到之前不要作为「逾期」冒回今天列表
        //（撤销后的那一条应落在「将来」区，见 skippedThisRound）
        if skippedThisRound { return false }
        guard let due = nextDueDate else { return true }
        return due <= Date()
    }

    /// 周期解析：(单位, 步长≥1)；非循环返回 nil
    private var repeatParts: (kind: String, step: Int)? {
        guard let rule = repeatRule, let sep = rule.firstIndex(of: ":") else { return nil }
        let kind = String(rule[..<sep])
        let n = max(1, Int(String(rule[rule.index(after: sep)...])) ?? 1)
        return (kind, n)
    }

    private static func calendarComponent(_ kind: String) -> Calendar.Component? {
        switch kind {
        case "hour": return .hour
        case "day": return .day
        case "week": return .weekOfYear
        case "month": return .month
        case "year": return .year
        default: return nil
        }
    }

    /// 各周期的平均时长：只用来粗估第几轮，再用日历精确算（月/年长度不均匀）
    private static func averageSeconds(_ kind: String) -> TimeInterval {
        switch kind {
        case "hour": return 3600
        case "day": return 86400
        case "week": return 604800
        case "month": return 2629800
        default: return 31557600
        }
    }

    /// 循环待办在指定某天的「一轮」时刻：当天有安排返回该时刻，否则 nil。
    /// 从锚点（上次完成时刻 → 没有则首轮截止日 → 再没有则创建时刻）按周期往后推序列：
    /// 12.4 起每 3 天 → 12.4、12.7、12.10… 每天都有一轮；落在循环结束日之后的那轮不算。
    /// 时间线日视图靠它把循环待办画在每一个该出现的日期上，而不是只画今天。
    func repeatOccurrence(on day: Date) -> Date? {
        guard let (kind, n) = repeatParts,
              let component = TodoItem.calendarComponent(kind),
              let anchor = lastDoneDate ?? dueDate ?? createdAt else { return nil }
        let cal = Calendar.current
        let dayStart = LTData.startOfDay(day)
        guard let dayEnd = cal.date(byAdding: .day, value: 1, to: dayStart) else { return nil }
        // 用平均时长估一个 k（可能差 1~2 轮），再用日历精确前后微调
        var k = max(0, Int(floor(dayStart.timeIntervalSince(anchor) / (Double(n) * TodoItem.averageSeconds(kind)))) - 1)
        var candidate = cal.date(byAdding: component, value: n * k, to: anchor) ?? anchor
        while k > 0, let prev = cal.date(byAdding: component, value: -n, to: candidate), prev >= dayStart {
            candidate = prev
            k -= 1
        }
        while candidate < dayStart {
            guard let next = cal.date(byAdding: component, value: n, to: candidate), next > candidate else { return nil }
            candidate = next
        }
        // 与 nextDueDate 同一口径：首轮 dueDate 带明确时刻的循环，每一轮的钟点都落回那个时/分，
        // 否则时间线未来日卡 / 日视图时间轴会按勾选时刻（如 10:54）画，与待办页「下一轮 17:00」对不上。
        // hour 类不套（见 repeatHasDueClock）；纯日期原样返回。
        if repeatHasDueClock, let due = dueDate,
           let aligned = TodoItem.clockAligned(candidate, clockOf: due, calendar: cal) {
            candidate = aligned
        }
        guard candidate < dayEnd else { return nil }
        // 循环结束日按整日比较：这一轮落在结束日当天仍算有效
        if let end = repeatEndDate, LTData.startOfDay(candidate) > LTData.startOfDay(end) { return nil }
        return candidate
    }

    /// 某一天的完成态（时间线日卡用）：今天看本轮是否勾过（循环）/ isDone（一次性）；
    /// 其它日期只认「上次完成时刻正好落在那天」——只存最近一次完成时刻，更早的无法回溯
    func isDone(on day: Date) -> Bool {
        if repeatRule == nil { return isDone }
        if LTData.isSameDay(day, Date()) { return doneThisRound }
        guard let last = lastDoneDate else { return false }
        // 完成又被撤销的那一轮不算「那天已完成」：时间线历史日卡别把它画成勾上（审查 P2-2）。
        // skip 标记只在下一轮前有效；越过结束日（isSkipAfterEnd）则一直有效。
        // 剩余窗口（非 ended 的 skip 到点失效后）没有额外状态能区分「真完成」与「撤销残留」，按完成画。
        if skippedThisRound || isSkipAfterEnd { return false }
        return LTData.isSameDay(last, day)
    }

    /// 勾选切换：一次性待办翻转 isDone 并记变更时刻；循环待办在「本轮完成 ↔ 本轮撤销」之间来回。
    /// 循环待办两种状态都用已有字段表达，撤销时锚点（lastDoneDate）不动：
    ///   - 本轮完成：lastDoneDate = 勾选时刻、isDone = false（下一轮 = 勾选时刻 + 周期）；
    ///   - 本轮撤销：保留 lastDoneDate，isDone = true 作「本轮跳过」标记 →
    ///     doneThisRound 立刻变 false 但不进今天列表，下一轮仍是「上次完成 + 周期」（不会倒退），
    ///     该条落在待办页「将来」区并显示下一次应做时刻；
    ///   - 再勾一次 = 恢复本轮完成；同一轮内只清 isDone、锚点不动，撤销→勾选→撤销 因此幂等、序列不漂移。
    /// 一次性待办的 lastDoneDate 仍充当「最后状态变更时刻」：EventKit 双向同步靠它和
    /// 上次同步时刻比较，判断本地勾选与系统勾选谁更新（勾与取消都要记，否则取消无法判新旧）
    func toggleDone() {
        if repeatRule == nil {
            isDone.toggle()
            lastDoneDate = Date()
            return
        }
        // 撤销态优先：本轮已被跳过时点圆圈 = 补勾完成，跨日也能一次点回去（审查 P2-4）
        if skippedThisRound {
            if lastDoneCountsForRound {
                isDone = false     // 还在同一轮内：只清标记，锚点不动（反复勾/撤销不漂移下一次时刻）
            } else {
                lastDoneDate = Date()  // 已跨日/跨轮：锚点改成现在，否则 doneThisRound 仍 false、点一次没反应
                isDone = false
            }
        } else if doneThisRound {
            isDone = true          // 撤销本轮：只打「本轮跳过」标记，lastDoneDate 留作序列锚点
        } else {
            lastDoneDate = Date()  // 勾选本轮：锚点 = 实际完成时刻，并清掉可能残留的跳过标记
            isDone = false
        }
    }

    convenience init(context: NSManagedObjectContext) {
        let entity = NSEntityDescription.entity(forEntityName: "TodoItem", in: context)!
        self.init(entity: entity, insertInto: context)
        id = UUID()
        title = ""
        isDone = false
        createdAt = Date()
        dueDate = nil
        repeatRule = nil
        lastDoneDate = nil
        repeatEndDate = nil
    }
}

extension DailyNote {
    @NSManaged var id: UUID?
    @NSManaged var updatedAt: Date?
    @NSManaged var date: Date?
    @NSManaged var morning: String
    @NSManaged var evening: String

    convenience init(context: NSManagedObjectContext) {
        let entity = NSEntityDescription.entity(forEntityName: "DailyNote", in: context)!
        self.init(entity: entity, insertInto: context)
        id = UUID()
        date = Date()
        morning = ""
        evening = ""
    }
}

extension PeriodNote {
    @NSManaged var id: UUID?
    @NSManaged var updatedAt: Date?
    @NSManaged var anchorDate: Date?
    @NSManaged var scope: String
    @NSManaged var text: String

    convenience init(context: NSManagedObjectContext) {
        let entity = NSEntityDescription.entity(forEntityName: "PeriodNote", in: context)!
        self.init(entity: entity, insertInto: context)
        id = UUID()
        anchorDate = Date()
        scope = "week"
        text = ""
    }
}

// MARK: - 程序化模型（非可选属性全部带 defaultValue，防轻量迁移失败丢库）

enum LTModel {
    static let shared: NSManagedObjectModel = build()

    private static func attr(_ name: String, _ type: NSAttributeType, optional: Bool = false, defaultValue def: Any? = nil) -> NSAttributeDescription {
        let a = NSAttributeDescription()
        a.name = name
        a.attributeType = type
        a.isOptional = optional
        a.defaultValue = def
        return a
    }

    private static func build() -> NSManagedObjectModel {
        let category = NSEntityDescription()
        category.name = "TimeCategory"
        category.managedObjectClassName = "TimeCategory"
        category.properties = [
            attr("id", .UUIDAttributeType, optional: true),
            // 云同步 LWW 判新的最后修改时刻；可选属性，旧库轻量迁移自动补列
            attr("updatedAt", .dateAttributeType, optional: true),
            attr("name", .stringAttributeType, defaultValue: ""),
            attr("colorHex", .stringAttributeType, defaultValue: "#8E8E93"),
            attr("icon", .stringAttributeType, defaultValue: "circle"),
            attr("isArchived", .booleanAttributeType, defaultValue: false),
            attr("order", .integer32AttributeType, defaultValue: 1000),
            attr("dailyTarget", .integer32AttributeType, defaultValue: 0),
        ]

        let event = NSEntityDescription()
        event.name = "TimeEvent"
        event.managedObjectClassName = "TimeEvent"
        event.properties = [
            attr("id", .UUIDAttributeType, optional: true),
            attr("updatedAt", .dateAttributeType, optional: true),
            attr("note", .stringAttributeType, defaultValue: ""),
            attr("start", .dateAttributeType, optional: true),
            attr("end", .dateAttributeType, optional: true),
        ]

        let plan = NSEntityDescription()
        plan.name = "PlanItem"
        plan.managedObjectClassName = "PlanItem"
        plan.properties = [
            attr("id", .UUIDAttributeType, optional: true),
            attr("updatedAt", .dateAttributeType, optional: true),
            attr("date", .dateAttributeType, optional: true),
            attr("text", .stringAttributeType, defaultValue: ""),
            attr("isDone", .booleanAttributeType, defaultValue: false),
            attr("hour", .integer16AttributeType, defaultValue: -1),
            // 分钟级时段（默认 -1 = 未排）：轻量迁移补列，旧数据读取走 hour 兜底
            attr("startMinute", .integer16AttributeType, defaultValue: -1),
            attr("endMinute", .integer16AttributeType, defaultValue: -1),
            // 手动排列顺序（日计划页「调整顺序」）：默认 0 = 未手动排序
            attr("sortOrder", .integer32AttributeType, defaultValue: 0),
        ]

        let todo = NSEntityDescription()
        todo.name = "TodoItem"
        todo.managedObjectClassName = "TodoItem"
        todo.properties = [
            attr("id", .UUIDAttributeType, optional: true),
            attr("updatedAt", .dateAttributeType, optional: true),
            attr("title", .stringAttributeType, defaultValue: ""),
            attr("isDone", .booleanAttributeType, defaultValue: false),
            attr("createdAt", .dateAttributeType, optional: true),
            attr("dueDate", .dateAttributeType, optional: true),
            attr("repeatRule", .stringAttributeType, optional: true),
            attr("lastDoneDate", .dateAttributeType, optional: true),
            // 循环结束日（可选）：新增属性走轻量迁移，旧库按 nil = 永不结束处理
            attr("repeatEndDate", .dateAttributeType, optional: true),
        ]

        let daily = NSEntityDescription()
        daily.name = "DailyNote"
        daily.managedObjectClassName = "DailyNote"
        daily.properties = [
            attr("id", .UUIDAttributeType, optional: true),
            attr("updatedAt", .dateAttributeType, optional: true),
            attr("date", .dateAttributeType, optional: true),
            attr("morning", .stringAttributeType, defaultValue: ""),
            attr("evening", .stringAttributeType, defaultValue: ""),
        ]

        let period = NSEntityDescription()
        period.name = "PeriodNote"
        period.managedObjectClassName = "PeriodNote"
        period.properties = [
            attr("id", .UUIDAttributeType, optional: true),
            attr("updatedAt", .dateAttributeType, optional: true),
            attr("anchorDate", .dateAttributeType, optional: true),
            attr("scope", .stringAttributeType, defaultValue: "week"),
            attr("text", .stringAttributeType, defaultValue: ""),
        ]

        // 关系：事件 -> 分类（删分类时事件保留、归为未分类）
        let evCat = NSRelationshipDescription()
        evCat.name = "category"
        evCat.destinationEntity = category
        evCat.isOptional = true
        evCat.minCount = 0
        evCat.maxCount = 1
        evCat.deleteRule = .nullifyDeleteRule

        let catEvents = NSRelationshipDescription()
        catEvents.name = "events"
        catEvents.destinationEntity = event
        catEvents.isOptional = true
        catEvents.minCount = 0
        catEvents.maxCount = 0
        catEvents.deleteRule = .nullifyDeleteRule

        evCat.inverseRelationship = catEvents
        catEvents.inverseRelationship = evCat
        category.properties.append(catEvents)
        event.properties.append(evCat)

        // 子分类：分类 -> 分类 的自引用父子关系（两级，父下挂子）
        // CloudKit 兼容：双方 optional + Nullify 删除规则（删父分类时子分类升为顶级，不级联删）
        let catParent = NSRelationshipDescription()
        catParent.name = "parent"
        catParent.destinationEntity = category
        catParent.isOptional = true
        catParent.minCount = 0
        catParent.maxCount = 1
        catParent.deleteRule = .nullifyDeleteRule

        let catChildren = NSRelationshipDescription()
        catChildren.name = "children"
        catChildren.destinationEntity = category
        catChildren.isOptional = true
        catChildren.minCount = 0
        catChildren.maxCount = 0
        catChildren.deleteRule = .nullifyDeleteRule

        catParent.inverseRelationship = catChildren
        catChildren.inverseRelationship = catParent
        category.properties.append(catParent)
        category.properties.append(catChildren)

        let model = NSManagedObjectModel()
        model.entities = [category, event, plan, todo, daily, period]
        return model
    }
}

// MARK: - 持久化控制器

final class PersistenceController {
    static let shared = PersistenceController()
    let container: NSPersistentContainer

    private init() {
        container = NSPersistentContainer(name: "LT", managedObjectModel: LTModel.shared)
        // 模型会随版本演进（如新增子分类关系），打开轻量迁移，
        // 否则旧库遇到新模型会直接报「不兼容」触发坏库归档
        if let desc = container.persistentStoreDescriptions.first {
            desc.shouldMigrateStoreAutomatically = true
            desc.shouldInferMappingModelAutomatically = true
            // 上面两个属性就是下面两个 option 的封装；再显式给一遍，
            // 保证任何走 addPersistentStore 的路径（含后续手写 store 加载）都带着 轻量迁移 = true
            desc.setOption(true as NSNumber, forKey: NSMigratePersistentStoresAutomaticallyOption)
            desc.setOption(true as NSNumber, forKey: NSInferMappingModelAutomaticallyOption)
        }
        container.loadPersistentStores { _, error in
            if let error {
                NSLog("LT 数据库加载失败：\(error)")
                // 不删库：把坏库连 -wal / -shm 边车文件一起挪走，旧数据仍可人工找回
                if let url = self.container.persistentStoreDescriptions.first?.url {
                    let stamp = ISO8601DateFormatter().string(from: Date())
                        .replacingOccurrences(of: ":", with: "-")
                    self.archiveStoreFiles(at: url, stamp: stamp)
                    self.container.loadPersistentStores { _, err2 in
                        if let err2 { NSLog("LT 重建数据库仍失败：\(err2)") }
                        DispatchQueue.main.async { self.seedIfNeeded() }
                    }
                    return
                }
            }
            // 只有在 store 真正加载完成后才播种：loadPersistentStores 的闭包是异步的，
            // 在闭包外直接种子时 store 可能还没就绪，会读到空库并重复插入内置分类
            DispatchQueue.main.async { self.seedIfNeeded() }
        }
        container.viewContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        container.viewContext.automaticallyMergesChangesFromParent = true
    }

    /// SQLite 库文件是「主文件 + -wal + -shm」三件套，归档坏库时不能只搬主文件，
    /// 否则残留的 WAL 会在新库上重放，把刚重建的库再次弄坏
    private func archiveStoreFiles(at url: URL, stamp: String) {
        for suffix in ["", "-wal", "-shm"] {
            let src = URL(fileURLWithPath: url.path + suffix)
            guard FileManager.default.fileExists(atPath: src.path) else { continue }
            let dst = URL(fileURLWithPath: url.path + ".broken-\(stamp)" + suffix)
            do {
                try FileManager.default.moveItem(at: src, to: dst)
            } catch {
                // 搬不动（常见于文件句柄还开着）：必须留日志——残留的 WAL 会在重建的新库上
                // 重放、把新库再次弄坏，这正是无诊断空库的主要来源
                NSLog("LT 归档坏库文件失败 \(src.lastPathComponent)：\(error)")
            }
        }
    }

    private func seedIfNeeded() {
        let context = container.viewContext
        let req = NSFetchRequest<NSFetchRequestResult>(entityName: "TimeCategory")
        let count = (try? context.count(for: req)) ?? 0
        if count == 0 {
            // 只在「从未播种过」的全新库上插内置分类：否则导入一份分类为空的备份后，
            // 每次启动 count==0 都会把用户刚清空的库重新填满 9 个预设
            // （didSeedDefaults 与 didApplyDefaultTargets 同为一次性 UserDefaults 标志）
            guard !UserDefaults.standard.bool(forKey: Self.didSeedDefaultsKey) else { return }
            // (名称, 图标, 颜色, 每日目标分钟)
            let presets: [(String, String, String, Int)] = [
                ("睡眠", "bed.double.fill", "#5856D6", 480),
                ("工作", "briefcase.fill", "#0A84FF", 480),
                ("学习", "book.fill", "#FF9500", 120),
                ("运动", "figure.run", "#FF375F", 60),
                ("娱乐", "gamecontroller.fill", "#BF5AF2", 90),
                ("餐饮", "fork.knife", "#FFCC00", 60),
                ("通勤", "car.fill", "#34C759", 60),
                ("家务", "house.fill", "#A2845E", 30),
                ("其他", "circle.fill", "#8E8E93", 0),
            ]
            for (i, preset) in presets.enumerated() {
                let c = TimeCategory(context: context)
                c.name = preset.0
                c.icon = preset.1
                c.colorHex = preset.2
                c.order = Int32(i)
                c.dailyTarget = Int32(preset.3 * 60)
            }
            try? context.save()
            UserDefaults.standard.set(true, forKey: Self.didSeedDefaultsKey)
            UserDefaults.standard.set(true, forKey: Self.didApplyTargetsKey)
            return
        }
        // 老库升级：每日目标是后加的字段，内置分类当次补一次默认目标，之后用户的 0 值不再覆盖
        guard !UserDefaults.standard.bool(forKey: Self.didApplyTargetsKey) else { return }
        let defaults: [String: Int] = [
            "睡眠": 480, "工作": 480, "学习": 120, "运动": 60,
            "娱乐": 90, "餐饮": 60, "通勤": 60, "家务": 30,
        ]
        let all = (try? context.fetch(NSFetchRequest<TimeCategory>(entityName: "TimeCategory"))) ?? []
        var changed = false
        for c in all where c.dailyTarget == 0 {
            if let minutes = defaults[c.name] {
                c.dailyTarget = Int32(minutes * 60)
                changed = true
            }
        }
        if changed { try? context.save() }
        UserDefaults.standard.set(true, forKey: Self.didApplyTargetsKey)
    }

    private static let didApplyTargetsKey = "didApplyDefaultTargets"
    private static let didSeedDefaultsKey = "didSeedDefaults"
}

// MARK: - 数据辅助

struct CategorySlice: Identifiable {
    let name: String
    let tint: Color
    var seconds: TimeInterval
    let target: TimeInterval

    var id: String { name }
    var hasTarget: Bool { target > 0 }
    var ratio: Double { hasTarget ? min(1, seconds / target) : 0 }
    var hitTarget: Bool { hasTarget && seconds >= target }
}

enum LTData {
    /// 缓存 ISO 日历：`Calendar(identifier:)` 每次新建都有创建开销，而这个属性是全 App 热路径
    /// （isSameDay / startOfDay / addDays 每次渲染会被调几十上百次）。
    /// 系统时区变化（出行）时重建，日期边界仍按当前时区算；加锁防后台线程读到半更新状态。
    private static let isoLock = NSLock()
    private static var isoCache: (tz: String, cal: Calendar)?
    static var iso: Calendar {
        let tz = TimeZone.current.identifier
        isoLock.lock()
        if let cached = isoCache, cached.tz == tz {
            isoLock.unlock()
            return cached.cal
        }
        let cal = Calendar(identifier: .iso8601)
        isoCache = (tz, cal)
        isoLock.unlock()
        return cal
    }

    static func startOfDay(_ d: Date) -> Date { iso.startOfDay(for: d) }

    static func addDays(_ d: Date, _ n: Int) -> Date {
        iso.date(byAdding: .day, value: n, to: d) ?? d
    }

    static func isSameDay(_ a: Date, _ b: Date) -> Bool { iso.isDate(a, inSameDayAs: b) }

    static func monday(of d: Date) -> Date {
        let comps = iso.dateComponents([.yearForWeekOfYear, .weekOfYear], from: d)
        return iso.date(from: comps) ?? d
    }

    static func weekNumber(of d: Date) -> Int { iso.component(.weekOfYear, from: d) }

    static func monthStart(of d: Date) -> Date {
        let comps = iso.dateComponents([.year, .month], from: d)
        return iso.date(from: comps) ?? d
    }

    static func yearStart(of d: Date) -> Date {
        let comps = iso.dateComponents([.year], from: d)
        return iso.date(from: comps) ?? d
    }

    static func isSameMonth(_ a: Date, _ b: Date) -> Bool {
        let c = iso.dateComponents([.year, .month], from: a)
        let d = iso.dateComponents([.year, .month], from: b)
        return c.year == d.year && c.month == d.month
    }

    static func monthRange(of month: Date) -> (start: Date, end: Date) {
        let s = monthStart(of: month)
        return (s, addMonths(s, 1))
    }

    /// 季度序号 1…4
    static func quarter(of d: Date) -> Int {
        let m = iso.component(.month, from: d)
        return (m - 1) / 3 + 1
    }

    static func addMonths(_ d: Date, _ n: Int) -> Date {
        iso.date(byAdding: .month, value: n, to: d) ?? d
    }

    static func fetchCategories(in context: NSManagedObjectContext, includeArchived: Bool = true) -> [TimeCategory] {
        let req = NSFetchRequest<TimeCategory>(entityName: "TimeCategory")
        req.sortDescriptors = [
            NSSortDescriptor(key: "order", ascending: true),
            NSSortDescriptor(key: "name", ascending: true),
        ]
        if !includeArchived {
            req.predicate = NSPredicate(format: "isArchived == NO")
        }
        return (try? context.fetch(req)) ?? []
    }

    static func fetchEvents(from: Date, to: Date, in context: NSManagedObjectContext) -> [TimeEvent] {
        let req = NSFetchRequest<TimeEvent>(entityName: "TimeEvent")
        // 交集口径：与区间有重叠就取（start < to 且未在 from 前结束）。
        // 只按 start 过滤会把跨零点事件（23:00→07:00 睡眠）的后半段从次日统计里丢掉，
        // 与「日视图按交集取」的既定口径矛盾。所有调用方（统计页/年视图）都有裁剪逻辑，安全。
        req.predicate = NSPredicate(format: "start < %@ AND (end == nil OR end >= %@)", to as NSDate, from as NSDate)
        req.sortDescriptors = [NSSortDescriptor(key: "start", ascending: true)]
        return (try? context.fetch(req)) ?? []
    }

    /// 与某天有时间交集的记录（含跨零点事件，例如 23:00 开始、次日 07:00 结束的睡眠）
    static func fetchEvents(overlappingDay day: Date, in context: NSManagedObjectContext) -> [TimeEvent] {
        let dayStart = startOfDay(day)
        let dayEnd = addDays(dayStart, 1)
        let req = NSFetchRequest<TimeEvent>(entityName: "TimeEvent")
        req.predicate = NSPredicate(
            format: "start < %@ AND (end == nil OR end >= %@)",
            dayEnd as NSDate, dayStart as NSDate
        )
        req.sortDescriptors = [NSSortDescriptor(key: "start", ascending: true)]
        return (try? context.fetch(req)) ?? []
    }

    /// 把一条记录裁剪到 [from, to)，返回该区间内的有效时长
    static func clippedDuration(_ e: TimeEvent, from: Date, to: Date) -> TimeInterval {
        guard let s = e.start else { return 0 }
        let en = e.end ?? Date()
        let lo = max(s, from)
        let hi = min(en, to)
        return max(0, hi.timeIntervalSince(lo))
    }

    /// 区间并集时长：并行记录（多项同时进行）不会重复累加，
    /// 用于「已记录 / 覆盖率」这类不能超过墙上时间的指标
    static func unionSeconds(_ ranges: [(start: Date, end: Date)]) -> TimeInterval {
        let sorted = ranges.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        var total: TimeInterval = 0
        var curStart: Date?
        var curEnd: Date?
        for r in sorted {
            guard let cs = curStart, let ce = curEnd else {
                curStart = r.start
                curEnd = r.end
                continue
            }
            if r.start <= ce {
                curEnd = max(ce, r.end)
            } else {
                total += ce.timeIntervalSince(cs)
                curStart = r.start
                curEnd = r.end
            }
        }
        if let cs = curStart, let ce = curEnd {
            total += ce.timeIntervalSince(cs)
        }
        return total
    }

    /// 某天全部记录（已裁剪到当天）的并集时长，一个事件最多算到 24 小时
    static func recordedSeconds(on day: Date, events: [TimeEvent]) -> TimeInterval {
        let dayStart = startOfDay(day)
        let dayEnd = addDays(dayStart, 1)
        return unionSeconds(events.compactMap { e in
            guard let s = e.start else { return nil }
            let en = e.end ?? Date()
            let lo = max(s, dayStart)
            let hi = min(en, dayEnd)
            guard hi > lo else { return nil }
            return (lo, hi)
        })
    }

    static func fetchPlanItems(on day: Date, in context: NSManagedObjectContext) -> [PlanItem] {
        let start = startOfDay(day)
        let req = NSFetchRequest<PlanItem>(entityName: "PlanItem")
        req.predicate = NSPredicate(
            format: "date >= %@ AND date < %@",
            start as NSDate, addDays(start, 1) as NSDate
        )
        req.sortDescriptors = [
            NSSortDescriptor(key: "hour", ascending: true),
            NSSortDescriptor(key: "text", ascending: true),
        ]
        return (try? context.fetch(req)) ?? []
    }

    static func fetchPlanItems(from: Date, to: Date, in context: NSManagedObjectContext) -> [PlanItem] {
        let req = NSFetchRequest<PlanItem>(entityName: "PlanItem")
        req.predicate = NSPredicate(format: "date >= %@ AND date < %@", from as NSDate, to as NSDate)
        req.sortDescriptors = [NSSortDescriptor(key: "date", ascending: true)]
        return (try? context.fetch(req)) ?? []
    }

    /// 按分类汇总时长（长 → 短）；子分类按「父·子」名显示
    ///
    /// ⚠️ 契约：本函数按**整条记录时长**累加（e.duration），不做区间裁剪。
    /// 传入「交集 fetch」（fetchEvents(from:to:)）结果时，跨零点/跨周期事件会把
    /// 窗口外的部分整条计入——需要按窗口截断的场景请用 aggregateDay（日）或像
    /// StatsScreen.clippedSlices 那样在调用方自行裁剪。新调用方禁止拿它喂交集 fetch
    /// 的结果来显示时长数字。
    static func aggregate(_ events: [TimeEvent]) -> [CategorySlice] {
        var dict: [String: CategorySlice] = [:]
        for e in events {
            let name = e.category?.hierarchicalName ?? "未分类"
            let tint = e.tint
            let target = e.category?.targetSeconds ?? 0
            if var v = dict[name] {
                v.seconds += e.duration
                dict[name] = v
            } else {
                dict[name] = CategorySlice(name: name, tint: tint, seconds: e.duration, target: target)
            }
        }
        return dict.values.sorted { $0.seconds > $1.seconds }
    }

    /// 按分类汇总**某天**的时长：跨零点事件只计入落在当天内的部分，
    /// 供「今日目标 / 日页统计」这类以天为口径的地方使用
    static func aggregateDay(_ day: Date, events: [TimeEvent]) -> [CategorySlice] {
        let dayStart = startOfDay(day)
        let dayEnd = addDays(dayStart, 1)
        var dict: [String: CategorySlice] = [:]
        for e in events {
            let seconds = clippedDuration(e, from: dayStart, to: dayEnd)
            guard seconds > 0 else { continue }
            let name = e.category?.hierarchicalName ?? "未分类"
            if var v = dict[name] {
                v.seconds += seconds
                dict[name] = v
            } else {
                dict[name] = CategorySlice(
                    name: name,
                    tint: e.tint,
                    seconds: seconds,
                    target: e.category?.targetSeconds ?? 0
                )
            }
        }
        return dict.values.sorted { $0.seconds > $1.seconds }
    }

    static func fetchTodos(in context: NSManagedObjectContext) -> [TodoItem] {
        let req = NSFetchRequest<TodoItem>(entityName: "TodoItem")
        req.sortDescriptors = [
            NSSortDescriptor(key: "isDone", ascending: true),
            NSSortDescriptor(key: "createdAt", ascending: false),
        ]
        return (try? context.fetch(req)) ?? []
    }

    static func ensureDailyNote(on day: Date, in context: NSManagedObjectContext) -> DailyNote {
        let d = startOfDay(day)
        let req = NSFetchRequest<DailyNote>(entityName: "DailyNote")
        // 区间匹配而非 ==startOfDay：云同步按 date 原值入库（另一台设备时区/非零点写入），
        // == 精确匹配查不到会再建一条，同一天出现两条永不合并的笔记。读方吸收原值差异。
        // updatedAt 降序：同日多条时优先最近同步过来的那条。
        req.predicate = NSPredicate(format: "date >= %@ AND date < %@", d as NSDate, addDays(d, 1) as NSDate)
        req.sortDescriptors = [NSSortDescriptor(key: "updatedAt", ascending: false)]
        req.fetchLimit = 1
        if let n = (try? context.fetch(req))?.first { return n }
        let n = DailyNote(context: context)
        n.id = UUID()
        n.date = d
        n.morning = ""
        n.evening = ""
        try? context.save()
        return n
    }

    static func ensurePeriodNote(anchor: Date, scope: String, in context: NSManagedObjectContext) -> PeriodNote {
        if let n = findPeriodNote(anchor: anchor, scope: scope, in: context) { return n }
        let n = PeriodNote(context: context)
        n.id = UUID()
        n.anchorDate = startOfDay(anchor)
        n.scope = scope
        n.text = ""
        try? context.save()
        return n
    }

    static func findPeriodNote(anchor: Date, scope: String, in context: NSManagedObjectContext) -> PeriodNote? {
        let a = startOfDay(anchor)
        let req = NSFetchRequest<PeriodNote>(entityName: "PeriodNote")
        // 同 ensureDailyNote：区间匹配吸收云同步入库的 anchorDate 原值差异，避免同锚点双记录
        req.predicate = NSPredicate(format: "anchorDate >= %@ AND anchorDate < %@ AND scope == %@", a as NSDate, addDays(a, 1) as NSDate, scope)
        req.sortDescriptors = [NSSortDescriptor(key: "updatedAt", ascending: false)]
        req.fetchLimit = 1
        return (try? context.fetch(req))?.first
    }

    static func save(_ context: NSManagedObjectContext) {
        do { try context.save() } catch { NSLog("LT 保存失败：\(error)") }
    }
}
