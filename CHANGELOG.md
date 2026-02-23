# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [0.1.0] - 2026-02-23

### Added
- Initial release of the TN HETC Script Library
- **Active Directory / User Provisioning**
  - `Invoke-UserProvisioningPipeline.ps1` — CSV-driven user provisioning (AD → Azure AD → MFA)
- **Active Directory / MFA Management**
  - `Invoke-MFABackfill.ps1` — Batch MFA phone setup via Microsoft Graph
- **Active Directory / Email Management**
  - `Add-ProxyAddress.ps1` — Add email domain aliases across OUs
  - `Verify-ProxyAddresses.ps1` — Read-only verification of alias deployment
  - `Rollback-ProxyAddresses.ps1` — Emergency rollback for primary SMTP mistakes
- **Monitoring**
  - `Export-QueueMetrics.ps1` — Prometheus metrics exporter for file queue monitoring
  - `Register-MetricsTask.ps1` — Scheduled task registration helper
- **PowerShell Helpers**
  - `Initialize-ServicePrincipal.ps1` — Service principal auth with parameter/env var fallback
  - `Write-StructuredLog.ps1` — Unified console + file + Event Log logging
  - `Write-AtomicFile.ps1` — Atomic file writes for Prometheus safety
- **Configuration**
  - `config/sample-config.json` — Full configuration template
- **Documentation**
  - README with quick start guide
  - CONTRIBUTING guidelines
  - MIT License
