# Runbook: the app on an Ubuntu server, behind a VPS and your domain

Every step, with its command, to put IT-ILMS on the internet like this:

```
Browser ──https://sprintit.in──► VPS   (domain, HTTPS certificate, nginx)
                                       │   WireGuard tunnel (the app server dials OUT)
                                       ▼
                         Ubuntu server  (the whole app, no public web ports)
```

- The **VPS** only holds the domain, the Let's Encrypt certificate and a tunnel. No IT-ILMS code runs there. It can be a small server that already hosts other sites; the script only adds one nginx site.
- The **Ubuntu server** runs everything (12 services, databases, Kafka, LiveKit, the web app). It opens no public web ports.
- Background and trade-offs: [41-vps-tunnel.md](41-vps-tunnel.md). Production notes: [07-deployment-guide.md](07-deployment-guide.md).

Values used below: domain `sprintit.in`, VPS public IPv4 `187.127.145.63`, certificate email `sarang.gidde03@gmail.com`. Every command can be copied as it is. Commands marked **VPS** run on the VPS, **Ubuntu** on the app server, **PC** on your own computer.

Where things stand: the domain already points at the VPS and the VPS front door has been set up once, with the app running on a Windows computer behind it. This runbook moves the app to an Ubuntu server, so the VPS only needs a new tunnel file (step 2.5). Steps 1 to 2.4 are kept so the setup can be repeated from scratch.

Never commit `deploy/docker/.env`, the tunnel file, or any password.

---

## 0. What you need

| Item | Needs |
|---|---|
| VPS | Ubuntu or Debian, public IPv4, root access. Any small plan |
| Ubuntu app server | Ubuntu 22.04 or 24.04, about 8 GB RAM, 20 GB free disk, internet access, root access |
| Domain | You can edit its DNS records |
| Both servers' provider firewall (if any) | See step 2 and step 4 |

## 1. DNS: point the domain at the VPS

1. Find where the domain's DNS is actually managed. If a DNS editor says "DNS is managed at another provider" or is marked "Inactive", changes there are ignored. The nameservers decide:

   ```bash
   nslookup -type=NS sprintit.in
   ```

   Edit the records at the provider the nameservers belong to. Switching nameservers moves **all** records, including mail, so copy any you need first.

   For `sprintit.in` the nameservers are Hostinger's (`ns1.dns-parking.com`, `ns2.dns-parking.com`), so records are edited in Hostinger hPanel, under the domain's DNS settings.

2. The record that is in place (already done):

   | Type | Name | Value |
   |---|---|---|
   | A | `@` | `187.127.145.63` |

   `www.sprintit.in` and `interview.sprintit.in` still point at Hostinger's web hosting, and the mail records are unchanged. If you ever use Cloudflare DNS instead, set the cloud to **DNS only** (grey): the proxy hides the VPS address, which breaks live-class video and the script's DNS check.

3. A bare domain cannot have an A record next to an ALIAS or CNAME at the same name. The old ALIAS for `sprintit.in` was deleted to make room, which took the previous website at the bare domain offline. A website that should come back needs another name, such as `www`.

4. Check it (the answer must be `187.127.145.63`; it can take minutes to hours):

   ```bash
   nslookup sprintit.in 1.1.1.1
   ```

## 2. VPS: the front door

1. If the VPS provider has a firewall panel, allow these inbound ports: **22, 80, 443** (TCP), **7881** (TCP), **7882** (UDP), **51820** (UDP).

2. Copy the script to the VPS (**PC**):

   ```powershell
   scp deploy/scripts/vps-tunnel-ubuntu.sh root@187.127.145.63:~/
   ```

3. **VPS** (optional but wise on a server that hosts other sites): back up nginx and look at what already answers.

   ```bash
   cp -a /etc/nginx /root/nginx-backup
   ```

   ```bash
   nginx -T | grep -n server_name
   ```

4. **VPS**: check the domain resolves to this server. Continue only when it prints `187.127.145.63`:

   ```bash
   getent ahostsv4 sprintit.in | head -1
   ```

5. **VPS**: run the script. **The VPS already has a tunnel for the Windows computer**, and the script keeps an existing tunnel as it is. To issue a new tunnel file for the Ubuntu server, remove the old tunnel first. This disconnects the Windows computer:

   ```bash
   systemctl stop wg-quick@itilms0 && rm -f /etc/wireguard/itilms0.conf /root/itilms-pc-tunnel.conf
   ```

   ```bash
   sudo DOMAIN=sprintit.in LETSENCRYPT_EMAIL=sarang.gidde03@gmail.com bash vps-tunnel-ubuntu.sh
   ```

   It installs WireGuard (and nginx/certbot only if missing), creates the tunnel `itilms0` (VPS `10.8.0.1` ⇄ app server `10.8.0.2`), forwards LiveKit media (7881/tcp, 7882/udp) into the tunnel, adds one nginx site, gets a Let's Encrypt certificate under its own name, and writes `/root/itilms-pc-tunnel.conf`. It never removes other sites, never restarts nginx, and never switches a firewall on.

   If it stops with "Another instance of Certbot is already running", see section 9.

