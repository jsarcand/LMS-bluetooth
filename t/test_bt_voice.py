#!/usr/bin/env python3
import base64
import importlib.util
import json
import os
import pathlib
import tempfile
import threading
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = pathlib.Path(__file__).resolve().parents[1]
PATH = ROOT / "Bluetooth" / "bt-voice.py"
spec = importlib.util.spec_from_file_location("bt_voice", PATH)
voice = importlib.util.module_from_spec(spec)
spec.loader.exec_module(voice)

TOKEN = "test-token-value"
PLAYER = "d8:3a:dd:2f:25:ca"
INGEST = "http://127.0.0.1:9000/plugins/Intelligence/ingest"


def adpcm_frame(pred, index, payload):
    payload = bytes(payload)
    if len(payload) < 128:
        payload = payload + bytes(128 - len(payload))
    return bytes([3]) + __import__("struct").pack(">h", pred) + bytes([index & 0xFF]) + payload[:128]


class AdpcmTest(unittest.TestCase):
    def test_step_table_covers_the_ima_index(self):
        self.assertEqual(len(voice.STEP), 89)
        self.assertEqual(len(voice.INDEX), 8)

    def test_silence_stays_on_the_predictor(self):
        samples = voice.decode_adpcm(adpcm_frame(1000, 0, bytes(128)))
        self.assertEqual(len(samples), 256)
        self.assertEqual(samples, [1000] * 256)

    def test_low_nibble_moves_the_first_sample(self):
        samples = voice.decode_adpcm(adpcm_frame(1000, 0, bytes([0x01])))
        self.assertEqual(samples[0], 1001)
        self.assertEqual(samples[1], 1001)

    def test_signed_nibble_steps_down_then_up(self):
        samples = voice.decode_adpcm(adpcm_frame(1000, 0, bytes([0x0F])))
        self.assertEqual(samples[0], 989)
        self.assertEqual(samples[1], 991)

    def test_short_or_other_reports_are_not_audio(self):
        self.assertEqual(voice.decode_adpcm(b""), [])
        self.assertEqual(voice.decode_adpcm(bytes([3, 0, 0])), [])
        self.assertEqual(voice.decode_adpcm(bytes([1]) + bytes(131)), [])

    def test_a_high_step_index_is_clamped(self):
        samples = voice.decode_adpcm(adpcm_frame(0, 200, bytes(128)))
        self.assertEqual(len(samples), 256)
        self.assertTrue(all(-32768 <= sample <= 32767 for sample in samples))

    def test_pcm_is_little_endian_16_bit(self):
        self.assertEqual(voice.pcm_s16le([0, -1, 32767]), b"\x00\x00\xff\xff\xff\x7f")


class PhraseTest(unittest.TestCase):
    def test_press_release_and_tail_collect_one_phrase(self):
        state = voice.new_capture()
        press = bytes([1, 0x21, 0x02])
        release = bytes([1, 0x00, 0x00])
        audio = adpcm_frame(0, 0, bytes(128))
        self.assertIsNone(voice.push_report(state, press, 1.0))
        self.assertTrue(state["armed"])
        self.assertIsNone(voice.push_report(state, audio, 1.1))
        self.assertEqual(len(state["samples"]), 256)
        self.assertIsNone(voice.push_report(state, release, 1.2))
        self.assertIsNone(voice.poll_capture(state, 1.3))
        self.assertIsNone(voice.push_report(state, audio, 1.35))
        done = voice.poll_capture(state, 1.5)
        self.assertEqual(len(done), 512)
        self.assertFalse(state["armed"])

    def test_a_new_press_finishes_the_previous_phrase(self):
        state = voice.new_capture()
        press = bytes([1, 0x21, 0x02])
        audio = adpcm_frame(5, 0, bytes(128))
        voice.push_report(state, press, 0.0)
        voice.push_report(state, audio, 0.1)
        done = voice.push_report(state, press, 0.2)
        self.assertEqual(len(done), 256)
        self.assertEqual(state["samples"], [])
        self.assertTrue(state["armed"])

    def test_other_buttons_do_not_arm_the_microphone(self):
        state = voice.new_capture()
        self.assertIsNone(voice.push_report(state, bytes([1, 0x30, 0x00]), 0.0))
        self.assertFalse(state["armed"])


