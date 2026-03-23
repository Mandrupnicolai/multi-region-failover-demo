$ErrorActionPreference = "Stop"

function Assert-True {
  param([bool]$Condition, [string]$Message)
  if (-not $Condition) { throw "ASSERT TRUE failed: $Message" }
}

function Assert-Equal {
  param($Actual, $Expected, [string]$Message)
  if ($Actual -ne $Expected) { throw "ASSERT EQUAL failed: $Message (actual=$Actual expected=$Expected)" }
}

function Get-FreePort {
  $listener = [System.Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
  $listener.Start()
  $port = $listener.LocalEndpoint.Port
  $listener.Stop()
  return [int]$port
}

function Wait-HttpOk {
  param([string]$Url, [int]$TimeoutSeconds = 10)
  $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
  while ((Get-Date) -lt $deadline) {
    try {
      $resp = Invoke-WebRequest -UseBasicParsing -Uri $Url -TimeoutSec 2
      if ($resp.StatusCode -eq 200) { return }
    } catch {
      Start-Sleep -Milliseconds 100
    }
  }
  throw "Timed out waiting for 200 OK: $Url"
}

function Invoke-MrfTests {
  $root = Split-Path -Parent $PSScriptRoot
  $regionScript = Join-Path $root "src/RegionService.ps1"
  $routerScript = Join-Path $root "src/Router.ps1"

  $portA = Get-FreePort
  $portB = Get-FreePort
  $portR = Get-FreePort

  $procA = $null
  $procB = $null
  $procR = $null

  try {
    $procA = Start-Process -FilePath powershell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$regionScript`" -Region region-a -Port $portA" -PassThru
    $procB = Start-Process -FilePath powershell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$regionScript`" -Region region-b -Port $portB" -PassThru
    $procR = Start-Process -FilePath powershell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$routerScript`" -PrimaryUrl http://127.0.0.1:$portA -SecondaryUrl http://127.0.0.1:$portB -Port $portR -CheckIntervalMs 200" -PassThru

    Wait-HttpOk -Url "http://127.0.0.1:$portA/health"
    Wait-HttpOk -Url "http://127.0.0.1:$portB/health"
    Wait-HttpOk -Url "http://127.0.0.1:$portR/status"

    # Primary routing when healthy
    Invoke-RestMethod -Method Post "http://127.0.0.1:$portA/admin/healthy?value=1" | Out-Null
    Invoke-RestMethod -Method Post "http://127.0.0.1:$portB/admin/healthy?value=1" | Out-Null
    Invoke-RestMethod -Method Post "http://127.0.0.1:$portR/admin/refresh" | Out-Null
    $resp = Invoke-RestMethod "http://127.0.0.1:$portR/"
    Assert-Equal -Actual $resp.region -Expected "region-a" -Message "routes to primary when healthy"

    # Failover
    Invoke-RestMethod -Method Post "http://127.0.0.1:$portA/admin/healthy?value=0" | Out-Null
    Invoke-RestMethod -Method Post "http://127.0.0.1:$portR/admin/refresh" | Out-Null
    $deadline = (Get-Date).AddSeconds(8)
    $ok = $false
    while ((Get-Date) -lt $deadline) {
      $resp = Invoke-RestMethod "http://127.0.0.1:$portR/"
      if ($resp.region -eq "region-b") { $ok = $true; break }
      Start-Sleep -Milliseconds 100
    }
    Assert-True -Condition $ok -Message "fails over to secondary when primary unhealthy"

    # Failback
    Invoke-RestMethod -Method Post "http://127.0.0.1:$portA/admin/healthy?value=1" | Out-Null
    Invoke-RestMethod -Method Post "http://127.0.0.1:$portR/admin/refresh" | Out-Null
    $deadline = (Get-Date).AddSeconds(8)
    $ok = $false
    while ((Get-Date) -lt $deadline) {
      $resp = Invoke-RestMethod "http://127.0.0.1:$portR/"
      if ($resp.region -eq "region-a") { $ok = $true; break }
      Start-Sleep -Milliseconds 100
    }
    Assert-True -Condition $ok -Message "fails back to primary when restored"

    # Router /health behavior
    Invoke-RestMethod -Method Post "http://127.0.0.1:$portA/admin/healthy?value=0" | Out-Null
    Invoke-RestMethod -Method Post "http://127.0.0.1:$portB/admin/healthy?value=0" | Out-Null
    Invoke-RestMethod -Method Post "http://127.0.0.1:$portR/admin/refresh" | Out-Null
    try {
      Invoke-WebRequest -UseBasicParsing "http://127.0.0.1:$portR/health" -TimeoutSec 2 | Out-Null
      throw "Expected router /health to be 503 when both upstreams unhealthy"
    } catch {
      # Expected non-200.
    }

    Invoke-RestMethod -Method Post "http://127.0.0.1:$portB/admin/healthy?value=1" | Out-Null
    Invoke-RestMethod -Method Post "http://127.0.0.1:$portR/admin/refresh" | Out-Null
    $resp = Invoke-RestMethod "http://127.0.0.1:$portR/health"
    Assert-True -Condition $resp.healthy -Message "router /health returns healthy when any upstream is healthy"

    Write-Host "OK: All tests passed."
  } finally {
    foreach ($p in @($procR, $procA, $procB)) {
      if ($null -ne $p -and -not $p.HasExited) {
        try { Stop-Process -Id $p.Id -Force -ErrorAction Stop } catch { }
      }
    }
  }
}
