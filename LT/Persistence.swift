import CoreData
import SwiftUI

// MARK: - 实体类

@objc(TimeCategory) final class TimeCategory: NSManagedObject {}
@objc(TimeEvent) final class TimeEvent: NSManagedObject {}
@objc(PlanItem) final class PlanItem: NSManagedObject {}
@objc(TodoItem) final class TodoItem: NSManagedObject {}
@objc(DailyNote) final class DailyNote: NSManagedObject {}
@objc(PeriodNote) final class PeriodNote: NSManagedObject {}

extension TimeCategory: Identifiable {}
extension TimeEvent: Identifiable {}
extension PlanItem: Identifiable {}
extension TodoItem: Identifiable {}
extension DailyNote: Identifiable {}
extension PeriodNote: Identifiable {}

// MARK: - 属性

extension TimeCategory {
    @NSManaged var id: UUID?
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
    /// 按 order 排好序的子分类
    var sortedChildren: [TimeCategory] {
        ((children as? Set<TimeCategory>) ?? []).sorted { $0.order < $1.order }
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
    @NSManaged var date: Date?
    @NSManaged var text: String
    @NSManaged var isDone: Bool
    /// 安排到哪个小时（6…23），-1 = 未安排具体时间
    @NSManaged var hour: Int16

    convenience init(context: NSManagedObjectContext) {
        let entity = NSEntityDescription.entity(forEntityName: "PlanItem", in: context)!
        self.init(entity: entity, insertInto: context)
        id = UUID()
        date = Date()
        text = ""
        isDone = false
        hour = -1
    }
}

extension TodoItem {
    @NSManaged var id: UUID?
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

    /// 周期待办当前周期是否已勾过（已勾则本轮不再出现在待办里）
    var doneThisRound: Bool {
        guard repeatRule != nil, let last = lastDoneDate else { return false }
        let cal = Calendar.current
        let parts = repeatRule!.split(separator: ":", maxSplits: 1)
        let kind = parts.first.map(String.init) ?? ""
        let n = parts.count > 1 ? (Int(parts[1]) ?? 1) : 1
        switch kind {
        case "hour":
            // 从上次完成往回看 N 小时（与 nextDueDate 的 N 对齐，之前固定 -1h 是错的）
            return cal.date(byAdding: .hour, value: -n, to: last)! > Date()
        case "week":
            return cal.isDate(last, equalTo: Date(), toGranularity: .weekOfYear)
        case "month":
            return cal.isDate(last, equalTo: Date(), toGranularity: .month)
        case "year":
            return cal.isDate(last, equalTo: Date(), toGranularity: .year)
        default:
            return LTData.isSameDay(last, Date())
        }
    }

    /// 下次应完成日：从未勾过的，截止日就是首轮；勾过则从上次完成往后推
    var nextDueDate: Date? {
        guard let rule = repeatRule, let sep = rule.firstIndex(of: ":") else { return dueDate }
        if lastDoneDate == nil { return dueDate }
        let kind = String(rule[..<sep])
        let n = Int(String(rule[rule.index(after: sep)...])) ?? 1
        let base = lastDoneDate ?? Date()
        let cal = Calendar.current
        switch kind {
        case "hour": return cal.date(byAdding: .hour, value: n, to: base) ?? base
        case "day": return cal.date(byAdding: .day, value: n, to: base) ?? base
        case "week": return cal.date(byAdding: .weekOfYear, value: n, to: base) ?? base
        case "month": return cal.date(byAdding: .month, value: n, to: base) ?? base
        case "year": return cal.date(byAdding: .year, value: n, to: base) ?? base
        default: return dueDate
        }
    }

    /// 有效截止时刻：循环待办看本轮 nextDueDate（首轮即 dueDate），一次性看 dueDate。
    /// 排序与行尾时间角标统一用它——勾过一次后 dueDate 还是旧首轮日期，直接显示会出现
    /// 「徽标写 11月28日 17:00，却排在今天 16:00 后面」这种错位。
    var effectiveDue: Date? {
        if repeatRule != nil { return nextDueDate }
        return dueDate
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

    /// 今天（或逾期）需要出现在待办列表里
    var isDueForList: Bool {
        if repeatRule == nil { return !isDone }
        if isRepeatEnded { return false }
        if doneThisRound { return false }
        guard let due = nextDueDate else { return true }
        return due <= Date()
    }

    /// 勾选切换：一次性待办翻转 isDone；循环待办记本轮完成日（再点撤销）
    func toggleDone() {
        if repeatRule == nil { isDone.toggle(); return }
        if doneThisRound {
            lastDoneDate = nil // 撤销本轮完成
        } else {
            lastDoneDate = Date()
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
            attr("note", .stringAttributeType, defaultValue: ""),
            attr("start", .dateAttributeType, optional: true),
            attr("end", .dateAttributeType, optional: true),
        ]

        let plan = NSEntityDescription()
        plan.name = "PlanItem"
        plan.managedObjectClassName = "PlanItem"
        plan.properties = [
            attr("id", .UUIDAttributeType, optional: true),
            attr("date", .dateAttributeType, optional: true),
            attr("text", .stringAttributeType, defaultValue: ""),
            attr("isDone", .booleanAttributeType, defaultValue: false),
            attr("hour", .integer16AttributeType, defaultValue: -1),
        ]

        let todo = NSEntityDescription()
        todo.name = "TodoItem"
        todo.managedObjectClassName = "TodoItem"
        todo.properties = [
            attr("id", .UUIDAttributeType, optional: true),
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
            attr("date", .dateAttributeType, optional: true),
            attr("morning", .stringAttributeType, defaultValue: ""),
            attr("evening", .stringAttributeType, defaultValue: ""),
        ]

        let period = NSEntityDescription()
        period.name = "PeriodNote"
        period.managedObjectClassName = "PeriodNote"
        period.properties = [
            attr("id", .UUIDAttributeType, optional: true),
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
            try? FileManager.default.moveItem(at: src, to: dst)
        }
    }

    private func seedIfNeeded() {
        let context = container.viewContext
        let req = NSFetchRequest<NSFetchRequestResult>(entityName: "TimeCategory")
        let count = (try? context.count(for: req)) ?? 0
        if count == 0 {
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
    static var iso: Calendar { Calendar(identifier: .iso8601) }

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

    static func fetchEvents(on day: Date, in context: NSManagedObjectContext) -> [TimeEvent] {
        let dayStart = startOfDay(day)
        let next = addDays(dayStart, 1)
        let req = NSFetchRequest<TimeEvent>(entityName: "TimeEvent")
        req.predicate = NSPredicate(format: "start >= %@ AND start < %@", dayStart as NSDate, next as NSDate)
        req.sortDescriptors = [NSSortDescriptor(key: "start", ascending: true)]
        return (try? context.fetch(req)) ?? []
    }

    static func fetchEvents(from: Date, to: Date, in context: NSManagedObjectContext) -> [TimeEvent] {
        let req = NSFetchRequest<TimeEvent>(entityName: "TimeEvent")
        req.predicate = NSPredicate(format: "start >= %@ AND start < %@", from as NSDate, to as NSDate)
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
        req.predicate = NSPredicate(format: "date == %@", d as NSDate)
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
        req.predicate = NSPredicate(format: "anchorDate == %@ AND scope == %@", a as NSDate, scope)
        req.fetchLimit = 1
        return (try? context.fetch(req))?.first
    }

    static func save(_ context: NSManagedObjectContext) {
        do { try context.save() } catch { NSLog("LT 保存失败：\(error)") }
    }
}
