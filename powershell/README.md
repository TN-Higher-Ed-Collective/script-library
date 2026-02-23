# PowerShell Helper Modules

Reusable patterns extracted from production scripts. Dot-source these in your own scripts.

## Initialize-ServicePrincipal.ps1

Connects to Microsoft Graph using service principal credentials resolved from:
1. Explicit parameters (for interactive testing)
2. Environment variables (for scheduled tasks)
3. Machine-level env vars (for SYSTEM account tasks)

```powershell
. .\helpers\Initialize-ServicePrincipal.ps1
$connected = Initialize-ServicePrincipal -TenantIdEnvVar "MY_TENANT_ID"
```

## Write-StructuredLog.ps1

Unified logging to console (color-coded), file, and Windows Event Log. Auto-detects platform — Event Log disabled on macOS/Linux, uses .NET methods on PowerShell Core/Windows.

```powershell
. .\helpers\Write-StructuredLog.ps1
Initialize-StructuredLog -EventSource "MyScript" -LogFile "C:\Logs\output.log"
Write-StructuredLogEntry "Processing started" -EventID 1000
Write-StructuredLogEntry "User not found" -EventID 2001 -EntryType 'Warning'
```

## Write-AtomicFile.ps1

Prevents partial reads by writing to a `.tmp` file then atomically moving it to the final path. Essential for files consumed by external systems (Prometheus, monitoring agents).

```powershell
. .\helpers\Write-AtomicFile.ps1
Write-AtomicFile -Path "C:\metrics\data.prom" -Content $metricsString -Encoding ascii
```
