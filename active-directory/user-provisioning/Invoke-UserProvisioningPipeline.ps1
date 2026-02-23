<#
.SYNOPSIS
    CSV-driven user provisioning pipeline for Active Directory and Azure AD.
.DESCRIPTION
    Monitors a directory for incoming CSV files containing user information, then:
    1. Creates or updates Active Directory accounts
    2. Triggers Azure AD Connect delta sync (batched — one sync for all files)
    3. Verifies user sync to Azure AD
    4. Configures MFA phone authentication methods via Microsoft Graph

    Files are processed sequentially. After successful processing, files are backed up;
    on failure, they are moved to the error directory.

    This script is designed for higher education institutions that receive student
    enrollment data from ERP systems (e.g., Banner, Colleague, PeopleSoft) as CSV exports.

    All institution-specific values (domains, OUs, groups, paths) are loaded from a
    JSON configuration file. See config/sample-config.json for the template.
.PARAMETER ConfigFile
    Path to the JSON configuration file. Defaults to .\config.json.
.PARAMETER IncomingDirectory
    Override: directory where incoming CSV files are located.
.PARAMETER BackupDirectory
    Override: directory where processed files will be backed up.
.PARAMETER ErrorDirectory
    Override: directory where failed files will be moved.
.PARAMETER DomainController
    Override: the AD domain controller to use.
.PARAMETER AzureADConnectServer
    Override: the Azure AD Connect server.
.PARAMETER Domain
    Override: the domain for user principal names.
.PARAMETER StudentOU
    Override: the OU where student accounts will be created.
.PARAMETER TenantId
    Override: Azure AD tenant ID for service principal auth.
.PARAMETER ClientId
    Override: Azure AD client ID for service principal auth.
.PARAMETER ClientSecret
    Override: Azure AD client secret for service principal auth.
.PARAMETER RequiredGroups
    Override: list of AD groups that users should be added to.
.PARAMETER SkipAzureADSync
    Skip Azure AD Connect sync (useful for testing AD changes only).
.PARAMETER SkipPasswordReset
    Do not reset passwords for existing accounts being reactivated.
.PARAMETER SkipUsernames
    Array of usernames to skip during processing.
.EXAMPLE
    .\Invoke-UserProvisioningPipeline.ps1 -ConfigFile ".\my-institution-config.json"
    Run with a custom configuration file.
.EXAMPLE
    .\Invoke-UserProvisioningPipeline.ps1 -ConfigFile ".\config.json" -SkipAzureADSync
    Run with AD changes only, no Azure AD sync or MFA setup.
.NOTES
    Requirements:
    - Windows PowerShell 5.1 or later
    - Active Directory module
    - Microsoft.Graph PowerShell module (Authentication, Identity.SignIns, Users)
    - Appropriate AD and Azure AD permissions
    - Service principal credentials (for unattended operation)

    Community: TN Higher Ed Tech Collective
    License: MIT
#>

[CmdletBinding()]
param (
    [Parameter()]
    [string]$ConfigFile = ".\config.json",

    [Parameter()]
    [string]$IncomingDirectory,

    [Parameter()]
    [string]$BackupDirectory,

    [Parameter()]
    [string]$ErrorDirectory,

    [Parameter()]
    [string]$DomainController,

    [Parameter()]
    [string]$AzureADConnectServer,

    [Parameter()]
    [string]$Domain,

    [Parameter()]
    [string]$StudentOU,

    [Parameter()]
    [string]$TenantId,

    [Parameter()]
    [string]$ClientId,

    [Parameter()]
    [string]$ClientSecret,

    [Parameter()]
    [string[]]$RequiredGroups,

    [Parameter()]
    [switch]$SkipAzureADSync,

    [Parameter()]
    [switch]$SkipPasswordReset,

    [Parameter()]
    [string[]]$SkipUsernames = @()
)

#region Configuration Loading
$ErrorActionPreference = 'Stop'

