"""OpenAI plumbing for the Sage ChatGPT relay: JSON calls, SSE streams, multipart uploads and a small WebSocket
client (stdlib only, the same as the other services on this Pi)."""
import base64
import http.client
import json
import os
import socket
import ssl
import struct
import threading
import urllib.parse
import uuid

API_HOST = "api.openai.com"
KEY_FILE = os.environ.get("SCG_KEY", os.path.expanduser("~/.config/things-ai/openai.key"))


def api_key():
    with open(KEY_FILE) as f:
        return f.read().strip()


class OpenAIError(Exception):
    def __init__(self, status, message, code=None):
        super().__init__(message)
        self.status = status
        self.code = code


def _conn(timeout):
    return http.client.HTTPSConnection(API_HOST, timeout=timeout, context=ssl.create_default_context())


def _raise_for(resp, body):
    try:
        err = json.loads(body).get("error") or {}
        msg, code = err.get("message") or body[:300], err.get("code")
    except Exception:
        msg, code = body[:300].decode("utf-8", "replace") if isinstance(body, bytes) else str(body)[:300], None
    raise OpenAIError(resp.status, msg, code)


def post_json(path, payload, timeout=120):
    c = _conn(timeout)
    try:
        c.request("POST", path, body=json.dumps(payload).encode(), headers={
            "Authorization": "Bearer " + api_key(), "Content-Type": "application/json"})
        r = c.getresponse()
        body = r.read()
        if r.status >= 300:
            _raise_for(r, body)
        return json.loads(body)
    finally:
        c.close()


def post_bytes(path, payload, timeout=120):
    """POST JSON, return the raw body (audio)."""
    c = _conn(timeout)
    try:
        c.request("POST", path, body=json.dumps(payload).encode(), headers={
            "Authorization": "Bearer " + api_key(), "Content-Type": "application/json"})
        r = c.getresponse()
        body = r.read()
        if r.status >= 300:
            _raise_for(r, body)
        return body
    finally:
        c.close()


