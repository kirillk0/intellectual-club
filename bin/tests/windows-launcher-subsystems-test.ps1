[CmdletBinding()]
param(
    [string]$GuiLauncherPath,
    [string]$CliLauncherPath,
    [string]$AuthenticatorPath,
    [string]$OAuthPath
)

$ErrorActionPreference = "Stop"

$repositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$releaseDirectory = Join-Path $repositoryRoot "native_tools\target\x86_64-pc-windows-msvc\release"

if (-not $GuiLauncherPath) {
    $GuiLauncherPath = Join-Path $releaseDirectory "intellectual-club-launcher.exe"
}
if (-not $CliLauncherPath) {
    $CliLauncherPath = Join-Path $releaseDirectory "intellectual-club-launcher-cli.exe"
}

if (-not $AuthenticatorPath) {
    $AuthenticatorPath = Join-Path $releaseDirectory "ic-authenticator.exe"
}
if (-not $OAuthPath) {
    $OAuthPath = Join-Path $releaseDirectory "openai-oauth.exe"
}

function Get-PeSubsystem {
    param([Parameter(Mandatory)][string]$Path)

    $bytes = [System.IO.File]::ReadAllBytes((Resolve-Path $Path).Path)
    if ($bytes.Length -lt 64 -or $bytes[0] -ne 0x4D -or $bytes[1] -ne 0x5A) {
        throw "Not a valid PE file: $Path"
    }

    $peOffset = [BitConverter]::ToInt32($bytes, 0x3C)
    $optionalHeaderOffset = $peOffset + 24
    $subsystemOffset = $optionalHeaderOffset + 68
    if ($peOffset -lt 0 -or $subsystemOffset + 2 -gt $bytes.Length) {
        throw "Invalid PE header offsets: $Path"
    }
    if ([BitConverter]::ToUInt32($bytes, $peOffset) -ne 0x00004550) {
        throw "PE signature is missing: $Path"
    }

    return [BitConverter]::ToUInt16($bytes, $subsystemOffset)
}

foreach ($path in @($GuiLauncherPath, $AuthenticatorPath)) {
    $subsystem = Get-PeSubsystem -Path $path
    if ($subsystem -ne 2) {
        throw "$path must use the Windows GUI subsystem (2), got $subsystem"
    }
}
foreach ($path in @($CliLauncherPath, $OAuthPath)) {
    $subsystem = Get-PeSubsystem -Path $path
    if ($subsystem -ne 3) {
        throw "$path must use the Windows CUI subsystem (3), got $subsystem"
    }
}

Write-Host "Windows launcher and OAuth subsystem test passed (GUI=2, CLI=3)."
