# 时迹 iPhone 端回归报告（导入全流程 + compact 回归）

- **日期**：2026-11-30
- **设备**：iPhone 17 Pro 模拟器（338E8B41-4BDC-413F-AD40-1103763BDC6E，iOS 26.3）
- **被测构建**：含 UIFileSharingEnabled + LSSupportsOpeningDocumentsInPlace 修复（project.yml）
- **测试方式**：computer_use（AX 树点击 + 窗口坐标点击）+ simctl 截图 + sqlite3 落库校验

---

## A. Compact 全页回归结论

**结论：通过。** 五 Tab（时间线/计划/统计/待办/设置）+ 统计月/周/日/年切换 + 日页时间轴均正常渲染，数据完整（9 分类 / 10 事件 / 4 计划 / 2 日志 / 2 批注），无崩溃、无白屏。

| 截图 | 内容 |
|---|---|
| /tmp/i-00-launch.png | 启动页 |
| /tmp/i-01-timeline.png / i-01b.png | 时间线（今日记录、今日目标、24h 时间轴） |
| /tmp/i-02-plan.png / i-02b / i-02c / i-02d | 计划 Tab 及开关/返回 |
| /tmp/i-03-stats.png / i-03-week.png | 统计概览 / 周视图 |
| /tmp/i-04-day.png / i-04-todo.png / i-04b-today.png | 日视图 / 待办 Tab |
| /tmp/i-05-stats.png / i-05-year.png | 统计 / 年视图 |
| /tmp/i-06-todo.png | 待办空态 |
| /tmp/i-07-settings.png / i-07b / i-07c / i-08-datamgmt.png | 设置 / 数据管理页 |
| /tmp/i-09-share.png | 导出分享/结果提示 |

关键页已在导入后复拍（数据同源，结论一致）：

- /tmp/imp-07-timeline.png — 时间线：当前进行中记录「其他 1h17m」、今日目标 4 项进度、0-24 点色块、记录卡片列表（07:00 餐饮、08:00 工作…），正常。
- /tmp/imp-08-stats.png — 统计：今日已记录 5h24m（覆盖率 43%），分类占比 工作 49% / 餐饮 31% / 其他 24% / 学习 14%，未记录 7h14m，分时分布图，正常。

无崩溃佐证：导入+导出全程 App 进程存活（pid 20498，`launchctl list` 确认 UIKitApplication:com.leo.shiji），DiagnosticReports 无 shiji 崩溃日志。

## B. 导出 / 导入全流程结果

### B1. 导入全流程（本次实测，逐步截图）

| 步骤 | 结果 | 截图 |
|---|---|---|
| 1. launch → 设置（lastTab=4 生效） | ✅ 直达设置页 | /tmp/imp-00-launch.png |
| 2. 设置 → 滚动 → 数据管理 | ✅ 页面显示 10 条 / 4 项 / 9 类 | /tmp/imp-01-datamgmt.png |
| 3. 数据管理 → 导入备份 | ✅ fileImporter 唤起，且系统记住了上次位置，**直接开在「时迹」文件夹**（3 个备份可见） | /tmp/imp-02-importer-open.png |
| 4. 返回上一级验证目录层级 | ✅ **「我的 iPhone」下出现「时迹」文件夹（3 项）** —— UIFileSharingEnabled 修复的关键验证点通过。修复前此处为空。 | /tmp/imp-03-back-parent.png |
| 5. 进入「时迹」→ 3 份备份列出 | ✅ 时迹备份-1146 / 1148 / 1212 | /tmp/imp-04-folder-files.png |
| 6. 点选 时迹备份-20261130-1212.json | ✅ 选择器关闭，App 弹确认框「用备份覆盖当前数据？」（分类 9 · 记录 10 · 计划 4 · 待办 0 · 日志 2 · 批注 2） | /tmp/imp-05-select-file.png |
| 7. 点「覆盖导入」 | ✅ 导入完成，页面新增状态行「已导入：分类 9 · 记录 10 · 计划 4 · 待办 0 · 日志 2 · 批注 2」（导入前无此行，见前后对比 /tmp/cmp-before.png vs /tmp/cmp-after.png） | /tmp/imp-06-imported.png |
| 8. 导入后 UI 验证 | ✅ 时间线 / 统计正常渲染有数据（imp-07 / imp-08） | — |

### B2. 条数比对（sqlite3 直查沙盒库）

