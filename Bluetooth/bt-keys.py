#!/usr/local/bin/python3.11
"""Register one BlueZ AVRCP player for each headphone or speaker endpoint.

The headphones send play, pause, next, and previous. This process turns
those calls into Lyrion CLI commands for that endpoint's squeezelite.
It never sends a command by itself.
"""

import os
import socket
import threading
import time
import urllib.parse

PREFS = "/usr/local/slimserver/prefs/plugin/bluetooth.prefs"
PID_PATH = "/tmp/lyrion-bt-keys.pid"
BUS_NAME = "org.lyrion.Bluetooth"
ADAPTER = "/org/bluez/hci0"
CLI_HOST = "127.0.0.1"
CLI_PORT = 9090


def device_path(address):
    hexes = str(address or "").upper().replace(":", "_")
    return "/org/bluez/hci0/dev_%s" % hexes


def player_path(address):
    hexes = str(address or "").upper().replace(":", "_")
    return "/org/lyrion/bt/player/%s" % hexes


def output_endpoints(text):
    """Output endpoints from bluetooth.prefs. Other roles are ignored."""
    devices = []
    current = None
    for raw in str(text or "").splitlines():
        line = raw.split("#", 1)[0].rstrip()
        if not line.strip():
            continue
        if line.startswith("- "):
            if current:
                devices.append(current)
            key, value = line[2:].split(":", 1)
            current = {key.strip(): _yaml_value(value)}
            continue
        if current is None or not line.startswith(" "):
            if current and not line.startswith(" "):
                devices.append(current)
                current = None
            continue
        if ":" not in line:
            continue
        key, value = line.strip().split(":", 1)
        current[key.strip()] = _yaml_value(value)
    if current:
        devices.append(current)
    found = []
    for device in devices:
        if device.get("role") != "output":
            continue
        if str(device.get("endpoint") or "") in ("", "0"):
            continue
        address = str(device.get("address") or device.get("id") or "").upper()
        player_id = str(device.get("player_id") or "").lower()
        if len(address) != 17 or len(player_id) != 17:
            continue
        found.append({
            "address": address,
            "player_id": player_id,
            "name": device.get("name") or address,
        })
    return found


def _yaml_value(value):
    text = str(value or "").strip()
    if len(text) >= 2 and text[0] == text[-1] and text[0] in ("'", '"'):
        text = text[1:-1]
    return text


def status_fields(line):
    fields = {}
    for part in str(line or "").strip().split(" "):
        part = urllib.parse.unquote(part)
        if ":" not in part:
            continue
        key, value = part.split(":", 1)
        fields[key] = value
    return fields


def position_ms(fields):
    try:
        return int(float(fields.get("time") or 0) * 1000)
    except (TypeError, ValueError):
        return 0


def duration_ms(fields):
    try:
        seconds = float(fields.get("duration") or 0)
    except (TypeError, ValueError):
        return 0
    if seconds <= 0:
        return 0
    return int(seconds * 1000)


def bluez_status(fields):
    mode = fields.get("mode") or ""
    if mode == "play":
        return "playing"
    if mode == "pause":
        return "paused"
    return "stopped"


def button_words(action, fields):
    """CLI words for one AVRCP call. Empty means the button changes nothing."""
    mode = (fields or {}).get("mode") or ""
    if action == "play":
        if mode == "play":
            return []
        return ["play"]
    if action == "playpause":
        if mode == "play":
            return ["pause", "1"]
        return ["play"]
    if action == "pause":
        # AVRCP Pause means pause. A stale cached mode must not swallow it.
        # "pause 1" forces pause, so a second press stays paused.
        return ["pause", "1"]
    if action == "stop":
        if mode not in ("play", "pause"):
            return []
        return ["stop"]
    if action == "next":
        return ["playlist", "index", "+1"]
    if action == "previous":
        if position_ms(fields or {}) > 3000:
            return ["time", "0"]
        return ["playlist", "index", "-1"]
    return []