# Load configuration from file
$Config = @{}
if (Test-Path $ConfigFile) {
    $Config = Get-Content $ConfigFile | ConvertFrom-Json
    Write-Host "Configuration loaded from: $ConfigFile"
} else {
    Write-Warning "Configuration file not found: $ConfigFile — using parameter values only"
}

# Helper to resolve config values: parameter > config > default
function Get-ConfigValue {
    param([string]$ParamValue, [string]$ConfigPath, $Default)
    if (-not [string]::IsNullOrEmpty($ParamValue)) { return $ParamValue }
    $parts = $ConfigPath -split '\.'
    $val = $Config
    foreach ($p in $parts) {
        if ($val.PSObject.Properties.Name -contains $p) { $val = $val.$p } else { return $Default }
    }
    if ([string]::IsNullOrEmpty($val)) { return $Default }
    return $val
}

# Resolve all settings
$CFG_IncomingDirectory = Get-ConfigValue $IncomingDirectory "Paths.IncomingDirectory" (Get-Location).Path
$CFG_BackupDirectory = Get-ConfigValue $BackupDirectory "Paths.BackupDirectory" (Join-Path $CFG_IncomingDirectory "backup")
$CFG_ErrorDirectory = Get-ConfigValue $ErrorDirectory "Paths.ErrorDirectory" (Join-Path $CFG_IncomingDirectory "errors")
$CFG_DomainController = Get-ConfigValue $DomainController "ActiveDirectory.DomainController" ""
$CFG_AADCServer = Get-ConfigValue $AzureADConnectServer "AzureAD.ConnectServer" ""
$CFG_Domain = Get-ConfigValue $Domain "Institution.PrimaryDomain" ""
$CFG_StudentOU = Get-ConfigValue $StudentOU "ActiveDirectory.StudentOU" ""
$CFG_EventSource = Get-ConfigValue "" "EventLog.Source" "UserProvisioningScript"
$CFG_LogName = Get-ConfigValue "" "EventLog.LogName" "Application"
$CFG_OnMicrosoftDomain = Get-ConfigValue "" "Institution.OnMicrosoftDomain" ""

if (-not $RequiredGroups -and $Config.ActiveDirectory -and $Config.ActiveDirectory.RequiredGroups) {
    $CFG_RequiredGroups = @($Config.ActiveDirectory.RequiredGroups)
} elseif ($RequiredGroups) {
    $CFG_RequiredGroups = $RequiredGroups
} else {
    $CFG_RequiredGroups = @()
}

# Validate required settings
foreach ($required in @(
    @{ Name = "DomainController"; Value = $CFG_DomainController },
    @{ Name = "AzureADConnectServer"; Value = $CFG_AADCServer },
    @{ Name = "Domain"; Value = $CFG_Domain },
    @{ Name = "StudentOU"; Value = $CFG_StudentOU }
)) {
    if ([string]::IsNullOrEmpty($required.Value)) {
        throw "Required setting '$($required.Name)' is not configured. Set it in the config file or pass it as a parameter."
    }
}
#endregion

#region Service Principal Auth
# Resolve tenant/client from params > env vars > config
$tenantIdEnvVar = if ($Config.AzureAD) { $Config.AzureAD.TenantIdEnvVar } else { "AZURE_TENANT_ID" }
$clientIdEnvVar = if ($Config.AzureAD) { $Config.AzureAD.ClientIdEnvVar } else { "AZURE_CLIENT_ID" }
$clientSecretEnvVar = if ($Config.AzureAD) { $Config.AzureAD.ClientSecretEnvVar } else { "AZURE_CLIENT_SECRET" }

$TENANT_ID = if ($TenantId) { $TenantId } else { [System.Environment]::GetEnvironmentVariable($tenantIdEnvVar, 'Machine') }
if (-not $TENANT_ID) { $TENANT_ID = [System.Environment]::GetEnvironmentVariable($tenantIdEnvVar, 'User') }

$CLIENT_ID = if ($ClientId) { $ClientId } else { [System.Environment]::GetEnvironmentVariable($clientIdEnvVar, 'Machine') }
if (-not $CLIENT_ID) { $CLIENT_ID = [System.Environment]::GetEnvironmentVariable($clientIdEnvVar, 'User') }

