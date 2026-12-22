#!/usr/bin/env python3
"""Send one voice-remote phrase to Lyrion Intelligence.

The plugin starts this process only when voice transfer is turned on.
It stays off by default, so another program can keep reading the remote.

The ingest token is read from the environment, a private 0600 file, or
stdin. It is never taken from the command line and never written to the log.
"""

import base64
import json
import os
import select
import signal
import struct
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

DEFAULT_URL = "http://127.0.0.1:9000/plugins/Intelligence/ingest"
PID_PATH = "/tmp/lyrion-bt-voice.pid"
CONFIG_PATH = "/tmp/lyrion-bt-voice.json"
TOKEN_PATH = "/tmp/lyrion-bt-voice.token"
VOICE_USAGE = 0x221
TAIL_S = 0.2
MIN_SAMPLES = 1600
MAX_PCM_BYTES = 600000
STEP = [
    7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41,
    45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143, 157, 173, 190, 209,
    230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876,
    963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024,
    3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493,
    10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086,
    29794, 32767,
]
INDEX = [-1, -1, -1, -1, 2, 4, 6, 8]


def decode_adpcm(frame):
    """HID report 3: IMA-ADPCM, low nibble first, to 16 kHz mono samples.

    Bytes are report id, a big-endian predictor, a step index, then 128
    bytes (256 samples). Anything else is not an audio frame.
    """
    if not frame or len(frame) < 132 or frame[0] != 3:
        return []
    pred = struct.unpack(">h", frame[1:3])[0]
    index = frame[3] if frame[3] <= 88 else 88
    samples = []
    for byte in frame[4:132]:
        for nibble in (byte & 15, byte >> 4):
            step = STEP[index]
            diff = step >> 3
            if nibble & 1:
                diff += step >> 2
            if nibble & 2:
                diff += step >> 1
            if nibble & 4:
                diff += step
            pred = pred - diff if nibble & 8 else pred + diff
            if pred < -32768:
                pred = -32768
            elif pred > 32767:
                pred = 32767
            index += INDEX[nibble & 7]
            if index < 0:
                index = 0
            elif index > 88:
                index = 88
            samples.append(pred)
    return samples


def pcm_s16le(samples):
    """Little-endian signed 16-bit mono PCM, the form Intelligence wraps as WAV."""
    return b"".join(struct.pack("<h", int(sample)) for sample in samples)


def new_capture():
    return {"armed": False, "released": None, "samples": []}


def push_report(state, data, now, tail=TAIL_S):
    """Fold one HID report into a phrase. A finished phrase is returned once.

    Report 1 usage 0x221 arms the microphone and drops the previous phrase
    when a new press starts. Usage 0 releases it. Report 3 is audio, including
    the short tail after the release.
    """
    finished = None
    if state["armed"] and state["released"] is not None and now - state["released"] > tail:
        finished = list(state["samples"])
        state.clear()
        state.update(new_capture())
    if not data:
        return finished
    kind = data[0]
    if kind == 1 and len(data) >= 3:
        usage = data[1] | (data[2] << 8)
        if usage == VOICE_USAGE:
            if finished is None and state["armed"] and state["samples"]:
                finished = list(state["samples"])
            state["armed"] = True
            state["released"] = None
            state["samples"] = []
        elif usage == 0 and state["armed"] and state["released"] is None:
            state["released"] = now
    elif kind == 3 and state["armed"]:
        if state["released"] is None or now - state["released"] <= tail:
            state["samples"].extend(decode_adpcm(data))
    return finished


def poll_capture(state, now, tail=TAIL_S):
    """Return the phrase once the release tail has elapsed."""
    if state["armed"] and state["released"] is not None and now - state["released"] > tail:
        samples = list(state["samples"])
        state.clear()
        state.update(new_capture())
        return samples
    return None


def redact(text, secret):
    """Hide a token, including its percent-encoded form. A short secret is left as-is."""
    text = "" if text is None else str(text)
    secret = "" if secret is None else str(secret)
    if len(secret) < 8:
        return text
    text = text.replace(secret, "***")
    quoted = urllib.parse.quote(secret, safe="")
    if quoted and quoted != secret:
        text = text.replace(quoted, "***")
    return text


def token_from_sources(env_value="", file_text="", stdin_text=""):
    """First non-empty token: environment, then the private file, then stdin."""
    for raw in (env_value, file_text, stdin_text):
        text = "" if raw is None else str(raw).strip()
        if text:
            return text
    return ""


def read_text(path):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            return handle.read()
    except OSError:
        return ""


def read_private_token(path):
    """Token text from a file only the owner can read. Anything looser is ignored."""
    try:
        info = os.stat(path)
    except OSError:
        return ""
    if info.st_mode & 0o077:
        print("voice token file is not private", flush=True)
        return ""
    return read_text(path).strip()


