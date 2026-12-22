#!/usr/bin/env python3
import importlib.util
import pathlib
import unittest

PATH = pathlib.Path(__file__).resolve().parents[1] / "Bluetooth" / "bt-keys.py"
spec = importlib.util.spec_from_file_location("bt_keys", PATH)
keys = importlib.util.module_from_spec(spec)
spec.loader.exec_module(keys)

PREFS = """
devices:
- address: 02:00:00:00:00:33
  endpoint: 1
  id: 02:00:00:00:00:33
  kind: headphone
  name: LE_WH-H900N (h.ear)
  player_id: 02:00:00:00:00:34
  role: output
- address: 02:00:00:00:00:22
  id: 02:00:00:00:00:22
  name: Fire TV
  role: input
- address: AA:BB:CC:DD:EE:01
  endpoint: 0
  player_id: aa:bb:cc:dd:ee:02
  role: output
"""


class KeysTest(unittest.TestCase):
    def test_only_open_outputs_get_buttons(self):
        rows = keys.output_endpoints(PREFS)
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["address"], "02:00:00:00:00:33")
        self.assertEqual(rows[0]["player_id"], "02:00:00:00:00:34")

    def test_play_starts_when_stopped(self):
        self.assertEqual(keys.button_words("play", {"mode": "stop"}), ["play"])
        self.assertEqual(keys.button_words("play", {"mode": "play"}), [])

    def test_playpause_follows_the_current_mode(self):
        self.assertEqual(keys.button_words("playpause", {"mode": "play"}), ["pause", "1"])
        self.assertEqual(keys.button_words("playpause", {"mode": "stop"}), ["play"])

    def test_pause_always_pauses(self):
        self.assertEqual(keys.button_words("pause", {"mode": "play"}), ["pause", "1"])
        self.assertEqual(keys.button_words("pause", {"mode": "pause"}), ["pause", "1"])
        self.assertEqual(keys.button_words("pause", {}), ["pause", "1"])

    def test_remember_button_does_not_wait_for_lms(self):
        self.assertEqual(keys.remember_button("pause", {"mode": "play"})["mode"], "pause")
        self.assertEqual(keys.remember_button("play", {"mode": "pause"})["mode"], "play")
        self.assertEqual(
            keys.remember_button("previous", {"mode": "play", "time": "9"})["time"],
            "0",
        )

    def test_next_and_previous(self):
        self.assertEqual(keys.button_words("next", {"mode": "play"}), ["playlist", "index", "+1"])
        self.assertEqual(
            keys.button_words("previous", {"mode": "play", "time": "1.2"}),
            ["playlist", "index", "-1"],
        )
        self.assertEqual(
            keys.button_words("previous", {"mode": "play", "time": "9"}),
            ["time", "0"],
        )

    def test_status_result_keeps_the_player_clock(self):
        fields = keys.status_result({
            "mode": "play",
            "time": 4.5,
            "duration": 10,
            "playlist_loop": [{"title": "Hello", "artist": "A", "album": "B"}],
        })
        self.assertEqual(fields["mode"], "play")
        self.assertEqual(fields["time"], "4.5")
        self.assertEqual(fields["title"], "Hello")
        self.assertEqual(fields["artist"], "A")

    def test_query_value(self):
        self.assertEqual(
            keys.query_value("02%3A00%3A00%3A00%3A00%3A34 mode stop", "mode"),
            "stop",
        )
        self.assertEqual(
            keys.query_value("02%3A00%3A00%3A00%3A00%3A34 title Hello%20There", "title"),
            "Hello There",
        )
        self.assertEqual(keys.query_value("02%3A00%3A00%3A00%3A00%3A34 duration", "duration"), "")

    def test_status_line(self):
        fields = keys.status_fields(
            "02%3A00%3A00%3A00%3A00%3A34 status mode%3Aplay time%3A4.5 title%3AHello%20There"
        )
        self.assertEqual(fields["mode"], "play")
        self.assertEqual(fields["title"], "Hello There")
        self.assertEqual(keys.bluez_status(fields), "playing")
        self.assertEqual(keys.position_ms(fields), 4500)

    def test_command_uses_the_endpoint_player(self):
        self.assertEqual(
            keys.lms_command("02:00:00:00:00:34", ["pause", "1"]),
            "02:00:00:00:00:34 pause 1",
        )
        self.assertEqual(keys.lms_command("02:00:00:00:00:34", []), "")


if __name__ == "__main__":
    unittest.main()
