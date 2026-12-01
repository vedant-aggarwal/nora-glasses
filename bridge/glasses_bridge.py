"""glasses-bridge: the PC side of the Nora Glasses iPhone app. Everything the glasses do comes here, and what Nora
wants to say in his ear goes back from here, so new behaviour is a change to this file or config.json, never a new
iPhone build.

App -> bridge (Bearer <nora-glasses state/relay.token>, public through the Cloudflare tunnel):
  GET  /health                     ok
  GET  /config                     config.json: which glasses event does what (tap, double tap, swipe, capture, nod...)
  POST /event   {type, detail}     every glasses event (logged). A nod/shake answers the open yes/no question.
  POST /ask     {text, image?, task?}   a question or command for Nora. image = base64 JPEG from the glasses camera.
                                   Quick answers come back as {say}; task=true (or Nora deciding it's real work)
                                   queues it into her main WhatsApp session through the phone-bridge.
  POST /audio   raw audio body     transcribed by the local Codex dictation bridge, then handled like /ask.
  GET  /inbox?wait=25              long poll: things to say in his ear [{id, say, expect?}] (expect "yesno" = nod/shake)

Local agents -> bridge (127.0.0.1 only, same token):
  POST /push    {say, expect?, timeout?}   speak in his ear. expect="yesno" waits for his nod/shake and returns
                                   {answer: "yes"|"no"|"timeout"}. This is nod-to-approve for Nora and any agent.

Nora's brain is Hermes (API server on 127.0.0.1:8642, side session "glasses-live" so quick asks never wait behind a
long WhatsApp turn). Stdlib only. Run: python glasses_bridge.py   (listens on 127.0.0.1:8105)
"""

import base64
import json
import os
import queue
import threading
import time
import traceback
import urllib.error
import urllib.request
import uuid
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
STATE = ROOT / "state"
PHOTOS = STATE / "photos"
AUDIO = STATE / "audio"
EVENTS = STATE / "events.jsonl"
LOG = STATE / "bridge.log"
CONFIG = HERE / "config.json"
TOKEN_FILE = STATE / "relay.token"
PORT = int(os.environ.get("GLASSES_BRIDGE_PORT", "8105"))

HERMES_HOME = Path(os.environ.get("HERMES_HOME") or r"C:\Users\VEDANT\.hermes")
if not (HERMES_HOME / "state.db").exists():
    HERMES_HOME = Path(r"C:\Users\VEDANT\.hermes")
PHONE_BRIDGE = "http://127.0.0.1:8098"
NORA_LINE_TOKEN = Path(r"C:\Users\VEDANT\nora-line\state\relay.token")
TRANSCRIBE = "http://127.0.0.1:8769/v1/audio/transcriptions"
TRANSCRIBE_KEY = Path(r"C:\Users\VEDANT\Projects\codex-dictation-bridge\private\openai-api-key.txt")

for d in (STATE, PHOTOS, AUDIO):
    d.mkdir(parents=True, exist_ok=True)

ASK_FRAME = (
    "[NORA GLASSES] Vedant is wearing his Ray-Ban Meta glasses and asked you this through them. Your reply is read "
    "aloud in his ear by a text-to-speech voice, so answer in 1-3 short spoken sentences, plain text, no lists, no "
    "markdown, no emojis, in his language (Hinglish or English). Use memory, the Today block and quick tool calls. "
    "If it needs real work (ordering, messaging someone, installing, long research), say in one sentence that you're "
    "on it and end your reply with the exact tag [TASK]; it will be handed to your main session, which reports on "
    "WhatsApp. If a photo is attached, it's what he is looking at right now.\n\n")


def log(msg):
    line = f"{datetime.now().isoformat(timespec='seconds')} {msg}"
    print(line, flush=True)
    with LOG.open("a", encoding="utf-8") as f:
        f.write(line + "\n")


def env(name, default=""):
    v = os.environ.get(name)
    if v:
        return v
    try:
        for line in (HERMES_HOME / ".env").read_text(encoding="utf-8").splitlines():
            if line.startswith(name + "="):
                return line.split("=", 1)[1].strip().strip('"')
    except OSError:
        pass
    return default


def token():
    return TOKEN_FILE.read_text().strip()


