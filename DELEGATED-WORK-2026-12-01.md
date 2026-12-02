# 子代理并行成果 + 合并（2026-12-01 下午）

工程 `/Users/leo/Desktop/lt`。本次三件事：开始面板点击逻辑（主会话）、循环提醒结束日期（子代理 A）、周/月计划批注占位文案（子代理 B）。

---

## 1. 开始面板「只能点图标」→ 整行可点（主会话）

根因：`StartCategoryPicker` 行是 `Button { } label: { rowLabel(...) }` + `.buttonStyle(.plain)`。
`.plain` 下命中区域 = 实际绘制内容（图标/文字/尾部图标），中间的 `Spacer`、行尾空白点不动。

改法（`TimelineScreen.rowLabel` 末尾，一处覆盖三个 Button）：
```swift
.frame(maxWidth: .infinity, alignment: .leading)
.contentShape(Rectangle())
```
同一 bug 在 `EventEditor` 的分类层级列表也存在（只有图标和文字能点），一并修。

验证：面板渲染正常；AXPress 点「睡眠」→ 库里新增进行中记录（`ZEND = null`）✅。
限制：合成坐标点击在这个旋转窗口落点不准，**「点空白处」这一步需手动确认**。

---

## 2. 循环提醒加「结束日期」（子代理 A）

- 数据：`TodoItem.repeatEndDate: Date?`（`Persistence.swift:121`），程序化模型 `attr("repeatEndDate", .dateAttributeType, optional: true)`（:323）。
- **迁移保障**：`PersistenceController` 同时设置 `shouldMigrateStoreAutomatically / shouldInferMappingModelAutomatically` 与对应的两个 `NSMigrate…Option`，旧库就地轻量迁移，不会触发「归档改名 + 重建」那条丢数据路径。
- 语义：`isRepeatEnded`（:192）按**整日**比较 `nextDueDate` 与 `repeatEndDate`（结束日 0 点边界不会误杀当天下午那一轮）；`isDueForList` 先判它。`doneThisRound` 不变 → 已勾的那一轮仍显示完成态，也会留在「已完成」区。
- UI：`TodoEditor` 循环区新增「结束日期」Toggle + `DatePicker(.date)`；关闭或关掉循环时写入 nil（`TodoScreen.swift:359`）。
- 备份：`BackupTodoItem.repeatEndDate`（可选，旧备份缺字段自动 nil），导出/导入都带。
- **时间线侧（主会话补）**：`TimelineScreen.dayTodos` 在 `doneThisRound` 之后加 `if t.isRepeatEnded { return false }` —— 不加的话 `nextDueDate` 会继续递增，已结束的循环待办一直留在时间线。

---

## 3. 周/月计划批注「写进去了还显示提示」（子代理 B）

根因（读代码确认，非猜测）：四处批注都是
```swift
TextEditor(text: Binding(get: { note?.text ?? "" }, set: { note?.text = $0; save }))
  .overlay { if (note?.text ?? "").isEmpty { Text("提示…") } }
```
`note` 是 `@State` 里的**对象引用**；敲字只改 Core Data 对象属性，引用没变 → SwiftUI 不重算 body → 那次渲染算出的 `isEmpty == true` 被永久沿用，灰字 overlay（永远画在 TextEditor 之上）盖在新输入的文字上。和 `TodoRow/PlanPointRow` 是同一个「对象属性变更不触发重绘」的坑。

改法：新增 `LT/PeriodNoteEditor.swift`，四处共用：
- 单一数据源：`@State text` 同时供 TextEditor 与占位判断，结构上不可能「有字 + 还显示占位」；
- set 闭包先写 `text`（必然触发重绘 → 占位当帧消失），再落库；
- `onAppear` / `onChange(of: anchor)` 从库读回（`LTData.ensurePeriodNote` 顺带补空记录）。

覆盖 4 个 scope：`week-plan`、`week-summary`（PlanWeekView）、`month-plan`、`month-summary`（MonthBoard）。删掉了重复的 `noteBinding / ensureNotes / planNote / summaryNote` 等 `@State` 与手工加载。

无模拟器验证：`xcodebuild` BUILD SUCCEEDED + warning 0；另用 `swiftc` 把项目 `Persistence.swift` 编成 macOS 可执行 harness，内存库跑 4 scope × 空/输入/重进/追加/清空 **59 项断言全 PASSED**。

**遗留（未改，同一 bug）**：`PlanDayView` 的晨间日志 / 夜晚总结（`:273-287`、`:293-307`，绑定在 `:436-453`）也是这个写法。要修可复用同一组件（需加 `DailyNote` 变体或直接传 `Binding`）。

---

## 构建

主会话在合并三处改动后跑 `xcodegen generate` + `xcodebuild clean build` → **BUILD SUCCEEDED**，项目内 warning 0。

## 装机实测（iPad Pro 13" 模拟器 1BD6E2C1）

| 验证 | 操作 | 结果 |
| --- | --- | --- |
| 轻量迁移 | 装新版启动 | `ZTODOITEM` 多出 `ZREPEATENDDATE` 列；事件/待办/计划条数不变；目录里没有归档改名的新库 ✅ |
| 循环结束日=昨天 | 把「准备周报」设 `day:1` + 结束日 11/30 | 时间线「今日待办」整块消失（该条不再提醒）✅ |
| 循环结束日=+3 天 | 结束日改 12/04 | 「今日待办 0/1」重新出现，带「每天」标签 ✅ |
| 月计划有内容 | 写入「这个月把报告写完 ABC」 | TextArea 的 AX label 就是这段字，占位「这个月想完成什么…」不再出现 ✅ |
| 本周总结空 | 未填 | 占位「月底在这里回顾这个月…」正常显示 ✅（有内容不显示 / 空才显示，对照成立） |
| 周计划有内容 | 写入「本周把计划页改顺 ABC」 | 周计划框显示该文字、无残留灰字；本周总结仍显示占位 ✅ |

输入过程中「占位当帧消失」这一步受限于 Simulator 的 AX 键盘焦点（合成键盘事件被拒），由子代理 B 的 59 项内存库断言 + 单一数据源结构保证，真机手感需手动确认一次。

## 4. 其余文本框一起修 + 共用组件（第二轮）

用户反馈「其他文本框也有打了字提示不消失」。排查后确认**只有自定义占位 overlay 的 TextEditor 会中招**，全部收口到一个组件：

- 新增 `NoteTextEditor`（`PeriodNoteEditor.swift` 内）：`TextEditor` + 占位都读同一个 `@Binding text`，调用方必须接 `@State`。
- `PeriodNoteEditor` 改为内部复用 `NoteTextEditor`（4 个 scope 不变）。
- `PlanDayView` 的**晨间日志 / 夜晚总结**：原来 `morningBinding` 直接读 `note?.morning`，现在加 `@State morningDraft / eveningDraft` 作为渲染源，`onAppear` 从 `DailyNote` 载入，set 先写 draft 再落库，两个 Section 换成 `NoteTextEditor`。
- 其余输入框（待办标题、补录备注、分类名称、AI 输入、排时段）用的是系统 `TextField` 的内建 placeholder —— 由 UIKit 自己维护，**不会**出现这个 bug，不需要改。

实测（日页 12/01）：晨间日志写入内容 → 显示该文字、无灰字叠加；夜晚总结留空 → 占位「睡前回顾：做了什么、明天注意什么…」正常显示 ✅。
