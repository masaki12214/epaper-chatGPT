"""Lecture recordings → transcript → class notes, as a ChatGPT conversation (kind "class").

Sources: a file uploaded from the phone (DJI Mic 3 WAV, m4a, anything ffmpeg reads) or the Sage's Bluetooth
microphone (raw PCM). The audio is squeezed to 16 kHz mono MP3 in 10-minute parts, each part is transcribed with
gpt-transcribe (the end of the previous part as the prompt, so names and terms carry over), then GPT-6.2 Sol writes
the notes. The transcript stays with the notes (expandable on the Sage) and is the context for follow-up questions."""
import glob
import json
import os
import re
import shutil
import subprocess
import threading
import time
import traceback
from datetime import datetime

import chat
import live
import oai
import store
from store import LOCK, TZ, new_id, now

FAKE = os.environ.get("SCG_FAKE") == "1"
PART_SECONDS = 600
NOTES_MODEL = "gpt-6.2-sol"
JOBS = threading.Semaphore(1)  # one at a time: the Pi 5 has 4 GB

NOTES_PROMPT = """你是使用者的課堂筆記助理。下面是一堂課的錄音逐字稿（語音辨識，可能有錯字或同音字，請依上下文判斷）。請用繁體中文（台灣）整理成可以直接拿來複習的筆記，格式用 Markdown：

## 這堂課在講什麼
兩三句話說明科目、主題和範圍。

## 重點整理
依主題分小標題，條列核心觀念、定義、公式（用 Unicode 寫，例如 x²、√、→，不要用 LaTeX）、例子和老師的解題步驟。

## 老師強調、可能會考
老師特別提醒、重複講、說「這個會考」「要注意」「常錯」的地方。

## 作業和待辦
作業、頁碼、題號、繳交期限、要帶的東西、考試日期。一定要保留原本的頁碼和數字。沒有提到就寫「錄音中沒有提到」。

## 名詞解釋
這堂課出現的專有名詞，一行一個，簡短解釋。

規則：只根據逐字稿，不要編造；聽不清楚的地方標「（聽不清楚）」；不要用表情符號。"""


def _dur(path, fmt):
    if fmt.startswith("raw:"):
        return os.path.getsize(path) / (int(fmt[4:]) * 2)
    try:
        out = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "json", path],
                             capture_output=True, text=True, timeout=60).stdout
        return float(json.loads(out)["format"]["duration"])
    except Exception:
        return 0.0


def start_job(path, fmt, label, started=None, filename=None, remove_source=True):
    """fmt: "file" or "raw:<rate>". Returns the new conversation at once; the work runs in the background."""
    t = datetime.fromtimestamp(started or now(), TZ)
    conv = store.CONVS.create(kind="class", title="課堂筆記 " + t.strftime("%m/%d %H:%M"))
    with LOCK:
        conv["status"] = "processing"
        conv["progress"] = "排隊中"
        conv["source"] = {"label": label, "file": filename, "recorded": started or now()}
        # what resume_pending() needs to start again if the relay restarts before the notes are done
        conv["job"] = {"path": path, "fmt": fmt, "label": label, "started": started or now(),
                       "remove_source": remove_source}
        store.CONVS.save(conv)
    threading.Thread(target=_run, args=(conv, path, fmt, label, t, remove_source), daemon=True).start()
    return conv


