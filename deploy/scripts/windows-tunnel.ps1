<#
.SYNOPSIS
  Connect this Windows computer to the VPS front door (see vps-tunnel-ubuntu.sh) so the
  app running here is reachable at https://<Domain>.

.DESCRIPTION
  Run in PowerShell AS ADMINISTRATOR from the repository root, after the VPS script has run
  and you have copied its itilms-pc-tunnel.conf file here:

    .\deploy\scripts\windows-tunnel.ps1 -Domain example.com -VpsIp 203.0.113.10 -ConfPath .\itilms-pc-tunnel.conf

  It: installs WireGuard (winget) if missing, installs the tunnel as a Windows service that
  starts at boot, adds a listener for the tunnel address to the local nginx, opens the
  Windows firewall for the tunnel only, points deploy\docker\.env at the domain, rebuilds
  the frontend and recreates the containers.

  Assumes nginx is unzipped at C:\tools\nginx (change with -NginxDir) and Docker Desktop is installed.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$Domain,
  [Parameter(Mandatory)][string]$VpsIp,
  [Parameter(Mandatory)][string]$ConfPath,
  [string]$NginxDir = 'C:\tools\nginx',
  [int]$HttpPort = 8081
)
$ErrorActionPreference = 'Stop'

function Step($m) { Write-Host "`n==> $m" -ForegroundColor Green }

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  throw 'Run this in PowerShell as Administrator.'
}
$repo    = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$compose = Join-Path $repo 'deploy\docker\docker-compose.yml'
$envFile = Join-Path $repo 'deploy\docker\.env'
if (-not (Test-Path $envFile))  { throw "Missing $envFile - run .\start.ps1 once first." }
if (-not (Test-Path $ConfPath)) { throw "Tunnel file not found: $ConfPath" }
if (-not (Test-Path (Join-Path $NginxDir 'nginx.exe'))) { throw "nginx not found in $NginxDir (use -NginxDir)." }
$dockerBin = 'C:\Program Files\Docker\Docker\resources\bin'
if (Test-Path $dockerBin) { $env:Path = "$dockerBin;$env:Path" }

# ------------------------------------------------------------------ WireGuard
Step 'WireGuard'
$wg = 'C:\Program Files\WireGuard\wireguard.exe'
if (-not (Test-Path $wg)) {
  winget install -e --id WireGuard.WireGuard --accept-package-agreements --accept-source-agreements
  if (-not (Test-Path $wg)) { throw 'WireGuard did not install. Install it from https://www.wireguard.com/install/ and re-run.' }
}
$tmp = Join-Path $env:TEMP 'itilms.conf'          # the file name becomes the tunnel name: "itilms"
Copy-Item $ConfPath $tmp -Force
try { & $wg /uninstalltunnelservice itilms } catch { }   # fine if it was not installed yet
Start-Sleep 2
& $wg /installtunnelservice $tmp
Start-Sleep 5
Remove-Item $tmp -Force                           # WireGuard keeps its own protected copy
Write-Host "You can now delete $ConfPath (it holds this computer's private key)."

$up = $false
foreach ($i in 1..15) {
  if (Get-NetIPAddress -IPAddress '10.8.0.2' -ErrorAction SilentlyContinue) { $up = $true; break }
  Start-Sleep 2
}
if (-not $up) { throw 'The tunnel interface (10.8.0.2) did not come up. Check the WireGuard app / Event Viewer.' }
$ping = Test-Connection 10.8.0.1 -Count 2 -Quiet -ErrorAction SilentlyContinue
if ($ping) { Write-Host 'Tunnel is up: the VPS answers.' -ForegroundColor Green }
else { Write-Warning 'The tunnel interface exists but the VPS did not answer a ping. Check Hostinger firewall: UDP 51820 must be open.' }

