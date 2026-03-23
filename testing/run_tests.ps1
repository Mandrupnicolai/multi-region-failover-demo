$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
Write-Host "Running integration tests from $root"

Push-Location $root
try {
  . (Join-Path $PSScriptRoot "tests.ps1")
  Invoke-MrfTests
} finally {
  Pop-Location
}