def lms_command(player_id, words):
    if not player_id or not words:
        return ""
    return player_id + " " + " ".join(words)


def remember_button(action, fields):
    """State to use until LMS answers. The headset must not wait for that."""
    fields = dict(fields or {})
    if action == "pause":
        fields["mode"] = "pause"
    elif action == "play":
        fields["mode"] = "play"
    elif action == "playpause":
        fields["mode"] = "pause" if fields.get("mode") == "play" else "play"
    elif action == "stop":
        fields["mode"] = "stop"
    elif action == "previous" and position_ms(fields) > 3000:
        fields["time"] = "0"
    return fields


def send_lms(command, timeout=2):
    if not command:
        return ""
    with socket.create_connection((CLI_HOST, CLI_PORT), timeout) as sock:
        sock.sendall((command + "\n").encode("utf-8"))
        sock.settimeout(timeout)
        data = b""
        while b"\n" not in data and len(data) < 65536:
            chunk = sock.recv(4096)
            if not chunk:
                break
            data += chunk
    return data.decode("utf-8", "replace")


def deliver(command):
    """Send one CLI line off the BlueZ thread. AVRCP has already returned."""
    if not command:
        return
    try:
        send_lms(command, timeout=8)
    except Exception as error:
        print("command failed: %s" % error, flush=True)


def query_value(line, key):
    """Value from `<player> <key> <value>`. Empty string if the key is bare."""
    raw = str(line or "").strip().split(" ")
    if len(raw) < 2 or urllib.parse.unquote(raw[1]) != key:
        return None
    if len(raw) == 2:
        return ""
    return urllib.parse.unquote(" ".join(raw[2:]))


def status_result(result):
    """Player fields from one JSON status. The CLI form subscribes and blocks."""
    result = result or {}
    loop = result.get("playlist_loop") or []
    track = loop[0] if loop else {}
    title = result.get("current_title") or track.get("title") or ""
    time_value = result.get("time")
    if time_value is None:
        time_value = 0
    return {
        "mode": result.get("mode") or "",
        "time": str(time_value),
        "duration": str(result.get("duration") or track.get("duration") or ""),
        "title": title,
        "artist": track.get("artist") or "",
        "album": track.get("album") or "",
    }


def read_status(player_id):
    # Two short CLI queries. `status -` subscribes and held the buttons.
    # One JSON status was taking longer than the button itself.
    fields = {}
    for key in ("mode", "time"):
        try:
            line = send_lms("%s %s ?" % (player_id, key), timeout=1)
        except Exception:
            break
        value = query_value(line, key)
        if value is None:
            break
        fields[key] = value
    if not fields:
        raise TimeoutError("status empty")
    return fields


