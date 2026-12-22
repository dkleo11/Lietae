#!/usr/bin/env python3
"""独立回归：日页时间轴计划块「停住不动到阈值即高亮，然后同次长按可拖」。

不启动模拟器/真机（设备交互另验）。两层检查：
1. 行为：从 LT/PlanDayView.swift 抽取纯逻辑段（PlanBlockDragSession / Policy /
   PlanBlockGestureTracker），编译成 macOS 命令行程序，逐条断言：
   - 手指原地不动到阈值（0.4s）即进入 armed（驱动高亮），不依赖任何位移事件；
   - 未到阈值不高亮；位移超过 10pt 即失败（普通纵滑交给 List）；
   - armed 后同一次触摸可拖（整块移动 / 底边拉伸），松手吸附；
   - 长按后原地松手、系统取消均复位高亮与预览且不编辑/不写库；
   - 短按（<0.4s、抖动 ≤6pt）仍触发编辑。
2. 接线：PlanBlockCard 的 overlay 指向 UIKit 手势层，阈值到达的 onBegan 直接
   写入 armed 会话；不再使用 sequenced LongPress→Drag 的 updating（已知在
   手指不动时不回调）；窗口坐标位移不受块自身跟着移动影响；手势层允许外层
   滚动 pan 共存、达标后才锁住滚动。

用法：python3 dev/plan-block-drag-test.py
"""
from __future__ import annotations

import pathlib
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCE = ROOT / "LT" / "PlanDayView.swift"


def fail(message: str) -> None:
    print(f"[FAIL] {message}")
    sys.exit(1)


def extract(text: str, start_marker: str, end_marker: str, label: str) -> str:
    start = text.find(start_marker)
    if start < 0:
        fail(f"未找到{label}起点：{start_marker!r}")
    end = text.find(end_marker, start + len(start_marker))
    if end < 0:
        fail(f"未找到{label}终点：{end_marker!r}")
    return text[start:end]