def config():
    try:
        return json.loads(CONFIG.read_text(encoding="utf-8"))
    except Exception as e:
        log(f"config.json unreadable: {e}")
        return {}


def http_json(method, url, body=None, headers=None, timeout=30):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers={"Content-Type": "application/json", **(headers or {})})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read() or b"{}")


# ---------- the ear: what to say to him, and the yes/no he answers by nodding ----------

inbox = queue.Queue()
waiting_answers = {}          # question id -> {"event": threading.Event, "answer": str}
open_question = {"id": None}  # the newest yes/no question; a nod/shake answers it
lock = threading.Lock()


def say(text, expect=None):
    item = {"id": uuid.uuid4().hex[:10], "say": text}
    if expect:
        item["expect"] = expect
    inbox.put(item)
    return item


def answer_open_question(answer):
    with lock:
        qid = open_question["id"]
        w = waiting_answers.get(qid) if qid else None
        if not w:
            return False
        w["answer"] = answer
        w["event"].set()
        open_question["id"] = None
    log(f"question {qid} answered {answer}")
    return True


# ---------- Nora ----------

def ask_nora(text, image_b64=None, timeout=60):
    key = env("API_SERVER_KEY")
    if not key:
        raise RuntimeError("API_SERVER_KEY missing in Hermes .env")
    port = env("API_SERVER_PORT", "8642")
    content = ASK_FRAME + text.strip()[:2000]
    if image_b64:
        path = save_photo(image_b64)
        content += f"\n\n(The photo is also saved on the PC at {path}.)"
        msg = {"role": "user", "content": [
            {"type": "text", "text": content},
            {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64," + image_b64}}]}
    else:
        msg = {"role": "user", "content": content}
    body = {"model": "hermes-agent", "stream": False, "messages": [msg]}
    headers = {"Authorization": "Bearer " + key, "X-Hermes-Session-Key": "glasses-live"}
    try:
        r = http_json("POST", f"http://127.0.0.1:{port}/v1/chat/completions", body, headers, timeout)
    except urllib.error.HTTPError as e:
        if not image_b64:
            raise
        # The API server refused the image part: send the text with the saved path, she can open the file herself.
        log(f"image part refused (http {e.code}); retrying with the path only")
        body["messages"] = [{"role": "user", "content": content}]
        r = http_json("POST", f"http://127.0.0.1:{port}/v1/chat/completions", body, headers, timeout)
    return (r["choices"][0]["message"]["content"] or "").strip()


def hand_off(text):
    """Real work: into Nora's main session (her WhatsApp DM with him) through the phone-bridge's queued hand-off."""
    tok = NORA_LINE_TOKEN.read_text().strip()
    return http_json("POST", f"{PHONE_BRIDGE}/handoff", {
        "task": f"[From his glasses] {text}", "callId": "glasses", "requester": "glasses"},
        {"Authorization": "Bearer " + tok}, 15)


def save_photo(b64):
    p = PHOTOS / f"{datetime.now():%Y%m%d-%H%M%S}-{uuid.uuid4().hex[:4]}.jpg"
    p.write_bytes(base64.b64decode(b64))
    return p


def transcribe(raw, ext):
    p = AUDIO / f"{datetime.now():%Y%m%d-%H%M%S}.{ext}"
    p.write_bytes(raw)
    b = uuid.uuid4().hex
    lang = config().get("transcribeLanguage", "hi")
    body = b"".join([
        f"--{b}\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\ncodex-transcribe\r\n".encode(),
        f"--{b}\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\n{lang}\r\n".encode(),
        f"--{b}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.{ext}\"\r\nContent-Type: application/octet-stream\r\n\r\n".encode(),
        raw, f"\r\n--{b}--\r\n".encode()])
    req = urllib.request.Request(TRANSCRIBE, data=body, headers={
        "Authorization": "Bearer " + TRANSCRIBE_KEY.read_text().strip(),
        "Content-Type": f"multipart/form-data; boundary={b}"})
    with urllib.request.urlopen(req, timeout=120) as r:
        return json.load(r)["text"].strip()


def handle_ask(text, image_b64=None, task=False):
    if not text and not image_b64:
        return {"say": "I didn't catch that."}
    if task:
        hand_off(text)
        return {"say": "On it. I'll confirm on WhatsApp."}
    reply = ask_nora(text or "What am I looking at?", image_b64)
    if "[TASK]" in reply:
        reply = reply.replace("[TASK]", "").strip()
        try:
            hand_off(text)
        except Exception as e:
            log(f"hand-off failed: {e}")
            reply += " But I couldn't queue the task, please send it on WhatsApp."
    return {"say": reply}


# ---------- HTTP ----------

class H(BaseHTTPRequestHandler):
    server_version = "glasses-bridge"

    def log_message(self, *a):
        pass

    def _send(self, code, obj):
        data = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _authed(self):
        if self.headers.get("Authorization", "") == "Bearer " + token():
            return True
        self._send(401, {"error": "unauthorized"})
        return False

    def _local(self):
        # Through the tunnel, cloudflared connects from localhost too; it adds Cf-Connecting-Ip, a local caller doesn't.
        return self.client_address[0] in ("127.0.0.1", "::1") and not self.headers.get("Cf-Connecting-Ip")

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def do_GET(self):
        path, _, qs = self.path.partition("?")
        if path == "/health":
            return self._send(200, {"ok": True})
        if not self._authed():
            return
        if path == "/config":
            return self._send(200, config())
        if path == "/inbox":
            wait = 25
            for part in qs.split("&"):
                if part.startswith("wait="):
                    wait = max(0, min(55, int(part[5:] or 0)))
            items = []
            try:
                items.append(inbox.get(timeout=wait) if wait else inbox.get_nowait())
                while True:
                    items.append(inbox.get_nowait())
            except queue.Empty:
                pass
            for it in items:
                if it.get("expect") == "yesno":
                    with lock:
                        open_question["id"] = it["id"]
            return self._send(200, {"items": items})
        self._send(404, {"error": "not found"})

    def do_POST(self):
        path = self.path.partition("?")[0]
        if not self._authed():
            return
        try:
            if path == "/event":
                e = json.loads(self._body() or b"{}")
                e["at"] = datetime.now().isoformat(timespec="seconds")
                with EVENTS.open("a", encoding="utf-8") as f:
                    f.write(json.dumps(e) + "\n")
                t = e.get("type")
                if t in ("nod", "shake") and answer_open_question("yes" if t == "nod" else "no"):
                    return self._send(200, {"say": "Okay." if t == "nod" else "Cancelled."})
                reply = config().get("eventReplies", {}).get(t)
                return self._send(200, {"say": reply} if reply else {})
            if path == "/ask":
                b = json.loads(self._body() or b"{}")
                log(f"ask: {str(b.get('text'))[:120]!r} image={bool(b.get('image'))} task={bool(b.get('task'))}")
                out = handle_ask((b.get("text") or "").strip(), b.get("image"), bool(b.get("task")))
                log(f"say: {out.get('say', '')[:160]!r}")
                return self._send(200, out)
            if path == "/audio":
                raw = self._body()
                ext = (self.headers.get("X-Audio-Ext") or "m4a").strip(".")[:5]
                text = transcribe(raw, ext)
                log(f"heard: {text[:160]!r}")
                out = handle_ask(text, None, self.headers.get("X-Task") == "1")
                out["heard"] = text
                return self._send(200, out)
            if path == "/push":
                if not self._local():
                    return self._send(403, {"error": "local only"})
                b = json.loads(self._body() or b"{}")
                item = say(b.get("say", ""), b.get("expect"))
                if b.get("expect") != "yesno":
                    return self._send(200, {"id": item["id"], "queued": True})
                w = {"event": threading.Event(), "answer": "timeout"}
                with lock:
                    waiting_answers[item["id"]] = w
                w["event"].wait(timeout=float(b.get("timeout", 60)))
                with lock:
                    waiting_answers.pop(item["id"], None)
                    if open_question["id"] == item["id"]:
                        open_question["id"] = None
                return self._send(200, {"id": item["id"], "answer": w["answer"]})
            self._send(404, {"error": "not found"})
        except Exception as e:
            log(f"{path} failed: {e}\n{traceback.format_exc()}")
            self._send(500, {"error": str(e)[:300], "say": "Something went wrong on the PC."})


if __name__ == "__main__":
    log(f"glasses-bridge on 127.0.0.1:{PORT}")
    ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
