<#
.SYNOPSIS
    Adds a new email domain alias (proxyAddress) to users in specified AD OUs.
.DESCRIPTION
    Iterates through configured Organizational Units and adds a new SMTP alias address
    for each user. Useful for email domain migrations where a new domain is being added
    alongside an existing primary domain.

    - Employee accounts: firstname.lastname@newdomain format
    - Student accounts: samaccountname@newdomain format
    - New addresses are added as aliases only (lowercase smtp:) — existing primary SMTP is preserved

    Supports WhatIf mode, TestMode (first 5 users only), and Windows Event Log + file logging.

    All institution-specific values (domains, OUs, server) come from a JSON config file.
.PARAMETER ConfigFile
    Path to JSON configuration file.
.PARAMETER Server
    Override: AD server to connect to.
.PARAMETER NewDomain
    Override: the new email domain to add (e.g., newdomain.edu).
.PARAMETER WhatIf
    Shows what would be done without making changes.
.PARAMETER TestMode
    Processes only the first 5 users from each OU.
.PARAMETER LogPath
    Path for log files (default: current directory).
.EXAMPLE
    .\Add-ProxyAddress.ps1 -ConfigFile ".\config.json" -WhatIf
.EXAMPLE
    .\Add-ProxyAddress.ps1 -Server "dc.example.lan" -NewDomain "short.edu" -TestMode
.NOTES
    Requirements: Active Directory PowerShell module with appropriate permissions.
    Cross-platform: Windows Event Log auto-disabled on non-Windows platforms.

    Community: TN Higher Ed Tech Collective
    License: MIT
#>

[CmdletBinding(SupportsShouldProcess)]
param (
    [string]$ConfigFile,
    [string]$Server,
    [string]$NewDomain,
    [switch]$TestMode,
    [string]$LogPath = "."
)

Import-Module ActiveDirectory

# Load config
$Config = @{}
if ($ConfigFile -and (Test-Path $ConfigFile)) {
    $Config = Get-Content $ConfigFile | ConvertFrom-Json
}

# Resolve settings
$cfgServer = if ($Server) { $Server }
             elseif ($Config.ActiveDirectory -and $Config.ActiveDirectory.DomainController) { $Config.ActiveDirectory.DomainController }
             else { throw "Server is required. Pass -Server or set ActiveDirectory.DomainController in config." }

$cfgNewDomain = if ($NewDomain) { $NewDomain }
                elseif ($Config.Institution -and $Config.Institution.AliasDomain) { $Config.Institution.AliasDomain }
                else { throw "NewDomain is required. Pass -NewDomain or set Institution.AliasDomain in config." }

$cfgEmployeeOU = if ($Config.ActiveDirectory -and $Config.ActiveDirectory.EmployeeOU) { $Config.ActiveDirectory.EmployeeOU } else { "" }
$cfgStudentOU = if ($Config.ActiveDirectory -and $Config.ActiveDirectory.StudentOU) { $Config.ActiveDirectory.StudentOU } else { "" }
$cfgEventSource = if ($Config.EventLog -and $Config.EventLog.Source) { $Config.EventLog.Source + "ProxyAddress" } else { "ProxyAddressScript" }
$cfgLogName = if ($Config.EventLog -and $Config.EventLog.LogName) { $Config.EventLog.LogName } else { "Application" }

# Event log setup (Windows only)
$IsWindowsPlatform = $PSVersionTable.PSVersion.Major -le 5 -or $IsWindows
$EventLogAvailable = $false
if ($IsWindowsPlatform) {
    try {
        if (-not [System.Diagnostics.EventLog]::SourceExists($cfgEventSource)) {
            New-EventLog -LogName $cfgLogName -Source $cfgEventSource -ErrorAction Stop
        }
        $EventLogAvailable = $true
    } catch { Write-Warning "Could not set up event log: $_" }
}

$LogFile = Join-Path $LogPath "Add-ProxyAddress-$(Get-Date -Format 'yyyyMMdd-HHmmss').log"