def post_multipart(path, fields, files, timeout=300):
    """fields: {name: str}; files: {name: (filename, bytes, mime)}"""
    b = "----scg" + uuid.uuid4().hex
    parts = []
    for k, v in fields.items():
        parts.append(f'--{b}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode())
    for k, (fn, data, mime) in files.items():
        parts.append(f'--{b}\r\nContent-Disposition: form-data; name="{k}"; filename="{fn}"\r\n'
                     f'Content-Type: {mime}\r\n\r\n'.encode() + data + b"\r\n")
    parts.append(f"--{b}--\r\n".encode())
    body = b"".join(parts)
    c = _conn(timeout)
    try:
        c.request("POST", path, body=body, headers={
            "Authorization": "Bearer " + api_key(), "Content-Type": "multipart/form-data; boundary=" + b})
        r = c.getresponse()
        data = r.read()
        if r.status >= 300:
            _raise_for(r, data)
        return json.loads(data)
    finally:
        c.close()


class SSE:
    """POST a streaming request; iterate (event, data_dict). close() aborts."""

    def __init__(self, path, payload, timeout=300):
        self.c = _conn(timeout)
        self.c.request("POST", path, body=json.dumps(payload).encode(), headers={
            "Authorization": "Bearer " + api_key(), "Content-Type": "application/json",
            "Accept": "text/event-stream"})
        self.r = self.c.getresponse()
        if self.r.status >= 300:
            body = self.r.read()
            self.c.close()
            _raise_for(self.r, body)
        self.closed = False

    def __iter__(self):
        event, data = None, []
        while True:
            try:
                line = self.r.readline()
            except (OSError, ValueError, http.client.HTTPException):
                if self.closed:
                    return
                raise
            if not line:
                return
            line = line.decode("utf-8", "replace").rstrip("\r\n")
            if line == "":
                if data:
                    raw = "\n".join(data)
                    data = []
                    if raw == "[DONE]":
                        return
                    try:
                        d = json.loads(raw)
                    except ValueError:
                        continue
                    yield event or d.get("type"), d
                event = None
                continue
            if line.startswith("event:"):
                event = line[6:].strip()
            elif line.startswith("data:"):
                data.append(line[5:].lstrip())

    def close(self):
        self.closed = True
        try:
            self.c.sock and self.c.sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        try:
            self.c.close()
        except OSError:
            pass


def _mask(data, mask):
    n = len(data)
    if n == 0:
        return b""
    m = (mask * (n // 4 + 1))[:n]
    return (int.from_bytes(data, "big") ^ int.from_bytes(m, "big")).to_bytes(n, "big")


class WebSocket:
    """Minimal RFC 6455 client over TLS."""

    def __init__(self, url, headers=None, timeout=20):
        u = urllib.parse.urlparse(url)
        host, port = u.hostname, u.port or 443
        raw = socket.create_connection((host, port), timeout=timeout)
        self.s = ssl.create_default_context().wrap_socket(raw, server_hostname=host)
        key = base64.b64encode(os.urandom(16)).decode()
        path = u.path + ("?" + u.query if u.query else "")
        lines = [f"GET {path} HTTP/1.1", f"Host: {host}", "Upgrade: websocket", "Connection: Upgrade",
                 f"Sec-WebSocket-Key: {key}", "Sec-WebSocket-Version: 13"]
        for k, v in (headers or {}).items():
            lines.append(f"{k}: {v}")
        self.s.sendall(("\r\n".join(lines) + "\r\n\r\n").encode())
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = self.s.recv(4096)
            if not chunk:
                raise OpenAIError(0, "websocket: connection closed during handshake")
            buf += chunk
        head, rest = buf.split(b"\r\n\r\n", 1)
        status = head.split(b"\r\n", 1)[0]
        if b" 101" not in status:
            # read whatever error body is there
            self.s.settimeout(2)
            try:
                rest += self.s.recv(8192)
            except OSError:
                pass
            raise OpenAIError(0, "websocket: " + (status + b" " + rest[:600]).decode("utf-8", "replace"))
        self.buf = bytearray(rest)
        self.wlock = threading.Lock()
        self.closed = False
        self.s.settimeout(None)

    def send(self, obj):
        data = json.dumps(obj).encode() if not isinstance(obj, (bytes, bytearray)) else bytes(obj)
        self._frame(0x1, data)

    def _frame(self, opcode, data):
        hdr = bytearray([0x80 | opcode])
        n = len(data)
        if n < 126:
            hdr.append(0x80 | n)
        elif n < 65536:
            hdr.append(0x80 | 126)
            hdr += struct.pack(">H", n)
        else:
            hdr.append(0x80 | 127)
            hdr += struct.pack(">Q", n)
        mask = os.urandom(4)
        hdr += mask
        with self.wlock:
            self.s.sendall(bytes(hdr) + _mask(data, mask))

    def _read(self, n):
        while len(self.buf) < n:
            chunk = self.s.recv(65536)
            if not chunk:
                raise EOFError("websocket closed")
            self.buf += chunk
        out = bytes(self.buf[:n])
        del self.buf[:n]
        return out

    def recv(self):
        """Next text message as a dict (None when the server closed)."""
        message = bytearray()
        while True:
            b1, b2 = self._read(2)
            fin, opcode = b1 & 0x80, b1 & 0x0F
            n = b2 & 0x7F
            if n == 126:
                n = struct.unpack(">H", self._read(2))[0]
            elif n == 127:
                n = struct.unpack(">Q", self._read(8))[0]
            mask = self._read(4) if b2 & 0x80 else None
            payload = self._read(n)
            if mask:
                payload = _mask(payload, mask)
            if opcode == 0x9:  # ping
                self._frame(0xA, payload)
                continue
            if opcode == 0xA:
                continue
            if opcode == 0x8:
                self.closed = True
                return None
            message += payload
            if fin:
                try:
                    return json.loads(message.decode("utf-8"))
                except ValueError:
                    message = bytearray()
                    continue

    def close(self):
        if self.closed:
            try:
                self.s.close()
            except OSError:
                pass
            return
        self.closed = True
        try:
            self._frame(0x8, b"\x03\xe8")
        except OSError:
            pass
        try:
            self.s.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        try:
            self.s.close()
        except OSError:
            pass
