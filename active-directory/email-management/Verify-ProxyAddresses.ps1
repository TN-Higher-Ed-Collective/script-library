<#
.SYNOPSIS
    Verifies that a target email domain alias was added to users across AD OUs.
.DESCRIPTION
    Read-only verification script that checks all users in configured OUs for the
    presence of a specified domain in their proxyAddresses. Generates a completion
    report with per-OU breakdowns and optional CSV export.

    Safe to run multiple times — makes no changes.
.PARAMETER ConfigFile
    Path to JSON configuration file.
.PARAMETER Server
    Override: AD server.
.PARAMETER TargetDomain
    The email domain to verify (e.g., newdomain.edu).
.PARAMETER DetailedReport
    Show per-user status in console output.
.PARAMETER ExportCSV
    Export results to CSV.
.PARAMETER CSVPath
    Directory for CSV export (default: current directory).
.EXAMPLE
    .\Verify-ProxyAddresses.ps1 -ConfigFile ".\config.json"
.EXAMPLE
    .\Verify-ProxyAddresses.ps1 -Server "dc.example.lan" -TargetDomain "short.edu" -ExportCSV
.NOTES
    This script is read-only and safe to run at any time.

    Community: TN Higher Ed Tech Collective
    License: MIT
#>

[CmdletBinding()]
param (
    [string]$ConfigFile,
    [string]$Server,
    [string]$TargetDomain,
    [switch]$DetailedReport,
    [switch]$ExportCSV,
    [string]$CSVPath = "."
)

Import-Module ActiveDirectory

$Config = @{}
if ($ConfigFile -and (Test-Path $ConfigFile)) { $Config = Get-Content $ConfigFile | ConvertFrom-Json }

$cfgServer = if ($Server) { $Server } elseif ($Config.ActiveDirectory) { $Config.ActiveDirectory.DomainController } else { throw "Server required" }
$cfgDomain = if ($TargetDomain) { $TargetDomain } elseif ($Config.Institution) { $Config.Institution.AliasDomain } else { throw "TargetDomain required" }
$cfgEmployeeOU = if ($Config.ActiveDirectory) { $Config.ActiveDirectory.EmployeeOU } else { "" }
$cfgStudentOU = if ($Config.ActiveDirectory) { $Config.ActiveDirectory.StudentOU } else { "" }

function Verify-UsersInOU {
    param([string]$OU, [string]$OUType)
    if ([string]::IsNullOrEmpty($OU)) { return @{ Results = @(); Summary = @{ Total=0; Has=0; Missing=0; NoProxy=0; NoPrimary=0 } } }

    $users = Get-ADUser -Filter * -SearchBase $OU -Properties ProxyAddresses -Server $cfgServer
    $results = @(); $has = 0; $missing = 0; $noProxy = 0; $noPrimary = 0

    foreach ($user in $users) {
        $result = [PSCustomObject]@{
            OU = $OUType; SamAccountName = $user.SamAccountName; DisplayName = $user.Name
            HasTargetAddress = $false; TargetAddress = $null; Status = "Unknown"
        }

        if (-not $user.ProxyAddresses -or $user.ProxyAddresses.Count -eq 0) {
            $result.Status = "No ProxyAddresses"; $noProxy++
        } else {
            $primarySMTP = $user.ProxyAddresses | Where-Object { $_ -like "SMTP:*" } | Select-Object -First 1
            if (-not $primarySMTP) { $result.Status = "No Primary SMTP"; $noPrimary++ }
            else {
                $match = $user.ProxyAddresses | Where-Object { $_ -like "*@$cfgDomain" }
                if ($match) {
                    $result.HasTargetAddress = $true; $result.TargetAddress = $match; $result.Status = "Has Address"; $has++
                    if ($DetailedReport) { Write-Host "  $($user.SamAccountName): OK ($match)" -ForegroundColor Green }
                } else {
                    $result.Status = "Missing Address"; $missing++
                    if ($DetailedReport) { Write-Host "  $($user.SamAccountName): MISSING" -ForegroundColor Red }
                }
            }
        }
        $results += $result
    }

    Write-Host "`n$OUType Summary:" -ForegroundColor Yellow
    Write-Host "  Total: $($users.Count) | Has: $has | Missing: $missing | No Proxy: $noProxy | No Primary: $noPrimary"

    return @{ Results = $results; Summary = @{ Total = $users.Count; Has = $has; Missing = $missing; NoProxy = $noProxy; NoPrimary = $noPrimary } }
}

# Main
$start = Get-Date
Write-Host "=== Proxy Address Verification ===" -ForegroundColor Magenta
Write-Host "Server: $cfgServer | Target: @$cfgDomain"

$empData = Verify-UsersInOU -OU $cfgEmployeeOU -OUType "Employee"
$stuData = Verify-UsersInOU -OU $cfgStudentOU -OUType "Student"

$totalHas = $empData.Summary.Has + $stuData.Summary.Has
$totalMissing = $empData.Summary.Missing + $stuData.Summary.Missing
$totalEligible = ($empData.Summary.Total + $stuData.Summary.Total) - ($empData.Summary.NoProxy + $stuData.Summary.NoProxy) - ($empData.Summary.NoPrimary + $stuData.Summary.NoPrimary)

Write-Host "`n=== OVERALL ===" -ForegroundColor Magenta
if ($totalEligible -gt 0) {
    $rate = [math]::Round(($totalHas / $totalEligible) * 100, 2)
    Write-Host "Completion: $rate% ($totalHas / $totalEligible eligible)"
}
Write-Host "Missing: $totalMissing | Duration: $((Get-Date) - $start)"

if ($ExportCSV) {
    $csvFile = Join-Path $CSVPath "ProxyAddress-Verification-$(Get-Date -Format 'yyyyMMdd-HHmmss').csv"
    ($empData.Results + $stuData.Results) | Export-Csv -Path $csvFile -NoTypeInformation
    Write-Host "Exported: $csvFile" -ForegroundColor Green
}
