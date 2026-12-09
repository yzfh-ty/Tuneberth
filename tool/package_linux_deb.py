#!/usr/bin/env python3
"""Package an already built Tuneberth Linux Release bundle without installing it.

Requires Python 3.10+, dpkg-deb, dpkg-shlibdeps and desktop-file-validate on a
Debian/Ubuntu host matching the bundle's ELF architecture. The same bundle,
dependency metadata, package revision and SOURCE_DATE_EPOCH produce identical
package bytes. Flutter compilation itself is a separate reproducibility step.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET


APP_ID = "de.tyverse.tuneberth"
PACKAGE = "tuneberth"
REPOSITORY = Path(__file__).resolve().parent.parent
ARCHITECTURES = {62: ("amd64", "x64"), 183: ("arm64", "arm64")}
MIME_EXTENSIONS = {
    "audio/mpeg": ("mp3",),
    "audio/flac": ("flac",),
    "audio/x-wav": ("wav",),
    "audio/mp4": ("m4a", "mp4a"),
    "audio/aac": ("aac",),
    "audio/ogg": ("ogg",),
    "audio/x-opus+ogg": ("opus",),
    "audio/x-ms-wma": ("wma",),
    "audio/x-alac": ("alac",),
    "audio/x-ape": ("ape",),
    "audio/x-aiff": ("aiff", "aif"),
    "audio/x-wavpack": ("wv",),
    "audio/x-dsf": ("dsf",),
    "audio/x-dff": ("dff",),
}
MIME_ALIASES = ("audio/x-flac", "audio/wav", "audio/x-m4a", "audio/x-vorbis+ogg")


class PackagingFailure(RuntimeError):
    pass


def command(arguments: list[str], *, cwd: Path | None = None, env: dict[str, str] | None = None) -> str:
    result = subprocess.run(arguments, cwd=cwd, env=env, capture_output=True, text=True, check=False)
    if result.returncode != 0:
        raise PackagingFailure(f"{arguments[0]} failed ({result.returncode}): {result.stderr.strip() or result.stdout.strip()}")
    return result.stdout


def digest(path: Path) -> str:
    result = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(block)
    return result.hexdigest()


def elf_architecture(path: Path) -> str | None:
    with path.open("rb") as stream:
        header = stream.read(20)
    if header[:4] != b"\x7fELF":
        return None
    if len(header) != 20 or header[4] != 2 or header[5] != 1:
        raise PackagingFailure(f"Only little-endian ELF64 is supported: {path.name}")
    machine = struct.unpack_from("<H", header, 18)[0]
    if machine not in ARCHITECTURES:
        raise PackagingFailure(f"Unsupported ELF machine {machine}: {path.name}")
    return ARCHITECTURES[machine][0]


def snapshot(directory: Path) -> dict[str, dict[str, int | str]]:
    if directory.is_symlink() or not directory.is_dir():
        raise PackagingFailure("The bundle must be an ordinary directory")
    records = {}
    for path in sorted(directory.rglob("*")):
        metadata = path.lstat()
        if stat.S_ISLNK(metadata.st_mode) or not (stat.S_ISDIR(metadata.st_mode) or stat.S_ISREG(metadata.st_mode)):
            raise PackagingFailure(f"Bundle links and special files are not packaged: {path.relative_to(directory)}")
        if metadata.st_mode & (stat.S_ISUID | stat.S_ISGID):
            raise PackagingFailure(f"Bundle has privileged file permissions: {path.relative_to(directory)}")
        if stat.S_ISREG(metadata.st_mode):
            records[path.relative_to(directory).as_posix()] = {
                "size": metadata.st_size,
                "mtime_ns": metadata.st_mtime_ns,
                "mode": stat.S_IMODE(metadata.st_mode),
                "sha256": digest(path),
            }
    return records


def bundle_version(bundle: Path) -> tuple[str, str]:
    manifest = bundle / "data/flutter_assets/version.json"
    try:
        if manifest.stat().st_size > 16384:
            raise PackagingFailure("The version manifest is oversized")
        value = json.loads(manifest.read_text(encoding="utf-8"))
        version, build = value["version"], str(value["build_number"])
        if value["app_name"] != PACKAGE or value["package_name"] != PACKAGE:
            raise PackagingFailure("The Release bundle belongs to another application")
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise PackagingFailure("The Release bundle has no valid application version") from error
    if not isinstance(version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z]+(?:[.-][0-9A-Za-z]+)*)?", version):
        raise PackagingFailure("The built application version cannot be represented safely in Debian metadata")
    if not re.fullmatch(r"[1-9][0-9]{0,8}", build):
        raise PackagingFailure("The built application number is invalid")
    return version, build


def validate_bundle(bundle: Path) -> tuple[str, str, dict[str, dict[str, int | str]]]:
    records = snapshot(bundle)
    required = (
        "tuneberth", "lib/libapp.so", "lib/libflutter_linux_gtk.so", "data/icudtl.dat",
        "data/flutter_assets/AssetManifest.bin", "data/flutter_assets/assets/images/app_icon.png",
        "data/flutter_assets/NOTICES.Z",
    )
    if any(name not in records or records[name]["size"] == 0 for name in required):
        raise PackagingFailure("Select a complete Flutter Linux Release bundle with its AOT library and assets")
    if "data/flutter_assets/kernel_blob.bin" in records:
        raise PackagingFailure("Debug bundles are not distribution packages")
    cmake_cache = bundle.parent / "CMakeCache.txt"
    if cmake_cache.exists():
        if cmake_cache.is_symlink() or not cmake_cache.is_file():
            raise PackagingFailure("The bundle build configuration must be an ordinary file")
        modes = re.findall(r"^CMAKE_BUILD_TYPE:STRING=(.+)$", cmake_cache.read_text(encoding="utf-8"), re.MULTILINE)
        if modes != ["Release"]:
            raise PackagingFailure("The adjacent build configuration is not Release")
    if not int(records["tuneberth"]["mode"]) & stat.S_IXUSR:
        raise PackagingFailure("The player executable is not executable")
    architecture = elf_architecture(bundle / "tuneberth")
    if architecture is None:
        raise PackagingFailure("The player executable is not ELF")
    for name in records:
        found = elf_architecture(bundle / name)
        if found is not None and found != architecture:
            raise PackagingFailure(f"The bundle contains a foreign-architecture ELF: {name}")
    version, build = bundle_version(bundle)
    return architecture, f"{version.replace('-', '~', 1)}+{build}", records


def check_supported_extensions() -> None:
    source = (REPOSITORY / "lib/core/network/open115_config.dart").read_text(encoding="utf-8")
    match = re.search(r"audioExtensions\s*=\s*\{([^}]+)\}", source)
    actual = set(re.findall(r"'([a-z0-9]+)'", match[1])) if match else set()
    packaged = {extension for values in MIME_EXTENSIONS.values() for extension in values}
    if actual != packaged:
        raise PackagingFailure("Packaging audio types differ from the player's supported extensions; update MIME_EXTENSIONS")


def desktop_entry() -> str:
    types = ";".join((*MIME_EXTENSIONS, *MIME_ALIASES)) + ";"
    return f"""[Desktop Entry]
