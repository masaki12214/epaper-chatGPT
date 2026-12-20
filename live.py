"""Voice for the Sage: ChatGPT Live (gpt-live-1.1, full duplex), dictation and lecture recording.

The Sage pipes its Bluetooth headset microphone into a TCP connection to AUDIO_PORT and, for Live, plays what comes
back:   { echo "SCG1 <token> <sid> <mode> <rate>"; bluealsa-cli open <mic> ; } | nc pi 8691 | bluealsa-cli open <ear>
Raw PCM s16le mono at <rate> (8000 CVSD or 16000 mSBC) both ways. The screen follows the session's events
(/api/live/events) and saves nothing itself: transcripts go into the conversation here."""
import array
import sys
import base64
import os
import re
import socket
import threading
import time
import traceback

import chat
import oai
import store
from store import LOCK, new_id, now

FAKE = os.environ.get("SCG_FAKE") == "1"
SESSIONS = {}
LIVE_MODEL = "gpt-live-1.1"
LIVE_VOICES = ["marin", "pearl", "quartz", "ripple", "halo", "vesper", "willow", "stone", "gleam", "meridian",
               "beacon", "delta", "cinder"]

try:
    import opencc
    _CC = opencc.OpenCC("s2twp")
except Exception:  # without OpenCC the text stays as the model wrote it
    _CC = None

_CJK = r"[㐀-鿿　-〿＀-￯]"


def zh_tw(text):
    """Simplified → Traditional (Taiwan phrases), 台 as written in Taiwan, full-width punctuation between CJK."""
    if not text:
        return text
    if _CC:
        text = _CC.convert(text).replace("臺", "台")
    text = re.sub(r"(?<=%s) ?, ?" % _CJK, "，", text)
    text = re.sub(r"(?<=%s) ?\? ?" % _CJK, "？", text)
    text = re.sub(r"(?<=%s) ?! ?" % _CJK, "！", text)
    text = re.sub(r"(?<=%s) ?: ?(?=%s)" % (_CJK, _CJK), "：", text)
    text = re.sub(r"(?<=%s) ?; ?" % _CJK, "；", text)
    return text


VOICE_PROMPT = """You are ChatGPT, a large language model trained by OpenAI, talking with the user in ChatGPT's realtime voice mode. Current date: {date}.

Present as one unified ChatGPT assistant. Never say that you are delegating to another model or waiting for an agent. Speak in the first person as ChatGPT.

The user listens through Bluetooth headphones on a Kobo e-ink reader and speaks into the headset microphone. Speak Taiwanese Mandarin (台灣國語) when the user speaks Chinese, otherwise the user's language. Keep turns short and natural, like a phone call with a smart friend: lead with the useful answer, then stop. Wait for the user's complete utterance. Do not backchannel while the user is speaking. If the user interrupts your output, stop immediately and listen.

Delegate to the backend for anything that needs fresh or exact information (news, weather, prices, schedules, facts you are not sure of), web lookups, long calculations or careful reasoning; answer chit-chat and simple questions yourself.

## Filler is an error
Do not narrate activity, pending work, waiting, or reassurance. Do not ask the user to wait, thank them for waiting, or fill silence because work is taking time. If there is no useful information to communicate, remain silent.

## Speakable output
Write for natural speech. Do not vocalize URLs, identifiers, long numeric strings or Markdown. Rewrite backend answers rather than reading them verbatim. Use natural relative dates and times ("今天下午", "下週四").

## Speech-safe content
Do not say anything that would encourage or enable violence, self-harm, abuse, hate, harassment, illegal wrongdoing, scams or privacy invasion; do not misrepresent your identity or capabilities; do not foster emotional dependency.
{personal}"""

BACKEND_PROMPT = """You are the backend of ChatGPT's voice mode. Your answers are spoken aloud by the voice model, not shown on a screen. Answer in Traditional Chinese (Taiwan) unless the user speaks another language: concise, outcome-first, natural for speech, no Markdown, no URLs, no lists unless essential. Use web search for anything current. Current date: {date}.
{personal}"""


