# iPad Pro 13-inch (M5) 视觉巡检报告

- 设备：iPad Pro 13-inch (M5)，iOS 26.3，UDID `1BD6E2C1-26DE-4958-8876-760F64FE2642`
- App：时迹 `com.leo.shiji` 1.0 (1)
- 巡检时间：2026-11-30
- 方法：五个 Tab × dark/light 各一轮截图；子页面点击覆盖；注入测试数据（跨零点睡眠、并行记录、计划、待办）后复验
- 截图目录：`/tmp/ipad-audit/`
- 构建方式：`xcodebuild ... -derivedDataPath DerivedDataAgentH build` → BUILD SUCCEEDED → 装机 → 复验

## 一、五个 Tab（dark / light）

| 页面 | dark | light | 结论 |
|---|---|---|---|
| 时间线 | ✓ | ✓ | iPad 双栏（左目标+胶囊+24h色块 / 右流水）正常；日期导航行、右上角「+」唯一；无截断/重叠 |
| 计划 | ✓ | ✓ | 月历网格对齐、日计划点（x/y）显示正确；周胶囊行、月计划/总结输入框正常；右上角日历入口唯一 |
| 统计 | ✓ | ✓ | 分段控件、概览数字、环形图、分时柱状图、作息时段分区正常；无多余工具栏 |
| 待办 | ✓ | ✓ | 新建按钮唯一；列表收窄居中、留白合理 |
| 设置 | ✓ | ✓ | 外观分段、九分类+新增、反馈开关、数据管理入口、关于/软件介绍均完整 |

通用检查：文字截断 ✗、重叠 ✗、工具栏按钮重复 ✗、颜色对比 ✗、列表分隔 ✗、日期导航行 ✗。

## 二、子页面

| 子页面 | 结论 | 备注 |
|---|---|---|
| 计划→月→周 | ✓→✓ | 月视图日期点、周胶囊正常；周视图 7 天列表对齐、要点预览+计数显示完整 |
| 计划→周→日 | ✓ | iPad 双栏正常；跨零点睡眠只显示当天尾段（06–07）；并行记录上下叠放无重叠 |
| 年视图（Q1–Q4） | ✓ | 两列两行网格、季度内三个月卡片对齐；11 月高亮+进度条正确；底部略有留白（可接受） |
| 数据管理 | ✓ | 三个删除确认行+计数、备份导出/导入区、footer 说明均完整 |
| 软件介绍 | ✓ | 三个分区卡片限宽居中、行宽舒适；无截断/重叠 |

## 三、修复项

### 布局修复
1. **PlanScreen.swift —「回本月」位置（父代理要求，高优先级）**：从月份标题下方移到导航行右侧，与右箭头同行内联（间距 8pt），仅 `!isViewingThisMonth` 显示。复验：切到 2026 年 10 月后截图，胶囊位于 `[◀] … [标题] … [回本月] [▶]` 的正确位置。
2. **PlanWeekView.swift — 周日期导航文字截断**：顶部日期（`11月30日 – 12月6日`）被压缩成「11月…」。加 `.lineLimit(1).fixedSize(horizontal: true, vertical: false)`。复验：final 截图显示完整日期。
3. **SettingsScreen.swift — 分类「已归档」徽标不刷新**：行内容原本内嵌在 `NavigationLink` label，Core Data 仅属性变更时 List diff 不重绘。抽出 `CategoryListRow`，用 `@ObservedObject` 直接观察 `TimeCategory`。复验：置 `通勤.isArchived=1` 后列表正确显示「已归档」徽标（测试完已还原为 0）。

### 口径修复（父代理要求）
4. **TimelineScreen.swift**：`dayEvents` 改为取与当天有交集的事件（含跨零点）；`todayGoalSlices` 改用 `LTData.aggregateDay`（目标按当天裁剪口径）；24h 色块条按天边界裁剪，跨零点色块不再越界绘制。
5. **PlanDayView.swift**：`reloadEvents()` 改用 `LTData.fetchEvents(overlappingDay:)`；`recordedSeconds` 改用 `LTData.recordedSeconds`（并集）；`slices` 改用 `LTData.aggregateDay`。
6. **StatsScreen.swift**：`recordedSeconds` 改用 `LTData.unionSeconds`（裁剪后过滤 `start>=end`），覆盖率不再 >100%；分类明细 `clippedSlices` 保持按分类累加。
   - 复验数据：跨零点睡眠 + 并行工作/学习后，日页显示「已记 10 小时 · 覆盖 85%」（并集 7+2.5+0.5=10h，旧累加会是 10.5h）；统计页今日显示「2 小时 30 分钟 · 覆盖 21%」，分类明细「工作 100% / 学习 20%」——百分比之和 >100% 是并行叠加的意图行为。

## 四、剩余事项

- 统计页「工作 100% + 学习 20%」是并行分类占比之和 >100%：按需求方说明属意图行为，未改。
- 设置页分类列表中归档行的「已归档」徽标完整 UI 保存链路未能在模拟器上完整点击验证（SwiftUI toolbar「保存」按钮不在 AX 树里，坐标点击命中了图标），已改为数据层+重启验证渲染，并从代码上用 `@ObservedObject` 保证刷新。
- 年视图底部有少量留白，属可接受范围。

## 五、涉及文件

- `LT/PlanScreen.swift`（回本月位置）
- `LT/PlanWeekView.swift`（周导航日期不截断）
- `LT/SettingsScreen.swift`（分类行 `@ObservedObject` 修复徽标刷新）
- `LT/TimelineScreen.swift`、`LT/PlanDayView.swift`、`LT/StatsScreen.swift`（口径修复）

未改 `LTApp.swift` / `DataTransfer.swift` / `Persistence.swift` / `project.yml`；未执行 xcodegen；compact 分支逻辑保持不变；无新依赖。
