```powershell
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

function Set-StringDefaultValue($HivePath, $DefaultValue) {
  Ensure-Path $HivePath
  $existing = $null
  try {
    $existing = (Get-Item -Path $HivePath -ErrorAction Stop).GetValue("")
  } catch { $existing = $null }
  # Set default value (REG_SZ) to specified string (often empty string)
  Set-ItemProperty -Path $HivePath -Name "(default)" -Value $DefaultValue -Force | Out-Null
  return $existing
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

# Baseline items (small set, common, low risk)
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
  # One HKLM policy. Requires elevation.
  @{
    Id="DisableConsumerFeatures"
    Path="HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent"
    Name="DisableWindowsConsumerFeatures"
    Type="DWord"
    Value=1
    RequiresAdmin=$true
  },
  # Optional Win11 classic context menu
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
    if ($it.RequiresAdmin -and -not $isAdmin) {
      $state.Items += [ordered]@{
        Id=$it.Id; Path=$it.Path; Name=$it.Name; Skipped=$true; Reason="Requires admin"
      }
      continue
    }

    $prev = $null
    if ($it.Type -eq "DWord") {
      $prev = Set-Dword $it.Path $it.Name $it.Value
    } elseif ($it.Type -eq "DefaultString") {
      $prev = Set-StringDefaultValue $it.Path $it.Value
    } else {
      throw "Unknown item type: $($it.Type)"
    }

    $state.Items += [ordered]@{
      Id=$it.Id; Path=$it.Path; Name=$it.Name; Type=$it.Type; Value=$it.Value; Previous=$prev; Skipped=$false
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

    if ($entry.Type -eq "DWord") {
      if ($null -eq $prev) {
        Remove-Value $path $name
      } else {
        Ensure-Path $path
        New-ItemProperty -Path $path -Name $name -Value ([int]$prev) -PropertyType DWord -Force | Out-Null
      }
    } elseif ($entry.Type -eq "DefaultString") {
      if ($null -eq $prev) { $prev = "" }
      Ensure-Path $path
      Set-ItemProperty -Path $path -Name "(default)" -Value $prev -Force | Out-Null
    }

    Remove-KeyIfEmpty $path
  }

  "Rollback complete. (State file retained: $StateFile)"
}

function Show-Status {
  foreach ($it in $Items) {
    if ($it.Type -eq "DWord") {
      $cur = Get-Value $it.Path $it.Name
      "{0,-28}  {1}" -f $it.Id, ($(if ($null -eq $cur) {"<missing>"} else {$cur}))
    } elseif ($it.Type -eq "DefaultString") {
      $cur = $null
      try { $cur = (Get-Item -Path $it.Path -ErrorAction Stop).GetValue("") } catch { $cur = $null }
      "{0,-28}  {1}" -f $it.Id, ($(if ($null -eq $cur) {"<missing>"} else {('"'+$cur+'"')}))
    }
  }
}

if (-not ($Apply -or $Rollback -or $Status)) {
  throw "Pick one: -Apply, -Rollback, or -Status"
}

if ($Apply)   { Apply-Baseline }
if ($Rollback){ Rollback-Baseline }
if ($Status)  { Show-Status }

if ($RestartExplorer) { Restart-Explorer; "Explorer restarted." }
```

If you want it tighter, delete the rollback/state logic and keep only the `reg add` equivalents. This version is reusable and reversible.
