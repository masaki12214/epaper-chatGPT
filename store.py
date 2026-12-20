"""Conversations, memory, settings and spending, kept as JSON files under data/ (written atomically)."""
import glob
import json
import os
import secrets
import threading
import time
from datetime import datetime, timedelta, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.environ.get("SCG_DATA", os.path.join(HERE, "data"))
TZ = timezone(timedelta(hours=8))
LOCK = threading.RLock()

# Chat models offered in the picker. price = (input, cached input, output, 30-min cache write) $ per 1M tokens,
# from developers.openai.com/api/docs/pricing (read 2026-12-14).
MODELS = {
    "gpt-6.2-sol": {"name": "GPT-6.2 Sol", "fast": "low", "think": "high", "price": (2.00, 0.10, 10.00, 2.50)},
    "gpt-6-luna": {"name": "GPT-6 Luna", "fast": "none", "think": "medium", "price": (0.10, 0.01, 0.50, 0.125)},
}
DEFAULT_MODEL = "gpt-6.2-sol"
HELPER_MODEL = "gpt-6-luna"  # titles, memory edits, Gemini import parsing
WEB_SEARCH_CALL = 0.01  # $ per call
TRANSCRIBE_PER_MIN = 0.0045  # gpt-transcribe
LIVE_PER_MIN = 0.05  # gpt-live-1.1 active
TTS_PER_MIN = 0.015  # gpt-4o-mini-tts, estimate

DEFAULT_SETTINGS = {
    "model": DEFAULT_MODEL,
    "think": False,
    "personality": "default",
    "verbosity": 4,
    "nickname": "",
    "occupation": "",
    "about": "",
    "traits": "",
    "custom_enabled": True,
    "memory_enabled": True,
    "voice": "marin",
    "live_backend": "gpt-6-luna",
    "tts_voice": "marin",
    "daily_budget": 2.0,
    "book_title": "國文　第五冊",
    "book_hide_questions": False,
}


def now():
    return time.time()


def today():
    return datetime.now(TZ).strftime("%Y-%m-%d")


def new_id(prefix):
    return prefix + "_" + secrets.token_hex(6)


def _path(*parts):
    return os.path.join(DATA, *parts)


def write_json(path, obj):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(obj, f, ensure_ascii=False, separators=(",", ":"))
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def read_json(path, default):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


class Convs:
    def __init__(self):
        self.items = {}
        for p in glob.glob(_path("convs", "*.json")):
            c = read_json(p, None)
            if c and c.get("id"):
                # a reply that was being written when the relay stopped is kept as far as it got
                for m in c.get("messages", []):
                    if m.get("status") == "streaming":
                        m["status"] = "stopped"
                self.items[c["id"]] = c

    def save(self, c):
        c["updated"] = c.get("updated") or now()
        write_json(_path("convs", c["id"] + ".json"), c)

    def get(self, cid):
        return self.items.get(cid)

    def create(self, kind="chat", title="新交談", model=None):
        c = {"id": new_id("c"), "title": title, "created": now(), "updated": now(), "kind": kind,
             "pinned": False, "model": model, "messages": []}
        with LOCK:
            self.items[c["id"]] = c
            self.save(c)
        return c

    def delete(self, cid):
        with LOCK:
            self.items.pop(cid, None)
            try:
                os.remove(_path("convs", cid + ".json"))
            except OSError:
                pass

    def summary(self, c):
        last = ""
        for m in reversed(c.get("messages", [])):
            if m.get("text"):
                last = m["text"][:80]
                break
        return {"id": c["id"], "title": c.get("title") or "新交談", "updated": c.get("updated", 0),
                "created": c.get("created", 0), "kind": c.get("kind", "chat"), "pinned": c.get("pinned", False),
                "status": c.get("status"), "progress": c.get("progress"), "n": len(c.get("messages", [])),
                "last": last}

    def list(self):
        with LOCK:
            out = [self.summary(c) for c in self.items.values()]
        out.sort(key=lambda s: (not s["pinned"], -s["updated"]))
        return out


