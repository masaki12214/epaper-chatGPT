"""Pictures in the chat: the image_gen tool hands the job to imggen (Pi 5 :8590, its daily cap and album), waits for
it, and the Sage fetches a grayscale JPEG sized to its screen from /api/img."""
import io
import json
import os
import re
import secrets
import time
import urllib.error
import urllib.request

import store

IMGGEN = os.environ.get("SCG_IMGGEN", "http://127.0.0.1:8590")
FAKE = os.environ.get("SCG_FAKE") == "1"
DIR = os.path.join(store.DATA, "img")
ID_RE = re.compile(r"[0-9a-f]{12}")
SHAPES = {"square": "1024x1024", "landscape": "1536x1024", "portrait": "1024x1536"}
WAIT_S = 240

TOOL = {
    "type": "function", "name": "image_gen",
    "description": "Make a picture for the user, or change one made earlier in this conversation. The picture appears "
                   "in the chat as soon as it is ready.",
    "parameters": {
        "type": "object", "additionalProperties": False, "required": ["prompt", "edit", "shape"],
        "properties": {
            "prompt": {"type": "string",
                       "description": "What to draw: subject, setting, style, composition, and any text that must "
                                      "appear in the picture (quoted exactly). When editing: the change to make and "
                                      "what must stay the same."},
            "edit": {"type": ["string", "null"],
                     "description": "To change an earlier picture: its id, e.g. img:1217a1b2c3d4. null for a new one."},
            "shape": {"type": "string", "enum": ["square", "landscape", "portrait"],
                      "description": "Ignored when editing (the edit keeps the original's shape)."},
        },
    },
    "strict": True,
}


def _call(method, path, body=None, timeout=20):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(IMGGEN + path, data=data, method=method,
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read() or b"{}")
        except Exception:
            return e.code, {"error": str(e)}


def _size(s):
    m = re.match(r"(\d+)x(\d+)$", s or "")
    return (int(m.group(1)), int(m.group(2))) if m else (1024, 1024)


def _fake_image(prompt, size):
    """A test card instead of a real picture (SCG_FAKE=1): no OpenAI, no imggen."""
    from PIL import Image, ImageDraw
    w, h = _size(size)
    jid = "ff" + secrets.token_hex(5)
    im = Image.new("RGB", (w, h), (235, 225, 205))
    d = ImageDraw.Draw(im)
    for i in range(0, w + h, 64):
        d.line([(i, 0), (i - h, h)], fill=(120, 140, 170), width=10)
    d.ellipse([w * 0.3, h * 0.3, w * 0.7, h * 0.7], fill=(200, 60, 60), outline=(20, 20, 20), width=12)
    d.rectangle([0, 0, w - 1, h - 1], outline=(0, 0, 0), width=16)
    os.makedirs(DIR, exist_ok=True)
    im.save(os.path.join(DIR, "src_%s.png" % jid))
    time.sleep(3)
    return jid


