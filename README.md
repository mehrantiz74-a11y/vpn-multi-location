# Psiphon multi-location installer

یک اسکریپت نصب خودکار برای بک‌اند **سایفون چندلوکیشن**، **WARP**، **واچ‌داگ تعویض خودکار آی‌پی** و (اختیاری) اتصال به پنل **3x-ui**.

**راهنمای کامل و گام‌به‌گام به فارسی:** [GUIDE.fa.md](GUIDE.fa.md)

## Quick start

On a fresh Ubuntu 24.04 x86_64 server, as root:

```bash
sudo bash psiphon-multiloc-installer.sh
```

Or non-interactive (11 recommended countries, no x-ui changes):

```bash
sudo bash psiphon-multiloc-installer.sh --all --yes --skip-xui
```

After install, the same tool is at `psiphon-multiloc`:

```bash
sudo psiphon-multiloc status
sudo psiphon-multiloc add CH
sudo loc-watchdog.sh pick de
sudo psiphon-multiloc xui          # optional: auto-create x-ui inbounds/outbounds/routes
```

## What it installs (backend)

| Component | Details |
|---|---|
| Psiphon per country | `psiphon@de` … SOCKS `127.0.0.1:400XX`, HTTP `127.0.0.1:410XX`, protocols OSSH / TLS-OSSH / QUIC-OSSH / SSH |
| WARP | Free wgcf account under `/root/warp`, local SOCKS `127.0.0.1:40100` |
| Watchdog | `/usr/local/sbin/loc-watchdog.sh` every 3 minutes, log `/var/log/loc-watchdog.log` |
| Speed | BBR+fq, `/etc/sysctl.d/99-speed.conf`, 1 GiB swapfile |

This script does **not** install 3x-ui. Point each inbound at the matching local SOCKS port, or use the optional `xui` command.

No panel passwords, UUIDs, or domains are bundled in this script.
