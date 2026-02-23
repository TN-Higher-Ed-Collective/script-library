<#
.SYNOPSIS
    Emergency rollback: restores primary SMTP from an alias domain back to the original domain.
.DESCRIPTION
    Finds users whose PRIMARY SMTP address (uppercase SMTP:) was accidentally set to
    the alias domain and restores the original domain as primary. The alias domain is
    preserved as a secondary alias (lowercase smtp:).

    This is a safety net script for email domain migration projects.
.PARAMETER ConfigFile
    Path to JSON configuration file.
.PARAMETER Server
    Override: AD server.
.PARAMETER AliasDomain
    The domain that was incorrectly set as primary (e.g., short.edu).
.PARAMETER PrimaryDomain
    The correct primary domain to restore (e.g., original.edu).
.PARAMETER WhatIf
    Shows what would be done without making changes.
.PARAMETER TestMode
    Processes only the first 5 users from each OU.
.PARAMETER LogPath
    Path for log files (default: current directory).
.EXAMPLE
    .\Rollback-ProxyAddresses.ps1 -ConfigFile ".\config.json" -WhatIf
.EXAMPLE
    .\Rollback-ProxyAddresses.ps1 -Server "dc.example.lan" -AliasDomain "short.edu" -PrimaryDomain "original.edu"
.NOTES
    EMERGENCY SCRIPT — run immediately when primary SMTP addresses are incorrectly converted.

    Community: TN Higher Ed Tech Collective
    License: MIT
#>

[CmdletBinding(SupportsShouldProcess)]
param (
    [string]$ConfigFile,
    [string]$Server,
    [string]$AliasDomain,
    [string]$PrimaryDomain,
    [switch]$TestMode,
    [string]$LogPath = "."
)

Import-Module ActiveDirectory

$Config = @{}
if ($ConfigFile -and (Test-Path $ConfigFile)) { $Config = Get-Content $ConfigFile | ConvertFrom-Json }

$cfgServer = if ($Server) { $Server } elseif ($Config.ActiveDirectory) { $Config.ActiveDirectory.DomainController } else { throw "Server required" }
$cfgAlias = if ($AliasDomain) { $AliasDomain } elseif ($Config.Institution) { $Config.Institution.AliasDomain } else { throw "AliasDomain required" }
$cfgPrimary = if ($PrimaryDomain) { $PrimaryDomain } elseif ($Config.Institution) { $Config.Institution.PrimaryDomain } else { throw "PrimaryDomain required" }
$cfgEmployeeOU = if ($Config.ActiveDirectory) { $Config.ActiveDirectory.EmployeeOU } else { "" }
$cfgStudentOU = if ($Config.ActiveDirectory) { $Config.ActiveDirectory.StudentOU } else { "" }

$LogFile = Join-Path $LogPath "Rollback-ProxyAddress-$(Get-Date -Format 'yyyyMMdd-HHmmss').log"

function Write-LogEntry {
    param([string]$Message, [int]$EventID, [ValidateSet('Information','Warning','Error')] [string]$EntryType = 'Information')
    $entry = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [$EntryType] $Message"
    Add-Content -Path $LogFile -Value $entry
    switch ($EntryType) {
        'Information' { Write-Host $entry -ForegroundColor Green }
        'Warning'     { Write-Host $entry -ForegroundColor Yellow }
        'Error'       { Write-Host $entry -ForegroundColor Red }
    }
}

function Get-FirstnameLastnameFormat {
    param([string]$SamAccountName)
    try {
        $user = Get-ADUser -Identity $SamAccountName -Properties GivenName, Surname -Server $cfgServer
        if ($user.GivenName -and $user.Surname) {
            $fn = $user.GivenName.Trim().ToLower() -replace '[^a-z0-9]', ''
            $ln = $user.Surname.Trim().ToLower() -replace '[^a-z0-9]', ''
            if ($fn -and $ln) { return "$fn.$ln" }
        }
        return $null
    } catch { return $null }
}