6. Copy the tunnel file to the app server, then delete it from the VPS. It holds a private key: **never `cat` it or paste it anywhere.** From the Ubuntu server:

   ```bash
   scp root@187.127.145.63:/root/itilms-pc-tunnel.conf /root/itilms-pc-tunnel.conf
   ```

   ```bash
   ssh root@187.127.145.63 'shred -u /root/itilms-pc-tunnel.conf'
   ```

   (A direct server-to-server copy needs SSH access between them; otherwise `scp` it to your PC and on to the Ubuntu server, then delete the PC copy too.)

## 3. Ubuntu: get the code

The code has to be on the Ubuntu server.

```bash
git clone https://github.com/WhiteShadow15/ITLMS.git itilms
```

```bash
cd itilms && git checkout feat/harshal
```

Private repository: use a token or deploy key on the server.

## 4. Ubuntu: run the installer in tunnel mode

No provider firewall change is needed on this server: it only dials out.

```bash
sudo PUBLIC_HOST=sprintit.in TUNNEL_CONF=/root/itilms-pc-tunnel.conf bash deploy/scripts/setup-ubuntu.sh
```

It takes 15 to 30 minutes. In order, it:
1. installs Docker, JDK 21, Maven, nginx and WireGuard; adds swap if memory is low;
2. brings up the tunnel and checks the VPS answers at `10.8.0.1`;
3. creates `deploy/docker/.env` with random secrets, the public URLs, and LiveKit bound to the tunnel address;
4. builds every jar, then builds and starts the Docker stack and waits until every container is healthy;
5. puts nginx on the tunnel address `10.8.0.2:8081` only (`/`, `/api`, `/livekit`);
6. runs checks (web app, gateway health, an admin login, the egress container, and `https://sprintit.in/` through the VPS);
7. prints the address and the admin password and saves them to `/root/itilms-credentials.txt` (root only).

Useful options (put them before `bash`): `WITH_PISTON=0` skips the optional Piston code runner and saves about 1 GB of RAM. Add `--skip-build` at the end to reuse existing jars on a re-run. The script is safe to run again; it only fills in what is missing.

Delete the tunnel file now (WireGuard keeps its own copy):

```bash
shred -u /root/itilms-pc-tunnel.conf
```

## 5. Verify

**Ubuntu**: the tunnel and the local stack.

```bash
sudo wg show itilms
```

A recent "latest handshake" means the tunnel is up.

```bash
docker compose -f deploy/docker/docker-compose.yml ps
```

**VPS**: the tunnel from the other side, and the app through it.

```bash
sudo wg show itilms0
```

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://10.8.0.2:8081/
```

Both should show a handshake and `200`.

**PC** (or any machine): the public address.

```bash
curl -sI https://sprintit.in/ | head -1
```

Open `https://sprintit.in`, sign in as the admin with the email and password the installer printed.

## 6. Test live-class video

Media takes a different path (UDP) from the web page, so test it separately: from a phone on mobile data (Wi-Fi off), join a live class started on another device, with camera and mic on. If it hangs on "connecting", check that the VPS provider's firewall allows **7881/TCP and 7882/UDP**, and that the VPS shows a handshake (step 5).

## 7. Before real users arrive

1. **Admin password:** sign in and change it.
2. **Captcha** (human check on the public login). Add Cloudflare Turnstile keys to `deploy/docker/.env` on the Ubuntu server:

   ```
   CAPTCHA_ENABLED=true
   CAPTCHA_SITE_KEY=<site key>
   CAPTCHA_SECRET=<secret key>
   ```

   then apply:

   ```bash
   docker compose -f deploy/docker/docker-compose.yml up -d
   ```

3. **Email:** replace the Mailpit settings (`MAIL_HOST`, `MAIL_PORT`, `MAIL_USERNAME`, `MAIL_PASSWORD`, `MAIL_FROM`, ...) in `.env` with a real SMTP provider, then run the same `up -d`. Details: section 5 of [07-deployment-guide.md](07-deployment-guide.md).
4. **Backups:** a daily database backup, with an off-server copy if you can:

   ```bash
   mkdir -p ~/backups
   ```

   ```bash
   (crontab -l 2>/dev/null; echo "30 2 * * * $PWD/deploy/scripts/backup-databases.sh >> $HOME/backups/cron.log 2>&1") | crontab -
   ```

5. **Lock down the Ubuntu server** (nothing public listens there anyway): allow SSH and the tunnel, then switch the firewall on. Confirm you can still SSH in from a second window before closing the first.

   ```bash
   sudo ufw allow 22/tcp && sudo ufw allow in on itilms && sudo ufw --force enable
   ```

## 8. Day-to-day