Type=Application
Version=1.0
Name=Tuneberth
Name[zh_CN]=听泊
GenericName=Music Player
GenericName[zh_CN]=音乐播放器
Comment=Play local and 115 cloud music
Comment[zh_CN]=播放本地收藏与115网盘音乐
Exec=tuneberth -- %F
TryExec=tuneberth
Icon={APP_ID}
Terminal=false
Categories=AudioVideo;Audio;Player;
MimeType={types}
StartupWMClass={APP_ID}
Keywords=Music;Audio;115;
Keywords[zh_CN]=音乐;音频;网盘;
"""


def mime_definitions() -> bytes:
    namespace = "http://www.freedesktop.org/standards/shared-mime-info"
    ET.register_namespace("", namespace)
    root = ET.Element(f"{{{namespace}}}mime-info")
    for mime, extension, comment in (
        ("audio/x-alac", "alac", "Apple Lossless audio"),
        ("audio/x-dsf", "dsf", "DSD Stream File audio"),
        ("audio/x-dff", "dff", "DSD Interchange File audio"),
        ("audio/mp4", "mp4a", None),
    ):
        entry = ET.SubElement(root, f"{{{namespace}}}mime-type", {"type": mime})
        if comment:
            ET.SubElement(entry, f"{{{namespace}}}comment").text = comment
            ET.SubElement(entry, f"{{{namespace}}}icon", {"name": "audio-x-generic"})
        ET.SubElement(entry, f"{{{namespace}}}glob", {"pattern": f"*.{extension}"})
    ET.indent(root, space="  ")
    return ET.tostring(root, encoding="utf-8", xml_declaration=True) + b"\n"


def normalize_native_assets(installation: Path, architecture: str) -> None:
    expected_platform = "linux_arm64" if architecture == "arm64" else "linux_x64"
    for relative in ("lib/native_assets.json", "data/flutter_assets/NativeAssetsManifest.json"):
        path = installation / relative
        if not path.exists():
            continue
        try:
            value = json.loads(path.read_text(encoding="utf-8"))
            if value.get("format-version") != [1, 0, 0] or not isinstance(value.get("native-assets"), dict):
                raise PackagingFailure("Native asset metadata uses an unsupported format")
            for platform, entries in value["native-assets"].items():
                if platform != expected_platform or not isinstance(entries, dict):
                    raise PackagingFailure("Native asset metadata contains a different target platform")
                for reference in entries.values():
                    if not isinstance(reference, list) or len(reference) != 2 or reference[0] != "absolute" or not isinstance(reference[1], str):
                        raise PackagingFailure("Native asset metadata contains an unsupported lookup")
                    name = Path(reference[1]).name
                    if not name or not (installation / "lib" / name).is_file() or elf_architecture(installation / "lib" / name) != architecture:
                        raise PackagingFailure("Native asset metadata points outside the bundled runtime libraries")
                    reference[1] = name
            path.write_text(json.dumps(value, separators=(",", ":"), sort_keys=True) + "\n", encoding="utf-8")
        except (ValueError, KeyError, TypeError) as error:
            raise PackagingFailure("Native asset metadata cannot be made relocatable") from error


def dependency_metadata(stage: Path, working: Path, architecture: str) -> str:
    host_arch = command(["dpkg", "--print-architecture"]).strip()
    if host_arch != architecture:
        raise PackagingFailure(f"Build the package on a matching Debian/Ubuntu {architecture} host; this host is {host_arch}")
    debian = working / "debian"
    debian.mkdir()
    (debian / "control").write_text(
        f"Source: {PACKAGE}\nSection: sound\nPriority: optional\nMaintainer: Tuneberth contributors <noreply@users.noreply.github.com>\n\nPackage: {PACKAGE}\nArchitecture: {architecture}\nDescription: Tuneberth music player\n",
        encoding="utf-8",
    )
    library_dir = stage / "usr/lib/tuneberth/lib"
    elf_files = [path for path in sorted((stage / "usr/lib/tuneberth").rglob("*")) if path.is_file() and elf_architecture(path) is not None]
    output = command([
        "dpkg-shlibdeps", "-O", "--warnings=0",
        f"-l{library_dir}", f"-I{stage}", f"-x{PACKAGE}", *(f"-e{path}" for path in elf_files),
    ], cwd=working)
    lines = [line.removeprefix("shlibs:Depends=") for line in output.splitlines() if line.startswith("shlibs:Depends=")]
    if len(lines) != 1 or not lines[0]:
        raise PackagingFailure("System-library dependencies were not established")
    # libmpv is loaded dynamically, so it is absent from ELF NEEDED metadata.
    return lines[0] + ", libmpv2 (>= 0.35.0) | libmpv1 (>= 0.34.1), shared-mime-info, desktop-file-utils, hicolor-icon-theme"


def source_epoch(explicit: int | None) -> int:
    if explicit is not None:
        value = explicit
    elif "SOURCE_DATE_EPOCH" in os.environ:
        try:
            value = int(os.environ["SOURCE_DATE_EPOCH"])
        except ValueError as error:
            raise PackagingFailure("SOURCE_DATE_EPOCH must be a non-negative integer") from error
    else:
        value = int(command(["git", "show", "-s", "--format=%ct", "HEAD"], cwd=REPOSITORY).strip())
    if not 0 <= value <= 4_294_967_295:
        raise PackagingFailure("The source date epoch is outside the package timestamp range")
    return value


def normalize_permissions_and_times(stage: Path, epoch: int) -> None:
    for path in sorted(stage.rglob("*"), reverse=True):
        if not path.is_symlink():
            path.chmod(0o755 if path.is_dir() or path.relative_to(stage).as_posix() == "usr/lib/tuneberth/tuneberth" else 0o644)
        os.utime(path, (epoch, epoch), follow_symlinks=False)
    stage.chmod(0o755)
    os.utime(stage, (epoch, epoch))


def build_package(bundle: Path, output_directory: Path, revision: int, epoch: int, *, force: bool = False) -> Path:
    for executable in ("dpkg-deb", "dpkg-shlibdeps", "desktop-file-validate"):
        if shutil.which(executable) is None:
            raise PackagingFailure(f"Required tool is unavailable: {executable}")
    check_supported_extensions()
    bundle = bundle.absolute()
    canonical_bundle = bundle.resolve()
    output_directory = output_directory.absolute().resolve()
    if output_directory == canonical_bundle or output_directory.is_relative_to(canonical_bundle):
        raise PackagingFailure("Distribution output cannot be written inside its source bundle")
    if not 1 <= revision <= 999_999:
        raise PackagingFailure("The Debian package revision must be between 1 and 999999")
    architecture, built_version, before = validate_bundle(bundle)
    version = f"{built_version}-{revision}"
    output_directory.mkdir(parents=True, exist_ok=True)
    output = output_directory / f"{PACKAGE}_{version}_{architecture}.deb"
    sidecars = (Path(str(output) + ".sha256"), Path(str(output) + ".build.json"))
    if not force and any(path.exists() or path.is_symlink() for path in (output, *sidecars)):
        raise PackagingFailure(f"Distribution output already exists; choose another directory or use --force: {output.name}")
    if any(path.is_symlink() or (path.exists() and not path.is_file()) for path in (output, *sidecars)):
        raise PackagingFailure("Distribution outputs must be ordinary files; links and directories are never replaced")
    with tempfile.TemporaryDirectory(prefix="tuneberth-deb-") as temporary:
        working = Path(temporary)
        stage = working / "package"
        installation = stage / "usr/lib/tuneberth"
        installation.mkdir(parents=True)
        for name, record in before.items():
            source, target = bundle / name, installation / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source, target, follow_symlinks=False)
            if digest(target) != record["sha256"]:
                raise PackagingFailure("The source bundle changed while it was copied")
        if snapshot(bundle) != before:
            raise PackagingFailure("The source bundle changed while packaging; wait for its build to finish and retry")
        normalize_native_assets(installation, architecture)
        launcher = stage / "usr/bin/tuneberth"
        launcher.parent.mkdir(parents=True)
        launcher.symlink_to("../lib/tuneberth/tuneberth")
        desktop = stage / f"usr/share/applications/{APP_ID}.desktop"
        desktop.parent.mkdir(parents=True)
        desktop.write_text(desktop_entry(), encoding="utf-8")
        command(["desktop-file-validate", str(desktop)])
        mime = stage / f"usr/share/mime/packages/{APP_ID}.xml"
        mime.parent.mkdir(parents=True)
        mime.write_bytes(mime_definitions())
        icon = stage / f"usr/share/icons/hicolor/512x512/apps/{APP_ID}.png"
        icon.parent.mkdir(parents=True)
        shutil.copyfile(installation / "data/flutter_assets/assets/images/app_icon.png", icon)
        documentation = stage / "usr/share/doc/tuneberth"
        documentation.mkdir(parents=True)
        (documentation / "README").write_text(
            "Tuneberth music player\nSource: https://github.com/yzfh-ty/Tuneberth\n\n"
            "Open audio files with Tuneberth from your file manager or run:\n"
            "  tuneberth -- /absolute/path/to/song.flac\n\n"
            "Default application choices are managed by your desktop. Installing\n"
            "or removing this package does not set them or remove user audio,\n"
            "library data, credentials or offline downloads. Third-party notices\n"
            "are included in /usr/lib/tuneberth/data/flutter_assets/NOTICES.Z.\n",
            encoding="utf-8",
        )
        dependencies = dependency_metadata(stage, working, architecture)
        control = stage / "DEBIAN"
        control.mkdir()
        installed_size = math.ceil(sum(path.stat().st_size for path in stage.rglob("*") if path.is_file() and not path.is_symlink()) / 1024)
        (control / "control").write_text(
            f"Package: {PACKAGE}\nVersion: {version}\nArchitecture: {architecture}\n"
            f"Maintainer: Tuneberth contributors <noreply@users.noreply.github.com>\n"
            "Section: sound\nPriority: optional\n"
            f"Installed-Size: {installed_size}\nDepends: {dependencies}\n"
            "Recommends: gnome-keyring | keepassxc\n"
            "Homepage: https://github.com/yzfh-ty/Tuneberth\n"
            "Description: local and 115 cloud music player\n"
            " Tuneberth combines local audio and 115 cloud music with playlists,\n"
            " lyrics, offline copies and desktop media controls.\n",
            encoding="utf-8",
        )
        normalize_permissions_and_times(stage, epoch)
        fd, temporary_output = tempfile.mkstemp(prefix=f".{output.name}.", dir=output_directory)
        os.close(fd)
        pending = Path(temporary_output)
        try:
            env = dict(os.environ, SOURCE_DATE_EPOCH=str(epoch), DPKG_DEB_THREADS_MAX="1", LC_ALL="C")
            threads = ["--threads-max=1"] if "--threads-max" in command(["dpkg-deb", "--help"]) else []
            command(["dpkg-deb", "--root-owner-group", *threads, "--uniform-compression", "-Zxz", "-z6", "--build", str(stage), str(pending)], env=env)
            if snapshot(bundle) != before:
                raise PackagingFailure("The source bundle changed before publication; the candidate package was not published")
            package_digest = digest(pending)
            pending.chmod(0o644)
            os.replace(pending, output)
            sidecars[0].write_text(f"{package_digest}  {output.name}\n", encoding="utf-8")
            sidecars[1].write_text(json.dumps({
                "package": PACKAGE,
                "version": version,
                "architecture": architecture,
                "source_date_epoch": epoch,
                "sha256": package_digest,
                "depends": dependencies,
                "source_bundle_sha256": {name: record["sha256"] for name, record in before.items()},
                "supported_extensions": sorted({extension for values in MIME_EXTENSIONS.values() for extension in values}),
                "native_asset_lookup": "bundled library basenames",
            }, ensure_ascii=False, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        finally:
            pending.unlink(missing_ok=True)
    return output


def parser() -> argparse.ArgumentParser:
    result = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    result.add_argument("bundle", type=Path, help="complete build/linux/<platform>/release/bundle directory")
    result.add_argument("--output-dir", type=Path, default=REPOSITORY / "dist", help="artifact directory (default: repository dist/)")
    result.add_argument("--revision", type=int, default=1, help="Debian packaging revision (default: 1)")
    result.add_argument("--source-date-epoch", type=int, help="fixed package timestamp; otherwise SOURCE_DATE_EPOCH or Git HEAD time")
    result.add_argument("--force", action="store_true", help="replace this exact version/architecture package and its sidecars")
    return result


def main() -> int:
    arguments = parser().parse_args()
    try:
        output = build_package(arguments.bundle, arguments.output_dir, arguments.revision, source_epoch(arguments.source_date_epoch), force=arguments.force)
    except (PackagingFailure, OSError) as error:
        print(f"Packaging failed: {error}", file=sys.stderr)
        return 1
    print(f"Built {output}")
    print(f"SHA-256 {digest(output)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
