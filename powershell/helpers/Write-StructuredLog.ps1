<#
.SYNOPSIS
    Structured logging helper that writes to console, file, and Windows Event Log.
.DESCRIPTION
    Provides a unified logging function that writes to three destinations:
    1. Console (color-coded by severity)
    2. Log file (timestamped entries)
    3. Windows Event Log (when available — auto-disabled on non-Windows)

    Designed for PowerShell scripts that run as scheduled tasks where Write-Host
    output is invisible, making Event Log the primary observable audit trail.
.EXAMPLE
    . .\Write-StructuredLog.ps1
    Initialize-StructuredLog -EventSource "MyScript" -LogFile "C:\Logs\mylog.txt"
    Write-StructuredLogEntry "Processing started" -EventID 1000
    Write-StructuredLogEntry "User not found" -EventID 2001 -EntryType 'Warning'
.NOTES
    Cross-platform: Event Log auto-disabled on macOS/Linux.
    PowerShell Core on Windows: uses .NET EventLog methods instead of Write-EventLog cmdlet.

    Community: TN Higher Ed Tech Collective
    License: MIT
#>

$script:LogConfig = @{
    EventSource = ""
    LogName = "Application"
    LogFile = ""
    EventLogAvailable = $false
    UseWriteEventLogCmdlet = $false
}

function Initialize-StructuredLog {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string]$EventSource,
        [string]$LogName = "Application",
        [string]$LogFile
    )

    $script:LogConfig.EventSource = $EventSource
    $script:LogConfig.LogName = $LogName
    $script:LogConfig.LogFile = $LogFile

    # Set up Event Log (Windows only)
    $IsWindowsPlatform = $PSVersionTable.PSVersion.Major -le 5 -or $IsWindows
    if ($IsWindowsPlatform) {
        $cmdletAvailable = Get-Command Write-EventLog -ErrorAction SilentlyContinue

        if ($cmdletAvailable) {
            try {
                if (-not [System.Diagnostics.EventLog]::SourceExists($EventSource)) {
                    New-EventLog -LogName $LogName -Source $EventSource
                }
                $script:LogConfig.EventLogAvailable = $true
                $script:LogConfig.UseWriteEventLogCmdlet = $true
            } catch { Write-Warning "Could not create event source: $_" }
        } else {
            # PowerShell Core on Windows — use .NET methods
            try {
                if (-not [System.Diagnostics.EventLog]::SourceExists($EventSource)) {
                    [System.Diagnostics.EventLog]::CreateEventSource($EventSource, $LogName)
                }
                $script:LogConfig.EventLogAvailable = $true
            } catch { Write-Warning "Could not create event source via .NET: $_" }
        }
    }

    # Create log file directory if needed
    if ($LogFile) {
        $logDir = Split-Path $LogFile -Parent
        if ($logDir -and -not (Test-Path $logDir)) {
            New-Item -ItemType Directory -Path $logDir -Force | Out-Null
        }
    }
}

function Write-StructuredLogEntry {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string]$Message,
        [int]$EventID = 0,
        [ValidateSet('Information','Warning','Error')] [string]$EntryType = 'Information'
    )

    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $formatted = "[$timestamp] [$EntryType] $Message"

    # Console (color-coded)
    switch ($EntryType) {
        'Information' { Write-Host $formatted -ForegroundColor Green }
        'Warning'     { Write-Host $formatted -ForegroundColor Yellow }
        'Error'       { Write-Host $formatted -ForegroundColor Red }
    }

    # File
    if ($script:LogConfig.LogFile) {
        Add-Content -Path $script:LogConfig.LogFile -Value $formatted
    }

    # Windows Event Log
    if ($script:LogConfig.EventLogAvailable -and $EventID -gt 0) {
        try {
            if ($script:LogConfig.UseWriteEventLogCmdlet) {
                Write-EventLog -LogName $script:LogConfig.LogName -Source $script:LogConfig.EventSource `
                    -EventID $EventID -EntryType $EntryType -Message $Message
            } else {
                $log = New-Object System.Diagnostics.EventLog($script:LogConfig.LogName)
                $log.Source = $script:LogConfig.EventSource
                $entryTypeEnum = switch ($EntryType) {
                    'Information' { [System.Diagnostics.EventLogEntryType]::Information }
                    'Warning'     { [System.Diagnostics.EventLogEntryType]::Warning }
                    'Error'       { [System.Diagnostics.EventLogEntryType]::Error }
                }
                $log.WriteEntry($Message, $entryTypeEnum, $EventID)
            }
        } catch { Write-Warning "Event log write failed: $_" }
    }
}