def main():
    import dbus
    import dbus.service
    from dbus.mainloop.glib import DBusGMainLoop
    from gi.repository import GLib

    DBusGMainLoop(set_as_default=True)

    class Keys(dbus.service.Object):
        def __init__(self, bus, endpoint):
            self.endpoint = endpoint
            self.fields = {}
            self.hold_fields_until = 0
            self.status_pending = False
            super().__init__(bus, player_path(endpoint["address"]))

        def press(self, action):
            # Return to BlueZ before any CLI round trip. A status query here
            # held AVRCP until LMS answered, so next and pause felt late.
            words = button_words(action, self.fields)
            command = lms_command(self.endpoint["player_id"], words)
            print(
                "button %s player=%s command=%s"
                % (action, self.endpoint["player_id"], command or "-"),
                flush=True,
            )
            if not command:
                return
            self.fields = remember_button(action, self.fields)
            self.hold_fields_until = time.monotonic() + 1.5
            threading.Thread(target=deliver, args=(command,), daemon=True).start()

        @dbus.service.method("org.mpris.MediaPlayer2.Player")
        def Play(self):
            self.press("play")

        @dbus.service.method("org.mpris.MediaPlayer2.Player")
        def Pause(self):
            self.press("pause")

        @dbus.service.method("org.mpris.MediaPlayer2.Player")
        def PlayPause(self):
            self.press("playpause")

        @dbus.service.method("org.mpris.MediaPlayer2.Player")
        def Stop(self):
            self.press("stop")

        @dbus.service.method("org.mpris.MediaPlayer2.Player")
        def Next(self):
            self.press("next")

        @dbus.service.method("org.mpris.MediaPlayer2.Player")
        def Previous(self):
            self.press("previous")

        def properties(self):
            # BlueZ 5.84 reads MPRIS, not org.bluez.MediaPlayer1.
            # Position and duration are microseconds. CanControl must be
            # true or the headset buttons are ignored.
            fields = self.fields or {}
            title = fields.get("title") or fields.get("current_title") or ""
            artist = fields.get("artist") or ""
            album = fields.get("album") or ""
            metadata = {
                "xesam:title": title,
                "xesam:artist": dbus.Array([artist] if artist else [], signature="s"),
                "xesam:album": album,
            }
            length = duration_ms(fields)
            if length:
                metadata["mpris:length"] = dbus.Int64(length * 1000)
            return dbus.Dictionary({
                "PlaybackStatus": bluez_status(fields),
                "Position": dbus.Int64(max(0, position_ms(fields)) * 1000),
                "Metadata": dbus.Dictionary(metadata, signature="sv"),
                "LoopStatus": "None",
                "Shuffle": dbus.Boolean(False),
                "CanPlay": dbus.Boolean(True),
                "CanPause": dbus.Boolean(True),
                "CanGoNext": dbus.Boolean(True),
                "CanGoPrevious": dbus.Boolean(True),
                "CanControl": dbus.Boolean(True),
                "Identity": "Lyrion",
            }, signature="sv")

        @dbus.service.method(
            "org.freedesktop.DBus.Properties",
            in_signature="ss",
            out_signature="v",
        )
        def Get(self, interface, name):
            return self.properties()[name]

        @dbus.service.method(
            "org.freedesktop.DBus.Properties",
            in_signature="s",
            out_signature="a{sv}",
        )
        def GetAll(self, interface):
            return self.properties()

        @dbus.service.method(
            "org.freedesktop.DBus.Properties",
            in_signature="ssv",
            out_signature="",
        )
        def Set(self, interface, name, value):
            print("property %s ignored" % name, flush=True)

        @dbus.service.signal(
            "org.freedesktop.DBus.Properties",
            signature="sa{sv}as",
        )
        def PropertiesChanged(self, interface, changed, invalidated):
            pass

    with open(PID_PATH, "w", encoding="utf-8") as handle:
        handle.write(str(os.getpid()))
    bus = dbus.SystemBus()
    bus.request_name(BUS_NAME)
    media = dbus.Interface(bus.get_object("org.bluez", ADAPTER), "org.bluez.Media1")
    live = {}

    def refresh():
        try:
            with open(PREFS, encoding="utf-8") as handle:
                wanted = output_endpoints(handle.read())
        except Exception as error:
            print("prefs unreadable: %s" % error, flush=True)
            return True
        wanted_by = {row["address"]: row for row in wanted}
        for address in list(live):
            if address in wanted_by:
                continue
            path, owner = live.pop(address)
            try:
                media.UnregisterPlayer(path)
            except Exception as error:
                print("unregister failed: %s" % error, flush=True)
            owner.remove_from_connection()
        for address, row in wanted_by.items():
            if address in live:
                continue
            path = dbus.ObjectPath(player_path(address))
            owner = Keys(bus, row)
            props = owner.properties()
            try:
                media.RegisterPlayer(path, props)
            except Exception as error:
                print("register failed %s: %s" % (address, error), flush=True)
                owner.remove_from_connection()
                continue
            live[address] = (path, owner)
            print("registered %s player=%s" % (address, row["player_id"]), flush=True)
        return True

    refresh()
    GLib.timeout_add_seconds(2, refresh)
    GLib.MainLoop().run()


if __name__ == "__main__":
    main()
