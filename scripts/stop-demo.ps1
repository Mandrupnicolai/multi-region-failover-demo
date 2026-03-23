$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
$pidsFile = Join-Path $root ".pids.json"

if (-not (Test-Path $pidsFile)) {
  Write-Host "No $pidsFile found; nothing to stop."
  exit 0
}

$data = Get-Content $pidsFile -Raw | ConvertFrom-Json
$pids = @($data.router, $data.region_a, $data.region_b) | Where-Object { $_ -and $_ -gt 0 }

foreach ($pid in $pids) {
  try {
    Stop-Process -Id $pid -Force -ErrorAction Stop
    Write-Host "Stopped PID $pid"
  } catch {
    Write-Host "PID $pid already stopped"
  }
}

Remove-Item $pidsFile -Force

