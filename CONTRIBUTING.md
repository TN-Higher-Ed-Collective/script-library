# Contributing to the Script Library

Thanks for contributing! This library is maintained by IT professionals across Tennessee's community colleges and TCATs.

## How to Contribute

1. **Fork** the repository
2. **Create a branch** for your changes (`git checkout -b add-vpn-monitoring`)
3. **Follow the conventions** below
4. **Test** your scripts with `-WhatIf` or `-TestMode`
5. **Submit a pull request** with a clear description

## Script Conventions

### Configuration
- All institution-specific values (domains, OUs, paths, server names) must be configurable
- Use a JSON config file pattern consistent with `config/sample-config.json`
- Support parameter overrides that take precedence over config values
- Use environment variables for credentials (never hardcode secrets)

### Safety
- Include `-WhatIf` support for scripts that modify data
- Include `-TestMode` for scripts that process large datasets
- Validate inputs before making changes
- Log all actions to Windows Event Log and/or file

### Documentation
- Include comment-based help (`.SYNOPSIS`, `.DESCRIPTION`, `.PARAMETER`, `.EXAMPLE`, `.NOTES`)
- Add a README in the script's directory explaining the use case
- Update the root README table if adding a new script

### Code Style
- Use `[CmdletBinding()]` on all scripts and functions
- Use approved PowerShell verbs (`Get-`, `Set-`, `Invoke-`, etc.)
- Prefer explicit parameter types and validation attributes
- Handle errors with try/catch and meaningful messages

## Directory Structure

Place scripts in the appropriate category:

```
active-directory/     → AD/Azure AD user and group management
monitoring/           → Prometheus, Grafana, Uptime Kuma integrations
powershell/helpers/   → Reusable modules and utility functions
network/              → Switch, router, and firewall configurations
security/             → Compliance scanning and security tools
vmware/               → vSphere management scripts
```

## Removing Institution-Specific Values

Before submitting, check that your script does NOT contain:
- Hardcoded domain names (e.g., `example.edu`, `example.lan`)
- Hardcoded OU paths (e.g., `OU=Users,DC=example,DC=lan`)
- Hardcoded server names or IP addresses
- API keys, passwords, or tokens
- Specific group names that only exist at your institution

All of these should be loaded from the config file or passed as parameters.

## Questions?

Join us on Discord or open an issue. We're happy to help with your first contribution.
