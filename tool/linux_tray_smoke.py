#!/usr/bin/env python3
"""Exercise the production Linux tray in a private, simulated SNI desktop.

Requires the dependencies of linux_close_smoke.py plus Python GI / Gio. The
tool creates an isolated Xvfb display, session bus, empty test keyring, private
application preferences and generated WAV, and uses ALSA null output. Its
watcher and panel host are protocol fixtures, not a real GNOME/KDE panel. This
does not verify hardware audio, a real desktop shell, Wayland or 115 accounts.

Example:
  python3 tool/linux_tray_smoke.py build/linux/arm64/debug/bundle/tuneberth

The one selected player PID must retain its endpoint while hidden, recover
through SNI.Activate and host replacement, and respond to real DBusMenu events.
An explicit tray exit must then remove the endpoint and preserve SQLite/session
state. Every invocation creates a new private directory and retains its logs.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import secrets
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import wave

# Importing the sibling diagnostic helper must not add repository artifacts.
sys.dont_write_bytecode = True

from linux_close_smoke import (
    SmokeFailure, environment, positive_seconds, request_native_close,
    terminate_owned, verify_closed_state, wait_for_import, wait_for_player,
    write_json,
)


WATCHER_NAME = "org.kde.StatusNotifierWatcher"
WATCHER_PATH = "/StatusNotifierWatcher"
SNI_INTERFACE = "org.kde.StatusNotifierItem"
SNI_PATH = "/StatusNotifierItem"
DBUS_MENU = "com.canonical.dbusmenu"
APP_ID = "de.tyverse.tuneberth"
CLOSE_TO_TRAY_KEY = "flutter.tuneberth.desktop.close_to_tray"

WATCHER_XML = """
<node>
  <interface name='org.kde.StatusNotifierWatcher'>
    <method name='RegisterStatusNotifierItem'><arg type='s' direction='in'/></method>
    <method name='RegisterStatusNotifierHost'><arg type='s' direction='in'/></method>
    <property name='RegisteredStatusNotifierItems' type='as' access='read'/>
    <property name='IsStatusNotifierHostRegistered' type='b' access='read'/>
    <property name='ProtocolVersion' type='i' access='read'/>
    <signal name='StatusNotifierItemRegistered'><arg type='s'/></signal>
    <signal name='StatusNotifierItemUnregistered'><arg type='s'/></signal>
    <signal name='StatusNotifierHostRegistered'/>
    <signal name='StatusNotifierHostUnregistered'/>
  </interface>
