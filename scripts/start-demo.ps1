$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
$pidsFile = Join-Path $root ".pids.json"

Push-Location $root
try {
  $portA = 5001
  $portB = 5002
  $portRouter = 8080

  $regionScript = (Join-Path $root "src/RegionService.ps1")
  $routerScript = (Join-Path $root "src/Router.ps1")

  $procA = Start-Process -FilePath powershell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$regionScript`" -Region region-a -Port $portA" -PassThru
  $procB = Start-Process -FilePath powershell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$regionScript`" -Region region-b -Port $portB" -PassThru
  $procR = Start-Process -FilePath powershell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$routerScript`" -PrimaryUrl http://127.0.0.1:$portA -SecondaryUrl http://127.0.0.1:$portB -Port $portRouter" -PassThru

  $payload = @{
    region_a = $procA.Id
    region_b = $procB.Id
    router    = $procR.Id
    ports     = @{ region_a = $portA; region_b = $portB; router = $portRouter }
    started_unix = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  } | ConvertTo-Json -Depth 4

  Set-Content -Path $pidsFile -Value $payload -Encoding UTF8

  Write-Host "Started. Router: http://127.0.0.1:$portRouter"
  Write-Host "Status:  http://127.0.0.1:$portRouter/status"
} finally {
  Pop-Location
}
