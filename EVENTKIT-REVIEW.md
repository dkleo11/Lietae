# EventKitSync.swift 只读审查报告

审查对象：`/Users/leo/Desktop/lt/LT/EventKitSync.swift`（421 行，未作任何修改）
审查方式：通读全文 + 交叉核对 `Persistence.swift`（TodoItem 语义）、`TodoScreen.swift`（删除路径）、`DataTransfer.swift`（覆盖导入是否保留 UUID）。
行号均对应当前磁盘文件。

结论：**严重 3 条 / 中等 6 条 / 建议 5 条**。任务里列出的第 1 问（end==nil 导出 start+1800）在当前代码中**已不存在**——已在 283–285 行改为跳过，详见「逐条答复」Q1。

---

## 一、严重

### S1. 循环待办与系统提醒的完成状态互相打架：每次同步都会把系统侧「已完成」清回未完成
- 位置：`LT/EventKitSync.swift:206-210`（导出比较）、`:149`（导入赋值）、语义来源 `LT/Persistence.swift:185、191-199`
- 事实：
  - 循环待办的完成走 `lastDoneDate`，`isDone` **永远是 false**（`Persistence.swift:193`：一次性才 `isDone.toggle()`，循环只写 `lastDoneDate`）。
  - `exportTodos` 对已映射待办执行 `if let r = await fetchReminder(id: extID), r.isCompleted != todo.isDone { r.isCompleted = todo.isDone ... }`（206–210）。对循环待办恒等于「把 `r.isCompleted` 强制写回 false、`completionDate` 写回 nil」。
  - 用户在「提醒事项」里勾掉该提醒 → 下次同步被 `r.isCompleted = false` 抹掉；App 里勾掉本轮 → 系统提醒完全收不到任何回写（`lastDoneDate` 从不导出）。
- 影响：循环待办对应的系统提醒**永远不会显示为已完成**，而且用户手动勾选的结果会被静默撤销，属于双向一致性的硬伤。
- 修法（三选一，推荐 A）：
  - A. 循环待办不参与状态回写：在 204 行的分支里加 `guard todo.repeatRule == nil else { continue }`，并在导出新待办时对循环待办改用「无完成态」的写法（不设置 `isCompleted`）。同时把循环语义在 UI 上写明（App 内勾选只在本地生效）。
  - B. 若希望系统侧也能勾：把 `lastDoneDate` 映射成系统完成时间。`r.isCompleted = (todo.lastDoneDate != nil && todo.doneThisRound)`，`r.completionDate = todo.lastDoneDate`，并在 `importReminders` 里把 `r.completionDate` 回填 `lastDoneDate`（需要先给 149 行加分支：`if todo.repeatRule != nil { todo.lastDoneDate = r.completionDate }`）。
  - C. 干脆不对循环待办建系统提醒（226 行前 `guard todo.repeatRule == nil else { continue }`）。
- 附带同源问题：一次性待办在系统侧被勾完成，也**回流不到 App**——`importReminders:146` 用 `knownExternalIDs` 跳过所有已映射项，而 `exportTodos` 又把状态单向覆盖成 App 侧的值。修法：已映射项在 `importReminders` 里做一次状态合并（`todo.isDone = r.isCompleted`），或把 `exportTodos` 的覆盖改成「时间戳较新者胜」。

### S2. todoMap / eventMap 只增不减：本地删除留系统孤儿，系统删除让本地永久静默失联
- 位置：映射写入 `:153`、`:187`、`:226`、`:249`、`:296`；读取 `:144`、`:178`、`:204`、`:282`；无任何删除分支
- 事实与影响：
  1. **本地删除待办**：`LT/TodoScreen.swift:116` 直接 `context.delete(list[i])`，全工程没有任何 `EventKitSync` 的 unmap 调用（`grep exportTodo|EventKitSync.shared` 在 TodoScreen 里零命中）。结果 `todoMap` 里那条 `uuid -> calendarItemIdentifier` 永久残留，系统「提醒事项」里那条提醒变成孤儿（App 再也不会更新它，也不会删它）；用户重建同名待办会得到新 UUID → 再建一条，系统侧出现重复。
  2. **系统侧删除提醒**：本地待办仍在，但 `fetchReminder(id:)`（266–271）返回 nil，`exportTodos:206` 的 `if let r = ...` 直接静默跳过——`count` 不增、无日志、无自愈。该待办从此**永远不再同步**，用户完全无感知。
  3. 时间记录同理：`eventMap` 的 key 是 `ev.id`，本地记录删除后 key 残留；`exportEvents:282` 只导出 `eventMap[uuid] == nil` 的项，于是「删了本地记录再重建」会重复建事件，而旧系统事件永久留在日历里。
