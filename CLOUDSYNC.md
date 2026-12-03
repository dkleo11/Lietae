# iCloud 数据同步（文件中转方案）

> 免费开发者账号没有 iCloud entitlement —— `NSPersistentCloudKitContainer` / iCloud 文档容器在
> 签名阶段直接失败。本方案用「文件 App 中转」绕开 entitlement：用户授权一个 iCloud Drive 文件夹，
> App 在里面维护一份全量 JSON 快照，iCloud Drive 负责文件分发，App 负责合并。

## 一、架构

```
┌──────────────┐  ①保存后1s防抖写  ┌─────────────────────────────┐
│ iPhone Lietae ├──────────────────►│ iCloud Drive/Lietae数据同步/ │
│ Core Data     │                   │ lietae-sync.json 全量快照    │
│ (六张表)      │◄──────────────────┤ (结构同 BackupDocument)      │
└──────────────┘ ②拉取(启动/回前台/ └─────────────────────────────┘
                   30s/NSFilePresenter/手动)          │ iCloud Drive 自行分发
                                                  ▼
                                          ┌──────────────┐
                                          │ iPad Lietae   │
                                          │ ③三方合并入库  │
                                          └──────────────┘
```

代码：`LT/CloudSync.swift`（`CloudSync` 服务 + `CloudSyncFilePresenter` + `CloudSyncScreen` 设置页 +
`CloudSyncLifecycle` 生命周期接线），配合：

- `Persistence.swift`：六张表各加可选属性 `updatedAt`（date），实体类 `willSave()` 打戳
  （primitive 读写防死循环；时钟回拨时取 `max(now, old+ε)` 保单调，时间戳永不倒退、LWW 链不被毒化）；
  **轻量迁移自动补列**，已实测旧库 10369 条记录完好；
- `DataTransfer.swift`：六个 `BackupXxx` 结构加可选 `updatedAt`（旧备份解码为 nil）；
  新增 `encodeSyncDocument`（sortedKeys + iso8601，紧凑 + 键序稳定，哈希可比）；
  导入期间 bypass 打戳标志用 `defer` 清理（失败路径也不泄漏，否则导入失败后本机编辑恒不打戳）。

## 二、关键机制

### 触发与调度（全部统一进 `runSyncNow`，先拉后推）

| 触发 | 入口 | 说明 |
| --- | --- | --- |
| App 启动 | `CloudSyncLifecycle.onAppear` → `start()` | 「每次打开 App 自动更新数据」 |
| 回前台 | `noteScenePhase(.active)` | 重注 presenter + 拉取一次 |
| 每 30 秒 | Timer 轮询（`.default` mode，滚动中不触发） | 与 NSFilePresenter 互为补充 |
| 文件变更 | `NSFilePresenter.presentedItemDidChange`（0.5s 防抖） | 另一台设备的修改经 iCloud Drive 落地 |
| 本机保存 | `NSManagedObjectContextDidSave` 监听 → 1s 防抖 | 「修改后立刻同步」：连点合并成一次写 |
| 进后台 | `noteScenePhase(.background)` | 注销 presenter + `beginBackgroundTask` 争取写完（宽限约 30 秒） |
| 瞬时 inactive | 不触发 | 下拉通知中心/控制中心不跑全量周期 |
| 手动 | 设置页「立即同步」 | |

`runSyncNow` 串行防重入；运行中再触发设 `needsAnotherCycle`，结束后补一轮。
推送统一走「先拉后推」，杜绝「只推不拉」用本机旧状态覆盖另一台设备的新数据。

### 内容哈希（跳过无变化写入）

`exportedAt` 归零 + **六个数组按 id 排序**（跨设备行序不同不再造成哈希差异）+ sortedKeys/iso8601
编码 + SHA256，在 io 队列计算。三个用途：云端没变→跳过合并；本机没变→跳过写文件（不造成
iCloud 每次轮询都重传）；本机 == 云端（纯拉取场景）→ 只认基线不回写。
**哈希持久化**（`cloudSync.lastContentHash`）：冷启动不无条件全量合并（否则未推送的本地删除会被
确定性复活）；缺失时从基线快照自愈回填。

### 三方合并（后台 context 上执行）

基准 = 上次同步成功时的快照（App Support/CloudSyncBase.json，重启不丢）。合并跑在
`newBackgroundContext`（`automaticallyMergesChangesFromParent` 回灌 viewContext），六表全表
fetch+赋值+save 不占主线程；一次 save 落库、失败整体 rollback。逐表按 id 对齐：