</node>
"""


def parser() -> argparse.ArgumentParser:
    result = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    result.add_argument("binary", type=Path, help="built Linux bundle executable")
    result.add_argument("--output-dir", type=Path, help="parent directory for new private diagnostic data")
    result.add_argument("--startup-timeout", type=positive_seconds, default=45, help="seconds for the primary launch (default: 45)")
    result.add_argument("--control-timeout", type=positive_seconds, default=15, help="seconds per tray/window operation (default: 15)")
    result.add_argument("--close-timeout", type=positive_seconds, default=20, help="seconds for explicit tray exit (default: 20)")
    result.add_argument("--session", action="store_true", help=argparse.SUPPRESS)
    result.add_argument("--work-dir", type=Path, help=argparse.SUPPRESS)
    result.add_argument("--nonce", help=argparse.SUPPRESS)
    return result


def load_gio():
    import gi
    gi.require_version("Gio", "2.0")
    from gi.repository import Gio, GLib
    return Gio, GLib


@dataclass(frozen=True)
class RegisteredItem:
    address: str
    owner: str
    service: str
    path: str
    pid: int
    sequence: int


class SimulatedDesktop:
    """A real D-Bus endpoint implementing only the SNI panel protocol needed.

    The panel host is a separate owned bus connection. Closing that connection
    produces a real NameOwnerChanged and HostUnregistered transition, rather
    than asking the application to trust a local visibility flag.
    """

    def __init__(self, work: Path):
        self.Gio, self.GLib = load_gio()
        self._closing = False
        self.work = work
        self.expected_pid: int | None = None
        self.lock = threading.RLock()
        self.items: dict[str, RegisteredItem] = {}
        self.hosts: set[str] = set()
        self.registration_count = 0
        self.registered_item_reads = 0
        self._log = (work / "watcher.log").open("w", encoding="utf-8")
        self._loop = self.GLib.MainLoop()
        self._thread = threading.Thread(target=self._loop.run, daemon=True)
        self._thread.start()
        self.connection = self._new_connection()
        self.panel = None
        self.probe = self._new_connection()
        info = self.Gio.DBusNodeInfo.new_for_xml(WATCHER_XML)
        self.object_id = self.connection.register_object(
            WATCHER_PATH, info.interfaces[0], self._method_call, self._get_property, None,
        )
        if not self.object_id:
            raise SmokeFailure("the isolated watcher object could not be exported")
        self.owner_subscription = self.connection.signal_subscribe(
            "org.freedesktop.DBus", "org.freedesktop.DBus", "NameOwnerChanged",
            "/org/freedesktop/DBus", None, self.Gio.DBusSignalFlags.NONE,
            self._owner_changed, None,
        )
        reply = self._broker(self.connection, "RequestName", "(su)", (WATCHER_NAME, 0), "(u)")
        if reply != (1,):
            raise SmokeFailure("the private watcher name was not acquired exclusively")
        self.restore_host()

    def _new_connection(self):
        address = os.environ.get("DBUS_SESSION_BUS_ADDRESS")
        if not address:
            raise SmokeFailure("the probe requires its isolated session bus")
        connection = self.Gio.DBusConnection.new_for_address_sync(
            address,
            self.Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT |
            self.Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION,
            None, None,
        )
        connection.set_exit_on_close(False)
        return connection

    def log(self, message: str) -> None:
        with self.lock:
            if self._log.closed:
                return
            self._log.write(f"{time.monotonic():.6f} {message}\n")
            self._log.flush()

    def rpc(self, connection, destination: str, path: str, interface: str,
            method: str, signature: str, values: tuple, reply: str | None = None):
        result = connection.call_sync(
            destination, path, interface, method,
            self.GLib.Variant(signature, values),
            self.GLib.VariantType.new(reply) if reply else None,
            self.Gio.DBusCallFlags.NO_AUTO_START, 2000, None,
        )
        return result

    def _broker(self, connection, method: str, signature: str, values: tuple,
                reply: str) -> tuple:
        return self.rpc(connection, "org.freedesktop.DBus", "/org/freedesktop/DBus",
                        "org.freedesktop.DBus", method, signature, values, reply).unpack()

    def owner_pid(self, connection, name: str) -> tuple[str, int]:
        owner = self._broker(connection, "GetNameOwner", "(s)", (name,), "(s)")[0]
        pid = self._broker(connection, "GetConnectionUnixProcessID", "(s)", (owner,), "(u)")[0]
        return owner, pid

    def _properties_changed(self, values: dict) -> None:
        changed = {
            key: self.GLib.Variant("b" if isinstance(value, bool) else "as", value)
            for key, value in values.items()
        }
        self.connection.emit_signal(
            None, WATCHER_PATH, "org.freedesktop.DBus.Properties", "PropertiesChanged",
            self.GLib.Variant("(sa{sv}as)", (WATCHER_NAME, changed, [])),
        )

    def _emit(self, name: str, address: str | None = None) -> None:
        parameters = self.GLib.Variant("(s)", (address,)) if address is not None else None
        self.connection.emit_signal(None, WATCHER_PATH, WATCHER_NAME, name, parameters)

    def _method_call(self, connection, sender, object_path, interface_name,
                     method_name, parameters, invocation) -> None:
        try:
            service = parameters.unpack()[0]
            owner, pid = self.owner_pid(connection, sender if service.startswith("/") else service)
            if method_name == "RegisterStatusNotifierItem":
                if self.expected_pid is None or pid != self.expected_pid or owner != sender:
                    raise SmokeFailure("SNI registration did not belong to the selected player PID")
                path = service if service.startswith("/") else SNI_PATH
                if path != SNI_PATH:
                    raise SmokeFailure("unexpected SNI object path")
                address = owner + path
                with self.lock:
                    self.registration_count += 1
                    item = RegisteredItem(address, owner, service, path, pid, self.registration_count)
                    self.items[address] = item
                    active = list(self.items)
                self.log(f"registered owned SNI {address}, PID={pid}, sequence={item.sequence}")
                self._emit("StatusNotifierItemRegistered", address)
                self._properties_changed({"RegisteredStatusNotifierItems": active})
            elif method_name == "RegisterStatusNotifierHost":
                if pid != os.getpid():
                    raise SmokeFailure("panel host did not belong to this probe")
                with self.lock:
                    previously_registered = bool(self.hosts)
                    self.hosts.add(owner)
                self.log("simulated panel host registered " + owner)
                if not previously_registered:
                    self._emit("StatusNotifierHostRegistered")
                    self._properties_changed({"IsStatusNotifierHostRegistered": True})
            else:
                invocation.return_dbus_error("org.freedesktop.DBus.Error.UnknownMethod", method_name)
                return
            invocation.return_value(self.GLib.Variant("()", ()))
        except Exception as error:
            self.log("rejected request: " + str(error))
            invocation.return_dbus_error("org.freedesktop.DBus.Error.InvalidArgs", str(error))

    def _get_property(self, connection, sender, path, interface, property_name):
        with self.lock:
            if property_name == "IsStatusNotifierHostRegistered":
                return self.GLib.Variant("b", bool(self.hosts))
            if property_name == "RegisteredStatusNotifierItems":
                self.registered_item_reads += 1
                return self.GLib.Variant("as", list(self.items))
            if property_name == "ProtocolVersion":
                return self.GLib.Variant("i", 0)
        return None

    def _owner_changed(self, connection, sender, path, interface, name, parameters,
                       user_data=None) -> None:
        if self._closing or self.connection.is_closed():
            return
        changed_name, old_owner, new_owner = parameters.unpack()
        if not old_owner or old_owner == new_owner:
            return
        with self.lock:
            removed = [item for item in self.items.values()
                       if (changed_name == item.owner and not new_owner) or
                       (changed_name == item.service and new_owner != item.owner)]
            for item in removed:
                self.items.pop(item.address, None)
            lost_host = changed_name in self.hosts and not new_owner
            if lost_host:
                self.hosts.discard(changed_name)
            active = list(self.items)
            has_host = bool(self.hosts)
        for item in removed:
            self.log("unregistered owned SNI " + item.address)
            self._emit("StatusNotifierItemUnregistered", item.address)
        if removed:
            self._properties_changed({"RegisteredStatusNotifierItems": active})
        if lost_host and not has_host:
            self.log("simulated panel host disconnected")
            self._emit("StatusNotifierHostUnregistered")
            self._properties_changed({"IsStatusNotifierHostRegistered": False})

    @property
    def has_host(self) -> bool:
        with self.lock:
            return bool(self.hosts)

    def snapshot(self) -> list[RegisteredItem]:
        with self.lock:
            return list(self.items.values())

    def disconnect_host(self) -> None:
        if self.panel is None:
            raise SmokeFailure("no owned panel connection to disconnect")
        self.panel.close_sync(None)
        self.panel = None

    def restore_host(self) -> None:
        if self.panel is not None:
            raise SmokeFailure("the previous panel connection is still retained")
        panel = self._new_connection()
        try:
            self.rpc(panel, WATCHER_NAME, WATCHER_PATH, WATCHER_NAME,
                     "RegisterStatusNotifierHost", "(s)", (panel.get_unique_name(),), "()")
        except Exception:
            panel.close_sync(None)
            raise
        self.panel = panel

    def require_owned(self, item: RegisteredItem) -> None:
        owner, pid = self.owner_pid(self.probe, item.owner)
        if owner != item.owner or pid != self.expected_pid:
            raise SmokeFailure("refusing to operate on a SNI outside the selected player PID")

    def property(self, item: RegisteredItem, interface: str, name: str):
        self.require_owned(item)
        response = self.rpc(self.probe, item.owner, item.path,
                            "org.freedesktop.DBus.Properties", "Get", "(ss)",
                            (interface, name), "(v)")
        return response.get_child_value(0).get_variant().unpack()

    def layout(self, item: RegisteredItem) -> list[dict]:
        menu_path = self.property(item, SNI_INTERFACE, "Menu")
        if not isinstance(menu_path, str) or not menu_path.startswith(SNI_PATH + "/"):
            raise SmokeFailure("the owned SNI did not export its native DBusMenu")
        response = self.rpc(self.probe, item.owner, menu_path, DBUS_MENU,
                            "GetLayout", "(iias)", (0, -1, []), "(u(ia{sv}av))")
        result: list[dict] = []

        def visit(node) -> None:
            if isinstance(node, self.GLib.Variant):
                node = node.unpack()
            if not isinstance(node, (tuple, list)) or len(node) != 3:
                raise SmokeFailure("native DBusMenu returned a malformed layout")
            identifier, properties, children = node
            if not isinstance(identifier, int) or not isinstance(properties, dict):
                raise SmokeFailure("native DBusMenu returned malformed item properties")
            result.append({"id": identifier, "properties": properties, "menuPath": menu_path})
            for child in children:
                visit(child)

        visit(response.unpack()[1])
        return result

    def click(self, item: RegisteredItem, node: dict) -> None:
        self.require_owned(item)
        if node["properties"].get("enabled", True) is not True:
            raise SmokeFailure("refusing to click a disabled native menu item")
        timestamp = int(time.monotonic() * 1000) & 0xFFFFFFFF
        self.rpc(self.probe, item.owner, node["menuPath"], DBUS_MENU, "Event", "(isvu)",
                 (node["id"], "clicked", self.GLib.Variant("i", 0), timestamp), "()")

    def activate(self, item: RegisteredItem) -> None:
        self.require_owned(item)
        self.rpc(self.probe, item.owner, item.path, SNI_INTERFACE, "Activate", "(ii)", (0, 0), "()")

    def media_property(self, name: str):
        service = f"org.mpris.MediaPlayer2.tuneberth.instance{self.expected_pid}"
        try:
            owner, pid = self.owner_pid(self.probe, service)
        except self.GLib.Error:
            return None
        if pid != self.expected_pid:
            raise SmokeFailure("the observed MPRIS player belongs to another PID")
        response = self.rpc(self.probe, owner, "/org/mpris/MediaPlayer2",
                            "org.freedesktop.DBus.Properties", "Get", "(ss)",
                            ("org.mpris.MediaPlayer2.Player", name), "(v)")
        return response.get_child_value(0).get_variant().unpack()

    def close(self) -> None:
        self._closing = True
        try:
            if self.panel is not None and not self.panel.is_closed():
                self.panel.close_sync(None)
            if not self.probe.is_closed():
                self.probe.close_sync(None)
            self.connection.signal_unsubscribe(self.owner_subscription)
            self.connection.unregister_object(self.object_id)
            if not self.connection.is_closed():
                self.connection.close_sync(None)
        finally:
            self._loop.quit()
            self._thread.join(timeout=2)
            self._log.close()


def visible_window(pid: int) -> int | None:
    result = subprocess.run(
        ["xdotool", "search", "--onlyvisible", "--all", "--pid", str(pid), "--name", "听泊 · Tuneberth"],
        capture_output=True, text=True, check=False,
    )
    if result.returncode != 0 or not result.stdout.strip():
        return None
    return int(result.stdout.splitlines()[0])


def wait_until(process: subprocess.Popen[bytes], timeout: float, description: str,
               condition, transient=()):
    deadline = time.monotonic() + timeout
    last_error = None
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise SmokeFailure(f"selected player PID {process.pid} exited during {description}: {process.returncode}")
        try:
            value = condition()
            if value:
                return value
        except transient as error:
            last_error = error
        time.sleep(0.05)
    suffix = f" ({last_error})" if last_error else ""
    raise SmokeFailure(f"timed out while {description}{suffix}")


def wait_for_item(desktop: SimulatedDesktop, process: subprocess.Popen[bytes],
                  timeout: float, previous_id: str | None = None) -> tuple[RegisteredItem, str]:
    def current():
        items = desktop.snapshot()
        if len(items) != 1:
            return None
        item = items[0]
        identifier = desktop.property(item, SNI_INTERFACE, "Id")
        if not isinstance(identifier, str) or not identifier or identifier == previous_id:
            return None
        menu = desktop.layout(item)
        if not any(node["properties"].get("label") in {"播放", "暂停"} and
                   node["properties"].get("enabled", True) for node in menu):
            return None
        return item, identifier
    return wait_until(process, timeout, "confirming this generation's native SNI/menu", current,
                      transient=(desktop.GLib.Error, SmokeFailure))


def menu_item(desktop: SimulatedDesktop, item: RegisteredItem,
              labels: set[str]) -> dict | None:
    matches = [node for node in desktop.layout(item)
               if node["properties"].get("label") in labels and
               node["properties"].get("enabled", True)]
    if len(matches) > 1:
        raise SmokeFailure("more than one enabled native menu item matched the requested action")
    return matches[0] if matches else None


def checked_owner(process: subprocess.Popen[bytes], endpoint: Path, token: str,
                  lock_identity: tuple[int, int]) -> None:
    if process.poll() is not None:
        raise SmokeFailure("the selected primary owner stopped while background playback was expected")
    value = json.loads(endpoint.read_text(encoding="utf-8"))
    if value.get("pid") != process.pid or value.get("token") != token:
        raise SmokeFailure("the hidden player replaced or relinquished its instance endpoint")
    lock = endpoint.parent / "instance.lock"
    if (lock.stat().st_dev, lock.stat().st_ino) != lock_identity:
        raise SmokeFailure("the retained desktop election lock changed while hidden")


def hide_window(process, window, endpoint, token, lock_identity, timeout) -> None:
    if visible_window(process.pid) != window:
        raise SmokeFailure("the observed primary window changed before its close request")
    checked_owner(process, endpoint, token, lock_identity)
    request_native_close(window)
    wait_until(process, timeout, "hiding through real WM_DELETE_WINDOW",
               lambda: visible_window(process.pid) is None)
    # A transient hide immediately followed by native teardown is not success.
    deadline = time.monotonic() + 0.75
    while time.monotonic() < deadline:
        checked_owner(process, endpoint, token, lock_identity)
        if visible_window(process.pid) is not None:
            raise SmokeFailure("the native close request did not keep the window hidden")
        time.sleep(0.05)


def run_session(args: argparse.Namespace) -> int:
    work = args.work_dir.resolve()
    report = {
        "binary": str(args.binary), "status": "running", "steps": [],
        "desktop": "isolated Xvfb with simulated SNI watcher/panel over real D-Bus",
        "hardwareAudioVerified": False, "realDesktopShellVerified": False,
        "real115Verified": False,
    }
    process = None
    forwarder = None
    desktop = None
    player_log = None
    try:
        Gio, GLib = load_gio()
        with (work / "keyring.log").open("wb") as keyring_log:
            subprocess.run(
                ["gnome-keyring-daemon", "--unlock", "--components=secrets",
                 "--control-directory=" + str(work / "runtime" / "keyring")],
                input=b"\n", stdout=keyring_log, stderr=subprocess.STDOUT,
                timeout=15, check=True,
            )
        app_data = work / "data" / APP_ID
        app_data.mkdir(mode=0o700)
        preferences = app_data / "shared_preferences.json"
        if preferences.exists():
            raise SmokeFailure("refusing to overwrite existing application preferences")
        write_json(preferences, {CLOSE_TO_TRAY_KEY: True})
        audio = work / "selected-audio.wav"
        with wave.open(str(audio), "wb") as fixture:
            fixture.setnchannels(1)
            fixture.setsampwidth(2)
            fixture.setframerate(8000)
            fixture.writeframes(b"\x00\x00" * 8000 * 600)
        desktop = SimulatedDesktop(work)
        player_log = (work / "player.log").open("wb")
        process = subprocess.Popen([str(args.binary), str(audio)], cwd=args.binary.parent,
                                   stdout=player_log, stderr=subprocess.STDOUT, start_new_session=True)
        desktop.expected_pid = process.pid
        endpoint, window, published_data, token = wait_for_player(process, work, args.startup_timeout)
        if published_data != app_data:
            raise SmokeFailure("the player used a different application directory than the private preferences")
        track_id = wait_for_import(process, app_data / "tuneberth_library.db", audio, args.startup_timeout)
        lock = endpoint.parent / "instance.lock"
        lock_identity = (lock.stat().st_dev, lock.stat().st_ino)
        item, identifier = wait_for_item(desktop, process, args.control_timeout)
        time.sleep(0.25)  # Permit the application's owner-bound registration ACK to publish.
        wait_until(process, args.control_timeout, "confirming real CLI playback before hiding",
                   lambda: menu_item(desktop, item, {"暂停"}))
        report["steps"].append({"step": "nativeRegistration", "pid": process.pid,
                               "identifier": identifier, "window": window, "trackId": track_id})
        print(f"PID {process.pid}: its native SNI/menu and selected WAV are registered.", flush=True)

        hide_window(process, window, endpoint, token, lock_identity, args.control_timeout)
        position_before = desktop.media_property("Position")
        if position_before is not None and desktop.media_property("PlaybackStatus") == "Playing":
            def progressed_position():
                value = desktop.media_property("Position")
                return value if isinstance(value, int) and value > position_before else None
            position_after = wait_until(process, args.control_timeout, "observing playback while hidden",
                                        progressed_position)
            report["steps"].append({"step": "hiddenPlaybackProgress", "positionBeforeUs": position_before,
                                   "positionAfterUs": position_after})
        report["steps"].append({"step": "nativeCloseHides", "samePid": True, "endpointRetained": True})
        desktop.activate(item)
        restored = wait_until(process, args.control_timeout, "restoring via SNI.Activate",
                              lambda: visible_window(process.pid))
        if restored != window:
            raise SmokeFailure("SNI activation created a different window instead of restoring the existing one")
        checked_owner(process, endpoint, token, lock_identity)
        report["steps"].append({"step": "sniActivateRestores", "sameWindow": True})

        hide_window(process, window, endpoint, token, lock_identity, args.control_timeout)
        with (work / "forwarder.log").open("wb") as forwarder_log:
            forwarder = subprocess.Popen([str(args.binary), str(audio)], cwd=args.binary.parent,
                                         stdout=forwarder_log, stderr=subprocess.STDOUT, start_new_session=True)
            forwarded_pid = forwarder.pid
            code = forwarder.wait(timeout=args.startup_timeout)
        if code != 0:
            raise SmokeFailure(f"the secondary launch failed with code {code}")
        forwarder = None
        if wait_until(process, args.control_timeout, "activating after secondary forwarding",
                      lambda: visible_window(process.pid)) != window:
            raise SmokeFailure("secondary forwarding replaced the primary window")
        checked_owner(process, endpoint, token, lock_identity)
        if wait_for_import(process, app_data / "tuneberth_library.db", audio, args.control_timeout) != track_id:
            raise SmokeFailure("forwarding changed the selected audio identity")
        report["steps"].append({"step": "hiddenSecondaryForwarding", "secondaryPid": forwarded_pid,
                               "secondaryExitCode": code, "samePrimaryPid": True})

        hide_window(process, window, endpoint, token, lock_identity, args.control_timeout)
        desktop.disconnect_host()
        wait_until(process, args.control_timeout, "observing real panel-connection loss",
                   lambda: not desktop.has_host)
        if wait_until(process, args.control_timeout, "restoring the hidden window after host loss",
                      lambda: visible_window(process.pid)) != window:
            raise SmokeFailure("host loss replaced the primary window")
        checked_owner(process, endpoint, token, lock_identity)
        wait_until(process, args.control_timeout, "retiring the old native SNI", lambda: not desktop.snapshot())
        report["steps"].append({"step": "hostLossRestoresWindow", "samePrimaryPid": True})
        desktop.restore_host()
        wait_until(process, args.control_timeout, "registering the replacement panel host", lambda: desktop.has_host)
        item, replacement_id = wait_for_item(desktop, process, args.control_timeout, previous_id=identifier)
        checked_owner(process, endpoint, token, lock_identity)
        time.sleep(0.25)
        report["steps"].append({"step": "hostRecoveryReregisters", "previousIdentifier": identifier,
                               "replacementIdentifier": replacement_id})

        hide_window(process, window, endpoint, token, lock_identity, args.control_timeout)
        toggle = wait_until(process, args.control_timeout, "finding the enabled native playback action",
                            lambda: menu_item(desktop, item, {"播放", "暂停"}))
        if toggle["properties"]["label"] == "播放":
            desktop.click(item, toggle)
            wait_until(process, args.control_timeout, "starting playback through DBusMenu.Event",
                       lambda: menu_item(desktop, item, {"暂停"}))
        pause_item = menu_item(desktop, item, {"暂停"})
        if pause_item is None:
            raise SmokeFailure("the native tray did not report the playing state")
        desktop.click(item, pause_item)
        play_item = wait_until(process, args.control_timeout, "pausing through DBusMenu.Event",
                               lambda: menu_item(desktop, item, {"播放"}))
        paused_status = desktop.media_property("PlaybackStatus")
        if paused_status is not None and paused_status != "Paused":
            paused_status = wait_until(process, args.control_timeout, "confirming system media pause",
                lambda: "Paused" if desktop.media_property("PlaybackStatus") == "Paused" else None)
        desktop.click(item, play_item)
        wait_until(process, args.control_timeout, "resuming through DBusMenu.Event",
                   lambda: menu_item(desktop, item, {"暂停"}))
        playing_status = desktop.media_property("PlaybackStatus")
        if playing_status is not None and playing_status != "Playing":
            playing_status = wait_until(process, args.control_timeout, "confirming system media resume",
                lambda: "Playing" if desktop.media_property("PlaybackStatus") == "Playing" else None)
        if visible_window(process.pid) is not None:
            raise SmokeFailure("native playback menu actions unexpectedly reopened the hidden window")
        checked_owner(process, endpoint, token, lock_identity)
        report["steps"].append({"step": "nativeMenuPauseResume", "pauseItemId": pause_item["id"],
                               "playItemId": play_item["id"], "mprisPause": paused_status,
                               "mprisResume": playing_status, "windowRemainedHidden": True})

        exit_item = wait_until(process, args.control_timeout, "finding the enabled explicit tray exit",
                               lambda: menu_item(desktop, item, {"退出听泊"}))
        desktop.click(item, exit_item)
        code = process.wait(timeout=args.close_timeout)
        if code != 0:
            raise SmokeFailure(f"explicit tray exit returned code {code}")
        verify_closed_state(endpoint, app_data, track_id, audio)
        saved = json.loads(preferences.read_text(encoding="utf-8"))
        if saved.get(CLOSE_TO_TRAY_KEY) is not True:
            raise SmokeFailure("the private close-to-tray preference did not survive shutdown")
        with sqlite3.connect((app_data / "tuneberth_library.db").as_uri() + "?mode=ro", uri=True) as connection:
            history_rows = connection.execute("SELECT COUNT(*) FROM play_history").fetchone()[0]
        if history_rows < 1:
            raise SmokeFailure("the real playback history did not survive explicit tray exit")
        report["steps"].append({"step": "explicitNativeTrayExit", "exitCode": code,
                               "endpointRemoved": True, "sqliteIntegrity": "ok",
                               "sessionPreserved": True, "historyRows": history_rows})
        process = None
        report["status"] = "passed"
        print("PASS: simulated-panel native tray, hidden playback/forwarding, host recovery and explicit exit.", flush=True)
        return 0
    except Exception as error:
        report["status"] = "failed"
        report["error"] = str(error)
        print(f"FAIL: {error}", file=sys.stderr, flush=True)
        return 1
    finally:
        cleanup_errors = []
        for cleanup in (
            lambda: terminate_owned(forwarder), lambda: terminate_owned(process),
            lambda: player_log.close() if player_log is not None else None,
            lambda: desktop.close() if desktop is not None else None,
        ):
            try:
                cleanup()
            except Exception as error:
                cleanup_errors.append(str(error))
        if cleanup_errors:
            report["status"] = "failed"
            report["cleanupErrors"] = cleanup_errors
        write_json(work / "report.json", report)
        if cleanup_errors:
            return 1


def main() -> int:
    args = parser().parse_args()
    if not sys.platform.startswith("linux"):
        parser().error("this tool requires Linux")
    args.binary = args.binary.resolve()
    if not args.binary.is_file() or not os.access(args.binary, os.X_OK):
        parser().error("binary must be an existing executable Linux bundle file")
    if args.session:
        if args.work_dir is None or not args.nonce:
            parser().error("internal session requires its private directory and nonce")
        work = args.work_dir.resolve()
        try:
            invocation = json.loads((work / "invocation.json").read_text(encoding="utf-8"))
            if (invocation.get("purpose") != "linux-native-tray-smoke" or
                invocation.get("nonce") != args.nonce or invocation.get("binary") != str(args.binary)):
                raise ValueError("private invocation marker mismatch")
            for name, leaf in (("XDG_DATA_HOME", "data"), ("XDG_CONFIG_HOME", "config"),
                               ("XDG_RUNTIME_DIR", "runtime"), ("XDG_CACHE_HOME", "cache"),
                               ("XDG_STATE_HOME", "state")):
                if Path(os.environ.get(name, "")).resolve() != work / leaf:
                    raise ValueError("private XDG environment mismatch")
            if Path(os.environ.get("GNOME_KEYRING_CONTROL", "")).resolve() != work / "runtime" / "keyring":
                raise ValueError("private keyring environment mismatch")
            if Path(os.environ.get("ALSA_CONFIG_PATH", "")).resolve() != work / "alsa.conf":
                raise ValueError("private null-output configuration mismatch")
        except (OSError, ValueError, KeyError) as error:
            parser().error(str(error))
        return run_session(args)
    required = ["xvfb-run", "xauth", "dbus-run-session", "xdotool", "gnome-keyring-daemon"]
    missing = [name for name in required if shutil.which(name) is None]
    if missing:
        parser().error("missing required tools: " + ", ".join(missing))
    try:
        load_gio()
    except (ImportError, ValueError) as error:
        parser().error("Python GI / Gio is required: " + str(error))
    if args.output_dir:
        args.output_dir = args.output_dir.resolve()
        args.output_dir.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="tuneberth-linux-tray-", dir=args.output_dir))
    work.chmod(0o700)
    env = environment(work)
    hasher = hashlib.sha256()
    with args.binary.open("rb") as binary:
        for chunk in iter(lambda: binary.read(1024 * 1024), b""):
            hasher.update(chunk)
    nonce = secrets.token_hex(16)
    write_json(work / "invocation.json", {"purpose": "linux-native-tray-smoke", "nonce": nonce,
               "binary": str(args.binary), "sha256": hasher.hexdigest(), "applicationId": APP_ID,
               "startupTimeout": args.startup_timeout, "controlTimeout": args.control_timeout,
               "closeTimeout": args.close_timeout})
    command = [
        "xvfb-run", "-a", "-s", "-screen 0 1280x800x24", "dbus-run-session", "--",
        sys.executable, str(Path(__file__).resolve()), str(args.binary), "--session",
        "--work-dir", str(work), "--nonce", nonce, "--startup-timeout", str(args.startup_timeout),
        "--control-timeout", str(args.control_timeout), "--close-timeout", str(args.close_timeout),
    ]
    print(f"Isolated simulated-panel data and logs: {work}", flush=True)
    process = None
    try:
        with (work / "session.log").open("wb") as session_log:
            process = subprocess.Popen(command, env=env, stdout=session_log,
                                       stderr=subprocess.STDOUT, start_new_session=True)
            code = process.wait(timeout=args.startup_timeout * 3 + args.control_timeout * 12 + args.close_timeout + 60)
        print(f"{'PASS' if code == 0 else 'FAIL'}: see {work / 'report.json'} and {work / 'session.log'}", flush=True)
        return 0 if code == 0 else 1
    except (KeyboardInterrupt, subprocess.TimeoutExpired):
        print(f"FAIL: interrupted or timed out; private logs retained in {work}", file=sys.stderr, flush=True)
        return 1
    finally:
        terminate_owned(process)


if __name__ == "__main__":
    raise SystemExit(main())