- 修法：
  - 加 `func unmapTodo(_ uuid: String)` / `unmapEvent(_ uuid: String)`：删除本地对象前调用，从字典移键并 `persistMaps()`；若还要联动删系统对象，再 `store.remove(r, commit: true)` / `store.remove(e, span: .thisEvent)`（注意需要 `calendarGranted`，否则降级为只移键）。
  - `TodoScreen.swift:116` 的删除处（该文件不在本次可改范围，需由负责该文件的改动方接入）在 `context.delete` 前调用 `EventKitSync.shared.unmapTodo(uuid)`。
  - 自愈：`exportTodos:206` 改为
    ```swift
    if let r = await fetchReminder(id: extID) {
        ... 现有一致性逻辑 ...
    } else {
        // 系统侧已删除：丢掉僵尸映射，下次按“新待办”重建
        todoMap.removeValue(forKey: uuid)
        pendingReexport.append(todo)
    }
    ```
    同理 `exportEvents` 在 `store.event(withIdentifier:) == nil` 时移键重建。
  - 定期清扫：`syncAll` 末尾用 `Set(LTData.fetchTodos(in: context).compactMap { $0.id?.uuidString })` 与 `todoMap.keys` 求差，删除不在本地集合里的键（eventMap 用 `TimeEvent` 同法）。

### S3. 导入日历不做任何日历过滤：私人/共享/订阅日程全量进 App，且无分类、无来源标记
- 位置：`:174-177`（`calendars: store.calendars(for: .event)`）、`:180-189`（逐条建 `TimeEvent`，不设 `category`）
- 事实：
  - `store.calendars(for: .event)` 返回**全部**日历：本机私人日历、iCloud 家庭共享、订阅的节假日/体育赛程/生日。当前只靠 `!e.isAllDay`（182 行）挡掉全天项，定时私人日程（体检、面试、约会）会原样变成 App 的时间记录，并以标题（`e.title`，184 行）落库。
  - 导入记录没有 `category`（183–187 只设 `note/start/end`），在时间线/统计里一律显示「未分类」（`Persistence.swift:656、678`、`StatsScreen.swift:64`），90 天窗口 + 每次同步都会补，未分类记录会持续增殖，统计口径被稀释。
  - 也没有记录来源日历，事后无法区分「系统导入」与「手动记录」，无法做批量清理或撤销。
- 影响：隐私（私人日程标题进入 App 统计与时间线）+ 数据质量（未分类泛滥，日均/占比统计被系统日程带偏）。
- 修法：
  - 引入专用日历作为导入源：导出时 `e.calendar = dedicatedCalendar`（`store.calendar(withIdentifier:)` 找不到就 `EKCalendar(for: .event, eventStore: store)` 新建并 `store.saveCalendar(..., commit: true)`），导入时 `calendars: [dedicatedCalendar]`（172–176 行）。这样天然隔离私人日程，也解决 S2/中等 1 的「删除跟随」问题（可整日历重建）。
  - 若必须导入第三方日历，加白名单：设置页让用户勾选 `store.calendars(for: .event)` 中的若干项，存 `Set<String> calendarIdentifier` 到 UserDefaults，`importEvents:175` 改为 `calendars: store.calendars(for: .event).filter { allowed.contains($0.calendarIdentifier) }`。
  - 给导入记录打分类：`importEvents:183` 前 `ev.category = LTData.defaultImportedCategory(in: context)`（新建一个内置「日历导入」分类，`colorHex` 固定、`isBuiltIn` 语义同现有内置项），并给 `TimeEvent` 加来源字段（最小改动可复用 `note` 前缀如 `"[导入] "`，但推荐新增 `source: String?` 属性 + 轻量迁移；注意模型是程序化构建的，见 `Persistence.swift:328` 附近）。

---

## 二、中等

