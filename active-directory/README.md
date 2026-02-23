# Active Directory Scripts

Scripts for managing Active Directory and Azure AD user lifecycles in higher education environments.

## User Provisioning

**[Invoke-UserProvisioningPipeline.ps1](user-provisioning/Invoke-UserProvisioningPipeline.ps1)**

A continuous file-monitoring pipeline that processes CSV exports from ERP systems (Banner, Colleague, PeopleSoft) and provisions user accounts through the full identity lifecycle:

1. **AD Account Creation/Update** — creates new accounts or re-enables disabled ones
2. **Azure AD Sync** — triggers a single batched delta sync for all processed files
3. **MFA Setup** — configures phone authentication via Microsoft Graph
4. **File Management** — backs up successful files, moves failures to error directory

Key features:
- Batched processing (all AD changes → one sync → all MFA) instead of per-file sync
- WinRM timeout protection (60s) prevents indefinite hangs
- Automatic restart with exponential backoff on critical errors
- Skip list for temporarily excluding problematic accounts

## MFA Management

**[Invoke-MFABackfill.ps1](mfa-management/Invoke-MFABackfill.ps1)**

Batch processes a CSV to add phone-based MFA for users who were created before automatic MFA provisioning. Features configurable batch sizes, WhatIf mode, retry logic, and JSON report output.

## Email Management

A three-script toolkit for email domain migrations:

| Script | Purpose | Modifies Data? |
|--------|---------|----------------|
| **Add-ProxyAddress.ps1** | Adds new domain aliases to all users | Yes |
| **Verify-ProxyAddresses.ps1** | Reports completion status | No (read-only) |
| **Rollback-ProxyAddresses.ps1** | Fixes accidental primary SMTP conversion | Yes |

Supports Employee (firstname.lastname) and Student (samaccountname) email formats.
