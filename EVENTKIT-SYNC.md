# EventKit 系统同步：实现与实测报告

日期：2026-12-01　工程：`/Users/leo/Desktop/lt`（XcodeGen，非 git）
验收机：iPad Pro 13-inch（M5）`1BD6E2C1-26DE-4958-8876-760F64FE2642`，iOS 26.3

---

## 一、本轮做了什么

新增 `LT/EventKitSync.swift`（`@MainActor ObservableObject` 单例）+ 设置页「系统同步」区块：
授权日历 / 提醒事项（iOS 17 `requestFullAccessToEvents` / `requestFullAccessToReminders`）、
「立即同步」、上次同步结果、口径说明 footer。映射（本地 UUID ↔ 系统 externalID）存 UserDefaults。

### 1. 授权状态不刷新（实测发现并修掉）

授权成功后页面一直显示「未授权」——`hasCalendarAccess` 是现算计算属性，`@StateObject` 收不到变更。
改为 `@Published calendarGranted / reminderGranted` + `refreshAccess()`（`init`、授权回调、`.onAppear` 三处调用）。
系统侧 TCC 记录 `kTCCServiceCalendar|com.leo.shiji|2` 证明权限确实生效，问题纯在 UI。

### 2. 日历导入过滤口径（原实现会把统计炸掉）

首次同步实测「导入 30 条」，其中 **30 条是模拟器默认日历里的全天节假日（春节/除夕/雨水…），
每条 24 小时**，未分类总时长 1161 小时。现行口径：

- 跳过 `isAllDay`（节假日、生日、节气、订阅赛程）；
- 只导入**已结束**的日程（`end <= now`）——时间日志记的是已用掉的时间，未来日程会污染今天/本周统计；
- 窗口 = 过去 90 天（不再往未来取）；
- 跨窗口的长事件按 90 天边界裁掉前半段（`max(start, from)`），否则一条「100 天前开始、昨天结束」的出差会把统计整段拉长。

### 3. 导出→导入自反馈繁殖（实测复现并修掉）

清空映射后重同步，库里出现**成对记录**：`运动 11-28 06:00–07:00`（带分类）+ 同名未分类副本，
`时间记录 11-30 10:00–19:00` + 副本——App 导出到系统日历的记录，下次同步被当成系统事件又导入一遍，无限增殖。
修法：新增专用日历 **「Lietae」**（首次导出时自动创建，source 取 `defaultCalendarForNewEvents?.source`，
模拟器上没有 `.local` source 时直接找 `.local` 会失败）：
导出写进它，导入 `calendars.filter { $0.title != "Lietae" }` 排除它。

### 4. 映射丢失后不重复导出

映射存 UserDefaults，重装/清数据会整个丢掉，那时会把所有记录再导出一遍。
加了一层**内容指纹去重**：导出前先扫专用日历，按 `标题 + 起止秒` 建索引；命中就接回映射、不新建事件。

### 5. 映射自愈与清理

- `fetchReminder(id:)` 用 `store.calendarItem(withIdentifier:)`（O(1)），原来每条已映射待办都全量 `fetchReminders` 再线性匹配（O(n·m)）；
- 系统侧提醒被删除 → 丢僵尸映射并按新待办重建（原来静默跳过，该待办永久失联）；
- 系统侧事件被删除 → 同样丢映射；
- `unmapTodo / unmapEvent`：本地删除前清映射（`TodoScreen.delete` 已接入）；
- `resetMappings()`：备份覆盖导入后调用（`DataTransfer.runImport` 已接入）；
- `clearEventMappings()`：设置页「清空全部时间记录」后调用；
- 每次改映射后立即 `persistMaps()`，不再只在 `syncAll` 末尾落盘。

### 6. 完成状态语义（循环待办）

循环待办的完成态走 `lastDoneDate`、`isDone` 恒 false，而 EventKit 只有 `isCompleted` 一个布尔通道。
原实现每次都 `r.isCompleted = todo.isDone`，等于把用户在「提醒事项」里勾掉的完成状态**抹回未完成**。
现在：循环待办只建提醒、不回写完成态；一次性待办**双向**（导入侧把系统勾选回流到 `isDone`）。