### M1. 单向同步：已导出的系统日历事件不跟随 App 侧的编辑与删除
- 位置：`:281-282`（`guard let uuid = ev.id?.uuidString, eventMap[uuid] == nil else { continue }`）
- 事实：`exportEvents` 只处理「未映射」的新记录，已映射记录既不更新 `title/start/end` 也不删除；`importEvents:180` 又因 `knownExternalIDs` 跳过它们。所以 App 内改标题/改时间段/删除记录，系统日历完全不动。
- 修法（按成本递增）：
  - 最低成本：把它写成已知限制（设置页 footer `:382` 或 README 写明「日历事件为单向快照，App 内改动不同步」）。
  - 中等成本：在 `:282` 后加更新分支——`if let extID = eventMap[uuid] { guard let e = store.event(withIdentifier: extID) else { eventMap.removeValue(forKey: uuid); continue }; if e.title != title || e.startDate != start || e.endDate != end { e.title = title; e.startDate = start; e.endDate = end; try? store.save(e, span: .thisEvent); count += 1 }; continue }`。
  - 完整方案：删除时联动 `store.remove(e, span: .thisEvent)`（配合 S2 的 unmap），并给 `TimeEvent` 存 `ekEventID` 而不是只靠 UserDefaults 映射（映射丢失后可自愈）。

### M2. 导出无时间窗：全部历史 TimeEvent 一次性灌进默认日历
- 位置：`:277-280`（`NSFetchRequest<TimeEvent>` 无 predicate、无 fetchLimit）
- 事实：首次同步会把 App 里所有历史记录（可能数千条、跨数年）逐条 `store.save` 到 `store.defaultCalendarForNewEvents`（`:293`），用户的私人默认日历被塞满；且没有进度提示（`SystemSyncSection.runSync:412-419` 只有一个 `ProgressView`），也没有「仅导出最近 N 天」选项。
- 修法：`req.predicate = NSPredicate(format: "start >= %@", Calendar.current.date(byAdding: .day, value: -30, to: Date())! as NSDate)`；并把首次批量导出做成一次性确认（设置页弹确认「将向系统日历写入 N 条记录」）；写入循环里按 200 条一次 `store.commit()`（`save(e, span: .thisEvent, commit: false)` 然后定期 `try store.commit()`）降低逐条 commit 的开销。

### M3. `fetchReminder(id:)` 每条待办全量拉取提醒事项，O(n·m)
- 位置：`:266-271`（每次 `predicateForReminders(in: nil)` + `fetchReminders` 全量），调用点 `:206`，外层循环 `:202`
- 事实：`syncAll` 已经是 `importReminders`（142 行一次全量）→ `exportTodos`（每个已映射待办再全量拉一遍）。100 条已映射待办 = 101 次全量回调式 fetch，事件循环被反复打断，同步明显变慢（并且都在 `@MainActor` 上，见 M6）。
- 修法：
  - A. 直接按 ID 查：`private func fetchReminder(id: String) async -> EKReminder? { store.calendarItem(withIdentifier: id) as? EKReminder }`（EventKit 提供同步的 `calendarItem(withIdentifier:)`，O(1) 索引查询，不需要谓词；`@MainActor` 内调用无并发问题）。
  - B. 若想保持异步：`exportTodos` 开头一次性 `let snapshot = Dictionary(uniqueKeysWithValues: (await fetchReminders(matching: store.predicateForReminders(in: nil))).map { ($0.calendarItemIdentifier, $0) })`，循环里查字典；把 `fetchReminder` 改成接受 snapshot 的纯函数。注意 `uniqueKeysWithValues` 遇重复 identifier 会崩，用 `Dictionary(_:uniquingKeysWith: { a, _ in a })`。
  - C. 进一步：`importReminders` 与 `exportTodos` 共用同一次全量结果，避免重复拉取（现在 142 与 206 各拉一次全量）。

### M4. `exportTodo(_:)` 是死代码，且与批量导出逻辑不一致
- 位置：`:237-256`
- 事实：全工程检索 `exportTodo` 只有定义、无调用（`grep -rn "exportTodo" LT/*.swift` 仅命中 EventKitSync.swift 自身），`TodoScreen.swift` 没有接入。因此「App 新建待办 → 立刻出现在系统提醒」并不存在，只有手动「立即同步」才会写。
- 同时 `:242` 只设 `r.isCompleted = todo.isDone`，**没有**像 `:216-217` 那样在已完成时补 `r.completionDate = Date()`——一旦接入，已完成的待办在系统里会显示「未完成」（EventKit 以 completionDate 判断已完成展示）。
- 修法：要么删掉（注释写明由 `syncAll` 统一处理），要么接入并在 242 行后补 `if todo.isDone { r.completionDate = Date() }`；接入点在 `TodoScreen` 新增待办保存后 `Task { await EventKitSync.shared.exportTodo(todo) }`（需负责该文件的一方配合）。

