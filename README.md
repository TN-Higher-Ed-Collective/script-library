# TN Higher Ed Tech Collective — Script Library

Community-contributed scripts, configurations, and automation tools for higher education IT.

These scripts are generalized from production use at Tennessee community colleges and designed to be adapted for any institution using Active Directory, Azure AD, and Microsoft 365.

## What's Included

### Active Directory

| Script | Purpose |
|--------|---------|
| [Invoke-UserProvisioningPipeline](active-directory/user-provisioning/) | CSV-driven user provisioning: ERP → AD → Azure AD → MFA |
| [Invoke-MFABackfill](active-directory/mfa-management/) | Batch MFA phone setup for users created before auto-provisioning |
| [Add-ProxyAddress](active-directory/email-management/) | Add email domain aliases for domain migrations |
| [Verify-ProxyAddresses](active-directory/email-management/) | Verify alias deployment completion |
| [Rollback-ProxyAddresses](active-directory/email-management/) | Emergency rollback for primary SMTP mistakes |

### Monitoring

| Script | Purpose |
|--------|---------|
| [Export-QueueMetrics](monitoring/) | Prometheus metrics for file queue monitoring + Uptime Kuma heartbeat |
| [Register-MetricsTask](monitoring/) | Scheduled task registration for the metrics exporter |

### PowerShell Helpers

| Module | Purpose |
|--------|---------|
| [Initialize-ServicePrincipal](powershell/helpers/) | Service principal auth with parameter/env var/config fallback |
| [Write-StructuredLog](powershell/helpers/) | Unified console + file + Event Log logging |
| [Write-AtomicFile](powershell/helpers/) | Atomic file writes (temp-then-move) for Prometheus safety |

## Quick Start

1. **Copy** `config/sample-config.json` to `config.json`
2. **Edit** with your institution's values (domains, OUs, server names, groups)
3. **Set environment variables** for service principal credentials:
   ```powershell
   [System.Environment]::SetEnvironmentVariable('AZURE_TENANT_ID', 'your-tenant-id', 'Machine')
   [System.Environment]::SetEnvironmentVariable('AZURE_CLIENT_ID', 'your-client-id', 'Machine')
   [System.Environment]::SetEnvironmentVariable('AZURE_CLIENT_SECRET', 'your-secret', 'Machine')
   ```
4. **Test** with `-WhatIf` or `-TestMode` before production use:
   ```powershell
   .\Invoke-UserProvisioningPipeline.ps1 -ConfigFile .\config.json -SkipAzureADSync
   ```

## Configuration

All institution-specific values are externalized to a JSON config file. See [`config/sample-config.json`](config/sample-config.json) for the full template with comments.

Key sections:
- **Institution** — domain names (primary, alias, onmicrosoft)
- **ActiveDirectory** — domain controller, OUs, required groups
- **AzureAD** — connect server, environment variable names for credentials
- **Paths** — incoming/backup/error directories, metrics output
- **Monitoring** — Uptime Kuma URL, Prometheus metric prefix
- **EventLog** — Windows Event Log source name

Every script accepts parameter overrides that take precedence over config file values.

## Prerequisites

- Windows PowerShell 5.1 or PowerShell 7+
- Active Directory PowerShell module (`RSAT-AD-PowerShell`)
- [Microsoft Graph PowerShell SDK](https://learn.microsoft.com/en-us/powershell/microsoftgraph/installation)
  - `Microsoft.Graph.Authentication`
  - `Microsoft.Graph.Identity.SignIns`
  - `Microsoft.Graph.Users`
- Azure AD service principal with:
  - `User.Read.All`
  - `UserAuthenticationMethod.ReadWrite.All`
- [Windows Exporter](https://github.com/prometheus-community/windows_exporter) (for monitoring scripts)

## Usage Guidelines

1. **Review** code before running — understand what each script does
2. **Verify** required modules and permissions are in place
3. **Test** in a non-production environment first
4. **Customize** the config file for your institution
5. **Preserve** attribution when sharing modifications

## Community

- **Organization**: [TN Higher Ed Tech Collective](https://github.com/TN-Higher-Ed-Collective)
- **Documentation**: [tn-higher-ed-collective.github.io/docs](https://tn-higher-ed-collective.github.io/docs/)
- **Discord**: Monthly meetups, first Thursday at 2 PM CT
- **Contributing**: See [CONTRIBUTING.md](CONTRIBUTING.md)

## License

[MIT](LICENSE) — use freely, modify freely, share freely.