$CLIENT_SECRET = if ($ClientSecret) { $ClientSecret } else { [System.Environment]::GetEnvironmentVariable($clientSecretEnvVar, 'Machine') }
if (-not $CLIENT_SECRET) { $CLIENT_SECRET = [System.Environment]::GetEnvironmentVariable($clientSecretEnvVar, 'User') }
#endregion

# Normalize SkipUsernames (handles comma-separated strings from -File invocation)
$SkipUsernames = $SkipUsernames | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' }

# Import required modules
Import-Module ActiveDirectory
Import-Module Microsoft.Graph.Authentication
Import-Module Microsoft.Graph.Identity.SignIns

# Script constants
$SERVER = $CFG_DomainController
$STUDENT_OU = $CFG_StudentOU
$AADC_SERVER = $CFG_AADCServer

# WinRM session options — prevents indefinite hangs on Invoke-Command to AADC server
$script:WinRMSessionOpts = New-PSSessionOption -OperationTimeout 60000 -OpenTimeout 15000

# Script startup
$scriptStartTime = Get-Date
$scriptName = $MyInvocation.MyCommand.Name
$hostName = [System.Net.Dns]::GetHostName()
$scriptStartMessage = "SCRIPT STARTUP: $scriptName started at $scriptStartTime on $hostName"
Write-Host $scriptStartMessage

#region Event Logging
if (-not [System.Diagnostics.EventLog]::SourceExists($CFG_EventSource)) {
    New-EventLog -LogName $CFG_LogName -Source $CFG_EventSource
}

function Write-Log {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string]$Message,
        [Parameter(Mandatory)] [int]$EventID,
        [Parameter(Mandatory)] [ValidateSet('Information','Warning','Error')] [string]$EntryType
    )
    Write-Verbose "Logging: $Message"
    Write-EventLog -LogName $CFG_LogName -Source $CFG_EventSource -EventID $EventID -EntryType $EntryType -Message $Message
}

Write-EventLog -LogName $CFG_LogName -Source $CFG_EventSource -EventId 1000 -EntryType Information -Message $scriptStartMessage

if ($SkipUsernames.Count -gt 0) {
    $skipList = $SkipUsernames -join ', '
    Write-Host "SkipUsernames configured: $skipList"
    Write-Log "Script started with SkipUsernames: $skipList" 1018 "Information"
}

# Register shutdown event handler
$null = Register-EngineEvent -SourceIdentifier ([System.Management.Automation.PsEngineEvent]::Exiting) -Action {
    $exitTime = Get-Date
    $scriptRuntime = $exitTime - $using:scriptStartTime
    $exitMessage = "SCRIPT SHUTDOWN: $using:scriptName exiting at $exitTime. Total runtime: $($scriptRuntime.TotalMinutes) minutes"
    Write-Host $exitMessage
    Write-EventLog -LogName $using:CFG_LogName -Source $using:CFG_EventSource -EventId 2999 -EntryType Warning -Message $exitMessage
}
#endregion

#region Core Functions

function Wait-ForADSyncCompletion {
    [CmdletBinding()]
    param(
        [int]$PollingIntervalSeconds = 15,
        [int]$MaxWaitMinutes = 5
    )
    try {
        Write-Log "Waiting for Azure AD Connect sync to complete" 1051 "Information"
        $maxAttempts = [math]::Floor(($MaxWaitMinutes * 60) / $PollingIntervalSeconds)
        $attempt = 0
        $syncInProgress = $true
        while ($syncInProgress -and $attempt -lt $maxAttempts) {
            $attempt++
            $syncStatus = Invoke-Command -ComputerName $AADC_SERVER -SessionOption $script:WinRMSessionOpts -ScriptBlock {
                Import-Module ADSync
                Get-ADSyncScheduler | Select-Object SyncCycleInProgress
            }
            if ($syncStatus.SyncCycleInProgress) {
                Start-Sleep -Seconds $PollingIntervalSeconds
            } else {
                $syncInProgress = $false
                Write-Log "Azure AD Connect sync completed successfully" 1052 "Information"
                return $true
            }
        }
        if ($syncInProgress) {
            Write-Log "Azure AD Connect sync timed out after $MaxWaitMinutes minutes" 2033 "Error"
            return $false
        }
        return $true
    }
    catch {
        Write-Log "Error checking Azure AD Connect sync status: $($_.Exception.Message)" 2034 "Error"
        return $false
    }
}