### M5. 映射持久化时机与覆盖导入的语义风险
- 位置：`:49-52`（persistMaps）、`:120`（syncAll 末尾）、`:250`（exportTodo）
- 事实：
  - `syncAll` 中途每写一条就改内存字典，但只在全部结束后 `persistMaps()`（120 行）。同步 1000 条时被系统杀掉/崩溃，映射全丢 → 下次同步对同批记录重新建事件，系统日历出现大批重复（去重完全依赖这份 UserDefaults）。
  - `DataTransfer.replaceAll` 导入备份时保留备份里的 `id`（`DataTransfer.swift:280、289、298` 等 `x.id = b.id`），但**不清空** `ek.todoMap / ek.eventMap`。若备份来自本机旧快照，映射可能仍指向已不存在的系统项；若来自另一台设备，同 UUID 会继承本机映射，导致「本地对象 ↔ 系统对象」错配。
- 修法：`importReminders/exportTodos/importEvents/exportEvents` 每次改动字典后立即 `persistMaps()`（或在 `syncAll` 里 `defer { persistMaps() }`）；`DataTransfer.replaceAll` 成功后调用 `EventKitSync.shared.resetMappings()`（清两字典 + 清 UserDefaults 两键），并把「覆盖导入会重置系统同步状态」写进现有确认弹窗文案（`DataTransfer.swift:388-400`）。

### M6. 主线程上做同步重活：大日历/大提醒库会卡住 UI
- 位置：`:12`（`@MainActor final class`）、`:177`（`store.events(matching:)` 同步全量取数）、`:143`（fetchReminders 回调）、`:295`（逐条 `store.save`）
- 事实：整个类被 `@MainActor` 钉住，`syncAll` 由 `:415` 的 `Task { @MainActor in ... }` 调用，`store.events(matching:)` 是同步阻塞调用，90 天 × 全部日历在日程密集的 iCloud 账户上可能数百毫秒到数秒；随后 `exportEvents` 逐条 save/commit 也在主线程。表现为点「立即同步」后界面冻结、`ProgressView` 不转。
- 修法：把 IO 部分移到 `nonisolated` 的后台任务：`Task.detached` 中构造/查询；EventKit 的 `EKEventStore` 允许跨线程使用（每次访问需自己的 store 实例更稳妥：在后台 `let bgStore = EKEventStore()`），查询结果 `[EKEvent]`（非 Sendable 的 EKObject）不要跨 actor 传，改为在后台抽取 `(identifier, title, start, end)` 的纯数据元组再回主线程落 Core Data（Core Data 用 `context.perform`）。最小改动：至少把 `:295` 的 `save` 改成批量 `try store.save(e, span: .thisEvent, commit: false)` + 每 200 条 `try store.commit()`。

---

## 三、建议

### A1. `id` 为 nil 时写入空串键，多个对象塌缩到一条映射
- 位置：`:153`（`todoMap[todo.id?.uuidString ?? ""]`）、`:187`（`eventMap[ev.id?.uuidString ?? ""]`）
- 事实：`id` 是可选的 `@NSManaged var id: UUID?`（`Persistence.swift:110`），构造时都赋值，但历史库/异常路径可能为 nil；`?? ""` 会让所有 nil 对象共用一个键，互相覆盖映射，去重失效。
- 修法：`guard let uuid = todo.id?.uuidString else { continue }`（importReminders 在 147 行前），`exportEvents` 同理（182 行前）。

### A2. 导入窗口的边界事件被整段导入
- 位置：`:173-177`（`withStart: from`）、`:181-182`（只判断 `end <= Date()`）
- 事实：predicate 按「与窗口相交」返回事件，一个从 100 天前开始、昨天结束的长事件（出差/旅行）会被整段（100 天）导入，远超 90 天窗口，直接炸掉统计。
- 修法：`let clampedStart = max(start, from)`，用 `clampedStart` 写入 `ev.start`；或直接跳过 `start < from` 的事件并记日志。

### A3. 「进行中记录导出 start+1800」的遗留数据无人清理
- 位置：`:283-285` 现在的跳过逻辑
- 事实：代码已不再产生假 30 分钟事件（详见 Q1），但若旧版本曾导出过，系统日历里那些 `[start, start+1800]` 的事件与对应 `eventMap` 键仍然存在，且因为已在映射里，既不会被更新也不会被删。
- 修法：提供一次性「清除同步痕迹」：清空两字典 + 对 `eventMap` 记录过的 `eventIdentifier` 逐个 `store.event(withIdentifier:)` 并删除（限定在专用日历，见 S3 修法 A，避免误删用户手动事件）。