def url_allowed(url):
    text = "" if url is None else str(url).strip()
    lowered = text.lower()
    if not (lowered.startswith("http://") or lowered.startswith("https://")):
        return False
    if any(mark in text for mark in (" ", "\n", "\r", "?", "#")):
        return False
    rest = text.split("://", 1)[1]
    host = rest.split("/", 1)[0].split("?", 1)[0].split("#", 1)[0]
    if not host or "@" in host:
        return False
    return True


def load_config_text(text):
    """URL and remote-to-player map. A token in the file is ignored."""
    try:
        data = json.loads(text or "{}")
    except json.JSONDecodeError:
        data = {}
    if not isinstance(data, dict):
        data = {}
    url = str(data.get("url") or DEFAULT_URL).strip() or DEFAULT_URL
    players = data.get("players") if isinstance(data.get("players"), dict) else {}
    clean = {}
    for mac, player in players.items():
        mac_text = str(mac or "").strip().upper()
        player_text = str(player or "").strip()
        if mac_text and player_text:
            clean[mac_text] = player_text
    return {"url": url, "players": clean}


def load_config_file(path):
    return load_config_text(read_text(path))


def build_ingest_form(token, player, pcm, destination="intelligence"):
    """Form body for plugins/Intelligence/ingest. PCM is raw s16le, not a WAV."""
    fields = [
        ("token", "" if token is None else str(token)),
        ("destination", destination or "intelligence"),
        ("pcm", "1"),
        ("player", "" if player is None else str(player)),
        ("audio_base64", base64.b64encode(pcm or b"").decode("ascii")),
    ]
    body = urllib.parse.urlencode(fields).encode("ascii")
    return "application/x-www-form-urlencoded", body


def build_request(url, token, player, pcm, destination="intelligence"):
    content_type, body = build_ingest_form(token, player, pcm, destination)
    request = urllib.request.Request(url, data=body, method="POST")
    request.add_header("Content-Type", content_type)
    return request


def response_view(status, body, secret=""):
    """Public result of an ingest reply. The token is not copied out."""
    if isinstance(body, bytes):
        text = body.decode("utf-8", "replace")
    else:
        text = "" if body is None else str(body)
    view = {"status": int(status or 0), "ok": 0, "error": ""}
    try:
        data = json.loads(text) if text.strip() else {}
    except json.JSONDecodeError:
        data = {}
    if not isinstance(data, dict):
        view["error"] = "bad_response"
        return view
    view["ok"] = 1 if data.get("ok") in (1, True, "1") else 0
    view["error"] = redact(str(data.get("error") or ""), secret)
    detail = data.get("status") or ""
    if detail:
        view["detail"] = redact(str(detail), secret)
    return view


def log_ingest(player, view, secret=""):
    """One log line. The address query string and the token stay out of it."""
    line = "voice post destination=intelligence player=%s status=%s ok=%s error=%s" % (
        player or "",
        view.get("status", ""),
        view.get("ok", 0),
        view.get("error") or "",
    )
    return redact(line, secret)


def post_pcm(url, token, player, pcm, opener=None, timeout=20):
    """POST one clip. The returned dict never contains the token."""
    if not url_allowed(url):
        return {"status": 0, "ok": 0, "error": "bad_url"}
    request = build_request(url, token, player, pcm)
    open_fn = opener or urllib.request.urlopen
    try:
        with open_fn(request, timeout=timeout) as response:
            status = getattr(response, "status", None) or response.getcode()
            raw = response.read(8000)
    except urllib.error.HTTPError as err:
        status = err.code
        raw = err.read(8000) if err.fp else b""
    view = response_view(status, raw, token)
    return view


def clip_pcm(samples):
    """s16le bytes, trimmed so the base64 form stays inside the ingest limit."""
    pcm = pcm_s16le(samples or [])
    if len(pcm) > MAX_PCM_BYTES:
        pcm = pcm[:MAX_PCM_BYTES]
        if len(pcm) % 2:
            pcm = pcm[:-1]
    return pcm


def deliver(url, player, samples, token, opener=None):
    """Decide whether a phrase can be posted, then post it. Logs stay redacted."""
    if not url_allowed(url):
        print("voice url refused", flush=True)
        return {"status": 0, "ok": 0, "error": "bad_url"}
    if not player:
        print("voice remote unbound", flush=True)
        return {"status": 0, "ok": 0, "error": "unbound"}
    if not token:
        print("voice token missing", flush=True)
        return {"status": 0, "ok": 0, "error": "missing_token"}
    if not samples or len(samples) < MIN_SAMPLES:
        print("voice short", flush=True)
        return {"status": 0, "ok": 0, "error": "short"}
    pcm = clip_pcm(samples)
    try:
        view = post_pcm(url, token, player, pcm, opener=opener)
    except Exception as err:
        print(redact("voice post failed: %s" % err, token), flush=True)
        return {"status": 0, "ok": 0, "error": "post_failed"}
    print(log_ingest(player, view, token), flush=True)
    return view


