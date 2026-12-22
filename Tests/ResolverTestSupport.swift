import CoreData
import Foundation

// 独立测试用的最小 Core Data 模型/实体：字段与 App 的 TimeEvent / TimeCategory 对齐，
// 让测试可以直接编译并运行 LT/EventConflictResolver.swift（不依赖 UIKit / SwiftUI）。

@objc(TimeCategory) final class TimeCategory: NSManagedObject {
    @NSManaged var id: UUID?
    @NSManaged var updatedAt: Date?
    @NSManaged var name: String
    @NSManaged var colorHex: String
    @NSManaged var icon: String
    @NSManaged var isArchived: Bool
    @NSManaged var order: Int32
    @NSManaged var dailyTarget: Int32
    @NSManaged var events: NSSet?

    convenience init(context: NSManagedObjectContext) {
        let entity = NSEntityDescription.entity(forEntityName: "TimeCategory", in: context)!
        self.init(entity: entity, insertInto: context)
        id = UUID()
        name = "未分类"
        colorHex = "#8E8E93"
        icon = "circle"
        isArchived = false
        order = 0
        dailyTarget = 0
    }
}

@objc(TimeEvent) final class TimeEvent: NSManagedObject {
    @NSManaged var id: UUID?
    @NSManaged var updatedAt: Date?
    @NSManaged var note: String
    @NSManaged var start: Date?
    @NSManaged var end: Date?
    @NSManaged var category: TimeCategory?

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

private func attr(
    _ name: String,
    _ type: NSAttributeType,
    optional: Bool = false,
    defaultValue: Any? = nil
) -> NSAttributeDescription {
    let a = NSAttributeDescription()
    a.name = name
    a.attributeType = type
    a.isOptional = optional
    a.defaultValue = defaultValue
    return a
}

func makeTestModel() -> NSManagedObjectModel {
    let category = NSEntityDescription()
    category.name = "TimeCategory"
    category.managedObjectClassName = "TimeCategory"
    category.properties = [
        attr("id", .UUIDAttributeType, optional: true),
        attr("updatedAt", .dateAttributeType, optional: true),
        attr("name", .stringAttributeType, defaultValue: ""),
        attr("colorHex", .stringAttributeType, defaultValue: "#8E8E93"),
        attr("icon", .stringAttributeType, defaultValue: "circle"),
        attr("isArchived", .booleanAttributeType, defaultValue: false),
        attr("order", .integer32AttributeType, defaultValue: 0),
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

    let model = NSManagedObjectModel()
    model.entities = [category, event]
    return model
}

let testCalendar: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    return c
}()

/// 2026-12-<day> <hour>:<minute>（Asia/Shanghai）
func T(_ day: Int, _ hour: Int, _ minute: Int = 0, _ second: Int = 0) -> Date {
    testCalendar.date(from: DateComponents(
        year: 2026, month: 12, day: day,
        hour: hour, minute: minute, second: second
    ))!
}

final class TestContext {
    let coordinator: NSPersistentStoreCoordinator
    let context: NSManagedObjectContext
    private var categoryCache: [String: TimeCategory] = [:]

    init() {
        let model = makeTestModel()
        coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        do {
            try coordinator.addPersistentStore(
                ofType: NSInMemoryStoreType,
                configurationName: nil,
                at: nil,
                options: nil
            )
        } catch {
            fatalError("无法创建测试用内存库：\(error)")
        }
        context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
    }

    func category(_ name: String) -> TimeCategory {
        if let cached = categoryCache[name] { return cached }
        let c = TimeCategory(context: context)
        c.name = name
        categoryCache[name] = c
        return c
    }

    @discardableResult
    func event(
        _ start: Date,
        _ end: Date?,
        category: String? = nil,
        note: String = "",
        id: UUID = UUID()
    ) -> TimeEvent {
        let e = TimeEvent(context: context)
        e.id = id
        e.start = start
        e.end = end
        e.note = note
        if let category { e.category = self.category(category) }
        return e
    }

    func save() {
        do { try context.save() } catch { fatalError("测试初始数据保存失败：\(error)") }
    }

    func events() -> [TimeEvent] {
        let req = NSFetchRequest<TimeEvent>(entityName: "TimeEvent")
        req.sortDescriptors = [NSSortDescriptor(key: "start", ascending: true)]
        return (try? context.fetch(req)) ?? []
    }

    func event(start: Date, end: Date?) -> TimeEvent? {
        events().first { $0.start == start && $0.end == end }
    }
}