function Test-ServicePrincipalCredentials {
    if ([string]::IsNullOrEmpty($TENANT_ID) -or [string]::IsNullOrEmpty($CLIENT_ID) -or [string]::IsNullOrEmpty($CLIENT_SECRET)) {
        Write-Warning "Service principal credentials are empty."
        Write-Log "Service principal credentials are empty" 2026 "Warning"
        return $false
    }
    return $true
}

function Connect-ToGraph {
    try {
        Write-Host "Connecting to Microsoft Graph using service principal..."
        if (-not (Test-ServicePrincipalCredentials)) {
            throw "Invalid service principal credentials."
        }
        $SecureSecret = ConvertTo-SecureString -String $CLIENT_SECRET -AsPlainText -Force
        $Credential = New-Object System.Management.Automation.PSCredential ($CLIENT_ID, $SecureSecret)
        Connect-MgGraph -TenantId $TENANT_ID -ClientSecretCredential $Credential
        $context = Get-MgContext
        if (-not $context) { throw "Failed to get Microsoft Graph context after connection" }
        Write-Host "Successfully connected to Microsoft Graph"
        Write-Log "Connected to Microsoft Graph using service principal" 1040 "Information"
        return $true
    }
    catch {
        Write-Host "Error connecting to Microsoft Graph: $($_.Exception.Message)" -ForegroundColor Red
        Write-Log "Failed to connect to Microsoft Graph: $($_.Exception.Message)" 2020 "Error"
        return $false
    }
}

function New-RandomPassword {
    param([int]$Length = 16)
    $chars = (65..90) + (97..122) + (48..57) + (33, 35, 36, 37, 38, 42)
    return -join ($chars | Get-Random -Count $Length | ForEach-Object { [char]$_ })
}

function Set-UserPhoneAuthenticationMethod {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string]$UserPrincipalName,
        [Parameter(Mandatory)] [string]$PhoneNumber,
        [int]$MaxRetries = 3,
        [int]$RetryInterval = 30
    )
    try {
        $cleanNumber = $PhoneNumber -replace '[^\d]', ''
        if (-not $PhoneNumber.StartsWith("+")) {
            $PhoneNumber = if ($cleanNumber.Length -eq 10) { "+1$cleanNumber" } else { "+$cleanNumber" }
        }
        $params = @{ phoneNumber = $PhoneNumber; phoneType = "mobile" }
        $retryCount = 0
        $success = $false
        while (-not $success -and $retryCount -lt $MaxRetries) {
            $retryCount++
            try {
                $existingPhones = Get-MgUserAuthenticationPhoneMethod -UserId $UserPrincipalName -ErrorAction Stop
                $existingMobile = $existingPhones | Where-Object { $_.PhoneType -eq "mobile" }
                if ($existingMobile) {
                    if ($existingMobile.PhoneNumber -ne $PhoneNumber) {
                        Update-MgUserAuthenticationPhoneMethod -UserId $UserPrincipalName -PhoneAuthenticationMethodId $existingMobile.Id @params
                        Write-Log "Updated phone method for: $UserPrincipalName" 1030 "Information"
                    }
                } else {
                    New-MgUserAuthenticationPhoneMethod -UserId $UserPrincipalName @params
                    Write-Log "Added phone method for: $UserPrincipalName" 1031 "Information"
                }
                $success = $true
            }
            catch {
                if ($retryCount -lt $MaxRetries) {
                    Write-Warning "Attempt $retryCount failed for $UserPrincipalName. Retrying in ${RetryInterval}s..."
                    Start-Sleep -Seconds $RetryInterval
                } else {
                    Write-Log "Failed phone auth for $UserPrincipalName after $MaxRetries attempts: $($_.Exception.Message)" 2021 "Error"
                    return $false
                }
            }
        }
        return $success
    }
    catch {
        Write-Log "Failed phone auth for $UserPrincipalName : $($_.Exception.Message)" 2021 "Error"
        return $false
    }
}