### A4. 提醒事项导入同样无列表过滤
- 位置：`:142`（`store.predicateForReminders(in: nil)`）、`:146-155`
- 事实：nil 表示「所有提醒列表」，家庭共享清单、工作清单里的提醒都会变成 App 待办，且不记录来源列表，无法撤销。
- 修法：`store.predicateForReminders(in: [targetList])`，`targetList` = 专用列表（`store.defaultCalendarForNewReminders()`，或用户勾选的 `EKCalendar(for: .reminder)` 集合）；导入时把 `r.calendar?.title` 存进 `note`/新字段以便溯源。

### A5. 缺少「同步状态」可观测性与节流
- 位置：`:28-29`（仅 `lastResult` 文本）、`:107-132`（无并发保护）
- 事实：除一句「导入 N 条、导出 N 条」外，没有失败计数、没有逐条错误汇总（`:229、:253、:299` 只 `NSLog`），用户无法知道哪些条目失败；`syncAll` 本身没有重入保护（UI 靠 `isSyncing` 挡，但 `exportTodo` 等入口没有）。
- 修法：`syncAll` 返回结构化结果（`struct SyncSummary { imported, exported, failed, skipped }`）并在设置页显示失败条数与「查看详情」；`EventKitSync` 内加 `private var isSyncing` 早退保护。

---

## 四、逐条答复任务中的 6 个问题

**Q1「导出 TimeEvent 时进行中记录 end==nil 被导出成 start+1800 秒，是否应跳过？」**
当前代码**已经跳过**，无需改动：`:283-285`
```swift
guard let start = ev.start, let end = ev.end, end > start else { continue }
```
注释（283–284 行）明确写了「原来按 start+30 分钟造一条假事件，会在系统日历里留下不存在的时间段」，说明该行为已被移除。结论：应跳过 —— 现状符合；残留风险只剩旧版本已写入的假事件与映射（见 A3）。

**Q2「已导出事件在 App 侧被编辑/删除后系统日历不跟随（单向）」** —— 属实，列为已知限制或补更新分支，见 M1（`:281-282`）。建议至少在 `SystemSyncSection` 的 footer（`:382`）写明「时间记录 → 日历为单向导出，App 内改动不会回写」。

**Q3「importEvents 导入全部日历事件（含私人日程）、导入后无分类，是否导致未分类时间记录泛滥；是否应按专用日历过滤）」** —— 属实且是隐私问题，见 S3（`:174-177`、`:183-189`）。结论：应按专用日历过滤（推荐专用「Lietae」日历方案），并给导入记录打固定分类。

**Q4「todoMap/eventMap 只增不减：删除本地项后映射残留，系统侧删除提醒后本地仍映射；影响与建议」** —— 属实，见 S2（写入点 `:153、:187、:226、:249、:296`；无删除分支；`fetchReminder` 返 nil 时 `:206` 静默跳过）。影响：系统侧孤儿、重复导出、本地永久失联。建议：unmap API + 删除处接入 + `else` 分支自愈 + 同步末尾按本地集合清扫。

**Q5「fetchReminder(id:) 每条待办都全量拉提醒事项（O(n*m)），给批量优化建议」** —— 属实，见 M3（`:266-271` + `:206`）。推荐直接 `store.calendarItem(withIdentifier:)`（O(1)），或一次全量快照建字典复用，并与 `importReminders` 共享同一次拉取。

**Q6「EKReminder.isCompleted/completionDate 与循环待办（isDone 恒 false）的语义冲突：系统提醒会不会永远不显示完成」** —— 会，而且更糟：不仅「永远不显示完成」，每次同步还会把用户在系统里勾上的完成状态抹回未完成（`:206-210` 对 `isDone == false` 的循环待办无条件 `r.isCompleted = false; r.completionDate = nil`）。根因是 `Persistence.swift:193` 循环待办不翻 `isDone`、只写 `lastDoneDate`，而 EventKit 只有 `isCompleted/completionDate` 一个布尔通道。见 S1，推荐修法 A（循环待办退出状态回写）。

---

## 五、优先级建议（若只做三件事）
1. S1：循环待办不再回写 `isCompleted`（一行 `guard todo.repeatRule == nil`，止住「系统完成被抹掉」）。
2. S2：`else` 分支自愈 + `unmap` 接入删除路径（止住重复与永久失联）。
3. S3：专用日历（导入限专用日历、导出写专用日历），同时把私人日程隔绝在外，并为 M1 的删除跟随打好基础。
