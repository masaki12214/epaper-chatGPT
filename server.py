#!/usr/bin/env python3
"""Sage ChatGPT relay: the backend of the ChatGPT plugin on the Kobo Sage (KOReader).

HTTP API on :8690 (the Sage, LAN or tailnet, Bearer token) + the phone page (tailscale serve https :8692);
raw audio on :8691 (see live.py). The OpenAI key stays on this Pi."""
import hmac
import ipaddress
import re
import json
import os
import secrets
import sys
import threading
import time
import traceback
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import chat  # noqa: E402
import images  # noqa: E402
import classnotes  # noqa: E402
import live  # noqa: E402
import store  # noqa: E402
import web  # noqa: E402

VERSION = "1.0.0"
PORT = int(os.environ.get("SCG_PORT", "8690"))
AUDIO_PORT = int(os.environ.get("SCG_AUDIO_PORT", "8691"))
BIND = os.environ.get("SCG_BIND", "0.0.0.0")
TOKEN_FILE = os.environ.get("SCG_TOKEN_FILE", os.path.expanduser("~/.config/sage-chatgpt/token"))
ALLOWED = [ipaddress.ip_network(n) for n in
           ("127.0.0.0/8", "192.168.100.0/24", "100.64.0.0/10", "fd7a:115c:a1e0::/48", "::1/128")]


def load_token():
    if not os.path.exists(TOKEN_FILE):
        os.makedirs(os.path.dirname(TOKEN_FILE), exist_ok=True)
        with open(TOKEN_FILE, "w") as f:
            f.write(secrets.token_urlsafe(24))
        os.chmod(TOKEN_FILE, 0o600)
    with open(TOKEN_FILE) as f:
        return f.read().strip()


TOKEN = load_token()


def token_ok(t):
    return bool(t) and hmac.compare_digest(str(t), TOKEN)


def allowed(ip):
    try:
        a = ipaddress.ip_address(ip.split("%")[0])
        if a.version == 6 and a.ipv4_mapped:
            a = a.ipv4_mapped
        return any(a in n for n in ALLOWED)
    except ValueError:
        return False