function Move-UserToStudentOU {
    [CmdletBinding()]
    param ([Parameter(Mandatory)] $User, [Parameter(Mandatory)] [string]$Server)
    try {
        $currentOU = ($User.DistinguishedName -split ',', 2)[1]
        if ($currentOU -ne $STUDENT_OU) {
            Move-ADObject -Identity $User.DistinguishedName -TargetPath $STUDENT_OU -Server $Server -Confirm:$false
            Write-Log "Moved $($User.SamAccountName) from $currentOU to $STUDENT_OU" 1012 "Information"
            return $true
        }
        return $false
    }
    catch {
        Write-Warning "Failed to move $($User.SamAccountName) to Student OU: $($_.Exception.Message)"
        return $false
    }
}

function Add-UserToRequiredGroups {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$Username,
        [Parameter(Mandatory)] [string]$Server,
        [Parameter(Mandatory)] [string[]]$Groups
    )
    $added = 0; $failed = 0
    foreach ($group in $Groups) {
        try {
            Add-ADGroupMember -Identity $group -Members $Username -Server $Server -ErrorAction Stop -Confirm:$false
            $added++
        } catch {
            if ($_.Exception.Message -like "*already a member*") { $added++ }
            else { $failed++; Write-Warning "Failed to add $Username to $group : $($_.Exception.Message)" }
        }
    }
    if ($failed -eq 0) { Write-Log "Added $Username to groups ($added groups)" 1013 "Information" }
    else { Write-Log "Partially added groups for $Username ($added added, $failed failed)" 1016 "Warning" }
}

function New-ADUserAccount {
    [CmdletBinding()]
    param ([Parameter(Mandatory)] $UserData)
    $username = $UserData.UserName
    $studentId = if ($UserData.PSObject.Properties.Name -contains 'StudentID') { $UserData.StudentID } elseif ($UserData.PSObject.Properties.Name -contains 'ANumber') { $UserData.ANumber } else { "" }
    try {
        $password = ConvertTo-SecureString (New-RandomPassword) -AsPlainText -Force
        $UPN = "${username}@${CFG_Domain}"
        $ProxyAddress = "SMTP:${UPN}"
        $FName = if ([string]::IsNullOrWhiteSpace($UserData.FirstName)) { "Student" } else { $UserData.FirstName }
        $LName = if ([string]::IsNullOrWhiteSpace($UserData.LastName)) { $username } else { $UserData.LastName }
        $FullName = "${FName} ${LName}"
        $proxyAddresses = @($ProxyAddress)
        if (-not [string]::IsNullOrEmpty($CFG_OnMicrosoftDomain)) {
            $proxyAddresses += "smtp:${username}@${CFG_OnMicrosoftDomain}"
        }

        New-ADUser -Name $username -SamAccountName $username -AccountPassword $password `
            -UserPrincipalName $UPN -Path $STUDENT_OU -Description "Student" `
            -ChangePasswordAtLogon $false -PasswordNeverExpires $true -Enabled $true `
            -DisplayName $FullName -Server $SERVER -MobilePhone $UserData.MobilePhone -Confirm:$false

        Set-ADUser $username -GivenName $FName -Surname $LName -DisplayName $FullName `
            -EmployeeID $studentId -EmailAddress $UPN -Server $SERVER -Confirm:$false

        Set-ADUser $username -Add @{ 'proxyAddresses' = $proxyAddresses } -Server $SERVER -Confirm:$false

        Add-UserToRequiredGroups -Username $username -Server $SERVER -Groups $CFG_RequiredGroups
        Write-Log "Created new user: $username" 1008 "Information"
        return $true
    } catch {
        Write-Warning "Error creating $username : $($_.Exception.Message)"
        Write-Log "Error creating $username : $($_.Exception.Message)" 2005 "Warning"
        return $false
    }
}

