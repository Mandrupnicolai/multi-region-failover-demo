param(
  [Parameter(Mandatory = $true)][string]$Region,
  [Parameter(Mandatory = $true)][int]$Port,
  [bool]$InitialHealthy = $true
)

$ErrorActionPreference = "Stop"

function Send-HttpResponse {
  param(
    [Parameter(Mandatory = $true)][System.Net.Sockets.NetworkStream]$Stream,
    [Parameter(Mandatory = $true)][int]$StatusCode,
    [Parameter(Mandatory = $true)][string]$StatusText,
    [Parameter(Mandatory = $true)][byte[]]$BodyBytes,
    [string]$ContentType = "application/json; charset=utf-8",
    [hashtable]$Headers
  )

  $sb = New-Object System.Text.StringBuilder
  [void]$sb.Append("HTTP/1.1 $StatusCode $StatusText`r`n")
  [void]$sb.Append("Content-Type: $ContentType`r`n")
  [void]$sb.Append(("Content-Length: {0}`r`n" -f $BodyBytes.Length))
  [void]$sb.Append("Connection: close`r`n")
  if ($Headers) {
    foreach ($k in $Headers.Keys) {
      [void]$sb.Append("${k}: $($Headers[$k])`r`n")
    }
  }
  [void]$sb.Append("`r`n")

  $headerBytes = [Text.Encoding]::ASCII.GetBytes($sb.ToString())
  $Stream.Write($headerBytes, 0, $headerBytes.Length)
  if ($BodyBytes.Length -gt 0) {
    $Stream.Write($BodyBytes, 0, $BodyBytes.Length)
  }
}

function Send-Json {
  param(
    [Parameter(Mandatory = $true)][System.Net.Sockets.NetworkStream]$Stream,
    [Parameter(Mandatory = $true)][int]$StatusCode,
    [Parameter(Mandatory = $true)][hashtable]$Obj
  )

  $json = ($Obj | ConvertTo-Json -Depth 6)
  $bytes = [Text.Encoding]::UTF8.GetBytes($json + "`n")
  $statusText = if ($StatusCode -eq 200) { "OK" } elseif ($StatusCode -eq 400) { "Bad Request" } elseif ($StatusCode -eq 404) { "Not Found" } elseif ($StatusCode -eq 503) { "Service Unavailable" } else { "OK" }
  Send-HttpResponse -Stream $Stream -StatusCode $StatusCode -StatusText $statusText -BodyBytes $bytes
}

function Read-HttpRequest {
  param([Parameter(Mandatory = $true)][System.Net.Sockets.NetworkStream]$Stream)

  $buffer = New-Object byte[] 8192
  $data = New-Object System.Collections.Generic.List[byte]
  $headerEnd = -1

  while ($headerEnd -lt 0) {
    $read = $Stream.Read($buffer, 0, $buffer.Length)
    if ($read -le 0) { return $null }
    for ($i = 0; $i -lt $read; $i++) { $data.Add($buffer[$i]) }

    # Scan for \r\n\r\n
    for ($i = [Math]::Max(0, $data.Count - $read - 4); $i -le $data.Count - 4; $i++) {
      if ($data[$i] -eq 13 -and $data[$i + 1] -eq 10 -and $data[$i + 2] -eq 13 -and $data[$i + 3] -eq 10) {
        $headerEnd = $i + 4
        break
      }
    }
  }

  $headerBytes = $data.GetRange(0, $headerEnd).ToArray()
  $headerText = [Text.Encoding]::ASCII.GetString($headerBytes)
  $lines = $headerText -split "`r`n"
  if ($lines.Count -lt 1) { return $null }

  $requestLine = $lines[0].Trim()
  $parts = $requestLine -split " "
  if ($parts.Count -lt 2) { return $null }
  $method = $parts[0]
  $rawTarget = $parts[1]

  $headers = @{}
  for ($i = 1; $i -lt $lines.Count; $i++) {
    $line = $lines[$i]
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    $idx = $line.IndexOf(":")
    if ($idx -gt 0) {
      $k = $line.Substring(0, $idx).Trim()
      $v = $line.Substring($idx + 1).Trim()
      $headers[$k.ToLowerInvariant()] = $v
    }
  }

  $contentLength = 0
  if ($headers.ContainsKey("content-length")) {
    [void][int]::TryParse($headers["content-length"], [ref]$contentLength)
  }

  $alreadyBody = $data.Count - $headerEnd
  $body = New-Object byte[] $contentLength
  if ($contentLength -gt 0) {
    $copied = 0
    if ($alreadyBody -gt 0) {
      $take = [Math]::Min($alreadyBody, $contentLength)
      [Array]::Copy($data.GetRange($headerEnd, $take).ToArray(), 0, $body, 0, $take)
      $copied = $take
    }
    while ($copied -lt $contentLength) {
      $n = $Stream.Read($body, $copied, $contentLength - $copied)
      if ($n -le 0) { break }
      $copied += $n
    }
  }

  return @{
    method    = $method
    rawTarget = $rawTarget
    headers   = $headers
    body      = $body
  }
}

function Handle-Client {
  param([Parameter(Mandatory = $true)][System.Net.Sockets.TcpClient]$Client)
  try {
    $stream = $Client.GetStream()
    $req = Read-HttpRequest -Stream $stream
    if (-not $req) { return }

    $uri = [Uri]("http://local" + $req.rawTarget)
    $path = $uri.AbsolutePath

    if ($path -eq "/health") {
      $status = if ($script:healthy) { 200 } else { 503 }
      Send-Json -Stream $stream -StatusCode $status -Obj @{ region = $Region; healthy = $script:healthy }
      return
    }

    if ($path -eq "/admin/healthy") {
      $value = $uri.Query.TrimStart("?") -split "&" | ForEach-Object {
        $kv = $_ -split "=", 2
        if ($kv.Count -eq 2) { @{ k = $kv[0]; v = [Uri]::UnescapeDataString($kv[1]) } }
      } | Where-Object { $_ -and $_.k -eq "value" } | Select-Object -First 1

      $v = if ($null -eq $value) { "" } else { [string]$value.v }
      switch ($v.ToLowerInvariant()) {
        "1" { $script:healthy = $true }
        "true" { $script:healthy = $true }
        "yes" { $script:healthy = $true }
        "on" { $script:healthy = $true }
        "0" { $script:healthy = $false }
        "false" { $script:healthy = $false }
        "no" { $script:healthy = $false }
        "off" { $script:healthy = $false }
        default {
          Send-Json -Stream $stream -StatusCode 400 -Obj @{
            error   = "Missing/invalid query param 'value' (use 0/1)."
            region  = $Region
            healthy = $script:healthy
          }
          return
        }
      }
      Send-Json -Stream $stream -StatusCode 200 -Obj @{ region = $Region; healthy = $script:healthy }
      return
    }

    if ($path -eq "/") {
      Send-Json -Stream $stream -StatusCode 200 -Obj @{
        region    = $Region
        message   = "Hello from a simulated region service."
        time_unix = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
      }
      return
    }

    Send-Json -Stream $stream -StatusCode 404 -Obj @{ error = "Not found"; region = $Region; path = $path }
  } catch {
    # Best-effort; the client may already be gone.
  } finally {
    try { $Client.Close() } catch { }
  }
}

$script:healthy = $InitialHealthy
$listener = [System.Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $Port)
$listener.Start()
Write-Host "[$Region] listening on http://127.0.0.1:$Port"

try {
  while ($true) {
    $client = $listener.AcceptTcpClient()
    Handle-Client -Client $client
  }
} finally {
  $listener.Stop()
}
