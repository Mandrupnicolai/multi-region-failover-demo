# Multi-Region Failover (Demo)

A tiny, dependency-free demo that simulates **two regions** and a **failover router** using **PowerShell + .NET sockets**:

- `region-a` service (primary)
- `region-b` service (secondary)
- `router` that health-checks both and routes traffic to the healthiest/priority upstream

This is meant to be a **local** learning/demo environment (not production-grade).

## Requirements

- Windows PowerShell (this folder is written for PowerShell + built-in .NET)

## Quickstart (PowerShell)

From this folder:

```powershell
./scripts/start-demo.ps1
```

Try it:

```powershell
Invoke-RestMethod http://127.0.0.1:8080/
Invoke-RestMethod http://127.0.0.1:8080/status
```

Simulate primary going down:

```powershell
Invoke-RestMethod -Method Post "http://127.0.0.1:5001/admin/healthy?value=0"
Invoke-RestMethod -Method Post "http://127.0.0.1:8080/admin/refresh"
Invoke-RestMethod http://127.0.0.1:8080/
```

Stop everything:

```powershell
./scripts/stop-demo.ps1
```

## Running manually

Open 3 terminals in this folder:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\\src\\RegionService.ps1 -Region region-a -Port 5001
powershell -NoProfile -ExecutionPolicy Bypass -File .\\src\\RegionService.ps1 -Region region-b -Port 5002
powershell -NoProfile -ExecutionPolicy Bypass -File .\\src\\Router.ps1 -PrimaryUrl http://127.0.0.1:5001 -SecondaryUrl http://127.0.0.1:5002 -Port 8080
```

## Endpoints

### Region service (`region-a` / `region-b`)

- `GET /` -> demo payload
- `GET /health` -> `200` when healthy, `503` when unhealthy
- `POST /admin/healthy?value=0|1` -> toggle health

### Router

- `GET /` -> proxied response from active upstream
- `GET /status` -> health snapshot + active upstream
- `GET /health` -> router health (`200` if any upstream healthy, else `503`)
- `POST /admin/refresh` -> force immediate health refresh (useful for tests/demos)

## Testing environment

Integration tests spin up the two region services + router on random free ports and assert:

- primary routing when healthy
- failover to secondary when primary unhealthy
- failback to primary after restore

Run tests:

```powershell
./testing/run_tests.ps1
```
