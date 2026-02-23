<#
.SYNOPSIS
    Exports file queue metrics for Prometheus via Windows Exporter textfile collector.
.DESCRIPTION
    Writes a .prom file with metrics about a file processing queue — incoming count,
    oldest file age, error count, backup count, and whether the processing script is running.

    Designed to run as a scheduled task every 1-2 minutes alongside any file-based
    automation pipeline (user provisioning, data imports, etc.).

    Optionally sends a push heartbeat to Uptime Kuma.

    All paths and metric names are configurable via parameters or a JSON config file.
.PARAMETER ConfigFile
    Path to JSON configuration file. Uses Monitoring and Paths sections.
.PARAMETER IncomingDirectory
    Path to the incoming file directory to monitor.
.PARAMETER BackupDirectory
    Path to the backup directory (successfully processed files).
.PARAMETER ErrorDirectory
    Path to the error directory (failed files).
.PARAMETER OutputPath
    Path to write the .prom metrics file.
.PARAMETER MetricPrefix
    Prefix for all Prometheus metric names (default: queue).
.PARAMETER FileFilter
    File filter pattern (default: *.csv).
.PARAMETER ProcessCommandLineMatch
    Wildcard pattern to detect the running processing script (default: *UserProvisioningPipeline*).
.PARAMETER UptimeKumaPushUrl
    Push monitor URL for Uptime Kuma heartbeat. Falls back to $env:UPTIMEKUMA_PUSH_URL.
.EXAMPLE
    .\Export-QueueMetrics.ps1 -ConfigFile ".\config.json"
    Uses all settings from config file.
.EXAMPLE
    .\Export-QueueMetrics.ps1 -IncomingDirectory "C:\incoming" -OutputPath "C:\metrics\queue.prom" -MetricPrefix "enrollment"
    Custom paths and metric prefix.
.NOTES
    Requirements: Windows Exporter with textfile collector enabled.
    Uses atomic file writes (temp file + Move-Item) to prevent partial reads.

    Community: TN Higher Ed Tech Collective
    License: MIT
#>

[CmdletBinding()]
param(
    [string]$ConfigFile,
    [string]$IncomingDirectory,
    [string]$BackupDirectory,
    [string]$ErrorDirectory,
    [string]$OutputPath,
    [string]$MetricPrefix,
    [string]$FileFilter = "*.csv",
    [string]$ProcessCommandLineMatch,
    [string]$UptimeKumaPushUrl
)

# Load config if provided
$Config = @{}
if ($ConfigFile -and (Test-Path $ConfigFile)) {
    $Config = Get-Content $ConfigFile | ConvertFrom-Json
}

# Resolve settings: parameter > config > default
$inDir = if ($IncomingDirectory) { $IncomingDirectory }
         elseif ($Config.Paths -and $Config.Paths.IncomingDirectory) { $Config.Paths.IncomingDirectory }
         else { "." }

$backupDir = if ($BackupDirectory) { $BackupDirectory }
             elseif ($Config.Paths -and $Config.Paths.BackupDirectory) { $Config.Paths.BackupDirectory }
             else { Join-Path $inDir "backup" }

$errorDir = if ($ErrorDirectory) { $ErrorDirectory }
            elseif ($Config.Paths -and $Config.Paths.ErrorDirectory) { $Config.Paths.ErrorDirectory }
            else { Join-Path $inDir "errors" }

$outPath = if ($OutputPath) { $OutputPath }
           elseif ($Config.Paths -and $Config.Paths.MetricsOutputPath) { $Config.Paths.MetricsOutputPath }
           else { "C:\Program Files\windows_exporter\textfile_inputs\queue_metrics.prom" }

$prefix = if ($MetricPrefix) { $MetricPrefix }
          elseif ($Config.Monitoring -and $Config.Monitoring.MetricPrefix) { $Config.Monitoring.MetricPrefix }
          else { "queue" }

$cmdMatch = if ($ProcessCommandLineMatch) { $ProcessCommandLineMatch }
            elseif ($Config.Monitoring -and $Config.Monitoring.ProcessCommandLineMatch) { $Config.Monitoring.ProcessCommandLineMatch }
            else { "*UserProvisioningPipeline*" }