# ---------------------------------------------------------------------- nginx
Step 'nginx listener on the tunnel address'
$tunnelConf = @"
# Reached only through the WireGuard tunnel; the VPS already did the HTTPS.
server {
    listen 10.8.0.2:$HttpPort;
    server_name _;
    client_max_body_size 210m;

    location /api/ {
        proxy_pass http://127.0.0.1:8080;
        proxy_set_header Host `$host;
        proxy_set_header X-Real-IP `$http_x_real_ip;
        proxy_set_header X-Forwarded-For `$http_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_read_timeout 180s;
        proxy_request_buffering off;
    }
    location /livekit/ {
        proxy_pass http://127.0.0.1:7880/;
        proxy_http_version 1.1;
        proxy_set_header Upgrade `$http_upgrade;
        proxy_set_header Connection `$connection_upgrade;
        proxy_set_header Host `$host;
        proxy_read_timeout 3600s;
    }
    location / {
        proxy_pass http://127.0.0.1:5173;
        proxy_set_header Host `$host;
        proxy_set_header X-Forwarded-Proto https;
    }
}
"@
Set-Content -Path (Join-Path $NginxDir 'conf\tunnel.conf') -Value $tunnelConf -Encoding ascii
$main = Join-Path $NginxDir 'conf\nginx.conf'
$text = Get-Content $main -Raw
if ($text -notmatch 'include\s+tunnel\.conf;') {
  if ($text -notmatch 'map \$http_upgrade \$connection_upgrade') { throw "nginx.conf has no `$connection_upgrade map; was it changed?" }
  $text = $text -replace '(map \$http_upgrade \$connection_upgrade[^\r\n]*)', "`$1`r`n    include tunnel.conf;"
  Set-Content $main $text -Encoding ascii
}
$nginx = Join-Path $NginxDir 'nginx.exe'
& cmd /c "`"$nginx`" -t -p `"$NginxDir`" 2>&1"
if ($LASTEXITCODE -ne 0) { throw 'nginx configuration test failed.' }
if (Get-Process nginx -ErrorAction SilentlyContinue) {
  & cmd /c "`"$nginx`" -s reload -p `"$NginxDir`" 2>&1"
} else {
  Start-Process $nginx -ArgumentList '-p', $NginxDir -WorkingDirectory $NginxDir -WindowStyle Hidden
}

# ------------------------------------------------------------------- firewall
Step 'Windows firewall (tunnel only)'
if (-not (Get-NetFirewallRule -DisplayName 'ITILMS tunnel HTTP' -ErrorAction SilentlyContinue)) {
  New-NetFirewallRule -DisplayName 'ITILMS tunnel HTTP' -Direction Inbound -Action Allow -Protocol TCP `
    -LocalPort $HttpPort -RemoteAddress '10.8.0.0/24' -Profile Any | Out-Null
}
foreach ($r in @(@('ITILMS tunnel LiveKit TCP 7881', 'TCP', 7881), @('ITILMS tunnel LiveKit UDP 7882', 'UDP', 7882))) {
  if (-not (Get-NetFirewallRule -DisplayName $r[0] -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -DisplayName $r[0] -Direction Inbound -Action Allow -Protocol $r[1] -LocalPort $r[2] `
      -RemoteAddress '10.8.0.0/24' -Profile Any | Out-Null
  }
}

# ----------------------------------------------------------------------- .env
Step 'Pointing deploy\docker\.env at the domain'
function Set-EnvKey([string]$Key, [string]$Value) {
  $lines = [System.Collections.Generic.List[string]](Get-Content $envFile)
  $i = -1
  for ($n = 0; $n -lt $lines.Count; $n++) { if ($lines[$n] -match "^$Key=") { $i = $n; break } }
  if ($i -lt 0) { for ($n = 0; $n -lt $lines.Count; $n++) { if ($lines[$n] -match "^#\s*$Key=") { $i = $n; break } } }
  if ($i -ge 0) { $lines[$i] = "$Key=$Value" } else { $lines.Add("$Key=$Value") }
  Set-Content $envFile $lines -Encoding utf8
}
Set-EnvKey 'FRONTEND_URL'         "https://$Domain"
Set-EnvKey 'VITE_API_BASE_URL'    "https://$Domain"
Set-EnvKey 'LIVEKIT_WS_URL'       "wss://$Domain/livekit"
Set-EnvKey 'LIVEKIT_NODE_IP'      $VpsIp          # clients send media to the VPS, which forwards it here
Set-EnvKey 'LIVEKIT_BIND_ADDRESS' '0.0.0.0'

# ------------------------------------------------------------------- containers
Step 'Rebuilding the frontend and recreating the containers (a few minutes)'
docker compose -f $compose --profile piston up -d --build frontend
docker compose -f $compose --profile piston up -d

Step 'Checking'
$code = (curl.exe -s -o NUL -w '%{http_code}' --max-time 10 "http://10.8.0.2:$HttpPort/")
Write-Host "Through the tunnel address, the web app answers: $code (200 expected)"

Write-Host @"

Done. Open  https://$Domain  from any device.

Clean-up recommended now that the VPS is the public entry point:
  * remove the four ITILMS port-forwarding entries on your router
  * Remove-NetFirewallRule -DisplayName 'ITILMS HTTP 80','ITILMS LiveKit UDP 7882'   (the old direct-internet rules)
  * delete $ConfPath
The computer must stay on, with Docker running, for the site to be up. nginx here was started by
hand; after a reboot start it again:  Start-Process $nginx -ArgumentList '-p','$NginxDir' -WindowStyle Hidden
"@
