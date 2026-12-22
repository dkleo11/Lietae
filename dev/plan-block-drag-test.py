#!/usr/bin/env python3
"""独立验证：日页时间轴计划块「长按达标高亮后才可拖」。

不启动模拟器/真机，直接做两层检查：
1. 源码接线：真实入口 PlanBlockCard.body 仍用 highPriorityGesture 挂 blockDragGesture，
   且 blockDragGesture 必须是 LongPressGesture → DragGesture(minimumDistance: 0) 的顺序手势；
   点按入口 onTapGesture 仍然保留。
2. 行为：从 LT/PlanDayView.swift 原样抽取纯逻辑段（PlanBlockDragSession + PlanBlockDragPolicy），
   与断言拼成独立 Swift 程序编译运行，验证长按前不产生拖动/高亮、长按后高亮、夹取/吸附口径。

用法：python3 dev/plan-block-drag-test.py
"""
from __future__ import annotations

import pathlib
import re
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

    # --- 1. 真实入口与手势接线 ---
    if ".highPriorityGesture(blockDragGesture)" not in card:
        fail("PlanBlockCard.body 未通过 highPriorityGesture(blockDragGesture) 挂载真实拖动手势")
    if ".onTapGesture { onEdit() }" not in card:
        fail("PlanBlockCard 的点按编辑入口 .onTapGesture { onEdit() } 丢失")

    gesture = extract(card, "private var blockDragGesture", "private func makeDragSession" if "private func makeDragSession" in card else "}", "blockDragGesture")
    if "DragGesture(minimumDistance: 2)" in gesture:
        fail("blockDragGesture 仍是 DragGesture(minimumDistance: 2) 直接起拖：未长按也会抢走 List 纵滑")
    if "LongPressGesture(" not in gesture:
        fail("blockDragGesture 缺少 LongPressGesture：未长按普通纵滑仍会被块拖动拦截（复现 #4）")
    lp = gesture.find("LongPressGesture(")
    seq = gesture.find(".sequenced(before: DragGesture(minimumDistance: 0))")
    upd = gesture.find(".updating($dragSession)")
    if not (0 <= lp < seq < upd):
        fail("blockDragGesture 顺序不对：必须为 LongPressGesture → sequenced(DragGesture(minimumDistance: 0)) → updating($dragSession)")
    if "PlanBlockDragPolicy.longPressDuration" not in gesture or "PlanBlockDragPolicy.longPressMaxDistance" not in gesture:
        fail("LongPressGesture 未使用 PlanBlockDragPolicy 的阈值常量")
    if "dragSession.isArmed" not in card:
        fail("块高亮未绑定 dragSession.isArmed（长按达标后才高亮）")
    if "@GestureState private var dragSession" not in card:
        fail("缺少 @GestureState dragSession：高亮/拖动状态无法在手势结束或取消时自动清空")

    # --- 2. 抽取纯逻辑段并用独立 Swift 程序验证行为 ---
    policy = extract(
        text,
        "private struct PlanBlockDragSession",
        "private struct PlanBlockCard",
        "长按拖动策略段（PlanBlockDragSession/PlanBlockDragPolicy）",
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

func runChecks() {
let h: CGFloat = 54
let realHeight: CGFloat = 30.0 / 60 * h   // 27pt
let base: CGFloat = PlanBlockDragPolicy.baseHeight(realHeight: realHeight)
check(near(base, 26), "baseHeight = max(26, realHeight - 1.5)")

// 未长按达标：纵滑位移完全被忽略，不高亮、不进入拖动
let beforeArm = PlanBlockDragPolicy.dragSession(
    longPressSucceeded: false,
    dragStartLocationY: 10,
    translation: CGSize(width: 0, height: 120),
    startMinute: 60, durationMinutes: 30, baseEndMinute: 90,
    hourHeight: h, realHeight: realHeight
)
check(!beforeArm.isArmed && beforeArm.mode == nil
      && beforeArm.moveTranslation == 0 && beforeArm.moveMinutes == 0
      && beforeArm.resizeTranslation == 0 && beforeArm.resizeMinutes == 0,
      "未长按达标：不高亮、不产生拖动（普通纵滑不被块拦截）")

// 长按达标但尚未移动：只高亮，不允许位移
let armed = PlanBlockDragPolicy.dragSession(
    longPressSucceeded: true,
    dragStartLocationY: nil,
    translation: nil,
    startMinute: 60, durationMinutes: 30, baseEndMinute: 90,
    hourHeight: h, realHeight: realHeight
)
check(armed.isArmed && armed.mode == nil
      && armed.moveTranslation == 0 && armed.resizeTranslation == 0,
      "长按达标：高亮进入可拖态，未移动前不改变块位置")

// 结束/取消：默认会话即全部清空（SwiftUI @GestureState 自动复位到该值）
let cleared = PlanBlockDragSession()
check(!cleared.isArmed && cleared.mode == nil
      && cleared.moveTranslation == 0 && cleared.moveMinutes == 0
      && cleared.resizeTranslation == 0 && cleared.resizeMinutes == 0,
      "结束或取消：会话复位后高亮与拖动预览全部清零")

// 长按后整块移动：夹取到 [0, 1440 - duration]，按 5 分钟吸附
let moveDown = PlanBlockDragPolicy.dragSession(
    longPressSucceeded: true,
    dragStartLocationY: 5,
    translation: CGSize(width: 0, height: 20),
    startMinute: 60, durationMinutes: 30, baseEndMinute: 90,
    hourHeight: h, realHeight: realHeight
)
check(moveDown.isArmed && moveDown.mode == .move, "长按达标后块中部拖动 = 整块移动")
check(near(moveDown.moveTranslation, 20) && moveDown.moveMinutes == 20,
      "整块上移 20pt = 20 分钟预览（向下拖动）")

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

// 长按后拖底边：改时长，夹取到 [最小 15 分钟 / 不小于 5 分钟, 1440]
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
check(near(resizeClampLow.resizeTranslation, -13.5) && resizeClampLow.resizeMinutes == -15,
      "改时长下界 15 分钟（30 - 15）")

let resizeClampHigh = PlanBlockDragPolicy.dragSession(
    longPressSucceeded: true,
    dragStartLocationY: 25,
    translation: CGSize(width: 0, height: 9999),
    startMinute: 60, durationMinutes: 30, baseEndMinute: 90,
    hourHeight: h, realHeight: realHeight
)
check(near(resizeClampHigh.resizeTranslation, 1215) && resizeClampHigh.resizeMinutes == 1350,
      "改时长上界 24:00")

// 命中边界：等于 base - 12 仍算整块移动，超过才算底边改时长
check(PlanBlockDragPolicy.mode(startLocationY: base - 12, baseHeight: base) == .move,
      "底边命中边界（等于 12pt 内）不误判为拉伸")
check(PlanBlockDragPolicy.mode(startLocationY: base - 11.9, baseHeight: base) == .resize,
      "底边命中区（> base-12）判定为拉伸")

if failed > 0 {
    print("[FAIL] 共 \(failed) 条断言失败")
    exit(1)
}
print("[PASS] 长按拖动策略全部断言通过")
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

    print("[PASS] 源码接线检查通过：真实入口 highPriorityGesture(blockDragGesture) / LongPress → Drag / onTapGesture 保留")
    print("[PASS] PlanBlockCard 长按拖动独立验证通过")


if __name__ == "__main__":
    main()
