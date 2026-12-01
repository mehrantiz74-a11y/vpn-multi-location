# VPN Multi-Location

نصب خودکار **سایفون چندلوکیشن**، **WARP**، **ربات تعویض خودکار آی‌پی (واچ‌داگ)** و (اختیاری) ساخت خودکار اینباندها در پنل **3x-ui**.

**راهنمای کامل و گام‌به‌گام به فارسی:** [GUIDE.fa.md](GUIDE.fa.md)

## برای نصب دستور زیر را وارد کنید (Install)

On a fresh Ubuntu 24.04 x86_64 server, as root:

```bash
bash <(curl -Ls https://raw.githubusercontent.com/mehrantiz74-a11y/vpn-multi-location/main/install.sh)
```

A numbered menu opens:

```text
========== VPN Multi-Location ==========
 1) Install
 2) Uninstall
 3) Update
 4) All countries (28)
 5) Add one country (show country list, pick one by one)
 6) Recommended 11 countries
 7) Status
 8) Enable CDN with domain (optional)
 9) Exit
========================================
```

After the install, reopen the menu any time with:

```bash
multi
```

## Non-interactive

```bash
multi --all --yes                  # all 28 countries (every Psiphon region)
multi --recommended --yes          # 11 recommended countries
multi --countries DE,NL,US --yes --skip-xui
multi add CH | multi remove JP | multi status | multi update | multi uninstall
multi xui                          # auto-create x-ui inbounds/outbounds/routes
multi cdn cdn.example.ir           # optional: TLS + SNI + ALPN for a CDN domain on x-ui inbounds
multi cdn cdn.example.ir --mux     # all countries through the CDN on ONE port (nginx path routing) + direct TCP inbounds
```

## What it installs

| Component | Details |
|---|---|
| Countries | all 28 Psiphon regions: DE NL US GB FR SE DK IT BE CZ FI CH AT NO PL RO ES IE AU BR CA ID IN JP KR LT RS SG |
| Psiphon per country | `psiphon@de` … SOCKS `127.0.0.1:400XX`, HTTP `127.0.0.1:410XX` |
| WARP | Free wgcf account under `/root/warp`, local SOCKS `127.0.0.1:40100` |
| Auto-IP watchdog | `/usr/local/sbin/loc-watchdog.sh`, runs every 3 minutes, log `/var/log/loc-watchdog.log` |
| Speed | BBR+fq, `/etc/sysctl.d/99-speed.conf`, 1 GiB swapfile |
| `multi` command | reopens the menu (like `x-ui`) |

This script does **not** install 3x-ui. The optional `xui` step creates, per country, an inbound + SOCKS outbound + routing rule in an existing panel.

No panel passwords, UUIDs, or domains are bundled in this script.
