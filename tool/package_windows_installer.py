#!/usr/bin/env python3
"""Build a per-user Windows installer from an existing Flutter Release bundle.

Python 3.10+ and NSIS 3.08+ are required. Packaging does not install anything.
The input must be a real Windows build; fixture compilation is only a compiler
check and is never accepted by this command as a production installation proof.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path, PureWindowsPath
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile


REPOSITORY = Path(__file__).resolve().parent.parent
APP_ID = "de.tyverse.tuneberth"
ARCHITECTURES = {0x8664: "x64", 0xAA64: "arm64"}
SYSTEM_DLLS = {
    "advapi32.dll", "avicap32.dll", "avrt.dll", "bcrypt.dll", "bcryptprimitives.dll",
    "cabinet.dll", "cfgmgr32.dll", "comctl32.dll", "comdlg32.dll", "crypt32.dll",
    "cryptbase.dll", "cryptnet.dll", "d2d1.dll", "d3d9.dll", "d3d11.dll",
    "d3d12.dll", "d3dcompiler_47.dll", "dbghelp.dll", "dcomp.dll", "dnsapi.dll", "dwmapi.dll",
    "dwrite.dll", "dxgi.dll", "dxva2.dll", "gdi32.dll", "gdiplus.dll", "hid.dll",
    "imm32.dll", "iphlpapi.dll", "kernel32.dll", "kernelbase.dll", "mf.dll",
    "mfcore.dll", "mfplat.dll", "mfreadwrite.dll", "mfuuid.dll", "mpr.dll", "msacm32.dll",
    "msimg32.dll", "msvcrt.dll", "ncrypt.dll", "netapi32.dll", "normaliz.dll",
    "ntdll.dll", "ole32.dll", "oleacc.dll", "oleaut32.dll", "opengl32.dll", "pdh.dll",
    "powrprof.dll", "propsys.dll", "psapi.dll", "rpcrt4.dll", "secur32.dll",
    "sensapi.dll", "setupapi.dll", "shell32.dll", "shlwapi.dll", "sspicli.dll",
    "ucrtbase.dll", "uiautomationcore.dll", "user32.dll", "userenv.dll", "usp10.dll", "uxtheme.dll",
    "version.dll", "wer.dll", "winhttp.dll", "wininet.dll", "winmm.dll",
    "winnsi.dll", "winspool.drv", "wintrust.dll", "wldap32.dll", "ws2_32.dll",
    "wtsapi32.dll", "xinput1_4.dll",
}
RESERVED = re.compile(r"^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)", re.I)
MAX_FILE_BYTES = 512 * 1024 * 1024
MAX_BUNDLE_BYTES = 2 * 1024 * 1024 * 1024


class PackagingFailure(RuntimeError):
    pass


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def relative_name(value: str) -> str:
    parts = value.split("/")
    if not value or len(value) > 2048 or any(
        part in ("", ".", "..") or part[-1:] in (" ", ".")
        or any(ord(c) < 32 or c in '<>:"\\|?*' for c in part)
        or RESERVED.match(part) for part in parts
    ):
        raise PackagingFailure(f"Invalid Windows payload name: {value}")
    return value


def aot_elf_architecture(path: Path, *, windows_product: bool = False, expected_sha256: str | None = None) -> str:
    """Windows uses Flutter's app-aot-elf snapshot, not a PE shared library."""
    if not 64 <= path.stat().st_size <= MAX_FILE_BYTES:
        raise PackagingFailure("The AOT snapshot has an invalid size")
    raw = path.read_bytes()
    if expected_sha256 is not None and hashlib.sha256(raw).hexdigest() != expected_sha256:
        raise PackagingFailure("The AOT snapshot changed while it was validated")
    if raw[:7] != b"\x7fELF\x02\x01\x01":
        raise PackagingFailure("The Windows AOT snapshot must be little-endian ELF64")
    kind, machine, version, _, phoff, shoff, _, size, phsize, phcount, shsize, shcount, _ = struct.unpack_from("<HHIQQQIHHHHHH", raw, 16)
    architecture = {62: "x64", 183: "arm64"}.get(machine)
    if kind != 3 or version != 1 or size != 64 or architecture is None or phsize != 56 or not 1 <= phcount <= 128 or shsize != 64 or not 1 <= shcount <= 4096:
        raise PackagingFailure("The AOT ELF header is invalid or unsupported")
    if phoff + phcount * phsize > len(raw) or shoff + shcount * shsize > len(raw):
        raise PackagingFailure("The AOT ELF tables are truncated")
    loads = []
    for index in range(phcount):
        ptype, flags, offset, address, _, filesz, memsz, _ = struct.unpack_from("<IIQQQQQQ", raw, phoff + index * 56)
        if filesz > memsz or offset + filesz > len(raw):
            raise PackagingFailure("The AOT ELF segment is truncated")
        if ptype == 1:
            loads.append((address, address + memsz, flags, offset, filesz))
    sections = [struct.unpack_from("<IIQQQQIIQQ", raw, shoff + index * 64) for index in range(shcount)]
    symbols = {}
    for section in sections:
        _, stype, _, _, offset, length, link, _, _, stride = section
        if stype != 11:
            continue
        if stride != 24 or length % stride or offset + length > len(raw) or link >= len(sections):
            raise PackagingFailure("The AOT symbol table is invalid")
        strings = sections[link]
        if strings[1] != 3 or strings[4] + strings[5] > len(raw):
            raise PackagingFailure("The AOT symbol strings are invalid")
        names = raw[strings[4]:strings[4] + strings[5]]
        for start in range(offset, offset + length, 24):
            name, info, _, section_index, address, byte_size = struct.unpack_from("<IBBHQQ", raw, start)
            if name >= len(names):
                raise PackagingFailure("Invalid AOT symbol name")
            end = names.find(b"\0", name, min(name + 512, len(names)))
            if end < 0:
                raise PackagingFailure("Unterminated AOT symbol name")
            text = names[name:end].decode("ascii", errors="replace")
            if section_index and info >> 4 == 1 and byte_size and address:
                symbols[text] = (address, byte_size)
    current = {"_kDartSnapshotData", "_kDartSnapshotText"}
    legacy = {"kDartVmSnapshotData", "kDartVmSnapshotInstructions", "kDartIsolateSnapshotData", "kDartIsolateSnapshotInstructions"}
    expected = current if current <= symbols.keys() else legacy
    if not expected <= symbols.keys():
        raise PackagingFailure("The AOT ELF is missing its Dart snapshot symbols")
    for name in expected:
        address, length = symbols[name]
        if not any(start <= address and address + length <= end for start, end, _, _, _ in loads):
            raise PackagingFailure("A Dart snapshot symbol lies outside the loaded image")
        if ("Text" in name or "Instructions" in name) and not any(start <= address and address + length <= end and flags & 1 for start, end, flags, _, _ in loads):
            raise PackagingFailure("The Dart instructions are not executable")
    if windows_product:
        name = "_kDartSnapshotData" if current <= symbols.keys() else "kDartVmSnapshotData"
        address, byte_size = symbols[name]
        candidates = [offset + address - start for start, _, _, offset, file_size in loads
                      if start <= address and address + min(byte_size, 16384) <= start + file_size]
        if len(candidates) != 1 or byte_size < 54:
            raise PackagingFailure("The AOT snapshot feature header is outside its data symbol")
        header = raw[candidates[0]:candidates[0] + min(byte_size, 16384)]
        magic, snapshot_length, snapshot_kind = struct.unpack_from("<IQQ", header)
        if magic != 0xDCDCF5F5 or not 54 <= snapshot_length <= byte_size or snapshot_kind != 2 or not re.fullmatch(b"[a-f0-9]{32}", header[20:52]):
            raise PackagingFailure("The Dart AOT feature header is invalid")
        end = header.find(b"\0", 52)
        if end < 0:
            raise PackagingFailure("The Dart AOT feature header is unterminated")
        try:
            features = set(header[52:end].decode("ascii").split())
        except UnicodeDecodeError as error:
            raise PackagingFailure("The Dart AOT feature header is not ASCII") from error
        if "product" not in features or "windows" not in features or architecture not in features or features & {"linux", "android", "macos", "ios", "non-product"}:
            raise PackagingFailure("The AOT snapshot is not a product Windows snapshot for this architecture")
    return architecture


