<#
.SYNOPSIS
    Writes file content atomically using a temp-then-move pattern.
.DESCRIPTION
    Prevents partial reads by writing to a temporary file first, then using
    Move-Item to atomically replace the target. This is critical for files
    read by external systems (e.g., Prometheus textfile collector) where a
    partial read during write would produce corrupt data.
.PARAMETER Path
    The final destination path for the file.
.PARAMETER Content
    The string content to write.
.PARAMETER Encoding
    File encoding (default: ascii — required by Prometheus .prom files).
.EXAMPLE
    . .\Write-AtomicFile.ps1
    Write-AtomicFile -Path "C:\metrics\data.prom" -Content $metricsString
.NOTES
    Community: TN Higher Ed Tech Collective
    License: MIT
#>

function Write-AtomicFile {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [string]$Content,
        [string]$Encoding = "ascii"
    )

    $tempPath = "$Path.tmp"

    try {
        $Content | Out-File $tempPath -Encoding $Encoding -NoNewline
        Move-Item $tempPath $Path -Force
    }
    catch {
        # Clean up temp file on failure
        if (Test-Path $tempPath) {
            Remove-Item $tempPath -Force -ErrorAction SilentlyContinue
        }
        throw "Atomic write failed for $Path : $($_.Exception.Message)"
    }
}
