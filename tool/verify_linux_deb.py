#!/usr/bin/env python3
"""Inspect and install/remove a Tuneberth .deb only in a new private directory.

Uses a separate dpkg root and administrative database under fakeroot. It does
not run maintainer scripts, modify the host package database or set a default
player. --run-player additionally uses bubblewrap to run the installed player
with the original build and Flutter ephemeral paths hidden in its namespace.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time

from package_linux_deb import APP_ID, PACKAGE, REPOSITORY, PackagingFailure, command, digest


def archive_files(package: Path, flag: str) -> list[tarfile.TarInfo]:
    class BoundedStream:
        def __init__(self, stream):
            self.stream = stream
            self.count = 0

        def read(self, count: int) -> bytes:
            self.count += count
            if self.count > 512 * 1024 * 1024:
                raise PackagingFailure("The expanded package exceeds the verification limit")
            return self.stream.read(count)

    with tempfile.TemporaryFile() as errors:
        process = subprocess.Popen(["dpkg-deb", flag, str(package)], stdout=subprocess.PIPE, stderr=errors)
        members = []
        try:
            assert process.stdout is not None
            with tarfile.open(fileobj=BoundedStream(process.stdout), mode="r|") as archive:
                for member in archive:
                    members.append(member)
                    if len(members) > 10000:
                        raise PackagingFailure("The package contains too many entries")
            if process.wait(timeout=10) != 0:
                raise PackagingFailure("The package archive cannot be read")
        except (tarfile.TarError, OSError, subprocess.TimeoutExpired) as error:
            raise PackagingFailure("The package archive cannot be read") from error
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
            process.stdout.close()
        return members


def inspect_package(package: Path) -> dict[str, object]:
    if not package.is_file() or package.is_symlink() or package.stat().st_size > 256 * 1024 * 1024:
        raise PackagingFailure("Select an ordinary, bounded package file")
    fields = command(["dpkg-deb", "--field", str(package), "Package", "Version", "Architecture", "Depends"])
    metadata = {}
    for line in fields.splitlines():
        key, separator, value = line.partition(": ")
        if separator:
            metadata[key] = value
    if metadata.get("Package") != PACKAGE or metadata.get("Architecture") != command(["dpkg", "--print-architecture"]).strip():
        raise PackagingFailure("The package or architecture does not match this verification host")
    if "libmpv" not in metadata.get("Depends", "") or "libsecret-1-0" not in metadata.get("Depends", ""):
        raise PackagingFailure("The audio or credentials runtime dependency is missing")
    controls = archive_files(package, "--ctrl-tarfile")
    if {PurePosixPath(item.name).as_posix() for item in controls if item.isfile()} != {"control"}:
        raise PackagingFailure("Only the audited control metadata is allowed; no maintainer scripts are executed")
    if any(not item.isdir() and not item.isfile() for item in controls):
        raise PackagingFailure("The control archive contains a special entry")
    payload = archive_files(package, "--fsys-tarfile")
    files = []
    names = set()
    for item in payload:
        name = PurePosixPath(item.name)
        if name.is_absolute() or ".." in name.parts or str(name) in names:
            raise PackagingFailure("The package has unsafe or duplicate paths")
        names.add(str(name))
        if item.uid != 0 or item.gid != 0 or item.mode & 0o7000:
            raise PackagingFailure("The package has unexpected owners or privileged modes")
        if item.isdir():
            if item.mode != 0o755:
                raise PackagingFailure("Package directories must have mode 0755")
            allowed = str(name).startswith("usr/lib/tuneberth/") or str(name) in {
                ".", "usr", "usr/bin", "usr/lib", "usr/lib/tuneberth", "usr/share",
                "usr/share/applications", "usr/share/mime", "usr/share/mime/packages",
                "usr/share/icons", "usr/share/icons/hicolor", "usr/share/icons/hicolor/512x512",
                "usr/share/icons/hicolor/512x512/apps", "usr/share/doc", "usr/share/doc/tuneberth",
            }
            if not allowed:
                raise PackagingFailure("The package has an unexpected installation directory")
            continue
        if item.issym():
            if str(name) != "usr/bin/tuneberth" or item.linkname != "../lib/tuneberth/tuneberth":
                raise PackagingFailure("The package has an unexpected symbolic link")
            files.append(str(name))
            continue
        if not item.isfile():
            raise PackagingFailure("The package contains a special file or hard link")
        permitted = str(name).startswith("usr/lib/tuneberth/") or str(name) in {
            f"usr/share/applications/{APP_ID}.desktop",
            f"usr/share/mime/packages/{APP_ID}.xml",
            f"usr/share/icons/hicolor/512x512/apps/{APP_ID}.png",
            "usr/share/doc/tuneberth/README",
        }
        if not permitted or item.mode != (0o755 if str(name) == "usr/lib/tuneberth/tuneberth" else 0o644):
            raise PackagingFailure("The package has an unexpected payload path or file mode")
        files.append(str(name))
    if "usr/bin/tuneberth" not in files or "usr/lib/tuneberth/lib/libapp.so" not in files:
        raise PackagingFailure("The launcher or complete AOT runtime is missing")
    metadata["sha256"] = digest(package)
    metadata["payload_files"] = len(files)
    return metadata


def private_dpkg(root: Path, arguments: list[str]) -> str:
    return command([
        "fakeroot", "dpkg", f"--root={root}", "--force-not-root", "--force-depends", "--no-triggers", *arguments,
    ], env=dict(os.environ, LC_ALL="C"))


def update_private_registration(root: Path) -> None:
    (root / "usr/share/mime/packages").mkdir(parents=True, exist_ok=True)
    for program, path in (
        ("update-mime-database", root / "usr/share/mime"),
        ("update-desktop-database", root / "usr/share/applications"),
    ):
        path.mkdir(parents=True, exist_ok=True)
        command([program, str(path)])


def desktop_arguments(root: Path, work: Path, env: dict[str, str]) -> list[str]:
    # The recorder intercepts only executable lookup. GIO still reads the
    # installed desktop entry and performs its actual %F field expansion.
    recorder = work / "record-bin/tuneberth"
    recorder.parent.mkdir()
    recorder.write_text(
        "#!/usr/bin/python3\nimport json, os, sys\nfrom pathlib import Path\n"
        "Path(os.environ['TUNEBERTH_PACKAGE_ARGUMENTS']).write_text(json.dumps(sys.argv[1:]), encoding='utf-8')\n",
        encoding="utf-8",
    )
    recorder.chmod(0o755)
    captured = work / "desktop-arguments.json"
    files = [work / "歌曲 with spaces.flac", work / "literal $() `text` ;.mp3"]
    for path in files:
        path.write_bytes(b"test")
    launch_env = dict(env, PATH=str(recorder.parent) + os.pathsep + env["PATH"], TUNEBERTH_PACKAGE_ARGUMENTS=str(captured))
    command(["gio", "launch", str(root / f"usr/share/applications/{APP_ID}.desktop"), *(str(path) for path in files)], env=launch_env)
    deadline = time.monotonic() + 5
    while not captured.exists() and time.monotonic() < deadline:
        time.sleep(0.01)
    if not captured.exists():
        raise PackagingFailure("GIO did not launch the installed desktop entry")
    actual = json.loads(captured.read_text(encoding="utf-8"))
    if actual != ["--", *(str(path) for path in files)]:
        raise PackagingFailure("The desktop entry changed file order or literal file arguments")
    return actual


def run_installed_player(root: Path, work: Path) -> str:
    if shutil.which("bwrap") is None:
        raise PackagingFailure("--run-player requires bubblewrap with working user namespaces")
    hidden = [REPOSITORY / "build", REPOSITORY / "linux/flutter/ephemeral"]
    mounts = [argument for path in hidden if path.is_dir() for argument in ("--tmpfs", str(path))]
    log = work / "installed-player-smoke.log"
    arguments = [
        "bwrap", "--die-with-parent", "--unshare-pid", "--ro-bind", "/", "/", "--proc", "/proc", "--dev", "/dev",
        "--tmpfs", "/tmp", "--bind", str(work), str(work),
        "--ro-bind", str(root / "usr/lib/tuneberth"), str(root / "usr/lib/tuneberth"),
        "--ro-bind", str(root / "usr/bin"), str(root / "usr/bin"), *mounts, "--chdir", str(work),
        "python3", str(REPOSITORY / "tool/linux_close_smoke.py"), str(root / "usr/bin/tuneberth"),
        "--output-dir", str(work),
    ]
    with log.open("wb") as stream:
        result = subprocess.run(arguments, stdout=stream, stderr=subprocess.STDOUT, check=False)
    if result.returncode != 0:
        raise PackagingFailure(f"Installed-player native verification failed ({result.returncode}); see {log}")
    return str(log)


def verify(package: Path, upgrade: Path | None, *, run_player: bool) -> Path:
    for program in ("dpkg-deb", "dpkg", "fakeroot", "desktop-file-validate", "update-mime-database", "update-desktop-database", "gio"):
        if shutil.which(program) is None:
            raise PackagingFailure(f"Required verification tool is unavailable: {program}")
    package = package.absolute()
    metadata = inspect_package(package)
    upgrade_metadata = None
    if upgrade is not None:
        upgrade = upgrade.absolute()
        upgrade_metadata = inspect_package(upgrade)
        command(["dpkg", "--compare-versions", str(upgrade_metadata["Version"]), "gt", str(metadata["Version"])])
    work = Path(tempfile.mkdtemp(prefix="tb-deb-"))
    root = work / "root"
    root.mkdir()
    fixtures = {
        root / "home/test/Music/user.flac": b"user audio preserved",
        root / "home/test/.local/share/tuneberth/user.db": b"user catalog preserved",
        root / "home/test/.config/mimeapps.list": b"[Default Applications]\naudio/mpeg=existing-player.desktop;\n",
        root / "usr/share/applications/existing-player.desktop": b"[Desktop Entry]\nType=Application\nName=Existing player\nExec=/bin/true\nMimeType=audio/mpeg;\nTerminal=false\n",
    }
    for path, contents in fixtures.items():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(contents)
    host_status = Path("/var/lib/dpkg/status")
    host_before = digest(host_status)
    report = {"package": metadata, "upgrade": upgrade_metadata, "work_directory": str(work)}
    try:
        private_dpkg(root, ["--install", str(package)])
        state = command(["dpkg-query", f"--admindir={root / 'var/lib/dpkg'}", "--show", "--showformat=${Status}", PACKAGE])
        if state != "install ok installed":
            raise PackagingFailure("The private package database did not confirm installation")
        if upgrade is None:
            private_dpkg(root, ["--install", str(package)])
            report["replacement"] = "same-version reinstall"
        else:
            private_dpkg(root, ["--install", str(upgrade)])
            report["replacement"] = "higher package revision upgrade"
        if any(path.read_bytes() != contents for path, contents in fixtures.items()):
            raise PackagingFailure("Package replacement changed user fixtures")
        desktop = root / f"usr/share/applications/{APP_ID}.desktop"
        command(["desktop-file-validate", str(desktop)])
        update_private_registration(root)
        env = dict(os.environ, LC_ALL="C", XDG_DATA_HOME=str(root / "usr/share"), XDG_DATA_DIRS="/usr/share", XDG_CONFIG_HOME=str(root / "home/test/.config"), XDG_CONFIG_DIRS=str(work / "empty-config"), PATH=str(root / "usr/bin") + os.pathsep + os.environ["PATH"])
        for mime in ("audio/mpeg", "audio/x-dsf"):
            if APP_ID + ".desktop" not in command(["gio", "mime", mime], env=env):
                raise PackagingFailure(f"The installed desktop entry is not registered for {mime}")
        default_line = command(["gio", "mime", "audio/mpeg"], env=env).splitlines()[0]
        if not default_line.startswith("Default application for ") or not default_line.endswith(": existing-player.desktop"):
            raise PackagingFailure("Installing the package changed the existing default application")
        report["desktop_arguments"] = desktop_arguments(root, work, env)
        if run_player:
            report["installed_player_smoke"] = run_installed_player(root, work)
            report["original_build_paths_hidden"] = True
        private_dpkg(root, ["--purge", PACKAGE])
        update_private_registration(root)
        if (root / "usr/bin/tuneberth").exists() or desktop.exists() or (root / "usr/lib/tuneberth").exists():
            raise PackagingFailure("Package-owned runtime or registration files remain after purge")
        if any(path.read_bytes() != contents for path, contents in fixtures.items()):
            raise PackagingFailure("Package removal changed user audio, catalog or defaults")
        if APP_ID + ".desktop" in command(["gio", "mime", "audio/mpeg"], env=env):
            raise PackagingFailure("The private desktop registry retained the removed application")
        if digest(host_status) != host_before:
            raise PackagingFailure("The host package database changed during sandbox verification")
        report.update({"install_and_remove": "passed", "user_data_and_defaults_preserved": True, "host_package_database_unchanged": True})
    except (PackagingFailure, OSError) as error:
        report["failure"] = str(error)
        (work / "report.json").write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        raise
    path = work / "report.json"
    path.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return path


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("package", type=Path)
    parser.add_argument("--upgrade", type=Path, help="also install a higher revision of the same package before removing it")
    parser.add_argument("--run-player", action="store_true", help="verify installed SQLite/audio/exit in a private desktop with original build paths hidden")
    arguments = parser.parse_args()
    try:
        report = verify(arguments.package, arguments.upgrade, run_player=arguments.run_player)
    except (PackagingFailure, OSError) as error:
        print(f"Package verification failed: {error}", file=sys.stderr)
        return 1
    print(f"Package verification passed: {report}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
