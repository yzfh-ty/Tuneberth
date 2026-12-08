#!/usr/bin/env python3
"""Check the production Linux window-close path in an isolated desktop session.

Requires Python 3, xvfb-run (and xauth), dbus-run-session, xdotool,
gnome-keyring-daemon, and libX11.so.6. The bundle still needs its normal GTK,
libsecret, libmpv and graphics dependencies. The test uses an empty, temporary
keyring and ALSA null output; it does not test hardware audio or real accounts.

Example:
  python3 tool/linux_close_smoke.py build/linux/arm64/debug/bundle/tuneberth

Each invocation creates and retains a private diagnostic directory. No existing
application data or keyring is used. It opens a generated WAV through the real
CLI, sends WM_DELETE_WINDOW, checks the exit and durable state, and starts the
same binary again against the same isolated instance directory.
"""

from __future__ import annotations

import argparse
import ctypes
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import wave


class SmokeFailure(RuntimeError):
    pass


def positive_seconds(value: str) -> float:
    number = float(value)
    if not 0 < number <= 120:
        raise argparse.ArgumentTypeError("must be greater than 0 and at most 120")
    return number


def parser() -> argparse.ArgumentParser:
    result = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    result.add_argument("binary", type=Path, help="built Linux bundle executable")
    result.add_argument("--runs", type=int, default=2, help="launch/close rounds; at least 2 (default: 2)")
    result.add_argument("--output-dir", type=Path, help="parent directory for a new private diagnostic directory")
    result.add_argument("--startup-timeout", type=positive_seconds, default=45, help="seconds per launch (default: 45)")
    result.add_argument("--close-timeout", type=positive_seconds, default=20, help="seconds per native close (default: 20)")
    result.add_argument("--hold-seconds", type=positive_seconds, default=1, help="observe the open player before closing (default: 1)")
    result.add_argument("--session", action="store_true", help=argparse.SUPPRESS)
    result.add_argument("--work-dir", type=Path, help=argparse.SUPPRESS)
    return result


def write_json(path: Path, value: object) -> None:
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def environment(work: Path) -> dict[str, str]:
    env = os.environ.copy()
    for name, leaf in (
        ("XDG_DATA_HOME", "data"),
        ("XDG_CONFIG_HOME", "config"),
        ("XDG_CACHE_HOME", "cache"),
        ("XDG_STATE_HOME", "state"),
        ("XDG_RUNTIME_DIR", "runtime"),
    ):
        directory = work / leaf
        directory.mkdir(mode=0o700, exist_ok=True)
        directory.chmod(0o700)
        env[name] = str(directory)
    alsa = work / "alsa.conf"
    alsa.write_text("pcm.!default { type null }\n", encoding="utf-8")
    env["ALSA_CONFIG_PATH"] = str(alsa)
    env["LIBGL_ALWAYS_SOFTWARE"] = "1"
    env["GNOME_KEYRING_CONTROL"] = str(work / "runtime" / "keyring")
    return env


def terminate_owned(process: subprocess.Popen[bytes] | None) -> None:
    if process is None or process.poll() is not None:
        return
    try:
        os.killpg(process.pid, signal.SIGTERM)
        process.wait(timeout=5)
    except ProcessLookupError:
        process.wait()
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGKILL)
        process.wait(timeout=5)