function Write-LogEntry {
    param([string]$Message, [int]$EventID, [ValidateSet('Information','Warning','Error')] [string]$EntryType = 'Information')
    $entry = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [$EntryType] $Message"
    Add-Content -Path $LogFile -Value $entry
    switch ($EntryType) {
        'Information' { Write-Host $entry -ForegroundColor Green }
        'Warning'     { Write-Host $entry -ForegroundColor Yellow }
        'Error'       { Write-Host $entry -ForegroundColor Red }
    }
    if ($EventLogAvailable) {
        try { Write-EventLog -LogName $cfgLogName -Source $cfgEventSource -EventID $EventID -EntryType $EntryType -Message $Message } catch {}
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

function Test-ProxyAddressExists {
    param([array]$ProxyAddresses, [string]$Domain)
    foreach ($addr in $ProxyAddresses) {
        if ($addr -like "*@$Domain") { return $true }
    }
    return $false
}

function Process-UsersInOU {
    param([string]$OrganizationalUnit, [string]$OUType)
    if ([string]::IsNullOrEmpty($OrganizationalUnit)) {
        Write-LogEntry "No $OUType OU configured — skipping" 1011 'Warning'
        return @{ Total = 0; Successful = 0; Skipped = 0; Errors = 0 }
    }

    Write-LogEntry "Processing $OUType OU: $OrganizationalUnit" 1010 'Information'
    $users = Get-ADUser -Filter * -SearchBase $OrganizationalUnit -Properties ProxyAddresses, GivenName, Surname -Server $cfgServer
    if ($TestMode) { $users = $users | Select-Object -First 5 }

    $total = $users.Count; $ok = 0; $skip = 0; $err = 0

    foreach ($user in $users) {
        if (-not $user.ProxyAddresses -or $user.ProxyAddresses.Count -eq 0) { $skip++; continue }
        if (Test-ProxyAddressExists -ProxyAddresses $user.ProxyAddresses -Domain $cfgNewDomain) { $skip++; continue }

        $username = if ($OUType -eq "Employee") { Get-FirstnameLastnameFormat -SamAccountName $user.SamAccountName }
                    else { $user.SamAccountName.ToLower() }

        if (-not $username) { $err++; continue }

        $newProxy = "smtp:$username@$cfgNewDomain"
        try {
            if ($PSCmdlet.ShouldProcess($user.SamAccountName, "Add $newProxy")) {
                Set-ADUser -Identity $user.SamAccountName -Add @{ProxyAddresses = $newProxy} -Server $cfgServer
                Write-LogEntry "Added $newProxy to $($user.SamAccountName)" 1001 'Information'
            }
            $ok++
        } catch { $err++; Write-LogEntry "Error for $($user.SamAccountName): $_" 2001 'Error' }
    }

    Write-LogEntry "$OUType complete: $total total, $ok success, $skip skipped, $err errors" 1030 'Information'
    return @{ Total = $total; Successful = $ok; Skipped = $skip; Errors = $err }
}

# Main
try {
    $start = Get-Date
    Write-LogEntry "Starting Add-ProxyAddress for domain @$cfgNewDomain" 1000 'Information'

    $empResults = Process-UsersInOU -OrganizationalUnit $cfgEmployeeOU -OUType "Employee"
    $stuResults = Process-UsersInOU -OrganizationalUnit $cfgStudentOU -OUType "Student"

    $duration = (Get-Date) - $start
    Write-Host "`n=== SUMMARY ===" -ForegroundColor Magenta
    Write-Host "Employees: $($empResults.Successful) updated, $($empResults.Skipped) skipped, $($empResults.Errors) errors"
    Write-Host "Students:  $($stuResults.Successful) updated, $($stuResults.Skipped) skipped, $($stuResults.Errors) errors"
    Write-Host "Duration: $($duration.ToString('mm\:ss')) | Log: $LogFile"
} catch {
    Write-LogEntry "Critical error: $_" 2100 'Error'
    throw
}