function Update-ExistingADUser {
    [CmdletBinding()]
    param ([Parameter(Mandatory)] $User, [Parameter(Mandatory)] [string]$Username, [Parameter(Mandatory)] $UserData)
    try {
        if (-not $User -or -not $User.whenCreated) { Write-Warning "Invalid user object for $Username"; return }
        $currentDate = (Get-Date).ToUniversalTime()

        if ($User.Enabled -eq $false) {
            Write-Host "Reactivating disabled account: $Username"
            Set-ADUser -Identity $Username -Enabled $true -Server $SERVER -Confirm:$false
            Write-Log "Reenabled user: $Username" 1006 "Information"

            Move-UserToStudentOU -User $User -Server $SERVER | Out-Null
            Add-UserToRequiredGroups -Username $Username -Server $SERVER -Groups $CFG_RequiredGroups

            if (-not $SkipPasswordReset) {
                $passwordNeedsReset = $true
                if ($User.pwdLastSet) {
                    $daysSince = ($currentDate - [DateTime]::FromFileTime($User.pwdLastSet)).Days
                    if ($daysSince -le 90) { $passwordNeedsReset = $false }
                }
                if ($passwordNeedsReset) {
                    $securePassword = ConvertTo-SecureString (New-RandomPassword) -AsPlainText -Force
                    Set-ADAccountPassword -Identity $Username -Reset -NewPassword $securePassword -Server $SERVER -Confirm:$false
                    Write-Log "Password reset for reactivated account: $Username" 1015 "Information"
                }
            }
        }

        try {
            Set-ADUser -Identity $Username -MobilePhone $UserData.MobilePhone -Server $SERVER -ErrorAction Stop
        } catch {
            Write-Warning "Could not update mobile phone for $Username : $($_.Exception.Message)"
        }
        Write-Log "Updated user: $Username" 1033 "Information"
    } catch {
        Write-Warning "Error processing existing user $Username : $($_.Exception.Message)"
    }
}

function Import-ADUserFile {
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string]$FilePath)
    Write-Host "Processing file: $FilePath"

    $infile = Import-Csv $FilePath
    $processedUsers = [System.Collections.Generic.List[Object]]::new()

    if ($SkipUsernames.Count -gt 0 -and $infile.Count -gt 0) {
        $actionable = $infile | Where-Object {
            $un = if ($_.UserName) { $_.UserName.Trim() } else { $null }
            -not [string]::IsNullOrWhiteSpace($un) -and $SkipUsernames -notcontains $un
        }
        if (-not $actionable -or $actionable.Count -eq 0) {
            Write-Host "All users in file are in SkipUsernames list — skipping file"
            return $processedUsers
        }
    }

    Write-Log "File $([System.IO.Path]::GetFileName($FilePath)): $($infile.Count) user(s)" 1073 "Information"

    foreach ($record in $infile) {
        $username = if ($record.UserName) { $record.UserName.Trim() } else { $null }
        $mobilePhone = if ($record.MobilePhone) { $record.MobilePhone.Trim() } else { $null }
        $studentId = if ($record.PSObject.Properties.Name -contains 'StudentID') { $record.StudentID } elseif ($record.PSObject.Properties.Name -contains 'ANumber') { $record.ANumber } else { "" }

        if ([string]::IsNullOrWhiteSpace($username)) { continue }
        if ($SkipUsernames -contains $username) { continue }

        $userUPN = "${username}@${CFG_Domain}"

        $user = $null
        try {
            $filter = if (-not [string]::IsNullOrWhiteSpace($studentId)) {
                "(employeeid -eq '$studentId') -or (samAccountName -eq '$username')"
            } else {
                "samAccountName -eq '$username'"
            }
            $user = Get-ADUser -Filter $filter -Properties employeeId,whenCreated,Enabled,MobilePhone,pwdLastSet,DistinguishedName -Server $SERVER -ErrorAction SilentlyContinue
        } catch { Write-Host "Error searching for $username : $($_.Exception.Message)" }

        try {
            if ($user) { Update-ExistingADUser -User $user -Username $username -UserData $record }
            else { New-ADUserAccount -UserData $record }
            $processedUsers.Add(@{ UserPrincipalName = $userUPN; PhoneNumber = $mobilePhone })
        }
        catch {
            Write-Error "Error processing AD account for $username : $($_.Exception.Message)"
            continue
        }
    }
    return ,$processedUsers
}