# Build metrics
$metrics = [System.Text.StringBuilder]::new()

# --- Incoming file count ---
$incomingFiles = Get-ChildItem "$inDir\$FileFilter" -File -ErrorAction SilentlyContinue
$incomingCount = if ($incomingFiles) { $incomingFiles.Count } else { 0 }

$null = $metrics.AppendLine("# HELP ${prefix}_incoming_file_count Number of files waiting to be processed.")
$null = $metrics.AppendLine("# TYPE ${prefix}_incoming_file_count gauge")
$null = $metrics.AppendLine("${prefix}_incoming_file_count $incomingCount")

# --- Oldest incoming file age in seconds ---
if ($incomingFiles) {
    $oldestFile = $incomingFiles | Sort-Object CreationTime | Select-Object -First 1
    $oldestAgeSeconds = [math]::Round(((Get-Date) - $oldestFile.CreationTime).TotalSeconds)
} else {
    $oldestAgeSeconds = 0
}

$null = $metrics.AppendLine("# HELP ${prefix}_oldest_file_age_seconds Age of the oldest file in the incoming directory.")
$null = $metrics.AppendLine("# TYPE ${prefix}_oldest_file_age_seconds gauge")
$null = $metrics.AppendLine("${prefix}_oldest_file_age_seconds $oldestAgeSeconds")

# --- Error directory file count ---
$errorCount = (Get-ChildItem "$errorDir\$FileFilter" -File -ErrorAction SilentlyContinue).Count
if (-not $errorCount) { $errorCount = 0 }

$null = $metrics.AppendLine("# HELP ${prefix}_error_file_count Number of files in the error directory.")
$null = $metrics.AppendLine("# TYPE ${prefix}_error_file_count gauge")
$null = $metrics.AppendLine("${prefix}_error_file_count $errorCount")

# --- Backup files processed today ---
$todayBackups = (Get-ChildItem "$backupDir\$FileFilter" -File -ErrorAction SilentlyContinue |
    Where-Object { $_.CreationTime.Date -eq (Get-Date).Date }).Count
if (-not $todayBackups) { $todayBackups = 0 }

$null = $metrics.AppendLine("# HELP ${prefix}_files_processed_today Number of files successfully processed today.")
$null = $metrics.AppendLine("# TYPE ${prefix}_files_processed_today gauge")
$null = $metrics.AppendLine("${prefix}_files_processed_today $todayBackups")

# --- Processing script running check ---
# Get-Process doesn't expose CommandLine in PowerShell 5.1; use Win32_Process
$processName = if ($Config.Monitoring -and $Config.Monitoring.ProcessName) { $Config.Monitoring.ProcessName } else { "powershell.exe" }
$scriptRunning = Get-CimInstance Win32_Process -Filter "Name='$processName'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -like $cmdMatch }
$isRunning = if ($scriptRunning) { 1 } else { 0 }

$null = $metrics.AppendLine("# HELP ${prefix}_script_running Whether the processing script is running (1=yes, 0=no).")
$null = $metrics.AppendLine("# TYPE ${prefix}_script_running gauge")
$null = $metrics.AppendLine("${prefix}_script_running $isRunning")

# Write atomically: temp file then move (prevents partial reads by Prometheus)
$tempPath = "$outPath.tmp"
$metrics.ToString() | Out-File $tempPath -Encoding ascii -NoNewline
Move-Item $tempPath $outPath -Force

# --- Uptime Kuma push heartbeat ---
$pushUrl = if ($UptimeKumaPushUrl) { $UptimeKumaPushUrl } else { $env:UPTIMEKUMA_PUSH_URL }
if ($pushUrl) {
    $pushMsg = "queue=$incomingCount, oldest=${oldestAgeSeconds}s, errors=$errorCount, running=$isRunning"
    try {
        Invoke-RestMethod -Uri "${pushUrl}?status=up&msg=$([uri]::EscapeDataString($pushMsg))&ping=$oldestAgeSeconds" `
            -Method Get -TimeoutSec 10 -ErrorAction Stop | Out-Null
    } catch {
        Write-Warning "Failed to send Uptime Kuma heartbeat: $($_.Exception.Message)"
    }
}
