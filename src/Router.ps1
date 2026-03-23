param(
  [Parameter(Mandatory = $true)][string]$PrimaryUrl,
  [Parameter(Mandatory = $true)][string]$SecondaryUrl,
  [Parameter(Mandatory = $true)][int]$Port,
  [int]$CheckIntervalMs = 500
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
    [Parameter(Mandatory = $true)][hashtable]$Obj,
    [hashtable]$Headers
  )

  $json = ($Obj | ConvertTo-Json -Depth 8)
  $bytes = [Text.Encoding]::UTF8.GetBytes($json + "`n")
  $statusText = if ($StatusCode -eq 200) { "OK" } elseif ($StatusCode -eq 400) { "Bad Request" } elseif ($StatusCode -eq 404) { "Not Found" } elseif ($StatusCode -eq 502) { "Bad Gateway" } elseif ($StatusCode -eq 503) { "Service Unavailable" } else { "OK" }
  Send-HttpResponse -Stream $Stream -StatusCode $StatusCode -StatusText $statusText -BodyBytes $bytes -Headers $Headers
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

function Test-UpstreamHealth {
  param(
    [Parameter(Mandatory = $true)][string]$BaseUrl
  )
  try {
    $url = ($BaseUrl.TrimEnd("/") + "/health")
    $req = [System.Net.HttpWebRequest]::Create($url)
    $req.Method = "GET"
    $req.Timeout = 1500
    $req.ReadWriteTimeout = 1500
    $req.KeepAlive = $false
    $resp = $req.GetResponse()
    try {
      return ([int]$resp.StatusCode -eq 200)
    } finally {
      $resp.Close()
    }
  } catch {
    return $false
  }
}

function Refresh-Health {
  $primaryOk = Test-UpstreamHealth -BaseUrl $PrimaryUrl
  $secondaryOk = Test-UpstreamHealth -BaseUrl $SecondaryUrl
  $script:health.primary = $primaryOk
  $script:health.secondary = $secondaryOk
  $script:health.lastCheckUnix = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
}

function Get-HealthSnapshot {
  return @{
    primary   = @{ url = $PrimaryUrl; healthy = [bool]$script:health.primary }
    secondary = @{ url = $SecondaryUrl; healthy = [bool]$script:health.secondary }
    last_check_unix = [int64]$script:health.lastCheckUnix
  }
}

function Pick-Upstream {
  if ($script:health.primary) { return @{ name = "primary"; url = $PrimaryUrl } }
  if ($script:health.secondary) { return @{ name = "secondary"; url = $SecondaryUrl } }
  return $null
}

$script:health = [hashtable]::Synchronized(@{ primary = $false; secondary = $false; lastCheckUnix = 0 })

Refresh-Health
$script:lastInlineRefresh = 0

function Maybe-RefreshInline {
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
  if (($now - $script:lastInlineRefresh) -ge $CheckIntervalMs) {
    Refresh-Health
    $script:lastInlineRefresh = $now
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

    if ($path -eq "/status") {
      Maybe-RefreshInline
      $snap = Get-HealthSnapshot
      $snap.active = Pick-Upstream
      Send-Json -Stream $stream -StatusCode 200 -Obj $snap
      return
    }

    if ($path -eq "/health") {
      Maybe-RefreshInline
      $active = Pick-Upstream
      if (-not $active) {
        Send-Json -Stream $stream -StatusCode 503 -Obj @{ healthy = $false }
      } else {
        Send-Json -Stream $stream -StatusCode 200 -Obj @{ healthy = $true; active = $active }
      }
      return
    }

    if ($path -eq "/admin/refresh") {
      Refresh-Health
      $obj = Get-HealthSnapshot
      $obj.refreshed = $true
      Send-Json -Stream $stream -StatusCode 200 -Obj $obj
      return
    }

    Maybe-RefreshInline
    $active = Pick-Upstream
    if (-not $active) {
      $obj = Get-HealthSnapshot
      $obj.error = "No healthy upstreams"
      Send-Json -Stream $stream -StatusCode 503 -Obj $obj
      return
    }

    $target = $active.url.TrimEnd("/") + $req.rawTarget
    try {
      $up = [System.Net.HttpWebRequest]::Create($target)
      $up.Method = $req.method
      $up.Timeout = 2000
      $up.ReadWriteTimeout = 2000
      $up.KeepAlive = $false

      if ($req.body -and $req.body.Length -gt 0) {
        if ($req.headers.ContainsKey("content-type")) {
          $up.ContentType = $req.headers["content-type"]
        }
        $up.ContentLength = $req.body.Length
        $rs = $up.GetRequestStream()
        try { $rs.Write($req.body, 0, $req.body.Length) } finally { $rs.Close() }
      }

      $resp = $up.GetResponse()
      try {
        $ms = New-Object System.IO.MemoryStream
        $resp.GetResponseStream().CopyTo($ms)
        $bodyBytes = $ms.ToArray()
        $contentType = if ($resp.ContentType) { $resp.ContentType } else { "application/octet-stream" }
        $statusText = if ([int]$resp.StatusCode -eq 200) { "OK" } else { "Upstream" }
        Send-HttpResponse -Stream $stream -StatusCode ([int]$resp.StatusCode) -StatusText $statusText -BodyBytes $bodyBytes -ContentType $contentType -Headers @{ "X-MRF-Active" = $active.name }
      } finally {
        $resp.Close()
      }
    } catch {
      # Try to unwrap HTTP errors to return upstream status codes when possible.
      if ($_.Exception -and $_.Exception.Response) {
        $er = $_.Exception.Response
        try {
          $ms = New-Object System.IO.MemoryStream
          $er.GetResponseStream().CopyTo($ms)
          $bodyBytes = $ms.ToArray()
          $contentType = if ($er.ContentType) { $er.ContentType } else { "application/json; charset=utf-8" }
          Send-HttpResponse -Stream $stream -StatusCode ([int]$er.StatusCode) -StatusText "Upstream" -BodyBytes $bodyBytes -ContentType $contentType -Headers @{ "X-MRF-Active" = $active.name }
        } finally {
          try { $er.Close() } catch { }
        }
        return
      }

      Send-Json -Stream $stream -StatusCode 502 -Obj @{
        error  = "Upstream request failed"
        detail = $_.Exception.Message
        active = $active
      }
    }
  } catch {
    # ignore
  } finally {
    try { $Client.Close() } catch { }
  }
}

$listener = [System.Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $Port)
$listener.Start()
Write-Host "[router] listening on http://127.0.0.1:$Port"

try {
  while ($true) {
    $client = $listener.AcceptTcpClient()
    Handle-Client -Client $client
  }
} finally {
  $listener.Stop()
}