class PortableExecutable:
    """Bounded PE32+ header, dependency and VERSIONINFO reader."""

    def __init__(self, path: Path):
        self.path = path
        if not 64 <= path.stat().st_size <= MAX_FILE_BYTES:
            raise PackagingFailure(f"Invalid PE size: {path.name}")
        self.data = path.read_bytes()
        if self.data[:2] != b"MZ":
            raise PackagingFailure(f"Not a Windows PE binary: {path.name}")
        offset = self.u32(0x3C)
        if offset > 1024 * 1024 or self.part(offset, 4) != b"PE\0\0":
            raise PackagingFailure(f"Invalid PE header: {path.name}")
        machine, count = struct.unpack_from("<HH", self.part(offset + 4, 20))
        if machine not in ARCHITECTURES or not 1 <= count <= 96:
            raise PackagingFailure(f"Unsupported PE architecture: {path.name}")
        self.architecture = ARCHITECTURES[machine]
        optional_size, characteristics = struct.unpack_from("<HH", self.data, offset + 20)
        self.is_dll = bool(characteristics & 0x2000)
        if not characteristics & 0x0002 or optional_size < 240:
            raise PackagingFailure(f"Not an executable PE32+ image: {path.name}")
        optional = offset + 24
        if self.u16(optional) != 0x20B:
            raise PackagingFailure(f"Only PE32+ images are packaged: {path.name}")
        self.part(optional, optional_size)
        self.header_size = self.u32(optional + 60)
        number = self.u32(optional + 108)
        if not 3 <= number <= 16 or optional_size < 112 + number * 8:
            raise PackagingFailure(f"Invalid PE data directories: {path.name}")
        self.directories = [struct.unpack_from("<II", self.data, optional + 112 + index * 8) for index in range(number)]
        table = optional + optional_size
        self.sections = []
        for index in range(count):
            entry = self.part(table + index * 40, 40)
            virtual_size, address, size, raw = struct.unpack_from("<IIII", entry, 8)
            if size:
                self.part(raw, size)
            self.sections.append((address, virtual_size, raw, size))

    def part(self, offset: int, count: int) -> bytes:
        if offset < 0 or count < 0 or offset + count > len(self.data):
            raise PackagingFailure(f"Truncated PE structure: {self.path.name}")
        return self.data[offset:offset + count]

    def u16(self, offset: int) -> int:
        return struct.unpack("<H", self.part(offset, 2))[0]

    def u32(self, offset: int) -> int:
        return struct.unpack("<I", self.part(offset, 4))[0]

    def rva(self, address: int, count: int) -> int:
        matches = [raw + address - start for start, virtual, raw, size in self.sections
                   if start <= address and address + count <= start + size]
        if len(matches) == 1:
            self.part(matches[0], count)
            return matches[0]
        if not matches and 0 <= address < self.header_size and address + count <= self.header_size:
            self.part(address, count)
            return address
        raise PackagingFailure(f"Unresolved PE address: {self.path.name}")

    def c_string(self, address: int) -> str:
        start = self.rva(address, 1)
        end = self.data.find(b"\0", start, min(len(self.data), start + 256))
        if end < 0:
            raise PackagingFailure(f"Unbounded imported library name: {self.path.name}")
        try:
            name = self.data[start:end].decode("ascii").lower()
        except UnicodeDecodeError as error:
            raise PackagingFailure("Invalid imported library name") from error
        if not re.fullmatch(r"[a-z0-9_.+-]+\.(?:dll|drv)", name):
            raise PackagingFailure(f"Invalid imported library name: {self.path.name}")
        return name

    def imports(self) -> set[str]:
        address, size = self.directories[1]
        if not address and not size:
            return self.delayed_imports()
        if not address or not 20 <= size <= 1024 * 1024:
            raise PackagingFailure(f"Invalid import table: {self.path.name}")
        start = self.rva(address, size)
        result = set()
        for index in range(min(size // 20, 4096)):
            entry = struct.unpack_from("<IIIII", self.data, start + index * 20)
            if entry == (0, 0, 0, 0, 0):
                return result | self.delayed_imports()
            result.add(self.c_string(entry[3]))
        raise PackagingFailure(f"Import table has no terminator: {self.path.name}")

    def delayed_imports(self) -> set[str]:
        if len(self.directories) <= 13:
            return set()
        address, size = self.directories[13]
        if not address and not size:
            return set()
        if not address or not 32 <= size <= 1024 * 1024:
            raise PackagingFailure(f"Invalid delayed import table: {self.path.name}")
        start = self.rva(address, size)
        result = set()
        for index in range(min(size // 32, 4096)):
            entry = struct.unpack_from("<8I", self.data, start + index * 32)
            if entry == (0,) * 8:
                return result
            if entry[0] != 1:
                raise PackagingFailure(f"Unsupported delayed import address format: {self.path.name}")
            result.add(self.c_string(entry[1]))
        raise PackagingFailure(f"Delayed import table has no terminator: {self.path.name}")

    def version_info(self) -> tuple[tuple[int, int, int, int], dict[str, str]]:
        address, size = self.directories[2]
        if not address or not 16 <= size <= 4 * 1024 * 1024:
            raise PackagingFailure("The player has no bounded VERSIONINFO resource")
        base = self.rva(address, size)

        def entries(relative: int):
            if not 0 <= relative <= size - 16:
                raise PackagingFailure("Invalid resource directory")
            count = self.u16(base + relative + 12) + self.u16(base + relative + 14)
            if count > 4096 or relative + 16 + count * 8 > size:
                raise PackagingFailure("Invalid resource entries")
            return [struct.unpack_from("<II", self.data, base + relative + 16 + index * 8) for index in range(count)]

        roots = [target & 0x7FFFFFFF for kind, target in entries(0) if kind == 16 and target & 0x80000000]
        resources = []
        for root in roots:
            for _, name in entries(root):
                if not name & 0x80000000:
                    raise PackagingFailure("Invalid VERSIONINFO name directory")
                for _, target in entries(name & 0x7FFFFFFF):
                    if target & 0x80000000 or target > size - 16:
                        raise PackagingFailure("Invalid VERSIONINFO data entry")
                    rva, length = struct.unpack_from("<II", self.data, base + target)
                    if not 52 <= length <= 1024 * 1024:
                        raise PackagingFailure("Invalid VERSIONINFO size")
                    resources.append(self.part(self.rva(rva, length), length))
        if len(resources) != 1:
            raise PackagingFailure("Exactly one player VERSIONINFO resource is required")
        raw = resources[0]

        def block(offset: int, limit: int):
            if offset + 6 > limit:
                raise PackagingFailure("Truncated VERSIONINFO block")
            length, value_length, kind = struct.unpack_from("<HHH", raw, offset)
            end = offset + length
            if length < 8 or end > limit or kind not in (0, 1):
                raise PackagingFailure("Invalid VERSIONINFO block")
            cursor = offset + 6
            chars = []
            while cursor + 2 <= end:
                char = struct.unpack_from("<H", raw, cursor)[0]
                cursor += 2
                if not char:
                    break
                chars.append(char)
            else:
                raise PackagingFailure("VERSIONINFO key is unterminated")
            key = bytes().join(struct.pack("<H", char) for char in chars).decode("utf-16-le")
            value_start = (cursor + 3) & ~3
            value_end = value_start + value_length * (2 if kind else 1)
            if value_end > end:
                raise PackagingFailure("VERSIONINFO value exceeds its block")
            return key, raw[value_start:value_end], (value_end + 3) & ~3, end

        key, fixed, cursor, end = block(0, len(raw))
        if key != "VS_VERSION_INFO" or len(fixed) != 52:
            raise PackagingFailure("Invalid fixed player version")
        fields = struct.unpack("<13I", fixed)
        if fields[0] != 0xFEEF04BD or fields[6] & fields[7] & 1 or fields[9] != 1:
            raise PackagingFailure("The player version is missing or marked Debug")
        version = (fields[2] >> 16, fields[2] & 0xFFFF, fields[3] >> 16, fields[3] & 0xFFFF)
        if version != (fields[4] >> 16, fields[4] & 0xFFFF, fields[5] >> 16, fields[5] & 0xFFFF):
            raise PackagingFailure("The product and file version differ")
        strings = {}

        def visit(start: int, stop: int, depth: int):
            if depth > 4:
                raise PackagingFailure("VERSIONINFO nesting exceeds its limit")
            while start + 6 <= stop:
                name, value, children, next_block = block(start, stop)
                if value and name in {"ProductName", "OriginalFilename", "InternalName", "FileVersion", "ProductVersion"}:
                    try:
                        text = value.decode("utf-16-le").rstrip("\0")
                    except UnicodeDecodeError as error:
                        raise PackagingFailure("Invalid version string") from error
                    if name in strings and strings[name] != text:
                        raise PackagingFailure("Conflicting player version strings")
                    strings[name] = text
                if children + 6 <= next_block:
                    visit(children, next_block, depth + 1)
                start = (next_block + 3) & ~3
        visit(cursor, end, 0)
        return version, strings


def snapshot(bundle: Path) -> dict[str, dict[str, int | str]]:
    if bundle.is_symlink() or not bundle.is_dir():
        raise PackagingFailure("Select an ordinary Windows Release directory")
    records = {}
    folded = set()
    total = 0
    for path in sorted(bundle.rglob("*")):
        metadata = path.lstat()
        if stat.S_ISLNK(metadata.st_mode) or not (stat.S_ISREG(metadata.st_mode) or stat.S_ISDIR(metadata.st_mode)):
            raise PackagingFailure("Bundle links and special files are not packaged")
        if not path.is_file():
            continue
        name = relative_name(path.relative_to(bundle).as_posix())
        if name.casefold() in folded or name.startswith(".tuneberth-") or name.casefold() == "uninstall.exe":
            raise PackagingFailure("Duplicate or reserved installer payload path")
        folded.add(name.casefold())
        total += metadata.st_size
        if len(records) >= 10000 or metadata.st_size > MAX_FILE_BYTES or total > MAX_BUNDLE_BYTES:
            raise PackagingFailure("The bundle exceeds the packaging size limit")
        records[name] = {"bytes": metadata.st_size, "mtime_ns": metadata.st_mtime_ns, "sha256": sha256(path)}
    return records


def supported_extensions() -> list[str]:
    source = (REPOSITORY / "lib/core/network/open115_config.dart").read_text(encoding="utf-8")
    match = re.search(r"audioExtensions\s*=\s*\{([^}]+)\}", source)
    result = sorted(set(re.findall(r"'([a-z0-9]+)'", match[1]))) if match else []
    if not result or len(result) > 64:
        raise PackagingFailure("The player's supported audio types are unavailable")
    return result


def required_plugins() -> list[str]:
    source = (REPOSITORY / "windows/flutter/generated_plugins.cmake").read_text(encoding="utf-8")
    match = re.search(r"list\(APPEND FLUTTER_PLUGIN_LIST\s+([^)]*)\)", source)
    names = re.findall(r"[a-z0-9_]+", match[1]) if match else []
    if not names:
        raise PackagingFailure("Build Windows first so its generated plugin list is present")
    return [name + "_plugin.dll" for name in names]


def validate_bundle(bundle: Path) -> tuple[str, str, tuple[int, int, int, int], dict]:
    if bundle.name.casefold() != "release":
        raise PackagingFailure("Select the runner/Release output of flutter build windows --release")
    records = snapshot(bundle)
    required = ["tuneberth.exe", "flutter_windows.dll", "libmpv-2.dll", "data/app.so", "data/icudtl.dat",
                "data/flutter_assets/version.json", "data/flutter_assets/AssetManifest.bin",
                "data/flutter_assets/NOTICES.Z", "data/flutter_assets/assets/images/app_icon.png", *required_plugins()]
    if any(name not in records or not records[name]["bytes"] for name in required):
        raise PackagingFailure("The complete player, AOT, audio/plugin libraries and assets must be present")
    if "data/flutter_assets/kernel_blob.bin" in records:
        raise PackagingFailure("Debug bundles cannot become distribution installers")
    manifest = bundle / "data/flutter_assets/version.json"
    if manifest.stat().st_size > 16384:
        raise PackagingFailure("The application version manifest is oversized")
    try:
        manifest_bytes = manifest.read_bytes()
        if hashlib.sha256(manifest_bytes).hexdigest() != records['data/flutter_assets/version.json']['sha256']:
            raise PackagingFailure("The application version changed while it was validated")
        value = json.loads(manifest_bytes.decode("utf-8-sig"))
        version, build = value["version"], str(value["build_number"])
        has_flutter_version = "flutter_version" in value
        flutter_version = value.get("flutter_version")
        if value["app_name"].lower() != "tuneberth" or value["package_name"].lower() != "tuneberth":
            raise PackagingFailure("The bundle belongs to another application")
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        raise PackagingFailure("The built application version is invalid") from error
    if not isinstance(version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z]+(?:[.-][0-9A-Za-z]+)*)?", version) or not re.fullmatch(r"(?:0|[1-9][0-9]{0,4})", build):
        raise PackagingFailure("The version cannot be safely represented in installer metadata")
    numeric = (*map(int, version.split("-")[0].split(".")), int(build))
    if any(number > 65535 for number in numeric):
        raise PackagingFailure("Windows version fields cannot exceed 65535")
    player = PortableExecutable(bundle / "tuneberth.exe")
    if hashlib.sha256(player.data).hexdigest() != records['tuneberth.exe']['sha256']:
        raise PackagingFailure("The player changed while it was validated")
    if player.is_dll:
        raise PackagingFailure("The player entry point is a DLL")
    fixed, strings = player.version_info()
    if fixed != numeric or strings.get("ProductName") != "Tuneberth" or strings.get("InternalName") != "tuneberth" or strings.get("OriginalFilename") != "tuneberth.exe":
        raise PackagingFailure("The runner VERSIONINFO does not match the built application")
    expected_version = version + "+" + build
    if has_flutter_version:
        # Flutter --build-name without --build-number keeps no '+' suffix and
        # maps the runner's numeric build field to zero. Preserve that exact
        # build identity instead of manufacturing a '+0' suffix.
        if not isinstance(flutter_version, str) or (flutter_version != expected_version and not (build == "0" and flutter_version == version)):
            raise PackagingFailure("The Flutter version metadata differs from its version name or build number")
        expected_version = flutter_version
    if strings.get("FileVersion") != expected_version or strings.get("ProductVersion") != expected_version:
        raise PackagingFailure("The runner and asset version strings differ")
    if aot_elf_architecture(bundle / "data/app.so", windows_product=True, expected_sha256=records['data/app.so']['sha256']) != player.architecture:
        raise PackagingFailure("The AOT snapshot architecture differs from the player")
    binaries = {}
    for name in records:
        path = bundle / name
        with path.open("rb") as stream:
            magic = stream.read(2)
        if magic == b"MZ" or name.lower().endswith((".exe", ".dll")):
            image = PortableExecutable(path)
            if hashlib.sha256(image.data).hexdigest() != records[name]['sha256']:
                raise PackagingFailure(f"The PE image changed while it was validated: {name}")
            if image.architecture != player.architecture:
                raise PackagingFailure(f"Mixed Windows architectures: {name}")
            if name.lower().endswith(".dll") and not image.is_dll:
                raise PackagingFailure(f"Expected a Windows shared library: {name}")
            binaries[name] = image
    return player.architecture, expected_version, numeric, {"files": records, "binaries": binaries}


def validate_dependencies(binaries: dict[str, PortableExecutable], names: set[str]) -> None:
    root_dlls = {name.lower() for name in names if "/" not in name and name.lower().endswith(".dll")}
    missing = {}
    for name, image in binaries.items():
        absent = [library for library in image.imports() if library not in root_dlls and library not in SYSTEM_DLLS
                  and not library.startswith(("api-ms-win-", "ext-ms-win-"))]
        if absent:
            missing[name] = sorted(absent)
    if missing:
        raise PackagingFailure("Missing app-local runtime dependencies; supply the matching Visual C++ redistributable DLL directory: " + json.dumps(missing, sort_keys=True))


def nsis_string(value: str) -> str:
    if any(ord(char) < 32 for char in value):
        raise PackagingFailure("Control characters cannot enter NSIS source")
    return '"' + value.replace("$", "$$").replace('"', '$\\"') + '"'


def normalize_native_assets(payload: Path, architecture: str) -> None:
    expected = "windows_x64" if architecture == "x64" else "windows_arm64"
    for relative in ("native_assets.json", "data/flutter_assets/NativeAssetsManifest.json"):
        path = payload / relative
        if not path.exists():
            continue
        try:
            value = json.loads(path.read_text(encoding="utf-8"))
            if value.get("format-version") != [1, 0, 0] or not isinstance(value.get("native-assets"), dict):
                raise PackagingFailure("Unsupported native asset metadata")
            for platform, entries in value["native-assets"].items():
                if platform != expected or not isinstance(entries, dict):
                    raise PackagingFailure("Foreign native asset platform")
                for reference in entries.values():
                    if not isinstance(reference, list) or len(reference) != 2 or reference[0] != "absolute" or not isinstance(reference[1], str):
                        raise PackagingFailure("Unsupported native library lookup")
                    name = PureWindowsPath(reference[1]).name
                    library = payload / name
                    if not library.is_file() or PortableExecutable(library).architecture != architecture:
                        raise PackagingFailure("Native assets must resolve to matching app-local DLLs")
                    reference[1] = name
            path.write_text(json.dumps(value, sort_keys=True, separators=(",", ":")), encoding="utf-8")
        except (ValueError, AttributeError, TypeError) as error:
            raise PackagingFailure("Invalid native asset metadata") from error


def flatten_payload(payload: Path, packed: Path, records: dict) -> dict:
    """Logical paths remain JSON data; no user path enters NSIS source code."""
    packed.mkdir()
    result = {}
    for index, (name, record) in enumerate(sorted(records.items())):
        storage = f"{index:06d}.bin"
        destination = packed / storage
        shutil.copyfile(payload / name, destination, follow_symlinks=False)
        if sha256(destination) != record['sha256']:
            raise PackagingFailure('The payload changed while it was flattened')
        result[name] = {'bytes': record['bytes'], 'sha256': record['sha256'], 'packedName': storage}
    return result


def generate_nsis(payload: Path, script: Path, catalog: Path, output: Path, version: str, numeric: tuple[int, ...], architecture: str, *, compiler_fixture: bool = False) -> str:
    working = payload.parent
    def source_name(path: Path) -> str:
        name = path.relative_to(working).as_posix()
        if not re.fullmatch(r"[a-zA-Z0-9_./-]+", name) or '..' in name.split('/'):
            raise PackagingFailure('Only controlled ASCII compiler resources enter NSIS source')
        return nsis_string(name)
    lines = [
        'Unicode true', '!include "MUI2.nsh"', '!include "LogicLib.nsh"', '!include "x64.nsh"',
        'Icon "setup.ico"', 'UninstallIcon "setup.ico"',
        'RequestExecutionLevel user', 'SetCompressor /SOLID lzma', 'SetCompressorDictSize 32',
        'Name "Tuneberth · 听泊"', f'OutFile {source_name(output)}',
        'InstallDir "$LOCALAPPDATA\\Programs\\Tuneberth"',
        'VIProductVersion "' + '.'.join(map(str, numeric)) + '"',
        'VIAddVersionKey "ProductName" "Tuneberth"', f'VIAddVersionKey "ProductVersion" {nsis_string(version)}',
        'VIAddVersionKey "FileDescription" "Tuneberth per-user installer"',
        'VIAddVersionKey "LegalCopyright" "Copyright (C) 2026 Tyverse"',
        '!define MUI_ABORTWARNING', '!insertmacro MUI_PAGE_WELCOME', '!insertmacro MUI_PAGE_COMPONENTS',
        '!insertmacro MUI_PAGE_INSTFILES', '!insertmacro MUI_PAGE_FINISH',
        '!insertmacro MUI_UNPAGE_CONFIRM', '!insertmacro MUI_UNPAGE_INSTFILES',
        '!insertmacro MUI_LANGUAGE "English"', '!insertmacro MUI_LANGUAGE "SimpChinese"',
        'Var DesktopChoice', 'Var AssociationChoice', 'Var PowerShellPath',
        'Function FindPowerShell',
        '  StrCpy $PowerShellPath "$WINDIR\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"',
        '  ${If} ${RunningX64}',
        '    StrCpy $PowerShellPath "$WINDIR\\Sysnative\\WindowsPowerShell\\v1.0\\powershell.exe"',
        '  ${EndIf}',
        'FunctionEnd',
        'Function un.FindPowerShell',
        '  StrCpy $PowerShellPath "$WINDIR\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"',
        '  ${If} ${RunningX64}',
        '    StrCpy $PowerShellPath "$WINDIR\\Sysnative\\WindowsPowerShell\\v1.0\\powershell.exe"',
        '  ${EndIf}',
        'FunctionEnd',
        'Section "播放器 / Player" SEC_PLAYER', '  SectionIn RO', 'SectionEnd',
        'Section "桌面快捷方式 / Desktop shortcut" SEC_DESKTOP', 'SectionEnd',
        'Section "音频打开方式 / Audio Open With" SEC_AUDIO', 'SectionEnd',
        'Section -Install', '  SetShellVarContext current', '  InitPluginsDir',
        '  AddSize ' + str(sum(path.stat().st_size for path in payload.rglob('*') if path.is_file()) // 1024 + 512),
        '  StrCpy $DesktopChoice "0"', '  StrCpy $AssociationChoice "0"',
        '  SectionGetFlags ${SEC_DESKTOP} $0', '  IntOp $0 $0 & 1', '  StrCpy $DesktopChoice $0',
        '  SectionGetFlags ${SEC_AUDIO} $0', '  IntOp $0 $0 & 1', '  StrCpy $AssociationChoice $0',
        '  SetOutPath "$PLUGINSDIR\\payload"',
    ]
    for path in sorted(payload.rglob("*")):
        if not path.is_file():
            continue
        if not re.fullmatch(r"[0-9]{6}\.bin", path.name) or path.parent != payload:
            raise PackagingFailure('NSIS payload storage must use flat controlled file names')
        lines.append('  File ' + source_name(path))
    lines.extend([
        '  SetOutPath "$PLUGINSDIR"', '  File /oname=installer.ps1 ' + source_name(script),
        '  File /oname=payload.json ' + source_name(catalog),
        '  WriteUninstaller "$PLUGINSDIR\\payload\\Uninstall.exe"',
        '  Call FindPowerShell',
        '  DetailPrint "正在校验并安装播放器 / Verifying and installing the player"',
        '  ExecWait \'"$PowerShellPath" -NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "$PLUGINSDIR\\installer.ps1" -Mode Install -Payload "$PLUGINSDIR\\payload" -Catalog "$PLUGINSDIR\\payload.json" -DesktopChoice $DesktopChoice -AssociationChoice $AssociationChoice\' $0',
        '  ${If} $0 != 0',
        '    SetErrorLevel $0', '    MessageBox MB_ICONSTOP "安装尚未完成。原版本与资料已保留；请查看安装日志后重试。$\\r$\\nInstallation did not complete. The previous version and user data are retained."',
        '    Abort', '  ${EndIf}', "  System::Call 'shell32::SHChangeNotify(i 0x08000000, i 0, p 0, p 0)'", 'SectionEnd',
        'Section "Uninstall"', '  SetShellVarContext current', '  InitPluginsDir',
        '  SetOutPath "$PLUGINSDIR"', '  File /oname=installer.ps1 ' + source_name(script),
        '  Call un.FindPowerShell',
        '  ExecWait \'"$PowerShellPath" -NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "$PLUGINSDIR\\installer.ps1" -Mode Uninstall\' $0',
        '  ${If} $0 != 0', '    SetErrorLevel $0',
        '    MessageBox MB_ICONSTOP "卸载尚未完成。请从托盘退出听泊后重试，资料会保留。$\\r$\\nPlease exit Tuneberth from the tray and retry uninstall. User data is retained."',
        '    Abort', '  ${EndIf}', "  System::Call 'shell32::SHChangeNotify(i 0x08000000, i 0, p 0, p 0)'", 'SectionEnd',
    ])
    if compiler_fixture:
        lines.extend([
            'Function .onInit', '  MessageBox MB_ICONINFORMATION "Compiler validation fixture. This file never installs an application."', '  Abort', 'FunctionEnd',
            'Function un.onInit', '  MessageBox MB_ICONINFORMATION "Compiler validation fixture. This file never removes an application."', '  Abort', 'FunctionEnd',
        ])
    return '\n'.join(lines) + '\n'


def build_installer(bundle: Path, output_directory: Path, compiler: Path | str, runtime_directory: Path | None = None, *, force: bool = False) -> Path:
    if bundle.is_symlink():
        raise PackagingFailure("The source bundle cannot be a link")
    bundle = bundle.resolve()
    output_directory = output_directory.resolve()
    if output_directory == bundle or output_directory.is_relative_to(bundle):
        raise PackagingFailure("Output cannot be written inside its source bundle")
    architecture, version, numeric, validated = validate_bundle(bundle)
    records = validated["files"]
    compiler = shutil.which(str(compiler)) or str(Path(compiler).absolute())
    compiler_version = subprocess.run([str(compiler), "-VERSION"], capture_output=True, text=True, check=False)
    matched = re.search(r"v?(\d+)\.(\d+)", compiler_version.stdout)
    if compiler_version.returncode != 0 or not matched or tuple(map(int, matched.groups())) < (3, 8):
        raise PackagingFailure("NSIS 3.08 or newer is required")
    output_directory.mkdir(parents=True, exist_ok=True)
    output = output_directory / f"Tuneberth-{version}-{architecture}-Setup.exe"
    sidecars = [Path(str(output) + suffix) for suffix in (".sha256", ".build.json")]
    if any(path.is_symlink() or (path.exists() and not path.is_file()) for path in (output, *sidecars)):
        raise PackagingFailure("Installer outputs must be ordinary files")
    if not force and any(path.exists() for path in (output, *sidecars)):
        raise PackagingFailure("Installer output already exists; choose another directory or use --force")
    with tempfile.TemporaryDirectory(prefix="tuneberth-windows-package-") as temporary:
        working = Path(temporary)
        payload = working / "payload"
        payload.mkdir()
        for name, record in records.items():
            target = payload / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(bundle / name, target, follow_symlinks=False)
            if sha256(target) != record["sha256"]:
                raise PackagingFailure("The source bundle changed while it was copied")
        if runtime_directory is not None:
            if runtime_directory.is_symlink() or not runtime_directory.is_dir():
                raise PackagingFailure("Select an ordinary matching VC redistributable directory")
            for library in sorted(runtime_directory.glob("*.dll")):
                if library.is_symlink() or not library.is_file():
                    raise PackagingFailure("Redistributable libraries cannot be links")
                name = relative_name(library.name)
                if not re.fullmatch(r"(?:msvcp140(?:_[a-z0-9]+)?|vcruntime140(?:_[a-z0-9]+)?|concrt140)\.dll", name, re.I):
                    continue
                image = PortableExecutable(library)
                if image.architecture != architecture or not image.is_dll:
                    raise PackagingFailure("Visual C++ runtime architecture differs from the player")
                target = payload / name
                if target.exists() and sha256(target) != sha256(library):
                    raise PackagingFailure("Conflicting Visual C++ runtime files")
                shutil.copyfile(library, target)
                if sha256(target) != hashlib.sha256(image.data).hexdigest():
                    raise PackagingFailure("The Visual C++ runtime changed while it was copied")
        normalize_native_assets(payload, architecture)
        binaries = {}
        for path in payload.rglob("*"):
            if not path.is_file():
                continue
            with path.open("rb") as stream:
                if stream.read(2) == b"MZ":
                    image = PortableExecutable(path)
                    if image.architecture != architecture:
                        raise PackagingFailure('A packaged runtime library changed architecture')
                    binaries[path.relative_to(payload).as_posix()] = image
        payload_records = snapshot(payload)
        validate_dependencies(binaries, set(payload_records))
        packed = working / 'packed'
        catalog_files = flatten_payload(payload, packed, payload_records)
        script_source = REPOSITORY / "tool/windows_installer.ps1"
        if not script_source.is_file():
            raise PackagingFailure("The transactional installation script is missing")
        script_source_hash = sha256(script_source)
        source = script_source.read_text(encoding="utf-8-sig")
        association_set = re.search(r"\$AudioExtensions\s*=\s*@\(([^)]+)\)", source)
        script_extensions = set(re.findall(r"'([a-z0-9]+)'", association_set[1])) if association_set else set()
        if script_extensions != set(supported_extensions()):
            raise PackagingFailure("The transactional audio associations differ from the player")
        script = working / "installer.ps1"
        # Windows PowerShell 5.1 needs the UTF-8 BOM to preserve Chinese text.
        script.write_bytes(b"\xef\xbb\xbf" + source.encode("utf-8"))
        shutil.copyfile(REPOSITORY / 'windows/runner/resources/app_icon.ico', working / 'setup.ico')
        catalog = working / "payload.json"
        catalog.write_text(json.dumps({
            "appId": APP_ID, "protocol": 1, "architecture": architecture, "version": version,
            "extensions": supported_extensions(),
            "files": catalog_files,
        }, sort_keys=True), encoding="utf-8")
        pending = working / "setup.exe"
        source = working / "setup.nsi"
        source.write_text(generate_nsis(packed, script, catalog, pending, version, numeric, architecture), encoding="utf-8")
        result = subprocess.run([str(compiler), "-NOCD", source.name], cwd=working, capture_output=True, text=True, check=False)
        if result.returncode != 0 or not pending.is_file():
            raise PackagingFailure("NSIS compilation failed: " + (result.stderr or result.stdout)[-8000:])
        if snapshot(bundle) != records or snapshot(payload) != payload_records or sha256(script_source) != script_source_hash:
            raise PackagingFailure("The source bundle changed before publication")
        metadata = {"application": APP_ID, "version": version, "architecture": architecture,
                    "sha256": sha256(pending), "source_bundle_sha256": {name: record["sha256"] for name, record in records.items()},
                    "payload_sha256": {name: record["sha256"] for name, record in payload_records.items()},
                    "installer_script_sha256": sha256(script), "extensions": supported_extensions(),
                    "installer_script_source_sha256": script_source_hash,
                    "scope": "current-user", "signature": "unsigned", "runtime_acceptance": "not performed by the packaging command"}
        fd, staging = tempfile.mkstemp(prefix=".tuneberth-setup-", dir=output_directory)
        os.close(fd)
        staging_path = Path(staging)
        try:
            shutil.copyfile(pending, staging_path)
            if sha256(staging_path) != metadata["sha256"]:
                raise PackagingFailure("Installer staging did not preserve its bytes")
            os.replace(staging_path, output)
        finally:
            staging_path.unlink(missing_ok=True)
        sidecars[0].write_text(metadata["sha256"] + "  " + output.name + "\n", encoding="utf-8")
        sidecars[1].write_text(json.dumps(metadata, sort_keys=True, indent=2) + "\n", encoding="utf-8")
    return output


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("bundle", type=Path, help="Flutter build/windows/<arch>/runner/Release directory")
    parser.add_argument("--output-dir", type=Path, default=REPOSITORY / "dist")
    parser.add_argument("--compiler", default="makensis", help="NSIS compiler executable")
    parser.add_argument("--runtime-dir", type=Path, help="matching Microsoft.VC*.CRT redistributable DLL directory")
    parser.add_argument("--force", action="store_true")
    arguments = parser.parse_args()
    try:
        output = build_installer(arguments.bundle, arguments.output_dir, arguments.compiler, arguments.runtime_dir, force=arguments.force)
    except (PackagingFailure, OSError) as error:
        print(f"Windows packaging failed: {error}", file=sys.stderr)
        return 1
    print(f"Built unsigned installer: {output}")
    print(f"SHA-256 {sha256(output)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