def main() -> None:
    text = SOURCE.read_text(encoding="utf-8")

    card = extract(text, "private struct PlanBlockCard", "// MARK: - 提醒事项块", "PlanBlockCard")
    recognizer = extract(
        text,
        "private final class PlanBlockPressDragRecognizer",
        "private struct PlanBlockGestureOverlay",
        "PlanBlockPressDragRecognizer",
    )
    overlay = extract(
        text,
        "private struct PlanBlockGestureOverlay",
        "// MARK: - 计划编辑策略 / 删除",
        "PlanBlockGestureOverlay",
    )

    # --- 1. 真实入口接线（只做装配检查，行为由下面纯逻辑编译执行验证） ---
    if "PlanBlockGestureOverlay(" not in card or ".overlay" not in card:
        fail("PlanBlockCard 未通过 overlay 挂载 UIKit 手势层")
    for needle in [
        "hitHeight",
        "PlanBlockDragPolicy.hitHeight(",
        "PlanBlockDragPolicy.clampedSchedule(",
        "minDurationMinutes",
    ]:
        if needle not in card:
            fail(f"PlanBlockCard 缺少 1 分钟块命中/落库接线：{needle}")
    for hook in [
        "onBegan: handleGestureBegan",
        "onChanged: handleGestureChanged",
        "onEnded: handleGestureEnded",
        "onReset: handleGestureReset",
        "onTap: onEdit",
    ]:
        if hook not in card:
            fail(f"PlanBlockCard 手势回调接线缺失：{hook}")
    if "highPriorityGesture" in card or "blockDragGesture" in card:
        fail("PlanBlockCard 仍在用旧的 SwiftUI 手势入口，需移除")
    if "@GestureState private var dragSession" in card:
        fail("dragSession 仍是 @GestureState：UIKit/定时器回调无法写入 armed 高亮")
    if "blockBackground" not in card or "dragSession.isArmed" not in card:
        fail("块高亮未绑定 dragSession.isArmed")
    if "handleGestureBegan" in card:
        began_body = extract(
            card,
            "private func handleGestureBegan",
            "private func handleGestureChanged",
            "handleGestureBegan",
        )
        if (
            "longPressSucceeded: true" not in began_body
            or "dragStartY: nil" not in began_body
            or "translation: nil" not in began_body
        ):
            fail("handleGestureBegan 未在无位移状态直接建立 armed 会话（首帧高亮）")
    else:
        fail("PlanBlockCard 缺少 handleGestureBegan")

    # UIKit recognizer：只做生命周期/坐标接线检查；阶段决策在纯 tracker 测试中覆盖
    for needle in [
        "tracker.armIfReady(elapsed:",
        "scheduleArm(after: PlanBlockDragPolicy.longPressDuration)",
        "DispatchQueue.main.asyncAfter",
        "state = .began",
        "onBegan?(tracker.startLocalY)",
        "state = .ended",
        "onEnded?(startY, translation)",
        "state = .cancelled",
        "onReset?()",
        "touch.location(in: nil)",
        "tracker.moved(windowPoint:",
        "tracker.ended(windowPoint:",
        "tracker.cancelled()",
        "canBegin?()",
        "trackedTouch: UITouch?",
        "guard !isTrackingTouch else { return }",
    ]:
        if needle not in recognizer:
            fail(f"UIKit 长按识别器缺少关键接线：{needle}")

    for needle in [
        "shouldRecognizeSimultaneouslyWith",
        "otherGestureRecognizer is UIPanGestureRecognizer",
        "scroll.isScrollEnabled = false",
        "lockedScrollView?.isScrollEnabled = true",
        "unlockScroll()",
        "isDragging || scroll.isDecelerating",
    ]:
        if needle not in overlay:
            fail(f"UIKit 手势层缺少滚动共存/锁定接线：{needle}")

    # 待办提醒块接入的是单点拖动策略：不得混用有时段块的 PlanBlockDragPolicy（5 分钟/拉伸）
    todo = extract(text, "private struct TodoBlockCard", "// MARK: - 时间轴计划块手势", "TodoBlockCard")
    for forbidden in ["PlanBlockDragPolicy", "onLongPressGesture"]:
        if forbidden in todo:
            fail(f"单点提醒块不应接入有时段块的计划块拖动策略：{forbidden}")
    if ".frame(width: blockWidth, height: 26" not in todo or "onTap: onEdit" not in todo:
        fail("待办块固定 26pt 高与轻点编辑行为被改动")
    if "var endMinute: Int { min(1440, minute + 30) }" not in text:
        fail("待办 30 分钟分道占位口径被改动")
    record = extract(text, "private func recordBlocks", "private func recordEmptyState", "recordBlocks")
    if ".allowsHitTesting(false)" not in record:
        fail("实况记录块不再只读（allowHitTesting 被改动）")
    editor = extract(text, "struct PlanBlockEditor: View", "// MARK: - 未排时段排序面板", "PlanBlockEditor")
    for needle in ["max(5, endMinuteValue - startMinuteValue)", "start = min(start, 1435)"]:
        if needle not in editor:
            fail(f"普通计划编辑器时段下限被误改：{needle}")

    # --- 1b. 单点计划（黄色时刻块）直接拖动 + 左侧预览时间 ---
    board = extract(text, "struct DayTimelineBoard", "// MARK: - 单个计划块", "DayTimelineBoard")
    for needle in [
        "@State private var singlePointPreviewMinute: Int?",
        "singlePointPreviewMinute = minute",
        "Fmt.minuteLabel(minute)",
        "singlePointTimeHint(m)",
    ]:
        if needle not in board:
            fail(f"左侧时间轴缺少单点拖动预览时间接线：{needle}")
    if "onPreviewMinute:" not in board:
        fail("DayTimelineBoard 未把预览回调传给单点计划块")
    for hook in [
        "PlanBlockGestureOverlay(",
        "onBegan: handleGestureBegan",
        "onChanged: handleGestureChanged",
        "onEnded: handleGestureEnded",
        "onReset: handleGestureReset",
        "onTap: onEdit",
    ]:
        if hook not in todo:
            fail(f"单点计划块缺少拖动/轻点接线：{hook}")
    for needle in [
        "SinglePointDragPolicy.dragSession(",
        "SinglePointDragPolicy.snapMinutes",
        "session.previewMinute",
        "todo.dueDate =",
        "LTData.save(context)",
        "onPreviewMinute?(nil)",
    ]:
        if needle not in todo:
            fail(f"单点计划块缺少 15 分钟吸附/落库/预览复位接线：{needle}")
    if "PlanBlockDragPolicy.mode" in todo or "durationMinutes" in todo:
        fail("单点计划块不应走有时段块的 move/resize 策略（只有时刻可移动）")

    # --- 2. 抽取纯逻辑段并用独立 Swift 程序验证行为 ---
    policy = extract(
        text,
        "private struct PlanBlockDragSession",
        "private struct PlanBlockCard",
        "长按拖动策略段（PlanBlockDragSession/Policy/Tracker）",
    )

    swift_test = r'''
import Foundation
import CoreGraphics

__POLICY__

var failed = 0
func check(_ condition: Bool, _ name: String) {
    if condition {
        print("[PASS] \(name)")
    } else {
        print("[FAIL] \(name)")
        failed += 1
    }
}
func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.0001 }

private func sessionFor(
    _ tracker: PlanBlockGestureTracker,
    startY: CGFloat?,
    translation: CGSize?,
    startMinute: Int = 60,
    durationMinutes: Int = 30,
    baseEndMinute: Int = 90,
    hourHeight: CGFloat = 54,
    realHeight: CGFloat = 27
) -> PlanBlockDragSession {
    PlanBlockDragPolicy.dragSession(
        longPressSucceeded: tracker.isArmedOrDragging,
        dragStartLocationY: startY,
        translation: translation,
        startMinute: startMinute,
        durationMinutes: durationMinutes,
        baseEndMinute: baseEndMinute,
        hourHeight: hourHeight,
        realHeight: realHeight
    )
}

func runChecks() {
let h: CGFloat = 54
let realHeight: CGFloat = 30.0 / 60 * h   // 27pt
let base: CGFloat = PlanBlockDragPolicy.baseHeight(realHeight: realHeight, hourHeight: h)
check(near(base, 25.5), "baseHeight = max(1 分钟视觉高度, realHeight - 1.5)")

// ===== 新核心：原地不动达到阈值就高亮（不需要移动事件） =====
var hold = PlanBlockGestureTracker()
check(PlanBlockDragPolicy.longPressDuration == 0.4, "长按阈值 0.4s")
check(hold.began(localPoint: CGPoint(x: 12, y: 5), windowPoint: CGPoint(x: 100, y: 200)),
      "touch down 接受按下")
check(hold.phase == .holding, "按下后处于 holding，未高亮")
check(!hold.armIfReady(elapsed: 0.39), "未到 0.4s 阈值不 arm")
check(hold.phase == .holding, "阈值前保持 holding")
let beforeArm = sessionFor(hold, startY: nil, translation: nil)
check(!beforeArm.isArmed && beforeArm.mode == nil, "阈值前不高亮、不产生拖动")

check(hold.armIfReady(elapsed: 0.4), "手指原地不动到 0.4s 即 arm（无需 moved）")
check(hold.phase == .armed && hold.isArmedOrDragging, "armed 阶段立即可驱动高亮")
check(near(hold.translation.width, 0) && near(hold.translation.height, 0), "原地 arm 位移为零")
let armedForHighlight = sessionFor(hold, startY: nil, translation: nil)
check(armedForHighlight.isArmed && armedForHighlight.mode == nil
      && armedForHighlight.moveTranslation == 0 && armedForHighlight.resizeTranslation == 0,
      "阈值到达只出高亮、不改块位置（首帧可见高亮）")

// ===== armed 后同一次触摸继续拖 =====
var drag = hold
let moveResult = drag.moved(windowPoint: CGPoint(x: 100, y: 220))
check(moveResult == .dragging(startLocalY: 5, translation: CGSize(width: 0, height: 20)),
      "同一次触摸 arm 后移动 → dragging，窗口位移 20pt")
let moveDown = sessionFor(drag, startY: 5, translation: CGSize(width: 0, height: 20))
check(moveDown.isArmed && moveDown.mode == .move, "长按达标后块中部拖动 = 整块移动")
check(near(moveDown.moveTranslation, 20) && moveDown.moveMinutes == 20,
      "整块下移 20pt = 20 分钟预览（向下拖动）")
let endDrag = drag.ended(windowPoint: CGPoint(x: 100, y: 220), elapsed: 1.0)
check(endDrag == .commit(startLocalY: 5, translation: CGSize(width: 0, height: 20)),
      "松手返回提交会话（同次长按拖动有效）")
check(drag.phase == .idle, "提交后阶段复位")
let resetSession = sessionFor(drag, startY: 5, translation: CGSize(width: 0, height: 20))
check(!resetSession.isArmed && resetSession.mode == nil, "复位后高亮/预览清空")

// ===== 长按原地松手：复位、不编辑、不提交 =====
var armOnly = PlanBlockGestureTracker()
_ = armOnly.began(localPoint: CGPoint(x: 12, y: 5), windowPoint: CGPoint(x: 100, y: 200))
_ = armOnly.armIfReady(elapsed: 0.4)
let armRelease = armOnly.ended(windowPoint: CGPoint(x: 100, y: 200), elapsed: 0.8)
check(armRelease == .noop, "长按达标后原地松手 = noop（不当作轻点编辑）")
check(armOnly.phase == .idle, "原地松手后阶段复位")

// 定时器被主线程卡住、松手时已超过阈值但没 arm：也不能误触编辑
var slowTimer = PlanBlockGestureTracker()
_ = slowTimer.began(localPoint: CGPoint(x: 12, y: 5), windowPoint: CGPoint(x: 100, y: 200))
let slowEnd = slowTimer.ended(windowPoint: CGPoint(x: 100, y: 200), elapsed: 0.6)
check(slowEnd == .noop, "按住超过阈值但定时器迟到：松手不当作 tap")

// ===== 取消恢复 =====
var cancelDragging = PlanBlockGestureTracker()
_ = cancelDragging.began(localPoint: CGPoint(x: 12, y: 5), windowPoint: CGPoint(x: 100, y: 200))
_ = cancelDragging.armIfReady(elapsed: 0.4)
_ = cancelDragging.moved(windowPoint: CGPoint(x: 100, y: 230))
check(cancelDragging.cancelled(), "拖动中被系统取消：需要复位")
check(cancelDragging.phase == .idle && !cancelDragging.isArmedOrDragging, "取消后高亮/预览复位")
var cancelArmed = PlanBlockGestureTracker()
_ = cancelArmed.began(localPoint: CGPoint(x: 12, y: 5), windowPoint: CGPoint(x: 100, y: 200))
_ = cancelArmed.armIfReady(elapsed: 0.4)
check(cancelArmed.cancelled(), "仅 arm 未拖时取消也需要复位")
var cancelHolding = PlanBlockGestureTracker()
_ = cancelHolding.began(localPoint: CGPoint(x: 12, y: 5), windowPoint: CGPoint(x: 100, y: 200))
check(!cancelHolding.cancelled(), "尚未 arm 时取消无需清高亮")

// ===== 普通纵滑：阈值前移出 10pt 就失败，交还 List 滚动 =====
var scroll = PlanBlockGestureTracker()
_ = scroll.began(localPoint: CGPoint(x: 12, y: 5), windowPoint: CGPoint(x: 100, y: 200))
let scrollMove = scroll.moved(windowPoint: CGPoint(x: 100, y: 211))
check(scrollMove == .failed, "阈值前纵移 11pt（>10）立即失败")
check(scroll.phase == .failed, "失败后不再争抢滚动")
check(!scroll.armIfReady(elapsed: 0.5), "失败后时间到也不会误 arm 高亮")
let scrollSession = sessionFor(scroll, startY: 5, translation: CGSize(width: 0, height: 120))
check(!scrollSession.isArmed && scrollSession.mode == nil, "纵滑不产生任何块拖动")

var jitter = PlanBlockGestureTracker()
_ = jitter.began(localPoint: CGPoint(x: 12, y: 5), windowPoint: CGPoint(x: 100, y: 200))
check(jitter.moved(windowPoint: CGPoint(x: 100, y: 209)) == .none, "阈值前 9pt 抖动仍可继续长按")
check(jitter.armIfReady(elapsed: 0.4), "抖动在容差内，阈值到达仍 arm")

var diagonal = PlanBlockGestureTracker()
_ = diagonal.began(localPoint: CGPoint(x: 12, y: 5), windowPoint: CGPoint(x: 100, y: 200))
check(diagonal.moved(windowPoint: CGPoint(x: 108, y: 208)) == .failed,
      "阈值前斜向位移按欧氏距离 >10 失败")

// ===== 短按编辑仍可用 =====
var tap = PlanBlockGestureTracker()
_ = tap.began(localPoint: CGPoint(x: 12, y: 5), windowPoint: CGPoint(x: 100, y: 200))
let tapEnd = tap.ended(windowPoint: CGPoint(x: 102, y: 201), elapsed: 0.2)
check(tapEnd == .tap, "短按（<0.4s，抖动 2pt）仍触发编辑")
check(tap.phase == .idle, "tap 后复位")
var tapJitter = PlanBlockGestureTracker()
_ = tapJitter.began(localPoint: CGPoint(x: 12, y: 5), windowPoint: CGPoint(x: 100, y: 200))
let tapJitterEnd = tapJitter.ended(windowPoint: CGPoint(x: 107, y: 200), elapsed: 0.15)
check(tapJitterEnd == .noop, "短按抖动超过 6pt 不算编辑（不误触 sheet）")
var boundaryTap = PlanBlockGestureTracker()
_ = boundaryTap.began(localPoint: CGPoint(x: 12, y: 5), windowPoint: CGPoint(x: 100, y: 200))
check(boundaryTap.ended(windowPoint: CGPoint(x: 106, y: 200), elapsed: 0.2) == .tap,
      "短按抖动边界 =6pt 仍按编辑处理")

// ===== 长按后整块 / 底边拉伸夹取与吸附（沿用原口径） =====
let moveClampLow = PlanBlockDragPolicy.dragSession(
    longPressSucceeded: true,
    dragStartLocationY: 5,
    translation: CGSize(width: 0, height: -999),
    startMinute: 60, durationMinutes: 30, baseEndMinute: 90,
    hourHeight: h, realHeight: realHeight
)
check(near(moveClampLow.moveTranslation, -54) && moveClampLow.moveMinutes == -60,
      "整块移动下界：不能早于 00:00")

let moveClampHigh = PlanBlockDragPolicy.dragSession(
    longPressSucceeded: true,
    dragStartLocationY: 5,
    translation: CGSize(width: 0, height: 9999),
    startMinute: 60, durationMinutes: 30, baseEndMinute: 90,
    hourHeight: h, realHeight: realHeight
)
check(near(moveClampHigh.moveTranslation, 1215) && moveClampHigh.moveMinutes == 1350,
      "整块移动上界：不能跨过 24:00")

let resizeUp = PlanBlockDragPolicy.dragSession(
    longPressSucceeded: true,
    dragStartLocationY: 25,
    translation: CGSize(width: 0, height: 5),
    startMinute: 60, durationMinutes: 30, baseEndMinute: 90,
    hourHeight: h, realHeight: realHeight
)
check(resizeUp.isArmed && resizeUp.mode == .resize, "块底 12pt 内按下 = 改时长")
check(near(resizeUp.resizeTranslation, 5) && resizeUp.resizeMinutes == 5,
      "拖底边 5pt 按 5 分钟吸附")

let resizeClampLow = PlanBlockDragPolicy.dragSession(
    longPressSucceeded: true,
    dragStartLocationY: 25,
    translation: CGSize(width: 0, height: -999),
    startMinute: 60, durationMinutes: 30, baseEndMinute: 90,
    hourHeight: h, realHeight: realHeight
)
check(near(resizeClampLow.resizeTranslation, -26.1) && resizeClampLow.resizeMinutes == -29,
      "改时长下界 1 分钟（30 - 29）")

let resizeClampHigh = PlanBlockDragPolicy.dragSession(
    longPressSucceeded: true,
    dragStartLocationY: 25,
    translation: CGSize(width: 0, height: 9999),
    startMinute: 60, durationMinutes: 30, baseEndMinute: 90,
    hourHeight: h, realHeight: realHeight
)
check(near(resizeClampHigh.resizeTranslation, 1215) && resizeClampHigh.resizeMinutes == 1350,
      "改时长上界 24:00")

check(PlanBlockDragPolicy.mode(startLocationY: base - 12, baseHeight: base) == .move,
      "底边命中边界（等于 12pt 内）不误判为拉伸")
check(PlanBlockDragPolicy.mode(startLocationY: base - 11.9, baseHeight: base) == .resize,
      "底边命中区（> base-12）判定为拉伸")

// 未长按达标（直接拖）仍被完全拦住（策略层兜底）
let beforeArmDrag = PlanBlockDragPolicy.dragSession(
    longPressSucceeded: false,
    dragStartLocationY: 5,
    translation: CGSize(width: 0, height: 120),
    startMinute: 60, durationMinutes: 30, baseEndMinute: 90,
    hourHeight: h, realHeight: realHeight
)
check(!beforeArmDrag.isArmed && beforeArmDrag.mode == nil
      && beforeArmDrag.moveTranslation == 0,
      "未长按达标：即使传入位移也不高亮、不拖动")

// ===== 1 分钟单点块：视觉约 1pt、热区扩大、最小时长 1 分钟 =====
let oneMinHeight = PlanBlockDragPolicy.minimumVisualHeight(hourHeight: h)
check(near(oneMinHeight, 0.9), "1 分钟视觉高度 = 0.9pt（约 1px）")
let oneBase = PlanBlockDragPolicy.baseHeight(realHeight: oneMinHeight, hourHeight: h)
check(near(oneBase, oneMinHeight), "1 分钟块视觉不再被强制拉到 26pt")
let oneHit = PlanBlockDragPolicy.hitHeight(visualHeight: oneBase)
check(oneHit >= 26, "1 分钟块长按命中热区扩大到至少 26pt")
check(PlanBlockDragPolicy.mode(startLocationY: 5, baseHeight: oneBase, hitHeight: oneHit) == .move,
      "1 分钟块扩大热区上半 = 整块移动")
check(PlanBlockDragPolicy.mode(startLocationY: 20, baseHeight: oneBase, hitHeight: oneHit) == .resize,
      "1 分钟块扩大热区下半 = 底部拉伸热区")

let oneMinDown = PlanBlockDragPolicy.dragSession(
    longPressSucceeded: true,
    dragStartLocationY: 20,
    translation: CGSize(width: 0, height: -999),
    startMinute: 60, durationMinutes: 1, baseEndMinute: 61,
    hourHeight: h, realHeight: oneMinHeight
)
check(oneMinDown.mode == .resize && near(oneMinDown.resizeTranslation, 0)
      && oneMinDown.resizeMinutes == 0,
      "单分钟块向下调时长被夹在 0，保持 1 分钟")
let oneMinUp = PlanBlockDragPolicy.dragSession(
    longPressSucceeded: true,
    dragStartLocationY: 20,
    translation: CGSize(width: 0, height: 5),
    startMinute: 60, durationMinutes: 1, baseEndMinute: 61,
    hourHeight: h, realHeight: oneMinHeight
)
check(oneMinUp.mode == .resize && near(oneMinUp.resizeTranslation, 5)
      && oneMinUp.resizeMinutes == 5,
      "单分钟块向上调时长仍按 5 分钟吸附放大")

let clamp1439 = PlanBlockDragPolicy.clampedSchedule(startMinute: 1439, endMinute: 1500)
check(clamp1439.start == 1439 && clamp1439.end == 1440,
      "start=1439 只能产生 end=1440，不能越过 24:00")
let clampOutOfRange = PlanBlockDragPolicy.clampedSchedule(startMinute: 2000, endMinute: 2000)
check(clampOutOfRange.start == 1439 && clampOutOfRange.end == 1440,
      "start 超界夹到 1439，end 夹到 1440")
let clampEndNotAfterStart = PlanBlockDragPolicy.clampedSchedule(startMinute: 60, endMinute: 60)
check(clampEndNotAfterStart.start == 60 && clampEndNotAfterStart.end == 61,
      "禁止 end<=start：至少保留 1 分钟")

let at1439ResizeUp = PlanBlockDragPolicy.dragSession(
    longPressSucceeded: true,
    dragStartLocationY: 20,
    translation: CGSize(width: 0, height: 9999),
    startMinute: 1439, durationMinutes: 1, baseEndMinute: 1440,
    hourHeight: h, realHeight: oneMinHeight
)
check(at1439ResizeUp.mode == .resize && near(at1439ResizeUp.resizeTranslation, 0)
      && at1439ResizeUp.resizeMinutes == 0,
      "1439 单分钟块不能再向下拉伸越过 1440")
let at1439MoveUp = PlanBlockDragPolicy.dragSession(
    longPressSucceeded: true,
    dragStartLocationY: 5,
    translation: CGSize(width: 0, height: -54),
    startMinute: 1439, durationMinutes: 1, baseEndMinute: 1440,
    hourHeight: h, realHeight: oneMinHeight
)
check(at1439MoveUp.mode == .move && at1439MoveUp.moveMinutes == -60,
      "1439 单分钟块仍可向上整块拖动 60 分钟")

// 1 分钟块上的普通纵滑同样不抢滚动、不产生拖动
var tinyScroll = PlanBlockGestureTracker()
_ = tinyScroll.began(localPoint: CGPoint(x: 12, y: 20), windowPoint: CGPoint(x: 100, y: 200))
check(tinyScroll.moved(windowPoint: CGPoint(x: 100, y: 215)) == .failed,
      "1 分钟块普通纵滑位移 >10pt 立即失败交还 List")
let tinyScrollSession = sessionFor(tinyScroll, startY: 20, translation: CGSize(width: 0, height: 120),
                                   startMinute: 60, durationMinutes: 1, baseEndMinute: 61,
                                   realHeight: oneMinHeight)
check(!tinyScrollSession.isArmed && tinyScrollSession.mode == nil,
      "1 分钟块普通纵滑不误触发高亮或拖动")

// ===== 单点计划（只有时刻，无时长）：只移动、15 分钟吸附 =====
check(SinglePointDragPolicy.snapMinutes == 15, "单点计划吸附步长 = 15 分钟")
check(SinglePointDragPolicy.minMinute == 15, "单点计划下界 00:15（00:00 会被视为只选日期）")
check(SinglePointDragPolicy.maxMinute == 1425, "单点计划上界 23:45")

let pointBeforeArm = SinglePointDragPolicy.dragSession(
    longPressSucceeded: false,
    translation: CGSize(width: 0, height: 120),
    startMinute: 600,
    hourHeight: h
)
check(!pointBeforeArm.isArmed && pointBeforeArm.previewMinute == nil,
      "单点计划未长按达标：不高亮、不产生预览")

let pointArmed = SinglePointDragPolicy.dragSession(
    longPressSucceeded: true,
    translation: nil,
    startMinute: 600,
    hourHeight: h
)
check(pointArmed.isArmed && pointArmed.previewMinute == nil,
      "单点计划长按达标仅高亮，尚无位移预览")

let pointDown = SinglePointDragPolicy.dragSession(
    longPressSucceeded: true,
    translation: CGSize(width: 0, height: 20),
    startMinute: 600,
    hourHeight: h
)
check(pointDown.isArmed && pointDown.previewMinute == 615 && pointDown.minuteDelta == 15,
      "单点计划下拖 20pt：10:00 -> 10:15（就近 15 分钟吸附）")
check(near(pointDown.previewTranslation, 13.5),
      "单点计划拖动预览按吸附后的时刻偏移（10:15）")

let pointUp = SinglePointDragPolicy.dragSession(
    longPressSucceeded: true,
    translation: CGSize(width: 0, height: -18),
    startMinute: 600,
    hourHeight: h
)
check(pointUp.previewMinute == 585 && pointUp.minuteDelta == -15,
      "单点计划上拖 18pt：10:00 -> 09:45")

let pointHalf = SinglePointDragPolicy.dragSession(
    longPressSucceeded: true,
    translation: CGSize(width: 0, height: 60),
    startMinute: 600,
    hourHeight: h
)
check(pointHalf.previewMinute == 660 && pointHalf.minuteDelta == 60,
      "单点计划下拖 60pt = 60 分钟（11:00）")

let pointLow = SinglePointDragPolicy.dragSession(
    longPressSucceeded: true,
    translation: CGSize(width: 0, height: -9999),
    startMinute: 600,
    hourHeight: h
)
check(pointLow.previewMinute == 15 && near(pointLow.previewTranslation, -526.5),
      "单点计划上界夹在 00:15")

let pointHigh = SinglePointDragPolicy.dragSession(
    longPressSucceeded: true,
    translation: CGSize(width: 0, height: 9999),
    startMinute: 600,
    hourHeight: h
)
check(pointHigh.previewMinute == 1425 && near(pointHigh.previewTranslation, 742.5),
      "单点计划下界夹在 23:45")

let pointSnapTwice = SinglePointDragPolicy.snappedMinute(
    startMinute: 600,
    translation: CGFloat(17) / 60 * h,
    hourHeight: h
)
check(pointSnapTwice == 615,
      "单点计划位移 17 分钟吸附到最近的 15 分钟档（10:17 -> 10:15）")

if failed > 0 {
    print("[FAIL] 共 \(failed) 条断言失败")
    exit(1)
}
print("[PASS] 原地长按高亮 / 同次拖动 / 松手取消恢复 / 纵滑 / 短按全部断言通过")
}

runChecks()
if failed > 0 {
    print("[FAIL] 共 \(failed) 条断言失败")
    exit(1)
}
'''

    swift_test = swift_test.replace("__POLICY__", policy)
    with tempfile.TemporaryDirectory(prefix="plan-block-drag-test-") as tmp:
        src = pathlib.Path(tmp) / "main.swift"
        bin_path = pathlib.Path(tmp) / "plan-block-drag-test"
        src.write_text(swift_test, encoding="utf-8")
        compile_cmd = ["swiftc", "-O", "-o", str(bin_path), str(src)]
        comp = subprocess.run(compile_cmd, text=True, capture_output=True)
        if comp.returncode != 0:
            print(comp.stdout)
            print(comp.stderr)
            fail("独立 Swift 策略测试编译失败")
        run = subprocess.run([str(bin_path)], text=True, capture_output=True)
        print(run.stdout, end="")
        if run.stderr:
            print(run.stderr, end="")
        if run.returncode != 0:
            sys.exit(run.returncode)

    print("[PASS] 代码装配检查通过：UIKit 识别器 .began 直接驱动 armed / overlay 回调齐全 / 滚动共存接线存在")
    print("[PASS] PlanBlockCard 长按高亮与拖动逻辑独立验证通过（非设备回归）")


if __name__ == "__main__":
    main()