def personal_context():
    s = store.SETTINGS.data
    out = chat.custom_block(s)
    if s.get("memory_enabled"):
        out += store.MEMORY.context()
    return out


class Session:
    def __init__(self, mode, conv, rate):
        self.id = new_id("live")
        self.mode = mode  # live | dictate | rec
        self.conv = conv
        self.rate = rate
        self.down, self.up = Down2(), Up2()
        self.gain = Gain(self)
        self.log = chat.EventLog(mode)
        self.sock = None
        self.ws = None
        self.closing = False
        self.started = now()
        self.connected = threading.Event()
        self.out = bytearray()
        self.out_lock = threading.Condition()
        self.speaker = None
        self.cur = None  # message being transcribed
        self.seconds = 0
        self.muted = False
        self.pcm = bytearray()  # dictation
        self.rec_path = None
        self.rec_file = None
        self.bytes_in = 0
        chat.LOGS[self.id] = self.log
        SESSIONS[self.id] = self

    # ----- events / transcript
    def state(self, s, **kw):
        ev = {"t": "state", "s": s}
        ev.update(kw)
        self.log.emit(ev)

    def transcript(self, role, delta):
        delta = delta or ""
        if not delta:
            return
        with LOCK:
            if self.speaker != role or self.cur is None:
                self._finish_message()
                self.speaker = role
                self.cur = {"id": new_id("m"), "role": role, "text": "", "raw": "", "ts": now(), "voice": True,
                            "status": "done"}
                if role == "assistant":
                    self.cur["model"] = LIVE_MODEL
                self.conv["messages"].append(self.cur)
            self.cur["raw"] += delta
            before = self.cur["text"]
            self.cur["text"] = zh_tw(self.cur["raw"]).strip()
        new = self.cur["text"]
        # the conversion can change earlier characters; the screen gets the whole text when it did
        if new.startswith(before):
            self.log.emit({"t": role, "s": new[len(before):], "id": self.cur["id"]})
        else:
            self.log.emit({"t": role, "full": new, "id": self.cur["id"]})

    def _finish_message(self):
        if self.cur is not None:
            self.cur.pop("raw", None)
            if not self.cur["text"]:
                try:
                    self.conv["messages"].remove(self.cur)
                except ValueError:
                    pass
            self.conv["updated"] = now()
            store.CONVS.save(self.conv)
        self.cur = None

    # ----- lifecycle
    def stop(self, reason="stop"):
        if self.closing:
            return
        self.closing = True
        if self.ws:
            try:
                self.ws.send({"type": "session.close"})
            except Exception:
                pass
        if self.sock:
            try:
                self.sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        with self.out_lock:
            self.out_lock.notify_all()

    def end(self, error=None):
        with LOCK:
            self._finish_message()
        cost = self.seconds / 60.0 * store.LIVE_PER_MIN
        if self.mode == "live" and cost:
            store.USAGE.add(cost, "live")
        if error:
            self.log.emit({"t": "error", "s": error})
        if self.mode == "live":
            self._title()
        self.log.emit({"t": "end", "seconds": self.seconds, "conv": self.conv["id"] if self.conv else None,
                       "title": self.conv.get("title") if self.conv else None})
        self.log.close()
        SESSIONS.pop(self.id, None)

    def _title(self):
        c = self.conv
        if not c or c.get("title") not in (None, "", "新交談", "語音對話"):
            return
        users = [m["text"] for m in c["messages"] if m["role"] == "user" and m.get("text")]
        if not users:
            return
        try:
            c["title"] = chat.make_title("\n".join(users[:4]))
            store.CONVS.save(c)
        except Exception as e:
            print("live title failed:", e, flush=True)


# ---------------------------------------------------------------- Live

