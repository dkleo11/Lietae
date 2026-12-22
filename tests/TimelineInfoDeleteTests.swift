import CoreData
import Foundation

@main
struct TimelineInfoDeleteTests {
    private static var failures = 0

    private static func check(_ condition: Bool, _ message: String) {
        if condition {
            print("PASS: \(message)")
        } else {
            failures += 1
            print("FAIL: \(message)")
        }
    }

    private static func makeContext() -> NSManagedObjectContext {
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: LTModel.shared)
        try! coordinator.addPersistentStore(ofType: NSInMemoryStoreType,
                                            configurationName: nil,
                                            at: nil,
                                            options: nil)
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        return context
    }

    private static func makeTodo(_ context: NSManagedObjectContext,
                                 title: String = "todo",
                                 repeatRule: String? = nil) -> TodoItem {
        let t = TodoItem(context: context)
        t.id = UUID()
        t.title = title
        t.isDone = false
        t.createdAt = Date()
        t.dueDate = Date()
        t.repeatRule = repeatRule
        return t
    }

    private static func makePlan(_ context: NSManagedObjectContext,
                                 text: String = "plan",
                                 scheduled: Bool) -> PlanItem {
        let p = PlanItem(context: context)
        p.id = UUID()
        p.date = LTData.startOfDay(Date())
        p.text = text
        p.isDone = false
        if scheduled {
            p.setSchedule(startMinute: 600, endMinute: 660)
        } else {
            p.clearSchedule()
        }
        return p
    }

    static func main() {
        // 1. 删除确认文案：循环待办必须明示删除整条循环，而不是本轮
        do {
            let repeatTitle = TodoDeleteCopy.title(isRepeating: true)
            let repeatMessage = TodoDeleteCopy.message(isRepeating: true) ?? ""
            check(repeatTitle.contains("整条循环"),
                  "repeating todo delete title explicitly says whole recurrence: \(repeatTitle)")
            check(repeatMessage.contains("整条循环") && repeatMessage.contains("不只是本轮"),
                  "repeating todo delete confirmation says whole recurrence, not just this round: \(repeatMessage)")

            let onceTitle = TodoDeleteCopy.title(isRepeating: false)
            check(onceTitle.contains("确认删除"), "one-time todo delete title asks for confirmation: \(onceTitle)")
            check(!onceTitle.contains("循环"), "one-time todo delete title does not mention recurrence: \(onceTitle)")
            check(TodoDeleteCopy.message(isRepeating: false) == nil,
                  "one-time todo delete has no recurrence-specific message")
        }

        // 2. 待办删除顺序：先 EventKit unmap，再 Core Data 删除，最后保存
        do {
            let context = makeContext()
            let todo = makeTodo(context, title: "repeat-delete", repeatRule: "day:1")
            let uuid = todo.id!
            var events: [String] = []
            let ok = TodoDeleteAction.run(
                todo,
                in: context,
                unmap: { events.append("unmap:\($0)") },
                remove: { item, ctx in
                    events.append("remove")
                    ctx.delete(item)
                },
                save: { ctx in
                    events.append("save")
                    LTData.save(ctx)
                }
            )
            check(ok, "todo delete action reports success")
            check(events == ["unmap:\(uuid.uuidString)", "remove", "save"],
                  "todo deletion unmaps EventKit before deleting Core Data object then saves: \(events)")
            let count = try? context.fetch(NSFetchRequest<TodoItem>(entityName: "TodoItem")).count
            check(count == 0, "todo row is gone after deletion: \(String(describing: count))")
        }

        // 3. 默认路径（真实 context.delete + LTData.save）确实删除待办
        do {
            let context = makeContext()
            let todo = makeTodo(context, title: "default-delete", repeatRule: "week:2")
            LTData.save(context)
            let ok = TodoDeleteAction.run(todo, in: context, unmap: { _ in })
            check(ok, "default todo delete succeeds for attached object")
            let count = try? context.fetch(NSFetchRequest<TodoItem>(entityName: "TodoItem")).count
            check(count == 0, "default todo delete removes object from store: \(String(describing: count))")
        }

        // 4. 已删除/脱离 context 的对象不重复触发副作用
        do {
            let context = makeContext()
            let todo = makeTodo(context, title: "detached")
            LTData.save(context)
            context.delete(todo)
            LTData.save(context)
            var events: [String] = []
            let ok = TodoDeleteAction.run(
                todo,
                in: context,
                unmap: { events.append("unmap:\($0)") },
                remove: { _, _ in events.append("remove") },
                save: { _ in events.append("save") }
            )
            check(!ok && events.isEmpty, "deleted todo is ignored without side effects: \(events)")
        }

        // 5. 计划编辑策略：未排计划仅改文字不得自动排时间
        do {
            let preserve = PlanEditSchedulePolicy.action(
                existingIsScheduled: false,
                preservesUnscheduled: true,
                scheduleEnabled: false,
                startMinute: 540,
                endMinute: 600
            )
            check(preserve == .preserveUnscheduled,
                  "unscheduled plan edited as text only stays unscheduled")

            let optedIn = PlanEditSchedulePolicy.action(
                existingIsScheduled: false,
                preservesUnscheduled: true,
                scheduleEnabled: true,
                startMinute: 540,
                endMinute: 600
            )
            check(optedIn == .set(startMinute: 540, endMinute: 600),
                  "unscheduled plan explicitly toggled to schedule gets scheduled")

            let scheduleSheet = PlanEditSchedulePolicy.action(
                existingIsScheduled: false,
                preservesUnscheduled: false,
                scheduleEnabled: true,
                startMinute: 660,
                endMinute: 720
            )
            check(scheduleSheet == .set(startMinute: 660, endMinute: 720),
                  "legacy schedule sheet still schedules an unscheduled plan")

            let alreadyScheduled = PlanEditSchedulePolicy.action(
                existingIsScheduled: true,
                preservesUnscheduled: false,
                scheduleEnabled: true,
                startMinute: 700,
                endMinute: 760
            )
            check(alreadyScheduled == .set(startMinute: 700, endMinute: 760),
                  "scheduled plan edit keeps writing its edited time range")

            let newPlan = PlanEditSchedulePolicy.action(
                existingIsScheduled: nil,
                preservesUnscheduled: false,
                scheduleEnabled: true,
                startMinute: 600,
                endMinute: 660
            )
            check(newPlan == .set(startMinute: 600, endMinute: 660),
                  "new plan creation keeps existing scheduling behavior")
        }

        // 6. 计划删除删除整条对象，不是先移除时间安排再保留计划
        do {
            let context = makeContext()
            let plan = makePlan(context, text: "scheduled-delete", scheduled: true)
            LTData.save(context)
            var events: [String] = []
            let ok = PlanDeleteAction.run(
                plan,
                in: context,
                remove: { item, ctx in
                    events.append("remove:isScheduled=\(item.isScheduled)")
                    ctx.delete(item)
                },
                save: { ctx in
                    events.append("save")
                    LTData.save(ctx)
                }
            )
            check(ok, "plan delete action reports success")
            check(events == ["remove:isScheduled=true", "save"],
                  "plan delete removes the whole plan (still scheduled, not cleared) then saves: \(events)")
            let count = try? context.fetch(NSFetchRequest<PlanItem>(entityName: "PlanItem")).count
            check(count == 0, "plan row is gone after deletion: \(String(describing: count))")
        }

        // 7. 默认路径删除未排计划也成功；已删除对象忽略
        do {
            let context = makeContext()
            let unscheduled = makePlan(context, text: "unscheduled-delete", scheduled: false)
            LTData.save(context)
            let ok = PlanDeleteAction.run(unscheduled, in: context)
            check(ok, "default plan delete succeeds for unscheduled plan")
            let count = try? context.fetch(NSFetchRequest<PlanItem>(entityName: "PlanItem")).count
            check(count == 0, "default plan delete removes object from store: \(String(describing: count))")

            var events: [String] = []
            let second = PlanDeleteAction.run(
                unscheduled,
                in: context,
                remove: { _, _ in events.append("remove") },
                save: { _ in events.append("save") }
            )
            check(!second && events.isEmpty, "deleted plan is ignored without side effects: \(events)")
        }

        if failures > 0 {
            print("RESULT: \(failures) FAILED")
            exit(1)
        }
        print("RESULT: ALL PASSED")
    }
}
