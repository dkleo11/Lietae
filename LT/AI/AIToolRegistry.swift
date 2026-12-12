import CoreData
import Foundation

// MARK: - 工具定义

struct AIToolSpec {
    let name: String
    let description: String
    let parameters: [String: Any]
    let isWrite: Bool

    var definition: [String: Any] {
        [
            "type": "function",
            "function": [
                "name": name,
                "description": description,
                "parameters": parameters,
            ],
        ]
    }
}

/// 17 个工具：7 个只读 + 10 个写入。
/// 只读立即执行；写入只做校验与摘要，等用户确认后一起落库。
enum AIToolRegistry {

    // MARK: 工具表

    static let tools: [AIToolSpec] = [
        // —— 只读 ——
        AIToolSpec(
            name: "list_categories",
            description: "列出所有分类：id、层级名称（父·子）、是否归档、每日目标分钟数。写记录/计划前先用它确认分类名。",
            parameters: objectProps([:], required: []),
            isWrite: false
        ),
        AIToolSpec(
            name: "query_day",
            description: "查询某一天的完整情况：时间记录（按天裁剪）、总记录时长、覆盖率、分类汇总、当日计划、当日待办、每日笔记、周/月批注。问「今天/昨天记录多久」用它。",
            parameters: objectProps(
                ["date": stringProp("日期，yyyy-MM-dd。省略则为今天")],
                required: []
            ),
            isWrite: false
        ),
        AIToolSpec(
            name: "query_events",
            description: "查询一段日期区间内的时间记录，返回每条记录在区间内的有效时长（秒）。",
            parameters: objectProps(
                [
                    "from": stringProp("起始日期，yyyy-MM-dd 或 yyyy-MM-dd HH:mm"),
                    "to": stringProp("结束日期（不含），yyyy-MM-dd 或 yyyy-MM-dd HH:mm"),
                ],
                required: ["from", "to"]
            ),
            isWrite: false
        ),
        AIToolSpec(
            name: "query_stats",
            description: "按今日/本周/本月/今年统计：已记录时长、覆盖率、分类时长与折算后的目标。口径与统计页一致。",
            parameters: objectProps(
                [
                    "scope": [
                        "type": "string",
                        "enum": ["today", "week", "month", "year"],
                        "description": "统计范围",
                    ],
                    "date": stringProp("基准日期 yyyy-MM-dd，省略则为今天"),
                    "categories": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "只看这些分类（层级名称），省略则为全部分类",
                    ],
                ],
                required: ["scope"]
            ),
            isWrite: false
        ),
        AIToolSpec(
            name: "list_plan_items",
            description: "列出日期区间内的计划条目：id、日期、文本、开始/结束分钟、是否完成。",
            parameters: objectProps(
                [
                    "from": stringProp("起始日期 yyyy-MM-dd"),
                    "to": stringProp("结束日期 yyyy-MM-dd（含当天）"),
                ],
                required: ["from", "to"]
            ),
            isWrite: false
        ),
        AIToolSpec(
            name: "list_todos",
            description: "列出待办：id、标题、是否完成、到期时间、循环规则。open = 未完成（含未勾的循环待办），done = 已完成，all = 全部。",
            parameters: objectProps(
                [
                    "filter": [
                        "type": "string",
                        "enum": ["open", "done", "all"],
                        "description": "筛选范围",
                    ],
                ],
                required: []
            ),
            isWrite: false
        ),
        AIToolSpec(
            name: "read_note",
            description: "读取每日笔记（morning/evening）或周/月批注。只读。",
            parameters: objectProps(
                [
                    "kind": [
                        "type": "string",
                        "enum": ["daily", "period"],
                        "description": "daily = 每日笔记；period = 周/月批注",
                    ],
                    "date": stringProp("日期 yyyy-MM-dd；period 时表示该周/月内任意一天"),
                    "scope": [
                        "type": "string",
                        "enum": ["week-plan", "week-summary", "month-plan", "month-summary"],
                        "description": "period 时的批注类型",
                    ],
                ],
                required: ["kind"]
            ),
            isWrite: false
        ),