function Backup-ProcessedFile {
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string]$FilePath, [Parameter(Mandatory)] [string]$DestinationDirectory)
    try {
        $destPath = Join-Path $DestinationDirectory (Split-Path $FilePath -Leaf)
        Copy-Item -Path $FilePath -Destination $destPath -Force
        if ((Get-Item $FilePath).Length -eq (Get-Item $destPath).Length) {
            Remove-Item -Path $FilePath -Force
            Write-Log "Backed up: $FilePath" 1050 "Information"
        } else {
            Write-Log "Backup size mismatch for $FilePath" 2050 "Warning"
        }
    } catch {
        Write-Warning "Error backing up file: $($_.Exception.Message)"
    }
}
#endregion

#region Main Script

# Validate and create directories
foreach ($dir in @($CFG_IncomingDirectory, $CFG_BackupDirectory, $CFG_ErrorDirectory)) {
    if (-not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Write-Host "Created directory: $dir"
    }
}

# Validate domain controller
try {
    $null = Get-ADDomainController -Server $CFG_DomainController -ErrorAction Stop
    Write-Host "Connected to domain controller: $CFG_DomainController"
} catch {
    throw "Failed to connect to domain controller $CFG_DomainController : $_"
}

# Validate required groups
foreach ($group in $CFG_RequiredGroups) {
    try { $null = Get-ADGroup -Identity $group -Server $CFG_DomainController -ErrorAction Stop }
    catch { throw "Required group '$group' not found in Active Directory" }
}

# Connect to Microsoft Graph
$graphConnected = Connect-ToGraph

# Main monitoring loop
Write-Host "Monitoring directory: $CFG_IncomingDirectory"
Write-Host "Press Ctrl+C to stop."

$restartCount = 0
$maxRestarts = 10
$restartInterval = 30
$lastRestartTime = [datetime]::MinValue