def generate(conv, asst, call_id, args, log, budget_left):
    """Runs one image_gen call. Adds the picture to asst["images"] (and the Sage sees it through log events).
    Returns (text for the model, cost in US$)."""
    prompt = (args.get("prompt") or "").strip()
    edit = (args.get("edit") or "").strip()
    shape = args.get("shape") if args.get("shape") in SHAPES else "square"
    if not prompt:
        return "No prompt was given; nothing was made.", 0.0
    img = {"state": "running", "prompt": prompt[:400], "call_id": call_id,
           "args": {"prompt": prompt, "edit": edit or None, "shape": shape}}
    asst.setdefault("images", []).append(img)
    idx = len(asst["images"]) - 1
    img["shape"] = None if edit else shape
    log.emit({"t": "image", "s": "running", "i": idx, "edit": bool(edit), "shape": img["shape"]})

    def fail(msg, for_model):
        img["state"], img["error"] = "error", msg
        log.emit({"t": "image", "s": "error", "i": idx, "error": msg})
        return for_model, 0.0

    if budget_left() <= 0:
        return fail("今天的花費上限用完了", "Not made: today's spending limit in this app is used up. Tell the user "
                                        "(Settings → 用量 raises it).")
    src = None
    if edit:
        src = edit.split(":")[-1].strip()
        if not ID_RE.fullmatch(src):
            return fail("找不到要改的那張圖", "Not made: '%s' is not an image id from this conversation." % edit)
    if FAKE:
        size = SHAPES[shape]
        jid = _fake_image(prompt, size)
        img.update(state="done", id=jid, w=_size(size)[0], h=_size(size)[1], cost=0.0)
        log.emit({"t": "image", "s": "done", "i": idx, "id": jid, "w": img["w"], "h": img["h"]})
        return "The picture is ready and shown to the user (id img:%s)." % jid, 0.0

    body = {"prompt": prompt, "quality": "medium", "partial_images": 0, "source": "sage",
            "conv": "sage-" + re.sub(r"[^A-Za-z0-9_-]", "", conv.get("id", "")),
            "idem": "sage:%s:%s" % (asst["id"], call_id)}
    if src:
        body["images"] = ["imggen:" + src]
    else:
        body["size"] = SHAPES[shape]
    status, job = _call("POST", "/jobs", body)
    if status == 429:
        return fail("今天的生圖上限到了", "Not made: the daily picture limit (US$1 or 30 pictures, shared with the "
                                      "user's other apps) is reached. Tell the user to try again tomorrow.")
    if status not in (200, 201, 202) or not job.get("id"):
        err = str(job.get("error") or status)[:200]
        print("imggen create failed:", status, err, flush=True)
        if src and status == 400:
            return fail("找不到要改的那張圖", "Not made: that earlier picture could not be found (%s)." % err)
        return fail("生圖服務沒有回應", "Not made: the picture service failed (%s). Tell the user briefly." % err)
    jid = job["id"]
    img["id"] = jid
    t0 = time.time()
    while job.get("status") in ("queued", "running"):
        if log.cancel:
            return fail("已停止", "Stopped by the user.")
        if time.time() - t0 > WAIT_S:
            return fail("生圖太久，沒有等到", "Not made: it took too long. Tell the user to try again.")
        time.sleep(1.5)
        try:
            status, j = _call("GET", "/jobs/" + jid)
            if status == 200:
                job = j
        except Exception as e:  # imggen restarting: it picks the job up again by itself
            print("imggen poll:", e, flush=True)
    if job.get("status") != "done" or not job.get("images"):
        err = (job.get("error") or "").strip()
        kind = job.get("error_kind") or ""
        if kind == "moderation_blocked":
            return fail("這張圖被 OpenAI 擋下來了", "Not made: OpenAI's safety system refused this picture. Tell the "
                                              "user plainly; you may suggest a different idea.")
        return fail("生圖失敗", "Not made: %s. Tell the user briefly." % (err[:200] or "unknown error"))
    w, h = _size(job.get("size"))
    cost = float(job.get("cost_usd") or job.get("estimate_usd") or 0)
    img.update(state="done", w=w, h=h, cost=round(cost, 5))
    log.emit({"t": "image", "s": "done", "i": idx, "id": jid, "w": w, "h": h})
    return ("The picture is ready and shown to the user (id img:%s). Don't describe it or repeat the id; one short "
            "line is enough, or nothing." % jid), cost


def finish(asst):
    """A picture still marked running when the reply ends did not finish."""
    for img in asst.get("images") or []:
        if img.get("state") == "running":
            img["state"], img["error"] = "error", img.get("error") or "沒有完成"


def history_items(m):
    """The image_gen calls of an earlier reply, as input items for the model (call, then its result)."""
    out = []
    for k, img in enumerate(m.get("images") or []):
        if img.get("state") not in ("done", "error"):
            continue
        cid = img.get("call_id") or "call_img_%s_%d" % (m.get("id", "x"), k)
        args = img.get("args") or {"prompt": img.get("prompt", ""), "edit": None, "shape": "square"}
        if img["state"] == "done":
            res = "The picture is ready and shown to the user (id img:%s)." % img.get("id")
        else:
            res = "Not made: %s." % (img.get("error") or "failed")
        out.append({"type": "function_call", "call_id": cid, "name": "image_gen",
                    "arguments": json.dumps(args, ensure_ascii=False)})
        out.append({"type": "function_call_output", "call_id": cid, "output": res})
    return out


def jpeg(jid, width):
    """The picture as a grayscale JPEG `width` pixels wide (cached). Returns bytes or None."""
    if not ID_RE.fullmatch(jid or ""):
        return None
    width = max(200, min(1600, int(width or 1000)))
    os.makedirs(DIR, exist_ok=True)
    path = os.path.join(DIR, "%s_%d.jpg" % (jid, width))
    if os.path.exists(path):
        with open(path, "rb") as f:
            return f.read()
    src = os.path.join(DIR, "src_%s.png" % jid)
    if os.path.exists(src):
        with open(src, "rb") as f:
            raw = f.read()
    else:
        try:
            with urllib.request.urlopen("%s/img/%s/0.png" % (IMGGEN, jid), timeout=30) as r:
                raw = r.read()
        except Exception as e:
            print("imggen fetch %s: %s" % (jid, e), flush=True)
            return None
    from PIL import Image
    im = Image.open(io.BytesIO(raw)).convert("L")
    h = max(1, round(im.height * width / im.width))
    im = im.resize((width, h), Image.LANCZOS)
    buf = io.BytesIO()
    im.save(buf, "JPEG", quality=85, optimize=True)
    data = buf.getvalue()
    with open(path + ".tmp", "wb") as f:
        f.write(data)
    os.replace(path + ".tmp", path)
    return data