def find_hid(mac, root="/sys/class/hidraw"):
    """hidraw node whose uevent HID_UNIQ matches this remote, or None."""
    want = str(mac or "").strip().lower()
    if not want or not os.path.isdir(root):
        return None
    try:
        names = os.listdir(root)
    except OSError:
        return None
    needle = "hid_uniq=%s" % want
    for name in names:
        path = os.path.join(root, name, "device", "uevent")
        try:
            with open(path, encoding="utf-8", errors="replace") as handle:
                text = handle.read()
        except OSError:
            continue
        if needle in text.lower():
            return os.path.join("/dev", name)
    return None


def write_pid(path):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.write(fd, ("%s\n" % os.getpid()).encode("ascii"))
    finally:
        os.close(fd)


def remove_pid(path):
    try:
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
    except OSError:
        return
    if text.strip() != str(os.getpid()):
        return
    try:
        os.unlink(path)
    except OSError:
        pass


def _send_phrase(url, player, samples, token_path, stdin_token, opener):
    token = token_from_sources(
        os.environ.get("BT_VOICE_TOKEN", ""),
        read_private_token(token_path),
        stdin_token,
    )
    deliver(url, player, samples, token, opener=opener)


def serve(stop, config_path=CONFIG_PATH, token_path=TOKEN_PATH, stdin_token="", opener=None, hid_root="/sys/class/hidraw"):
    """Read linked remotes until stop() is true. Missing radios are retried."""
    opened = {}
    try:
        while not stop():
            config = load_config_file(config_path)
            wanted = {}
            if url_allowed(config["url"]):
                for mac, player in config["players"].items():
                    node = find_hid(mac, hid_root)
                    if node:
                        wanted[node] = (mac, player)
            for node in list(opened):
                if node not in wanted:
                    os.close(opened[node][0])
                    del opened[node]
            for node, (mac, player) in wanted.items():
                if node in opened:
                    fd, _mac, _player, state = opened[node]
                    opened[node] = (fd, mac, player, state)
                    continue
                try:
                    fd = os.open(node, os.O_RDONLY | os.O_NONBLOCK)
                except OSError:
                    print("voice hid open failed", flush=True)
                    continue
                opened[node] = (fd, mac, player, new_capture())
            if not opened:
                time.sleep(1.0)
                continue
            fds = [item[0] for item in opened.values()]
            try:
                ready, _, _ = select.select(fds, [], [], TAIL_S)
            except (InterruptedError, ValueError):
                ready = []
            now = time.monotonic()
            by_fd = {item[0]: node for node, item in opened.items()}
            for fd in ready:
                node = by_fd.get(fd)
                if node is None or node not in opened:
                    continue
                try:
                    data = os.read(fd, 4096)
                except BlockingIOError:
                    continue
                except OSError:
                    os.close(fd)
                    del opened[node]
                    continue
                if not data:
                    os.close(fd)
                    del opened[node]
                    continue
                _fd, mac, player, state = opened[node]
                done = push_report(state, data, now)
                if done is not None:
                    _send_phrase(config["url"], player, done, token_path, stdin_token, opener)
            for node, (fd, mac, player, state) in list(opened.items()):
                done = poll_capture(state, now)
                if done is not None:
                    _send_phrase(config["url"], player, done, token_path, stdin_token, opener)
    finally:
        for fd, _mac, _player, _state in opened.values():
            try:
                os.close(fd)
            except OSError:
                pass


def capture_stdin_token(token_path=TOKEN_PATH):
    """Read stdin once when no other source has a token. An empty pipe yields ''."""
    if os.environ.get("BT_VOICE_TOKEN", "").strip():
        return ""
    if read_private_token(token_path):
        return ""
    if sys.stdin is None or sys.stdin.isatty():
        return ""
    return sys.stdin.read()


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv:
        # Never echo arguments: a token must not arrive on the command line.
        print("voice: arguments ignored", flush=True)
    stop = {"flag": False}

    def handle(_signum, _frame):
        stop["flag"] = True

    signal.signal(signal.SIGTERM, handle)
    signal.signal(signal.SIGINT, handle)
    write_pid(PID_PATH)
    try:
        stdin_token = capture_stdin_token()
        serve(lambda: stop["flag"], stdin_token=stdin_token)
    finally:
        remove_pid(PID_PATH)


if __name__ == "__main__":
    main()
