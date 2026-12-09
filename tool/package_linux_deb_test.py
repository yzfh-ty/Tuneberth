"""Invariant tests for distribution inputs, targets and desktop registration."""

from __future__ import annotations

import json
from pathlib import Path
import struct
import tempfile
import unittest
import xml.etree.ElementTree as ET

from package_linux_deb import (
    APP_ID,
    MIME_EXTENSIONS,
    PackagingFailure,
    build_package,
    bundle_version,
    check_supported_extensions,
    desktop_entry,
    mime_definitions,
    normalize_native_assets,
    snapshot,
    validate_bundle,
)


def elf(machine: int = 183) -> bytes:
    header = bytearray(64)
    header[:6] = b"\x7fELF\x02\x01"
    struct.pack_into("<H", header, 18, machine)
    return bytes(header)


class PackagingInputsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory(prefix="tuneberth-package-input-")
        self.root = Path(self.temporary.name)
        self.bundle = self.root / "release/bundle"
        for name, data in {
            "tuneberth": elf(),
            "lib/libapp.so": elf(),
            "lib/libflutter_linux_gtk.so": elf(),
            "data/icudtl.dat": b"icu",
            "data/flutter_assets/AssetManifest.bin": b"assets",
            "data/flutter_assets/assets/images/app_icon.png": b"png",
            "data/flutter_assets/NOTICES.Z": b"notices",
        }.items():
            path = self.bundle / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        (self.bundle / "tuneberth").chmod(0o755)
        self.version = self.bundle / "data/flutter_assets/version.json"
        self.version.write_text(json.dumps({"version": "0.1.0", "build_number": "1", "app_name": "tuneberth", "package_name": "tuneberth"}), encoding="utf-8")
        (self.bundle.parent / "CMakeCache.txt").write_text("CMAKE_BUILD_TYPE:STRING=Release\n", encoding="utf-8")

    def tearDown(self) -> None:
        self.temporary.cleanup()

    def test_foreign_native_library_cannot_enter_an_arm64_package(self) -> None:
        (self.bundle / "lib/libsqlite3.so").write_bytes(elf(62))
        with self.assertRaisesRegex(PackagingFailure, "foreign-architecture"):
            validate_bundle(self.bundle)

    def test_debug_and_profile_outputs_cannot_become_release_packages(self) -> None:
        (self.bundle.parent / "CMakeCache.txt").write_text("CMAKE_BUILD_TYPE:STRING=Profile\n", encoding="utf-8")
        with self.assertRaisesRegex(PackagingFailure, "not Release"):
            validate_bundle(self.bundle)
        (self.bundle.parent / "CMakeCache.txt").write_text("CMAKE_BUILD_TYPE:STRING=Release\n", encoding="utf-8")
        (self.bundle / "data/flutter_assets/kernel_blob.bin").write_bytes(b"debug")
        with self.assertRaisesRegex(PackagingFailure, "Debug"):
            validate_bundle(self.bundle)

    def test_source_links_and_privileged_modes_are_rejected(self) -> None:
        linked = self.bundle / "lib/libsqlite3.so"
        linked.symlink_to(self.bundle / "lib/libapp.so")
        with self.assertRaisesRegex(PackagingFailure, "links"):
            snapshot(self.bundle)
        linked.unlink()
        (self.bundle / "tuneberth").chmod(0o4755)
        with self.assertRaisesRegex(PackagingFailure, "privileged"):
            snapshot(self.bundle)

    def test_missing_aot_or_icon_refuses_incomplete_output(self) -> None:
        (self.bundle / "lib/libapp.so").unlink()
        with self.assertRaisesRegex(PackagingFailure, "complete"):
            validate_bundle(self.bundle)

    def test_version_is_bound_to_application_and_cannot_inject_control_fields(self) -> None:
        self.version.write_text(json.dumps({"version": "0.1.0\nDepends: malicious", "build_number": "1", "app_name": "tuneberth", "package_name": "tuneberth"}), encoding="utf-8")
        with self.assertRaises(PackagingFailure):
            bundle_version(self.bundle)
        self.version.write_text(json.dumps({"version": "0.1.0", "build_number": "1", "app_name": "other", "package_name": "other"}), encoding="utf-8")
        with self.assertRaisesRegex(PackagingFailure, "another application"):
            bundle_version(self.bundle)

    def test_prerelease_ordering_uses_debian_tilde(self) -> None:
        self.version.write_text(json.dumps({"version": "0.1.0-beta.2", "build_number": "1", "app_name": "tuneberth", "package_name": "tuneberth"}), encoding="utf-8")
        self.assertEqual(validate_bundle(self.bundle)[:2], ("arm64", "0.1.0~beta.2+1"))

    def test_force_never_follows_an_output_symlink(self) -> None:
        output = self.root / "artifacts"
        output.mkdir()
        outside = self.root / "user-file"
        outside.write_text("preserve", encoding="utf-8")
        (output / "tuneberth_0.1.0+1-1_arm64.deb").symlink_to(outside)
        with self.assertRaisesRegex(PackagingFailure, "links"):
            build_package(self.bundle, output, 1, 0, force=True)
        self.assertEqual(outside.read_text(encoding="utf-8"), "preserve")

    def test_output_inside_source_does_not_modify_the_bundle(self) -> None:
        before = snapshot(self.bundle)
        with self.assertRaisesRegex(PackagingFailure, "inside"):
            build_package(self.bundle, self.bundle / "dist", 1, 0)
        self.assertEqual(snapshot(self.bundle), before)

    def test_symlink_parent_cannot_hide_output_inside_the_source(self) -> None:
        alias = self.root / "bundle-alias"
        alias.symlink_to(self.bundle, target_is_directory=True)
        before = snapshot(self.bundle)
        with self.assertRaisesRegex(PackagingFailure, "inside"):
            build_package(self.bundle, alias / "distribution", 1, 0)
        self.assertEqual(snapshot(self.bundle), before)
        self.assertFalse((self.bundle / "distribution").exists())

    def test_native_asset_lookup_is_relocated_only_to_matching_bundled_elf(self) -> None:
        path = self.bundle / "lib/native_assets.json"
        path.write_text(json.dumps({"format-version": [1, 0, 0], "native-assets": {"linux_arm64": {"package:sqlite3/database.dart": ["absolute", "/build/host/libapp.so"]}}}), encoding="utf-8")
        normalize_native_assets(self.bundle, "arm64")
        value = json.loads(path.read_text(encoding="utf-8"))
        self.assertEqual(value["native-assets"]["linux_arm64"]["package:sqlite3/database.dart"], ["absolute", "libapp.so"])
        path.write_text(json.dumps({"format-version": [1, 0, 0], "native-assets": {"linux_arm64": {"package:sqlite3/database.dart": ["absolute", "/build/host/missing.so"]}}}), encoding="utf-8")
        with self.assertRaisesRegex(PackagingFailure, "outside"):
            normalize_native_assets(self.bundle, "arm64")

    def test_mime_registration_covers_actual_player_formats_and_only_explicit_local_files(self) -> None:
        check_supported_extensions()
        desktop = desktop_entry()
        self.assertIn("Exec=tuneberth -- %F\n", desktop)
        self.assertNotIn("%U", desktop)
        self.assertNotIn("DBusActivatable", desktop)
        self.assertIn(f"Icon={APP_ID}\n", desktop)
        for mime in MIME_EXTENSIONS:
            self.assertIn(mime + ";", desktop)
        namespace = "{http://www.freedesktop.org/standards/shared-mime-info}"
        definitions = ET.fromstring(mime_definitions())
        self.assertEqual({item.attrib["pattern"] for item in definitions.iter(namespace + "glob")}, {"*.alac", "*.dsf", "*.dff", "*.mp4a"})


if __name__ == "__main__":
    unittest.main()
