# 时间线接入「日计划要点」

日期：2026-12-01　工程 `/Users/leo/Desktop/lt`　验收机 iPad Pro 13-inch（M5）`1BD6E2C1…`

## 需求

「计划」页的日页里有 `🎯 日计划要点`（`PlanItem`：text / isDone / hour），时间线里看不到，每天要两头切。
现在时间线顶部直接显示当天要点，并且**能直接勾选**。

## 实现

- `TimelineScreen` 新增 `@FetchRequest` 取 `PlanItem` 全量（`@FetchRequest` 的 predicate 不能绑 `@State day`，所以取全量后在视图里按天过滤；一天几条，量很小）。
- `dayPlans`：按 `LTData.isSameDay(date, day)` 过滤后排序 —— **排了小时的按时刻在前**，`hour = -1`（未排时段）的排后面（原来按 hour 升序会把 -1 排最前，看着乱）。
- `dayPlanCard`：标题「今日计划 / 当日计划」+ `完成数/总数`，最多列 6 条，超出显示「还有 N 条，去「计划」页查看」。卡片放在**「当日待办」之上**（先看计划再看待办）。
- 复用计划页的 `PlanPointRow`（同样的完成圆点 + 划线样式 + 长按菜单）；给它加了 `allowsSchedule: Bool = true`，时间线传 `false` —— 长按菜单里不出现「安排时间」，因为时间线没有排时段面板，避免点了没反应。
- 勾选即写库（`PlanPointRow` 内部 `item.isDone.toggle()` + `LTData.save`），「计划」页同一对象同步变化。

## 顺带修掉的一个刷新 bug

`PlanPointRow` 原来用 `let item: PlanItem`：`@FetchRequest` 只在增删时通知，`isDone` 原地修改**不会触发该行重渲染** —— 在时间线卡片上表现为「圆点不变、只有右上角进度在跳」。
改成 `@ObservedObject var item: PlanItem` 后，勾选立即显示实心圆 + 划线。计划页同样受益（之前那里也要等整页重算才变）。

## 验证（AX + sqlite）

| 项 | 结果 |
| --- | --- |
| 卡片出现 | 时间线周条下方出现「今日计划 · 0/2」，列出 `Ni`（带 `06:00` 标签）和 `Hey`，位于「今日待办」之上 ✅ |
| 排序 | 有小时的 `Ni` 在前，`hour = -1` 的 `Hey` 在后 ✅ |
| 勾选（第一次） | 点 `Ni` → `ZPLANITEM ZISDONE 0 → 1`，进度 `0/2 → 1/2` ✅ |
| 勾选（第二次，验证刷新） | 点 `Hey` → 库两条都 `ZISDONE = 1`，进度 `2/2`，两行圆点都变实心勾 ✅ |
| 构建 | BUILD SUCCEEDED，项目内 warning 0 ✅ |

界面效果见 `lt-plan-checked-land.png`（2/2 状态）。
