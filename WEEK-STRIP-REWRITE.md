# 时间线周条交互重写（分页替代三层并排）

日期：2026-12-01　工程：`/Users/leo/Desktop/lt`　验收机：iPad Pro 13-inch（M5）`1BD6E2C1…`，iOS 26.3

## 起因

用户反馈「时间线滑动日期的效果仍然很诡异」。代码审查定位到旧实现（三层并排 + 手算 offset + DragGesture）的三个硬伤：

1. **露白**：只渲染「上/当/下」三周，拖动超过一周宽度后视口右侧没有内容可滑入，出现空白。
2. **闪跳**：松手时 `weekDragX = 0` 与 `shiftWeek()` 在同一个 `withAnimation` 里执行——offset 从当前值插值回 0 的同时三层内容整体换成新周，视觉上是「跳一下 + 抖一下」。
3. **一甩翻很远**：速度阈值 `±1800` 翻 2 周、`±3200` 翻 3 周，手机上一次普通快滑（1000–3000 pt/s）很容易越过 1800，用户只想翻一周却跑了三周。

附带问题：`translation < -60 || velocity < -500` 是「或」判定，拖过去又拖回来松手（位移已回正、速度仍朝原方向）也会翻周，违背直觉。

## 改法

`WeekStrip` 改为 **一周一页的水平分页滚动**（iOS 17 原生 API，全部系统实现）：

```swift
ScrollView(.horizontal) {
    LazyHStack(spacing: 0) {
        ForEach(earliestIndex...0, id: \.self) { index in      // 页 id = 相对本周的周偏移
            weekRow(LTData.addDays(currentWeekStart, 7 * index))
                .containerRelativeFrame(.horizontal)
                .id(index)
        }
    }
    .scrollTargetLayout()
}
.scrollTargetBehavior(.paging)
.scrollIndicators(.hidden)
.scrollPosition(id: $scrollIndex, anchor: .center)
```

- 跟手、松手吸附、惯性、边界回弹都由系统滚动负责，不再手算 offset，天然不会露白、不会闪跳、不会一甩翻多周（一次手势最多一页）。
- 手指滚到某页 → `onChangeWeek(index)` 通知上层换周（保持选中日期的星期偏移）；上层改周（箭头 / 回本周 / 点日格）→ `onChange(of: currentIndex)` 把 `scrollIndex` 动画跟过去。两个回调互相 `guard` 一次，不会回环。
- 未来周仍是硬边界：列表只到索引 0（本周），`onChangeWeek` 与 `onPickDay` 各拦一道。
- 可回看范围扩到 2 年（`earliestIndex = -104`），`LazyHStack` 惰性渲染，不占性能。
- 删掉 `weekDragX` 状态与旧的 `onDrag / onRelease` 接口。

## 验证（AX + 截图）

| 操作 | 结果 |
| --- | --- |
| 冷启动 | 周标题「11月30日 – 12月6日 / 本周」，7 格 30/1/2/3/4/5/6 等宽，今天（周二 1）蓝框选中，无露白/错位/重复 ✅ |
| 点「上一周」 | 标题 → 11月23日 – 11月29日，7 格 23…29，**选中仍是周二 24**（星期偏移保持），「回本周」按钮出现 ✅ |
| 点「回本周」 | 回到 11月30日 – 12月6日，选中今天（周二 1），「回本周」按钮消失 ✅ |
| 构建 | `xcodebuild` BUILD SUCCEEDED，项目内 warning 0 ✅ |

限制：cua-driver 的合成拖拽不进 iOS 触摸事件，手指滑动本身无法脚本化复现（旧实现也如此）。分页行为由系统滚动保证，已用箭头按钮 + 回本周覆盖等价路径；手指滑动请在模拟器/真机上手测。

## 后续：放开未来周

用户要求「时间线要可以滑动到下一周和之后的日期」。原来的「未来周硬边界」删掉，改为**前后各 2 年都能浏览**（`earliestIndex = -104`、`latestIndex = 104`）：

- `WeekStrip` 的 `ForEach` 范围从 `earliestIndex...0` 扩到 `earliestIndex...latestIndex`，`currentIndex` clamp 相应放宽。
- `onChangeWeek` / `onPickDay` / `shiftWeek` 里三处 `target <= currentWeekStart` 的拦截全部去掉；`canGoNextWeek` 恒为 true（「下一周」箭头不再置灰）。
- 「本周」角标只在真正本周显示；离开本周后「回本周」按钮出现，点一下回到本周今天——未来周与历史周走同一条路径。
- 未来日的空态文案改成「未来的一天：点右上角 + 补录，或在「计划」页排安排」（未来日没有「开始」按钮，原提示会指向不存在的控件）；历史日改成「点右上角 + 补录这一天的记录」。
- 未来日仍然**不显示「开始」按钮**（不能给未来计时），当天截止的待办照常显示——方便提前看「这天有什么待办」。

实测（AX + 截图）：本周 → 下一周（12月7–13，选中周二 8）→ 再下一周（12月14–20，选中周二 15）连续可翻，箭头恒亮，「回本周」可回，未来日空态文案正确。

