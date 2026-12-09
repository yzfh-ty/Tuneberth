param(
  [Parameter(Mandatory=$true)][ValidateSet('Install','Uninstall')][string]$Mode,
  [string]$Payload,
  [string]$Catalog,
  [ValidateSet('0','1')][string]$DesktopChoice = '1',
  [ValidateSet('0','1')][string]$AssociationChoice = '1'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$AppId = 'de.tyverse.tuneberth'
$ProgId = 'de.tyverse.tuneberth.Audio'
$InstallerKey = 'Software\Tuneberth\Installer'
$Protocol = 1
$AudioExtensions = @('mp3','flac','wav','m4a','aac','ogg','opus','wma','alac','ape','aiff','aif','wv','dsf','dff','mp4a')
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$Sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$LocalData = [Environment]::GetFolderPath('LocalApplicationData')
$Root = [IO.Path]::GetFullPath((Join-Path $LocalData 'Programs\Tuneberth'))
$RootMarker = Join-Path $Root '.tuneberth-root.json'
$Registry = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
  [Microsoft.Win32.RegistryHive]::CurrentUser,
  [Microsoft.Win32.RegistryView]::Registry64
)
$LogDirectory = Join-Path $LocalData 'Tuneberth\InstallerLogs'
[IO.Directory]::CreateDirectory($LogDirectory) | Out-Null
$LogFile = Join-Path $LogDirectory ('installer-' + [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss-fff') + '.log')

function Log([string]$Message) {
  [IO.File]::AppendAllText($LogFile, [DateTime]::UtcNow.ToString('o') + ' ' + $Message + [Environment]::NewLine, $Utf8)
}

function Fail([string]$Message) { throw [InvalidOperationException]$Message }

function HashFile([string]$Path) {
  $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
  try {
    $hash = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($hash.ComputeHash($stream))).Replace('-','').ToLowerInvariant() }
    finally { $hash.Dispose() }
  } finally { $stream.Dispose() }
}

