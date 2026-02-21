<#
Baseline-Workstation.ps1
Applies a small, low-blast-radius Windows baseline (mostly HKCU + one HKLM policy).
Run in elevated PowerShell for the HKLM policy. Everything else works non-elevated.

Usage:
  .\Baseline-Workstation.ps1 -Apply
  .\Baseline-Workstation.ps1 -Apply -RestartExplorer
  .\Baseline-Workstation.ps1 -Rollback
  .\Baseline-Workstation.ps1 -Status
#>

[CmdletBinding()]
param(
  [switch]$Apply,
  [switch]$Rollback,
  [switch]$Status,
  [switch]$RestartExplorer
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$BaselineId = "BaselineWorkstation_v1"
$StateRoot  = Join-Path $env:LOCALAPPDATA "BaselineWorkstation"
$StateFile  = Join-Path $StateRoot "state.json"

function Test-IsAdmin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  $p  = New-Object Security.Principal.WindowsPrincipal($id)
  return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Ensure-Path($Path) {
  if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
}

function Read-State {
  if (Test-Path $StateFile) {
    return (Get-Content -Raw $StateFile | ConvertFrom-Json)
  }
  return $null
}

function Write-State($obj) {
  Ensure-Path $StateRoot
  ($obj | ConvertTo-Json -Depth 6) | Set-Content -Encoding UTF8 $StateFile
}

function Get-Value($HivePath, $Name) {
  try {
    $p = Get-ItemProperty -Path $HivePath -ErrorAction Stop
    if ($null -ne $p.$Name) { return $p.$Name }
    return $null
  } catch {
    return $null
  }
}

function Set-Dword($HivePath, $Name, $Value) {
  Ensure-Path $HivePath
  $existing = Get-Value $HivePath $Name
  New-ItemProperty -Path $HivePath -Name $Name -Value ([int]$Value) -PropertyType DWord -Force | Out-Null
  return $existing
}

function Get-DefaultStringValue($HivePath) {
  try {
    return (Get-Item -Path $HivePath -ErrorAction Stop).GetValue("")
  } catch {
    return $null
  }
}

function Set-DefaultStringValue($HivePath, $Value) {
  # Registry unnamed "(Default)" value uses empty string name: ""
  Ensure-Path $HivePath

  if ($HivePath -notlike "HKCU:*") {
    throw "Set-DefaultStringValue supports HKCU only. Got: $HivePath"
  }

  $subPath = $HivePath -replace '^HKCU:\\', ''
  $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($subPath)
  if (-not $key) { throw "Unable to open or create key: HKCU:\$subPath" }

  try {
    $key.SetValue("", $Value, [Microsoft.Win32.RegistryValueKind]::String)
  } finally {
    $key.Close()
  }
}

function Remove-DefaultStringValue($HivePath) {
  if ($HivePath -notlike "HKCU:*") {
    throw "Remove-DefaultStringValue supports HKCU only. Got: $HivePath"
  }

  $subPath = $HivePath -replace '^HKCU:\\', ''
  $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($subPath, $true)
  if (-not $key) { return }

  try {
    $key.DeleteValue("", $false)
  } finally {
    $key.Close()
  }
}

function Remove-Value($HivePath, $Name) {
  try { Remove-ItemProperty -Path $HivePath -Name $Name -Force -ErrorAction Stop | Out-Null } catch {}
}

function Remove-KeyIfEmpty($HivePath) {
  try {
    $key = Get-Item -Path $HivePath -ErrorAction Stop
    $props = @($key.Property)
    $subs  = @(Get-ChildItem -Path $HivePath -ErrorAction SilentlyContinue)
    if ($props.Count -eq 0 -and $subs.Count -eq 0) {
      Remove-Item -Path $HivePath -Force -ErrorAction Stop | Out-Null
    }
  } catch {}
}

# Baseline items
$Items = @(
  @{
    Id="ShowFileExtensions"
    Path="HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"
    Name="HideFileExt"
    Type="DWord"
    Value=0
  },
  @{
    Id="ExplorerLaunchToThisPC"
    Path="HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced"
    Name="LaunchTo"
    Type="DWord"
    Value=1
  },
  @{
    Id="DisableBingStartSearch"
    Path="HKCU:\Software\Policies\Microsoft\Windows\Explorer"
    Name="DisableSearchBoxSuggestions"
    Type="DWord"
    Value=1
  },
  @{
    Id="DisableAdvertisingId"
    Path="HKCU:\Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo"
    Name="Enabled"
    Type="DWord"
    Value=0
  },
  @{
    Id="DisableStartupDelay"
    Path="HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Serialize"
    Name="StartupDelayInMSec"
    Type="DWord"
    Value=0
  },
  @{
    Id="DisableWindowsTips"
    Path="HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager"
    Name="SubscribedContent-338389Enabled"
    Type="DWord"
    Value=0
  },
  @{
    Id="DisableConsumerFeatures"
    Path="HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent"
    Name="DisableWindowsConsumerFeatures"
    Type="DWord"
    Value=1
    RequiresAdmin=$true
  },
  @{
    Id="Win11ClassicContextMenu"
    Path="HKCU:\Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\InprocServer32"
    Name="(default)"
    Type="DefaultString"
    Value=""
  }
)

function Restart-Explorer {
  try { Stop-Process -Name explorer -Force -ErrorAction Stop } catch {}
  Start-Process explorer.exe | Out-Null
}

function Apply-Baseline {
  $isAdmin = Test-IsAdmin
  $state = [ordered]@{
    BaselineId = $BaselineId
    AppliedAt  = (Get-Date).ToString("o")
    IsAdmin    = $isAdmin
    Items      = @()
  }

  foreach ($it in $Items) {
    $requiresAdmin = [bool]($it.ContainsKey('RequiresAdmin') -and $it['RequiresAdmin'])
    if ($requiresAdmin -and -not $isAdmin) {
      $state.Items += [ordered]@{
        Id=$it.Id; Path=$it.Path; Name=$it.Name; Skipped=$true; Reason="Requires admin"
      }
      continue
    }

    try {
      $prev = $null
      if ($it.Type -eq "DWord") {
        $prev = Set-Dword $it.Path $it.Name $it.Value
      } elseif ($it.Type -eq "DefaultString") {
        $prev = Get-DefaultStringValue $it.Path
        Set-DefaultStringValue $it.Path $it.Value
      } else {
        throw "Unknown item type: $($it.Type)"
      }

      $state.Items += [ordered]@{
        Id=$it.Id; Path=$it.Path; Name=$it.Name; Type=$it.Type; Value=$it.Value; Previous=$prev; Skipped=$false
      }
    } catch {
      $state.Items += [ordered]@{
        Id=$it.Id; Path=$it.Path; Name=$it.Name; Skipped=$true; Reason=$_.Exception.Message
      }
      continue
    }
  }

  Write-State $state
  "Applied baseline. State saved to: $StateFile"
}

function Rollback-Baseline {
  $state = Read-State
  if (-not $state) { "No state file found at: $StateFile"; return }

  $isAdmin = Test-IsAdmin

  foreach ($entry in $state.Items) {
    if ($entry.Skipped) { continue }

    $path = $entry.Path
    $name = $entry.Name
    $prev = $entry.Previous

    $needsAdmin = ($path -like "HKLM:*")
    if ($needsAdmin -and -not $isAdmin) {
      "Skipped rollback for HKLM item (needs admin): $($entry.Id)"
      continue
    }

    try {
      if ($entry.Type -eq "DWord") {
        if ($null -eq $prev) {
          Remove-Value $path $name
        } else {
          Ensure-Path $path
          New-ItemProperty -Path $path -Name $name -Value ([int]$prev) -PropertyType DWord -Force | Out-Null
        }
      } elseif ($entry.Type -eq "DefaultString") {
        if ($null -eq $prev) {
          Remove-DefaultStringValue $path
        } else {
          Set-DefaultStringValue $path ([string]$prev)
        }
      }
      Remove-KeyIfEmpty $path
    } catch {
      "Rollback failed for $($entry.Id): $($_.Exception.Message)"
      continue
    }
  }

  "Rollback complete. (State file retained: $StateFile)"
}

function Show-Status {
  foreach ($it in $Items) {
    if ($it.Type -eq "DWord") {
      $cur = Get-Value $it.Path $it.Name
      "{0,-28}  {1}" -f $it.Id, ($(if ($null -eq $cur) {"<missing>"} else {$cur}))
    } elseif ($it.Type -eq "DefaultString") {
      $cur = Get-DefaultStringValue $it.Path
      "{0,-28}  {1}" -f $it.Id, ($(if ($null -eq $cur) {"<missing>"} else {('"'+$cur+'"')}))
    }
  }
}

if (-not ($Apply -or $Rollback -or $Status)) {
  throw "Pick one: -Apply, -Rollback, or -Status"
}

if ($Apply)    { Apply-Baseline }
if ($Rollback) { Rollback-Baseline }
if ($Status)   { Show-Status }

if ($RestartExplorer) { Restart-Explorer; "Explorer restarted." }
