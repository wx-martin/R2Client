# Runs the R2Core test suite on Windows. Requires the Swift toolchain:
#   winget install Swift.Toolchain
$ErrorActionPreference = "Stop"

$swift = Get-Command swift -ErrorAction SilentlyContinue
if (-not $swift) {
    Write-Host "Swift toolchain not found." -ForegroundColor Yellow
    Write-Host "Install with: winget install Swift.Toolchain"
    Write-Host "Then reopen the terminal so PATH is refreshed."
    Write-Host ""
    Write-Host "Tests also run in CI: .github/workflows/core-tests.yml"
    exit 2
}

Push-Location (Join-Path $PSScriptRoot "..\R2Core")
try {
    Write-Host "swift test --parallel" -ForegroundColor Cyan
    swift test --parallel
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
} finally {
    Pop-Location
}