class Handler(BaseHTTPRequestHandler):
    server_version = "sage-chatgpt/" + VERSION
    protocol_version = "HTTP/1.0"

    def log_message(self, fmt, *args):
        if os.environ.get("SCG_LOG"):
            sys.stderr.write("%s %s\n" % (self.address_string(), fmt % args))

    # ----- helpers
    def _q(self):
        u = urllib.parse.urlparse(self.path)
        return u.path, {k: v[0] for k, v in urllib.parse.parse_qs(u.query).items()}

    def _authed(self, q):
        h = self.headers.get("Authorization", "")
        if h.startswith("Bearer ") and token_ok(h[7:].strip()):
            return True
        if token_ok(self.headers.get("X-Token")) or token_ok(q.get("t")):
            return True
        for part in (self.headers.get("Cookie") or "").split(";"):
            k, _, v = part.strip().partition("=")
            if k == "scg" and token_ok(v):
                return True
        return False

    def _json(self, obj, code=200):
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _err(self, msg, code=400):
        if code != 401:
            sys.stderr.write("%s %s %s: %s\n" % (code, self.command, self.path.split("?")[0], str(msg)[:200]))
        self._json({"error": msg}, code)

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n <= 0:
            return {}
        if n > 2 * 1024 * 1024:
            raise ValueError("body too large")
        raw = self.rfile.read(n)
        # "replace": a Bluetooth device name cut in the middle of a character must not lose a whole diagnostic
        # (12/15: every /api/diag from the Sage was refused with a 400 nobody saw)
        return json.loads(raw.decode("utf-8", "replace")) if raw else {}

    def _gate(self):
        if not allowed(self.client_address[0]):
            self.send_error(403)
            return None
        path, q = self._q()
        if path in ("/", "/index.html"):
            return path, q
        if not self._authed(q):
            self._err("unauthorized", 401)
            return None
        return path, q

    # ----- methods
    def do_GET(self):
        g = self._gate()
        if not g:
            return
        path, q = g
        try:
            self.route_get(path, q)
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as e:
            traceback.print_exc()
            try:
                self._err(str(e)[:300], 500)
            except OSError:
                pass

    def do_POST(self):
        g = self._gate()
        if not g:
            return
        path, q = g
        try:
            if path == "/api/class/upload":
                return self.upload(q)
            self.route_post(path, q, self._body())
        except (BrokenPipeError, ConnectionResetError):
            pass
        except ValueError as e:
            self._err(str(e)[:300], 400)
        except Exception as e:
            traceback.print_exc()
            try:
                self._err(str(e)[:300], 500)
            except OSError:
                pass

    def do_PUT(self):
        g = self._gate()
        if not g:
            return
        path, q = g
        if path != "/api/class/upload":
            return self._err("not found", 404)
        try:
            self.upload(q)
        except ValueError as e:
            self._err(str(e)[:300], 400)

    # ----- GET
    def route_get(self, path, q):
        if path in ("/", "/index.html"):
            if q.get("t") and token_ok(q.get("t")):
                self.send_response(302)
                self.send_header("Set-Cookie", "scg=%s; Path=/; Max-Age=31536000; HttpOnly; SameSite=Strict" % TOKEN)
                self.send_header("Location", "/")
                self.end_headers()
                return
            if not self._authed(q):
                body = ("<meta name=viewport content='width=device-width'><p style='font:16px sans-serif;padding:20px'>"
                        "請用 Kobo 上 ChatGPT「設定 → 記憶 → 在手機管理」顯示的連結打開這頁。</p>").encode()
                self.send_response(401)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            body = web.PAGE.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)
            return
        if path == "/api/ping":
            return self._json({"ok": True, "version": VERSION, "time": time.time()})
        if path == "/api/state":
            pers = chat.personalities()
            return self._json({
                "settings": store.SETTINGS.data,
                "models": [{"id": k, "name": v["name"]} for k, v in store.MODELS.items()],
                "personalities": [{"id": "default", "name": "預設"}] + [
                    {"id": k, "name": chat.PERSONALITY_NAMES.get(k, t)} for k, (t, _) in pers.items()],
                "voices": live.LIVE_VOICES,
                "memory_count": len(store.MEMORY.items()),
                "usage_today": round(store.USAGE.today_total(), 4),
                "version": VERSION,
            })
        if path == "/api/convs":
            return self._json({"convs": store.CONVS.list()})
        if path == "/api/conv":
            c = store.CONVS.get(q.get("id"))
            if not c:
                return self._err("對話不存在", 404)
            out = {k: v for k, v in c.items() if k != "context"}
            return self._json(out)
        if path == "/api/search":
            return self._json({"results": search(q.get("q", ""))})
        if path == "/api/stream":
            return self.stream(q.get("id", ""), int(q.get("from") or 0))
        if path == "/api/memory":
            return self._json({"enabled": store.SETTINGS.get("memory_enabled"), "items": store.MEMORY.items()})
        if path == "/api/settings":
            return self._json(store.SETTINGS.data)
        if path == "/api/usage":
            u = store.USAGE.summary()
            u["budget"] = store.SETTINGS.get("daily_budget")
            return self._json(u)
        if path == "/api/tts":
            return self.tts(q)
        if path == "/api/img":
            return self.image(q)
        return self._err("not found", 404)

    def image(self, q):
        try:
            w = int(q.get("w") or 1000)
        except ValueError:
            w = 1000
        data = images.jpeg(q.get("id", ""), w)
        if not data:
            return self._err("圖片不存在", 404)
        self.send_response(200)
        self.send_header("Content-Type", "image/jpeg")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "private, max-age=31536000")
        self.end_headers()
        self.wfile.write(data)

    # ----- POST
    def route_post(self, path, q, b):
        if path == "/api/diag":
            # what the Kobo saw when Bluetooth or a keyboard failed (the user has no phone to show the screen)
            return self._json({"ok": True, "file": save_diag(b)})
        if path == "/api/send":
            conv = store.CONVS.get(b.get("conv_id")) if b.get("conv_id") else None
            if b.get("conv_id") and conv is None:
                return self._err("對話不存在", 404)
            if conv is None:
                conv = store.CONVS.create(model=b.get("model"))
            m = chat.start_reply(conv, b.get("text", ""), b)
            user = next((x for x in reversed(conv["messages"]) if x["role"] == "user"), None)
            return self._json({"conv_id": conv["id"], "msg_id": m["id"], "user_id": user and user["id"],
                               "title": conv.get("title")})
        if path == "/api/stop":
            log = chat.LOGS.get(b.get("id"))
            if log:
                chat.stop(log)
            return self._json({"ok": True})
        if path == "/api/conv/new":
            c = store.CONVS.create(kind=b.get("kind", "chat"))
            return self._json(store.CONVS.summary(c))
        if path == "/api/conv/rename":
            c = store.CONVS.get(b.get("id"))
            if not c:
                return self._err("對話不存在", 404)
            with store.LOCK:
                c["title"] = (b.get("title") or "").strip()[:60] or c.get("title")
                store.CONVS.save(c)
            return self._json(store.CONVS.summary(c))
        if path == "/api/conv/pin":
            c = store.CONVS.get(b.get("id"))
            if not c:
                return self._err("對話不存在", 404)
            with store.LOCK:
                c["pinned"] = bool(b.get("pinned"))
                store.CONVS.save(c)
            return self._json(store.CONVS.summary(c))
        if path == "/api/conv/delete":
            store.CONVS.delete(b.get("id"))
            return self._json({"ok": True})
        if path == "/api/memory/add":
            t = (b.get("text") or "").strip()
            if not t:
                return self._err("空白")
            return self._json(store.MEMORY.add(t, b.get("source") or "manual"))
        if path == "/api/memory/delete":
            return self._json({"ok": store.MEMORY.delete(b.get("id"))})
        if path == "/api/memory/edit":
            return self._json({"ok": store.MEMORY.update(b.get("id"), b.get("text") or "")})
        if path == "/api/memory/clear":
            store.MEMORY.clear()
            return self._json({"ok": True})
        if path == "/api/memory/import/preview":
            text = (b.get("text") or "").strip()
            if not text:
                return self._err("沒有內容")
            return self._json({"items": chat.parse_import(text, b.get("source") or "Gemini")})
        if path == "/api/memory/import/commit":
            n = 0
            for t in b.get("items") or []:
                if isinstance(t, str) and t.strip():
                    store.MEMORY.add(t.strip()[:500], (b.get("source") or "Gemini").lower())
                    n += 1
            return self._json({"added": n})
        if path == "/api/settings":
            return self._json(store.SETTINGS.update(b))
        if path == "/api/live/start":
            mode = b.get("mode", "live")
            if mode not in ("live", "dictate", "rec"):
                return self._err("mode")
            if mode == "live" and chat.budget_left() <= 0:
                return self._err("今天的花費上限用完了")
            s = live.create(mode, b.get("conv_id"), int(b.get("rate") or 16000))
            return self._json({"sid": s.id, "port": AUDIO_PORT, "conv_id": s.conv["id"] if s.conv else None})
        if path == "/api/live/stop":
            s = live.SESSIONS.get(b.get("sid"))
            if s:
                s.stop()
                if s.sock is None:
                    s.end()
            return self._json({"ok": True})
        if path == "/api/live/mute":
            s = live.SESSIONS.get(b.get("sid"))
            if s:
                s.muted = bool(b.get("on"))
                s.state("muted" if s.muted else "listening")
            return self._json({"ok": bool(s)})
        return self._err("not found", 404)

    # ----- streams
    def stream(self, sid, start):
        log = chat.LOGS.get(sid)
        if log is None:
            # finished long ago (or the relay restarted): the stored message is the answer
            msg = find_message(sid)
            if msg is None:
                return self._err("沒有這個回覆", 404)
            self._start_stream()
            self._line({"t": "done", "msg": msg})
            return
        self._start_stream()
        n = start
        last = time.time()
        while True:
            evs, closed = log.wait(n, 10)
            for ev in evs:
                self._line(ev)
            n += len(evs)
            if evs:
                last = time.time()
            if closed and n >= len(log.events):
                return
            if time.time() - last >= 10:
                self._line({"t": "hb"})
                last = time.time()

    def _start_stream(self):
        self.send_response(200)
        self.send_header("Content-Type", "application/x-ndjson; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.end_headers()

    def _line(self, obj):
        self.wfile.write((json.dumps(obj, ensure_ascii=False) + "\n").encode())
        self.wfile.flush()

    def tts(self, q):
        msg = find_message(q.get("m", ""))
        if not msg or not msg.get("text"):
            return self._err("沒有內容", 404)
        rate = int(q.get("rate") or 44100)
        ch = 2 if q.get("ch", "2") == "2" else 1
        voice = store.SETTINGS.get("tts_voice") or "marin"
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        text = chat.plain_for_speech(msg["text"])
        total = 0
        for part in chat.speech_chunks(text):
            pcm = chat.tts_pcm(part, voice)
            total += len(pcm) / 48000.0
            self.wfile.write(chat.resample(pcm, 24000, rate, ch))
            self.wfile.flush()
        store.USAGE.add(total / 60 * store.TTS_PER_MIN, "tts")

    def upload(self, q):
        name = q.get("name") or "recording"
        n = int(self.headers.get("Content-Length") or 0)
        path = classnotes.save_upload(self.rfile, n, name)
        conv = classnotes.start_job(path, "file", "上傳：" + os.path.basename(name)[:60], filename=name)
        return self._json(store.CONVS.summary(conv))


def find_message(mid):
    with store.LOCK:
        for c in store.CONVS.items.values():
            for m in c.get("messages", []):
                if m.get("id") == mid:
                    return m
    return None


def _snippet(text, i, n):
    """About 40 characters of plain text around a match at i (length n), with … where it was cut."""
    a = max(0, i - 12)
    b = min(len(text), i + n + 36)
    return ("…" if a > 0 else "") + text[a:b] + ("…" if b < len(text) else "")


def save_diag(b):
    d = os.path.join(store.DATA, "diag")
    os.makedirs(d, exist_ok=True)
    reason = re.sub(r"[^a-z0-9-]", "", str(b.get("reason") or "x"))[:20] or "x"
    name = time.strftime("%m%d-%H%M%S") + "-" + reason + ".txt"
    parts = []
    for k in ("reason", "extra", "keyboards", "keyboard_count", "bt", "koreader"):
        parts.append("=== %s\n%s" % (k, str(b.get(k) if b.get(k) is not None else "")[:60000]))
    with open(os.path.join(d, name), "w", encoding="utf-8") as f:
        f.write("\n".join(parts) + "\n")
    for old in sorted(os.listdir(d))[:-60]:
        try:
            os.remove(os.path.join(d, old))
        except OSError:
            pass
    return name


def search(text):
    text = (text or "").strip().lower()
    if not text:
        return []
    out = []
    with store.LOCK:
        for c in store.CONVS.items.values():
            title_hit = text in (c.get("title") or "").lower()
            snippet = None
            for m in c.get("messages", []):
                # plain text, the way the reply reads, not its markdown
                t = re.sub(r"\s+", " ", chat.plain_for_speech(m.get("text") or ""))
                i = t.lower().find(text)
                if i >= 0:
                    snippet = _snippet(t, i, len(text))
                    break
            if title_hit or snippet:
                s = store.CONVS.summary(c)
                if snippet:
                    s["hit"] = snippet
                out.append(s)
    out.sort(key=lambda s: -s["updated"])
    return out[:50]


def housekeeping():
    while True:
        time.sleep(30)
        try:
            chat.prune_logs()
            live.expire_idle()
        except Exception:
            traceback.print_exc()


def main():
    store.load()
    classnotes.resume_pending()
    live.serve_audio(BIND, AUDIO_PORT, token_ok, allowed)
    threading.Thread(target=housekeeping, daemon=True).start()
    srv = ThreadingHTTPServer((BIND, PORT), Handler)
    srv.daemon_threads = True
    print("sage-chatgpt %s on %s:%d (audio %d), data %s" % (VERSION, BIND, PORT, AUDIO_PORT, store.DATA), flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