def resume_pending():
    """At start: class notes that were being made when the relay stopped start again from their recording, and a
    recording the restart cut short becomes class notes of what was recorded."""
    convs = list(store.CONVS.items.values())
    known = {(c.get("job") or {}).get("path") for c in convs}
    for conv in convs:
        if conv.get("kind") != "class" or conv.get("status") != "processing":
            continue
        job = conv.get("job") or {}
        if job.get("path") and os.path.exists(job["path"]):
            _progress(conv, "Pi 重新啟動，重新整理中")
            t = datetime.fromtimestamp(job.get("started") or now(), TZ)
            threading.Thread(target=_run, args=(conv, job["path"], job.get("fmt", "file"), job.get("label", ""), t,
                                                job.get("remove_source", True)), daemon=True).start()
        else:
            with LOCK:
                conv["status"] = "error"
                conv["progress"] = "失敗：Pi 重新啟動，錄音檔不見了"
                conv["messages"] = [{"id": new_id("m"), "role": "assistant", "ts": now(), "status": "error",
                                     "text": "", "error": "課堂筆記沒有做成：Pi 重新啟動時錄音檔不見了，請重新上傳。"}]
                conv.pop("job", None)
                store.CONVS.save(conv)
    for p in sorted(glob.glob(os.path.join(store.DATA, "recordings", "*.s16"))):
        if p in known:
            continue
        m = re.search(r"\.(\d+)\.s16$", p)
        rate = int(m.group(1)) if m else 16000
        size = os.path.getsize(p)
        if size < rate * 2 * 5:
            os.remove(p)
            continue
        start_job(p, "raw:%d" % rate, "藍牙麥克風錄音（Pi 重新啟動前錄到的部分）",
                  started=os.path.getmtime(p) - size / (rate * 2))
    # an upload the restart cut off half-way never became a job
    for p in glob.glob(os.path.join(store.DATA, "recordings", "upload_*")):
        if p not in known and time.time() - os.path.getmtime(p) > 3600:
            os.remove(p)


def _progress(conv, text):
    with LOCK:
        conv["progress"] = text
        conv["updated"] = now()
        store.CONVS.save(conv)


def _run(conv, path, fmt, label, t, remove_source):
    work = os.path.join(store.DATA, "recordings", conv["id"])
    os.makedirs(work, exist_ok=True)
    try:
        with JOBS:
            secs = _dur(path, fmt)
            _progress(conv, "壓縮音檔（%d 分鐘）" % max(1, round(secs / 60)))
            src = ["-f", "s16le", "-ar", fmt[4:], "-ac", "1", "-i", path] if fmt.startswith("raw:") else ["-i", path]
            cmd = ["nice", "-n", "10", "ffmpeg", "-v", "error", "-y"] + src + [
                "-vn", "-ac", "1", "-ar", "16000", "-af", "highpass=f=80,dynaudnorm",
                "-c:a", "libmp3lame", "-b:a", "40k", "-f", "segment", "-segment_time", str(PART_SECONDS),
                "-reset_timestamps", "1", os.path.join(work, "part_%03d.mp3")]
            p = subprocess.run(cmd, capture_output=True, text=True, timeout=3600)
            parts = sorted(glob.glob(os.path.join(work, "part_*.mp3")))
            if p.returncode != 0 or not parts:
                raise RuntimeError("音檔讀不出來：" + (p.stderr or "")[-300:])
            texts = []
            for i, part in enumerate(parts, 1):
                _progress(conv, "逐字稿 %d / %d" % (i, len(parts)))
                prev = texts[-1][-300:] if texts else ""
                with open(part, "rb") as f:
                    audio = f.read()
                prompt = "以下是台灣課堂的錄音，請用繁體中文（台灣）和全形標點輸出。" + ("前文：" + prev if prev else "")
                for attempt in range(3):
                    try:
                        texts.append(live.zh_tw(chat.transcribe(audio, os.path.basename(part), "audio/mpeg", prompt)))
                        break
                    except oai.OpenAIError as e:
                        if attempt == 2 or (e.status and e.status < 500 and e.status != 429):
                            raise
                        time.sleep(5 * (attempt + 1))
            store.USAGE.add(secs / 60 * store.TRANSCRIBE_PER_MIN, "class")
            transcript = "\n\n".join(x for x in texts if x)
            if len(transcript) < 10:
                raise RuntimeError("錄音裡沒有聽到說話")
            _progress(conv, "整理重點")
            notes = _notes(transcript)
            title = None
            try:
                title = chat.make_title("課堂筆記：" + notes[:800])
            except Exception:
                pass
            mins = max(1, round(secs / 60))
            with LOCK:
                conv["messages"] = [
                    {"id": new_id("m"), "role": "user", "ts": now(), "status": "done",
                     "text": "課堂錄音 · %d 分鐘 · %s · %s" % (mins, t.strftime("%m/%d %H:%M"), label),
                     "recording": {"minutes": mins, "label": label}},
                    {"id": new_id("m"), "role": "assistant", "ts": now(), "status": "done", "model": NOTES_MODEL,
                     "text": notes, "transcript": transcript},
                ]
                conv["context"] = ("The user recorded a lecture (%d minutes, %s). Its automatic transcript follows; "
                                   "it may contain recognition errors. Use it to answer follow-up questions about the "
                                   "class.\n\n<transcript>\n%s\n</transcript>" % (mins, t.strftime("%Y-%m-%d %H:%M"),
                                                                                transcript[:60000]))
                if title:
                    conv["title"] = title
                conv.pop("status", None)
                conv.pop("progress", None)
                conv.pop("job", None)
                conv["updated"] = now()
                store.CONVS.save(conv)
    except Exception as e:
        traceback.print_exc()
        with LOCK:
            conv["status"] = "error"
            conv["progress"] = "失敗：" + str(e)[:200]
            conv["messages"] = [{"id": new_id("m"), "role": "assistant", "ts": now(), "status": "error",
                                 "text": "", "error": "課堂筆記沒有做成：" + str(e)[:300]}]
            conv.pop("job", None)
            store.CONVS.save(conv)
    # done or failed for good: the recording and its pieces go (a restart before this point keeps them for
    # resume_pending)
    if remove_source:
        try:
            os.remove(path)
        except OSError:
            pass
    for f in glob.glob(os.path.join(work, "*.mp3")):
        try:
            os.remove(f)
        except OSError:
            pass
    try:
        os.rmdir(work)
    except OSError:
        pass