while ($true) {
    try {
        $files = Get-ChildItem "$CFG_IncomingDirectory\*.csv" -File -ErrorAction Stop

        if ($files.Count -gt 0) {
            Write-Host "Found $($files.Count) CSV file(s) to process"

            # STEP 1: Process AD accounts from ALL files
            $allProcessedUsers = [System.Collections.Generic.List[Object]]::new()
            $successfulFiles = [System.Collections.Generic.List[string]]::new()

            foreach ($file in $files) {
                try {
                    $fileUsers = Import-ADUserFile -FilePath $file.FullName
                    if ($fileUsers) { foreach ($u in $fileUsers) { $allProcessedUsers.Add($u) } }
                    $successfulFiles.Add($file.FullName)
                }
                catch {
                    Write-Error "Error processing $($file.Name): $($_.Exception.Message)"
                    Write-Log "Error processing $($file.Name): $($_.Exception.Message)" 2057 "Error"
                    try {
                        $errorPath = Join-Path $CFG_ErrorDirectory $file.Name
                        Copy-Item -Path $file.FullName -Destination $errorPath -Force
                        if ((Get-Item $file.FullName).Length -eq (Get-Item $errorPath).Length) {
                            Remove-Item -Path $file.FullName -Force
                        }
                    } catch { Write-Warning "Failed to move file to error dir: $($_.Exception.Message)" }
                }
            }

            Write-Host "AD processing complete: $($allProcessedUsers.Count) user(s) from $($successfulFiles.Count) file(s)"

            # STEP 2: Single Azure AD sync
            if ($allProcessedUsers.Count -gt 0) {
                $skipVerification = $false

                if ($SkipAzureADSync) {
                    Write-Host "STEP 2: Azure AD sync skipped"
                    $skipVerification = $true
                } else {
                    Write-Host "STEP 2: Initiating Azure AD sync for $($allProcessedUsers.Count) user(s)..."
                    $syncAttempts = 0; $maxSyncAttempts = 3; $syncBackoff = 30; $syncSucceeded = $false

                    while (-not $syncSucceeded -and $syncAttempts -lt $maxSyncAttempts) {
                        $syncAttempts++
                        try {
                            $syncResult = Invoke-Command -ComputerName $AADC_SERVER -SessionOption $script:WinRMSessionOpts -ScriptBlock {
                                Import-Module ADSync -ErrorAction Stop
                                try { Start-ADSyncSyncCycle -PolicyType Delta -ErrorAction Stop; return @{ Success = $true } }
                                catch { return @{ Success = $false; Message = $_.Exception.Message } }
                            } -ErrorAction Stop

                            if ($syncResult.Success) {
                                Write-Log "Azure AD sync initiated for $($allProcessedUsers.Count) users" 1050 "Information"
                                $syncSucceeded = $true
                                if (-not (Wait-ForADSyncCompletion)) {
                                    Write-Warning "Sync did not complete in time — continuing anyway"
                                }
                            } else {
                                $wait = $syncBackoff * $syncAttempts
                                Write-Warning "Azure AD busy. Waiting ${wait}s..."
                                Start-Sleep -Seconds $wait
                            }
                        }
                        catch {
                            if ($syncAttempts -lt $maxSyncAttempts) {
                                $wait = $syncBackoff * $syncAttempts
                                Write-Warning "Sync error: $($_.Exception.Message). Retrying in ${wait}s..."
                                Start-Sleep -Seconds $wait
                            } else {
                                Write-Warning "Could not sync after $maxSyncAttempts attempts"
                            }
                        }
                    }
                    $skipVerification = -not $syncSucceeded
                }

                # STEP 3: Configure MFA
                Write-Host "STEP 3: Configuring MFA for $($allProcessedUsers.Count) user(s)..."
                if ($graphConnected) {
                    $mfaProcessed = 0; $mfaSkipped = 0
                    foreach ($pu in $allProcessedUsers) {
                        try {
                            $azUser = Get-MgUser -Filter "userPrincipalName eq '$($pu.UserPrincipalName)'" -ErrorAction Stop
                            if (-not $azUser) { $mfaSkipped++; continue }
                            Set-UserPhoneAuthenticationMethod -UserPrincipalName $pu.UserPrincipalName -PhoneNumber $pu.PhoneNumber
                            $mfaProcessed++
                        }
                        catch { Write-Warning "MFA error for $($pu.UserPrincipalName): $($_.Exception.Message)"; continue }
                    }
                    Write-Host "MFA: $mfaProcessed configured, $mfaSkipped skipped"
                }
            }

            # Back up processed files
            foreach ($fp in $successfulFiles) {
                Backup-ProcessedFile -FilePath $fp -DestinationDirectory $CFG_BackupDirectory
            }
        }

        $restartCount = 0
        $pollSeconds = if ($Config.ScheduledTask -and $Config.ScheduledTask.ProvisioningPollSeconds) { $Config.ScheduledTask.ProvisioningPollSeconds } else { 5 }
        Start-Sleep -Seconds $pollSeconds
    }
    catch {
        $currentTime = Get-Date
        if (($currentTime - $lastRestartTime).TotalSeconds -gt $restartInterval) { $restartCount = 1 } else { $restartCount++ }
        $lastRestartTime = $currentTime

        Write-Log "Critical error: $($_.Exception.Message)`n$($_.ScriptStackTrace)" 2058 "Error"

        if ($restartCount -gt $maxRestarts) {
            Write-Log "Too many restarts ($restartCount). Waiting 5 minutes." 2059 "Error"
            Start-Sleep -Seconds 300
            $restartCount = 0
        } else {
            Start-Sleep -Seconds $restartInterval
        }
    }
}
#endregion
