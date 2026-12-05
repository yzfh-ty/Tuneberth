[CmdletBinding()]
param(
    [string]$JavaHome,
    [switch]$Offline
)

$ErrorActionPreference = 'Stop'
$ownerWorkspace = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..'))
$ownerHostAndroid = Join-Path $ownerWorkspace 'android'
$ownerWrapperName = if ([IO.Path]::DirectorySeparatorChar -eq '\') { 'gradlew.bat' } else { 'gradlew' }
$ownerWrapper = Join-Path $ownerHostAndroid $ownerWrapperName
if (-not (Test-Path -LiteralPath (Join-Path $ownerWorkspace '.flutter-plugins-dependencies'))) {
    throw 'Run flutter pub get from the repository root before running Android owner tests.'
}
if (-not (Test-Path -LiteralPath $ownerWrapper)) {
    throw 'The host Android Gradle wrapper is missing.'
}

$ownerPreviousJavaHome = $env:JAVA_HOME
try {
    if ($JavaHome) {
        $ownerJavaName = if ([IO.Path]::DirectorySeparatorChar -eq '\') { 'java.exe' } else { 'java' }
        if (-not (Test-Path -LiteralPath (Join-Path $JavaHome "bin/$ownerJavaName"))) {
            throw 'JavaHome must point to an installed JDK.'
        }
        $env:JAVA_HOME = [IO.Path]::GetFullPath($JavaHome)
    }
    $ownerArguments = @(':tuneberth_android_owner:testDebugUnitTest', '--no-daemon')
    if ($Offline) { $ownerArguments += '--offline' }
    Push-Location -LiteralPath $ownerHostAndroid
    try {
        & $ownerWrapper @ownerArguments
        $ownerExit = $LASTEXITCODE
    } finally {
        Pop-Location
    }
} finally {
    $env:JAVA_HOME = $ownerPreviousJavaHome
}
exit $ownerExit