### 7. 其他

- 导出 `commit: false` 批量提交，末尾一次 `store.commit()`（几千条历史时不逐条 commit 拖死主线程）；
- 进行中的记录（`end == nil`）不导出（原来按 `start+30 分钟` 造假事件）；
- 导出时若 App 内改了标题/时间，系统日历事件跟随更新（删除不联动）；
- 待办指定了具体时间时，`dueDateComponents` 带上 `.hour/.minute`；
- `SettingsScreen` 去掉外层多余 `Section`（`SystemSyncSection` 自带 header/footer）；
- 编译警告清零（另一路并行完成：`DataTransfer.swift:478` URL→Identifiable、`Persistence.swift:465/520/521`、`SettingsScreen` 的 `try?`）。

另外修了上轮遗留的**待办排序/徽标不一致**：新增 `TodoItem.effectiveDue`（循环看 `nextDueDate`、一次性看 `dueDate`），
`TodoRow.dueText/timeBadge` 与 `TimelineScreen` 排序统一走它。

---

## 二、实测证据

| 步骤 | 结果 |
| --- | --- |
| 授权日历 | 弹窗文案取自 `NSCalendarsFullAccessUsageDescription`；TCC `auth_value=2`；重启 App 后 AX 显示「日历, 已授权」✅ |
| 授权提醒事项 | AX 显示「提醒事项, 已授权」，绿勾 ✅ |
| 首次同步（旧口径） | 导入 30、导出 20 → 库内 35 条，30 条 ≥20 小时全天事件，未分类 31 条（已复现问题）|
| 新口径首次同步 | 导入 0、导出 4 → 库内 4 条，无 24h 事件 ✅ |
| 专用日历创建 | 模拟器日历库 `Calendar` 表出现 `rowid=11 title=Lietae`；新播种记录导出落 `calendar_id=11` ✅ |
| 映射清空后再同步 | 「导入 0 条、导出 0 条」，Lietae 仍 4 条、App 仍 4 条 —— 指纹去重生效、不重复导出、不自增殖 ✅ |
| 连续第二次同步 | 事件数 17→17、Lietae 5→5，稳定 ✅ |
| 时间线页面 | 周条 11/30–12/6、今天选中；无节气/节假日记录、无批量未分类记录 ✅ |

（测试过程中在模拟器日历库留下的历史导出版本已清理：先临时 `drop trigger clean_attachments_attachment_file_deleted`
（它调用的 `CalNoteAttachmentDeleted` 在 sqlite3 CLI 里不存在，直接 delete 会整条失败），删完重建 trigger，
`pragma integrity_check` = ok。）

---

## 三、已知限制 / 待决策（未做，不是遗漏）

1. **导入的日历记录没有分类**：在时间线/统计里显示「未分类」。要产品决策：新建内置「日历导入」分类 / 让用户选日历白名单 / 加 `source` 字段（需轻量迁移）。
2. **私人日程会进 App**：现在导入所有非 Lietae 日历（已过滤全天与未来项），但标题仍可见。若要更严，可加「只导入选中的日历」白名单（设置页勾选）。
3. **删除不联动**：App 删记录，系统日历那条保留；系统删事件，App 记录保留（只在下次同步时丢映射）。单向快照属已写明限制。
4. **`lastResult` 只在内存**：重启 App 后「上次同步」消失，建议落 UserDefaults。
5. **主线程 IO**：`EventKitSync` 整体 `@MainActor`，`store.events(matching:)` 与逐条 save 都在主线程；已用批量 commit 缓解，彻底后台化需要重构（EventKit 对象非 Sendable，要抽纯数据再回主线程落库）。
6. **提醒事项无列表过滤**：`predicateForReminders(in: nil)` 会把所有列表（含家庭共享/工作清单）导入成待办。
7. 审查报告 `EVENTKIT-REVIEW.md` 里的 S1/S2/S3 与 M1/M3/M5/A1/A2 已在本轮修掉；M2（无时间窗导出）因导出已改到专用日历，风险降级；M4（`exportTodo` 未接入）保留钩子并补了 `completionDate` 修正。
