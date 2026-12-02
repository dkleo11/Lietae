# 时迹 (LT)

一个在 iPhone 上把「年 → 月 → 周 → 日」四级逐层落到每天的计划 + 时间记账 App，
同时吸收「时间日志 / aTimeLogger」那类 App 的记录方式：轻点即开始、按天回看、分类目标、覆盖率。

## 目录

- 路径：`/Users/leo/Desktop/lt`
- Bundle ID：`com.leo.shiji`
- 最低版本：iOS 17.0（iPhone，竖屏）
- 工程由 **XcodeGen** 驱动：改源码后如需新增文件，跑 `xcodegen generate`，不要手改 `.xcodeproj/project.pbxproj`

## 构建与运行

```bash
cd /Users/leo/Desktop/lt
xcodegen generate                     # 仅在增删源文件后需要
xcodebuild -project LT.xcodeproj -scheme LT \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath DerivedData build
xcrun simctl install booted DerivedData/Build/Products/Debug-iphonesimulator/LT.app
xcrun simctl launch booted com.leo.shiji
```

用 Xcode 打开 `LT.xcodeproj` 也可以直接 Run（真机需选自己的 Team）。

## iPad 适配

- `TARGETED_DEVICE_FAMILY = 1,2`，iPhone / iPad 通用；iPad 支持四个方向（iPhone 保持竖屏）。
- 根导航按 `horizontalSizeClass` 分流（`LTApp.swift`）：
  - **compact**（iPhone 竖屏）：底部 TabView，行为与之前完全一致；
  - **regular**（iPad / 大屏）：`NavigationSplitView` 侧栏（五个入口常驻 `ZStack` 切换，切走再切回不丢各自的导航栈状态）。
- 宽度容器（`Components.swift`）：`.readableContent(maxWidth:)` 在 regular 宽度把正文收窄居中；`.floatingTabCompensation(compact:regular:)` 让「为悬浮 Tab 栏预留的底部留白」在 iPad 上自动变小。
- 页面级适配：时间线双栏（左：今日目标 + 快速开始 + 时间块条；右：流水卡片）；日页双栏（左：计划要点 + 晨间/夜晚日志；右：时间轴 + 今日时间）；年计划两列两季网格；统计/待办/设置收窄居中。所有 iPad 布局都包在 `hSize == .regular` 分支里，iPhone 上的已验收布局不受影响。


## 信息架构

共五个 Tab：

| Tab | 内容 |
| --- | --- |
| 时间线 | 一键开始/停止记录、当日时间块、流水、未记录时段与补录 |
| 计划 | 年计划表（Q1–Q4 × 12 月）→ 月历 + 月计划/总结 → 周计划 → 日页 |
| 统计 | 今日/本周/本月报告、分类占比、每日趋势、作息分布、目标达成 |
| 待办 | 轻量待办清单 |
| 设置 | 分类管理（名称/颜色/图标/每日目标） |

### 计划页的层级

1. **年计划**（工具栏右上角日历按钮进入）：Q1–Q4 四栏，每栏三个月，卡片显示「计划完成数 / 记录时长」；底部全年统计与月度批注。
2. **月计划**：7 列月历（点日期进日页，**左右滑动切换上/下月**）+ 周计划 chips（点进周页）+ 📋 月计划 + 📝 本月总结（两类批注存 `PeriodNote`，scope 分别为 `month-plan` / `month-summary`）。
3. **周计划**：一周七天的「日计划要点 / 完成情况」概览 + 本周统计 + 本周总结；**左右滑动切换上/下周**（标题与日期范围跟随）。
4. **日页**：`🎯 日计划要点`（可勾选完成）、`🕐 时间轴`（06:00–23:00 每小时一行，左计划右实况色条，行尾 `+` 可排计划或补录）、`今日时间`（分类目标进度 + 合计 + 未记录）、`晨间日志 / 夜晚总结`。

## 数据模型（Core Data，代码建模）

`LTModel.shared` 在 `Persistence.swift` 里用 `NSManagedObjectModel` 手写六张表：

- `TimeCategory`：name / tintHex / symbol / isArchived / sortIndex / **dailyTarget**（秒，0 = 不设目标）
- `TimeEvent`：start / end（nil 表示进行中）/ note / category；`duration = max(0, end - start)`
- `PlanItem`：date / text / isDone / **hour**（6…23，-1 = 未排时段）
- `TodoItem`、`DailyNote`（morning / evening，按日一条）、`PeriodNote`（anchorDate + scope，周/月批注）

首次启动只写入 9 个默认分类及其每日目标（睡眠 8h、工作 8h、学习 2h、运动 1h…），不写任何示例记录。

### 数据安全

如果旧库的结构与当前模型不兼容导致加载失败，不删除文件，而是把它改名归档为
`LT.sqlite.broken-<时间戳>` 后重建新库，旧数据始终留在沙盒里可人工找回。

## 关键实现点

- **一键记录**：开始计时把 `end` 置 nil，界面上是「进行中」卡片；支持同时进行多项，结束任一项时只写自己的 `end`。
- **未记录时段**：当日 0 点（或首条记录起点）到「现在」之间的空档按段列出，可直接补录。
- **目标进度**：`CategorySlice` 由 `LTData.aggregate(events)` 聚合出「名称 / 色 / 秒数 / 目标 / 是否达标」，`TargetRow` + `TargetBar` 统一渲染。
- **计划与实况对照**：`PlanItem.hour` 决定它落在时间轴哪一行，`HourAxisRow` 用 `GeometryReader` 把当小时内的 `TimeEvent` 按占比画成色条，一眼看出「计划 vs 实际」。
- **批注作用域**：`PeriodNote.scope` 用 `<粒度>-<类型>` 字符串（`week-plan` / `week-summary` / `month-plan` / `month-summary`），`LTData.findPeriodNote` 按「日锚点 + scope」唯一检索。

## 目录结构

```
LT/
  LTApp.swift          入口 + 五个 Tab（记住上次所在 Tab）
  Persistence.swift    Core Data 模型、种子数据、LTData 查询/聚合工具、CategorySlice
  Components.swift     Fmt / Haptics / DayBlockBar / SectionCard / CompletionCircle / TargetBar / TargetRow
  TimelineScreen.swift 时间线：进行中、快速开始、当日时间块、流水、未记录、今日目标
  EventEditor.swift    记录的新增与编辑
  PlanScreen.swift     计划 Tab 根：PlanScreen + MonthBoard（月历 / 周 chips / 月批注）
  PlanYearView.swift   年计划表（Q1–Q4 四栏）
  PlanWeekView.swift   周计划
  PlanDayView.swift    日页：计划要点 / 每小时时间轴 / 每日目标 / 晨间与夜晚日志
  StatsScreen.swift    统计报告
  TodoScreen.swift     待办
  SettingsScreen.swift 分类管理与每日目标
```

## 系统同步（默认关闭）

设置页有「系统同步」分区：授权后，系统提醒事项可导入为待办、日历日程可导入为时间记录；App 的时间记录也会导出到专用日历「Lietae」。

**默认不自动同步**（`ek.autoSync` 缺省 `false`）：只有点「立即同步」才跑一次；想要实时跟进，再手动打开「前台自动同步」。关着的时候，App 启动、回前台都不会去读系统库 —— 授权之后首屏不再因此卡顿。

## 尚未实现（有意留白）

- 桌面小组件、iCloud 多设备同步 —— 超出本轮范围，架构上不影响后补。
- 通知提醒、App 图标自定义。