| Task | Command (on the Ubuntu server, in the repo folder) |
|---|---|
| Status | `docker compose -f deploy/docker/docker-compose.yml ps` |
| Logs of one service | `docker compose -f deploy/docker/docker-compose.yml logs -f --tail 100 identity-service` |
| Restart one service | `docker compose -f deploy/docker/docker-compose.yml restart identity-service` |
| Update to the latest code | `git pull` then `sudo PUBLIC_HOST=sprintit.in TUNNEL_CONF=/root/itilms-pc-tunnel.conf bash deploy/scripts/setup-ubuntu.sh` (needs the tunnel file again; or only: `mvn -B -ntp -DskipTests clean package` then `docker compose -f deploy/docker/docker-compose.yml up -d --build`) |
| After a reboot | Nothing: Docker, WireGuard and nginx start on their own, in that order |
| Certificate renewal | Automatic, on the VPS. Check: `sudo certbot certificates` |

Do not run a Maven build and a Docker build at the same time on a small server, and keep at least 2 GB of RAM free.

## 9. Troubleshooting

| Symptom | Cause and fix |
|---|---|
| VPS script: `resolves to ... but this server is ...` | The A record is wrong or not spread yet. Re-check section 1, wait, re-run (or `SKIP_DNS_CHECK=1` if you are sure) |
| VPS script: "Another instance of Certbot is already running" | A renewal or an old certbot holds the lock. `ps -eo pid,etime,cmd \| grep -i [c]ertbot`; wait for it, kill it only if it is stuck, then re-run the same command |
| Certificate saved as `...-0001` or nginx serves an old certificate | An older certificate for the same name exists. The script now names its own (`itilms-<domain>`); use the latest script |
| Site shows `502 Bad Gateway` | Tunnel down or the app is not running. VPS: `sudo wg show itilms0` (handshake?), `curl http://10.8.0.2:8081/`. Ubuntu: `sudo wg show itilms`, `docker compose ... ps` |
| No handshake on either side | UDP 51820 blocked (provider firewall or ufw on the VPS), wrong endpoint, or two machines using the same tunnel file at once. Only one machine may use it |
| Installer: "The VPS does not answer at 10.8.0.1" | Same as the row above |
| Installer: `TUNNEL_CONF ... must use the tunnel address 10.8.0.2` | Wrong file. Use the one written by `vps-tunnel-ubuntu.sh` |
| Login returns 400 | The body field is `identifier`, not `email` |
| `livekit-egress` restarting | Fixed in the compose file (`EGRESS_CONFIG_BODY`). Pull the latest code and `up -d` |
| Live-class video never connects | Provider firewall on the VPS: 7881/TCP and 7882/UDP. VPS handshake present? |
| Out of memory / containers killed | Needs about 6 GB free. Use `WITH_PISTON=0`, add swap, or a bigger server |
| Windows: "running scripts is disabled" | Only for the Windows script: `powershell -NoProfile -ExecutionPolicy Bypass -File <script> ...` |

## 10. Undo

**Ubuntu**: stop the app and the tunnel (data is lost with `-v`).

```bash
docker compose -f deploy/docker/docker-compose.yml down
```

```bash
sudo systemctl disable --now wg-quick@itilms && sudo rm /etc/wireguard/itilms.conf /etc/nginx/sites-enabled/itilms-tunnel /etc/nginx/sites-available/itilms-tunnel && sudo systemctl reload nginx
```

**VPS**: remove what the script added; other sites are untouched.

```bash
sudo systemctl disable --now wg-quick@itilms0 && sudo rm /etc/wireguard/itilms0.conf
```

```bash
sudo rm /etc/nginx/sites-enabled/itilms-front /etc/nginx/sites-available/itilms-front && sudo systemctl reload nginx
```

## 11. Other layouts

- The app on a **Windows computer** behind the same VPS: [41-vps-tunnel.md](41-vps-tunnel.md) (`windows-tunnel.ps1`).
- The app on a **public Ubuntu server with its own domain and certificate**, no VPS: run `setup-ubuntu.sh` without `TUNNEL_CONF`:

  ```bash
  sudo PUBLIC_HOST=sprintit.in LETSENCRYPT_EMAIL=sarang.gidde03@gmail.com bash deploy/scripts/setup-ubuntu.sh
  ```

  The domain's A record must point at that server, and its provider firewall must allow 22, 80, 443 (TCP), 7881 (TCP) and 7882 (UDP).

## Status of these scripts

`setup-ubuntu.sh` (both modes), `vps-tunnel-ubuntu.sh` and `windows-tunnel.ps1` were syntax-checked, their helpers and generated nginx blocks were tested, and `vps-tunnel-ubuntu.sh` plus `windows-tunnel.ps1` were run end to end (VPS front door and Windows app server, HTTPS, login and tunnel verified). **`setup-ubuntu.sh` has not yet been run on a real Ubuntu server** in either mode: try it on a spare server first and keep a console login open.
