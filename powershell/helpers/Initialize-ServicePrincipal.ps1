<#
.SYNOPSIS
    Reusable service principal authentication helper for Microsoft Graph.
.DESCRIPTION
    Resolves Azure AD service principal credentials from multiple sources
    (parameters, environment variables, config file) and connects to Microsoft Graph.

    This pattern supports both interactive use (pass credentials directly) and
    unattended scheduled task execution (environment variables).

    Credential resolution order:
    1. Explicit parameters (-TenantId, -ClientId, -ClientSecret)
    2. Environment variables (configurable names via -TenantIdEnvVar etc.)
    3. Machine-level environment variables (for SYSTEM scheduled tasks)
.PARAMETER TenantId
    Azure AD Tenant ID.
.PARAMETER ClientId
    Application (client) ID.
.PARAMETER ClientSecret
    Client secret value.
.PARAMETER TenantIdEnvVar
    Environment variable name for Tenant ID (default: AZURE_TENANT_ID).
.PARAMETER ClientIdEnvVar
    Environment variable name for Client ID (default: AZURE_CLIENT_ID).
.PARAMETER ClientSecretEnvVar
    Environment variable name for Client Secret (default: AZURE_CLIENT_SECRET).
.PARAMETER Scopes
    Graph API scopes to request (default: .default for application permissions).
.OUTPUTS
    Returns $true if connection succeeded, $false otherwise.
.EXAMPLE
    . .\Initialize-ServicePrincipal.ps1
    $connected = Initialize-ServicePrincipal
.EXAMPLE
    . .\Initialize-ServicePrincipal.ps1
    $connected = Initialize-ServicePrincipal -TenantId "abc" -ClientId "def" -ClientSecret "ghi"
.NOTES
    Requires: Microsoft.Graph.Authentication module.

    Community: TN Higher Ed Tech Collective
    License: MIT
#>

function Initialize-ServicePrincipal {
    [CmdletBinding()]
    param (
        [string]$TenantId,
        [string]$ClientId,
        [string]$ClientSecret,
        [string]$TenantIdEnvVar = "AZURE_TENANT_ID",
        [string]$ClientIdEnvVar = "AZURE_CLIENT_ID",
        [string]$ClientSecretEnvVar = "AZURE_CLIENT_SECRET"
    )

    # Resolve credentials: parameter > User env var > Machine env var
    $tid = if ($TenantId) { $TenantId }
           else {
               $val = [System.Environment]::GetEnvironmentVariable($TenantIdEnvVar, 'User')
               if (-not $val) { $val = [System.Environment]::GetEnvironmentVariable($TenantIdEnvVar, 'Machine') }
               $val
           }

    $cid = if ($ClientId) { $ClientId }
           else {
               $val = [System.Environment]::GetEnvironmentVariable($ClientIdEnvVar, 'User')
               if (-not $val) { $val = [System.Environment]::GetEnvironmentVariable($ClientIdEnvVar, 'Machine') }
               $val
           }

    $cs = if ($ClientSecret) { $ClientSecret }
          else {
              $val = [System.Environment]::GetEnvironmentVariable($ClientSecretEnvVar, 'User')
              if (-not $val) { $val = [System.Environment]::GetEnvironmentVariable($ClientSecretEnvVar, 'Machine') }
              $val
          }

    # Validate
    if ([string]::IsNullOrEmpty($tid) -or [string]::IsNullOrEmpty($cid) -or [string]::IsNullOrEmpty($cs)) {
        Write-Warning "Service principal credentials not found. Checked parameters and env vars: $TenantIdEnvVar, $ClientIdEnvVar, $ClientSecretEnvVar"
        return $false
    }

    try {
        Import-Module Microsoft.Graph.Authentication -ErrorAction Stop

        $SecureSecret = ConvertTo-SecureString -String $cs -AsPlainText -Force
        $Credential = New-Object System.Management.Automation.PSCredential ($cid, $SecureSecret)

        Connect-MgGraph -TenantId $tid -ClientSecretCredential $Credential

        $context = Get-MgContext
        if (-not $context) { throw "No Graph context after connection" }

        Write-Verbose "Connected to Microsoft Graph (Tenant: $($context.TenantId))"
        return $true
    }
    catch {
        Write-Error "Graph connection failed: $($_.Exception.Message)"
        return $false
    }
}
