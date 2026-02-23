<#
.SYNOPSIS
    Batch backfills MFA phone authentication methods for users via Microsoft Graph.
.DESCRIPTION
    Processes a CSV file containing user information and configures phone-based MFA
    for users who don't already have it set up. Useful when onboarding users who
    were created before automatic MFA provisioning was in place.

    Features:
    - Batch processing with configurable batch sizes
    - Phone number format normalization (converts to +1 international format)
    - Skips users who already have phone MFA configured
    - Retry logic with configurable backoff
    - WhatIf mode for dry runs
    - JSON report output with per-user status
    - Service principal authentication (parameter or environment variable)

    All institution-specific values are loaded from a JSON configuration file.
.PARAMETER InputCsv
    Path to the CSV file. Required columns: UserPrincipalName, MobilePhone.
    Optional columns: FirstName, LastName, StudentID.
.PARAMETER ConfigFile
    Path to JSON configuration file.
.PARAMETER BatchSize
    Number of users to process per batch (1-500, default: 50).
.PARAMETER MaxRetries
    Maximum retry attempts for failed operations (default: 3).
.PARAMETER RetryInterval
    Seconds between retry attempts (default: 30).
.PARAMETER WhatIf
    Preview mode — shows what would be done without making changes.
.PARAMETER TenantId
    Azure AD Tenant ID (overrides config/env var).
.PARAMETER ClientId
    Client ID for service principal auth.
.PARAMETER ClientSecret
    Client secret for service principal auth.
.PARAMETER SkipUsersWithExistingMFA
    Skip users who already have phone auth methods (default: true).
.PARAMETER LogDirectory
    Directory for log files (default: .\logs).
.EXAMPLE
    .\Invoke-MFABackfill.ps1 -InputCsv ".\students.csv" -WhatIf
    Preview what changes would be made.
.EXAMPLE
    .\Invoke-MFABackfill.ps1 -InputCsv ".\students.csv" -ConfigFile ".\config.json" -BatchSize 25
    Process in batches of 25 using config file for auth settings.
.NOTES
    Requirements:
    - Microsoft.Graph PowerShell SDK (Authentication, Identity.SignIns, Users)
    - Service principal with User.Read.All and UserAuthenticationMethod.ReadWrite.All

    Community: TN Higher Ed Tech Collective
    License: MIT
#>

[CmdletBinding()]
param (
    [Parameter(Mandatory)]
    [ValidateScript({Test-Path $_ -PathType Leaf})]
    [string]$InputCsv,

    [string]$ConfigFile,

    [ValidateRange(1, 500)]
    [int]$BatchSize = 50,

    [ValidateRange(1, 10)]
    [int]$MaxRetries = 3,

    [ValidateRange(5, 300)]
    [int]$RetryInterval = 30,

    [switch]$WhatIf,

    [string]$TenantId,
    [string]$ClientId,
    [string]$ClientSecret,

    [bool]$SkipUsersWithExistingMFA = $true,

    [string]$LogDirectory = ".\logs"
)

$ErrorActionPreference = 'Stop'

Import-Module Microsoft.Graph.Authentication -ErrorAction Stop
Import-Module Microsoft.Graph.Identity.SignIns -ErrorAction Stop
Import-Module Microsoft.Graph.Users -ErrorAction Stop

#region Config & Logging
$Config = @{}
if ($ConfigFile -and (Test-Path $ConfigFile)) {
    $Config = Get-Content $ConfigFile | ConvertFrom-Json
}

$timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
if (-not (Test-Path $LogDirectory)) { New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null }
$logFile = Join-Path $LogDirectory "MFA_Backfill_$timestamp.log"
$reportFile = Join-Path $LogDirectory "MFA_Backfill_Report_$timestamp.json"

function Write-Log {
    param ([Parameter(Mandatory)] [string]$Message, [ValidateSet('INFO','WARNING','ERROR','SUCCESS')] [string]$Level = 'INFO')
    $entry = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [$Level] $Message"
    Add-Content -Path $logFile -Value $entry
    switch ($Level) {
        'ERROR'   { Write-Host $entry -ForegroundColor Red }
        'WARNING' { Write-Host $entry -ForegroundColor Yellow }
        'SUCCESS' { Write-Host $entry -ForegroundColor Green }
        default   { Write-Host $entry -ForegroundColor Cyan }
    }
}
#endregion

