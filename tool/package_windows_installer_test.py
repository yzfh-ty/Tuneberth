"""Input/generator and compiler-fixture tests; these do not run a Windows app."""
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from package_windows_installer import (
    APP_ID, REPOSITORY, PackagingFailure, PortableExecutable, aot_elf_architecture,
    build_installer, flatten_payload, generate_nsis, nsis_string, relative_name, required_plugins,
    snapshot, supported_extensions, validate_bundle, validate_dependencies,
)


def aligned(value):
    return value + bytes((-len(value)) % 4)


def version_block(key, value=b"", children=(), kind=1):
    text = (key + "\0").encode("utf-16-le")
    body = aligned(bytes(6) + text) + value
    for child in children:
        body = aligned(body) + child
    length = len(body)
    return struct.pack("<HHH", length, len(value) // (2 if kind else 1), kind) + body[6:]


def version_resource(*, debug=False, version="0.1.0+1", numeric_version=(0, 1, 0, 1)):
    strings = {
        "ProductName": "Tuneberth", "InternalName": "tuneberth",
        "OriginalFilename": "tuneberth.exe", "FileVersion": version, "ProductVersion": version,
    }
    children = [version_block(key, (value + "\0").encode("utf-16-le")) for key, value in strings.items()]
    high = numeric_version[0] << 16 | numeric_version[1]
    low = numeric_version[2] << 16 | numeric_version[3]
    fixed = struct.pack("<13I", 0xFEEF04BD, 0x10000, high, low, high, low, 0x3F, int(debug), 0x40004, 1, 0, 0, 0)
    return version_block("VS_VERSION_INFO", fixed, [version_block("StringFileInfo", children=[version_block("040904e4", children=children)])], kind=0)


def pe_fixture(path, *, machine=0x8664, dll=False, resource=None, imports=(), delayed_imports=()):
    """Structurally valid metadata image, deliberately not a runnable program."""
    content = bytearray()
    resource_size = 0
    if resource:
        content = bytearray(88)
        struct.pack_into("<HH", content, 12, 0, 1)
        struct.pack_into("<II", content, 16, 16, 0x80000000 | 24)
        struct.pack_into("<HH", content, 24 + 12, 0, 1)
        struct.pack_into("<II", content, 40, 1, 0x80000000 | 48)
        struct.pack_into("<HH", content, 48 + 12, 0, 1)
        struct.pack_into("<II", content, 64, 0x409, 72)
        struct.pack_into("<IIII", content, 72, 0x1000 + 88, len(resource), 0, 0)
        content.extend(resource)
        resource_size = len(content)
    content = bytearray(aligned(bytes(content)))
    import_start = len(content)
    if imports:
        descriptors = bytearray(20 * (len(imports) + 1))
        names = bytearray()
        for index, library in enumerate(imports):
            struct.pack_into("<IIIII", descriptors, index * 20, 0, 0, 0,
                             0x1000 + import_start + len(descriptors) + len(names), 0)
            names.extend(library.encode("ascii") + b"\0")
        content.extend(descriptors + names)
    content = bytearray(aligned(bytes(content)))
    delayed_start = len(content)
    if delayed_imports:
        descriptors = bytearray(32 * (len(delayed_imports) + 1))
        names = bytearray()
        for index, library in enumerate(delayed_imports):
            struct.pack_into("<8I", descriptors, index * 32, 1,
                             0x1000 + delayed_start + len(descriptors) + len(names),
                             0, 0, 0, 0, 0, 0)
            names.extend(library.encode("ascii") + b"\0")
        content.extend(descriptors + names)
    if not content:
        content.extend(bytes(8))
    padded = (len(content) + 0x1FF) & ~0x1FF
    raw = bytearray(0x200 + padded)
    raw[:2] = b"MZ"
    struct.pack_into("<I", raw, 0x3C, 0x80)
    raw[0x80:0x84] = b"PE\0\0"
    struct.pack_into("<HHIIIHH", raw, 0x84, machine, 1, 0, 0, 0, 240, 0x22 | (0x2000 if dll else 0))
    optional = 0x98
    struct.pack_into("<H", raw, optional, 0x20B)
    struct.pack_into("<I", raw, optional + 60, 0x200)
    struct.pack_into("<I", raw, optional + 108, 16)
    if resource:
        struct.pack_into("<II", raw, optional + 112 + 16, 0x1000, resource_size)
    if imports:
        struct.pack_into("<II", raw, optional + 112 + 8, 0x1000 + import_start, len(imports) * 20 + 20)
    if delayed_imports:
        struct.pack_into("<II", raw, optional + 112 + 13 * 8,
                         0x1000 + delayed_start, len(delayed_imports) * 32 + 32)
    section = optional + 240
    raw[section:section + 8] = b".rdata\0\0"
    struct.pack_into("<IIII", raw, section + 8, len(content), 0x1000, padded, 0x200)
    raw[0x200:0x200 + len(content)] = content
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(raw)


def elf_fixture(path, *, machine=62, symbol_text=True, platform="windows", product=True):
    names = b"\0_kDartSnapshotData\0_kDartSnapshotText\0"
    symbols = bytearray(24)
    symbols.extend(struct.pack("<IBBHQQ", 1, 0x11, 0, 1, 0x1240, 128))
    if symbol_text:
        symbols.extend(struct.pack("<IBBHQQ", names.index(b"_kDartSnapshotText"), 0x11, 0, 1, 0x13A0, 8))
    phoff, shoff, dynoff, stroff = 64, 128, 320, 512
    raw = bytearray(1024)
    raw[:7] = b"\x7fELF\x02\x01\x01"
    struct.pack_into("<HHIQQQIHHHHHH", raw, 16, 3, machine, 1, 0, phoff, shoff, 0, 64, 56, 1, 64, 3, 0)
    struct.pack_into("<IIQQQQQQ", raw, phoff, 1, 5, 0, 0x1000, 0x1000, len(raw), len(raw), 4096)
    struct.pack_into("<IIQQQQIIQQ", raw, shoff + 64, 0, 11, 2, 0, dynoff, len(symbols), 2, 0, 8, 24)
    struct.pack_into("<IIQQQQIIQQ", raw, shoff + 128, 0, 3, 2, 0, stroff, len(names), 0, 0, 1, 0)
    raw[dynoff:dynoff + len(symbols)] = symbols
    raw[stroff:stroff + len(names)] = names
    struct.pack_into("<IQQ", raw, 0x240, 0xDCDCF5F5, 128, 2)
    raw[0x240 + 20:0x240 + 52] = b"0" * 32
    architecture = "x64" if machine == 62 else "arm64"
    features = ("product" if product else "non-product") + " " + architecture + " " + platform
    raw[0x240 + 52:0x240 + 52 + len(features) + 1] = features.encode() + b"\0"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(raw)


class WindowsPackagingInputsTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="windows-package-input-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.bundle = self.root / "Release"
        self.bundle.mkdir()
        pe_fixture(self.bundle / "tuneberth.exe", resource=version_resource())
        for name in ["flutter_windows.dll", "libmpv-2.dll", *required_plugins()]:
            pe_fixture(self.bundle / name, dll=True)
        elf_fixture(self.bundle / "data/app.so")
        for name in ["data/icudtl.dat", "data/flutter_assets/AssetManifest.bin",
                     "data/flutter_assets/NOTICES.Z", "data/flutter_assets/assets/images/app_icon.png"]:
            path = self.bundle / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"fixture metadata, not a runnable bundle")
        (self.bundle / "data/flutter_assets/version.json").write_text(json.dumps({
            "app_name": "tuneberth", "package_name": "tuneberth", "version": "0.1.0", "build_number": "1",
            "flutter_version": "0.1.0+1",
        }), encoding="utf-8")

    def test_windows_aot_is_elf_and_matches_the_pe_architecture(self):
        architecture, version, numeric, records = validate_bundle(self.bundle)
        self.assertEqual((architecture, version, numeric), ("x64", "0.1.0+1", (0, 1, 0, 1)))
        self.assertNotIn("data/app.so", records["binaries"])
        self.assertEqual(aot_elf_architecture(self.bundle / "data/app.so"), "x64")
        elf_fixture(self.bundle / "data/app.so", machine=183)
        with self.assertRaisesRegex(PackagingFailure, "snapshot architecture"):
            validate_bundle(self.bundle)

    def test_missing_dart_symbols_are_not_an_aot_snapshot(self):
        elf_fixture(self.bundle / "data/app.so", symbol_text=False)
        with self.assertRaisesRegex(PackagingFailure, "Dart snapshot symbols"):
            validate_bundle(self.bundle)

    def test_matching_architecture_linux_android_or_profile_aot_is_rejected(self):
        for platform, product in [('linux',True),('android',True),('windows',False)]:
            with self.subTest(platform=platform,product=product):
                elf_fixture(self.bundle / 'data/app.so',platform=platform,product=product)
                self.assertEqual(aot_elf_architecture(self.bundle / 'data/app.so'),'x64')
                with self.assertRaisesRegex(PackagingFailure,'product Windows snapshot'):
                    validate_bundle(self.bundle)

    def test_debug_profile_and_partial_bundles_are_rejected(self):
        pe_fixture(self.bundle / "tuneberth.exe", resource=version_resource(debug=True))
        with self.assertRaisesRegex(PackagingFailure, "Debug"):
            validate_bundle(self.bundle)
        pe_fixture(self.bundle / "tuneberth.exe", resource=version_resource())
        (self.bundle / "data/app.so").unlink()
        with self.assertRaisesRegex(PackagingFailure, "complete player"):
            validate_bundle(self.bundle)
        profile = self.root / "Profile"
        self.bundle.rename(profile)
        with self.assertRaisesRegex(PackagingFailure, "runner/Release"):
            validate_bundle(profile)

    def test_runner_version_and_application_identity_bind_the_assets(self):
        pe_fixture(self.bundle / "tuneberth.exe", resource=version_resource(version="0.2.0+1"))
        with self.assertRaisesRegex(PackagingFailure, "version strings"):
            validate_bundle(self.bundle)
        manifest = self.bundle / "data/flutter_assets/version.json"
        value = json.loads(manifest.read_text(encoding="utf-8"))
        value["version"] = '0.1.0\nOutFile "unexpected.exe"'
        manifest.write_text(json.dumps(value), encoding="utf-8")
        with self.assertRaisesRegex(PackagingFailure, "represented"):
            validate_bundle(self.bundle)

    def test_missing_build_version_metadata_is_not_inferred_from_the_runner(self):
        (self.bundle / "data/flutter_assets/version.json").unlink()
        with self.assertRaisesRegex(PackagingFailure, "complete player"):
            validate_bundle(self.bundle)

    def test_flutter_build_name_without_build_number_preserves_its_identity(self):
        manifest = self.bundle / "data/flutter_assets/version.json"
        value = json.loads(manifest.read_text(encoding="utf-8"))
        for full_version in ["2.3.4", "2.3.4+0"]:
            with self.subTest(flutter_version=full_version):
                value.update(version="2.3.4", build_number="0", flutter_version=full_version)
                manifest.write_text(json.dumps(value), encoding="utf-8")
                pe_fixture(self.bundle / "tuneberth.exe", resource=version_resource(
                    version=full_version, numeric_version=(2, 3, 4, 0)))
                architecture, version, numeric, _ = validate_bundle(self.bundle)
                self.assertEqual((architecture, version, numeric), ("x64", full_version, (2, 3, 4, 0)))

    def test_flutter_version_metadata_must_match_name_number_and_runner(self):
        manifest = self.bundle / "data/flutter_assets/version.json"
        value = json.loads(manifest.read_text(encoding="utf-8"))
        for full_version in ["0.2.0+1", "0.1.0+2", "0.1.0", None]:
            with self.subTest(flutter_version=full_version):
                value["flutter_version"] = full_version
                manifest.write_text(json.dumps(value), encoding="utf-8")
                with self.assertRaisesRegex(PackagingFailure, "Flutter version metadata"):
                    validate_bundle(self.bundle)
        value.update(build_number="0", flutter_version="0.1.0")
        manifest.write_text(json.dumps(value), encoding="utf-8")
        pe_fixture(self.bundle / "tuneberth.exe", resource=version_resource(
            version="0.1.0+0", numeric_version=(0, 1, 0, 0)))
        with self.assertRaisesRegex(PackagingFailure, "version strings"):
            validate_bundle(self.bundle)

    def test_legacy_version_metadata_still_requires_the_build_suffix(self):
        manifest = self.bundle / "data/flutter_assets/version.json"
        value = json.loads(manifest.read_text(encoding="utf-8"))
        value.pop("flutter_version")
        manifest.write_text(json.dumps(value), encoding="utf-8")
        self.assertEqual(validate_bundle(self.bundle)[1], "0.1.0+1")
        value["build_number"] = "0"
        manifest.write_text(json.dumps(value), encoding="utf-8")
        pe_fixture(self.bundle / "tuneberth.exe", resource=version_resource(
            version="0.1.0", numeric_version=(0, 1, 0, 0)))
        with self.assertRaisesRegex(PackagingFailure, "version strings"):
            validate_bundle(self.bundle)
        pe_fixture(self.bundle / "tuneberth.exe", resource=version_resource(
            version="0.1.0+0", numeric_version=(0, 1, 0, 0)))
        self.assertEqual(validate_bundle(self.bundle)[1], "0.1.0+0")

    def test_native_dlls_cannot_mix_architecture(self):
        pe_fixture(self.bundle / "libmpv-2.dll", machine=0xAA64, dll=True)
        with self.assertRaisesRegex(PackagingFailure, "Mixed Windows architectures"):
            validate_bundle(self.bundle)

    def test_imported_crt_must_be_provided_app_locally(self):
        pe_fixture(self.bundle / "tuneberth.exe", resource=version_resource(), imports=["KERNEL32.dll", "vcruntime140.dll"])
        _, _, _, records = validate_bundle(self.bundle)
        with self.assertRaisesRegex(PackagingFailure, "vcruntime140"):
            validate_dependencies(records["binaries"], set(records["files"]))
        pe_fixture(self.bundle / "vcruntime140.dll", dll=True)
        _, _, _, records = validate_bundle(self.bundle)
        validate_dependencies(records["binaries"], set(records["files"]))

    def test_windows_system_dlls_do_not_require_app_local_copies(self):
        pe_fixture(self.bundle / "tuneberth.exe", resource=version_resource(),
                   imports=["DBGHELP.dll", "OLEACC.dll"],
                   delayed_imports=["UIAutomationCore.dll", "AVICAP32.dll"])
        _, _, _, records = validate_bundle(self.bundle)
        self.assertEqual(records["binaries"]["tuneberth.exe"].imports(), {
            "dbghelp.dll", "oleacc.dll", "uiautomationcore.dll", "avicap32.dll",
        })
        validate_dependencies(records["binaries"], set(records["files"]))

    def test_delayed_non_system_dependencies_must_still_be_packaged(self):
        pe_fixture(self.bundle / "tuneberth.exe", resource=version_resource(),
                   delayed_imports=["jvm.dll"])
        _, _, _, records = validate_bundle(self.bundle)
        with self.assertRaisesRegex(PackagingFailure, "jvm.dll"):
            validate_dependencies(records["binaries"], set(records["files"]))
        pe_fixture(self.bundle / "jvm.dll", dll=True)
        _, _, _, records = validate_bundle(self.bundle)
        validate_dependencies(records["binaries"], set(records["files"]))

    def test_malformed_pe_addresses_cannot_read_outside_the_image(self):
        image = self.bundle / "flutter_windows.dll"
        raw = bytearray(image.read_bytes())
        struct.pack_into("<I", raw, 0x3C, 0xFFFFFF00)
        image.write_bytes(raw)
        with self.assertRaises(PackagingFailure):
            PortableExecutable(image)

    def test_windows_case_collisions_are_rejected_on_any_host(self):
        upper, lower = self.bundle / "Case.dat", self.bundle / "case.dat"
        upper.write_bytes(b"a")
        lower.write_bytes(b"b")
        # NTFS normally aliases these paths. Supply both directory entries so
        # snapshot exercises the real collision check on either kind of host.
        with patch.object(Path, "rglob", return_value=iter([upper, lower])), \
                self.assertRaisesRegex(PackagingFailure, "Duplicate"):
            snapshot(self.bundle)

    def test_windows_reserved_names_and_links_are_rejected(self):
        for value in ["../outside", "data/NUL.txt", "data/item:stream", "data/file.", "data/file ", "data/quote\".dat"]:
            with self.subTest(value=value), self.assertRaises(PackagingFailure):
                relative_name(value)
        (self.bundle / "link").symlink_to(self.root)
        with self.assertRaisesRegex(PackagingFailure, "links"):
            snapshot(self.bundle)

    def test_symlink_output_parent_cannot_write_inside_source(self):
        alias = self.root / "alias"
        alias.symlink_to(self.bundle, target_is_directory=True)
        before = snapshot(self.bundle)
        with self.assertRaisesRegex(PackagingFailure, "inside its source"):
            build_installer(self.bundle, alias / "output", "unavailable-compiler")
        self.assertEqual(snapshot(self.bundle), before)

    def test_nsis_source_preserves_literal_dollars_and_quotes(self):
        self.assertEqual(nsis_string('C:/dollar $name/quote".dat'), '"C:/dollar $$name/quote$\\".dat"')
        with self.assertRaises(PackagingFailure):
            nsis_string("invalid\nsource")
        payload = self.root / "payload"
        path = payload / "data/dollar $value/文件.dat"
        path.parent.mkdir(parents=True)
        path.write_bytes(b"compiler fixture only")
        packed = self.root/'packed'
        files = flatten_payload(payload,packed,snapshot(payload))
        self.assertIn('data/dollar $value/文件.dat',files)
        self.assertEqual(files['data/dollar $value/文件.dat']['packedName'],'000000.bin')
        source = generate_nsis(packed, self.root / 'installer.ps1', self.root / "payload.json",
                               self.root / "fixture.exe", "0.1.0+1", (0, 1, 0, 1), "x64", compiler_fixture=True)
        self.assertNotIn('dollar $value',source)
        self.assertIn('File "packed/000000.bin"',source)
        self.assertIn('Function .onInit', source)
        self.assertIn('This file never installs an application.', source)
        self.assertNotIn('RequestExecutionLevel admin', source)

    def test_script_associations_match_actual_player_formats(self):
        script = (REPOSITORY / "tool/windows_installer.ps1").read_text(encoding="utf-8-sig")
        import re
        match = re.search(r"\$AudioExtensions\s*=\s*@\(([^)]+)\)", script)
        self.assertEqual(set(re.findall(r"'([a-z0-9]+)'", match[1])), set(supported_extensions()))
        self.assertIn("[IO.FileShare]::Delete", script)
        self.assertIn("No payload deletion starts until", script)
        self.assertNotIn('Stop-Process', script)
        self.assertNotIn('taskkill', script.lower())