class Memory:
    def __init__(self):
        self.path = _path("memory.json")
        self.data = read_json(self.path, {"items": []})

    def save(self):
        write_json(self.path, self.data)

    def items(self):
        return list(self.data.get("items", []))

    def add(self, text, source="chat"):
        with LOCK:
            item = {"id": new_id("mem"), "text": text.strip(), "ts": now(), "source": source}
            self.data.setdefault("items", []).append(item)
            self.save()
            return item

    def delete(self, mid):
        with LOCK:
            before = len(self.data.get("items", []))
            self.data["items"] = [m for m in self.data.get("items", []) if m["id"] != mid]
            self.save()
            return len(self.data["items"]) != before

    def update(self, mid, text):
        with LOCK:
            for m in self.data.get("items", []):
                if m["id"] == mid:
                    m["text"] = text.strip()
                    m["ts"] = now()
                    self.save()
                    return True
        return False

    def clear(self):
        with LOCK:
            self.data["items"] = []
            self.save()

    def context(self):
        items = self.items()
        if not items:
            return ""
        lines = ["", "# Model Set Context", ""]
        for i, m in enumerate(items, 1):
            d = datetime.fromtimestamp(m.get("ts", now()), TZ).strftime("%Y-%m-%d")
            lines.append(f"{i}. [{d}]. {m['text']}")
        return "\n".join(lines) + "\n"


class Settings:
    def __init__(self):
        self.path = _path("settings.json")
        self.data = dict(DEFAULT_SETTINGS)
        self.data.update(read_json(self.path, {}))

    def get(self, k):
        return self.data.get(k, DEFAULT_SETTINGS.get(k))

    def update(self, changes):
        with LOCK:
            for k, v in changes.items():
                if k not in DEFAULT_SETTINGS:
                    continue
                d = DEFAULT_SETTINGS[k]
                if isinstance(d, bool):
                    v = bool(v)
                elif isinstance(d, (int, float)) and not isinstance(d, bool):
                    try:
                        v = type(d)(v)
                    except (TypeError, ValueError):
                        continue
                elif isinstance(d, str):
                    v = str(v)[:4000]
                if k == "model" and v not in MODELS:
                    continue
                self.data[k] = v
            write_json(self.path, self.data)
        return dict(self.data)


class Usage:
    """Money spent per day (Taipei time), kept for 60 days."""

    def __init__(self):
        self.path = _path("usage.json")
        self.data = read_json(self.path, {})

    def add(self, dollars, what):
        if dollars <= 0:
            return
        with LOCK:
            d = self.data.setdefault(today(), {"total": 0.0, "by": {}})
            d["total"] = round(d["total"] + dollars, 6)
            d["by"][what] = round(d["by"].get(what, 0.0) + dollars, 6)
            for k in sorted(self.data)[:-60]:
                del self.data[k]
            write_json(self.path, self.data)

    def today_total(self):
        return self.data.get(today(), {}).get("total", 0.0)

    def summary(self):
        days = sorted(self.data)[-14:]
        return {"today": round(self.today_total(), 4),
                "days": [{"day": k, "total": round(self.data[k]["total"], 4), "by": self.data[k]["by"]} for k in days],
                "month": round(sum(v["total"] for k, v in self.data.items() if k[:7] == today()[:7]), 4)}


def token_cost(model, usage):
    price = MODELS.get(model, {}).get("price")
    if not price or not usage:
        return 0.0
    pin, pcached, pout, pwrite = price
    inp = usage.get("input_tokens", 0)
    det = usage.get("input_tokens_details") or {}
    cached = det.get("cached_tokens", 0) or 0
    write = det.get("cache_write_tokens", 0) or 0
    plain = max(0, inp - cached - write)
    out = usage.get("output_tokens", 0)
    return (plain * pin + cached * pcached + write * pwrite + out * pout) / 1e6


CONVS = None
MEMORY = None
SETTINGS = None
USAGE = None


def load():
    global CONVS, MEMORY, SETTINGS, USAGE
    os.makedirs(_path("convs"), exist_ok=True)
    os.makedirs(_path("recordings"), exist_ok=True)
    CONVS, MEMORY, SETTINGS, USAGE = Convs(), Memory(), Settings(), Usage()
