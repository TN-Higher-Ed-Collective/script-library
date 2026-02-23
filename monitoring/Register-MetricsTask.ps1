<#
.SYNOPSIS
    Registers a scheduled task to run Export-QueueMetrics.ps1 at a regular interval.
.DESCRIPTION
    Creates a Windows scheduled task that runs the metrics exporter every N minutes
    under the SYSTEM account. If the task already exists, it is re-created.

    All values are configurable via parameters or a JSON config file.
.PARAMETER ConfigFile
    Path to JSON configuration file.
.PARAMETER TaskName
    Name of the scheduled task (default: Export-QueueMetrics).
.PARAMETER ScriptPath
    Full path to Export-QueueMetrics.ps1.
.PARAMETER IntervalMinutes
    How often to run the task in minutes (default: 2).
.PARAMETER UptimeKumaPushUrl
    Uptime Kuma push URL to pass to the metrics script.
.EXAMPLE
    .\Register-MetricsTask.ps1 -ScriptPath "C:\Scripts\Export-QueueMetrics.ps1"
.EXAMPLE
    .\Register-MetricsTask.ps1 -ConfigFile ".\config.json"
.NOTES
    Must be run as Administrator.
    Uses -Days 3650 for repetition duration (workaround for TimeSpan.MaxValue overflow).

    Community: TN Higher Ed Tech Collective
    License: MIT
#>

#Requires -RunAsAdministrator

[CmdletBinding()]
param(
    [string]$ConfigFile,
    [string]$TaskName,
    [string]$ScriptPath,
    [int]$IntervalMinutes,
    [string]$UptimeKumaPushUrl
)

# Load config if provided
$Config = @{}
if ($ConfigFile -and (Test-Path $ConfigFile)) {
    $Config = Get-Content $ConfigFile | ConvertFrom-Json
}

# Resolve settings
$cfgTaskName = if ($TaskName) { $TaskName }
               elseif ($Config.ScheduledTask -and $Config.ScheduledTask.MetricsTaskName) { $Config.ScheduledTask.MetricsTaskName }
               else { "Export-QueueMetrics" }

$cfgScriptPath = if ($ScriptPath) { $ScriptPath }
                 else { Join-Path $PSScriptRoot "Export-QueueMetrics.ps1" }

$cfgInterval = if ($IntervalMinutes) { $IntervalMinutes }
               elseif ($Config.ScheduledTask -and $Config.ScheduledTask.MetricsIntervalMinutes) { $Config.ScheduledTask.MetricsIntervalMinutes }
               else { 2 }

$cfgPushUrl = if ($UptimeKumaPushUrl) { $UptimeKumaPushUrl }
              elseif ($Config.Monitoring -and $Config.Monitoring.UptimeKumaPushUrl) { $Config.Monitoring.UptimeKumaPushUrl }
              else { "" }

# Build argument string
$arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$cfgScriptPath`""
if ($ConfigFile) { $arguments += " -ConfigFile `"$ConfigFile`"" }
if ($cfgPushUrl) { $arguments += " -UptimeKumaPushUrl `"$cfgPushUrl`"" }

# Remove existing task if present
$existing = Get-ScheduledTask -TaskName $cfgTaskName -ErrorAction SilentlyContinue
if ($existing) {
    Write-Host "Removing existing task '$cfgTaskName'..."
    Unregister-ScheduledTask -TaskName $cfgTaskName -Confirm:$false
}

$action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $arguments

# Use -Days 3650 (~10 years) instead of TimeSpan.MaxValue which overflows the XML schema
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) `
    -RepetitionInterval (New-TimeSpan -Minutes $cfgInterval) `
    -RepetitionDuration (New-TimeSpan -Days 3650)

$settings = New-ScheduledTaskSettingsSet `
    -StartWhenAvailable `
    -DontStopOnIdleEnd `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 1) `
    -MultipleInstances IgnoreNew

$principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest

Register-ScheduledTask `
    -TaskName $cfgTaskName `
    -Action $action `
    -Trigger $trigger `
    -Settings $settings `
    -Principal $principal `
    -Description "Exports queue metrics for Prometheus and sends Uptime Kuma heartbeat every $cfgInterval minutes."

Write-Host "Scheduled task '$cfgTaskName' registered. Starting first run..."
Start-ScheduledTask -TaskName $cfgTaskName
Write-Host "Done."