#region Auth
function Connect-ToGraph {
    # Resolve credentials: parameter > env var > config env var name
    $tenantIdEnvVar = if ($Config.AzureAD -and $Config.AzureAD.TenantIdEnvVar) { $Config.AzureAD.TenantIdEnvVar } else { "AZURE_TENANT_ID" }
    $clientIdEnvVar = if ($Config.AzureAD -and $Config.AzureAD.ClientIdEnvVar) { $Config.AzureAD.ClientIdEnvVar } else { "AZURE_CLIENT_ID" }
    $clientSecretEnvVar = if ($Config.AzureAD -and $Config.AzureAD.ClientSecretEnvVar) { $Config.AzureAD.ClientSecretEnvVar } else { "AZURE_CLIENT_SECRET" }

    $tid = if ($TenantId) { $TenantId } else { [Environment]::GetEnvironmentVariable($tenantIdEnvVar) }
    $cid = if ($ClientId) { $ClientId } else { [Environment]::GetEnvironmentVariable($clientIdEnvVar) }
    $cs  = if ($ClientSecret) { $ClientSecret } else { [Environment]::GetEnvironmentVariable($clientSecretEnvVar) }

    if ([string]::IsNullOrEmpty($tid) -or [string]::IsNullOrEmpty($cid) -or [string]::IsNullOrEmpty($cs)) {
        throw "Service principal credentials not configured. Set TenantId/ClientId/ClientSecret or environment variables."
    }

    Write-Log "Connecting to Microsoft Graph..."
    $SecureSecret = ConvertTo-SecureString -String $cs -AsPlainText -Force
    $Credential = New-Object System.Management.Automation.PSCredential ($cid, $SecureSecret)
    Connect-MgGraph -TenantId $tid -ClientSecretCredential $Credential

    if (-not (Get-MgContext)) { throw "Failed to get Graph context after connection" }
    Write-Log "Connected to Microsoft Graph" -Level SUCCESS
    return $true
}
#endregion

#region Core Functions
function Format-PhoneNumber {
    param ([Parameter(Mandatory)] [string]$PhoneNumber)
    $clean = $PhoneNumber -replace '[^\d]', ''
    if (-not $PhoneNumber.StartsWith("+")) {
        return if ($clean.Length -eq 10) { "+1$clean" } else { "+$clean" }
    }
    return $PhoneNumber
}

function Test-UserHasPhoneMethod {
    param ([Parameter(Mandatory)] [string]$UserPrincipalName)
    try {
        $phones = Get-MgUserAuthenticationPhoneMethod -UserId $UserPrincipalName -ErrorAction SilentlyContinue
        $mobile = $phones | Where-Object { $_.PhoneType -eq "mobile" }
        return [bool]$mobile
    } catch { return $false }
}

function Set-UserPhoneAuthenticationMethod {
    param (
        [Parameter(Mandatory)] [string]$UserPrincipalName,
        [Parameter(Mandatory)] [string]$PhoneNumber,
        [int]$MaxRetries = 3,
        [int]$RetryInterval = 30
    )
    $formatted = Format-PhoneNumber -PhoneNumber $PhoneNumber
    $params = @{ phoneNumber = $formatted; phoneType = "mobile" }
    $retryCount = 0; $success = $false

    while (-not $success -and $retryCount -lt $MaxRetries) {
        $retryCount++
        try {
            $null = Get-MgUser -UserId $UserPrincipalName -ErrorAction Stop
            $existing = Get-MgUserAuthenticationPhoneMethod -UserId $UserPrincipalName -ErrorAction Stop
            $mobile = $existing | Where-Object { $_.PhoneType -eq "mobile" }

            if ($mobile) {
                if ($mobile.PhoneNumber -ne $formatted) {
                    Update-MgUserAuthenticationPhoneMethod -UserId $UserPrincipalName -PhoneAuthenticationMethodId $mobile.Id @params
                    Write-Log "Updated phone for: $UserPrincipalName" -Level SUCCESS
                }
            } else {
                New-MgUserAuthenticationPhoneMethod -UserId $UserPrincipalName @params
                Write-Log "Added phone for: $UserPrincipalName" -Level SUCCESS
            }
            $success = $true
            return @{ Success = $true; Message = "Configured" }
        }
        catch {
            if ($retryCount -lt $MaxRetries) {
                Write-Log "Attempt $retryCount failed for $UserPrincipalName. Retrying in ${RetryInterval}s..." -Level WARNING
                Start-Sleep -Seconds $RetryInterval
            } else {
                Write-Log "Failed for $UserPrincipalName after $MaxRetries attempts: $($_.Exception.Message)" -Level ERROR
                return @{ Success = $false; Message = $_.Exception.Message }
            }
        }
    }
    return @{ Success = $false; Message = "Max retries exceeded" }
}