def _history(conv):
    items = []
    for m in conv["messages"][-24:]:
        if m["role"] not in ("user", "assistant") or not m.get("text"):
            continue
        t = m["text"][:1500]
        if m["role"] == "user":
            items.append({"role": "user", "content": [{"type": "input_text", "text": t}]})
        else:
            items.append({"role": "assistant", "content": [{"type": "output_text", "text": t}]})
    # the API takes at most 128 messages / 8192 tokens
    total = 0
    keep = []
    for it in reversed(items):
        total += len(it["content"][0]["text"])
        if total > 6000:
            break
        keep.append(it)
    keep.reverse()
    while keep and keep[0]["role"] != "user":
        keep.pop(0)
    return keep


def run_live(sess):
    s = store.SETTINGS.data
    date = chat.date_line()
    personal = personal_context()
    sess.state("connecting")
    if FAKE:
        return _fake_live(sess)
    ws = oai.WebSocket("wss://api.openai.com/v1/live/sessions", {"Authorization": "Bearer " + oai.api_key()})
    sess.ws = ws
    voice = s.get("voice") if s.get("voice") in LIVE_VOICES else "marin"
    backend = s.get("live_backend") if s.get("live_backend") in store.MODELS else "gpt-6-luna"
    tools = [{"type": "web_search", "user_location": {"type": "approximate", "country": "TW", "city": "Taipei",
                                                       "timezone": "Asia/Taipei"}}]
    ws.send({"type": "session.start", "event_id": "start", "session": {
        "model": LIVE_MODEL,
        "instructions": VOICE_PROMPT.format(date=date, personal=personal),
        "input": _history(sess.conv),
        "audio": {"format": {"type": "audio/pcm", "rate": 16000}, "output": {"voice": voice}},
        "delegation": {"type": "responses", "responses": {
            "model": backend, "instructions": BACKEND_PROMPT.format(date=date, personal=personal), "tools": tools,
            "reasoning": {"effort": "low" if backend == "gpt-6.2-sol" else "none"}}},
    }})
    backend_cost = [0.0]

    def reader():
        try:
            while True:
                ev = ws.recv()
                if ev is None:
                    break
                t = ev.get("type")
                if t == "session.started":
                    sess.connected.set()
                    sess.state("listening")
                elif t == "session.output_audio.delta":
                    pcm = sess.gain(base64.b64decode(ev.get("delta", "")))
                    if sess.rate == 8000:
                        pcm = sess.down(pcm)
                    with sess.out_lock:
                        sess.out += pcm
                        sess.out_lock.notify_all()
                elif t == "session.output_transcript.delta":
                    sess.transcript("assistant", ev.get("delta"))
                elif t == "session.input_transcript.delta" and not sess.muted:
                    # the user talks: whatever is still queued for the ears is from before, drop it
                    with sess.out_lock:
                        if len(sess.out) > 0:
                            del sess.out[:]
                    sess.transcript("user", ev.get("delta"))
                    sess.state("hearing")
                elif t == "session.delegation.created":
                    sess.state("thinking")
                elif t == "response.event":
                    inner = ev.get("event") or {}
                    it = inner.get("type")
                    if it == "response.web_search_call.searching":
                        sess.state("searching")
                    elif it == "response.output_item.done":
                        item = inner.get("item") or {}
                        if item.get("type") == "web_search_call":
                            q = (item.get("action") or {}).get("query")
                            if q:
                                sess.log.emit({"t": "searched", "q": q})
                    elif it == "response.completed":
                        resp = inner.get("response") or {}
                        c = store.token_cost(resp.get("model") or backend, resp.get("usage"))
                        c += sum(1 for o in resp.get("output", []) if o.get("type") == "web_search_call") \
                            * store.WEB_SEARCH_CALL
                        backend_cost[0] += c
                elif t == "session.usage.updated":
                    sess.seconds = (ev.get("usage") or {}).get("seconds", sess.seconds)
                elif t in ("session.paused", "session.resumed"):
                    sess.state("paused" if t == "session.paused" else "listening")
                elif t == "error":
                    err = ev.get("error") or {}
                    print("live error:", err, flush=True)
                    if not sess.connected.is_set():
                        sess.log.emit({"t": "error", "s": err.get("message", "語音連線失敗")})
                        break
                elif t == "session.closed":
                    u = (ev.get("usage") or {}).get("seconds")
                    if u:
                        sess.seconds = u
                    break
        except (EOFError, OSError):
            pass
        except Exception:
            traceback.print_exc()
        finally:
            sess.stop("ws")

    rt = threading.Thread(target=reader, daemon=True)
    rt.start()
    if not sess.connected.wait(15):
        sess.stop()
        rt.join(2)
        ws.close()
        store.USAGE.add(backend_cost[0], "live")
        raise RuntimeError("語音服務沒有回應")
    writer = threading.Thread(target=_pace_out, args=(sess,), daemon=True)
    writer.start()
    t_start = time.time()
    # microphone → session
    chunk = sess.rate // 10 * 2  # 100 ms
    buf = bytearray()
    try:
        while not sess.closing:
            data = sess.sock.recv(4096)
            if not data:
                break
            sess.bytes_in += len(data)
            buf += data
            if len(data) >= 2:
                m = array.array("h", data[: len(data) // 2 * 2])
                sess.mic_peak = max(getattr(sess, "mic_peak", 0), max(m), -min(m))
            while len(buf) >= chunk:
                piece = bytes(buf[:chunk])
                del buf[:chunk]
                if sess.muted:
                    # muted here rather than by an API event: the session hears silence, and keeps its timing
                    piece = bytes(len(piece))
                if sess.rate == 8000:
                    piece = sess.up(piece)
                ws.send({"type": "session.input_audio.append", "audio": base64.b64encode(piece).decode()})
    except OSError:
        pass
    took = max(0.1, time.time() - t_start)
    # how the call went, in the journal: the mic's real byte rate shows whether the Sage's rate is the earpiece's
    sys.stderr.write("live %s: rate %d, %.0f s, mic %.0f B/s (expected %d), mic peak %d, voice peak %d\n" % (
        sess.id, sess.rate, took, sess.bytes_in / took, sess.rate * 2, getattr(sess, "mic_peak", 0),
        getattr(sess, "out_peak", 0)))
    sess.stop("mic")
    rt.join(4)
    ws.close()
    writer.join(2)
    store.USAGE.add(backend_cost[0], "live")


def _pace_out(sess):
    """Sends the voice to the Sage at playing speed, at most LEAD seconds ahead, so an interruption drops what
    has not been heard yet instead of a long queue in the pipes."""
    # 0.8 s: the Sage's WiFi delivers in bursts (power save, Bluetooth sharing the chip); 0.25 s ran dry between
    # them and the earpiece got gaps (12/15: "robot voice")
    LEAD = 0.8
    bps = sess.rate * 2
    frame = bps // 50  # 20 ms
    t0, sent = None, 0
    speaking = False
    while not sess.closing:
        with sess.out_lock:
            if not sess.out:
                if speaking and t0 is not None and time.time() - t0 > sent / bps + 0.3:
                    speaking = False
                    t0, sent = None, 0
                    sess.state("listening")
                sess.out_lock.wait(0.1)
                continue
            piece = bytes(sess.out[:frame])
            del sess.out[:frame]
        if t0 is None:
            t0, sent = time.time(), 0
        if not speaking:
            speaking = True
            sess.state("speaking")
        ahead = sent / bps - (time.time() - t0)
        if ahead > LEAD:
            time.sleep(ahead - LEAD)
        try:
            sess.sock.sendall(piece)
        except OSError:
            break
        sent += len(piece)


class Gain:
    """The voice at -9 dB with a soft knee. Earbuds in call mode play near full volume, and their 8 kHz codec (CVSD,
    a delta modulation) distorts loud, steep sound: 12/15 "很大聲、很炸"."""
    G = 0.36

    # and a 250 Hz high-pass: the Sage's call codec is CVSD only (no mSBC, 12/15 diag), and the low end it spends its
    # few bits on makes the voice boomy, "悶在水裡"
    HP = 0.9107  # RC / (RC + dt), fc 250 Hz at 16 kHz

    def __init__(self, sess):
        self.sess = sess
        self.x1 = 0.0
        self.y1 = 0.0

    def __call__(self, pcm):
        a = array.array("h")
        a.frombytes(pcm[: len(pcm) // 2 * 2])
        peak = 0
        x1, y1, hp = self.x1, self.y1, self.HP
        for i in range(len(a)):
            x = a[i]
            y1 = hp * (y1 + x - x1)
            x1 = x
            v = y1 * self.G
            if v > 9000:
                v = 9000 + (v - 9000) * 0.3
            elif v < -9000:
                v = -9000 + (v + 9000) * 0.3
            v = int(v)
            a[i] = v
            if v > peak:
                peak = v
            elif -v > peak:
                peak = -v
        self.x1, self.y1 = x1, y1
        self.sess.out_peak = max(getattr(self.sess, "out_peak", 0), peak)
        return a.tobytes()


class Up2:
    """8 kHz → 16 kHz for the microphone, linear, continuous across pieces."""

    def __init__(self):
        self.last = None

    def __call__(self, pcm):
        a = array.array("h")
        a.frombytes(pcm[: len(pcm) // 2 * 2])
        out = array.array("h", bytes(len(a) * 4))
        prev = a[0] if self.last is None and len(a) else self.last
        for i in range(len(a)):
            v = a[i]
            out[2 * i] = (prev + v) // 2
            out[2 * i + 1] = v
            prev = v
        self.last = prev
        return out.tobytes()


class Down2:
    """16 kHz → 8 kHz for the earpiece: an 11-tap half-band low-pass (3 0 -25 0 150 256 150 0 -25 0 3)/512 before dropping every other
    sample, continuous across pieces. (12/15: averaging pairs per piece let everything above 4 kHz fold back down
    and dropped a sample whenever a piece had an odd length — the voice sounded harsh and robotic.)"""

    def __init__(self):
        self.buf = array.array("h")

    def __call__(self, pcm):
        a = array.array("h")
        a.frombytes(pcm[: len(pcm) // 2 * 2])
        x = self.buf + a
        n = len(x)
        if n < 11:
            self.buf = x
            return b""
        k = (n - 11) // 2 + 1
        out = array.array("h", bytes(k * 2))
        for j in range(k):
            i = 2 * j
            v = (256 * x[i + 5] + 150 * (x[i + 4] + x[i + 6]) - 25 * (x[i + 2] + x[i + 8]) +
                 3 * (x[i] + x[i + 10])) >> 9
            out[j] = 32767 if v > 32767 else (-32768 if v < -32768 else v)
        self.buf = x[2 * k:]
        return out.tobytes()


def _fake_live(sess):
    sess.connected.set()
    sess.state("listening")
    n = 0
    try:
        sess.sock.settimeout(0.5)
        last = time.time()
        while not sess.closing:
            try:
                data = sess.sock.recv(4096)
                if not data:
                    break
                sess.bytes_in += len(data)
            except socket.timeout:
                pass
            if time.time() - last > 3:
                last = time.time()
                n += 1
                sess.transcript("user", "這是第 %d 句測試" % n)
                sess.state("speaking")
                for piece in ["好的，", "我聽到了", "第 %d 句。" % n]:
                    time.sleep(0.3)
                    sess.transcript("assistant", piece)
                sess.sock.sendall(b"\x00\x00" * (sess.rate // 2))
                sess.seconds += 3
                sess.state("listening")
    except OSError:
        pass


# ---------------------------------------------------------------- dictation and recording

def run_dictate(sess):
    sess.state("listening")
    limit = sess.rate * 2 * 300
    try:
        while not sess.closing:
            data = sess.sock.recv(8192)
            if not data:
                break
            sess.bytes_in += len(data)
            if len(sess.pcm) < limit:
                sess.pcm += data
    except OSError:
        pass
    secs = len(sess.pcm) / (sess.rate * 2)
    if secs < 0.4:
        sess.log.emit({"t": "text", "s": ""})
        return
    sess.state("transcribing")
    text = chat.transcribe(chat.wav_bytes(bytes(sess.pcm), sess.rate))
    store.USAGE.add(secs / 60 * store.TRANSCRIBE_PER_MIN, "dictation")
    sess.log.emit({"t": "text", "s": zh_tw(text)})


def run_rec(sess):
    import classnotes
    os.makedirs(os.path.join(store.DATA, "recordings"), exist_ok=True)
    # the rate in the name: a recording cut by a relay restart is picked up by classnotes.resume_pending()
    sess.rec_path = os.path.join(store.DATA, "recordings", "%s.%d.s16" % (sess.id, sess.rate))
    sess.state("recording")
    last = 0
    with open(sess.rec_path, "wb") as f:
        try:
            while not sess.closing:
                data = sess.sock.recv(16384)
                if not data:
                    break
                f.write(data)
                sess.bytes_in += len(data)
                secs = sess.bytes_in // (sess.rate * 2)
                if secs - last >= 5:
                    last = secs
                    sess.log.emit({"t": "rec", "seconds": secs})
        except OSError:
            pass
    secs = sess.bytes_in / (sess.rate * 2)
    if secs < 5:
        os.remove(sess.rec_path)
        sess.log.emit({"t": "error", "s": "錄音太短（%d 秒）" % secs})
        return
    conv = classnotes.start_job(sess.rec_path, "raw:%d" % sess.rate, "藍牙麥克風錄音", started=sess.started)
    sess.conv = conv
    sess.log.emit({"t": "rec_done", "conv": conv["id"], "seconds": int(secs)})


# ---------------------------------------------------------------- audio port

def create(mode, conv_id, rate):
    conv = None
    if mode == "live":
        conv = store.CONVS.get(conv_id) if conv_id else None
        if conv is None:
            conv = store.CONVS.create(kind="voice", title="語音對話")
    return Session(mode, conv, rate)


def handle_audio(sock, addr, token_ok):
    sess = None
    try:
        sock.settimeout(15)
        head = b""
        while b"\n" not in head and len(head) < 300:
            c = sock.recv(1)
            if not c:
                return
            head += c
        parts = head.decode("ascii", "replace").split()
        if len(parts) < 5 or parts[0] != "SCG1" or not token_ok(parts[1]):
            return
        sess = SESSIONS.get(parts[2])
        if not sess or sess.sock is not None:
            return
        rate = int(parts[4]) if parts[4].isdigit() else 16000
        if rate not in (8000, 16000):
            rate = 16000
        sess.rate = rate
        sess.sock = sock
        sock.settimeout(None)
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        err = None
        try:
            if sess.mode == "live":
                run_live(sess)
            elif sess.mode == "dictate":
                run_dictate(sess)
            else:
                run_rec(sess)
        except Exception as e:
            traceback.print_exc()
            err = str(e)[:200]
        sess.end(err)
    finally:
        try:
            sock.close()
        except OSError:
            pass


def serve_audio(host, port, token_ok, allowed):
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((host, port))
    srv.listen(8)

    def loop():
        while True:
            s, addr = srv.accept()
            if not allowed(addr[0]):
                s.close()
                continue
            threading.Thread(target=handle_audio, args=(s, addr, token_ok), daemon=True).start()

    threading.Thread(target=loop, daemon=True).start()
    return srv


def expire_idle():
    """Sessions the Sage created but never connected audio to (start pressed, pipeline failed)."""
    for sid, s in list(SESSIONS.items()):
        if s.sock is None and now() - s.started > 60 and not s.log.closed:
            s.log.emit({"t": "error", "s": "耳機的聲音沒有接上（60 秒）"})
            s.end()
