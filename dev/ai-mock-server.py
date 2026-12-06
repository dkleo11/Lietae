#!/usr/bin/env python3
"""Lietae AI 助手的本地假模型（仅开发验收用，不进 App bundle）。

用法：
    python3 dev/ai-mock-server.py --port 8787
    App 设置 → AI 助手：Base URL 填 http://127.0.0.1:8787/v1，模型填 mock，Key 随意。

支持的场景（看最后一条用户消息的关键词）：
    「统计 / 多久」   → 只读 query_day
    「记」            → 单条 create_event
    「待办」          → create_todo（每周循环）
    「计划」          → create_plan_item
    「混合」          → create_event + create_plan_item + create_todo
    「错误」          → create_event 用了不存在的分类（校验失败路径）
    其它              → 普通文本回复
收到 role=tool 的请求（已执行/已查询）→ 返回总结文本。
"""
import argparse
import json
from datetime import datetime, timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

def today() -> str:
    return datetime.now().strftime("%Y-%m-%d")

def tomorrow() -> str:
    return (datetime.now() + timedelta(days=1)).strftime("%Y-%m-%d")

def call(cid: str, name: str, args: dict) -> dict:
    return {
        "id": cid,
        "type": "function",
        "function": {"name": name, "arguments": json.dumps(args, ensure_ascii=False)},
    }

def respond(message: dict, finish: str) -> dict:
    return {
        "id": "chatcmpl-mock",
        "object": "chat.completion",
        "created": int(datetime.now().timestamp()),
        "model": "mock",
        "choices": [{"index": 0, "message": message, "finish_reason": finish}],
        "usage": {"prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0},
    }

def choose(user_text: str):
    text = user_text.strip()
    if any(k in text for k in ("统计", "多久", "多长时间", "记录了")):
        return [call("call_read", "query_day", {})], "tool_calls"
    if "错误" in text:
        return [call("call_bad", "create_event", {
            "category": "不存在的分类", "date": today(),
            "start": "10:00", "end": "11:00",
        })], "tool_calls"
    if "混合" in text:
        return [
            call("call_e1", "create_event", {
                "category": "学习", "date": today(), "start": "14:00", "end": "15:00", "note": "模拟",
            }),
            call("call_p1", "create_plan_item", {
                "date": today(), "text": "写周报", "startMinute": 9 * 60, "endMinute": 10 * 60,
            }),
            call("call_t1", "create_todo", {
                "title": "交房租", "due": tomorrow() + " 18:00",
                "repeat": {"unit": "week", "every": 1},
            }),
        ], "tool_calls"
    if "待办" in text:
        return [call("call_todo", "create_todo", {
            "title": "交房租", "due": tomorrow() + " 18:00",
            "repeat": {"unit": "week", "every": 1},
        })], "tool_calls"
    if "计划" in text:
        return [call("call_plan", "create_plan_item", {
            "date": today(), "text": "写周报", "startMinute": 9 * 60, "endMinute": 10 * 60,
        })], "tool_calls"
    if "记" in text:
        return [call("call_event", "create_event", {
            "category": "学习", "date": today(), "start": "14:00", "end": "15:00", "note": "模拟",
        })], "tool_calls"
    return None, "stop"

class Handler(BaseHTTPRequestHandler):
    server_version = "LietaeMock/1.0"

    def log_message(self, format, *args):
        print("[mock]", format % args, flush=True)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        try:
            body = json.loads(self.rfile.read(length) or b"{}")
        except json.JSONDecodeError:
            self.send_error(400, "invalid json")
            return

        messages = body.get("messages", [])
        tools = body.get("tools", [])
        print(f"[mock] POST {self.path} model={body.get('model')} messages={len(messages)} tools={len(tools)}", flush=True)

        last_user = ""
        for m in reversed(messages):
            if m.get("role") == "user":
                last_user = m.get("content") or ""
                break
        has_tool = any(m.get("role") == "tool" for m in messages)

        if has_tool:
            reply = respond({"role": "assistant", "content": "已按你的要求处理完成。", "tool_calls": None}, "stop")
        elif "回复「ok」" in last_user or "回复" in last_user:
            reply = respond({"role": "assistant", "content": "ok", "tool_calls": None}, "stop")
        else:
            calls, finish = choose(last_user)
            if calls:
                reply = respond({"role": "assistant", "content": None, "tool_calls": calls}, finish)
            else:
                reply = respond({"role": "assistant", "content": f"（模拟回复）收到：{last_user}", "tool_calls": None}, "stop")

        data = json.dumps(reply, ensure_ascii=False).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=8787)
    args = parser.parse_args()
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    print(f"Lietae mock listening on http://127.0.0.1:{args.port}/v1", flush=True)
    server.serve_forever()

if __name__ == "__main__":
    main()