计划表实际名称为 **ZPLANITEM**（任务描述中的 ZPLAN 不存在）；另含 ZTODOITEM/ZDAILYNOTE/ZPERIODNOTE。

| 表 | 导入前 | 导入后 | 导出的 JSON |
|---|---|---|---|
| ZTIMECATEGORY | 9 | 9 | 9 |
| ZTIMEEVENT | 10 | 10 | 10 |
| ZPLANITEM | 4 | 4 | 4 |
| ZTODOITEM | 0 | 0 | 0 |
| ZDAILYNOTE | 2 | 2 | 2 |
| ZPERIODNOTE | 2 | 2 | 2 |

条数不变是**预期行为**：三份备份内容同源（仅 exportedAt 不同），覆盖式导入同一份逻辑数据后条数必然一致。导入确实执行的三重证据：

1. sqlite WAL 文件 mtime = 12:36:15（导入操作发生时刻；LT.sqlite 主文件 mtime 仍为 12:19）。
2. UI 出现「已导入：…」状态行（导入前截图无此行）。
3. ZTIMECATEGORY 的 ZID（UUID BLOB）与所选备份 JSON 中的 9 个 category id 完全一一对应。

### B3. 导入后复测导出

- 点「导出备份」→ **成功**：Documents/ 时迹/ 新增 `时迹备份-20261130-1240.json`（6000 字节），JSON 校验 categories 9 / events 10 / plans 4 / todos 0 / dailyNotes 2 / periodNotes 2，exportedAt=2026-11-30T04:40:44Z。
- 页面内联提示「已导出 时迹备份-20261130-1240.json (10 条记录 · 4 项计划）」。截图 /tmp/imp-09-share.png、/tmp/imp-10-export-success.png。
- 注意：**本次导出未弹出系统分享面板**（share sheet），而是直接落盘 + 内联成功提示。与早前人工验证记录的「分享面板正常」行为不同——可能是构建行为变化或触发路径不同，如实记录，建议确认导出交互的预期设计。

### B4. 自动化手段与限制（如实记录）

- **App 内 UI**：AX 树点击（computer_use capture(mode="ax") → click element=N）全部有效：数据管理、导入备份、覆盖导入、导出备份、确认弹窗按钮。
- **系统 fileImporter**：确实不在 AX 树（capture 只剩 Simulator 窗口壳元素），本次全部用**窗口坐标点击（684×1456 像素空间）一次成功**，未复现「点了没反应」问题：
  - 返回按钮 ≈ (115, 290)；「时迹」文件夹 ≈ (150, 500)；文件缩略图（第 3 列 12:12）≈ (510, 495)；底部 Tab：时间线 (100, 1350)、统计 (350, 1350)、设置 (565, 1350)。
  - 坐标先用 PIL 裁剪 + 红色网格标注，再让视觉模型读出原图坐标，命中率高。
- 无需 foreground 模式或重试换坐标——本次 fileImporter 内 5 次坐标点击全部一次生效（与早前分享面板保存按钮点 3 次无效的经验不同，本次未涉及分享面板保存）。

## C. 问题清单

| # | 级别 | 问题 | 建议 |
|---|---|---|---|
| 1 | 提示 | 本次构建点「导出备份」未弹分享面板，直接写 Documents + 内联提示（早前人工验证有分享面板）。行为不一致需确认是否有意变更 | 确认导出交互设计预期；若应保留 share sheet，检查导出按钮代码路径 |
| 2 | 低 | fileImporter 打开直接停在「时迹」文件夹（记忆上次位置），首次使用用户则会落在「最近项目」（空）——空态引导不足属系统行为 | 可考虑 fileImporter 指定 initialDirectory（iOS 26 UIDocumentPicker 支持有限），或在 App 内文案引导（现有文案已提「我的 iPhone/时迹」，可接受） |
| 3 | 记录 | 任务描述中的表名 ZPLAN 实为 ZPLANITEM；ZPLAN 查询会报 no such table | 文档/后续验证脚本统一表名 |
| 4 | 低 | 数据管理页「已导入/已导出」状态行无自动消失机制（常驻到下一次操作），信息陈旧时可能误导 | 可加超时或仅在刚操作后显示（现实现为常驻状态行，影响小） |

**总体结论：导入备份全流程通过；UIFileSharingEnabled 修复验证通过（我的 iPhone → 时迹 文件夹可见可选）；覆盖式导入数据一致；导入后导出仍正常；无崩溃。**