| 情形 | 动作 |
| --- | --- |
| 云端有、本机无、无墓碑 | 插入（保留远端 updatedAt） |
| 云端有、本机无、有墓碑且删除时刻 ≥ 行 updatedAt | **删除胜出**，跳过插入（墓碑见下） |
| 两端都有 | updatedAt 新者胜；**并列（同秒）按 id 字典序打破平局**（设备无关，两端收敛同一胜者） |
| 基准有、云端无 | 远端删除：本机 updatedAt ≤ 基准（未动过）→ 删本机；动过 → 保留（下轮推上去） |
| 基准无、云端无、本机有 | 本机新建，保留 |

合并期间 bg context 的 `userInfo` 放 bypass 标志，`willSave` 跳过打戳 —— 否则本机时间恒新，
远端修改永远判负。远端时间戳超出本机 10 分钟 → 结果文案告警「检测到远端时钟偏差」。

### 删除墓碑（删除可靠传播的关键）

「云端有、本机无」两个来源必须区分：**别处新建（要插入）** vs **本机删的（不能复活）**。

- 捕获：观察 viewContext 的 `ObjectsDidChange`，`NSDeletedObjectsKey` 里**同步**取 id（异步 hop
  后对象可能已被 reset 失效），记 `[id: 删除时刻]`，持久化 App Support/CloudSyncTombstones.json；
- 裁决：合并插入分支查墓碑 —— 删除时刻 ≥ 行 updatedAt → 删除胜（不插入，下轮推送把删除传出去）；
  行 updatedAt 更新（删除后远端又改过）→ 编辑胜，照常插入；
- 过期：推送成功 ≠ iCloud 已上传 ≠ 对端已拉取，故不在推送后清墓碑，按 **48 小时滚动过期**；
- 清空类操作（数据管理「清空所有时间记录/计划」）已从 `NSBatchDeleteRequest`（绕过 context、
  不触发墓碑与推送调度）改为 fetch+`context.delete` 循环 + save，删除同样可传播。

### 多副本与冲突副本

拉取时扫描 `lietae-sync*.json` 全部候选：**可读的全部参与合并**（同一个 base、同一 bg context
依次 apply，不丢任何一份的独有增量），排序按 (exportedAt, 文件名) 字典序保证两端一致；
推送成功后把非主文件改名为 `resolved-<时间戳>-<原名>.json`（前缀不匹配候选规则，不再刷屏）。

### 文件 IO

全部走串行 `cloudsync.io` 队列 + `NSFileCoordinator`：读（协调读，file provider 写一半会等待）；写（`.forReplacing` + `Data.write(.atomic)` 原子换名，读端永远看不到半个文件，写完即触发上传）。

写入细节（API 核查后定稿）：写协调器带 `filePresenter:`（自己的写不通知自己的 presenter，
防「写→通知→拉取」回环）；**闭包内 throw 不外传**，写错误用闭包外变量捕获后显式抛出
（否则写失败被吞、同步「看起来成功」）；coordinator 每次操作新建、不复用。

**读不出来 ≠ 云端为空**：候选文件存在但读 / 解码失败（未下载完、损坏）→ 本轮直接跳过、
不推不合并 —— 否则本机全量一推会把云端覆盖掉。**未下载的 ubiquitous 文件先
`startDownloadingUbiquitousItem` 并跳过本轮**（不阻塞 io 队列数分钟）。持续读不出来会在设置页
报错，引导用户去文件 App 检查。

### 生命周期与授权边界

- **presenter 退后台注销、回前台重注**：App 带着活跃 presenter 进后台，其他进程（fileproviderd）
  对同一文件做协调读写可能死锁（Apple 文档警告），退后台先注销再落盘 flush；
- **书签隐式安全域「最晚到重启前有效」**：设备重启后 `startAccessingSecurityScopedResource()`
  可能返回 false —— 当正常分支处理：报错「授权已失效，请重新选择」并停用，绝不静默继续；
  stale 书签解析成功则顺手换新；iOS 上 `.withSecurityScope` 不可用（已验证），resolve 用 `options: []`；
- App 挂起 / 未运行期间落地的远端变更 presenter 收不到 —— 由启动拉取、回前台拉取、30 秒轮询兜底。

### 去重（自然键实体，防「两台设备各建一份」）