def wait_for_player(process: subprocess.Popen[bytes], work: Path, timeout: float) -> tuple[Path, int, Path, str]:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise SmokeFailure(f"player PID {process.pid} exited before becoming ready: {process.returncode}")
        endpoints = list((work / "data").glob("*/desktop_instance/endpoint.json"))
        if len(endpoints) > 1:
            raise SmokeFailure("more than one application instance directory was published")
        if endpoints:
            endpoint = endpoints[0]
            try:
                metadata = json.loads(endpoint.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                metadata = {}
            if not isinstance(metadata, dict):
                metadata = {}
            if metadata and metadata.get("pid") != process.pid:
                raise SmokeFailure("the published endpoint belongs to a different PID")
            valid = (
                metadata.get("version") == 1
                and isinstance(metadata.get("port"), int)
                and 0 < metadata["port"] <= 65535
                and isinstance(metadata.get("token"), str)
                and re.fullmatch(r"[a-f0-9]{64}", metadata["token"])
            )
            if valid:
                window = subprocess.run(
                    ["xdotool", "search", "--onlyvisible", "--all", "--pid", str(process.pid), "--name", "听泊 · Tuneberth"],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                if window.returncode == 0 and window.stdout.strip():
                    window_id = int(window.stdout.splitlines()[0])
                    return endpoint, window_id, endpoint.parent.parent, metadata["token"]
        time.sleep(0.1)
    raise SmokeFailure(f"player PID {process.pid} did not publish its own endpoint and visible window within {timeout}s")


def wait_for_import(process: subprocess.Popen[bytes], database: Path, audio: Path, timeout: float) -> str:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise SmokeFailure("player exited while importing the explicitly selected WAV")
        try:
            with sqlite3.connect(database.as_uri() + "?mode=ro", uri=True, timeout=0.1) as connection:
                rows = connection.execute("SELECT id, file_path FROM music_track").fetchall()
                if len(rows) == 1 and rows[0][1] == str(audio):
                    return rows[0][0]
                if rows:
                    raise SmokeFailure("the isolated catalog contains unexpected or duplicate audio")
        except sqlite3.OperationalError:
            pass
        time.sleep(0.1)
    raise SmokeFailure("the CLI-selected WAV did not reach the persistent catalog")


def request_native_close(window_id: int) -> None:
    """Send the same X11 client message as a window manager close button."""
    xlib = ctypes.CDLL("libX11.so.6")
    xlib.XOpenDisplay.argtypes = [ctypes.c_char_p]
    xlib.XOpenDisplay.restype = ctypes.c_void_p
    xlib.XInternAtom.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int]
    xlib.XInternAtom.restype = ctypes.c_ulong
    xlib.XGetWMProtocols.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.POINTER(ctypes.POINTER(ctypes.c_ulong)), ctypes.POINTER(ctypes.c_int)]
    xlib.XGetWMProtocols.restype = ctypes.c_int
    xlib.XFree.argtypes = [ctypes.c_void_p]
    xlib.XCloseDisplay.argtypes = [ctypes.c_void_p]
    xlib.XSync.argtypes = [ctypes.c_void_p, ctypes.c_int]

    class Data(ctypes.Union):
        _fields_ = [("longs", ctypes.c_long * 5), ("bytes", ctypes.c_char * 20)]

    class ClientMessage(ctypes.Structure):
        _fields_ = [
            ("type", ctypes.c_int), ("serial", ctypes.c_ulong),
            ("send_event", ctypes.c_int), ("display", ctypes.c_void_p),
            ("window", ctypes.c_ulong), ("message_type", ctypes.c_ulong),
            ("format", ctypes.c_int), ("data", Data),
        ]

    class Event(ctypes.Union):
        _fields_ = [("client", ClientMessage), ("pad", ctypes.c_long * 24)]

    xlib.XSendEvent.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_int, ctypes.c_long, ctypes.POINTER(Event)]
    xlib.XSendEvent.restype = ctypes.c_int
    display = xlib.XOpenDisplay(None)
    if not display:
        raise SmokeFailure("could not connect to the isolated X11 display")
    try:
        delete_atom = xlib.XInternAtom(display, b"WM_DELETE_WINDOW", False)
        protocols = ctypes.POINTER(ctypes.c_ulong)()
        count = ctypes.c_int()
        if not xlib.XGetWMProtocols(display, window_id, ctypes.byref(protocols), ctypes.byref(count)):
            raise SmokeFailure("the observed window does not advertise WM_PROTOCOLS")
        try:
            if delete_atom not in [protocols[index] for index in range(count.value)]:
                raise SmokeFailure("the observed window does not advertise WM_DELETE_WINDOW")
        finally:
            xlib.XFree(protocols)
        event = Event()
        event.client.type = 33  # ClientMessage
        event.client.send_event = True
        event.client.display = display
        event.client.window = window_id
        event.client.message_type = xlib.XInternAtom(display, b"WM_PROTOCOLS", False)
        event.client.format = 32
        event.client.data.longs[0] = delete_atom
        event.client.data.longs[1] = 0  # CurrentTime
        if not xlib.XSendEvent(display, window_id, False, 0, ctypes.byref(event)):
            raise SmokeFailure("X11 did not accept WM_DELETE_WINDOW")
        xlib.XSync(display, False)
    finally:
        xlib.XCloseDisplay(display)