class IngestTest(unittest.TestCase):
    def test_post_targets_intelligence_with_the_linked_player(self):
        pcm = voice.pcm_s16le([1, -2, 3, -4])
        request = voice.build_request(INGEST, TOKEN, PLAYER, pcm)
        self.assertEqual(request.get_method(), "POST")
        self.assertEqual(request.full_url, INGEST)
        self.assertNotIn(TOKEN, request.full_url)
        self.assertIn("application/x-www-form-urlencoded", request.get_header("Content-type"))
        fields = dict(urllib.parse.parse_qsl(request.data.decode("ascii")))
        self.assertEqual(fields["destination"], "intelligence")
        self.assertEqual(fields["pcm"], "1")
        self.assertEqual(fields["player"], PLAYER)
        self.assertEqual(fields["token"], TOKEN)
        self.assertEqual(base64.b64decode(fields["audio_base64"]), pcm)

    def test_the_log_line_hides_the_token(self):
        view = voice.response_view(
            200,
            json.dumps({"v": 1, "ok": 0, "error": TOKEN + " refused"}).encode("utf-8"),
            TOKEN,
        )
        line = voice.log_ingest(PLAYER, view, TOKEN)
        self.assertNotIn(TOKEN, line)
        self.assertNotIn(TOKEN, view["error"])
        self.assertIn("***", line)
        self.assertIn("destination=intelligence", line)
        self.assertIn(PLAYER, line)
        quoted = urllib.parse.quote(TOKEN, safe="")
        self.assertNotIn(TOKEN, voice.redact("body " + quoted, TOKEN))

    def test_a_live_post_reaches_ingest_without_logging_the_token(self):
        seen = {}

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(length)
                seen["path"] = self.path
                seen["type"] = self.headers.get("Content-Type")
                seen["fields"] = dict(urllib.parse.parse_qsl(raw.decode("ascii")))
                body = b'{"v":1,"ok":1,"status":"analysis","error":""}'
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, fmt, *args):
                return

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            port = server.server_address[1]
            url = "http://127.0.0.1:%d/plugins/Intelligence/ingest" % port
            samples = [0] * voice.MIN_SAMPLES
            logs = []
            real_print = __builtins__["print"] if isinstance(__builtins__, dict) else __builtins__.print

            def capture_print(*args, **kwargs):
                logs.append(" ".join(str(arg) for arg in args))

            import builtins
            builtins.print = capture_print
            try:
                view = voice.deliver(url, PLAYER, samples, TOKEN)
            finally:
                builtins.print = real_print
            self.assertEqual(view["ok"], 1)
            self.assertEqual(view["status"], 200)
            self.assertEqual(seen["path"], "/plugins/Intelligence/ingest")
            self.assertIn("application/x-www-form-urlencoded", seen["type"])
            self.assertEqual(seen["fields"]["destination"], "intelligence")
            self.assertEqual(seen["fields"]["player"], PLAYER)
            self.assertEqual(seen["fields"]["token"], TOKEN)
            self.assertTrue(logs)
            self.assertNotIn(TOKEN, "\n".join(logs))
        finally:
            server.shutdown()
            server.server_close()

    def test_token_sources_prefer_the_environment_then_the_file(self):
        self.assertEqual(voice.token_from_sources(" from-env ", "from-file", "from-stdin"), "from-env")
        self.assertEqual(voice.token_from_sources("  ", "from-file\n", ""), "from-file")
        self.assertEqual(voice.token_from_sources("", "", " from-stdin "), "from-stdin")
        self.assertEqual(voice.token_from_sources("", "", ""), "")

    def test_config_drops_a_token_and_keeps_the_player_map(self):
        raw = json.dumps({
            "url": INGEST,
            "token": TOKEN,
            "voice_token": TOKEN,
            "players": {"aa:bb:cc:dd:ee:40": PLAYER, "": "nope"},
        })
        config = voice.load_config_text(raw)
        self.assertEqual(config["url"], INGEST)
        self.assertEqual(config["players"], {"AA:BB:CC:DD:EE:40": PLAYER})
        self.assertNotIn("token", config)
        self.assertNotIn(TOKEN, json.dumps(config))

    def test_a_private_token_file_is_read_and_not_required_on_argv(self):
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "token")
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            os.write(fd, (TOKEN + "\n").encode("ascii"))
            os.close(fd)
            self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
            self.assertEqual(voice.read_private_token(path), TOKEN)
            os.chmod(path, 0o644)
            self.assertEqual(voice.read_private_token(path), "")

    def test_refused_addresses_are_not_posted(self):
        self.assertFalse(voice.url_allowed("file:///tmp/x"))
        self.assertFalse(voice.url_allowed("http://user:secret@127.0.0.1/ingest"))
        self.assertFalse(voice.url_allowed(INGEST + "?token=" + TOKEN))
        self.assertTrue(voice.url_allowed(INGEST))
        view = voice.deliver("ftp://example/ingest", PLAYER, [0] * 2000, TOKEN)
        self.assertEqual(view["error"], "bad_url")

    def test_hidraw_is_chosen_by_the_remote_address(self):
        with tempfile.TemporaryDirectory() as root:
            node = os.path.join(root, "hidraw0", "device")
            os.makedirs(node)
            with open(os.path.join(node, "uevent"), "w", encoding="utf-8") as handle:
                handle.write("HID_NAME=remote\nHID_UNIQ=aa:bb:cc:dd:ee:40\n")
            found = voice.find_hid("AA:BB:CC:DD:EE:40", root)
            self.assertEqual(found, "/dev/hidraw0")
            self.assertIsNone(voice.find_hid("AA:BB:CC:DD:EE:41", root))


class SettingsPageTest(unittest.TestCase):
    def test_the_three_pages_match_and_do_not_echo_a_token(self):
        pages = []
        for lang in ("EN", "FR", "Default"):
            path = ROOT / "Bluetooth" / "HTML" / lang / "plugins" / "Bluetooth" / "settings" / "basic.html"
            pages.append(path.read_text(encoding="utf-8"))
        self.assertEqual(pages[0], pages[1])
        self.assertEqual(pages[0], pages[2])
        page = pages[0]
        self.assertIn('name="bt_voice_token"', page)
        self.assertIn('type="password"', page)
        self.assertIn('value=""', page)
        self.assertIn('autocomplete="off"', page)
        self.assertIn("save_voice", page)
        self.assertNotIn("bt_voice.voice_token", page)
        self.assertNotIn(TOKEN, page)
        self.assertNotIn("super-secret-token", page)


if __name__ == "__main__":
    unittest.main()
