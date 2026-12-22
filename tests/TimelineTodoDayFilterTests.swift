import CoreData
import Foundation

@main
struct TimelineTodoDayFilterTests {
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
                                 _ title: String,
                                 due: Date?,
                                 done: Bool = false,
                                 repeatRule: String? = nil,
                                 lastDone: Date? = nil,
                                 repeatEnd: Date? = nil,
                                 created: Date = Date()) -> TodoItem {
        let t = TodoItem(context: context)
        t.title = title
        t.dueDate = due
        t.isDone = done
        t.repeatRule = repeatRule
        t.lastDoneDate = lastDone
        t.repeatEndDate = repeatEnd
        t.createdAt = created
        return t
    }

    private static func titles(_ items: [TodoItem]) -> [String] {
        items.map(\.title)
    }

    static func main() {
        let now = Date()
        let today = LTData.startOfDay(now)
        let tomorrow = LTData.addDays(today, 1)
        let dayAfterTomorrow = LTData.addDays(today, 2)
        let yesterday = LTData.addDays(today, -1)

        // 1. 一次性待办：今天完成的不显示；未完成的显示；卡头仍能统计进度
        do {
            let context = makeContext()
            let pending = makeTodo(context, "pending-one", due: today, created: now)
            let done = makeTodo(context, "done-one", due: today, done: true, created: now.addingTimeInterval(1))
            let otherDay = makeTodo(context, "tomorrow-one", due: tomorrow, created: now.addingTimeInterval(2))
            let all = TimelineTodoDayFilter.dayTodos([pending, done, otherDay], on: today)
            let visible = TimelineTodoDayFilter.pending(all, on: today)
            check(titles(all) == ["pending-one", "done-one"], "today all keeps done for header progress: \(titles(all))")
            check(all.filter { $0.isDone(on: today) }.count == 1, "today header done count is 1")
            check(titles(visible) == ["pending-one"], "completed one-time todo hidden today: \(titles(visible))")

            // 已完成的一次性历史待办也不再显示
            let pastDone = makeTodo(context, "past-done", due: yesterday, done: true)
            let pastAll = TimelineTodoDayFilter.dayTodos([pastDone], on: yesterday)
            check(TimelineTodoDayFilter.pending(pastAll, on: yesterday).isEmpty,
                  "completed one-time todo hidden on its historical day")
        }

        // 2. 循环待办：今天这轮完成 → 今天隐藏，但明天/后天的下一轮仍显示
        do {
            let context = makeContext()
            let repeatDoneToday = makeTodo(context, "daily-done-today",
                                           due: today,
                                           repeatRule: "day:1",
                                           lastDone: now)
            let allToday = TimelineTodoDayFilter.dayTodos([repeatDoneToday], on: today)
            let pendingToday = TimelineTodoDayFilter.pending(allToday, on: today)
            check(allToday.count == 1, "completed recurring todo still in today's all (progress)")
            check(pendingToday.isEmpty, "completed recurring occurrence hidden today")

            let pendingTomorrow = TimelineTodoDayFilter.pending(
                TimelineTodoDayFilter.dayTodos([repeatDoneToday], on: tomorrow), on: tomorrow)
            check(titles(pendingTomorrow) == ["daily-done-today"],
                  "next recurring occurrence still shows tomorrow: \(titles(pendingTomorrow))")

            let pendingLater = TimelineTodoDayFilter.pending(
                TimelineTodoDayFilter.dayTodos([repeatDoneToday], on: dayAfterTomorrow), on: dayAfterTomorrow)
            check(titles(pendingLater) == ["daily-done-today"],
                  "next recurring occurrence still shows day after tomorrow: \(titles(pendingLater))")
        }

        // 3. 循环待办：昨天完成 → 昨天隐藏，今天这一轮照常显示
        do {
            let context = makeContext()
            let dailyDoneYesterday = makeTodo(context, "daily-done-yesterday",
                                              due: yesterday,
                                              repeatRule: "day:1",
                                              lastDone: yesterday)
            let allYesterday = TimelineTodoDayFilter.dayTodos([dailyDoneYesterday], on: yesterday)
            let pendingYesterday = TimelineTodoDayFilter.pending(allYesterday, on: yesterday)
            check(allYesterday.count == 1, "historical completed occurrence still in all for progress")
            check(pendingYesterday.isEmpty, "historical completed occurrence hidden on that day")

            let pendingToday = TimelineTodoDayFilter.pending(
                TimelineTodoDayFilter.dayTodos([dailyDoneYesterday], on: today), on: today)
            check(titles(pendingToday) == ["daily-done-yesterday"],
                  "today's new recurring occurrence still shows after yesterday completion: \(titles(pendingToday))")
        }

        // 4. 循环待办：未完成的那一轮正常显示
        do {
            let context = makeContext()
            let dailyPending = makeTodo(context, "daily-pending", due: today, repeatRule: "day:1")
            let pendingToday = TimelineTodoDayFilter.pending(
                TimelineTodoDayFilter.dayTodos([dailyPending], on: today), on: today)
            check(titles(pendingToday) == ["daily-pending"], "unfinished recurring todo still shows today")
        }

        // 5. 撤销了最后一轮（isSkipAfterEnd）不是完成态，仍应保留以便补勾
        do {
            let context = makeContext()
            let skipAfterEnd = makeTodo(context, "skip-after-end",
                                        due: LTData.addDays(today, -5),
                                        done: true,
                                        repeatRule: "day:1",
                                        lastDone: yesterday,
                                        repeatEnd: yesterday)
            let pendingToday = TimelineTodoDayFilter.pending(
                TimelineTodoDayFilter.dayTodos([skipAfterEnd], on: today), on: today)
            check(titles(pendingToday) == ["skip-after-end"],
                  "skipped-after-end occurrence remains visible: \(titles(pendingToday))")
        }

        // 6. 8 条上限与「还有 N 条」：已完成不占名额也不计入 remaining
        do {
            let context = makeContext()
            var todos: [TodoItem] = []
            for i in 0..<10 {
                todos.append(makeTodo(context, "pending-\(i)", due: today,
                                      created: now.addingTimeInterval(Double(i))))
            }
            for i in 0..<3 {
                todos.append(makeTodo(context, "done-\(i)", due: today, done: true,
                                      created: now.addingTimeInterval(Double(100 + i))))
            }
            let all = TimelineTodoDayFilter.dayTodos(todos, on: today)
            let pendingList = TimelineTodoDayFilter.pending(all, on: today)
            let page = TimelineTodoDayFilter.page(pendingList)
            check(pendingList.count == 10, "pending list excludes 3 completed todos")
            check(page.visible.count == 8, "8-row limit counts only pending todos")
            check(page.visible.allSatisfy { !$0.title.hasPrefix("done-") },
                  "completed todos do not occupy visible rows")
            check(page.remaining == 2, "'more' count is 2 pending, not 5 including completed")
        }

        if failures > 0 {
            print("RESULT: \(failures) FAILED")
            exit(1)
        }
        print("RESULT: ALL PASSED")
    }
}
