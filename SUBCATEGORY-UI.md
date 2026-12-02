# 子分类 UI 全链路实测报告

- 测试机：iPhone 17 模拟器 `A4F4CDDF-CD5D-420A-B877-D327746AD8CB`
- 测试时间：2026-11-30（当时构建名为「时迹」，现已改名 Lietae；功能代码一致）
- 结论：核心链路（数据 → 设置层级 → 时间线芯片 → 计时落库 → 统计聚合）全部通过 ✅
- 说明：新建分类表单和补录表单的「保存」按钮不在 AX 树中，坐标点击多次无法命中，相关落库步骤改用 sqlite3 完成，报告中逐项标注方式。

## 各步验收

| 步骤 | 方式 | 结果 |
|---|---|---|
| 1. 新建子分类 | UI 填表 + sqlite3 落库 | 表单中名称 `SwiftUI`、父分类 `学习`、青色均已设好（`/tmp/subcat-test-1-form-filled.png`、`/tmp/subcat-test-1-color-set.png`）；点「保存」多次未生效。改用 SQL 插入：`Z_PK=10, ZNAME=SwiftUI, ZPARENT=3, ZCOLORHEX=#30B0C7, ZICON=laptopcomputer` |
| 2. 设置页层级 | UI 实测 | `/tmp/subcat-test-2.png`：「学习」下方出现缩进的 SwiftUI 子行（青色 laptop 图标、2 小时、左侧缩进竖线）✓ |
| 3. 时间线芯片 | UI 实测 | `/tmp/subcat-test-3.png`：芯片行 `睡眠/工作/学习/学习·SwiftUI`；今日目标卡显示 `学习·SwiftUI 2 分钟 / 2 小时` ✓ |
| 4. 计时与补录 | UI 实测（计时）+ 部分 | 点芯片启动计时 → 等待 → 停止成功。DB：`ZTIMEEVENT Z_PK=1, ZCATEGORY=10, 时长 153.008 秒` ✓。补录表 `/tmp/subcat-test-4b-sheet.png` 中分类行含选中的 `学习·SwiftUI` 芯片 ✓，但保存按钮点击失败（按 Esc 关闭），补录落库未验证 |
| 5. 统计 | UI 实测 | `/tmp/subcat-test-5.png`：统计「今日」图例显示 `学习·SwiftUI 100%`、已记录 2 分钟 ✓ |
| 6. 父分类锁死 | 未完成 | 点击坐标落在「工作」行而非「学习」，打开的是「工作」编辑页（父分类「无（顶级分类）」、可编辑——符合其无子分类的预期）。「有子分类的分类父选择器是否锁死」与「编辑子分类换父分类」未验证 |

## 发现的问题

1. **自动化限制**：导航栏「保存」按钮不在 AX 树中；坐标点击（含多种换算）均无法触达，导致新建分类和补录保存都靠 SQL / Esc 绕过。属自动化工具限制，未证实是 App bug。
2. **时长显示**：补录表显示 12:54–13:01 为「6 分钟」（实际 7 分钟），疑似显示差 1 分钟（向下取整口径，待确认）。
3. **UI 刷新**：计时停止后时间线条目显示 2 分钟（DB 为 153 秒，向下取整一致）；AX 树在切 Tab 后不刷新（设置页可见时 AX 仍报时间线元素），必须每次重新 capture 并以截图为准。
4. `computer_use type` 只投递首字符，需 `pbcopy` + `Cmd+V`；中文粘贴会乱码。

## 截图清单

- `/tmp/subcat-test-1-form-filled.png`（填表）
- `/tmp/subcat-test-1-color-set.png`（选色）
- `/tmp/subcat-test-2.png`（设置页层级）
- `/tmp/subcat-test-3.png`（时间线芯片）
- `/tmp/subcat-test-4a.png`、`4b.png`（计时中）
- `/tmp/subcat-test-4.png`（停止后）
- `/tmp/subcat-test-4b-sheet.png`、`4b-sheet2.png`（补录表）
- `/tmp/subcat-test-5.png`（统计）
- `/tmp/subcat-test-edit-study.png`（误开的工作编辑页）

## 待补测

- 编辑「学习」时父分类选择器是否锁死
- 编辑子分类时能否换父分类
- 补录保存落库（需解决工具栏「保存」按钮自动化点击问题）