function Fix-UserProxyAddresses {
    param([string]$SamAccountName, [array]$ProxyAddresses, [string]$OUType)
    $newAddresses = @(); $fixed = $false

    foreach ($addr in $ProxyAddresses) {
        if ($addr -like "SMTP:*@$cfgAlias") {
            # This is the wrong primary — fix it
            $username = if ($OUType -eq "Employee") {
                $fn = Get-FirstnameLastnameFormat -SamAccountName $SamAccountName
                if ($fn) { $fn } else { $SamAccountName.ToLower() }
            } else { $SamAccountName.ToLower() }

            $newAddresses += "SMTP:$username@$cfgPrimary"   # correct primary
            $newAddresses += "smtp:$username@$cfgAlias"      # alias
            Write-LogEntry "Fixing $SamAccountName: SMTP:$username@$cfgPrimary (primary), smtp:$username@$cfgAlias (alias)" 1001 'Information'
            $fixed = $true
        } else {
            $newAddresses += $addr
        }
    }

    if ($fixed) {
        try {
            if ($PSCmdlet.ShouldProcess($SamAccountName, "Restore primary SMTP to @$cfgPrimary")) {
                Set-ADUser -Identity $SamAccountName -Replace @{ProxyAddresses = $newAddresses} -Server $cfgServer
                Write-LogEntry "Fixed: $SamAccountName" 1002 'Information'
                return $true
            }
            return $true  # WhatIf counts as success
        } catch {
            Write-LogEntry "Error fixing $SamAccountName : $_" 2001 'Error'
            return $false
        }
    }
    return $false
}

function Process-UsersInOU {
    param([string]$OU, [string]$OUType)
    if ([string]::IsNullOrEmpty($OU)) { return @{ Total = 0; Fixed = 0; Skipped = 0; Errors = 0 } }

    $users = Get-ADUser -Filter * -SearchBase $OU -Properties ProxyAddresses, GivenName, Surname -Server $cfgServer
    if ($TestMode) { $users = $users | Select-Object -First 5 }

    $total = $users.Count; $fixed = 0; $skip = 0; $err = 0

    foreach ($user in $users) {
        if (-not $user.ProxyAddresses) { $skip++; continue }
        $hasBadPrimary = $user.ProxyAddresses | Where-Object { $_ -like "SMTP:*@$cfgAlias" }
        if (-not $hasBadPrimary) { $skip++; continue }

        Write-LogEntry "$($user.SamAccountName) has wrong primary — fixing" 1020 'Warning'
        if (Fix-UserProxyAddresses -SamAccountName $user.SamAccountName -ProxyAddresses $user.ProxyAddresses -OUType $OUType) {
            $fixed++
        } else { $err++ }
    }

    return @{ Total = $total; Fixed = $fixed; Skipped = $skip; Errors = $err }
}

# Main
try {
    $start = Get-Date
    Write-LogEntry "EMERGENCY ROLLBACK: Restoring @$cfgPrimary as primary, @$cfgAlias as alias" 1000 'Warning'

    Write-Host "`n!!! ROLLBACK: Employee Accounts !!!" -ForegroundColor Red
    $empResults = Process-UsersInOU -OU $cfgEmployeeOU -OUType "Employee"

    Write-Host "`n!!! ROLLBACK: Student Accounts !!!" -ForegroundColor Red
    $stuResults = Process-UsersInOU -OU $cfgStudentOU -OUType "Student"

    $totalFixed = $empResults.Fixed + $stuResults.Fixed
    Write-Host "`n=== ROLLBACK SUMMARY ===" -ForegroundColor Magenta
    Write-Host "Fixed: $totalFixed | Errors: $($empResults.Errors + $stuResults.Errors)"
    Write-Host "Duration: $((Get-Date) - $start) | Log: $LogFile"

    if ($totalFixed -gt 0) {
        Write-Host "Primary SMTP restored to @$cfgPrimary" -ForegroundColor Green
    }
} catch {
    Write-LogEntry "Critical error: $_" 2100 'Error'
    throw
}