def verify_closed_state(endpoint: Path, app_data: Path, track_id: str, audio: Path) -> None:
    if endpoint.exists():
        raise SmokeFailure("the player exited but its instance endpoint remains; native teardown bypassed the durable drain")
    database = app_data / "tuneberth_library.db"
    with sqlite3.connect(database.as_uri() + "?mode=ro", uri=True) as connection:
        integrity = connection.execute("PRAGMA integrity_check").fetchall()
        if integrity != [("ok",)]:
            raise SmokeFailure(f"SQLite integrity check failed: {integrity}")
        rows = connection.execute("SELECT id, file_path FROM music_track").fetchall()
        if rows != [(track_id, str(audio))]:
            raise SmokeFailure("the selected audio did not survive shutdown exactly once")
    preferences = json.loads((app_data / "shared_preferences.json").read_text(encoding="utf-8"))
    session = json.loads(preferences["flutter.tuneberth.playback.session"])
    if session.get("queue") != [track_id] or session.get("index") != 0:
        raise SmokeFailure("shutdown did not preserve the selected playback session")


def run_session(args: argparse.Namespace) -> int:
    work = args.work_dir.resolve()
    report: dict[str, object] = {"binary": str(args.binary), "status": "running", "rounds": []}
    process = None
    try:
        with (work / "keyring.log").open("wb") as keyring_log:
            subprocess.run(
                ["gnome-keyring-daemon", "--unlock", "--components=secrets", "--control-directory=" + str(work / "runtime" / "keyring")],
                input=b"\n", stdout=keyring_log, stderr=subprocess.STDOUT,
                timeout=15, check=True,
            )
        audio = work / "selected-audio.wav"
        with wave.open(str(audio), "wb") as fixture:
            fixture.setnchannels(1)
            fixture.setsampwidth(2)
            fixture.setframerate(8000)
            fixture.writeframes(b"\x00\x00" * 8000 * 60)
        previous_directory = None
        previous_lock_identity = None
        previous_token = None
        track_id = None
        for number in range(1, args.runs + 1):
            command = [str(args.binary)] + ([str(audio)] if number == 1 else [])
            with (work / f"player-{number}.log").open("wb") as player_log:
                process = subprocess.Popen(command, cwd=args.binary.parent, stdout=player_log, stderr=subprocess.STDOUT, start_new_session=True)
                endpoint, window, app_data, token = wait_for_player(process, work, args.startup_timeout)
                lock = endpoint.parent / "instance.lock"
                lock_identity = (lock.stat().st_dev, lock.stat().st_ino)
                if previous_directory is not None and (
                    endpoint.parent != previous_directory or lock_identity != previous_lock_identity or token == previous_token
                ):
                    raise SmokeFailure("the next launch did not reacquire the same retained instance lock with a new owner")
                imported = wait_for_import(process, app_data / "tuneberth_library.db", audio, args.startup_timeout)
                if track_id is not None and imported != track_id:
                    raise SmokeFailure("relaunch changed the explicitly imported audio identity")
                track_id = imported
                print(f"Round {number}: PID {process.pid} owns its visible window and isolated instance directory.", flush=True)
                time.sleep(args.hold_seconds)
                request_native_close(window)
                try:
                    code = process.wait(timeout=args.close_timeout)
                except subprocess.TimeoutExpired as error:
                    raise SmokeFailure("native close did not finish within the configured timeout") from error
                if code != 0:
                    raise SmokeFailure(f"native close exited with code {code}")
                verify_closed_state(endpoint, app_data, track_id, audio)
                report["rounds"].append({"round": number, "pid": process.pid, "window": window, "endpointRemoved": True, "sqliteIntegrity": "ok", "trackId": track_id, "exitCode": code})
                previous_directory = endpoint.parent
                previous_lock_identity = lock_identity
                previous_token = token
                process = None
                print(f"Round {number}: native close removed the endpoint and preserved the catalog/session.", flush=True)
        report["status"] = "passed"
        return 0
    except (SmokeFailure, OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        report["status"] = "failed"
        report["error"] = str(error)
        print(f"FAIL: {error}", file=sys.stderr, flush=True)
        return 1
    finally:
        terminate_owned(process)
        write_json(work / "report.json", report)


def main() -> int:
    args = parser().parse_args()
    if not sys.platform.startswith("linux"):
        parser().error("this tool requires Linux")
    if args.runs < 2:
        parser().error("--runs must be at least 2 to verify reacquisition")
    args.binary = args.binary.resolve()
    if not args.binary.is_file() or not os.access(args.binary, os.X_OK):
        parser().error("binary must be an existing executable Linux bundle file")
    if args.session:
        if args.work_dir is None:
            parser().error("internal session requires --work-dir")
        return run_session(args)
    required = ["xvfb-run", "xauth", "dbus-run-session", "xdotool", "gnome-keyring-daemon"]
    missing = [name for name in required if shutil.which(name) is None]
    if missing:
        parser().error("missing required tools: " + ", ".join(missing))
    if args.output_dir:
        args.output_dir = args.output_dir.resolve()
        args.output_dir.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="tuneberth-linux-close-", dir=args.output_dir))
    work.chmod(0o700)
    env = environment(work)
    hasher = hashlib.sha256()
    with args.binary.open("rb") as binary:
        for chunk in iter(lambda: binary.read(1024 * 1024), b""):
            hasher.update(chunk)
    digest = hasher.hexdigest()
    write_json(work / "invocation.json", {"binary": str(args.binary), "sha256": digest, "runs": args.runs, "startupTimeout": args.startup_timeout, "closeTimeout": args.close_timeout})
    command = [
        "xvfb-run", "-a", "-s", "-screen 0 1280x800x24", "dbus-run-session", "--",
        sys.executable, str(Path(__file__).resolve()), str(args.binary), "--session", "--work-dir", str(work),
        "--runs", str(args.runs), "--startup-timeout", str(args.startup_timeout),
        "--close-timeout", str(args.close_timeout), "--hold-seconds", str(args.hold_seconds),
    ]
    print(f"Isolated smoke-test data and logs: {work}", flush=True)
    process = None
    try:
        with (work / "session.log").open("wb") as session_log:
            process = subprocess.Popen(command, env=env, stdout=session_log, stderr=subprocess.STDOUT, start_new_session=True)
            code = process.wait(timeout=(args.startup_timeout * 2 + args.close_timeout + args.hold_seconds + 5) * args.runs + 30)
        print(f"{'PASS' if code == 0 else 'FAIL'}: see {work / 'report.json'} and {work / 'session.log'}", flush=True)
        return 0 if code == 0 else 1
    except (KeyboardInterrupt, subprocess.TimeoutExpired):
        print(f"FAIL: smoke test interrupted or timed out; logs retained in {work}", file=sys.stderr, flush=True)
        return 1
    finally:
        terminate_owned(process)


if __name__ == "__main__":
    raise SystemExit(main())