class WindowsPackagingToolchainTest(unittest.TestCase):
    def test_actual_install_version_validation_accepts_flutter_build_identities(self):
        executable = os.environ.get("TUNEBERTH_POWERSHELL") or shutil.which("pwsh")
        if not executable:
            self.skipTest("Opt in with TUNEBERTH_POWERSHELL for actual installer version validation")
        cases = [
            {"value": value, "expected": True} for value in [
                "0.1.0", "0.1.0+0", "0.1.0+1", "2.3.4-beta.1", "2.3.4-beta.1+25",
                "65535.65535.65535+65535",
            ]
        ] + [
            {"value": value, "expected": False} for value in [
                None, 1, True, ["0.1.0"], {"version": "0.1.0"},
                "0.1.0\n", "0.1.0+1\nOutFile unexpected.exe", "0.1.0+foo", "0.1.0+01",
                "0.1.0-beta..1+1", "0.1.0+65536", "65536.1.0", "0.65536.0", "0.1.65536",
                "99999999999999999999999999999999999999.0.0", "0.1.0+1.2",
            ]
        ]
        command = r'''
$tokens=$null; $errors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile($args[0],[ref]$tokens,[ref]$errors)
if($errors.Count){throw 'Installer did not parse'}
$names=@('SupportedPackageVersion','Install')
$functions=@($ast.FindAll({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $names -contains $node.Name},$true))
if($functions.Length -ne 2){throw 'Actual installer version helpers were not found'}
$functions | ForEach-Object {Invoke-Expression $_.Extent.Text}
function ReadJson($path) {return $script:catalogValue}
function NativeWindowsInfo {return @{architecture='x64';major=10;build=26100}}
function CompatibleWindowsTarget($hostArchitecture,$targetArchitecture,$major,$build) {return $true}
function ManagedVersions {throw 'Version validation passed'}
function Fail($message) {throw $message}
$AppId='de.tyverse.tuneberth'; $Protocol=1; $AudioExtensions=@('mp3'); $Catalog='unused'
$cases=[IO.File]::ReadAllText($args[1],[Text.Encoding]::UTF8) | ConvertFrom-Json
foreach($case in $cases){
  if((SupportedPackageVersion $case.value) -ne $case.expected){throw 'Version helper did not match its case'}
  $script:catalogValue=[pscustomobject]@{appId=$AppId;protocol=$Protocol;architecture='x64';version=$case.value;extensions=@('mp3');files=[pscustomobject]@{}}
  try {Install @{}; throw 'Install proceeded past the isolated validation check'} catch {
    $expected=if($case.expected){'Version validation passed'}else{'The payload does not match this Windows installation.'}
    if($_.Exception.Message -ne $expected){throw ('Unexpected Install validation result: '+$_.Exception.Message)}
  }
}
'''
        with tempfile.TemporaryDirectory(prefix="powershell-version-protocol-") as temporary:
            work = Path(temporary)
            runner, inputs = work / "versions.ps1", work / "versions.json"
            runner.write_text(command, encoding="utf-8")
            inputs.write_text(json.dumps(cases), encoding="utf-8")
            result = subprocess.run([executable, "-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(runner),
                                     str(REPOSITORY / "tool/windows_installer.ps1"), str(inputs)],
                                    text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_windows_native_and_emulated_architecture_compatibility_is_explicit(self):
        executable = os.environ.get("TUNEBERTH_POWERSHELL") or shutil.which("pwsh")
        if not executable:
            self.skipTest("Opt in with TUNEBERTH_POWERSHELL for the compatibility table")
        command = r'''
$tokens=$null; $errors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile($args[0],[ref]$tokens,[ref]$errors)
$ast.FindAll({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'CompatibleWindowsTarget'},$true) | ForEach-Object {Invoke-Expression $_.Extent.Text}
$cases=@(
 @('x64','x64',10,19045,$true),@('arm64','arm64',10,19045,$true),
 @('arm64','x64',10,22000,$true),@('arm64','x64',10,26100,$true),
 @('arm64','x64',10,19045,$false),@('x64','arm64',10,26100,$false),
 @('x86','x64',10,26100,$false),@('x64','x64',6,9600,$false)
)
foreach($case in $cases){if((CompatibleWindowsTarget $case[0] $case[1] $case[2] $case[3]) -ne $case[4]){throw 'Compatibility table did not match its explicit case'}}
if(!($ast.Extent.Text.Contains('RtlGetVersion')) -or $ast.Extent.Text.Contains('[Environment]::OSVersion')){throw 'Version check relies on manifest-virtualized OSVersion'}
'''
        with tempfile.TemporaryDirectory(prefix="powershell-architecture-protocol-") as temporary:
            runner=Path(temporary)/'architecture.ps1'
            runner.write_text(command, encoding="utf-8")
            result=subprocess.run([executable,'-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File',str(runner),str(REPOSITORY/'tool/windows_installer.ps1')],text=True,capture_output=True)
            self.assertEqual(result.returncode,0,result.stdout+result.stderr)

    def test_nonowned_portable_registry_baseline_is_not_adopted_or_overwritten(self):
        executable = os.environ.get("TUNEBERTH_POWERSHELL") or shutil.which("pwsh")
        if not executable:
            self.skipTest("Opt in with TUNEBERTH_POWERSHELL for publication-ownership helpers")
        command = r'''
$tokens=$null; $errors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile($args[0],[ref]$tokens,[ref]$errors)
$names=@('ConfirmRegistryValueOwner','SameValue','StringValue','Fail')
$ast.FindAll({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $names -contains $node.Name},$true) | ForEach-Object {Invoke-Expression $_.Extent.Text}
$published=$false
function GetInstaller([string]$name) {if($published){return '1'};return $null}
$key='Software\Classes\de.tyverse.tuneberth.Audio\shell\open\command'
$value='"C:\managed\player.exe" -- "%1"'
$record=@{registry=@(@{key=$key;name='';after=(StringValue $value)})}
function ReadVersion($id,$owner) {return $record}
$versions=@('v-'+('a'*32));$owner=@{}
$rejected=$false
try {ConfirmRegistryValueOwner $key '' (StringValue $value) $versions $owner} catch {$rejected=$true}
if(!$rejected){throw 'An inactive candidate adopted an existing portable value'}
$published=$true
ConfirmRegistryValueOwner $key '' (StringValue $value) $versions $owner
$rejected=$false
try {ConfirmRegistryValueOwner $key '' (StringValue '"C:\portable\player.exe" -- "%1"') $versions $owner} catch {$rejected=$true}
if(!$rejected){throw 'An external portable value was overwritten'}
ConfirmRegistryValueOwner $key '' @{exists=$false;data=$null;kind='String'} $versions $owner
'''
        with tempfile.TemporaryDirectory(prefix="powershell-ownership-protocol-") as temporary:
            runner=Path(temporary)/'ownership.ps1'
            runner.write_text(command, encoding="utf-8")
            result=subprocess.run([executable,'-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File',str(runner),str(REPOSITORY/'tool/windows_installer.ps1')],text=True,capture_output=True)
            self.assertEqual(result.returncode,0,result.stdout+result.stderr)

    def test_owned_directory_cleanup_preserves_unknown_empty_directories(self):
        executable = os.environ.get("TUNEBERTH_POWERSHELL") or shutil.which("pwsh")
        if not executable:
            self.skipTest("Opt in with TUNEBERTH_POWERSHELL for the actual directory-cleanup helper")
        command = r'''
$tokens=$null; $errors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile($args[0],[ref]$tokens,[ref]$errors)
$names=@('DeleteEmptyDirectories','DeleteOwnedEmptyDirectories','NoReparse','Fail')
$ast.FindAll({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $names -contains $node.Name},$true) | ForEach-Object {Invoke-Expression $_.Extent.Text}
function RelativeFile([string]$directory,[string]$name) {return Join-Path $directory $name}
$root=$args[1]
[IO.Directory]::CreateDirectory((Join-Path $root 'data/nested')) | Out-Null
[IO.Directory]::CreateDirectory((Join-Path $root 'user-empty')) | Out-Null
$record='{"files":{"data/owned.dll":{},"data/nested/owned.json":{}}}' | ConvertFrom-Json
DeleteOwnedEmptyDirectories $root $record
if([IO.Directory]::Exists((Join-Path $root 'data'))){throw 'Owned empty directories remained'}
if(![IO.Directory]::Exists((Join-Path $root 'user-empty'))){throw 'Unknown empty directory was deleted'}
'''
        with tempfile.TemporaryDirectory(prefix="powershell-directory-protocol-") as temporary:
            work=Path(temporary)
            runner=work/'directories.ps1'
            runner.write_text(command, encoding="utf-8")
            root=work/'version'
            root.mkdir()
            result=subprocess.run([executable,'-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File',str(runner),str(REPOSITORY/'tool/windows_installer.ps1'),str(root)],text=True,capture_output=True)
            self.assertEqual(result.returncode,0,result.stdout+result.stderr)

    def test_actual_transaction_helpers_recover_partial_registry_publication(self):
        executable = os.environ.get("TUNEBERTH_POWERSHELL") or shutil.which("pwsh")
        if not executable:
            self.skipTest("Opt in with TUNEBERTH_POWERSHELL for registry protocol tests with a memory backend")
        command = r'''
class MemoryKey {
  [hashtable]$values
  MemoryKey([hashtable]$values) {$this.values=$values}
  [string[]] GetValueNames() {return [string[]]@($this.values.Keys)}
  [object] GetValue([string]$name,[object]$default,[Microsoft.Win32.RegistryValueOptions]$options) {return $this.values[$name].data}
  [Microsoft.Win32.RegistryValueKind] GetValueKind([string]$name) {return [Microsoft.Win32.RegistryValueKind]$this.values[$name].kind}
  [void] SetValue([string]$name,[object]$data,[Microsoft.Win32.RegistryValueKind]$kind) {$this.values[$name]=@{data=$data;kind=$kind.ToString()}}
  [void] DeleteValue([string]$name,[bool]$missing) {$this.values.Remove($name)}
  [void] Dispose() {}
}
class MemoryRegistry {
  [hashtable]$keys=@{}
  [MemoryKey] OpenSubKey([string]$name,[bool]$write) {
    if(!$this.keys.ContainsKey($name)){return $null}
    return [MemoryKey]::new($this.keys[$name])
  }
  [MemoryKey] CreateSubKey([string]$name,[bool]$write) {
    if(!$this.keys.ContainsKey($name)){$this.keys[$name]=@{}}
    return [MemoryKey]::new($this.keys[$name])
  }
}
$tokens=$null; $errors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile($args[0],[ref]$tokens,[ref]$errors)
if($errors.Count){exit 1}
$names=@('RegistryRead','RegistryWrite','SameValue','StringValue','GetInstaller','SetInstaller','AllowedRegistryChange','ReadTransaction','ClearTransaction','RestoreTransaction','Fail')
$ast.FindAll({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $names -contains $node.Name},$true) | ForEach-Object {Invoke-Expression $_.Extent.Text}
function Log([string]$value) {}
function ShortcutPaths {return @{}}
$Registry=[MemoryRegistry]::new()
$AppId='de.tyverse.tuneberth'; $ProgId='de.tyverse.tuneberth.Audio'; $InstallerKey='Software\Tuneberth\Installer'; $Protocol=1
$AudioExtensions=@('mp3','flac','wav','m4a','aac','ogg','opus','wma','alac','ape','aiff','aif','wv','dsf','dff','mp4a')
$owner=@{installId=('a'*32)}
$first=@{key=$InstallerKey;name='ActiveVersion';before=(StringValue 'old');after=(StringValue 'new')}
$second=@{key='Software\RegisteredApplications';name=$AppId;before=@{exists=$false;data=$null;kind='String'};after=(StringValue 'Software\Tuneberth\Capabilities')}
$transaction=@{appId=$AppId;protocol=1;installId=$owner.installId;versionId=('v-'+('b'*32));registry=@($first,$second);shortcuts=@()}
SetInstaller 'PendingTransaction' ($transaction | ConvertTo-Json -Depth 20 -Compress)
SetInstaller ('Published.'+$transaction.versionId) '1'
RegistryWrite $first.key $first.name $first.after
RestoreTransaction $owner
if(!(SameValue (RegistryRead $first.key $first.name) $first.before)){throw 'Did not restore the previous pointer'}
if((RegistryRead $second.key $second.name).exists){throw 'Unpublished value was mutated'}
if(GetInstaller 'PendingTransaction'){throw 'Recovery journal remained after exact restoration'}
if(GetInstaller ('Published.'+$transaction.versionId)){throw 'Rolled-back desired values retained publication authority'}
SetInstaller 'PendingTransaction' ($transaction | ConvertTo-Json -Depth 20 -Compress)
RegistryWrite $first.key $first.name (StringValue 'externally-changed')
$rejected=$false
try {RestoreTransaction $owner} catch {$rejected=$true}
if(!$rejected -or (RegistryRead $first.key $first.name).data -ne 'externally-changed'){throw 'Recovery overwrote a changed value'}
if(!(GetInstaller 'PendingTransaction')){throw 'Unconfirmed recovery lost its journal'}
'''
        with tempfile.TemporaryDirectory(prefix="powershell-registry-protocol-") as temporary:
            runner = Path(temporary) / "protocol.ps1"
            runner.write_text(command, encoding="utf-8")
            result = subprocess.run([executable, "-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(runner), str(REPOSITORY / "tool/windows_installer.ps1")], text=True, capture_output=True)
            self.assertEqual(result.returncode,0,result.stdout+result.stderr)

    def test_official_powershell_parser_and_registry_scope_helpers(self):
        executable = os.environ.get("TUNEBERTH_POWERSHELL") or shutil.which("pwsh")
        if not executable:
            self.skipTest("Opt in with TUNEBERTH_POWERSHELL; a parser check is not Windows runtime acceptance")
        script = REPOSITORY / "tool/windows_installer.ps1"
        command = r'''
$tokens=$null; $errors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile($args[0],[ref]$tokens,[ref]$errors)
if($errors.Count){$errors | ForEach-Object {$_.Message}; exit 1}
$names=@('AllowedRegistryChange','SameValue','StringValue','DwordValue')
$ast.FindAll({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $names -contains $node.Name},$true) | ForEach-Object {Invoke-Expression $_.Extent.Text}
$AppId='de.tyverse.tuneberth'; $ProgId='de.tyverse.tuneberth.Audio'; $InstallerKey='Software\Tuneberth\Installer'
$AudioExtensions=@('mp3','flac','wav','m4a','aac','ogg','opus','wma','alac','ape','aiff','aif','wv','dsf','dff','mp4a')
$checks=@(
 (AllowedRegistryChange 'Software\Classes\de.tyverse.tuneberth.Audio\shell\open\command' ''),
 (!(AllowedRegistryChange 'Software\Classes\de.tyverse.tuneberth.AudioOther\shell\open\command' '')),
 (!(AllowedRegistryChange 'Software\Classes\Applications\tuneberth.exeOther\shell\open\command' '')),
 (!(AllowedRegistryChange 'Software\Tuneberth\CapabilitiesOther' 'ApplicationName')),
 (!(AllowedRegistryChange 'Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\.mp3\UserChoice' 'ProgId')),
 (AllowedRegistryChange 'software\classes\.FLAC\OpenWithProgids' $ProgId),
 (!(AllowedRegistryChange 'Software\Classes\.exe\OpenWithProgids' $ProgId)),
 (SameValue (StringValue 'A') ((@{kind='String';data='A';exists=$true} | ConvertTo-Json) | ConvertFrom-Json)),
 (!(SameValue (StringValue 'A') (StringValue 'a')))
)
$zero='{"files":{}}' | ConvertFrom-Json
$one='{"files":{"single":{}}}' | ConvertFrom-Json
$several='{"files":{"Count":{},"a":{},"b":{}}}' | ConvertFrom-Json
$checks+=@((@($zero.files.PSObject.Properties).Length -eq 0),(@($one.files.PSObject.Properties).Length -eq 1),(@($several.files.PSObject.Properties).Length -eq 3))
if($checks -contains $false){$checks | ConvertTo-Json; exit 1}
'''
        with tempfile.TemporaryDirectory(prefix="powershell-installer-parser-") as temporary:
            runner = Path(temporary) / "parse.ps1"
            runner.write_text(command, encoding="utf-8")
            result = subprocess.run([executable, "-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(runner), str(script)], text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_nsis_fixture_compiles_but_aborts_before_any_installation(self):
        executable = os.environ.get("TUNEBERTH_NSIS") or shutil.which("makensis")
        if not executable:
            self.skipTest("Opt in with TUNEBERTH_NSIS; fixture compilation is not a real Windows installer")
        with tempfile.TemporaryDirectory(prefix="nsis-compiler-fixture-") as temporary:
            work = Path(temporary)
            payload = work / "payload"
            payload.mkdir()
            logical=payload/'data/${SEC_PLAYER}'/'literal ${UNDEFINED_MACRO} $dollar.txt'
            logical.parent.mkdir(parents=True)
            logical.write_text("Compiler validation fixture; never distributed", encoding="utf-8")
            packed=work/'packed'
            files=flatten_payload(payload,packed,snapshot(payload))
            catalog = work / "payload.json"
            catalog.write_text(json.dumps({'files':files}), encoding="utf-8")
            script=work/'installer.ps1'
            script.write_bytes(b'\xef\xbb\xbf'+(REPOSITORY/'tool/windows_installer.ps1').read_bytes())
            shutil.copyfile(REPOSITORY/'windows/runner/resources/app_icon.ico',work/'setup.ico')
            output = work / "compiler-validation-only.exe"
            source = work / "fixture.nsi"
            source.write_text(generate_nsis(packed, script, catalog,
                                           output, "0.1.0+1", (0, 1, 0, 1), "x64", compiler_fixture=True), encoding="utf-8")
            result = subprocess.run([executable, "-NOCD", source.name], cwd=work, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(output.is_file())
            self.assertTrue(output.read_bytes().startswith(b"MZ"))


if __name__ == "__main__":
    unittest.main()