def _notes(transcript):
    if FAKE:
        return "## 這堂課在講什麼\n\n測試用的課堂筆記。\n\n## 作業和待辦\n\n- 習作 p.32 第 1–5 題"
    r = oai.post_json("/v1/responses", {
        "model": NOTES_MODEL, "store": False, "reasoning": {"effort": "medium"}, "max_output_tokens": 16000,
        "input": [{"role": "developer", "content": NOTES_PROMPT},
                  {"role": "user", "content": "逐字稿：\n\n" + transcript[:120000]}],
    }, timeout=600)
    store.USAGE.add(store.token_cost(NOTES_MODEL, r.get("usage")), "class")
    return "".join(c.get("text", "") for o in r.get("output", []) if o.get("type") == "message"
                   for c in o.get("content", [])).strip()


def save_upload(rfile, length, name):
    """Streams an upload to disk (the WAV of a 50-minute lecture is ~0.5 GB)."""
    if length <= 0:
        raise ValueError("empty upload")
    if length > 4 * 1024 ** 3:
        raise ValueError("檔案太大（超過 4 GB）")
    free = shutil.disk_usage(store.DATA).free
    if length > free - 2 * 1024 ** 3:
        raise ValueError("Pi 的空間不夠")
    os.makedirs(os.path.join(store.DATA, "recordings"), exist_ok=True)
    ext = os.path.splitext(name or "")[1][:8] or ".bin"
    path = os.path.join(store.DATA, "recordings", "upload_" + new_id("u") + ext)
    left = length
    with open(path, "wb") as f:
        while left > 0:
            chunk = rfile.read(min(1 << 20, left))
            if not chunk:
                break
            f.write(chunk)
            left -= len(chunk)
    if left:
        os.remove(path)
        raise ValueError("上傳中斷")
    return path