        // —— 写入 ——
        AIToolSpec(
            name: "create_event",
            description: "新增一条时间记录（必须有开始和结束，不能创建正在计时的记录）。仅在用户明确要求记录时间（「记录 / 我 X 到 Y 在 Z / 花了 N 分钟」）时使用；「我要做某事」请用 create_todo。分类用分类名或 id，必须存在且未归档。与已有记录时间重叠会被拒绝。",
            parameters: objectProps(
                [
                    "category": stringProp("分类名（父·子）或分类 id"),
                    "date": stringProp("日期 yyyy-MM-dd"),
                    "start": stringProp("开始时刻 HH:mm"),
                    "end": stringProp("结束时刻 HH:mm，必须晚于开始"),
                    "note": stringProp("备注，可省略"),
                ],
                required: ["category", "date", "start", "end"]
            ),
            isWrite: true
        ),
        AIToolSpec(
            name: "update_event",
            description: "修改已有记录的分类、日期、时间或备注。正在计时的记录只能改分类和备注。",
            parameters: objectProps(
                [
                    "id": stringProp("记录 id"),
                    "category": stringProp("新分类名或 id"),
                    "date": stringProp("新日期 yyyy-MM-dd"),
                    "start": stringProp("新开始时刻 HH:mm"),
                    "end": stringProp("新结束时刻 HH:mm"),
                    "note": stringProp("新备注，传空串表示清空"),
                ],
                required: ["id"]
            ),
            isWrite: true
        ),
        AIToolSpec(
            name: "delete_event",
            description: "删除一条时间记录。正在计时的记录不能删除。",
            parameters: objectProps(["id": stringProp("记录 id")], required: ["id"]),
            isWrite: true
        ),
        AIToolSpec(
            name: "create_todo",
            description: "新增待办。用户提出将要做某件事（「我要做 X」「明天要交 Y」）时使用，不会写入时间记录。due 可以只给日期（存当天 0 点）或给到分钟。repeat 用于循环提醒。",
            parameters: objectProps(
                [
                    "title": stringProp("标题，1–200 字"),
                    "due": stringProp("到期时间 yyyy-MM-dd 或 yyyy-MM-dd HH:mm，可省略"),
                    "repeat": repeatSchema(),
                ],
                required: ["title"]
            ),
            isWrite: true
        ),
        AIToolSpec(
            name: "update_todo",
            description: "修改待办标题、到期时间、循环规则。clearDue/clearRepeat 用于清除对应字段。",
            parameters: objectProps(
                [
                    "id": stringProp("待办 id"),
                    "title": stringProp("新标题"),
                    "due": stringProp("新到期时间 yyyy-MM-dd 或 yyyy-MM-dd HH:mm"),
                    "repeat": repeatSchema(),
                    "clearDue": ["type": "boolean", "description": "清除到期时间"],
                    "clearRepeat": ["type": "boolean", "description": "改为一次性待办"],
                ],
                required: ["id"]
            ),
            isWrite: true
        ),
        AIToolSpec(
            name: "toggle_todo",
            description: "勾选或取消勾选待办。省略 done 表示翻转当前状态。",
            parameters: objectProps(
                [
                    "id": stringProp("待办 id"),
                    "done": ["type": "boolean", "description": "目标状态；省略则翻转"],
                ],
                required: ["id"]
            ),
            isWrite: true
        ),
        AIToolSpec(
            name: "delete_todo",
            description: "删除一条待办。",
            parameters: objectProps(["id": stringProp("待办 id")], required: ["id"]),
            isWrite: true
        ),
        AIToolSpec(
            name: "create_plan_item",
            description: "新增计划条目。给了 startMinute 就必须给 endMinute（当天 0 点起的分钟数）；都不给表示未排时段。",
            parameters: objectProps(
                [
                    "date": stringProp("日期 yyyy-MM-dd"),
                    "text": stringProp("计划文本，1–200 字"),
                    "startMinute": ["type": "integer", "description": "开始分钟 0–1435"],
                    "endMinute": ["type": "integer", "description": "结束分钟 5–1440"],
                ],
                required: ["date", "text"]
            ),
            isWrite: true
        ),
        AIToolSpec(
            name: "update_plan_item",
            description: "修改计划条目：文本、日期、时段、完成状态、排序。clearSchedule 清回未排时段。",
            parameters: objectProps(
                [
                    "id": stringProp("计划 id"),
                    "text": stringProp("新文本"),
                    "date": stringProp("新日期 yyyy-MM-dd"),
                    "startMinute": ["type": "integer", "description": "开始分钟 0–1435"],
                    "endMinute": ["type": "integer", "description": "结束分钟 5–1440"],
                    "clearSchedule": ["type": "boolean", "description": "清回未排时段"],
                    "isDone": ["type": "boolean", "description": "完成状态"],
                    "sortOrder": ["type": "integer", "description": "排序值，越小越靠前"],
                ],
                required: ["id"]
            ),
            isWrite: true
        ),
        AIToolSpec(
            name: "delete_plan_item",
            description: "删除一条计划。",
            parameters: objectProps(["id": stringProp("计划 id")], required: ["id"]),
            isWrite: true
        ),
        AIToolSpec(
            name: "set_period_note",
            description: "写入周计划 / 月计划的批注正文（整段替换）。用户请你制定或优化周/月计划时使用：先 read_note 读现有内容，在原内容上整理，别清空重写。季度计划 = 分别给三个月各写一份 month-plan（调用 3 次）。周/月总结与每日批注只能读。",
            parameters: objectProps(
                [
                    "scope": [
                        "type": "string",
                        "enum": ["week-plan", "month-plan"],
                        "description": "week-plan = 周计划；month-plan = 月计划（季度计划按三个月各写一次）",
                    ],
                    "date": stringProp("该周/该月内任意一天 yyyy-MM-dd"),
                    "text": stringProp("整段计划正文，1–2000 字"),
                ],
                required: ["scope", "date", "text"]
            ),
            isWrite: true
        ),
    ]

    static var definitions: [[String: Any]] { tools.map(\.definition) }

    static func spec(_ name: String) -> AIToolSpec? {
        tools.first { $0.name == name }
    }

    static var writeNames: Set<String> {
        Set(tools.filter(\.isWrite).map(\.name))
    }

    // MARK: - 只读执行

    static func runRead(_ call: AIToolCall, in context: NSManagedObjectContext) throws -> [String: Any] {
        let args = try arguments(call)
        let now = Date()
        switch call.name {
        case "list_categories":
            return try categoriesData(context)
        case "query_day":
            let day = try optionalString(args["date"], "date").map { try parseDay($0) } ?? LTData.startOfDay(now)
            return try dayData(day, context: context, now: now)
        case "query_events":
            let from = try parseMoment(try requireString(args, "from"))
            let to = try parseMoment(try requireString(args, "to"))
            return try eventsData(from: from, to: to, context: context, now: now)
        case "query_stats":
            let scope = try requireString(args, "scope")
            let anchor = try optionalString(args["date"], "date").map { try parseDay($0) } ?? LTData.startOfDay(now)
            let filter = args["categories"] as? [String]
            return try statsData(scope: scope, anchor: anchor, filter: filter, context: context, now: now)
        case "list_plan_items":
            let from = try parseDay(try requireString(args, "from"))
            let to = try LTData.addDays(parseDay(try requireString(args, "to")), 1)
            return try plansData(from: from, to: to, context: context)
        case "list_todos":
            return try todosData(filter: (args["filter"] as? String) ?? "open", context: context)
        case "read_note":
            return try noteData(args, context: context, now: now)
        default:
            throw AIError.output("不存在的工具：\(call.name)")
        }
    }

    // MARK: - 写入校验（生成待确认项）

    static func planWrite(_ call: AIToolCall, in context: NSManagedObjectContext, now: Date) throws -> AIAction {
        let args = try arguments(call)
        switch call.name {
        case "create_event":
            return try planCreateEvent(call, args, context, now)
        case "update_event":
            return try planUpdateEvent(call, args, context, now)
        case "delete_event":
            return try planDeleteEvent(call, args, context)
        case "create_todo":
            return try planCreateTodo(call, args, context, now)
        case "update_todo":
            return try planUpdateTodo(call, args, context, now)
        case "toggle_todo":
            return try planToggleTodo(call, args, context, now)
        case "delete_todo":
            return try planDeleteTodo(call, args, context)
        case "create_plan_item":
            return try planCreatePlan(call, args, context, now)
        case "update_plan_item":
            return try planUpdatePlan(call, args, context, now)
        case "delete_plan_item":
            return try planDeletePlan(call, args, context)
        case "set_period_note":
            return try planSetPeriodNote(call, args, context, now)
        default:
            throw AIError.output("不存在的工具：\(call.name)")
        }
    }

    // MARK: ============ 写入周/月计划批注 ============

    private static func planSetPeriodNote(
        _ call: AIToolCall,
        _ args: [String: Any],
        _ context: NSManagedObjectContext,
        _ now: Date
    ) throws -> AIAction {
        let scope = try requireString(args, "scope")
        guard ["week-plan", "month-plan"].contains(scope) else {
            throw AIError.validation("scope 只能是 week-plan / month-plan；周月总结与每日批注只能读")
        }
        let day = try parseDay(try requireString(args, "date"))
        let anchor = scope.hasPrefix("week") ? LTData.monday(of: day) : LTData.monthStart(of: day)
        let text = (args["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { throw AIError.validation("计划正文不能为空") }
        guard text.count <= 2000 else { throw AIError.validation("计划正文最多 2000 字") }
        let oldText = LTData.findPeriodNote(anchor: anchor, scope: scope, in: context)?.text ?? ""
        let title = scope.hasPrefix("week") ? "周计划" : "月计划"
        let preview = text.replacingOccurrences(of: "\n", with: " ")
        let summary = "\(title)（\(Fmt.dayTitle(anchor))\(oldText.isEmpty ? "，新建" : "，替换")）：\(preview.prefix(40))\(text.count > 40 ? "…" : "")"
        return AIAction(id: call.id, tool: call.name, summary: summary) { ctx in
            guard ["week-plan", "month-plan"].contains(scope) else {
                throw AIError.validation("scope 只能是 week-plan / month-plan")
            }
            let note = LTData.ensurePeriodNote(anchor: anchor, scope: scope, in: ctx)
            note.text = text
            return ["scope": scope, "anchor": dayString(anchor), "message": "已写入\(title)"]
        }
    }

    // MARK: ============ 只读数据 ============

    private static func categoriesData(_ context: NSManagedObjectContext) throws -> [String: Any] {
        let all = LTData.fetchCategories(in: context)
        let list: [[String: Any]] = all.map { c in
            [
                "id": c.id?.uuidString ?? "",
                "name": c.hierarchicalName,
                "archived": c.isArchived,
                "dailyTargetMinutes": Int(c.dailyTarget) / 60,
            ]
        }
        return ["categories": list]
    }

    private static func dayData(_ day: Date, context: NSManagedObjectContext, now: Date) throws -> [String: Any] {
        let start = LTData.startOfDay(day)
        let end = LTData.addDays(start, 1)
        let limitedEnd = min(now, end)
        let events = LTData.fetchEvents(overlappingDay: day, in: context)

        var eventList: [[String: Any]] = []
        var spans: [(start: Date, end: Date)] = []
        var categorySeconds: [String: TimeInterval] = [:]
        var categoryTargets: [String: TimeInterval] = [:]
        for event in events {
            guard let eStart = event.start else { continue }
            let eEnd = event.end ?? now
            let lo = max(eStart, start)
            let hi = min(eEnd, limitedEnd)
            let seconds = max(0, hi.timeIntervalSince(lo))
            let name = event.category?.hierarchicalName ?? "未分类"
            if seconds > 0 {
                spans.append((lo, hi))
                categorySeconds[name, default: 0] += seconds
                categoryTargets[name] = event.category?.targetSeconds ?? 0
            }
            eventList.append(eventJSON(event, clipFrom: start, clipTo: end, now: now))
        }
        eventList.sort { ($0["start"] as? String ?? "") < ($1["start"] as? String ?? "") }

        let recorded = LTData.unionSeconds(spans)
        let totalSeconds = max(0, limitedEnd.timeIntervalSince(start))
        let coverage = totalSeconds > 0 ? Int((recorded / totalSeconds * 100).rounded()) : 0

        let categories: [[String: Any]] = categorySeconds
            .map { name, seconds in
                [
                    "name": name,
                    "seconds": Int(seconds.rounded()),
                    "targetSeconds": Int((categoryTargets[name] ?? 0).rounded()),
                ] as [String: Any]
            }
            .sorted { ($0["seconds"] as? Int ?? 0) > ($1["seconds"] as? Int ?? 0) }

        let plans = LTData.fetchPlanItems(on: day, in: context).map(planJSON)

        let todos = LTData.fetchTodos(in: context).compactMap { todo -> [String: Any]? in
            let occurs = todo.repeatOccurrence(on: day) != nil
            let dueToday = todo.dueDate.map { LTData.isSameDay($0, day) } ?? false
            guard occurs || dueToday else { return nil }
            // 撤销本轮、且「下一次」不在今天：今天不再是它的待办日，
            // 别把被撤销的那一轮当成「今天没做完」列进今日摘要（撤销态 doneToday 恒为 false）；
            // hour 规则下一次仍落在今天时照常列入（due 取 next）
            if todo.skippedThisRound, LTData.isSameDay(day, Date()),
               !LTData.isSameDay(todo.nextDueDate ?? day, day) { return nil }
            var dict = todoJSON(todo)
            dict["doneToday"] = todo.isDone(on: day)
            return dict
        }

        let note = dailyNoteText(on: day, context: context)
        let weekAnchor = LTData.monday(of: day)
        let monthAnchor = LTData.monthStart(of: day)

        return [
            "date": dayString(start),
            "recordedSeconds": Int(recorded.rounded()),
            "totalSeconds": Int(totalSeconds.rounded()),
            "coveragePercent": coverage,
            "categories": categories,
            "events": eventList,
            "plans": plans,
            "todos": todos,
            "note": ["morning": note.morning, "evening": note.evening],
            "periodNotes": [
                "week": LTData.findPeriodNote(anchor: weekAnchor, scope: "week-plan", in: context)?.text ?? "",
                "month": LTData.findPeriodNote(anchor: monthAnchor, scope: "month-plan", in: context)?.text ?? "",
            ],
        ]
    }

    private static func eventsData(from: Date, to: Date, context: NSManagedObjectContext, now: Date) throws -> [String: Any] {
        guard to > from else {
            throw AIError.validation("结束时间必须晚于开始时间")
        }
        let events = LTData.fetchEvents(from: from, to: to, in: context)
        let list = events
            .map { eventJSON($0, clipFrom: from, clipTo: to, now: now) }
            .sorted { ($0["start"] as? String ?? "") < ($1["start"] as? String ?? "") }
        return [
            "from": momentString(from),
            "to": momentString(to),
            "events": list,
        ]
    }

    private static func statsData(
        scope: String,
        anchor: Date,
        filter: [String]?,
        context: NSManagedObjectContext,
        now: Date
    ) throws -> [String: Any] {
        let start: Date
        let end: Date
        switch scope {
        case "today":
            start = LTData.startOfDay(anchor)
            end = LTData.addDays(start, 1)
        case "week":
            start = LTData.monday(of: anchor)
            end = LTData.addDays(start, 7)
        case "month":
            start = LTData.monthStart(of: anchor)
            end = LTData.addMonths(start, 1)
        case "year":
            start = LTData.yearStart(of: anchor)
            end = LTData.addMonths(start, 12)
        default:
            throw AIError.validation("scope 只能是 today / week / month / year")
        }
        let limitedEnd = min(now, end)
        let events = LTData.fetchEvents(from: start, to: limitedEnd, in: context)

        var spans: [(start: Date, end: Date)] = []
        var categorySeconds: [String: TimeInterval] = [:]
        var categoryTargets: [String: TimeInterval] = [:]
        for event in events {
            guard let eStart = event.start else { continue }
            let eEnd = event.end ?? now
            let lo = max(eStart, start)
            let hi = min(eEnd, limitedEnd)
            guard hi > lo else { continue }
            spans.append((lo, hi))
            let name = event.category?.hierarchicalName ?? "未分类"
            categorySeconds[name, default: 0] += hi.timeIntervalSince(lo)
            categoryTargets[name] = event.category?.targetSeconds ?? 0
        }
        let recorded = LTData.unionSeconds(spans)
        let totalSeconds = max(0, limitedEnd.timeIntervalSince(start))
        let elapsedDays: Double = {
            guard scope != "today" else { return 1 }
            // 历史周期的分母必须封在周期末（limitedEnd），用「今天」会把过去周期的天数放大
            let n = LTData.iso.dateComponents([.day], from: start, to: LTData.startOfDay(limitedEnd)).day ?? 0
            return Double(max(1, n + 1))
        }()

        var categories: [[String: Any]] = categorySeconds.map { name, seconds in
            let daily = categoryTargets[name] ?? 0
            return [
                "name": name,
                "seconds": Int(seconds.rounded()),
                "dailyTargetSeconds": Int(daily.rounded()),
                "targetSeconds": Int((daily * elapsedDays).rounded()),
            ] as [String: Any]
        }
        if let filter, !filter.isEmpty {
            categories = categories.filter { filter.contains($0["name"] as? String ?? "") }
        }
        categories.sort { ($0["seconds"] as? Int ?? 0) > ($1["seconds"] as? Int ?? 0) }

        return [
            "scope": scope,
            "from": dayString(start),
            "to": dayString(limitedEnd),
            "recordedSeconds": Int(recorded.rounded()),
            "totalSeconds": Int(totalSeconds.rounded()),
            "coveragePercent": totalSeconds > 0 ? Int((recorded / totalSeconds * 100).rounded()) : 0,
            "elapsedDays": Int(elapsedDays),
            "categories": categories,
        ]
    }

    private static func plansData(from: Date, to: Date, context: NSManagedObjectContext) throws -> [String: Any] {
        let plans = LTData.fetchPlanItems(from: from, to: to, in: context)
            .sorted { a, b in
                let da = a.date ?? .distantPast
                let db = b.date ?? .distantPast
                if da != db { return da < db }
                let sa = a.startMinuteResolved
                let sb = b.startMinuteResolved
                if sa != sb {
                    if sa < 0 { return false }
                    if sb < 0 { return true }
                    return sa < sb
                }
                return a.sortOrder < b.sortOrder
            }
        return [
            "from": dayString(from),
            "to": dayString(LTData.addDays(to, -1)),
            "plans": plans.map(planJSON),
        ]
    }

    private static func todosData(filter: String, context: NSManagedObjectContext) throws -> [String: Any] {
        let all = LTData.fetchTodos(in: context)
        let list: [[String: Any]]
        switch filter {
        case "open":
            list = all.filter { todo in
                if todo.repeatRule != nil {
                    // 与待办页同口径：撤销了最后一轮仍是一件没做的事（isSkipAfterEnd），
                    // 与 todoJSON 的 done=false 对齐，别出现「既不在 open 也不在 done」
                    if todo.isSkipAfterEnd { return true }
                    return !todo.doneThisRound && !todo.isRepeatEnded
                }
                return !todo.isDone
            }.map(todoJSON)
        case "done":
            list = all.filter { todo in
                todo.repeatRule != nil ? todo.doneThisRound : todo.isDone
            }.map(todoJSON)
        case "all":
            list = all.map(todoJSON)
        default:
            throw AIError.validation("filter 只能是 open / done / all")
        }
        return ["filter": filter, "todos": list]
    }

    private static func noteData(_ args: [String: Any], context: NSManagedObjectContext, now: Date) throws -> [String: Any] {
        let kind = try requireString(args, "kind")
        let day = try optionalString(args["date"], "date").map { try parseDay($0) } ?? LTData.startOfDay(now)
        switch kind {
        case "daily":
            let note = dailyNoteText(on: day, context: context)
            return ["kind": "daily", "date": dayString(day), "morning": note.morning, "evening": note.evening]
        case "period":
            let scope = try requireString(args, "scope")
            guard ["week-plan", "week-summary", "month-plan", "month-summary"].contains(scope) else {
                throw AIError.validation("scope 只能是 week-plan / week-summary / month-plan / month-summary")
            }
            let anchor: Date
            if scope.hasPrefix("week") {
                anchor = LTData.monday(of: day)
            } else {
                anchor = LTData.monthStart(of: day)
            }
            let text = LTData.findPeriodNote(anchor: anchor, scope: scope, in: context)?.text ?? ""
            return ["kind": "period", "scope": scope, "anchor": dayString(anchor), "text": text]
        default:
            throw AIError.validation("kind 只能是 daily / period")
        }
    }

    // MARK: ============ 写入计划 ============

    private static func planCreateEvent(
        _ call: AIToolCall,
        _ args: [String: Any],
        _ context: NSManagedObjectContext,
        _ now: Date
    ) throws -> AIAction {
        let categoryName = try requireString(args, "category")
        let category = try resolveCategory(categoryName, in: context)
        let day = try parseDay(try requireString(args, "date"))
        let startMinutes = try parseTime(try requireString(args, "start"))
        let endMinutes = try parseTime(try requireString(args, "end"))
        let note = (args["note"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard note.count <= 300 else { throw AIError.validation("备注最多 300 字") }

        let start = date(day: day, minutes: startMinutes)
        let end = date(day: day, minutes: endMinutes)
        guard end > start else {
            throw AIError.validation("结束时间必须晚于开始时间；跨零点请拆成两条")
        }
        let duration = end.timeIntervalSince(start)
        guard duration >= 60 else { throw AIError.validation("记录时长至少 1 分钟") }
        guard duration <= 86400 else { throw AIError.validation("单条记录最长 24 小时") }
        let conflicts = try overlappingEvents(start: start, end: end, excluding: nil, in: context)
        guard conflicts.isEmpty else {
            throw AIError.validation("与已有记录重叠：\(conflictText(conflicts))。请换时间，或先调整已有记录")
        }

        let categoryID = category.id
        let summary = "新增记录：\(category.hierarchicalName) \(Fmt.dayTitle(day)) \(Fmt.clock(start))–\(Fmt.clock(end))"
            + (note.isEmpty ? "" : "（\(note)）")
        return AIAction(id: call.id, tool: call.name, summary: summary) { ctx in
            guard let category = findCategory(id: categoryID, in: ctx) else {
                throw AIError.validation("分类已不存在，无法新增记录")
            }
            let event = TimeEvent(context: ctx)
            event.id = UUID()
            event.start = start
            event.end = end
            event.note = note
            event.category = category
            return ["id": event.id?.uuidString ?? "", "message": "已新增记录"]
        }
    }

    private static func planUpdateEvent(
        _ call: AIToolCall,
        _ args: [String: Any],
        _ context: NSManagedObjectContext,
        _ now: Date
    ) throws -> AIAction {
        let id = try requireUUID(args, "id")
        guard let event = find(TimeEvent.self, entity: "TimeEvent", id: id, in: context) else {
            throw AIError.validation("记录不存在：\(id.uuidString)")
        }
        let running = event.end == nil
        let oldStart = event.start ?? now
        let oldEnd = event.end
        let oldNote = event.note
        let oldCategory = event.category

        let newCategory: TimeCategory? = try optionalString(args["category"], "category").map { try resolveCategory($0, in: context) }
        let noteArg = args["note"] as? String
        // JSON null 等同「没给」：模型常把可选参数显式写成 null，不能当成有值
        let timeArgs = nonNull(args["date"]) != nil || nonNull(args["start"]) != nil || nonNull(args["end"]) != nil

        if running && timeArgs {
            throw AIError.validation("这条记录正在计时，只能改分类或备注")
        }

        var newStart = oldStart
        var newEnd = oldEnd
        // 只有真的给了时间参数才重建区间：只改备注/分类时重建会把原记录的秒抹成整分钟，
        // 更会把跨零点记录（23:30–次日 07:00）的结束那端硬拼回开始日，变成 end < start 直接报错。
        if !running && timeArgs {
            let day = try optionalString(args["date"], "date").map { try parseDay($0) } ?? LTData.startOfDay(oldStart)
            let startMinutes = try optionalString(args["start"], "start").map { try parseTime($0) } ?? minutesOfDay(oldStart)
            let startSeconds = Calendar.current.component(.second, from: oldStart)
            let endMinutes = try optionalString(args["end"], "end").map { try parseTime($0) } ?? (oldEnd.map { minutesOfDay($0) } ?? startMinutes + 60)
            let endSeconds = oldEnd.map { Calendar.current.component(.second, from: $0) } ?? 0
            // 没给 end 时沿用原结束的时/分：原记录跨到次日则保留那一天的偏移，
            // 只改日期/开始时间不会把跨零点的结束拽回同一天
            let endOffset: Int
            if let oe = oldEnd, nonNull(args["end"]) == nil {
                endOffset = max(0, LTData.iso.dateComponents(
                    [.day],
                    from: LTData.startOfDay(oldStart),
                    to: LTData.startOfDay(oe)
                ).day ?? 0)
            } else {
                endOffset = 0
            }
            newStart = date(day: day, minutes: startMinutes, second: startSeconds)
            newEnd = date(day: LTData.addDays(day, endOffset), minutes: endMinutes, second: endSeconds)
            guard let ne = newEnd, ne > newStart else {
                throw AIError.validation("结束时间必须晚于开始时间；跨零点请拆成两条")
            }
            let duration = ne.timeIntervalSince(newStart)
            guard duration >= 60 else { throw AIError.validation("记录时长至少 1 分钟") }
            guard duration <= 86400 else { throw AIError.validation("单条记录最长 24 小时") }
            let conflicts = try overlappingEvents(start: newStart, end: ne, excluding: id, in: context)
            guard conflicts.isEmpty else {
                throw AIError.validation("与已有记录重叠：\(conflictText(conflicts))")
            }
        }
        let newNote = noteArg.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? oldNote
        guard newNote.count <= 300 else { throw AIError.validation("备注最多 300 字") }
        let categoryChanged = (newCategory?.id != oldCategory?.id)
        let noteChanged = newNote != oldNote
        let timeChanged = !running && (newStart != oldStart || newEnd != oldEnd)
        guard categoryChanged || noteChanged || (timeChanged && !running) else {
            throw AIError.validation("没有要修改的内容")
        }

        var parts: [String] = []
        if timeChanged || categoryChanged {
            let day = LTData.startOfDay(newStart)
            let newRange = Fmt.clock(newStart) + (newEnd.map { "–" + Fmt.clock($0) } ?? " 起")
            parts.append("\(Fmt.dayTitle(day)) \(newRange)")
        }
        if categoryChanged {
            parts.append("分类 \(oldCategory?.hierarchicalName ?? "未分类") → \(newCategory?.hierarchicalName ?? "未分类")")
        }
        if noteChanged {
            parts.append(newNote.isEmpty ? "清空备注" : "备注改为「\(newNote)」")
        }
        let summary = "修改记录：" + parts.joined(separator: "；")

        let newCategoryID = newCategory?.id
        return AIAction(id: call.id, tool: call.name, summary: summary) { ctx in
            guard let event = find(TimeEvent.self, entity: "TimeEvent", id: id, in: ctx) else {
                throw AIError.validation("记录已不存在，无法修改")
            }
            if !running {
                event.start = newStart
                event.end = newEnd
            }
            if let newCategoryID {
                guard let category = findCategory(id: newCategoryID, in: ctx) else {
                    throw AIError.validation("分类已不存在，无法修改")
                }
                event.category = category
            }
            event.note = newNote
            return ["id": id.uuidString, "message": "已修改记录"]
        }
    }

    private static func planDeleteEvent(
        _ call: AIToolCall,
        _ args: [String: Any],
        _ context: NSManagedObjectContext
    ) throws -> AIAction {
        let id = try requireUUID(args, "id")
        guard let event = find(TimeEvent.self, entity: "TimeEvent", id: id, in: context) else {
            throw AIError.validation("记录不存在：\(id.uuidString)")
        }
        guard let start = event.start, event.end != nil else {
            throw AIError.validation("这条记录正在计时，不能删除；请先到时间线结束计时")
        }
        let day = LTData.startOfDay(start)
        let range = Fmt.clock(start) + (event.end.map { "–" + Fmt.clock($0) } ?? "")
        let category = event.category?.hierarchicalName ?? "未分类"
        let summary = "删除记录：\(category) \(Fmt.dayTitle(day)) \(range)"
        return AIAction(id: call.id, tool: call.name, summary: summary) { ctx in
            guard let event = find(TimeEvent.self, entity: "TimeEvent", id: id, in: ctx) else {
                throw AIError.validation("记录已不存在，无法删除")
            }
            // 与编辑器同口径：先清系统日历映射（顺手记墓碑）再删，否则系统侧那条成为永久孤儿
            EventKitSync.shared.unmapEvent(id.uuidString)
            ctx.delete(event)
            return ["id": id.uuidString, "message": "已删除记录"]
        }
    }

    private static func planCreateTodo(
        _ call: AIToolCall,
        _ args: [String: Any],
        _ context: NSManagedObjectContext,
        _ now: Date
    ) throws -> AIAction {
        let title = try requireTitle(args, "title")
        let due = try nonNull(args["due"]).map { try parseDue($0) }
        let repeatRule = try parseRepeat(args["repeat"])
        if let end = repeatRule.endDate {
            guard let due, LTData.startOfDay(end) >= LTData.startOfDay(due) else {
                throw AIError.validation("循环结束日不能早于到期日")
            }
        }
        let repeatText = repeatRule.text
        let dueText = due.map { Fmt.fullDay($0) + " " + Fmt.clock($0) } ?? "无到期"

        let summary = "新增待办：\(title)（\(dueText)\(repeatText.map { "，" + $0 } ?? "")）"
        return AIAction(id: call.id, tool: call.name, summary: summary) { ctx in
            let todo = TodoItem(context: ctx)
            todo.id = UUID()
            todo.title = title
            todo.isDone = false
            todo.createdAt = Date()
            todo.dueDate = due
            todo.repeatRule = repeatRule.rule
            todo.lastDoneDate = nil
            todo.repeatEndDate = repeatRule.endDate
            return ["id": todo.id?.uuidString ?? "", "message": "已新增待办"]
        }
    }

    private static func planUpdateTodo(
        _ call: AIToolCall,
        _ args: [String: Any],
        _ context: NSManagedObjectContext,
        _ now: Date
    ) throws -> AIAction {
        let id = try requireUUID(args, "id")
        guard let todo = find(TodoItem.self, entity: "TodoItem", id: id, in: context) else {
            throw AIError.validation("待办不存在：\(id.uuidString)")
        }
        let oldTitle = todo.title
        let oldDue = todo.dueDate
        let oldRule = todo.repeatRule
        let oldEnd = todo.repeatEndDate
        let clearDue = (args["clearDue"] as? Bool) ?? false
        let clearRepeat = (args["clearRepeat"] as? Bool) ?? false

        let title = try nonNull(args["title"]).map { try requireTitleValue($0) } ?? oldTitle
        var due: Date? = oldDue
        if clearDue {
            due = nil
        } else if let raw = nonNull(args["due"]) {
            due = try parseDue(raw)
        }
        var repeatRule: (rule: String?, endDate: Date?, text: String?) = (oldRule, oldEnd, repeatText(of: oldRule))
        if clearRepeat {
            repeatRule = (nil, nil, nil)
        } else if let raw = nonNull(args["repeat"]) {
            repeatRule = try parseRepeat(raw)
        }
        if let end = repeatRule.endDate {
            guard let due, LTData.startOfDay(end) >= LTData.startOfDay(due) else {
                throw AIError.validation("循环结束日不能早于到期日")
            }
        }
        guard title != oldTitle || due != oldDue || repeatRule.rule != oldRule || repeatRule.endDate != oldEnd else {
            throw AIError.validation("没有要修改的内容")
        }

        var parts: [String] = []
        if title != oldTitle { parts.append("标题「\(oldTitle)」→「\(title)」") }
        if due != oldDue {
            parts.append(due.map { "到期 " + Fmt.fullDay($0) + " " + Fmt.clock($0) } ?? "清除到期时间")
        }
        if repeatRule.rule != oldRule || repeatRule.endDate != oldEnd {
            parts.append(repeatRule.text.map { "循环改为\($0)" } ?? "改为一次性待办")
        }
        let summary = "修改待办：" + parts.joined(separator: "；")

        return AIAction(id: call.id, tool: call.name, summary: summary) { ctx in
            guard let todo = find(TodoItem.self, entity: "TodoItem", id: id, in: ctx) else {
                throw AIError.validation("待办已不存在，无法修改")
            }
            let wasRepeating = todo.repeatRule != nil
            todo.title = title
            todo.dueDate = due
            todo.repeatRule = repeatRule.rule
            todo.repeatEndDate = repeatRule.endDate
            if repeatRule.rule != nil {
                if !wasRepeating {
                    todo.isDone = false
                    todo.lastDoneDate = nil
                }
            } else if wasRepeating {
                todo.isDone = false
                todo.lastDoneDate = nil
            }
            return ["id": id.uuidString, "message": "已修改待办"]
        }
    }

    private static func planToggleTodo(
        _ call: AIToolCall,
        _ args: [String: Any],
        _ context: NSManagedObjectContext,
        _ now: Date
    ) throws -> AIAction {
        let id = try requireUUID(args, "id")
        guard let todo = find(TodoItem.self, entity: "TodoItem", id: id, in: context) else {
            throw AIError.validation("待办不存在：\(id.uuidString)")
        }
        let currentlyDone = todo.repeatRule != nil ? todo.doneThisRound : todo.isDone
        let targetDone = (args["done"] as? Bool) ?? !currentlyDone
        let summary = (targetDone ? "勾选待办：" : "取消勾选待办：") + todo.title
        return AIAction(id: call.id, tool: call.name, summary: summary, postCommit: {
            // 回写系统提醒事项必须等本地 save 成功之后（AIExecutor.apply 先 save 再跑 postCommit）：
            // 放 apply 里的话，save 失败回滚后系统侧已经改过，两边永久不一致
            guard EventKitSync.shared.autoSync else { return }
            let todo = todo
            Task { @MainActor in await EventKitSync.shared.pushTodo(todo) }
        }) { ctx in
            guard let todo = find(TodoItem.self, entity: "TodoItem", id: id, in: ctx) else {
                throw AIError.validation("待办已不存在，无法勾选")
            }
            let current = todo.repeatRule != nil ? todo.doneThisRound : todo.isDone
            if current != targetDone { todo.toggleDone() }
            return ["id": id.uuidString, "done": targetDone, "message": targetDone ? "已勾选" : "已取消勾选"]
        }
    }

    private static func planDeleteTodo(
        _ call: AIToolCall,
        _ args: [String: Any],
        _ context: NSManagedObjectContext
    ) throws -> AIAction {
        let id = try requireUUID(args, "id")
        guard let todo = find(TodoItem.self, entity: "TodoItem", id: id, in: context) else {
            throw AIError.validation("待办不存在：\(id.uuidString)")
        }
        let title = todo.title
        return AIAction(id: call.id, tool: call.name, summary: "删除待办：\(title)") { ctx in
            guard let todo = find(TodoItem.self, entity: "TodoItem", id: id, in: ctx) else {
                throw AIError.validation("待办已不存在，无法删除")
            }
            // 与待办页同口径：先清系统提醒事项映射（顺手记墓碑）再删，否则系统里那条成为永久孤儿
            EventKitSync.shared.unmapTodo(id.uuidString)
            ctx.delete(todo)
            return ["id": id.uuidString, "message": "已删除待办"]
        }
    }

    private static func planCreatePlan(
        _ call: AIToolCall,
        _ args: [String: Any],
        _ context: NSManagedObjectContext,
        _ now: Date
    ) throws -> AIAction {
        let day = try parseDay(try requireString(args, "date"))
        let text = try requireTitle(args, "text")
        let range = try planRange(args)
        let summary: String
        if let range {
            summary = "新增计划：\(Fmt.dayTitle(day)) \(Fmt.minuteRange(range.start, range.end)) \(text)"
        } else {
            summary = "新增计划：\(Fmt.dayTitle(day)) \(text)（未排时段）"
        }
        return AIAction(id: call.id, tool: call.name, summary: summary) { ctx in
            let item = PlanItem(context: ctx)
            item.id = UUID()
            let dayStart = LTData.startOfDay(day)
            item.date = dayStart
            item.text = text
            item.isDone = false
            // 与手动新建同口径：追加到当天末尾（当天 max+1）。
            // 固定 0 会插到未排时段列表最前面；批量新建多条则全并列 0，顺序退化成按文字兜底。
            let req = NSFetchRequest<PlanItem>(entityName: "PlanItem")
            req.predicate = NSPredicate(
                format: "date >= %@ AND date < %@",
                dayStart as NSDate, LTData.addDays(dayStart, 1) as NSDate
            )
            let siblings = (try? ctx.fetch(req)) ?? []
            item.sortOrder = (siblings.map { $0.sortOrder }.max() ?? -1) + 1
            if let range {
                item.setSchedule(startMinute: range.start, endMinute: range.end)
            } else {
                item.clearSchedule()
            }
            return ["id": item.id?.uuidString ?? "", "message": "已新增计划"]
        }
    }

    private static func planUpdatePlan(
        _ call: AIToolCall,
        _ args: [String: Any],
        _ context: NSManagedObjectContext,
        _ now: Date
    ) throws -> AIAction {
        let id = try requireUUID(args, "id")
        guard let item = find(PlanItem.self, entity: "PlanItem", id: id, in: context) else {
            throw AIError.validation("计划不存在：\(id.uuidString)")
        }
        let oldText = item.text
        let oldDay = LTData.startOfDay(item.date ?? now)
        let oldStart = item.startMinuteResolved
        let oldEnd = item.endMinuteResolved
        let oldDone = item.isDone
        let oldSort = item.sortOrder

        let text = try nonNull(args["text"]).map { try requireTitleValue($0) } ?? oldText
        let day = try optionalString(args["date"], "date").map { try parseDay($0) } ?? oldDay
        let clearSchedule = (args["clearSchedule"] as? Bool) ?? false
        var start = oldStart
        var end = oldEnd
        if !clearSchedule, nonNull(args["startMinute"]) != nil || nonNull(args["endMinute"]) != nil {
            start = try minuteValue(args["startMinute"]) ?? oldStart
            end = try minuteValue(args["endMinute"]) ?? oldEnd
            guard start >= 0, end > start else {
                throw AIError.validation("请同时给出有效的开始和结束分钟")
            }
            try validateMinuteRange(start: start, end: end)
        }
        if clearSchedule {
            start = -1
            end = -1
        }
        let isDone = (args["isDone"] as? Bool) ?? oldDone
        let sortOrder = intValue(nonNull(args["sortOrder"])) ?? Int(oldSort)
        guard text != oldText || day != oldDay || start != oldStart || end != oldEnd
                || isDone != oldDone || sortOrder != Int(oldSort) else {
            throw AIError.validation("没有要修改的内容")
        }

        var parts: [String] = []
        if text != oldText { parts.append("「\(oldText)」→「\(text)」") }
        if day != oldDay { parts.append("移到 \(Fmt.dayTitle(day))") }
        if start != oldStart || end != oldEnd {
            parts.append(start < 0 ? "清回未排时段" : "时段改为 \(Fmt.minuteRange(start, end))")
        }
        if isDone != oldDone { parts.append(isDone ? "标记完成" : "标记未完成") }
        if sortOrder != Int(oldSort) { parts.append("排序 \(oldSort) → \(sortOrder)") }
        let summary = "修改计划：" + parts.joined(separator: "；")

        return AIAction(id: call.id, tool: call.name, summary: summary) { ctx in
            guard let item = find(PlanItem.self, entity: "PlanItem", id: id, in: ctx) else {
                throw AIError.validation("计划已不存在，无法修改")
            }
            item.text = text
            item.date = LTData.startOfDay(day)
            if start < 0 {
                item.clearSchedule()
            } else {
                item.setSchedule(startMinute: start, endMinute: end)
            }
            item.isDone = isDone
            item.sortOrder = Int32(clamping: sortOrder)
            return ["id": id.uuidString, "message": "已修改计划"]
        }
    }

    private static func planDeletePlan(
        _ call: AIToolCall,
        _ args: [String: Any],
        _ context: NSManagedObjectContext
    ) throws -> AIAction {
        let id = try requireUUID(args, "id")
        guard let item = find(PlanItem.self, entity: "PlanItem", id: id, in: context) else {
            throw AIError.validation("计划不存在：\(id.uuidString)")
        }
        let day = LTData.startOfDay(item.date ?? Date())
        let summary = "删除计划：\(Fmt.dayTitle(day)) \(item.text)"
        return AIAction(id: call.id, tool: call.name, summary: summary) { ctx in
            guard let item = find(PlanItem.self, entity: "PlanItem", id: id, in: ctx) else {
                throw AIError.validation("计划已不存在，无法删除")
            }
            ctx.delete(item)
            return ["id": id.uuidString, "message": "已删除计划"]
        }
    }

    // MARK: ============ 通用工具 ============

    private static func objectProps(_ props: [String: Any], required: [String]) -> [String: Any] {
        ["type": "object", "properties": props, "required": required]
    }

    private static func stringProp(_ description: String) -> [String: Any] {
        ["type": "string", "description": description]
    }

    private static func repeatSchema() -> [String: Any] {
        [
            "type": "object",
            "description": "循环规则；省略表示一次性。",
            "properties": [
                "unit": ["type": "string", "enum": ["hour", "day", "week", "month", "year"]],
                "every": ["type": "integer", "description": "间隔，≥1"],
                "end": ["type": "string", "description": "循环结束日 yyyy-MM-dd，可省略（永不结束）"],
            ],
            "required": ["unit", "every"],
        ]
    }

    static func arguments(_ call: AIToolCall) throws -> [String: Any] {
        // 部分 OpenAI 兼容服务对无参工具给空串或字面量 "null"：按空参数处理，不要整轮判失败
        let text = call.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || text == "null" { return [:] }
        guard let data = text.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data),
              let obj = raw as? [String: Any]
        else {
            throw AIError.output("第 \(call.name) 条工具参数不是 JSON 对象：\(text.prefix(200))")
        }
        return obj
    }

    private static func requireString(_ args: [String: Any], _ key: String) throws -> String {
        if let s = args[key] as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw AIError.validation("缺少参数 \(key)") }
            return trimmed
        }
        if let n = args[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            return n.stringValue
        }
        throw AIError.validation("缺少参数 \(key)")
    }

    private static func optionalString(_ raw: Any?, _ key: String) throws -> String? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let s = raw as? String else { throw AIError.validation("\(key) 必须是字符串") }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// JSON null 与「没给」等价：模型常把可选参数显式写成 null，
    /// 直接 args[key] != nil / map 会把 null 当成有值，把整条调用判失败。
    private static func nonNull(_ raw: Any?) -> Any? {
        guard let raw, !(raw is NSNull) else { return nil }
        return raw
    }

    /// 宽容的整数取值：NSNumber（含 JSON 数字）或纯数字字符串，其余返回 nil
    private static func intValue(_ raw: Any?) -> Int? {
        guard let raw = nonNull(raw) else { return nil }
        if let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            return n.intValue
        }
        if let s = raw as? String {
            return Int(s.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private static func requireTitle(_ args: [String: Any], _ key: String) throws -> String {
        let value = try requireString(args, key)
        return try requireTitleValue(value)
    }

    private static func requireTitleValue(_ raw: Any) throws -> String {
        guard let s = raw as? String else { throw AIError.validation("文本必须是字符串") }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw AIError.validation("文本不能为空") }
        guard trimmed.count <= 200 else { throw AIError.validation("文本最多 200 字") }
        return trimmed
    }

    private static func requireUUID(_ args: [String: Any], _ key: String) throws -> UUID {
        let raw = try requireString(args, key)
        guard let uuid = UUID(uuidString: raw) else {
            throw AIError.validation("\(key) 不是有效的 UUID：\(raw)")
        }
        return uuid
    }

    static func parseDay(_ raw: String) throws -> Date {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy-MM-dd"
        guard let d = f.date(from: raw) else {
            throw AIError.validation("日期格式应为 yyyy-MM-dd：\(raw)")
        }
        return LTData.startOfDay(d)
    }

    private static func parseMoment(_ raw: String) throws -> Date {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        for format in ["yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
            f.dateFormat = format
            if let d = f.date(from: raw) {
                return format == "yyyy-MM-dd" ? LTData.startOfDay(d) : d
            }
        }
        throw AIError.validation("时间格式应为 yyyy-MM-dd 或 yyyy-MM-dd HH:mm：\(raw)")
    }

    private static func parseDue(_ raw: Any) throws -> Date {
        guard let s = raw as? String else { throw AIError.validation("到期时间必须是字符串") }
        return try parseMoment(s.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func parseTime(_ raw: String) throws -> Int {
        let parts = raw.split(separator: ":")
        guard parts.count == 2,
              let h = Int(parts[0]), let m = Int(parts[1]),
              (0...23).contains(h), (0...59).contains(m)
        else {
            throw AIError.validation("时刻格式应为 HH:mm：\(raw)")
        }
        return h * 60 + m
    }

    private static func minuteValue(_ raw: Any?) throws -> Int? {
        guard let raw = nonNull(raw) else { return nil }
        if let n = raw as? NSNumber { return n.intValue }
        if let s = raw as? String {
            if s.contains(":") { return try parseTime(s) }
            if let n = Int(s) { return n }
        }
        throw AIError.validation("分钟数必须是整数")
    }

    private static func validateMinuteRange(start: Int, end: Int) throws {
        guard (0...1435).contains(start) else {
            throw AIError.validation("开始分钟应在 0–1435")
        }
        guard end >= start + 5, end <= 1440 else {
            throw AIError.validation("结束分钟应比开始晚至少 5 分钟，且不超过 1440")
        }
    }

    private static func planRange(_ args: [String: Any]) throws -> (start: Int, end: Int)? {
        guard nonNull(args["startMinute"]) != nil || nonNull(args["endMinute"]) != nil else { return nil }
        guard let start = try minuteValue(args["startMinute"]),
              let end = try minuteValue(args["endMinute"]) else {
            throw AIError.validation("排时段需要同时给出 startMinute 与 endMinute")
        }
        try validateMinuteRange(start: start, end: end)
        return (start, end)
    }

    private static func parseRepeat(_ raw: Any?) throws -> (rule: String?, endDate: Date?, text: String?) {
        guard let raw, !(raw is NSNull) else { return (nil, nil, nil) }
        guard let dict = raw as? [String: Any] else {
            throw AIError.validation("repeat 必须是对象")
        }
        let unit = try requireString(dict, "unit")
        guard ["hour", "day", "week", "month", "year"].contains(unit) else {
            throw AIError.validation("repeat.unit 只能是 hour/day/week/month/year")
        }
        // every 是 schema 必填：字符串 "3" 也接受，但缺失/无法解析时不能再静默兜底成 1
        // （用户要「每 3 天」被落成「每天」，确认清单也写每天，事后很难发现）
        let every: Int
        if let n = dict["every"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            every = n.intValue
        } else if let s = dict["every"] as? String,
                  let n = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
            every = n
        } else {
            throw AIError.validation("repeat.every 必须是整数")
        }
        guard every >= 1, every <= 365 else {
            throw AIError.validation("repeat.every 应在 1–365")
        }
        let endDate = try optionalString(dict["end"], "end").map { try parseDay($0) }
        return ("\(unit):\(every)", endDate, repeatText(unit: unit, every: every, end: endDate))
    }

    private static func repeatText(of rule: String?) -> String? {
        guard let rule else { return nil }
        let parts = rule.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        return repeatText(unit: String(parts[0]), every: Int(parts[1]) ?? 1, end: nil)
    }

    private static func repeatText(unit: String, every: Int, end: Date?) -> String {
        let base: String
        switch unit {
        case "hour": base = every == 1 ? "每小时" : "每 \(every) 小时"
        case "day": base = every == 1 ? "每天" : "每 \(every) 天"
        case "week": base = every == 1 ? "每周" : "每 \(every) 周"
        case "month": base = every == 1 ? "每月" : "每 \(every) 个月"
        default: base = every == 1 ? "每年" : "每 \(every) 年"
        }
        if let end { return base + "，至 \(Fmt.dayTitle(end))" }
        return base
    }

    private static func date(day: Date, minutes: Int, second: Int = 0) -> Date {
        let dayStart = LTData.startOfDay(day)
        if let d = Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: second, of: dayStart) {
            return d
        }
        // 夏令时跳变导致该时刻不存在：按「当天 0 点 + N 分钟」推进，
        // 不要回落成 0 点（否则用户以为记在 02:30，实际落成 00:00）
        return Calendar.current.date(byAdding: .minute, value: minutes, to: dayStart) ?? dayStart
    }

    private static func minutesOfDay(_ date: Date) -> Int {
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }

    private static func dayString(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    private static func momentString(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }

    private static func eventJSON(_ event: TimeEvent, clipFrom: Date?, clipTo: Date?, now: Date) -> [String: Any] {
        let start = event.start ?? now
        let end = event.end
        var seconds = event.duration
        if let clipFrom, let clipTo {
            seconds = LTData.clippedDuration(event, from: clipFrom, to: clipTo)
        }
        return [
            "id": event.id?.uuidString ?? "",
            "category": event.category?.hierarchicalName ?? "未分类",
            "note": event.note,
            "start": momentString(start),
            "end": end.map(momentString) ?? "进行中",
            "seconds": Int(seconds.rounded()),
            "running": end == nil,
        ]
    }

    private static func planJSON(_ item: PlanItem) -> [String: Any] {
        [
            "id": item.id?.uuidString ?? "",
            "date": dayString(LTData.startOfDay(item.date ?? Date())),
            "text": item.text,
            "startMinute": item.startMinuteResolved,
            "endMinute": item.endMinuteResolved,
            "isDone": item.isDone,
            "sortOrder": Int(item.sortOrder),
        ]
    }

    private static func todoJSON(_ todo: TodoItem) -> [String: Any] {
        // 循环待办的 isDone 兼作「本轮已撤销」标记，不是完成态；两个字段统一用完成口径，
        // 避免同一条 JSON 出现 isDone=true 而 done=false（撤销态两者都应是 false，见 skippedThisRound）
        let done = todo.repeatRule != nil ? todo.doneThisRound : todo.isDone
        return [
            "id": todo.id?.uuidString ?? "",
            "title": todo.title,
            "isDone": done,
            "done": done,
            "due": todo.effectiveDue.map(momentString) ?? "",
            "repeat": todo.repeatText ?? "",
        ]
    }

    private static func dailyNoteText(on day: Date, context: NSManagedObjectContext) -> (morning: String, evening: String) {
        let start = LTData.startOfDay(day)
        let req = NSFetchRequest<DailyNote>(entityName: "DailyNote")
        req.predicate = NSPredicate(
            format: "date >= %@ AND date < %@",
            start as NSDate, LTData.addDays(start, 1) as NSDate
        )
        req.sortDescriptors = [NSSortDescriptor(key: "updatedAt", ascending: false)]
        req.fetchLimit = 1
        guard let note = (try? context.fetch(req))?.first else { return ("", "") }
        return (note.morning, note.evening)
    }

    private static func findCategory(id: UUID?, in context: NSManagedObjectContext) -> TimeCategory? {
        guard let id else { return nil }
        return find(TimeCategory.self, entity: "TimeCategory", id: id, in: context)
    }

    private static func resolveCategory(_ raw: String, in context: NSManagedObjectContext) throws -> TimeCategory {
        let all = LTData.fetchCategories(in: context)
        let candidates: [TimeCategory]
        if let uuid = UUID(uuidString: raw) {
            candidates = all.filter { $0.id == uuid }
        } else {
            candidates = all.filter { $0.hierarchicalName == raw }
                + all.filter { $0.name == raw && $0.hierarchicalName != raw }
        }
        guard let category = candidates.first else {
            throw AIError.validation("分类「\(raw)」不存在。可用分类：\(all.filter { !$0.isArchived }.map(\.hierarchicalName).joined(separator: "、"))")
        }
        guard candidates.count == 1 else {
            throw AIError.validation("分类「\(raw)」有多个匹配：\(candidates.map(\.hierarchicalName).joined(separator: "、"))，请用完整层级名")
        }
        guard !category.isArchived else {
            throw AIError.validation("分类「\(category.hierarchicalName)」已归档，不能写入")
        }
        return category
    }

    private static func find<T: NSManagedObject>(
        _ type: T.Type,
        entity: String,
        id: UUID,
        in context: NSManagedObjectContext
    ) -> T? {
        let req = NSFetchRequest<T>(entityName: entity)
        req.predicate = NSPredicate(format: "id == %@", id as NSUUID)
        req.fetchLimit = 1
        return (try? context.fetch(req))?.first
    }

    private static func overlappingEvents(
        start: Date,
        end: Date,
        excluding: UUID?,
        in context: NSManagedObjectContext
    ) throws -> [TimeEvent] {
        let req = NSFetchRequest<TimeEvent>(entityName: "TimeEvent")
        req.predicate = NSPredicate(
            format: "end != nil AND start >= %@ AND start <= %@",
            LTData.addDays(start, -1) as NSDate,
            LTData.addDays(end, 1) as NSDate
        )
        // 查询失败不能当成「没有冲突」：那样会放过一条实际重叠的写入
        let list = try context.fetch(req)
        return list.filter { event in
            guard let s = event.start, let e = event.end else { return false }
            if let excluding, event.id == excluding { return false }
            return s < end && e > start
        }
    }

    private static func conflictText(_ events: [TimeEvent]) -> String {
        events.prefix(3).map { event in
            let day = LTData.startOfDay(event.start ?? Date())
            let range = Fmt.clock(event.start ?? Date()) + (event.end.map { "–" + Fmt.clock($0) } ?? "")
            return "\(Fmt.dayTitle(day)) \(range) \(event.category?.hierarchicalName ?? "未分类")"
        }.joined(separator: "、")
    }
}