function Test-CsvStructure {
    param ([Parameter(Mandatory)] [string]$CsvPath)
    $sample = Import-Csv $CsvPath -ErrorAction Stop | Select-Object -First 1
    $headers = $sample.PSObject.Properties.Name
    $required = @("UserPrincipalName", "MobilePhone")
    $missing = $required | Where-Object { $headers -notcontains $_ }
    if ($missing.Count -gt 0) { throw "Missing required CSV columns: $($missing -join ', ')" }
    Write-Log "CSV validation passed (headers: $($headers -join ', '))" -Level SUCCESS
}
#endregion

#region Main
try {
    $script:startTime = Get-Date
    Write-Log "MFA Backfill starting" -Level SUCCESS
    Write-Log "Input: $InputCsv | WhatIf: $($WhatIf.IsPresent) | BatchSize: $BatchSize"

    Test-CsvStructure -CsvPath $InputCsv
    Connect-ToGraph | Out-Null

    $users = Import-Csv $InputCsv
    Write-Log "Imported $($users.Count) records" -Level SUCCESS

    $totalUsers = $users.Count
    $batchCount = [Math]::Ceiling($totalUsers / $BatchSize)
    $processed = 0; $success = 0; $skipped = 0; $failed = 0
    $results = @{ Processed = @(); Skipped = @(); Failed = @() }

    for ($i = 0; $i -lt $batchCount; $i++) {
        $batch = $users[($i * $BatchSize)..([Math]::Min(($i + 1) * $BatchSize - 1, $totalUsers - 1))]
        Write-Log "Batch $($i + 1) of $batchCount"

        foreach ($user in $batch) {
            $processed++
            $upn = $user.UserPrincipalName
            $phone = $user.MobilePhone

            if ([string]::IsNullOrWhiteSpace($phone)) {
                $results.Skipped += @{ UserPrincipalName = $upn; Reason = "No phone number" }
                $skipped++; continue
            }

            if ($SkipUsersWithExistingMFA -and (Test-UserHasPhoneMethod -UserPrincipalName $upn)) {
                $results.Skipped += @{ UserPrincipalName = $upn; Reason = "Already has MFA" }
                $skipped++; continue
            }

            if ($WhatIf) {
                Write-Log "WHATIF: Would configure $upn with $phone"
                $results.Processed += @{ UserPrincipalName = $upn; Status = "WhatIf" }
                $success++; continue
            }

            $result = Set-UserPhoneAuthenticationMethod -UserPrincipalName $upn -PhoneNumber $phone -MaxRetries $MaxRetries -RetryInterval $RetryInterval
            if ($result.Success) {
                $results.Processed += @{ UserPrincipalName = $upn; Status = "Success" }
                $success++
            } else {
                $results.Failed += @{ UserPrincipalName = $upn; Message = $result.Message }
                $failed++
            }
        }

        if ($i -lt ($batchCount - 1)) { Start-Sleep -Seconds 2 }
    }

    # Report
    $endTime = Get-Date
    $results.Summary = @{
        Total = $totalUsers; Success = $success; Skipped = $skipped; Failed = $failed
        Duration = ($endTime - $script:startTime).TotalMinutes.ToString('F2') + " min"
        WhatIf = $WhatIf.IsPresent
    }
    $results | ConvertTo-Json -Depth 10 | Out-File $reportFile -Encoding UTF8

    Write-Host "`n=== MFA BACKFILL SUMMARY ===" -ForegroundColor Cyan
    Write-Host "Total: $totalUsers | Success: $success | Skipped: $skipped | Failed: $failed"
    Write-Host "Report: $reportFile"

    if ($failed -gt 0) {
        Write-Host "`nFailed users:" -ForegroundColor Red
        $results.Failed | ForEach-Object { Write-Host "  $($_.UserPrincipalName): $($_.Message)" -ForegroundColor Red }
    }
}
catch {
    Write-Log "Script failed: $($_.Exception.Message)" -Level ERROR
    throw
}
finally {
    try { Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null } catch {}
    Write-Log "Script finished. Runtime: $((Get-Date) - $script:startTime)"
}
#endregion