- `TimeCategory` 按 name：新设备首启播种 9 个分类后开同步会拉进另一台设备的同名分类（id 不同）
  → 按 name 去重，保留 (updatedAt, id) 最新，事件 / 子分类改挂保留者；
- `DailyNote` 按 date 原值（**不用读方时区 startOfDay**：跨时区设备会把笔记归错天、串天合并）；
  `PeriodNote` 按（anchorDate 原值 + scope），nil 锚点用 0 哨兵（不用 `?? Date()` 非确定键）；
- 回填收紧：空字段仅在「loser 非空 且 base 快照中该 keeper 同字段也为空/无记录」（= 从未写过）
  才回填 —— 否则用户主动清空字段会被另一台设备的离线旧值静默撤销；
- `TimeEvent` / `PlanItem` / `TodoItem` 无自然键，纯 id 对齐（用户自建条目，双份=两台真的各建了一条）。

### 停用语义

停用只关运行时（presenter / 轮询 / 防抖），书签与云端文件保留 —— 「停用 ≠ 删除」，随时可再开。
停用期间的删除仍会记墓碑（观察器常驻），重新启用后照常传播。

## 三、边界与已知取舍

- **时钟偏差**：LWW 依赖各设备时钟大致同步（同一 Apple ID 的设备通常 NTP 一致）；同秒并列由
  id tie-break 收敛（不会无限互推，但「谁的编辑内容」由 id 决定）；偏差超 10 分钟结果文案告警；
  本机时钟回拨时打戳保单调（max(now, old+ε)），不冻结、不倒退；
- **墓碑 48 小时过期**：长时间停用（>48h）后重新启用，停用期间更早的本地删除理论上可能被旧云端
  复活一次（墓碑已过期），下轮推送会再删掉；
- **EventKit 交互**：云合并删除的对象不会同步删系统日历/提醒事项条目（EventKit autoSync 默认关）；
- **文件被删**：数据保存文件夹被误删 → 下次写入自动重建并从本机全量推上去（自愈）；
  书签失效 → 设置页报错，重选即可（云端文件还在，数据不丢）；
- **backwards compat / version 约定**：`backupVersion` 目前恒 1，同步文件与备份同构。**只允许新增
  可选字段**（旧 App 解码忽略、新 App 解码得 nil）；任何非可选/语义变更必须升 version 并在容错
  解码里迁移；新 App 导入旧文件缺 `updatedAt` → 按导入时刻算（覆盖导入 = 本机为最新）；
- **导出含未保存改动？** 否 —— 导出在后台 context 上，只含已保存状态；viewContext 未保存的
  UI 编辑由它的 save 触发下一轮推送（最多延迟一个周期）。

## 四、待真机验证清单（模拟器未登录 iCloud，无法联调）

1. 两台真机同 Apple ID：A 选 iCloud Drive 主目录启用 → B 启用选同一位置 → 双向合并正确；
2. A 加记录 → ~1s 落盘 → iCloud 传播 → B 的 NSFilePresenter / 30s 轮询拉到并入库；
3. B 改同一条 → 回 A 拉取 → A 显示新值（LWW 远端胜）；
4. **A 删一条 → B 拉取后本地同条删除**（墓碑链路）；A 删后立刻让 B 推送任意改动 → A 拉取
   **不得复活**（原高危场景）；
5. 数据管理「清空所有时间记录」→ 另一台设备拉取后同样清空（不再被云端复活）；
6. 断网（飞行模式）操作 → 恢复后自动收敛；两台各自离线改同一条 → 后同步者按 LWW 收敛；
7. 弱网 / 蜂窝：未下载文件先触发下载并显示等待提示，不卡死；
8. 换文件夹 / 停用再启用 / 重装 App 后同步恢复整库；冷启动后设置页显示上次结果（哈希已持久化，
   冷启动不再无条件全量合并）；
9. iCloud 冲突副本：两台离线各写 → 恢复后自动合并归档为 `resolved-*.json`。

## 五、调试入口

- 状态：设置 → 数据 → iCloud数据同步（上次同步时间 / 结果文案持久化在 UserDefaults，
  plist 键 `cloudSync.*`）；
- 日志：`LT 云同步[reason] 完成/失败`（Console.app 过滤 `LT 云同步`）；
- 同步文件：文件 App → iCloud Drive → 选的文件夹 → Lietae数据同步 → lietae-sync.json（可手动
  下载检查内容，也可当备份导入）；
- 墓碑：App Support/CloudSyncTombstones.json；基线：App Support/CloudSyncBase.json。