function NoReparse([string]$Path) {
  $current = [IO.Path]::GetFullPath($Path)
  while ($current) {
    if ([IO.File]::Exists($current) -or [IO.Directory]::Exists($current)) {
      if (([IO.File]::GetAttributes($current) -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        Fail 'Installer paths cannot use links or junctions.'
      }
    }
    $parent = [IO.Path]::GetDirectoryName($current)
    if ($parent -eq $current) { break }
    $current = $parent
  }
}

function RelativeFile([string]$Directory, [string]$Name) {
  if (!$Name -or $Name.Length -gt 2048 -or $Name.Contains('\') -or $Name.StartsWith('/') -or $Name.Contains(':')) {
    Fail 'Invalid managed file path.'
  }
  foreach ($part in $Name.Split('/')) {
    if (!$part -or $part -eq '.' -or $part -eq '..' -or $part -match '[<>:"\|?*\x00-\x1f]' -or
      $part.EndsWith('.') -or $part.EndsWith(' ') -or $part -match '^(?i:con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)') {
      Fail 'Invalid managed file component.'
    }
  }
  $result = [IO.Path]::GetFullPath((Join-Path $Directory ($Name.Replace('/','\'))))
  if (!$result.StartsWith([IO.Path]::GetFullPath($Directory) + '\', [StringComparison]::OrdinalIgnoreCase)) {
    Fail 'A managed file escaped its version directory.'
  }
  NoReparse $result
  return $result
}

function ReadJson([string]$Path) {
  NoReparse $Path
  $info = New-Object IO.FileInfo($Path)
  if (!$info.Exists -or $info.Length -gt 16MB) { Fail 'Missing or oversized installation metadata.' }
  return ([IO.File]::ReadAllText($Path, $Utf8) | ConvertFrom-Json)
}

function WriteJson([string]$Path, $Value) {
  $temporary = $Path + '.write-' + [Guid]::NewGuid().ToString('N')
  $stream = New-Object IO.FileStream($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
  try {
    $bytes = $Utf8.GetBytes(($Value | ConvertTo-Json -Depth 20 -Compress))
    $stream.Write($bytes,0,$bytes.Length)
    $stream.Flush($true)
  } finally { $stream.Dispose() }
  try {
    if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temporary,$Path,$null) }
    else { [IO.File]::Move($temporary,$Path) }
  } finally { if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) } }
}

function RegistryRead([string]$Key, [string]$Name) {
  $opened = $Registry.OpenSubKey($Key,$false)
  if ($null -eq $opened) { return @{ exists=$false; data=$null; kind='String' } }
  try {
    if ($opened.GetValueNames() -notcontains $Name) { return @{ exists=$false; data=$null; kind='String' } }
    return @{ exists=$true; data=$opened.GetValue($Name,$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames); kind=$opened.GetValueKind($Name).ToString() }
  } finally { $opened.Dispose() }
}

function RegistryWrite([string]$Key, [string]$Name, $Value) {
  if (!$Value.exists) {
    $opened = $Registry.OpenSubKey($Key,$true)
    if ($null -ne $opened) { try { $opened.DeleteValue($Name,$false) } finally { $opened.Dispose() } }
    return
  }
  $opened = $Registry.CreateSubKey($Key,$true)
  try {
    $kind = [Microsoft.Win32.RegistryValueKind]$Value.kind
    $data = $Value.data
    switch ($Value.kind) {
      'DWord' { $data = [int]$data }
      'QWord' { $data = [long]$data }
      'MultiString' { $data = [string[]]$data }
      'Binary' { $data = [byte[]]$data }
      'None' { $data = [byte[]]$data }
    }
    $opened.SetValue($Name,$data,$kind)
  } finally { $opened.Dispose() }
}

function SameValue($First,$Second) {
  if ([bool]$First.exists -ne [bool]$Second.exists) { return $false }
  if (!$First.exists) { return $true }
  $firstHasKind = if ($First -is [Collections.IDictionary]) { $First.Contains('kind') } else { $null -ne $First.PSObject.Properties['kind'] }
  $secondHasKind = if ($Second -is [Collections.IDictionary]) { $Second.Contains('kind') } else { $null -ne $Second.PSObject.Properties['kind'] }
  if ($firstHasKind -ne $secondHasKind) { return $false }
  if ($firstHasKind -and $First.kind -ne $Second.kind) { return $false }
  if ($First.data -is [Array] -or $Second.data -is [Array]) {
    $a = @($First.data); $b = @($Second.data)
    if ($a.Length -ne $b.Length) { return $false }
    for ($i=0; $i -lt $a.Length; $i++) {
      if (![String]::Equals([string]$a[$i],[string]$b[$i],[StringComparison]::Ordinal)) { return $false }
    }
    return $true
  }
  return [String]::Equals([string]$First.data,[string]$Second.data,[StringComparison]::Ordinal)
}

function StringValue([string]$Value) { return @{ exists=$true; data=$Value; kind='String' } }
function DwordValue([int]$Value) { return @{ exists=$true; data=$Value; kind='DWord' } }

function GetInstaller([string]$Name) {
  $value = RegistryRead $InstallerKey $Name
  if ($value.exists) { return $value.data }
  return $null
}

function SetInstaller([string]$Name,[string]$Value) { RegistryWrite $InstallerKey $Name (StringValue $Value) }

function ConfirmRoot {
  NoReparse $Root
  $identity = GetInstaller 'Identity'
  if ($null -eq $identity) {
    if ($Mode -ne 'Install') { Fail 'No managed Tuneberth installation was found.' }
    if ([IO.Directory]::Exists($Root) -and [IO.Directory]::GetFileSystemEntries($Root).Length -ne 0) {
      Fail 'The installation folder belongs to an unconfirmed installation. Preserve or relocate it before retrying.'
    }
    $marker = @{ appId=$AppId; protocol=$Protocol; installId=[Guid]::NewGuid().ToString('N'); sid=$Sid; root=$Root }
    # One registry value acknowledges initial root ownership before its marker
    # write, allowing an interrupted first installation to finish that write.
    SetInstaller 'Identity' ($marker | ConvertTo-Json -Depth 4 -Compress)
    $identity = GetInstaller 'Identity'
  }
  if ($identity.Length -gt 16384) { Fail 'Installation identity is oversized.' }
  $expected = $identity | ConvertFrom-Json
  if ($expected.appId -ne $AppId -or $expected.protocol -ne $Protocol -or
    $expected.installId -notmatch '^[a-f0-9]{32}$' -or $expected.sid -ne $Sid -or $expected.root -ne $Root) {
    Fail 'Installation ownership could not be confirmed.'
  }
  if (![IO.File]::Exists($RootMarker)) {
    if (GetInstaller 'RootHash') { Fail 'The confirmed root marker is missing.' }
    [IO.Directory]::CreateDirectory($Root) | Out-Null
    WriteJson $RootMarker $expected
  }
  $marker = ReadJson $RootMarker
  if ($marker.appId -ne $AppId -or $marker.protocol -ne $Protocol -or $marker.installId -ne $expected.installId -or
    $marker.sid -ne $Sid -or $marker.root -ne $Root) { Fail 'The installation marker belongs to another owner.' }
  $rootHash = GetInstaller 'RootHash'
  if ($rootHash -and $rootHash -ne (HashFile $RootMarker)) { Fail 'The root marker changed.' }
  if (!$rootHash) { SetInstaller 'RootHash' (HashFile $RootMarker) }
  return $marker
}

function VersionDirectory([string]$Id) {
  if ($Id -notmatch '^v-[a-f0-9]{32}$') { Fail 'Invalid managed version identity.' }
  $path = Join-Path (Join-Path $Root 'versions') $Id
  NoReparse $path
  return $path
}

function ReadVersion([string]$Id,$Owner) {
  $directory = VersionDirectory $Id
  $metadata = Join-Path $directory '.tuneberth-version.json'
  $expected = GetInstaller ('Version.' + $Id)
  if (!$expected -or $expected -ne (HashFile $metadata)) { Fail 'A managed version record changed.' }
  $value = ReadJson $metadata
  if ($value.appId -ne $AppId -or $value.protocol -ne $Protocol -or $value.installId -ne $Owner.installId -or
    $value.versionId -ne $Id -or @($value.files.PSObject.Properties).Length -gt 10000 -or
    @($value.registry).Length -gt 256 -or @($value.shortcuts).Length -gt 3) { Fail 'Invalid managed version record.' }
  foreach ($file in $value.files.PSObject.Properties) {
    RelativeFile $directory $file.Name | Out-Null
    if ($file.Value.sha256 -notmatch '^[a-f0-9]{64}$' -or $file.Value.bytes -lt 0) { Fail 'Invalid managed content fingerprint.' }
  }
  foreach ($change in @($value.registry)) {
    if (!(AllowedRegistryChange $change.key $change.name)) { Fail 'Invalid managed registry scope.' }
  }
  $paths = ShortcutPaths
  foreach ($change in @($value.shortcuts)) {
    if ($paths.Values -notcontains $change.path) { Fail 'Invalid managed shortcut scope.' }
  }
  return $value
}

function ManagedVersions {
  $opened = $Registry.OpenSubKey($InstallerKey,$false)
  if ($null -eq $opened) { return @() }
  try { return @($opened.GetValueNames() | Where-Object { $_ -match '^Version\.v-[a-f0-9]{32}$' } | ForEach-Object { $_.Substring(8) }) }
  finally { $opened.Dispose() }
}

function AllowedRegistryChange([string]$Key,[string]$Name) {
  if ($Key -match '(?i)UserChoice') { return $false }
  if ($Key -eq $InstallerKey -and $Name -eq 'ActiveVersion') { return $true }
  if ($Key -eq 'Software\RegisteredApplications' -and $Name -eq $AppId) { return $true }
  if ($Key -eq ('Software\Classes\' + $ProgId) -and $Name -in @('','MultiSelectModel')) { return $true }
  if ($Key -in @(('Software\Classes\' + $ProgId + '\DefaultIcon'),('Software\Classes\' + $ProgId + '\shell\open\command')) -and $Name -eq '') { return $true }
  if ($Key -eq 'Software\Classes\Applications\tuneberth.exe' -and $Name -eq 'FriendlyAppName') { return $true }
  if ($Key -eq 'Software\Classes\Applications\tuneberth.exe\shell\open\command' -and $Name -eq '') { return $true }
  if ($Key -eq 'Software\Tuneberth\Capabilities' -and $Name -in @('ApplicationName','ApplicationDescription')) { return $true }
  if ($Key -in @('Software\Classes\Applications\tuneberth.exe\SupportedTypes','Software\Tuneberth\Capabilities\FileAssociations') -and
    $Name.StartsWith('.') -and $AudioExtensions -contains $Name.Substring(1)) { return $true }
  if ($Key -eq 'Software\Microsoft\Windows\CurrentVersion\Uninstall\Tuneberth' -and
    $Name -in @('DisplayName','DisplayVersion','Publisher','InstallLocation','DisplayIcon','UninstallString','NoModify','NoRepair')) { return $true }
  if ($Key -match '^Software\\Classes\\\.([a-z0-9]{1,8})\\OpenWithProgids$' -and
    $AudioExtensions -contains $Matches[1] -and $Name -eq $ProgId) { return $true }
  return $false
}

function ConfirmRegistryValueOwner([string]$Key,[string]$Name,$Before,$Versions,$Owner) {
  if (!$Before.exists) { return }
  foreach ($version in @($Versions)) {
    if ((GetInstaller ('Published.' + $version)) -ne '1') { continue }
    foreach ($old in @((ReadVersion $version $Owner).registry)) {
      if ($old.key -eq $Key -and $old.name -eq $Name -and (SameValue $Before $old.after)) { return }
    }
  }
  Fail 'An existing same-name registry value is not owned by this installation; it has been preserved.'
}

function ShortcutPaths {
  $programs = [Environment]::GetFolderPath('Programs')
  $desktop = [Environment]::GetFolderPath('DesktopDirectory')
  return @{
    start=(Join-Path $programs 'Tuneberth\Tuneberth.lnk');
    uninstall=(Join-Path $programs 'Tuneberth\Uninstall Tuneberth.lnk');
    desktop=(Join-Path $desktop 'Tuneberth.lnk')
  }
}

function FileValue([string]$Path) {
  if (![IO.File]::Exists($Path)) { return @{ exists=$false; data=$null } }
  NoReparse $Path
  if ((New-Object IO.FileInfo($Path)).Length -gt 1MB) { Fail 'Shortcut metadata is oversized.' }
  return @{ exists=$true; data=[Convert]::ToBase64String([IO.File]::ReadAllBytes($Path)) }
}

function FileValueWrite([string]$Path,$Value) {
  NoReparse $Path
  if (!$Value.exists) { if ([IO.File]::Exists($Path)) { [IO.File]::Delete($Path) }; return }
  [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path)) | Out-Null
  $temporary = $Path + '.write-' + [Guid]::NewGuid().ToString('N')
  try {
    [IO.File]::WriteAllBytes($temporary,[Convert]::FromBase64String($Value.data))
    if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temporary,$Path,$null) }
    else { [IO.File]::Move($temporary,$Path) }
  } finally { if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) } }
}

function ReadTransaction($Owner) {
  $encoded = GetInstaller 'PendingTransaction'
  if (!$encoded) { return $null }
  if ($encoded.Length -gt 1MB) { Fail 'The installation transaction is oversized.' }
  $value = $encoded | ConvertFrom-Json
  if ($value.appId -ne $AppId -or $value.protocol -ne $Protocol -or $value.installId -ne $Owner.installId -or
    $value.versionId -notmatch '^v-[a-f0-9]{32}$' -or @($value.registry).Length -gt 256 -or @($value.shortcuts).Length -gt 3) { Fail 'Invalid installation transaction.' }
  $paths = ShortcutPaths
  foreach ($change in $value.registry) {
    if (!(AllowedRegistryChange $change.key $change.name)) { Fail 'A transaction escaped its registry scope.' }
  }
  foreach ($change in $value.shortcuts) {
    if ($paths.Values -notcontains $change.path) { Fail 'A transaction escaped its shortcut scope.' }
  }
  return $value
}

function ClearTransaction {
  RegistryWrite $InstallerKey 'PendingTransaction' @{ exists=$false; data=$null; kind='String' }
}

function RestoreTransaction($Owner) {
  $transaction = ReadTransaction $Owner
  if ($null -eq $transaction) { return }
  Log 'Recovering the previous registration transaction.'
  foreach ($change in @($transaction.shortcuts)) {
    $current = FileValue $change.path
    if (SameValue $current $change.after) { FileValueWrite $change.path $change.before }
    elseif (!(SameValue $current $change.before)) { Fail 'A shortcut changed during recovery; it has been preserved.' }
  }
  foreach ($change in @($transaction.registry)) {
    $current = RegistryRead $change.key $change.name
    if (SameValue $current $change.after) { RegistryWrite $change.key $change.name $change.before }
    elseif (!(SameValue $current $change.before)) { Fail 'A registry value changed during recovery; it has been preserved.' }
  }
  RegistryWrite $InstallerKey ('Published.' + $transaction.versionId) @{ exists=$false; data=$null; kind='String' }
  ClearTransaction
}

function CompatibleWindowsTarget([string]$Native,[string]$Target,[int]$Major,[int]$Build) {
  if ($Major -lt 10) { return $false }
  if ($Native -eq 'x64' -and $Target -eq 'x64') { return $true }
  if ($Native -eq 'arm64' -and $Target -eq 'arm64') { return $true }
  return $Native -eq 'arm64' -and $Target -eq 'x64' -and ($Major -gt 10 -or $Build -ge 22000)
}

function NativeWindowsInfo {
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class TuneberthArchitecture {
  [StructLayout(LayoutKind.Sequential)] public struct SystemInfo {
    public ushort architecture; public ushort reserved; public uint pageSize;
    public IntPtr minimum; public IntPtr maximum; public IntPtr mask;
    public uint processors; public uint type; public uint granularity; public ushort level; public ushort revision;
  }
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] public struct VersionInfo {
    public uint size; public uint major; public uint minor; public uint build; public uint platform;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string servicePack;
  }
  [DllImport("kernel32.dll")] public static extern void GetNativeSystemInfo(out SystemInfo info);
  [DllImport("ntdll.dll", CharSet=CharSet.Unicode)] public static extern int RtlGetVersion(ref VersionInfo info);
  public static SystemInfo System() { SystemInfo value; GetNativeSystemInfo(out value); return value; }
  public static VersionInfo Version() {
    VersionInfo value=new VersionInfo(); value.size=(uint)Marshal.SizeOf(typeof(VersionInfo));
    if(RtlGetVersion(ref value)!=0) throw new InvalidOperationException("Windows version could not be confirmed");
    return value;
  }
}
'@
  $version=[TuneberthArchitecture]::Version()
  $system=[TuneberthArchitecture]::System()
  $architecture=switch($system.architecture){9 {'x64'};12 {'arm64'};default {'x86'}}
  return @{architecture=$architecture;major=[int]$version.major;build=[int]$version.build}
}

function SupportedPackageVersion($Value) {
  if ($Value -isnot [string]) { return $false }
  $versionMatch = [regex]::Match($Value, '\A([0-9]+)\.([0-9]+)\.([0-9]+)(?:-[0-9A-Za-z]+(?:[.-][0-9A-Za-z]+)*)?(?:\+(0|[1-9][0-9]{0,4}))?\z')
  if (!$versionMatch.Success) { return $false }
  foreach ($index in @(1,2,3,4)) {
    if (!$versionMatch.Groups[$index].Success) { continue }
    [uint32]$component = 0
    if (![uint32]::TryParse($versionMatch.Groups[$index].Value, [ref]$component) -or $component -gt 65535) { return $false }
  }
  return $true
}

function Install($Owner) {
  $catalogValue = ReadJson $Catalog
  $windows = NativeWindowsInfo
  if ($catalogValue.appId -ne $AppId -or $catalogValue.protocol -ne $Protocol -or
    !(CompatibleWindowsTarget $windows.architecture $catalogValue.architecture $windows.major $windows.build) -or !(SupportedPackageVersion $catalogValue.version) -or
    @($catalogValue.extensions).Length -gt 64 -or @($catalogValue.files.PSObject.Properties).Length -gt 10000) { Fail 'The payload does not match this Windows installation.' }
  if (@($catalogValue.extensions).Length -ne $AudioExtensions.Length -or
    @($catalogValue.extensions | Where-Object { $AudioExtensions -notcontains $_ }).Length -ne 0 -or
    @($catalogValue.extensions | Select-Object -Unique).Length -ne $AudioExtensions.Length) { Fail 'The audio association set changed.' }
  $versions = @(ManagedVersions)
  if ($versions.Length -ge 64) { Fail 'Retained program versions reached their limit; uninstall before installing again.' }
  foreach ($id in $versions) { ReadVersion $id $Owner | Out-Null }
  NoReparse $Payload
  $id = 'v-' + [Guid]::NewGuid().ToString('N')
  $directory = VersionDirectory $id
  $staging = Join-Path $Root ('.stage-' + [Guid]::NewGuid().ToString('N'))
  [IO.Directory]::CreateDirectory($staging) | Out-Null
  $files = @{}
  try {
  try {
    foreach ($file in $catalogValue.files.PSObject.Properties) {
      if ($file.Value.packedName -notmatch '^[0-9]{6}\.bin$') { Fail 'Invalid packed resource name.' }
      $source = RelativeFile $Payload $file.Value.packedName
      $destination = RelativeFile $staging $file.Name
      if ($file.Value.sha256 -notmatch '^[a-f0-9]{64}$' -or $file.Value.bytes -lt 0 -or
        (New-Object IO.FileInfo($source)).Length -ne $file.Value.bytes -or (HashFile $source) -ne $file.Value.sha256) { Fail 'A payload file failed its complete verification.' }
      [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination)) | Out-Null
      [IO.File]::Copy($source,$destination,$false)
      [IO.File]::SetAttributes($destination,[IO.FileAttributes]::Normal)
      if ((HashFile $destination) -ne $file.Value.sha256) { Fail 'A staged program file changed.' }
      $files[$file.Name] = @{ sha256=$file.Value.sha256; bytes=$file.Value.bytes }
    }
    $uninstaller = Join-Path $Payload 'Uninstall.exe'
    NoReparse $uninstaller
    $destination = Join-Path $staging 'Uninstall.exe'
    [IO.File]::Copy($uninstaller,$destination,$false)
    $files['Uninstall.exe'] = @{ sha256=(HashFile $destination); bytes=(New-Object IO.FileInfo($destination)).Length }
    $record = @{ appId=$AppId; protocol=$Protocol; installId=$Owner.installId; versionId=$id;
      architecture=$catalogValue.architecture; version=$catalogValue.version; files=$files; registry=@(); shortcuts=@() }
  } finally {
    # The candidate stays private until its complete registration record has
    # been built below. A failed copy can be removed without touching old files.
    if (!$files.ContainsKey('Uninstall.exe') -and [IO.Directory]::Exists($staging)) { [IO.Directory]::Delete($staging,$true) }
  }
  $executable = Join-Path $directory 'tuneberth.exe'
  $command = '"' + $executable + '" -- "%1"'
  $changes = New-Object 'System.Collections.Generic.List[object]'
  function Change([string]$Key,[string]$Name,$After) {
    if (!(AllowedRegistryChange $Key $Name)) { Fail 'Unexpected registry registration.' }
    $before = RegistryRead $Key $Name
    ConfirmRegistryValueOwner $Key $Name $before $versions $Owner
    $changes.Add(@{ key=$Key; name=$Name; before=$before; after=$After })
  }
  Change $InstallerKey 'ActiveVersion' (StringValue $id)
  $uninstall = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\Tuneberth'
  Change $uninstall 'DisplayName' (StringValue 'Tuneberth · 听泊')
  Change $uninstall 'DisplayVersion' (StringValue $catalogValue.version)
  Change $uninstall 'Publisher' (StringValue 'Tyverse')
  Change $uninstall 'InstallLocation' (StringValue $Root)
  Change $uninstall 'DisplayIcon' (StringValue ($executable + ',0'))
  Change $uninstall 'UninstallString' (StringValue ('"' + (Join-Path $directory 'Uninstall.exe') + '"'))
  Change $uninstall 'NoModify' (DwordValue 1)
  Change $uninstall 'NoRepair' (DwordValue 1)
  if ($AssociationChoice -eq '1') {
    Change ('Software\Classes\' + $ProgId) '' (StringValue 'Tuneberth audio')
    Change ('Software\Classes\' + $ProgId + '\DefaultIcon') '' (StringValue ($executable + ',0'))
    Change ('Software\Classes\' + $ProgId + '\shell\open\command') '' (StringValue $command)
    Change ('Software\Classes\' + $ProgId) 'MultiSelectModel' (StringValue 'Player')
    Change 'Software\Classes\Applications\tuneberth.exe' 'FriendlyAppName' (StringValue '听泊')
    Change 'Software\Classes\Applications\tuneberth.exe\shell\open\command' '' (StringValue $command)
    Change 'Software\Tuneberth\Capabilities' 'ApplicationName' (StringValue '听泊')
    Change 'Software\Tuneberth\Capabilities' 'ApplicationDescription' (StringValue 'Personal music player')
    Change 'Software\RegisteredApplications' $AppId (StringValue 'Software\Tuneberth\Capabilities')
    foreach ($extension in @($catalogValue.extensions)) {
      if ($extension -notmatch '^[a-z0-9]{1,8}$') { Fail 'Invalid registered audio extension.' }
      Change ('Software\Classes\.' + $extension + '\OpenWithProgids') $ProgId (StringValue '')
      Change 'Software\Classes\Applications\tuneberth.exe\SupportedTypes' ('.' + $extension) (StringValue '')
      Change 'Software\Tuneberth\Capabilities\FileAssociations' ('.' + $extension) (StringValue $ProgId)
    }
  }
  $shortcutChanges = New-Object 'System.Collections.Generic.List[object]'
  $paths = ShortcutPaths
  $shell = New-Object -ComObject WScript.Shell
  $shortcutWork = Join-Path $Root ('.shortcuts-' + [Guid]::NewGuid().ToString('N'))
  [IO.Directory]::CreateDirectory($shortcutWork) | Out-Null
  try {
    foreach ($kind in @('start','uninstall','desktop')) {
      if ($kind -eq 'desktop' -and $DesktopChoice -ne '1') { continue }
      $path = $paths[$kind]
      $before = FileValue $path
      if ($before.exists) {
        $owned = $false
        foreach ($version in $versions) {
          if ((GetInstaller ('Published.' + $version)) -ne '1') { continue }
          foreach ($oldShortcut in @((ReadVersion $version $Owner).shortcuts)) {
            if ($oldShortcut.path -eq $path -and (SameValue $before $oldShortcut.after)) { $owned=$true }
          }
        }
        if (!$owned) {
          Fail 'An existing shortcut is not owned by this installation.'
        }
      }
      $temporary = Join-Path $shortcutWork ($kind + '.lnk')
      $shortcut = $shell.CreateShortcut($temporary)
      $shortcut.TargetPath = if ($kind -eq 'uninstall') { Join-Path $directory 'Uninstall.exe' } else { $executable }
      $shortcut.WorkingDirectory = $directory
      $shortcut.IconLocation = $executable + ',0'
      $shortcut.Description = 'Tuneberth · 听泊'
      $shortcut.Save()
      $shortcutChanges.Add(@{ path=$path; before=$before; after=(FileValue $temporary) })
    }
  } finally {
    [Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell) | Out-Null
    [IO.Directory]::Delete($shortcutWork,$true)
  }
  $transaction = @{ appId=$AppId; protocol=$Protocol; installId=$Owner.installId; versionId=$id; registry=@($changes.ToArray()); shortcuts=@($shortcutChanges.ToArray()) }
  $record.registry = @($transaction.registry)
  $record.shortcuts = @($transaction.shortcuts)
  WriteJson (Join-Path $staging '.tuneberth-version.json') $record
  [IO.Directory]::CreateDirectory((Join-Path $Root 'versions')) | Out-Null
  [IO.Directory]::Move($staging,$directory)
  SetInstaller ('Version.' + $id) (HashFile (Join-Path $directory '.tuneberth-version.json'))
  $encodedTransaction = $transaction | ConvertTo-Json -Depth 20 -Compress
  if ($encodedTransaction.Length -gt 1MB) { Fail 'Registration transaction is oversized.' }
  # Registry SetValue is the single durable transaction-intent publication.
  SetInstaller 'PendingTransaction' $encodedTransaction
  try {
    foreach ($change in $transaction.registry) {
      if (!(SameValue (RegistryRead $change.key $change.name) $change.before)) { Fail 'A registration changed during installation.' }
      RegistryWrite $change.key $change.name $change.after
    }
    foreach ($change in $transaction.shortcuts) {
      if (!(SameValue (FileValue $change.path) $change.before)) { Fail 'A shortcut changed during installation.' }
      FileValueWrite $change.path $change.after
    }
    # Desired values in an inactive candidate are not registration ownership.
    # This private receipt commits actual publication; recovery clears it.
    SetInstaller ('Published.' + $id) '1'
    ClearTransaction
    Log ('Activated complete program version ' + $id + '. Previous versions are retained until uninstall.')
  } catch {
    RestoreTransaction $Owner
    throw
  }
  } finally {
    if ([IO.Directory]::Exists($staging)) { [IO.Directory]::Delete($staging,$true) }
  }
}

function DeleteEmptyDirectories([string]$Directory) {
  if (![IO.Directory]::Exists($Directory)) { return }
  NoReparse $Directory
  if ([IO.Directory]::GetFileSystemEntries($Directory).Length -eq 0) { [IO.Directory]::Delete($Directory) }
}

function DeleteOwnedEmptyDirectories([string]$Directory,$Record) {
  $directories = New-Object 'System.Collections.Generic.HashSet[string]'
  foreach ($file in $Record.files.PSObject.Properties) {
    $path = [IO.Path]::GetDirectoryName((RelativeFile $Directory $file.Name))
    while ($path -and $path -ne $Directory) {
      $directories.Add($path) | Out-Null
      $path = [IO.Path]::GetDirectoryName($path)
    }
  }
  foreach ($path in @($directories) | Sort-Object Length -Descending) { DeleteEmptyDirectories $path }
}

function Uninstall($Owner) {
  $versions = @(ManagedVersions)
  $records = @{}
  $handles = New-Object 'System.Collections.Generic.List[object]'
  $deletions = New-Object 'System.Collections.Generic.List[string]'
  try {
    foreach ($id in $versions) {
      $record = ReadVersion $id $Owner
      $records[$id] = $record
      $directory = VersionDirectory $id
      foreach ($file in $record.files.PSObject.Properties) {
        $path = RelativeFile $directory $file.Name
        if (![IO.File]::Exists($path)) { continue }
        if ((HashFile $path) -ne $file.Value.sha256) { continue }
        $stream = [IO.File]::Open($path,[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::Delete)
        $hash = [Security.Cryptography.SHA256]::Create()
        try { $digest = ([BitConverter]::ToString($hash.ComputeHash($stream))).Replace('-','').ToLowerInvariant() }
        catch { $stream.Dispose(); throw }
        finally { $hash.Dispose() }
        if ($digest -ne $file.Value.sha256) { $stream.Dispose(); continue }
        $handles.Add($stream)
        $deletions.Add($path)
      }
    }
    # No payload deletion starts until all actual binary/file locks passed.
    foreach ($path in $deletions) { [IO.File]::Delete($path) }
  } finally { foreach ($stream in $handles) { $stream.Dispose() } }
  foreach ($id in $records.Keys) {
    if ((GetInstaller ('Published.' + $id)) -ne '1') { continue }
    $record = $records[$id]
    foreach ($change in @($record.shortcuts)) {
      if (SameValue (FileValue $change.path) $change.after) { FileValueWrite $change.path @{ exists=$false; data=$null } }
    }
    foreach ($change in @($record.registry)) {
      if (!(AllowedRegistryChange $change.key $change.name)) { Fail 'Invalid removal registry scope.' }
      if (SameValue (RegistryRead $change.key $change.name) $change.after) {
        RegistryWrite $change.key $change.name @{ exists=$false; data=$null; kind='String' }
      }
    }
  }
  foreach ($id in $versions) {
    $directory = VersionDirectory $id
    $metadata = Join-Path $directory '.tuneberth-version.json'
    DeleteOwnedEmptyDirectories $directory $records[$id]
    if ([IO.Directory]::Exists($directory) -and [IO.Directory]::GetFileSystemEntries($directory).Length -eq 1 -and [IO.File]::Exists($metadata)) {
      RegistryWrite $InstallerKey ('Version.' + $id) @{ exists=$false; data=$null; kind='String' }
      RegistryWrite $InstallerKey ('Published.' + $id) @{ exists=$false; data=$null; kind='String' }
      [IO.File]::Delete($metadata)
    }
    DeleteEmptyDirectories $directory
  }
  RegistryWrite $InstallerKey 'ActiveVersion' @{ exists=$false; data=$null; kind='String' }
  DeleteEmptyDirectories (Join-Path $Root 'versions')
  if (@(ManagedVersions).Length -eq 0 -and [IO.Directory]::GetFileSystemEntries($Root).Length -eq 1 -and [IO.File]::Exists($RootMarker)) {
    [IO.File]::Delete($RootMarker)
    foreach ($name in @('Identity','RootHash','ActiveVersion','PendingTransaction')) {
      RegistryWrite $InstallerKey $name @{ exists=$false; data=$null; kind='String' }
    }
    $opened = $Registry.OpenSubKey($InstallerKey,$false)
    if ($null -ne $opened) {
      try { $empty = $opened.GetValueNames().Length -eq 0 -and $opened.GetSubKeyNames().Length -eq 0 }
      finally { $opened.Dispose() }
      if ($empty) { $Registry.DeleteSubKey($InstallerKey,$false) }
    }
    DeleteEmptyDirectories $Root
  }
  Log 'Removed unchanged managed program files; modified or unknown files and all user data were preserved.'
}

$mutex = New-Object Threading.Mutex($false,('Local\TuneberthInstaller-' + $Sid))
$locked = $false
try {
  try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
  if (!$locked) { Fail 'Another Tuneberth installation operation is running.' }
  $owner = ConfirmRoot
  RestoreTransaction $owner
  if ($Mode -eq 'Install') { Install $owner } else { Uninstall $owner }
  Log 'Operation completed.'
  exit 0
} catch {
  try { Log $_.Exception.Message } catch { }
  Write-Error ('Tuneberth ' + $Mode + ' did not complete. See ' + $LogFile + '. ' + $_.Exception.Message) -ErrorAction Continue
  exit 1
} finally {
  if ($locked) { $mutex.ReleaseMutex() }
  $mutex.Dispose()
  $Registry.Dispose()
}
