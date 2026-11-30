"""A stand-in for the OpenAI Responses API that does what ComposerUITests
asks of a model, so script/test_composer.sh runs turns without a real model
or API key:

- "Use bash to run `sleep N`, then ..." runs that command with the bash tool
  first, then replies as the rest of the message asks.
- "... the single word X" or "... the word X" replies X alone.
- "... a bulleted list of the numbers 1 to N ..." streams that list a line at
  a time, then the last line's word if the message names one.

    python3 apps/ios/script/fixtures/composer_model.py 60961

Point an isolated Kit server at it with OPENAI_BASE_URL=http://127.0.0.1:60961/v1/
and OPENAI_API_KEY=stand-in.
"""
import json
import re
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def last_user_text(body):
    """The text of the last user message in a request."""
    for item in reversed(body.get("input") or []):
        if item.get("role") == "user":
            content = item.get("content")
            if isinstance(content, str):
                return content
            return " ".join(part.get("text", "") for part in content or [] if isinstance(part, dict))
    return ""


def ran_a_tool(body):
    """Whether the turn has had a tool result since its last user message."""
    ran = False
    for item in body.get("input") or []:
        kind = item.get("type") or ("message" if "role" in item else "")
        if kind == "message" and item.get("role") == "user":
            ran = False
        elif kind == "function_call_output":
            ran = True
    return ran


def reply(message):
    """The reply's lines for a message."""
    numbers = re.search(r"numbers 1 to (\d+)", message)
    word = re.search(r"\bword (\w+)", message)
    if numbers:
        lines = [f"- {n}" for n in range(1, int(numbers.group(1)) + 1)]
        if word:
            lines += ["", word.group(1)]
        return lines
    return [word.group(1) if word else "Done."]


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(length) or b"{}")
        if not self.path.endswith("/responses"):
            self.send_error(404)
            return
        if not body.get("tools"):
            # Not a turn, such as a request for the session's title.
            return self.stream(body, None, ["Composer demo"])
        message = last_user_text(body)
        command = re.search(r"run `([^`]+)`", message)
        if command and not ran_a_tool(body):
            return self.stream(body, ("bash", {"command": command.group(1)}), None)
        time.sleep(0.5)
        self.stream(body, None, reply(message))

    def stream(self, body, call, lines):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        sequence = 0

        def send(event):
            nonlocal sequence
            event["sequence_number"] = sequence
            sequence += 1
            self.wfile.write(f"data: {json.dumps(event)}\n\n".encode())
            self.wfile.flush()

        response_id = f"resp_{time.time_ns()}"
        model = body.get("model", "gpt-5.5")
        send({"type": "response.created", "response": {"id": response_id, "object": "response", "created_at": int(time.time()),
                                                        "model": model, "status": "in_progress", "output": []}})
        if call:
            tool, arguments = call
            item = {"id": f"fc_{time.time_ns()}", "type": "function_call", "call_id": f"call_{time.time_ns()}",
                    "name": tool, "arguments": json.dumps(arguments), "status": "completed"}
        else:
            text = "\n".join(lines)
            item = {"id": f"msg_{time.time_ns()}", "type": "message", "role": "assistant", "status": "completed",
                    "content": [{"type": "output_text", "text": text, "annotations": []}]}
            # A line at a time, so a long reply streams in as a real one does.
            for index, line in enumerate(lines):
                send({"type": "response.output_text.delta", "item_id": item["id"], "output_index": 0,
                      "content_index": 0, "delta": line + ("\n" if index < len(lines) - 1 else "")})
                if len(lines) > 1:
                    time.sleep(0.05)
        send({"type": "response.output_item.done", "output_index": 0, "item": item})
        send({"type": "response.completed", "response": {"id": response_id, "object": "response", "created_at": int(time.time()),
              "model": model, "status": "completed", "output": [item],
              "usage": {"input_tokens": 100, "input_tokens_details": {"cached_tokens": 0}, "output_tokens": 10,
                        "output_tokens_details": {"reasoning_tokens": 0}, "total_tokens": 110}}})


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 60961
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
