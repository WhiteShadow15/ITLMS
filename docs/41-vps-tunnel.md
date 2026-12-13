# Public access through a VPS tunnel

The app keeps running on your own computer. A small VPS with a domain is only the public front door: it holds the domain, the HTTPS certificate, and a WireGuard tunnel to the computer. No IT-ILMS code runs on the VPS, and no router port forwarding is needed (your computer dials out).

```
Phone ──https://example.com──► VPS  nginx + Let's Encrypt
                                 │  WireGuard  (VPS 10.8.0.1  <-->  PC 10.8.0.2)
                                 ▼
                         PC: nginx :8081 ─► web app :5173, gateway :8080 (/api), LiveKit :7880 (/livekit)

Live-class media:  phone ──UDP 7882 / TCP 7881──► VPS public IP ──(forwarded through the tunnel)──► PC LiveKit
```

Why WireGuard and not an SSH tunnel: live-class video uses UDP, which an SSH tunnel cannot carry.

## What you need

- A VPS with Ubuntu or Debian and a public IPv4. It runs only nginx and WireGuard, so the smallest plan is enough. The script is safe on a server that already hosts other sites: it adds one nginx site for the domain, uses its own WireGuard interface (`itilms0`), reloads nginx instead of restarting it, removes nothing, and never switches a firewall on.
- A domain whose **A record points at the VPS**. For a bare domain, replace any existing record that points at Hostinger shared hosting.
- Hostinger hPanel firewall (if switched on) allowing 22, 80, 443 (TCP), 7881 (TCP), 7882 and 51820 (UDP).
- This computer: the stack running (`start.ps1` done once), nginx unzipped in `C:\tools\nginx`, Docker Desktop.

## Steps

1. **On the VPS** (SSH in; the script only needs the one file, no repository):

   ```bash
   sudo DOMAIN=example.com LETSENCRYPT_EMAIL=you@example.com bash vps-tunnel-ubuntu.sh
   ```

   Copy `deploy/scripts/vps-tunnel-ubuntu.sh` to the VPS first (for example `scp`). It installs WireGuard, nginx, certbot and ufw, creates the tunnel, gets the certificate, and writes `/root/itilms-pc-tunnel.conf` for this computer.

2. **Fetch the tunnel file** to this computer, then delete it on the VPS (it holds this computer's private key):

   ```powershell
   scp root@<vps-ip>:/root/itilms-pc-tunnel.conf .
   ```

   ```bash
   shred -u /root/itilms-pc-tunnel.conf
   ```

3. **On this computer**, PowerShell as Administrator, in the repository:

   ```powershell
   .\deploy\scripts\windows-tunnel.ps1 -Domain example.com -VpsIp <vps-ip> -ConfPath .\itilms-pc-tunnel.conf
   ```

   It installs WireGuard (winget) and the tunnel as a Windows service (starts at boot), adds a listener on `10.8.0.2:8081` to nginx, opens the firewall for the tunnel only, sets the public URLs in `deploy/docker/.env`, rebuilds the frontend and recreates the containers.

4. Open `https://example.com`.

Check the tunnel from the VPS: `sudo wg show` (a recent handshake) and `curl -s -o /dev/null -w '%{http_code}' http://10.8.0.2:8081/` (200).

## Running the app on an Ubuntu server instead of Windows

The machine at the other end of the tunnel can be an Ubuntu 22.04 or 24.04 server. The VPS, its domain and its certificate stay exactly as they are; only the machine that runs the app changes. [`setup-ubuntu.sh`](../deploy/scripts/setup-ubuntu.sh) has a tunnel mode for this.

1. Get the tunnel file onto the Ubuntu server, from the VPS (`/root/itilms-pc-tunnel.conf`), or reuse the file the Windows computer used. Then switch the Windows tunnel off, because two machines cannot use the same tunnel address:

   ```powershell
   & 'C:\Program Files\WireGuard\wireguard.exe' /uninstalltunnelservice itilms
   ```

   If the file is gone, make a new one on the VPS: `systemctl stop wg-quick@itilms0 && rm /etc/wireguard/itilms0.conf /root/itilms-pc-tunnel.conf`, then run `vps-tunnel-ubuntu.sh` again. This disconnects the old computer.

2. On the Ubuntu server:

   ```bash
   git clone <repo-url> itilms && cd itilms && git checkout feat/harshal
   sudo PUBLIC_HOST=example.com TUNNEL_CONF=/path/to/itilms-pc-tunnel.conf bash deploy/scripts/setup-ubuntu.sh
   ```

   It installs Docker, JDK 21, Maven, nginx and WireGuard; brings up the tunnel; creates `.env` with random secrets; builds and starts the stack; and puts nginx on the tunnel address `10.8.0.2:8081`. LiveKit media ports are bound to the tunnel address, not the public one. The server opens **no public web ports**. At the end it tests the app locally and through `https://<domain>/`.

3. Move the data if you need it: this is a new, empty system with a new admin password. The databases are not copied from the Windows computer.

On this machine the application's media still passes through the VPS, but the Ubuntu server's own upload speed now sets the limit, which is usually better than a home connection.

## Limits

- **The computer must be on**, with Docker running and nginx started. With the tunnel down, visitors get a 502 from the VPS. nginx on Windows is started by hand and does not return after a reboot; the WireGuard tunnel does.
- **Live-class video passes through your home upload speed**, because LiveKit runs on the computer. Large classes may be limited by it. Moving only LiveKit to the VPS would avoid that, but it is a larger change (recording files and webhooks cross machines).
- The scripts were syntax-checked, and the generated nginx block was tested, but neither has been run against a real VPS. Try the VPS script on a fresh server first, and keep a console login open in hPanel in case a firewall change locks you out.
- Captcha is still off in `.env` and the admin password is still the generated one. Turn on the captcha before real users arrive.
- The earlier direct-internet setup (router forwards, the `ITILMS HTTP 80` firewall rule, the self-signed certificate) is no longer needed. Remove the router entries so only the VPS is public.

## Undo

On the computer: `& 'C:\Program Files\WireGuard\wireguard.exe' /uninstalltunnelservice itilms`, remove the three `ITILMS tunnel ...` firewall rules, delete `C:\tools\nginx\conf\tunnel.conf` and its `include` line, and restore the local URLs in `.env` (table in [40-setup-log-2026-12.md](40-setup-log-2026-12.md)). On the VPS: `systemctl disable --now wg-quick@itilms0`, `rm /etc/wireguard/itilms0.conf`, remove `/etc/nginx/sites-enabled/itilms-front` and `/etc/nginx/sites-available/itilms-front`, then `systemctl reload nginx`.
