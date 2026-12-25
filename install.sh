#!/bin/bash
# =============================================================================
# VPN Multi-Location  (psiphon-multiloc-installer.sh)
# Psiphon multi-location backend + auto-IP watchdog + optional 3x-ui wiring
#
# نصب سایفون چندلوکیشن، واچ‌داگ تعویض خودکار آی‌پی، بهینه‌سازی سرعت،
# و (اختیاری) ساخت اینباند/خروجی/مسیریابی در پنل 3x-ui
#
# This script sets up the LOCAL BACKEND only by default:
#   - One Psiphon instance per country (SOCKS 127.0.0.1:400XX, HTTP 127.0.0.1:410XX)
#   - A free Cloudflare WARP account (wgcf) exposed as SOCKS 127.0.0.1:40100
#   - loc-watchdog.timer (every 3 minutes) to replace a bad/slow Psiphon server
#   - BBR + larger TCP buffers + 1 GiB swap
#
# It does NOT install 3x-ui / x-ui, and it does not touch a remote panel unless
# YOU opt in to the x-ui automation (menu question, or:  ./script.sh xui).
# After the backend is up, point each xray/x-ui inbound at the matching local
# SOCKS port — or let the optional automation write those three pieces for you.
#
# Requirements: Ubuntu 24.04, root, x86_64.  ~100 MB RAM per country + 250 MB free.
# Idempotent where possible.  No panel passwords, UUIDs, or domains are bundled.
#
# Usage:
#   sudo bash psiphon-multiloc-installer.sh            # interactive numbered menu
#   sudo bash psiphon-multiloc-installer.sh --all --yes       # all 28 countries
#   sudo bash psiphon-multiloc-installer.sh --recommended --yes
#   sudo bash psiphon-multiloc-installer.sh --countries DE,NL,US --yes --skip-xui
#   sudo bash psiphon-multiloc-installer.sh add CH
#   sudo bash psiphon-multiloc-installer.sh remove JP
#   sudo bash psiphon-multiloc-installer.sh status | update | uninstall | pick de | xui
#   sudo bash psiphon-multiloc-installer.sh xui --map 'DE=2083,US=2443' --template-port 443 --yes
#
# After install the script is saved as /usr/local/sbin/psiphon-multiloc and the
# short command  multi  (like x-ui) reopens the menu from anywhere:  multi
# =============================================================================
set -euo pipefail

VERSION="2.1.0"
export LANG="${LANG:-C.UTF-8}"
export LC_ALL="${LC_ALL:-C.UTF-8}"

# Paths (PREFIX is only for dry-run tests on a non-system directory)
PREFIX="${PREFIX:-}"
PSI_DIR="${PREFIX}/opt/psiphon"
CONF_DIR="${PREFIX}/etc/psiphon-multiloc"
LOCFILE="${CONF_DIR}/locations.conf"
WARP_DIR="${PREFIX}/root/warp"
WATCHDOG="${PREFIX}/usr/local/sbin/loc-watchdog.sh"
SYSCTL_FILE="${PREFIX}/etc/sysctl.d/99-speed.conf"
UNIT_DIR="${PREFIX}/etc/systemd/system"
LOGROTATE_FILE="${PREFIX}/etc/logrotate.d/loc-watchdog"
SWAPFILE="${PREFIX}/swapfile"
BACKUP_DIR="${PREFIX}/root/psiphon-multiloc-backups"
XUI_DB="${XUI_DB:-${PREFIX}/etc/x-ui/x-ui.db}"
XUI_PORTS="${CONF_DIR}/xui-ports.conf"
EXAMPLE_JSON="${CONF_DIR}/xray-outbounds.example.json"

# Official public Psiphon remote-server-list parameters (not a secret; used by ConsoleClient).
PSI_PUBKEY='MIICIDANBgkqhkiG9w0BAQEFAAOCAg0AMIICCAKCAgEAt7Ls+/39r+T6zNW7GiVpJfzq/xvL9SBH5rIFnk0RXYEYavax3WS6HOD35eTAqn8AniOwiH+DOkvgSKF2caqk/y1dfq47Pdymtwzp9ikpB1C5OfAysXzBiwVJlCdajBKvBZDerV1cMvRzCKvKwRmvDmHgphQQ7WfXIGbRbmmk6opMBh3roE42KcotLFtqp0RRwLtcBRNtCdsrVsjiI1Lqz/lH+T61sGjSjQ3CHMuZYSQJZo/KrvzgQXpkaCTdbObxHqb6/+i1qaVOfEsvjoiyzTxJADvSytVtcTjijhPEV6XskJVHE1Zgl+7rATr/pDQkw6DPCNBS1+Y6fy7GstZALQXwEDN/qhQI9kWkHijT8ns+i1vGg00Mk/6J75arLhqcodWsdeG/M/moWgqQAnlZAGVtJI1OgeF5fsPpXu4kctOfuZlGjVZXQNW34aOzm8r8S0eVZitPlbhcPiR4gT/aSMz/wd8lZlzZYsje/Jr8u/YtlwjjreZrGRmG8KMOzukV3lLmMppXFMvl4bxv6YFEmIuTsOhbLTwFgh7KYNjodLj/LsqRVfwz31PgWQFTEPICV7GCvgVlPRxnofqKSjgTWI4mxDhBpVcATvaoBl1L/6WLbFvBsoAUBItWwctO2xalKxF5szhGm8lccoc5MZr8kfE0uxMgsxz4er68iCID+rsCAQM='
# Official Psiphon remote-server-list signature key (public, not a secret).
# Do not wrap or break this value.

# RAM budget used before adding each country
PSI_RAM_MB=100
MIN_KEEP_FREE_MB=250
WARP_SOCKS_PORT=40100

# CLI flags
ASSUME_YES=0
SKIP_WARP=0
SKIP_TUNE=0
SKIP_XUI=0
FORCE_RAM=0
WANT_ALL=0
WANT_REC=0
WITH_TCP=1
FORCE_BIN=0
WANT_COUNTRIES=""
XUI_MAP_ARG=""
XUI_TEMPLATE_PORT=""
DRY_RUN=0

# shellcheck disable=SC2034
declare -A CC_NAME_EN CC_NAME_FA CC_FLAG CC_SOCKS CC_HTTP CC_GOOD CC_SUGGESTED

init_catalog() {
  # cc | English | Persian | flag | socks | http | goodMbps | suggested public inbound port
  local cc en fa flag socks http good pub
  while IFS='|' read -r cc en fa flag socks http good pub; do
    [ -z "${cc:-}" ] && continue
    CC_NAME_EN["$cc"]="$en"
    CC_NAME_FA["$cc"]="$fa"
    CC_FLAG["$cc"]="$flag"
    CC_SOCKS["$cc"]="$socks"
    CC_HTTP["$cc"]="$http"
    CC_GOOD["$cc"]="$good"
    CC_SUGGESTED["$cc"]="$pub"
  done <<'CATALOG'
DE|Germany|آلمان|🇩🇪|40001|41001|10|2083
NL|Netherlands|هلند|🇳🇱|40002|41002|10|8443
US|United States|آمریکا|🇺🇸|40003|41003|4|2443
GB|United Kingdom|انگلیس|🇬🇧|40004|41004|8|3443
FR|France|فرانسه|🇫🇷|40005|41005|10|4443
SE|Sweden|سوئد|🇸🇪|40006|41006|15|5443
DK|Denmark|دانمارک|🇩🇰|40007|41007|15|6443
IT|Italy|ایتالیا|🇮🇹|40008|41008|8|7443
BE|Belgium|بلژیک|🇧🇪|40009|41009|8|9443
CZ|Czechia|چک|🇨🇿|40010|41010|8|10443
FI|Finland|فنلاند|🇫🇮|40011|41011|8|11443
CH|Switzerland|سوئیس|🇨🇭|40012|41012|8|12443
AT|Austria|اتریش|🇦🇹|40013|41013|8|13443
NO|Norway|نروژ|🇳🇴|40014|41014|10|14443
PL|Poland|لهستان|🇵🇱|40015|41015|8|15443
RO|Romania|رومانی|🇷🇴|40016|41016|8|16443
ES|Spain|اسپانیا|🇪🇸|40017|41017|8|17443
IE|Ireland|ایرلند|🇮🇪|40018|41018|8|18443
AU|Australia|استرالیا|🇦🇺|40019|41019|1|19443
BR|Brazil|برزیل|🇧🇷|40020|41020|2|20443
CA|Canada|کانادا|🇨🇦|40021|41021|3|21443
ID|Indonesia|اندونزی|🇮🇩|40022|41022|1|22443
IN|India|هند|🇮🇳|40023|41023|1|23443
JP|Japan|ژاپن|🇯🇵|40024|41024|1|25443
KR|South Korea|کره جنوبی|🇰🇷|40025|41025|1|26443
LT|Lithuania|لیتوانی|🇱🇹|40026|41026|6|27443
RS|Serbia|صربستان|🇷🇸|40027|41027|6|28443
SG|Singapore|سنگاپور|🇸🇬|40028|41028|1|29443
CATALOG
  # Recommended default set (the 11 that were proven useful).
  RECOMMENDED=(DE NL US GB FR SE DK IT BE CZ FI)
  # Every other Psiphon egress region (Psiphon's live list, checked Dec 2026: 28 regions).
  # Far regions (AU BR ID IN JP KR SG) have high latency from Europe, so their speed
  # thresholds are low; KR is sometimes missing from Psiphon's list (the watchdog backs off).
  MORE=(CH AT NO PL RO ES IE AU BR CA ID IN JP KR LT RS SG)
}

log()  { printf '%s\n' "$*"; }
ok()   { printf '[OK] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
die()  { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

need_root() {
  if [ -n "$PREFIX" ]; then
    return 0
  fi
  [ "$(id -u)" -eq 0 ] || die "Run as root. / با کاربر ریشه اجرا کنید:  sudo multi"
}

is_systemd() {
  [ -z "$PREFIX" ] && command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]
}

confirm() {
  local q=$1
  if [ "$ASSUME_YES" = 1 ]; then
    return 0
  fi
  if [ ! -t 0 ]; then
    die "No TTY and --yes was not given. / ورودی تعاملی نیست؛ --yes بگذارید."
  fi
  local a
  read -r -p "$q [y/N] " a || true
  case "$a" in
    y|Y|yes|YES|ب|بله) return 0 ;;
    *) return 1 ;;
  esac
}

mem_available_mb() {
  if [ -r /proc/meminfo ]; then
    awk '/MemAvailable:/ {print int($2/1024)}' /proc/meminfo
  else
    echo 0
  fi
}

installed_count() {
  if [ -f "$LOCFILE" ]; then
    grep -cE '^[a-z]{2}[[:space:]]' "$LOCFILE" 2>/dev/null || echo 0
  else
    echo 0
  fi
}

ram_can_add() {
  local avail need
  avail=$(mem_available_mb)
  need=$((PSI_RAM_MB + MIN_KEEP_FREE_MB))
  if [ "$FORCE_RAM" = 1 ]; then
    return 0
  fi
  if [ "$avail" -lt "$need" ]; then
    warn "RAM: ${avail} MB available, need ~${PSI_RAM_MB} MB + ${MIN_KEEP_FREE_MB} MB free (have ${avail} MB)."
    warn "رم کافی نیست. آزاد: ${avail} مگابایت. برای هر کشور حدود ${PSI_RAM_MB} مگابایت به‌علاوه ${MIN_KEEP_FREE_MB} مگابایت حاشیه لازم است."
    return 1
  fi
  return 0
}

normalize_cc() {
  echo "$1" | tr '[:lower:]' '[:upper:]' | tr -d '[:space:]'
}

cc_lower() {
  echo "$1" | tr '[:upper:]' '[:lower:]'
}

valid_cc() {
  echo "$1" | grep -qE '^[A-Z]{2}$'
}

label_cc() {
  local cc=$1
  local flag=${CC_FLAG[$cc]:-}
  local en=${CC_NAME_EN[$cc]:-$cc}
  local fa=${CC_NAME_FA[$cc]:-}
  if [ -n "$fa" ]; then
    printf '%s %s (%s)' "$flag" "$en" "$fa"
  else
    printf '%s' "$en"
  fi
}

# Allocate a stable SOCKS/HTTP port for a country code.
ensure_ports_for() {
  local cc=$1 name s h g
  name=$(cc_lower "$cc")
  # Prefer ports already recorded for this country (idempotent re-runs).
  if [ -f "$LOCFILE" ]; then
    s=$(awk -v n="$name" 'NF && $1 !~ /^#/ && $1==n {print $2; exit}' "$LOCFILE" || true)
    h=$(awk -v n="$name" 'NF && $1 !~ /^#/ && $1==n {print $3; exit}' "$LOCFILE" || true)
    g=$(awk -v n="$name" 'NF && $1 !~ /^#/ && $1==n {print $5; exit}' "$LOCFILE" || true)
    if [ -n "${s:-}" ]; then
      CC_SOCKS["$cc"]=$s
      CC_HTTP["$cc"]=${h:-$((s+1000))}
      CC_GOOD["$cc"]=${g:-${CC_GOOD[$cc]:-8}}
      CC_NAME_EN["$cc"]=${CC_NAME_EN[$cc]:-$cc}
      CC_FLAG["$cc"]=${CC_FLAG[$cc]:-}
      return 0
    fi
  fi
  local used
  used="$(awk 'NF && $1 !~ /^#/ {print $2; print $3}' "$LOCFILE" 2>/dev/null || true)"
  used="$used $WARP_SOCKS_PORT"
  if [ -n "${CC_SOCKS[$cc]:-}" ]; then
    # catalog ports, unless an older install already gave them to another country
    if ! echo "$used" | grep -qw -e "${CC_SOCKS[$cc]}" -e "${CC_HTTP[$cc]}"; then
      return 0
    fi
    warn "Catalog port ${CC_SOCKS[$cc]} for $cc is already used here; picking a free one."
  fi
  # free pair after the catalog range (40001-40028 / 41001-41028)
  local s=40029 h=41029
  while echo "$used" | grep -qw -e "$s" -e "$h" || [ "$s" = "$WARP_SOCKS_PORT" ]; do
    s=$((s + 1))
    h=$((h + 1))
  done
  CC_SOCKS["$cc"]=$s
  CC_HTTP["$cc"]=$h
  CC_GOOD["$cc"]=${CC_GOOD[$cc]:-8}
  CC_NAME_EN["$cc"]=${CC_NAME_EN[$cc]:-$cc}
  CC_FLAG["$cc"]=${CC_FLAG[$cc]:-}
  # suggested public port outside the catalog's (2083, 2443..29443) and below 32768
  if [ -z "${CC_SUGGESTED[$cc]:-}" ]; then
    CC_SUGGESTED["$cc"]=$((30443 + (s - 40029) * 100))
  fi
}

locfile_has() {
  local name
  name=$(cc_lower "$1")
  [ -f "$LOCFILE" ] && awk -v n="$name" 'NF && $1 !~ /^#/ && $1==n {found=1} END{exit !found}' "$LOCFILE"
}

write_loc_line() {
  local cc=$1 name socks http good
  name=$(cc_lower "$cc")
  socks=${CC_SOCKS[$cc]}
  http=${CC_HTTP[$cc]}
  good=${CC_GOOD[$cc]:-8}
  mkdir -p "$CONF_DIR"
  touch "$LOCFILE"
  if locfile_has "$cc"; then
    local tmp
    tmp=$(mktemp)
    awk -v n="$name" -v s="$socks" -v h="$http" -v c="$cc" -v g="$good" '
      NF && $1 !~ /^#/ && $1==n { $0=n" "s" "h" "c" "g; }
      { print }
    ' "$LOCFILE" > "$tmp"
    mv "$tmp" "$LOCFILE"
  else
    printf '%s %s %s %s %s\n' "$name" "$socks" "$http" "$cc" "$good" >> "$LOCFILE"
  fi
}

remove_loc_line() {
  local name tmp
  name=$(cc_lower "$1")
  [ -f "$LOCFILE" ] || return 0
  tmp=$(mktemp)
  awk -v n="$name" 'NF && $1 !~ /^#/ && $1==n { next } { print }' "$LOCFILE" > "$tmp"
  mv "$tmp" "$LOCFILE"
}

list_installed_ccs() {
  if [ ! -f "$LOCFILE" ]; then
    return 0
  fi
  awk 'NF && $1 !~ /^#/ {print toupper($4 ? $4 : $1)}' "$LOCFILE"
}

detect_arch() {
  local m
  m=$(uname -m)
  case "$m" in
    x86_64|amd64) echo amd64 ;;
    *) die "Unsupported architecture: $m (this installer needs x86_64). / این اسکریپت فقط روی x86_64 کار می‌کند." ;;
  esac
}

download() {
  # download <url> <dest>
  local url=$1 dest=$2
  mkdir -p "$(dirname "$dest")"
  if command -v curl >/dev/null 2>&1; then
    curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 -o "$dest" "$url"
  else
    wget -q -O "$dest" "$url"
  fi
}

is_elf() {
  [ -f "$1" ] && [ "$(head -c 4 "$1" 2>/dev/null | tr -d '\0')" = $'\x7fELF' ]
}

apt_install() {
  if [ -n "$PREFIX" ] || [ "$DRY_RUN" = 1 ]; then
    return 0
  fi
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq curl ca-certificates python3 unzip iproute2 gawk coreutils procps sqlite3 >/dev/null
}

# ---------------------------------------------------------------------------
# Speed tuning (BBR + fq + 16 MB TCP buffers) and a 1 GiB swapfile
# ---------------------------------------------------------------------------
install_tune() {
  if [ "$SKIP_TUNE" = 1 ]; then
    return 0
  fi
  log "Applying TCP/BBR speed tuning... / در حال اعمال بهینه‌سازی سرعت..."
  mkdir -p "$(dirname "$SYSCTL_FILE")"
  cat > "$SYSCTL_FILE" <<'SYS'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 131072 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.core.somaxconn = 4096
net.core.netdev_max_backlog = 16384
net.ipv4.tcp_notsent_lowat = 131072
net.ipv4.ip_local_port_range = 10240 65535
SYS
  if [ -z "$PREFIX" ]; then
    modprobe tcp_bbr 2>/dev/null || true
    sysctl -p "$SYSCTL_FILE" >/dev/null || sysctl --system >/dev/null || true
    if ! sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null | grep -q bbr; then
      warn "BBR could not be enabled (kernel may lack it). / BBR فعال نشد."
    else
      ok "BBR + fq + 16MB TCP buffers applied. / بهینه‌سازی TCP اعمال شد."
    fi
  fi

  # 1 GiB swapfile (skip if at least 1 GiB swap already exists)
  local swap_kb
  swap_kb=$(awk '/SwapTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)
  if [ "${swap_kb:-0}" -ge 1048576 ]; then
    ok "Swap already present (>= 1 GiB). / سواپ از قبل وجود دارد."
    return 0
  fi
  if [ -n "$PREFIX" ]; then
    return 0
  fi
  log "Creating 1 GiB swapfile... / در حال ساخت فایل سواپ ۱ گیگابایتی..."
  if [ ! -f "$SWAPFILE" ]; then
    if ! fallocate -l 1G "$SWAPFILE" 2>/dev/null; then
      dd if=/dev/zero of="$SWAPFILE" bs=1M count=1024 status=none
    fi
    chmod 600 "$SWAPFILE"
    mkswap "$SWAPFILE" >/dev/null
  fi
  swapon "$SWAPFILE" 2>/dev/null || true
  if ! grep -qE '^/swapfile[[:space:]]' /etc/fstab 2>/dev/null; then
    echo '/swapfile none swap sw 0 0' >> /etc/fstab
  fi
  ok "1 GiB swap is ready. / سواپ ۱ گیگابایتی آماده است."
}

# ---------------------------------------------------------------------------
# Psiphon binary + systemd template  psiphon@<cc>.service
# ---------------------------------------------------------------------------
install_psiphon_binary() {
  mkdir -p "$PSI_DIR"
  local dest="$PSI_DIR/psiphon-tunnel-core"
  if [ -n "$PREFIX" ]; then
    # dry-run: do not download a 10MB binary; leave a marker, then still write the unit
    if [ ! -e "$dest" ]; then
      printf 'dry-run-placeholder\n' > "$dest"
      chmod 755 "$dest"
    fi
  elif [ "$FORCE_BIN" != 1 ] && is_elf "$dest"; then
    ok "Psiphon binary already present. / باینری سایفون از قبل موجود است."
  else
    log "Downloading official Psiphon ConsoleClient (x86_64)... / در حال دانلود سایفون..."
    local url='https://github.com/Psiphon-Labs/psiphon-tunnel-core-binaries/raw/master/linux/psiphon-tunnel-core-x86_64'
    local alt='https://raw.githubusercontent.com/Psiphon-Labs/psiphon-tunnel-core-binaries/master/linux/psiphon-tunnel-core-x86_64'
    # download to a temp name first: a running binary cannot be overwritten in place
    if ! download "$url" "$dest.new"; then
      download "$alt" "$dest.new" || die "Failed to download psiphon-tunnel-core. Check GitHub access."
    fi
    chmod 755 "$dest.new"
    is_elf "$dest.new" || die "Downloaded Psiphon binary is not a valid ELF file."
    mv -f "$dest.new" "$dest"
    ok "Psiphon binary installed to $dest"
  fi

  if [ -z "$PREFIX" ]; then
    if ! id -u psiphon >/dev/null 2>&1; then
      useradd --system --home "$PSI_DIR" --shell /usr/sbin/nologin psiphon
    fi
    chown -R psiphon:psiphon "$PSI_DIR"
    # keep the binary root-owned, world-executable
    chown root:root "$dest"
    chmod 755 "$dest"
  fi

  mkdir -p "$UNIT_DIR"
  cat > "$UNIT_DIR/psiphon@.service" <<'UNIT'
[Unit]
Description=Psiphon tunnel egress %i
After=network-online.target
Wants=network-online.target

[Service]
User=psiphon
Group=psiphon
WorkingDirectory=/opt/psiphon/%i
ExecStart=/opt/psiphon/psiphon-tunnel-core -config /opt/psiphon/%i/psiphon.config
Restart=always
RestartSec=5
Environment=GOMEMLIMIT=60MiB
Environment=GOGC=50
MemoryMax=150M
NoNewPrivileges=true
StandardOutput=null
StandardError=journal

[Install]
WantedBy=multi-user.target
UNIT
  if is_systemd; then
    systemctl daemon-reload
  fi
  ok "systemd template psiphon@.service is in place."
}

write_psiphon_config() {
  local cc=$1 name socks http dir
  name=$(cc_lower "$cc")
  socks=${CC_SOCKS[$cc]}
  http=${CC_HTTP[$cc]}
  dir="$PSI_DIR/$name"
  mkdir -p "$dir"
  cat > "$dir/psiphon.config" <<EOF
{
  "LocalSocksProxyPort": ${socks},
  "LocalHttpProxyPort": ${http},
  "ListenInterface": "lo",
  "EgressRegion": "${cc}",
  "DataRootDirectory": "/opt/psiphon/${name}",
  "PropagationChannelId": "FFFFFFFFFFFFFFFF",
  "SponsorId": "FFFFFFFFFFFFFFFF",
  "RemoteServerListDownloadFilename": "remote_server_list",
  "RemoteServerListSignaturePublicKey": "${PSI_PUBKEY}",
  "RemoteServerListUrl": "https://s3.amazonaws.com//psiphon/web/mjr4-p23r-puwl/server_list_compressed",
  "UseIndistinguishableTLS": true,
  "EmitDiagnosticNotices": false,
  "LimitTunnelProtocols": ["OSSH", "TLS-OSSH", "QUIC-OSSH", "SSH"]
}
EOF
  if [ -z "$PREFIX" ] && id -u psiphon >/dev/null 2>&1; then
    # DataRootDirectory inside the config is the real path even when PREFIX is set
    # for production. Ownership:
    chown -R psiphon:psiphon "$dir"
  fi
}

start_psiphon_unit() {
  local name
  name=$(cc_lower "$1")
  if is_systemd; then
    systemctl enable --now "psiphon@${name}" >/dev/null
  fi
}

stop_psiphon_unit() {
  local name
  name=$(cc_lower "$1")
  if is_systemd; then
    systemctl disable --now "psiphon@${name}" >/dev/null 2>&1 || true
  fi
}

add_country() {
  local cc
  cc=$(normalize_cc "$1")
  valid_cc "$cc" || die "Invalid country code: $1 (use two letters, e.g. DE)."
  ensure_ports_for "$cc"
  if locfile_has "$cc"; then
    ok "$(label_cc "$cc") is already installed (SOCKS ${CC_SOCKS[$cc]}). / از قبل نصب است."
    return 0
  fi
  if ! ram_can_add; then
    if [ "$ASSUME_YES" = 1 ] && [ "$FORCE_RAM" != 1 ]; then
      warn "Skipping $cc due to low RAM (use --force-ram to override)."
      return 1
    fi
    if ! confirm "Add $cc anyway? / $cc با رم کم اضافه شود؟"; then
      warn "Skipped $cc."
      return 1
    fi
  fi
  log "Adding $(label_cc "$cc")  SOCKS 127.0.0.1:${CC_SOCKS[$cc]}  HTTP 127.0.0.1:${CC_HTTP[$cc]}"
  write_psiphon_config "$cc"
  write_loc_line "$cc"
  start_psiphon_unit "$cc"
  ok "Psiphon $cc is configured."
}

remove_country() {
  local cc name
  cc=$(normalize_cc "$1")
  name=$(cc_lower "$cc")
  locfile_has "$cc" || die "$cc is not installed. / این کشور نصب نیست."
  stop_psiphon_unit "$cc"
  remove_loc_line "$cc"
  # keep the data dir so a later re-add can reuse the cached server list
  ok "Removed $cc (data kept in $PSI_DIR/$name). / کشور حذف شد؛ داده روی دیسک ماند."
}

# ---------------------------------------------------------------------------
# WARP (wgcf free account) + local SOCKS 127.0.0.1:40100 via a tiny xray
# ---------------------------------------------------------------------------
github_latest_tag() {
  # github_latest_tag owner/repo
  local repo=$1 tag
  tag=$(curl -fsSL "https://api.github.com/repos/${repo}/releases/latest" \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get("tag_name",""))' 2>/dev/null || true)
  echo "$tag"
}

install_warp() {
  if [ "$SKIP_WARP" = 1 ]; then
    warn "Skipping WARP (--skip-warp)."
    return 0
  fi
  mkdir -p "$WARP_DIR"
  chmod 700 "$WARP_DIR" 2>/dev/null || true

  if [ -n "$PREFIX" ]; then
    # dry-run: write a stub config so the rest of the script can reference ports
    cat > "$WARP_DIR/xray.json" <<EOF
{"log":{"loglevel":"warning"},"inbounds":[{"tag":"wd-warp","listen":"127.0.0.1","port":${WARP_SOCKS_PORT},"protocol":"socks","settings":{"auth":"noauth","udp":false}}],"outbounds":[{"tag":"warp","protocol":"freedom"}]}
EOF
    ok "WARP dry-run placeholder written."
    return 0
  fi

  # If 40100 is already taken (e.g. x-ui itself hosts wd-warp), do not fight it.
  if ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE '[:.]40100$'; then
    warn "Port 127.0.0.1:40100 is already in use — not starting warp-socks."
    warn "پورت ۴۰۱۰۰ مشغول است؛ احتمالاً خود پنل x-ui تست WARP را دارد. از همان استفاده می‌شود."
    SKIP_WARP_SOCKS=1
    # still make sure wgcf exists for the watchdog re-register path
  fi

  local wgcf="$WARP_DIR/wgcf"
  if [ ! -x "$wgcf" ]; then
    log "Downloading wgcf... / در حال دانلود wgcf..."
    local ver url
    ver=$(github_latest_tag ViRb3/wgcf)
    ver=${ver#v}
    ver=${ver:-2.3.1}
    url="https://github.com/ViRb3/wgcf/releases/download/v${ver}/wgcf_${ver}_linux_amd64"
    download "$url" "$wgcf" || die "Failed to download wgcf."
    chmod 755 "$wgcf"
    is_elf "$wgcf" || die "wgcf is not a valid ELF file."
  fi

  if [ ! -f "$WARP_DIR/wgcf-account.toml" ]; then
    log "Registering a free WARP account (wgcf)... / در حال ساخت اکانت رایگان WARP..."
    (
      cd "$WARP_DIR"
      ./wgcf register --accept-tos
      ./wgcf generate
    ) || die "wgcf register/generate failed."
    chmod 600 "$WARP_DIR"/wgcf-account.toml "$WARP_DIR"/wgcf-profile.conf 2>/dev/null || true
    ok "WARP account created under $WARP_DIR"
  else
    if [ ! -f "$WARP_DIR/wgcf-profile.conf" ]; then
      (cd "$WARP_DIR" && ./wgcf generate) || die "wgcf generate failed."
    fi
    ok "Reusing existing WARP account in $WARP_DIR"
  fi

  # Fetch client_id (reserved) from the Cloudflare API — needed by xray-core.
  local id tok
  id=$(grep device_id "$WARP_DIR/wgcf-account.toml" | cut -d"'" -f2 || true)
  tok=$(grep access_token "$WARP_DIR/wgcf-account.toml" | cut -d"'" -f2 || true)
  if [ -n "$id" ] && [ -n "$tok" ]; then
    curl -fsS -m 20 -H "Authorization: Bearer $tok" -H 'CF-Client-Version: a-6.30-3596' \
      "https://api.cloudflareclient.com/v0a4005/reg/$id" > "$WARP_DIR/reg.json" || true
    chmod 600 "$WARP_DIR/reg.json" 2>/dev/null || true
  fi

  # xray-core (kept under /root/warp so it never clashes with x-ui's own binary)
  if [ ! -x "$WARP_DIR/xray" ]; then
    log "Downloading Xray-core for the local WARP SOCKS... / در حال دانلود Xray برای پورت WARP..."
    local zip=$WARP_DIR/xray.zip
    download "https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-64.zip" "$zip" \
      || die "Failed to download Xray-core."
    unzip -o -q "$zip" xray -d "$WARP_DIR"
    rm -f "$zip"
    chmod 755 "$WARP_DIR/xray"
    is_elf "$WARP_DIR/xray" || die "Xray-core is not a valid ELF file."
  fi

  python3 - "$WARP_DIR" "$WARP_SOCKS_PORT" <<'PY'
import json, os, re, sys, base64
d = sys.argv[1]
port = int(sys.argv[2])
prof = open(os.path.join(d, "wgcf-profile.conf")).read()
priv = re.search(r"PrivateKey = (\S+)", prof).group(1)
pub  = re.search(r"PublicKey = (\S+)", prof).group(1)
addr = [a.strip() for a in re.search(r"Address = (.+)", prof).group(1).split(",")]
reserved = []
regp = os.path.join(d, "reg.json")
if os.path.isfile(regp):
    try:
        r = json.load(open(regp))
        reserved = list(base64.b64decode(r["config"]["client_id"]))
    except Exception:
        reserved = []
cfg = {
  "log": {"loglevel": "warning"},
  "inbounds": [{
    "tag": "wd-warp",
    "listen": "127.0.0.1",
    "port": port,
    "protocol": "socks",
    "settings": {"auth": "noauth", "udp": False}
  }],
  "outbounds": [{
    "tag": "warp",
    "protocol": "wireguard",
    "settings": {
      "secretKey": priv,
      "address": addr,
      "mtu": 1280,
      "reserved": reserved,
      "domainStrategy": "ForceIPv4",
      "noKernelTun": True,
      "peers": [{
        "publicKey": pub,
        "endpoint": "162.159.192.1:2408",
        "allowedIPs": ["0.0.0.0/0", "::/0"],
        "keepAlive": 25
      }]
    }
  }]
}
json.dump(cfg, open(os.path.join(d, "xray.json"), "w"), indent=2)
os.chmod(os.path.join(d, "xray.json"), 0o600)
print("warp xray.json written")
PY

  cat > "$UNIT_DIR/warp-socks.service" <<UNIT
[Unit]
Description=Local SOCKS inbound for Cloudflare WARP
After=network-online.target
Wants=network-online.target

[Service]
WorkingDirectory=/root/warp
ExecStart=/root/warp/xray run -c /root/warp/xray.json
Restart=always
RestartSec=5
MemoryMax=80M
NoNewPrivileges=true
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
UNIT

  if [ "${SKIP_WARP_SOCKS:-0}" != 1 ] && is_systemd; then
    systemctl daemon-reload
    systemctl enable --now warp-socks.service >/dev/null
    ok "WARP local SOCKS is listening on 127.0.0.1:${WARP_SOCKS_PORT}"
  else
    ok "WARP account is ready (warp-socks not started; port already in use or skipped)."
  fi
}


# ---------------------------------------------------------------------------
# Auto IP-change watchdog (current fixed logic: no extra post-repair restart)
# ---------------------------------------------------------------------------
install_watchdog() {
  mkdir -p "$(dirname "$WATCHDOG")" "$UNIT_DIR" "$(dirname "$LOGROTATE_FILE")" \
           "${PREFIX}/var/lib/loc-watchdog" "${PREFIX}/var/log"
  # The watchdog is installed as a standalone script so the user can also run
  #   loc-watchdog.sh pick de
  cat > "$WATCHDOG" <<'WATCHDOG'
#!/bin/bash
# Location watchdog for Psiphon exits + WARP
# Installed by psiphon-multiloc-installer.sh
# Runs from loc-watchdog.timer every 3 minutes. Log: /var/log/loc-watchdog.log (local time)
#   loc-watchdog.sh pick de     -> pick a new (faster) server for one country now
set -u
LOG=/var/log/loc-watchdog.log
ST=/var/lib/loc-watchdog; mkdir -p "$ST"
LOCFILE=/etc/psiphon-multiloc/locations.conf
# name:socksport:country:goodMbps (read from locations.conf, so every installed country is watched)
LOCS=""
if [ -f "$LOCFILE" ]; then
  while read -r n p _h cc gm _rest; do
    case "${n:-}" in ''|\#*) continue ;; esac
    case "${p:-}" in ''|*[!0-9]*) continue ;; esac
    case "${gm:-}" in ''|*[!0-9]*) gm=8 ;; esac
    [ "$gm" -lt 1 ] && gm=1
    LOCS="${LOCS}${n}:${p}:${cc:-$n}:${gm} "
  done < "$LOCFILE"
fi
WARP_PORT=40100
MIN_BPS=${MIN_BPS:-375000}        # 3 Mbps: WARP "slow" log line only
SPEED_EVERY=3                      # each country gets a speed test every 3rd run (~9 min), staggered
LOW_TO_HEAL=3                      # this many low speed tests in a row -> look for a faster server
FAILS_TO_HEAL=2                    # this many failed connectivity checks in a row (~6 min) -> new server
COOLDOWN=360                       # min seconds between two slowness heals of one country
SOFT_BACKOFF=3600                  # after a slowness heal found nothing faster: no slowness heal for 1 h
MAX_HEALS_HOUR=6                   # per country
MAX_HEALS_RUN=4                    # Psiphon heals started (in parallel) per run
ATTEMPTS=3
URL204=https://www.gstatic.com/generate_204
NET_URLS="https://www.gstatic.com/generate_204 https://cp.cloudflare.com/generate_204 http://cp.cloudflare.com/generate_204"
DL='https://speed.cloudflare.com/__down?bytes=2000000'
ENDPOINTS="162.159.192.1:2408 162.159.195.1:2408 188.114.96.1:2408 162.159.192.1:4500"
XUI_DB=/etc/x-ui/x-ui.db
REREG_GAP=21600                    # at most one new WARP account per 6 hours
XUI_RESTART_GAP=3600               # legacy WARP path: restart x-ui at most once per hour

log(){ local l; l="$(date '+%F %T %Z') $*"; echo "$l" >> "$LOG"; [ -t 1 ] && echo "$l"; return 0; }
get(){ local v; v=$(cat "$ST/$1" 2>/dev/null); case "$v" in ''|*[!0-9]*) echo "${2:-0}" ;; *) echo "$v" ;; esac; }
put(){ echo "$2" > "$ST/$1"; }
now=$(date +%s)

exec 9>/run/loc-watchdog.lock
if [ "${1:-}" = pick ]; then
  flock -n 9 || { echo "A check is running; waiting for it to finish..."; flock -w 1200 9 || { echo "still busy, try again later"; exit 1; }; }
else
  flock -n 9 || exit 0
fi
# never interfere with acme.sh renewal (it may stop x-ui to free port 80) or a manual stop
if systemctl cat x-ui.service >/dev/null 2>&1; then
  systemctl is-active -q x-ui || { log "skip: x-ui not active"; exit 0; }
fi
pgrep -f acme.sh >/dev/null && { log "skip: acme.sh running"; exit 0; }

conn(){ # port -> success if a 204 comes back through the SOCKS port (2 tries)
  local c
  c=$(curl -s -m 8 -o /dev/null -w '%{http_code}' --socks5-hostname 127.0.0.1:$1 $URL204)
  [ "$c" = 204 ] || { sleep 2; c=$(curl -s -m 8 -o /dev/null -w '%{http_code}' --socks5-hostname 127.0.0.1:$1 $URL204); }
  [ "$c" = 204 ]
}
speed(){ # port -> bytes/s (0 on error)
  local s; s=$(curl -s -m 20 -o /dev/null -w '%{speed_download}' --socks5-hostname 127.0.0.1:$1 "$DL"); s=${s%.*}
  case "$s" in ''|*[!0-9]*) s=0 ;; esac; echo "$s"
}
net_ok(){ local u; for u in $NET_URLS; do [ "$(curl -s -m 6 -o /dev/null -w '%{http_code}' "$u")" = 204 ] && return 0; done; return 1; }
exitinfo(){ curl -s -m 10 --socks5-hostname 127.0.0.1:$1 'http://ip-api.com/line/?fields=countryCode,query' | tr '\n' ' '; }
cc_ok(){ # port CC -> success if the exit is in CC (ip-api, then Cloudflare as a second opinion)
  local a b
  a=$(curl -s -m 10 --socks5-hostname 127.0.0.1:$1 'http://ip-api.com/line/?fields=countryCode' | head -n1 | tr -dc 'A-Z')
  [ "$a" = "$2" ] && return 0
  b=$(curl -s -m 10 --socks5-hostname 127.0.0.1:$1 https://www.cloudflare.com/cdn-cgi/trace | sed -n 's/^loc=//p' | tr -dc 'A-Z')
  [ "$b" = "$2" ] && return 0
  # both geo services unreachable: cannot tell, do not throw away a working tunnel
  [ -z "$a" ] && [ -z "$b" ] && return 0
  CC_SEEN="ip-api=${a:-?} cloudflare=${b:-?}"; return 1
}
mbps(){ awk -v b=${1:-0} 'BEGIN{printf "%.1f", b*8/1e6}'; }

allow_heal(){ # name kind(hard|soft)  -- also records the heal in the hourly history
  local n=$1 kind=$2 hist
  if [ "$kind" = hard ]; then
    [ "$now" -lt "$(get nexthard_$n)" ] && { log "$n: heal postponed until $(date -d @"$(get nexthard_$n)" '+%T') (earlier heals found no server; the region may be temporarily missing in Psiphon)"; return 1; }
  else
    [ $((now - $(get lastheal_$n))) -lt $COOLDOWN ] && { log "$n: heal skipped (cooldown)"; return 1; }
    [ "$now" -lt "$(get softblock_$n)" ] && { log "$n: slowness heal paused until $(date -d @"$(get softblock_$n)" '+%T') (last search found nothing faster)"; return 1; }
  fi
  hist=$(awk -v t=$((now-3600)) '$1>t' "$ST/heals_$n" 2>/dev/null | wc -l)
  [ "$hist" -ge $MAX_HEALS_HOUR ] && { log "$n: heal skipped (max $MAX_HEALS_HOUR/hour reached)"; return 1; }
  echo $now >> "$ST/heals_$n"; tail -n 50 "$ST/heals_$n" > "$ST/heals_$n.t" && mv "$ST/heals_$n.t" "$ST/heals_$n"
  put "lastheal_$n" $now; return 0
}

heal_psi(){ # name port CC reason goodBps kind(hard|soft|manual)
  # Each attempt: stop, wipe the cached server data, start fresh, verify country + speed.
  # The instance is never restarted again after a good attempt (restarting with the cached
  # datastore could leave some countries, e.g. IT, unable to reconnect).
  local n=$1 p=$2 cc=$3 why=$4 GOOD_BPS=$5 kind=$6 d=/opt/psiphon/$1 ds=/opt/psiphon/$1/ca.psiphon.PsiphonTunnel.tunnel-core/datastore
  local old i ok info s t done=0 floor hf wait_s
  floor=$((GOOD_BPS / 2)); [ "$kind" = manual ] && floor=$((GOOD_BPS / 3))
  old=$(exitinfo $p); log "$n: HEAL start ($why) old exit: ${old:-unreachable}"
  for i in $(seq 1 $ATTEMPTS); do
    systemctl stop psiphon@$n; rm -rf "$ds"; systemctl start psiphon@$n
    ok=0; for t in $(seq 1 18); do sleep 5
      [ "$(curl -s -m 6 -o /dev/null -w '%{http_code}' --socks5-hostname 127.0.0.1:$p $URL204)" = 204 ] && { ok=1; break; }; done
    [ $ok = 1 ] || { log "$n: attempt $i: no tunnel after 90s"; continue; }
    CC_SEEN=""
    cc_ok $p $cc || { log "$n: attempt $i: wrong country ($CC_SEEN)"; continue; }
    s=$(speed $p)
    log "$n: attempt $i: exit $(exitinfo $p)speed $(mbps $s) Mbps"
    if [ "$s" -ge $GOOD_BPS ] || { [ $i = $ATTEMPTS ] && [ "$s" -ge $floor ]; }; then done=1; break; fi
  done
  # stability check: the tunnel must still work 20s later
  if [ $done = 1 ]; then sleep 20
    if conn $p; then
      info=$(exitinfo $p); log "$n: HEAL done, exit now: ${info:-?}"
      put "fails_$n" 0; put "slow_$n" 0; put "hardfail_$n" 0; put "nexthard_$n" 0
    else done=0; fi
  fi
  if [ $done = 0 ]; then
    case "$kind" in
      hard)
        hf=$(( $(get hardfail_$n) + 1 )); put "hardfail_$n" $hf
        case $hf in 1) wait_s=0 ;; 2) wait_s=900 ;; 3) wait_s=1800 ;; *) wait_s=3600 ;; esac
        put "nexthard_$n" $(( $(date +%s) + wait_s ))
        log "$n: HEAL FAILED (no working server in $ATTEMPTS tries, #$hf); next heal in $((wait_s/60)) min (Psiphon keeps retrying by itself meanwhile)" ;;
      soft)
        put "slow_$n" 0; put "softblock_$n" $(( $(date +%s) + SOFT_BACKOFF ))
        log "$n: HEAL found nothing faster; keeping the current server, next slowness heal in $((SOFT_BACKOFF/60)) min" ;;
      *) log "$n: manual pick found no better server in $ATTEMPTS tries" ;;
    esac
  fi
  chown -R psiphon:psiphon $d 2>/dev/null
}

if [ "${1:-}" = pick ]; then  # manual: loc-watchdog.sh pick <name>  -> re-pick best server now
  for e in $LOCS; do IFS=: read -r n p cc gm <<< "$e"; [ "$n" = "${2:-}" ] && { now=$(date +%s); heal_psi $n $p $cc "manual pick" $((gm*125000*3)) manual; exit 0; }; done
  echo "unknown location (use lowercase country code, e.g. de nl us)"; exit 1; fi

run=$(( $(get runcount) + 1 )); put runcount $run

# The server itself offline? Then every exit fails and healing would only make it worse.
if ! net_ok; then log "skip: this server has no direct internet right now (nothing restarted)"; exit 0; fi

# ---- Psiphon exits ----
# 1) connectivity of every country, in parallel (fast even with 28 countries)
read -r -a ARR <<< "$LOCS"; N=${#ARR[@]}
rm -f "$ST"/probe_*
for e in "${ARR[@]}"; do
  IFS=: read -r n p cc gm <<< "$e"
  ( if conn $p; then echo ok; else echo fail; fi > "$ST/probe_$n" ) &
done
wait
# 2) per country: counters, staggered speed tests (one at a time), heal queue.
#    The start position rotates each run so no country waits forever when heals are capped.
QN=(); QP=(); QC=(); QW=(); QG=(); QK=(); nfail=0
for ((j=0; j<N; j++)); do
  o=$(( (j + run) % N )); IFS=: read -r n p cc gm <<< "${ARR[$o]}"; GOOD_BPS=$((gm*125000)); why=""; kind=""
  r=$(cat "$ST/probe_$n" 2>/dev/null); rm -f "$ST/probe_$n"
  if [ "$r" = ok ]; then
    put "fails_$n" 0; put "hardfail_$n" 0; put "nexthard_$n" 0
    if [ $(( (run + o) % SPEED_EVERY )) = 0 ]; then
      s=$(speed $p)
      if [ "$s" -lt $GOOD_BPS ]; then k=$(( $(get slow_$n) + 1 )); put "slow_$n" $k; log "$n: ok but only $(mbps $s) Mbps (< $gm, low #$k)"
        [ $k -ge $LOW_TO_HEAL ] && { why="throughput $(mbps $s) Mbps < $gm for $k checks"; kind=soft; }
      else put "slow_$n" 0; fi
    fi
  else
    nfail=$((nfail + 1))
    f=$(( $(get fails_$n) + 1 )); put "fails_$n" $f
    log "$n: fail (#$f)"
    [ $f -ge $FAILS_TO_HEAL ] && { why="no connectivity x$f"; kind=hard; }
  fi
  if [ -n "$kind" ]; then
    if [ ${#QN[@]} -ge $MAX_HEALS_RUN ]; then log "$n: heal deferred to next run (max $MAX_HEALS_RUN heals per run)"
    elif allow_heal $n $kind; then QN+=("$n"); QP+=("$p"); QC+=("$cc"); QW+=("$why"); QG+=("$GOOD_BPS"); QK+=("$kind"); fi
  fi
done
[ $N -ge 4 ] && [ $nfail -eq $N ] && log "warning: all $N countries failed at once (Psiphon network problem or blocked egress?)"
# 3) heals run in the background, in parallel (each can take a few minutes)
for ((q=0; q<${#QN[@]}; q++)); do
  heal_psi "${QN[$q]}" "${QP[$q]}" "${QC[$q]}" "${QW[$q]}" "${QG[$q]}" "${QK[$q]}" &
done

# ---- WARP (local socks 127.0.0.1:40100) ----
# Preferred: warp-socks.service (standalone xray WireGuard). Fallback: x-ui warp outbound.
has_warp_socks(){ systemctl cat warp-socks.service >/dev/null 2>&1 && systemctl is-enabled --quiet warp-socks.service; }
has_xui_db(){ [ -f "$XUI_DB" ]; }
warp_ok(){ [ "$(curl -s -m 8 -o /dev/null -w '%{http_code}' --socks5-hostname 127.0.0.1:$WARP_PORT $URL204)" = 204 ]; }
warp_restart_local(){ systemctl restart warp-socks; sleep 10; }
xui_restart(){ systemctl restart x-ui; put lastxuirestart $(date +%s); sleep 10; }

set_warp_local(){ # endpoint [newprofile]
python3 - "$@" <<'PY'
import json,sys,re,base64,os
cfg="/root/warp/xray.json"
if not os.path.isfile(cfg):
    sys.exit(1)
d=json.load(open(cfg)); w=[o for o in d['outbounds'] if o.get('tag')=='warp'][0]; st=w['settings']
st['peers'][0]['endpoint']=sys.argv[1]
if len(sys.argv)>2:
    p=open(sys.argv[2]+'/wgcf-profile.conf').read(); r=json.load(open(sys.argv[2]+'/reg.json'))
    st['secretKey']=re.search(r'PrivateKey = (\S+)',p).group(1)
    st['peers'][0]['publicKey']=re.search(r'PublicKey = (\S+)',p).group(1)
    st['address']=[a.strip() for a in re.search(r'Address = (.+)',p).group(1).split(',')]
    st['reserved']=list(base64.b64decode(r['config']['client_id']))
tmp=cfg+'.tmp'; json.dump(d, open(tmp,'w'), indent=2); os.chmod(tmp,0o600); os.replace(tmp,cfg)
PY
}
tpl_set_warp(){ # endpoint [newprofile]  -- writes into x-ui's xrayTemplateConfig (legacy path)
python3 - "$@" <<'PY'
import sqlite3,json,sys,re,os
dbpath='/etc/x-ui/x-ui.db'
if not os.path.isfile(dbpath):
    sys.exit(1)
db=sqlite3.connect(dbpath)
row=db.execute("select value from settings where key='xrayTemplateConfig'").fetchone()
if not row:
    sys.exit(1)
d=json.loads(row[0]); wars=[o for o in d['outbounds'] if o.get('tag')=='warp']
if not wars:
    sys.exit(1)
w=wars[0]; st=w['settings']
# only mutate a native wireguard outbound; a socks-to-40100 outbound is owned by warp-socks
if w.get('protocol')!='wireguard':
    sys.exit(0)
st['peers'][0]['endpoint']=sys.argv[1]
if len(sys.argv)>2:
    p=open(sys.argv[2]+'/wgcf-profile.conf').read(); r=json.load(open(sys.argv[2]+'/reg.json'))
    import base64
    st['secretKey']=re.search(r'PrivateKey = (\S+)',p).group(1)
    st['peers'][0]['publicKey']=re.search(r'PublicKey = (\S+)',p).group(1)
    st['address']=[a.strip() for a in re.search(r'Address = (.+)',p).group(1).split(',')]
    st['reserved']=list(base64.b64decode(r['config']['client_id']))
db.execute("update settings set value=? where key='xrayTemplateConfig'",(json.dumps(d,indent=2),)); db.commit()
PY
}
warp_rereg(){ # prints the new account dir; at most one new account per REREG_GAP
  local last; last=$(get warp_lastrereg)
  [ $(( $(date +%s) - last )) -lt $REREG_GAP ] && { log "warp: new account skipped (one was made less than $((REREG_GAP/3600)) h ago)"; return 1; }
  put warp_lastrereg $(date +%s)
  local D=/root/warp/acct-$(date +%Y%m%d%H%M); mkdir -p $D && cd $D || return 1
  local BIN=/root/warp/wgcf
  [ -x "$BIN" ] || return 1
  "$BIN" register --accept-tos >/dev/null 2>&1 && "$BIN" generate >/dev/null 2>&1 || { log "warp: wgcf register failed"; return 1; }
  local ID TOK; ID=$(grep device_id wgcf-account.toml | cut -d"'" -f2); TOK=$(grep access_token wgcf-account.toml | cut -d"'" -f2)
  curl -s -m 20 -H "Authorization: Bearer $TOK" -H 'CF-Client-Version: a-6.30-3596' "https://api.cloudflareclient.com/v0a4005/reg/$ID" > reg.json
  chmod 600 $D/*
  grep -q client_id reg.json || { log "warp: could not read the new account details"; return 1; }
  # keep only the 3 newest extra accounts
  ls -1dt /root/warp/acct-* 2>/dev/null | tail -n +4 | xargs -r rm -rf
  echo $D
}

if ! ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE '[:.]'"$WARP_PORT"'$'; then
  [ $((run % 20)) = 0 ] && log "warp: nothing listening on 127.0.0.1:$WARP_PORT (skipped)"
elif warp_ok; then put fails_warp 0; put warpstage 0
  if [ $(( run % SPEED_EVERY )) = 0 ]; then s=$(speed $WARP_PORT)
    [ "$s" -lt $MIN_BPS ] && log "warp: slow $(mbps $s) Mbps"; fi
else
  f=$(( $(get fails_warp) + 1 )); put fails_warp $f; log "warp: fail (#$f)"
  if [ $f -ge $FAILS_TO_HEAL ] && allow_heal warp hard; then
    stage=$(get warpstage)
    if has_warp_socks; then
      if [ "$stage" -lt 1 ]; then log "warp: HEAL stage1 restart warp-socks"; warp_restart_local
      elif [ "$stage" -lt 4 ]; then i=$(get warp_ep 0); i=$(( (i+1) % 4 )); put warp_ep $i
        ep=$(echo $ENDPOINTS | cut -d' ' -f$((i+1))); log "warp: HEAL stage2 switch endpoint -> $ep"
        set_warp_local $ep; warp_restart_local
      elif D=$(warp_rereg); then log "warp: HEAL stage3 new WARP account $D"; set_warp_local $(echo $ENDPOINTS | cut -d' ' -f1) $D; warp_restart_local
      else log "warp: HEAL stage3 restart warp-socks"; warp_restart_local
      fi
    elif has_xui_db; then
      if [ $(( $(date +%s) - $(get lastxuirestart) )) -lt $XUI_RESTART_GAP ]; then
        log "warp: x-ui was restarted less than $((XUI_RESTART_GAP/60)) min ago; not restarting it again (would drop all users)"
        stage=$((stage - 1))
      elif [ "$stage" -lt 1 ]; then log "warp: HEAL stage1 restart x-ui"; xui_restart
      elif [ "$stage" -lt 4 ]; then i=$(get warp_ep 0); i=$(( (i+1) % 4 )); put warp_ep $i
        ep=$(echo $ENDPOINTS | cut -d' ' -f$((i+1))); log "warp: HEAL stage2 switch endpoint -> $ep"; tpl_set_warp $ep; xui_restart
      elif D=$(warp_rereg); then log "warp: HEAL stage3 new WARP account $D"; tpl_set_warp $(echo $ENDPOINTS | cut -d' ' -f1) $D; xui_restart
      fi
    else
      log "warp: failing but no warp-socks / x-ui heal path is available"
    fi
    [ "$stage" -lt 0 ] && stage=5
    put warpstage $(( (stage + 1) % 6 ))
    if warp_ok; then log "warp: HEAL ok, exit $(exitinfo $WARP_PORT)"; put fails_warp 0; put warpstage 0; else log "warp: still failing after stage $stage"; fi
  fi
fi

wait   # background Psiphon heals
[ $((run % 20)) = 0 ] && log "heartbeat: run $run, $N countries, mem $(free -m | awk '/Mem/{print $3"/"$2" MB used"}')"
exit 0
WATCHDOG
  chmod 755 "$WATCHDOG"

  cat > "$UNIT_DIR/loc-watchdog.service" <<'UNIT'
[Unit]
Description=Location watchdog (Psiphon exits + WARP)
After=network-online.target x-ui.service warp-socks.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/loc-watchdog.sh
Nice=10
TimeoutStartSec=1200
UNIT

  cat > "$UNIT_DIR/loc-watchdog.timer" <<'UNIT'
[Unit]
Description=Run location watchdog every 3 minutes

[Timer]
OnBootSec=3min
OnUnitActiveSec=3min
AccuracySec=20s

[Install]
WantedBy=timers.target
UNIT

  cat > "$LOGROTATE_FILE" <<'LR'
/var/log/loc-watchdog.log {
    weekly
    rotate 4
    size 5M
    compress
    missingok
    notifempty
    copytruncate
    create 0640 root root
}
LR

  if is_systemd; then
    systemctl daemon-reload
    systemctl enable --now loc-watchdog.timer >/dev/null
  fi
  ok "Watchdog installed (every 3 min). Log: /var/log/loc-watchdog.log"
  ok "Manual re-pick:  loc-watchdog.sh pick de"
}

write_example_outbounds() {
  mkdir -p "$CONF_DIR"
  python3 - "$LOCFILE" "$EXAMPLE_JSON" "$WARP_SOCKS_PORT" <<'PY'
import json, sys, os
loc, dest, wport = sys.argv[1], sys.argv[2], int(sys.argv[3])
out = []
if os.path.isfile(loc):
    for line in open(loc):
        line=line.strip()
        if not line or line.startswith("#"):
            continue
        parts=line.split()
        if len(parts) < 4:
            continue
        name, socks, _http, cc = parts[0], int(parts[1]), parts[2], parts[3].lower()
        out.append({
            "tag": f"psiphon-{cc}",
            "protocol": "socks",
            "settings": {"servers": [{"address": "127.0.0.1", "port": socks}]}
        })
out.append({
    "tag": "warp",
    "protocol": "socks",
    "settings": {"servers": [{"address": "127.0.0.1", "port": wport}]}
})
doc = {
    "_comment": "Paste these outbounds into your xray / 3x-ui template (xrayTemplateConfig) and add a routing rule: inboundTag -> outboundTag. Or run: sudo psiphon-multiloc xui",
    "outbounds": out
}
json.dump(doc, open(dest, "w"), indent=2)
print(dest)
PY
}

# ---------------------------------------------------------------------------
# Optional 3x-ui automation: inbound + socks outbound + routing rule
# ---------------------------------------------------------------------------
xui_present() {
  [ -f "$XUI_DB" ]
}

# Where `multi` / `update` fetch the latest script from (override with RAW_URL=...).
RAW_URL="${RAW_URL:-https://raw.githubusercontent.com/mehrantiz74-a11y/vpn-multi-location/main/install.sh}"
SELF_BIN="${PREFIX}/usr/local/sbin/psiphon-multiloc"
MULTI_BIN="${PREFIX}/usr/local/sbin/multi"

hr()  { printf '%s\n' "=========================================="; }
sep() { printf '%s\n' "------------------------------------------"; }

label_en() {
  local cc=$1
  printf '%s %s' "${CC_FLAG[$cc]:-}" "${CC_NAME_EN[$cc]:-$cc}"
}

# Download the latest script from GitHub into $1 (validated before it replaces anything).
fetch_self() {
  local dest=$1 tmp
  tmp=$(mktemp)
  if ! curl -fsSL --retry 3 --connect-timeout 15 -o "$tmp" "$RAW_URL"; then
    rm -f "$tmp"
    return 1
  fi
  if ! bash -n "$tmp" 2>/dev/null || ! head -n 1 "$tmp" | grep -q '^#!/bin/bash'; then
    rm -f "$tmp"
    warn "Downloaded script failed validation. / فایل دانلودشده معتبر نبود."
    return 1
  fi
  mkdir -p "$(dirname "$dest")"
  install -m 755 "$tmp" "$dest"
  rm -f "$tmp"
}

# Installs /usr/local/sbin/psiphon-multiloc and the short command `multi`.
install_self() {
  if [ -n "$PREFIX" ]; then
    return 0
  fi
  local src="${BASH_SOURCE[0]:-}"
  if [ -n "$src" ] && [ -f "$src" ] && [ ! -p "$src" ]; then
    # run from a real file: copy it (unless it already IS the installed copy)
    if [ "$(readlink -f "$src")" != "$(readlink -f "$SELF_BIN")" ]; then
      install -m 755 "$src" "$SELF_BIN"
    fi
  else
    # run via  bash <(curl ...)  or  curl | bash : there is no file, so fetch it
    if ! fetch_self "$SELF_BIN"; then
      warn "Could not save the script for the 'multi' command (no internet to GitHub?)."
      warn "نتوانستم اسکریپت را برای دستور multi ذخیره کنم؛ بعداً دوباره اجرا کنید."
      return 0
    fi
  fi
  ln -sf "$SELF_BIN" "$MULTI_BIN"
  ln -sf "$SELF_BIN" /usr/local/bin/multi 2>/dev/null || true
  ok "Short command installed: multi   (type it any time to reopen this menu)"
  ok "دستور کوتاه نصب شد: multi   (هر وقت بنویسی همین منو باز می‌شود)"
}

print_port_table() {
  log ""
  log "========== Local backend ports / پورت‌های محلی =========="
  log ""
  printf '  %-5s %-16s %-22s %s\n' "CODE" "COUNTRY" "SOCKS (use in x-ui)" "HTTP"
  printf '  %-5s %-16s %-22s %s\n' "----" "-------" "-------------------" "----"
  if [ -f "$LOCFILE" ]; then
    while read -r n p h cc _gm _rest; do
      case "${n:-}" in ''|\#*) continue ;; esac
      cc=$(normalize_cc "${cc:-$n}")
      printf '  %-5s %-16s %-22s %s\n' "$cc" "${CC_NAME_EN[$cc]:-$cc}" "127.0.0.1:$p" "127.0.0.1:$h"
    done < "$LOCFILE"
  fi
  printf '  %-5s %-16s %-22s %s\n' "WARP" "Cloudflare" "127.0.0.1:$WARP_SOCKS_PORT" "-"
  log ""
  log "Suggested PUBLIC inbound ports (you choose them in x-ui; any free port works):"
  log "  WARP=2054  DE=2083  NL=8443  US=2443  GB=3443  FR=4443"
  log "  SE=5443    DK=6443  IT=7443  BE=9443  CZ=10443 FI=11443"
  log "  CH=12443   AT=13443 NO=14443 PL=15443 RO=16443 ES=17443  IE=18443"
  log "  AU=19443   BR=20443 CA=21443 ID=22443 IN=23443 JP=25443  KR=26443"
  log "  LT=27443   RS=28443 SG=29443"
  log "(2053 is the default x-ui PANEL port, so WARP uses 2054.)"
  if [ -f "$EXAMPLE_JSON" ]; then
    log ""
    log "Sample xray outbounds JSON: $EXAMPLE_JSON"
  fi
}

status_cmd() {
  log ""
  log "========== Status / وضعیت =========="
  log ""
  log "  Version            : $VERSION"
  log "  RAM available      : $(mem_available_mb) MB"
  log "  Installed countries: $(installed_count)"
  print_port_table
  if ! is_systemd; then
    return 0
  fi
  log ""
  log "========== Services / سرویس‌ها =========="
  log ""
  printf '  %-18s %-10s %-8s %s\n' "SERVICE" "STATE" "SOCKS" "EXIT (country ip)"
  printf '  %-18s %-10s %-8s %s\n' "-------" "-----" "-----" "-----------------"
  if [ -f "$LOCFILE" ]; then
    while read -r n p h cc _gm _rest; do
      case "${n:-}" in ''|\#*) continue ;; esac
      local st="n/a" info=""
      st=$(systemctl is-active "psiphon@$n" 2>/dev/null || echo unknown)
      if [ "$st" = active ]; then
        info=$(curl -s -m 6 --socks5-hostname "127.0.0.1:$p" 'http://ip-api.com/line/?fields=countryCode,query' 2>/dev/null | tr '\n' ' ' || true)
      fi
      printf '  %-18s %-10s %-8s %s\n' "psiphon@$n" "$st" "$p" "${info:-?}"
    done < "$LOCFILE"
  fi
  local wst t
  wst=$(systemctl is-active warp-socks 2>/dev/null || echo absent)
  printf '  %-18s %-10s %-8s\n' "warp-socks" "$wst" "$WARP_SOCKS_PORT"
  t=$(systemctl is-active loc-watchdog.timer 2>/dev/null || echo absent)
  printf '  %-18s %-10s %-8s %s\n' "auto-IP watchdog" "$t" "-" "every 3 min, log: /var/log/loc-watchdog.log"
  log ""
}

probe_backends() {
  if [ -n "$PREFIX" ]; then
    return 0
  fi
  log "Waiting up to 90s for each Psiphon tunnel (first connect can be slow)..."
  log "منتظر اتصال اولیه هر لوکیشن (تا ۹۰ ثانیه)..."
  [ -f "$LOCFILE" ] || return 0
  while read -r n p h cc _gm _rest; do
    case "${n:-}" in ''|\#*) continue ;; esac
    local okc=0 t code info
    for t in $(seq 1 18); do
      code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' --socks5-hostname "127.0.0.1:$p" https://www.gstatic.com/generate_204 || true)
      if [ "$code" = 204 ]; then okc=1; break; fi
      sleep 5
    done
    if [ "$okc" = 1 ]; then
      info=$(curl -s -m 8 --socks5-hostname "127.0.0.1:$p" 'http://ip-api.com/line/?fields=countryCode,query' | tr '\n' ' ')
      ok "$n  exit: $info"
    else
      warn "$n  no tunnel yet — the watchdog will keep trying. / هنوز وصل نشده؛ واچ‌داگ دوباره تلاش می‌کند."
    fi
  done < "$LOCFILE"
  if ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE '[:.]40100$'; then
    local code
    code=$(curl -s -m 8 -o /dev/null -w '%{http_code}' --socks5-hostname 127.0.0.1:40100 https://www.gstatic.com/generate_204 || true)
    if [ "$code" = 204 ]; then
      ok "WARP  exit: $(curl -s -m 8 --socks5-hostname 127.0.0.1:40100 'http://ip-api.com/line/?fields=countryCode,query' | tr '\n' ' ')"
    else
      warn "WARP SOCKS is up but not passing traffic yet."
    fi
  fi
}


xui_list_inbounds() {
  # Prints an aligned table. Exit code 3 = the panel has no inbounds yet.
  python3 - "$XUI_DB" <<'PY'
import json, sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.row_factory = sqlite3.Row
rows = []
for r in con.execute("select port, remark, protocol, stream_settings, tag from inbounds order by port"):
    sec = "?"
    try:
        ss = json.loads(r["stream_settings"] or "{}")
        net = ss.get("network") or "tcp"
        sec = f"{net}/{ss.get('security') or 'none'}"
    except Exception:
        pass
    rows.append((str(r["port"]), (r["remark"] or "-").replace("\t", " "), r["protocol"] or "-", sec, r["tag"] or "-"))
head = ("PORT", "REMARK", "PROTOCOL", "SECURITY", "TAG")
if not rows:
    print("  (no inbounds found in the panel yet)")
    sys.exit(3)
w = [max(len(head[i]), *(len(x[i]) for x in rows)) for i in range(5)]
fmt = "  " + "  ".join("{:<%d}" % n for n in w)
print(fmt.format(*head))
print(fmt.format(*("-" * n for n in w)))
for x in rows:
    print(fmt.format(*x))
PY
}

xui_panel_port() {
  python3 - "$XUI_DB" <<'PY' 2>/dev/null || true
import sqlite3, sys
try:
    con = sqlite3.connect(sys.argv[1])
    r = con.execute("select value from settings where key='webPort'").fetchone()
    print(r[0] if r else "")
except Exception:
    print("")
PY
}

# Writes inbounds + socks outbounds + routing into a 3x-ui database (optional).
# Safe: caller must already have backed up the DB and stopped x-ui.
apply_xui_map() {
  local map=$1 template_port=${2:-}
  MUX_DOMAIN="$MUX_DOMAIN" MUX_CERT="$CDN_CERT" MUX_KEY="$CDN_KEY" MUX_CDN_PORT="$CDN_PORT" MUX_SERVER_IP="$CDN_SERVER_IP" \
    MUX_CDN_TLS="$MUX_TLS_ON" MUX_EXTRA_PORTS="$CDN_EXTRA_PORTS" \
    python3 - "$XUI_DB" "$LOCFILE" "$map" "$template_port" "$XUI_PORTS" "$WARP_SOCKS_PORT" "$WITH_TCP" <<'PY'
import json, os, secrets, sqlite3, sys, time, uuid, copy

DB, LOCFILE, MAPSTR, TPORT, PORTS_OUT, WARP_PORT, TCP_MODE = sys.argv[1:8]
WARP_PORT = int(WARP_PORT)
WITH_TCP = TCP_MODE == "1"
NOW = int(time.time() * 1000)
# CDN multiplex mode (set by "multi cdn <domain> --mux"): every WebSocket inbound listens on
# 127.0.0.1 behind ONE nginx port; the TCP inbounds are public, TLS, and linked by server IP.
MUX_DOMAIN = os.environ.get("MUX_DOMAIN", "").strip().lower()
MUX = bool(MUX_DOMAIN)
MUX_CERT = os.environ.get("MUX_CERT", "")
MUX_KEY = os.environ.get("MUX_KEY", "")
MUX_CDN_PORT = int(os.environ.get("MUX_CDN_PORT", "443") or 443)
MUX_SERVER_IP = os.environ.get("MUX_SERVER_IP", "").strip()
MUX_TLS_ON = os.environ.get("MUX_CDN_TLS", "1") != "0"
MUX_EXTRA_PORTS = [int(x) for x in os.environ.get("MUX_EXTRA_PORTS", "").replace(",", " ").split() if x.isdigit()]
MUX_BASE = 20000   # first internal (127.0.0.1) port for the WebSocket inbounds

def die(msg):
    print("[ERROR]", msg, file=sys.stderr)
    sys.exit(1)

def cols(con, table):
    return {r[1] for r in con.execute(f"PRAGMA table_info({table})")}

def insert(con, table, data):
    c = cols(con, table)
    data = {k: v for k, v in data.items() if k in c}
    keys = list(data)
    cur = con.execute(
        f"INSERT INTO {table} ({','.join(keys)}) VALUES ({','.join('?' * len(keys))})",
        [data[k] for k in keys],
    )
    return cur.lastrowid

def jload(s, default=None):
    if s is None or s == "":
        return {} if default is None else default
    if isinstance(s, (dict, list)):
        return s
    return json.loads(s)

MINIMAL_TPL = {
    "api": {
        "services": ["HandlerService", "LoggerService", "StatsService", "RoutingService"],
        "tag": "api",
    },
    "inbounds": [
        {
            "listen": "127.0.0.1",
            "port": 62789,
            "protocol": "tunnel",
            "settings": {"rewriteAddress": "127.0.0.1"},
            "tag": "api",
        }
    ],
    "log": {"access": "none", "dnsLog": False, "error": "", "loglevel": "warning", "maskAddress": ""},
    "metrics": {"listen": "127.0.0.1:11111", "tag": "metrics_out"},
    "outbounds": [
        {
            "protocol": "freedom",
            "settings": {"finalRules": [{"action": "block", "ip": ["geoip:private"]}, {"action": "allow"}]},
            "tag": "direct",
        },
        {"protocol": "blackhole", "settings": {}, "tag": "blocked"},
    ],
    "policy": {
        "levels": {"0": {"statsUserDownlink": True, "statsUserUplink": True}},
        "system": {
            "statsInboundDownlink": True,
            "statsInboundUplink": True,
            "statsOutboundDownlink": False,
            "statsOutboundUplink": False,
        },
    },
    "routing": {
        "domainStrategy": "AsIs",
        "rules": [
            {"inboundTag": ["api"], "outboundTag": "api", "type": "field"},
            {"ip": ["geoip:private"], "outboundTag": "blocked", "type": "field"},
            {"outboundTag": "blocked", "protocol": ["bittorrent"], "type": "field"},
        ],
    },
    "stats": {},
}

# locations: name -> {socks, http, cc, good}
locs = {}
if os.path.isfile(LOCFILE):
    for line in open(LOCFILE):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        p = line.split()
        if len(p) < 4:
            continue
        locs[p[3].upper()] = {"name": p[0], "socks": int(p[1]), "http": int(p[2]), "cc": p[3].upper(), "good": p[4] if len(p) > 4 else "8"}

NAMES = {
    "DE": ("Germany", "🇩🇪"), "NL": ("Netherlands", "🇳🇱"), "US": ("United States", "🇺🇸"),
    "GB": ("United Kingdom", "🇬🇧"), "FR": ("France", "🇫🇷"), "SE": ("Sweden", "🇸🇪"),
    "DK": ("Denmark", "🇩🇰"), "IT": ("Italy", "🇮🇹"), "BE": ("Belgium", "🇧🇪"),
    "CZ": ("Czechia", "🇨🇿"), "FI": ("Finland", "🇫🇮"), "CH": ("Switzerland", "🇨🇭"),
    "AT": ("Austria", "🇦🇹"), "NO": ("Norway", "🇳🇴"), "PL": ("Poland", "🇵🇱"),
    "RO": ("Romania", "🇷🇴"), "ES": ("Spain", "🇪🇸"), "IE": ("Ireland", "🇮🇪"),
    "AU": ("Australia", "🇦🇺"), "BR": ("Brazil", "🇧🇷"), "CA": ("Canada", "🇨🇦"),
    "ID": ("Indonesia", "🇮🇩"), "IN": ("India", "🇮🇳"), "JP": ("Japan", "🇯🇵"),
    "KR": ("South Korea", "🇰🇷"), "LT": ("Lithuania", "🇱🇹"), "RS": ("Serbia", "🇷🇸"),
    "SG": ("Singapore", "🇸🇬"),
    "WARP": ("WARP (Cloudflare)", "🌐"),
}
NAME_TO_CC = {}
for _cc, (en, _f) in NAMES.items():
    NAME_TO_CC[en.lower()] = _cc
    NAME_TO_CC[en.lower().split()[0]] = _cc
NAME_TO_CC.update({
    "uk": "GB", "usa": "US", "america": "US", "deutschland": "DE", "holland": "NL",
    "warp": "WARP", "cloudflare": "WARP", "korea": "KR",
})
NAME_TO_CC.pop("south", None)   # "south" alone is ambiguous

MODES = {}

def parse_map(s):
    out = []
    for part in s.replace(";", ",").split(","):
        part = part.strip()
        if not part:
            continue
        if "=" not in part:
            die(f"Bad map entry '{part}' (expected CC=port, e.g. DE=2083)")
        k, v = part.split("=", 1)
        k = k.strip()
        # "DE=2083" (WS port, TCP port picked automatically)  or  "DE=2083:12083"  or  "DE=2083:0" (no TCP)
        # CDN multiplex mode only:  "DE=cdn" (WebSocket via CDN only), "DE=direct:2084" (TCP direct only),
        #                           "DE=2084" or "DE=both:2084" (WebSocket via CDN + TCP direct on 2084)
        v = v.strip()
        mode = "both"
        low = v.lower()
        for _m in ("cdn", "direct", "both"):
            if low == _m or low.startswith(_m + ":"):
                if not MUX:
                    die(f"'{part}': cdn/direct/both modes need the CDN multiplex setup (multi cdn <domain> --mux)")
                mode = _m
                v = v[len(_m) + 1:] if low.startswith(_m + ":") else ""
                break
        v, _, tv = v.strip().partition(":")
        try:
            port = int(v.strip()) if v.strip() else 0
            tcp_port = int(tv.strip()) if tv.strip() else None
        except ValueError:
            die(f"Bad port in '{part}'")
        if (port < 1 and not (MUX and mode == "cdn")) or port > 65535 or (tcp_port is not None and not 0 <= tcp_port <= 65535):
            die(f"Port out of range or missing in '{part}'")
        if MUX and mode in ("direct", "both") and port < 1:
            die(f"'{part}': a TCP port is required (e.g. {k.upper()}=direct:2084)")
        cc = k.upper()
        if cc not in NAMES and cc not in locs and cc != "WARP":
            alias = NAME_TO_CC.get(k.lower())
            if alias:
                cc = alias
            elif len(cc) == 2 and cc.isalpha():
                pass
            else:
                die(f"Unknown country '{k}'")
        out.append((cc, port, tcp_port))
        if MUX:
            MODES[cc] = mode
    return out

mapping = parse_map(MAPSTR)
if not mapping:
    die("Empty port map.")

if not os.path.isfile(DB):
    die(f"x-ui database not found: {DB}")

con = sqlite3.connect(DB)
con.row_factory = sqlite3.Row

# used ports in the panel
used_ports = {r[0] for r in con.execute("select port from inbounds")}
# never steal the local backend ports
if os.path.isfile(LOCFILE):
    for line in open(LOCFILE):
        p = line.split()
        if len(p) >= 3 and p[0][:1] != "#":
            try:
                used_ports.add(int(p[1])); used_ports.add(int(p[2]))
            except ValueError:
                pass
used_ports.add(WARP_PORT)

# pick template inbound
template = None
rows = list(con.execute("select * from inbounds order by port"))
if TPORT:
    for r in rows:
        if int(r["port"]) == int(TPORT):
            template = r
            break
    if template is None:
        die(f"Template inbound on port {TPORT} was not found.")
elif rows:
    # prefer vless+tls+tcp, then any vless, then first inbound (never one of our own country inbounds)
    our_tags = set()
    if os.path.isfile(PORTS_OUT):
        for _ln in open(PORTS_OUT):
            _p = _ln.split()
            if _p and not _ln.startswith("#") and len(_p) >= 5:
                our_tags.add(_p[4])
    def score(r):
        try:
            ss = jload(r["stream_settings"])
        except Exception:
            ss = {}
        s = 0
        if (r["protocol"] or "") == "vless":
            s += 4
        if (ss.get("security") or "none") == "tls":
            s += 2
        if (ss.get("network") or "tcp") == "tcp":
            s += 1
        if r["tag"] in our_tags or (r["listen"] or "") == "127.0.0.1":
            s -= 100
        return s
    template = sorted(rows, key=score, reverse=True)[0]

settings_row = con.execute("select id, value from settings where key='xrayTemplateConfig'").fetchone()
if settings_row and settings_row["value"]:
    try:
        tpl = json.loads(settings_row["value"])
    except Exception:
        die("xrayTemplateConfig in the database is not valid JSON.")
else:
    tpl = copy.deepcopy(MINIMAL_TPL)

tpl.setdefault("outbounds", [])
tpl.setdefault("routing", {})
tpl["routing"].setdefault("rules", [])
tpl["routing"].setdefault("domainStrategy", "AsIs")

def upsert_outbound(tag, port):
    for o in tpl["outbounds"]:
        if o.get("tag") == tag:
            if o.get("protocol") == "socks":
                o["settings"] = {"servers": [{"address": "127.0.0.1", "port": port}]}
                return "updated"
            # do not overwrite a native wireguard (or other) outbound with the same tag
            print(f"[!] outbound '{tag}' already exists as protocol={o.get('protocol')} — left unchanged")
            return "kept"
    tpl["outbounds"].append({
        "tag": tag,
        "protocol": "socks",
        "settings": {"servers": [{"address": "127.0.0.1", "port": port}]},
    })
    return "added"

def upsert_route(in_tag, out_tag):
    rules = tpl["routing"]["rules"]
    for r in rules:
        if r.get("type") == "field" and r.get("inboundTag") == [in_tag] and not r.get("network") and not r.get("port"):
            r["outboundTag"] = out_tag
            return
    # insert after the last "system" rule (api / private / bittorrent / psiphon-dns / psiphon-udp)
    idx = len(rules)
    for i, r in enumerate(rules):
        rt = r.get("ruleTag") or ""
        if r.get("outboundTag") in ("api", "blocked") or rt in ("psiphon-dns", "psiphon-udp", "wd-warp"):
            idx = i + 1
    rules.insert(idx, {"type": "field", "inboundTag": [in_tag], "outboundTag": out_tag})

def refresh_udp_rules(psiphon_tags):
    rules = tpl["routing"]["rules"]
    def place_after_blocks():
        idx = 0
        for i, r in enumerate(rules):
            if r.get("outboundTag") in ("api", "blocked") or (r.get("ruleTag") == "wd-warp"):
                idx = i + 1
        return idx
    # drop old copies then rewrite with the current tag list
    tpl["routing"]["rules"] = [r for r in rules if r.get("ruleTag") not in ("psiphon-dns", "psiphon-udp")]
    rules = tpl["routing"]["rules"]
    if not psiphon_tags:
        return
    i = place_after_blocks()
    rules.insert(i, {
        "type": "field", "ruleTag": "psiphon-dns",
        "inboundTag": list(psiphon_tags), "network": "udp", "port": "53", "outboundTag": "direct",
    })
    rules.insert(i + 1, {
        "type": "field", "ruleTag": "psiphon-udp",
        "inboundTag": list(psiphon_tags), "network": "udp", "outboundTag": "blocked",
    })

# clients on the template inbound (to copy)
tmpl_clients_json = []
tmpl_client_ids = []  # clients.id
if template is not None:
    st = jload(template["settings"])
    tmpl_clients_json = list(st.get("clients") or [])
    # also collect clients table rows linked to this inbound
    if "client_inbounds" in {r[0] for r in con.execute("select name from sqlite_master where type='table'")}:
        for r in con.execute(
            "select client_id from client_inbounds where inbound_id=?", (template["id"],)
        ):
            tmpl_client_ids.append(r[0])
if not tmpl_clients_json:
    # fall back to every enabled client in the clients table
    if "clients" in {r[0] for r in con.execute("select name from sqlite_master where type='table'")}:
        for r in con.execute("select * from clients where enable=1"):
            rd = dict(r)
            tmpl_clients_json.append({
                "id": rd.get("uuid") or "",
                "email": rd.get("email") or "",
                "enable": True,
                "expiryTime": rd.get("expiry_time") or 0,
                "subId": rd.get("sub_id") or "",
                "comment": rd.get("comment") or "",
                "limitIp": rd.get("limit_ip") or 0,
                "password": rd.get("password") or "",
                "security": rd.get("security") or "",
                "auth": rd.get("auth") or "",
                "flow": rd.get("flow") or "",
                "totalGB": rd.get("total_gb") or 0,
                "tgId": rd.get("tg_id") or 0,
                "reset": rd.get("reset") or 0,
                "resetDay": rd.get("reset_day") or 0,
                "resetMax": rd.get("reset_max") or 0,
                "resetWeekday": rd.get("reset_weekday") or 0,
                "trafficReset": rd.get("traffic_reset") or "never",
                "trafficResetDay": rd.get("traffic_reset_day") or 1,
                "created_at": rd.get("created_at") or NOW,
                "updated_at": NOW,
            })
            tmpl_client_ids.append(rd["id"])

# default stream/sniffing if there is no template inbound at all
if template is not None:
    proto = template["protocol"] or "vless"
    stream_s = template["stream_settings"]
    sniff_s = template["sniffing"]
    share_strategy = template["share_addr_strategy"] if "share_addr_strategy" in template.keys() else ""
    share_addr = template["share_addr"] if "share_addr" in template.keys() else ""
    user_id = template["user_id"] if template["user_id"] is not None else 1
    print(f"[OK] cloning TLS/clients from inbound port {template['port']} ({template['remark']}); building WS + TCP inbounds per country")
else:
    proto = "vless"
    stream_s = json.dumps({"network": "tcp", "security": "none", "tcpSettings": {"acceptProxyProtocol": False, "header": {"type": "none"}}})
    sniff_s = json.dumps({"enabled": True, "destOverride": ["http", "tls", "quic", "fakedns"], "metadataOnly": False, "routeOnly": False})
    share_strategy = ""
    share_addr = ""
    user_id = 1
    print("[!] no existing inbound to clone; new inbounds will be VLESS without TLS (one WebSocket + one TCP per country)")
    print("    اینباند قالبی پیدا نشد؛ اینباندهای جدید VLESS بدون TLS ساخته می‌شوند (برای هر کشور یکی WebSocket و یکی TCP).")

# settings JSON for a new inbound (clients copied from the template)
def make_settings(kind="tcp"):
    clients = copy.deepcopy(tmpl_clients_json)
    if kind == "ws":
        # xtls-rprx-vision (flow) only works on raw TCP; it would break WebSocket
        for c in clients:
            if "flow" in c:
                c["flow"] = ""
    if proto == "vless":
        return json.dumps({"clients": clients, "decryption": "none", "fallbacks": []}, ensure_ascii=False)
    return json.dumps({"clients": clients}, ensure_ascii=False)

# ---- MUX: remove the country inbounds this script made earlier (they are recreated below) ----
kept_paths = {}
if MUX:
    import re
    our_tags2, key_of_tag = set(), {}
    if os.path.isfile(PORTS_OUT):
        for _ln in open(PORTS_OUT):
            _p = _ln.split()
            if _p and not _ln.startswith("#") and len(_p) >= 5:
                our_tags2.add(_p[4])
                key_of_tag[_p[4]] = _p[0]
    en_names = {en.lower() for en, _f in NAMES.values()}
    map_ccs = {m[0] for m in mapping}
    def is_ours(r):
        if template is not None and r["id"] == template["id"]:
            return False
        if r["tag"] in our_tags2:
            return key_of_tag[r["tag"]].replace("-tcp", "").upper() in map_ccs
        base = re.sub(r"\s+(WS|TCP)$", "", (r["remark"] or "").strip(), flags=re.I).lower()
        for n in en_names:
            if base.endswith(n) and len(base) <= len(n) + 6:
                return NAME_TO_CC.get(n) in map_ccs
        return False
    old_rows = [r for r in con.execute("select * from inbounds") if is_ours(r)]
    tables0 = {r[0] for r in con.execute("select name from sqlite_master where type='table'")}
    deleted_tags = set()
    for r in old_rows:
        try:
            _ss = jload(r["stream_settings"])
        except Exception:
            _ss = {}
        _wp = (_ss.get("wsSettings") or {}).get("path")
        _key = key_of_tag.get(r["tag"], "")
        if _wp and _key and not _key.endswith("-tcp"):
            kept_paths[_key.upper()] = _wp
        for _t, _col in (("client_inbounds", "inbound_id"), ("client_traffics", "inbound_id")):
            if _t in tables0:
                con.execute(f"delete from {_t} where {_col}=?", (r["id"],))
        con.execute("delete from inbounds where id=?", (r["id"],))
        deleted_tags.add(r["tag"])
        used_ports.discard(int(r["port"]))
    if old_rows:
        print(f"[OK] removed {len(old_rows)} old country inbounds (recreated below; WebSocket paths are kept)")
    keep_rules = []
    for rule in tpl["routing"]["rules"]:
        tags = rule.get("inboundTag") or []
        if rule.get("ruleTag") in ("psiphon-dns", "psiphon-udp"):
            rule["inboundTag"] = [t for t in tags if t not in deleted_tags]
        elif tags and set(tags) <= deleted_tags:
            continue
        keep_rules.append(rule)
    tpl["routing"]["rules"] = keep_rules

max_sort = 0
try:
    row = con.execute("select max(sub_sort_index) from inbounds").fetchone()
    max_sort = int(row[0] or 0)
except Exception:
    max_sort = 0

created, skipped = [], []
psiphon_in_tags = []
# keep any tags already listed in the psiphon-dns rule
for r in tpl["routing"]["rules"]:
    if r.get("ruleTag") == "psiphon-dns":
        for t in r.get("inboundTag") or []:
            if t not in psiphon_in_tags:
                psiphon_in_tags.append(t)

portfile_lines = []

# ---- two inbounds per country: WebSocket (CDN-ready) + plain TCP (direct) ----
# ports recorded by a previous run (so re-running does not invent new TCP ports)
prev_ports = {}
if os.path.isfile(PORTS_OUT):
    for ln in open(PORTS_OUT):
        p = ln.split()
        if p and not ln.startswith("#") and len(p) >= 2 and p[1].isdigit():
            prev_ports[p[0]] = int(p[1])
reserved = set(used_ports)
try:
    wp = con.execute("select value from settings where key='webPort'").fetchone()
    if wp and str(wp[0]).isdigit():
        reserved.add(int(wp[0]))
except Exception:
    pass
for _cc, _p, _t in mapping:
    reserved.add(_p)
    if _t:
        reserved.add(_t)

def next_free(start):
    p = max(start, 1024)
    while p in reserved and p < 65535:
        p += 1
    reserved.add(p)
    return p

expanded = []
if MUX:
    reserved.add(MUX_CDN_PORT)
    for cc, pub, _t in mapping:
        if pub and pub == MUX_CDN_PORT and MODES.get(cc, "both") != "cdn":
            die(f"TCP port {pub} for {cc} equals the CDN/nginx port. Pick another TCP port.")
    for cc, pub, _t in mapping:
        mode = MODES.get(cc, "both")
        if mode in ("cdn", "both"):
            key = cc.lower()
            wp = prev_ports.get(key)
            if wp is not None and MUX_BASE <= wp < MUX_BASE + 400 and wp not in reserved:   # 20000-20399: never a suggested public port
                reserved.add(wp)
            else:
                wp = next_free(MUX_BASE)
            expanded.append((cc, wp, "ws"))
        if mode == "direct" or (mode == "both" and WITH_TCP):
            expanded.append((cc, pub, "tcp"))
for cc, pub, tcp_port in ([] if MUX else mapping):
    expanded.append((cc, pub, "ws"))
    if not WITH_TCP or tcp_port == 0:
        continue
    key = f"{cc.lower()}-tcp"
    if tcp_port:
        tp = tcp_port
    elif key in prev_ports:
        tp = prev_ports[key]
    else:
        tp = next_free(pub + 1)
    expanded.append((cc, tp, "tcp"))

# WebSocket paths must be unique per inbound
used_paths = set()
for _r in con.execute("select stream_settings from inbounds"):
    try:
        _p = (json.loads(_r[0] or "{}").get("wsSettings") or {}).get("path")
        if _p:
            used_paths.add(_p)
    except Exception:
        pass

def unique_path(cc):
    kp = kept_paths.get(cc.upper())
    if kp and kp not in used_paths:
        used_paths.add(kp)
        return kp
    while True:
        p = "/" + secrets.token_hex(4) + "-" + cc.lower()
        if p not in used_paths:
            used_paths.add(p)
            return p

def mux_ws_links():
    # one link per CDN port: the main port (TLS or plain, as the CDN edge speaks on it) + optional extra TLS ports
    links = []
    several = bool(MUX_EXTRA_PORTS)
    def tls_entry(port):
        return {"forceTls": "tls", "dest": MUX_DOMAIN, "port": port, "remark": f"{port}" if several else "",
                "sni": MUX_DOMAIN, "fingerprint": "chrome", "alpn": ["http/1.1"]}
    if MUX_TLS_ON:
        links.append(tls_entry(MUX_CDN_PORT))
    else:
        links.append({"forceTls": "none", "dest": MUX_DOMAIN, "port": MUX_CDN_PORT, "remark": f"{MUX_CDN_PORT}" if several else ""})
    for xp in MUX_EXTRA_PORTS:
        if xp != MUX_CDN_PORT:
            links.append(tls_entry(xp))
    return links

def build_stream_mux(kind, cc, pub):
    if kind == "ws":
        ss = {
            "network": "ws", "security": "none",
            "wsSettings": {"acceptProxyProtocol": False, "path": unique_path(cc), "host": MUX_DOMAIN, "headers": {}},
            "externalProxy": mux_ws_links(),
        }
    else:
        ss = {
            "network": "tcp", "security": "tls",
            "tcpSettings": {"acceptProxyProtocol": False, "header": {"type": "none"}},
            "tlsSettings": {
                "serverName": MUX_DOMAIN, "minVersion": "1.2", "maxVersion": "1.3",
                "cipherSuites": "", "rejectUnknownSni": False, "disableSystemRoot": False,
                "enableSessionResumption": False,
                "certificates": [{"certificateFile": MUX_CERT, "keyFile": MUX_KEY, "oneTimeLoading": False,
                                  "usage": "encipherment", "buildChain": False}],
                "alpn": ["h2", "http/1.1"], "echServerKeys": "", "echForceQuery": "none",
                "settings": {"allowInsecure": False, "fingerprint": "chrome"},
            },
            "externalProxy": [{"forceTls": "same", "dest": MUX_SERVER_IP, "port": pub, "remark": ""}],
        }
    return json.dumps(ss, ensure_ascii=False)

def build_stream(kind, cc):
    try:
        ss = json.loads(stream_s) if isinstance(stream_s, str) and stream_s else {}
    except Exception:
        ss = {}
    sec = ss.get("security") or "none"
    if sec not in ("tls", "none"):
        if sec == "reality":
            print("[!] the template uses Reality, which cannot carry WebSocket; new inbounds use security=none")
        sec = "none"
        ss.pop("realitySettings", None)
    ss["security"] = sec
    # drop every transport block of the template; keep tls/sockopt
    for k in list(ss):
        if k.endswith("Settings") and k not in ("tlsSettings", "sockopt"):
            ss.pop(k)
    ss.pop("externalProxy", None)  # the CDN option sets it later, on the WS inbounds only
    if kind == "ws":
        ss["network"] = "ws"
        ss["wsSettings"] = {"acceptProxyProtocol": False, "path": unique_path(cc), "host": "", "headers": {}}
        if sec == "tls":
            tls = ss.get("tlsSettings") if isinstance(ss.get("tlsSettings"), dict) else {}
            tls["alpn"] = ["http/1.1"]   # WS through a CDN needs http/1.1
            ss["tlsSettings"] = tls
    else:
        ss["network"] = "tcp"
        ss["tcpSettings"] = {"acceptProxyProtocol": False, "header": {"type": "none"}}
    return json.dumps(ss, ensure_ascii=False)

for cc, pub, kind in expanded:
    if cc == "WARP":
        out_tag = "warp"
        socks = WARP_PORT
        flag, en = "🌐", "WARP (Cloudflare)"
        remark = f"{flag} {en}"
        is_psi = False
    else:
        if cc not in locs:
            die(f"{cc} is not an installed Psiphon location. Install it first (psiphon-multiloc add {cc}).")
        out_tag = f"psiphon-{cc.lower()}"
        socks = locs[cc]["socks"]
        en, flag = NAMES.get(cc, (cc, ""))
        remark = f"{flag} {en}".strip()
        is_psi = True

    in_tag = f"in-{pub}-{kind}"
    remark = f"{remark} {kind.upper()}"
    pf_key = cc.lower() if kind == "ws" else f"{cc.lower()}-tcp"
    if pub in used_ports:
        # already an inbound on this port?
        exist = con.execute("select id, tag, remark from inbounds where port=?", (pub,)).fetchone()
        if exist:
            print(f"[!] port {pub} already has inbound id={exist['id']} tag={exist['tag']} — skipped {cc}")
            skipped.append((cc, pub, "port-in-use"))
            # still make sure outbound + route exist if the tag already matches
            upsert_outbound(out_tag, socks)
            if exist["tag"]:
                upsert_route(exist["tag"], out_tag)
                if is_psi and exist["tag"] not in psiphon_in_tags:
                    psiphon_in_tags.append(exist["tag"])
            portfile_lines.append(f"{pf_key} {pub} {socks} {out_tag} {exist['tag']}")
            continue
        else:
            die(f"Port {pub} is reserved by the local backend (SOCKS/HTTP/WARP). Pick another public port for {cc}.")

    # tag clash
    clash = con.execute("select id, port from inbounds where tag=?", (in_tag,)).fetchone()
    if clash:
        die(f"Inbound tag {in_tag} already exists on port {clash['port']}.")

    upsert_outbound(out_tag, socks)

    max_sort += 1
    inbound_data = {
        "user_id": user_id,
        "up": 0, "down": 0, "total": 0,
        "remark": remark,
        "sub_sort_index": max_sort,
        "exclude_from_sub": 0,
        "enable": 1,
        "expiry_time": 0,
        "traffic_reset": "never",
        "traffic_reset_day": 1,
        "last_traffic_reset_time": 0,
        "listen": "127.0.0.1" if (MUX and kind == "ws") else "",
        "port": pub,
        "protocol": proto,
        "settings": make_settings(kind),
        "stream_settings": build_stream_mux(kind, cc, pub) if MUX else build_stream(kind, cc),
        "tag": in_tag,
        "sniffing": sniff_s,
        "share_addr_strategy": share_strategy,
        "share_addr": share_addr,
        "disable_flow": 0,
        "origin_node_guid": "",
    }
    new_id = insert(con, "inbounds", inbound_data)
    used_ports.add(pub)
    upsert_route(in_tag, out_tag)
    if is_psi and in_tag not in psiphon_in_tags:
        psiphon_in_tags.append(in_tag)

    # link clients
    tables = {r[0] for r in con.execute("select name from sqlite_master where type='table'")}
    if "client_inbounds" in tables:
        seen = set()
        for cid in tmpl_client_ids:
            if cid in seen:
                continue
            seen.add(cid)
            try:
                insert(con, "client_inbounds", {
                    "client_id": cid, "inbound_id": new_id, "flow_override": "", "created_at": NOW,
                })
            except sqlite3.IntegrityError:
                pass
    if "client_traffics" in tables:
        emails = []
        for c in tmpl_clients_json:
            em = c.get("email")
            if em and em not in emails:
                emails.append(em)
        for em in emails:
            exists = con.execute(
                "select id from client_traffics where inbound_id=? and email=?", (new_id, em)
            ).fetchone()
            if exists:
                continue
            # Some 3x-ui versions have UNIQUE(email) globally (one traffic row per
            # client, not per inbound). Skip if that email is already tracked.
            if con.execute("select id from client_traffics where email=?", (em,)).fetchone():
                continue
            # copy quota/expiry from the same email on the template inbound when possible
            src = None
            if template is not None:
                src = con.execute(
                    "select * from client_traffics where inbound_id=? and email=?",
                    (template["id"], em),
                ).fetchone()
            data = {
                "inbound_id": new_id, "enable": 1, "email": em,
                "up": 0, "down": 0, "expiry_time": 0, "total": 0,
                "reset": 0, "reset_day": 0, "reset_weekday": 0, "reset_max": 0,
                "reset_count": 0, "last_online": 0, "last_sub_fetch": 0,
            }
            if src:
                for k in ("enable", "expiry_time", "total", "reset", "reset_day", "reset_weekday", "reset_max"):
                    if k in src.keys():
                        data[k] = src[k]
            try:
                insert(con, "client_traffics", data)
            except sqlite3.IntegrityError:
                pass

    created.append((cc, pub, in_tag, out_tag, socks, remark))
    portfile_lines.append(f"{pf_key} {pub} {socks} {out_tag} {in_tag}")
    print(f"[OK] {remark}: public :{pub}  ->  {out_tag} 127.0.0.1:{socks}  (inbound {in_tag})")

refresh_udp_rules(psiphon_in_tags)

payload = json.dumps(tpl, indent=2, ensure_ascii=False)
if settings_row:
    con.execute("update settings set value=? where key='xrayTemplateConfig'", (payload,))
else:
    insert(con, "settings", {"key": "xrayTemplateConfig", "value": payload})

con.commit()
chk = con.execute("pragma integrity_check").fetchone()[0]
if chk != "ok":
    die(f"sqlite integrity_check failed: {chk}")
con.close()

os.makedirs(os.path.dirname(PORTS_OUT) or ".", exist_ok=True)
# merge with any previous map
prev = []
if os.path.isfile(PORTS_OUT):
    prev = [ln.rstrip("\n") for ln in open(PORTS_OUT) if ln.strip() and not ln.startswith("#")]
by_cc = {}
for ln in prev + portfile_lines:
    by_cc[ln.split()[0]] = ln
with open(PORTS_OUT, "w") as f:
    f.write("# key  public_port  socks_port  outbound_tag  inbound_tag   (key = cc for WS, cc-tcp for TCP)\n")
    for ln in by_cc.values():
        f.write(ln + "\n")

print(f"CREATED {len(created)}  SKIPPED {len(skipped)}")
PY
}

run_xui_automation() {
  local map=$1 template_port=${2:-}
  if ! xui_present; then
    warn "3x-ui database not found at $XUI_DB"
    warn "پنل x-ui پیدا نشد. اول پنل را نصب کنید، بعد این دستور را بزنید:"
    warn "  sudo psiphon-multiloc xui"
    return 1
  fi
  if [ -z "$map" ]; then
    die "No port map given."
  fi
  log "This will STOP x-ui briefly, back up the database, write inbounds/outbounds/routing, then start x-ui again."
  log "پنل برای چند ثانیه متوقف می‌شود، از دیتابیس پشتیبان گرفته می‌شود، بعد اینباندها نوشته می‌شوند."
  if ! confirm "Apply x-ui changes now? / تغییرات پنل اعمال شود؟"; then
    warn "Skipped x-ui automation."
    return 1
  fi
  mkdir -p "$BACKUP_DIR"
  local bak
  bak="$BACKUP_DIR/x-ui-$(date +%Y%m%d-%H%M%S).db"
  if is_systemd; then
    systemctl stop x-ui
  fi
  cp -a "$XUI_DB" "$bak"
  ok "Backup: $bak"
  local rc=0
  if ! apply_xui_map "$map" "$template_port"; then
    rc=1
    warn "x-ui write failed. Restoring backup... / نوشتن ناموفق بود؛ در حال برگرداندن پشتیبان."
    cp -a "$bak" "$XUI_DB"
  fi
  if is_systemd; then
    systemctl start x-ui
  fi
  if [ "$rc" -ne 0 ]; then
    die "x-ui automation failed. Panel was restored from $bak"
  fi
  ok "x-ui updated and restarted. / پنل به‌روز و دوباره راه‌اندازی شد."
  ok "Backup kept at $bak"
  return 0
}

prompt_xui_map() {
  # Interactive mapper. Sets XUI_MAP_ARG and optionally XUI_TEMPLATE_PORT.
  if ! xui_present; then
    warn "x-ui is not installed on this server. Backend-only setup is complete."
    warn "پنل x-ui روی این سرور نیست. فقط بک‌اند نصب شد."
    warn "After you install 3x-ui, run:  multi xui"
    return 1
  fi
  log ""
  log ""
  log "========== Optional: auto-add inbounds to x-ui =========="
  log "==========  اتصال خودکار اینباندها به پنل x-ui  =========="
  log ""
  log "For every installed country the script can create:"
  log "  1) TWO public inbounds: VLESS + WebSocket (works through a CDN) and VLESS + TCP (direct)"
  log "     (TLS/certificate/clients are copied from a template inbound you pick)"
  log "  2) a SOCKS outbound   (to 127.0.0.1:400XX)"
  log "  3) routing rules      (each inbound -> that outbound)"
  log "برای هر کشور دو اینباند ساخته می‌شود: WebSocket (مناسب CDN) و TCP (مستقیم)، به‌علاوه خروجی SOCKS و قانون مسیریابی."
  log ""
  if ! confirm "Configure x-ui automatically now? / همین حالا پنل تنظیم شود؟"; then
    log "Skipped. You can do it later with:  multi xui"
    return 1
  fi
  if [ -t 0 ] && [ "$ASSUME_YES" != 1 ]; then
    local cans
    log "If you have a DOMAIN behind a CDN (Arvan / Cloudflare) answer y: ALL countries then work over WebSocket through the CDN on one port (nginx does the routing)."
    log "اگر دامنه‌ای داری که پشت CDN (آروان/کلودفلر) است، y بزن: همه کشورها روی یک پورت از CDN رد می‌شوند (nginx مسیریابی می‌کند)."
    read -r -p "Do you have a domain behind a CDN? [y/N]: " cans || cans=""
    case "$cans" in y|Y|yes|YES|بله) cdn_mux ""; return $? ;; esac
    log ""
  fi
  log ""
  log "---------- Step 1: existing inbounds / اینباندهای فعلی پنل ----------"
  log ""
  local lrc=0
  xui_list_inbounds || lrc=$?
  log ""
  if [ "$lrc" = 3 ]; then
    warn "Create ONE inbound in the x-ui panel first (e.g. VLESS + TLS on port 443), then run:  multi xui"
    warn "اول در پنل x-ui یک اینباند بساز (مثلاً VLESS + TLS روی پورت 443)، بعد دوباره: multi xui"
    return 1
  fi
  if [ -z "$XUI_TEMPLATE_PORT" ]; then
    if [ -t 0 ] && [ "$ASSUME_YES" != 1 ]; then
      local tp
      log "---------- Step 2: template inbound / اینباند الگو ----------"
      log ""
      log "Every new inbound is copied from this one (protocol, TLS, certificate, transport)."
      log "در این مرحله باید از قبل یک اینباند در پنل ساخته باشی؛ پورت آن اینباند را به‌عنوان الگو وارد کن."
      log ""
      read -r -p "Template inbound port (example: 443 — Enter=auto-pick VLESS+TLS): " tp || true
      XUI_TEMPLATE_PORT=${tp:-}
      log ""
    fi
  fi
  log "---------- Step 3: public port per country / پورت عمومی هر کشور ----------"
  log ""
  log "Enter the PUBLIC WebSocket (WS) port clients will connect to for each location."
  log "پورت عمومی WebSocket هر کشور را وارد کن (مثال: آلمان 2083). اینتر = خودکار، 0 = رد کردن."
  log ""
  if [ -t 0 ] && [ "$ASSUME_YES" != 1 ]; then
    local tans
    read -r -p "Also create a plain TCP (direct) inbound for each country? [Y/n] (its port is picked automatically = next free port after the WS port): " tans || tans=""
    case "$tans" in n|N|no|NO|خیر) WITH_TCP=0 ;; *) WITH_TCP=1 ;; esac
    log ""
  fi
  local panel_port
  panel_port=$(xui_panel_port)
  local map="" cc pub suggested ans total=0 idx=0
  if [ -f "$LOCFILE" ]; then
    total=$(awk 'NF && $1 !~ /^#/' "$LOCFILE" | wc -l)
    while read -r n p h cc _gm _rest; do
      case "${n:-}" in ''|\#*) continue ;; esac
      idx=$((idx + 1))
      cc=$(normalize_cc "${cc:-$n}")
      suggested=${CC_SUGGESTED[$cc]:-0}
      if [ -t 0 ] && [ "$ASSUME_YES" != 1 ]; then
        read -r -p "  [${idx}/${total}] Enter public WS port for $(label_en "$cc")  (example: ${suggested} — Enter=auto, 0=skip): " ans || true
      else
        ans=""
      fi
      case "${ans:-}" in
        0|skip|n|N|none|"-") continue ;;
        "") pub=$suggested ;;
        *) pub=$ans ;;
      esac
      if ! echo "$pub" | grep -qE '^[0-9]+$' || [ "$pub" -lt 1 ] || [ "$pub" -gt 65535 ]; then
        warn "Invalid port '$pub' — skipped $cc."
        continue
      fi
      if [ -n "$panel_port" ] && [ "$pub" = "$panel_port" ]; then
        warn "Port $pub is the x-ui PANEL port — skipped $cc. / این پورت مال خود پنل است؛ رد شد."
        continue
      fi
      if [ -n "$map" ]; then map="${map},"; fi
      map="${map}${cc}=${pub}"
    done < "$LOCFILE"
  fi
  # WARP (2053 is the default panel port, so suggest 2054)
  local wdef=2054
  if [ -n "$panel_port" ] && [ "$panel_port" = "$wdef" ]; then wdef=2055; fi
  ans=""
  if [ -t 0 ] && [ "$ASSUME_YES" != 1 ]; then
    read -r -p "  [WARP] Enter public WS port for 🌐 WARP (Cloudflare)  (example: ${wdef} — Enter=auto, 0=skip): " ans || true
  fi
  case "${ans:-}" in
    0|skip|n|N|none|"-") ;;
    "") map="${map:+$map,}WARP=${wdef}" ;;
    *)
      if echo "$ans" | grep -qE '^[0-9]+$' && [ "$ans" != "$panel_port" ]; then
        map="${map:+$map,}WARP=${ans}"
      else
        warn "Invalid or panel port — WARP skipped."
      fi
      ;;
  esac
  log ""
  if [ -z "$map" ]; then
    warn "No ports were chosen. / هیچ پورتی انتخاب نشد."
    return 1
  fi
  log "Plan / نگاشت:  $map"
  log ""
  run_xui_automation "$map" "$XUI_TEMPLATE_PORT"
}


# ---------------------------------------------------------------------------
# OPTIONAL: Enable CDN with a domain  (TLS + SNI + ALPN on x-ui inbounds)
# Only runs when the user picks it (menu 8, or:  multi cdn <domain>).
# ---------------------------------------------------------------------------
CDN_CERT=""
CDN_KEY=""
CDN_ONLY_CREATED=0
CDN_MUX=0
CDN_PORT=443
CDN_BACKUP_DIR="${PREFIX}/root/backups"

valid_domain() {
  echo "$1" | grep -qE '^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$'
}

acme_bin() {
  if command -v acme.sh >/dev/null 2>&1; then
    command -v acme.sh
  elif [ -x "${HOME:-/root}/.acme.sh/acme.sh" ]; then
    echo "${HOME:-/root}/.acme.sh/acme.sh"
  elif [ -x /root/.acme.sh/acme.sh ]; then
    echo /root/.acme.sh/acme.sh
  fi
}

# Issue a Let's Encrypt cert (standalone :80, ec-256) and install it for $1 (domain).
# Sets CDN_CERT / CDN_KEY. Returns 1 on any failure (nothing else is changed).
cdn_issue_cert() {
  local domain=$1 acme dir
  acme=$(acme_bin)
  [ -n "$acme" ] || return 1
  dir="${PREFIX}/etc/ssl/${domain}"
  if ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE '[:.]80$'; then
    warn "Port 80 is in use; the standalone certificate request will probably fail."
    warn "پورت 80 اشغال است؛ ممکن است دریافت گواهی ناموفق شود (سرویس روی پورت 80 را موقتاً خاموش کن)."
  fi
  log "Requesting a Let's Encrypt certificate for $domain (standalone, port 80)..."
  log "در حال گرفتن گواهی Let's Encrypt برای $domain ..."
  if ! "$acme" --issue -d "$domain" --standalone -k ec-256 --server letsencrypt; then
    # exit code 2 = "certificate still valid, skipping": fine if it is already issued
    if [ ! -d "${HOME:-/root}/.acme.sh/${domain}_ecc" ] && [ ! -d "/root/.acme.sh/${domain}_ecc" ]; then
      return 1
    fi
    log "Using the existing certificate for $domain."
  fi
  mkdir -p "$dir"
  if ! "$acme" --install-cert -d "$domain" --ecc \
        --fullchain-file "$dir/fullchain.pem" --key-file "$dir/privkey.pem" \
        --reloadcmd "systemctl restart x-ui 2>/dev/null || systemctl restart xray 2>/dev/null || true; systemctl reload nginx 2>/dev/null || true"; then
    return 1
  fi
  chmod 600 "$dir/privkey.pem" 2>/dev/null || true
  CDN_CERT="$dir/fullchain.pem"
  CDN_KEY="$dir/privkey.pem"
  return 0
}

# Check that cert + key exist, are non-empty and (when openssl is there) belong together.
cdn_check_cert_files() {
  local c=$1 k=$2
  if [ ! -s "$c" ]; then warn "Certificate file not found or empty: $c / فایل گواهی پیدا نشد."; return 1; fi
  if [ ! -s "$k" ]; then warn "Key file not found or empty: $k / فایل کلید پیدا نشد."; return 1; fi
  if command -v openssl >/dev/null 2>&1; then
    local a b
    a=$(openssl x509 -in "$c" -noout -pubkey 2>/dev/null | openssl md5 2>/dev/null || true)
    b=$(openssl pkey -in "$k" -pubout 2>/dev/null | openssl md5 2>/dev/null || true)
    if [ -z "$a" ] || [ -z "$b" ] || [ "$a" != "$b" ]; then
      warn "The certificate and the key do not match (or are unreadable). / گواهی و کلید با هم جور نیستند."
      return 1
    fi
  fi
  return 0
}

# Writes TLS settings into x-ui inbounds. Caller backs up the DB and stops x-ui.
apply_xui_tls() {
  local domain=$1 cert=$2 key=$3 only_created=$4 cdn_port=${5:-443}
  python3 - "$XUI_DB" "$domain" "$cert" "$key" "$only_created" "$XUI_PORTS" "$cdn_port" <<'PY'
import json, os, secrets, sqlite3, sys

DB, DOMAIN, CERT, KEY, ONLY_CREATED, PORTS, CDN_PORT = sys.argv[1:8]
CDN_PORT = int(CDN_PORT)
wanted_tags = None
if ONLY_CREATED == "1":
    wanted_tags = set()
    if os.path.isfile(PORTS):
        for ln in open(PORTS):
            p = ln.split()
            if p and not ln.startswith("#") and len(p) >= 5:
                wanted_tags.add(p[4])

TLS_PROTOCOLS = {"vless", "vmess", "trojan", "shadowsocks"}
con = sqlite3.connect(DB)
con.row_factory = sqlite3.Row
updated, skipped = [], []
used_paths = set()
for _r in con.execute("select stream_settings from inbounds"):
    try:
        _p = (json.loads(_r[0] or "{}").get("wsSettings") or {}).get("path")
        if _p and _p != "/":
            used_paths.add(_p)
    except Exception:
        pass

def new_path(port):
    while True:
        p = "/" + secrets.token_hex(4) + "-" + str(port)
        if p not in used_paths:
            used_paths.add(p)
            return p

ws_count = 0
for r in con.execute("select id, port, remark, protocol, stream_settings, tag, listen from inbounds order by port").fetchall():
    label = f"{r['port']} {r['remark'] or ''}".strip()
    if wanted_tags is not None and r["tag"] not in wanted_tags:
        continue
    if (r["listen"] or "") == "127.0.0.1":
        skipped.append((label, "behind the nginx reverse proxy (multi cdn --mux); left untouched"))
        continue
    if (r["protocol"] or "") not in TLS_PROTOCOLS:
        skipped.append((label, "protocol has no TLS"))
        continue
    try:
        ss = json.loads(r["stream_settings"] or "{}")
    except Exception:
        skipped.append((label, "unreadable stream settings"))
        continue
    if ss.get("security") == "reality":
        skipped.append((label, "Reality inbound (left untouched)"))
        continue
    ss.setdefault("network", "tcp")
    tls = ss.get("tlsSettings") if isinstance(ss.get("tlsSettings"), dict) else {}
    tls.setdefault("minVersion", "1.2")
    tls.setdefault("maxVersion", "1.3")
    tls.setdefault("cipherSuites", "")
    tls.setdefault("rejectUnknownSni", False)
    tls.setdefault("disableSystemRoot", False)
    tls.setdefault("enableSessionResumption", False)
    tls["serverName"] = DOMAIN
    is_ws = (ss.get("network") or "tcp") == "ws"
    # WebSocket through a CDN needs http/1.1; plain TCP keeps h2 + http/1.1
    tls["alpn"] = ["http/1.1"] if is_ws else ["h2", "http/1.1"]
    tls["certificates"] = [{
        "certificateFile": CERT,
        "keyFile": KEY,
        "ocspStapling": 3600,
        "oneTimeLoading": False,
        "usage": "encipherment",
        "buildChain": False,
    }]
    cs = tls.get("settings") if isinstance(tls.get("settings"), dict) else {}
    cs.setdefault("allowInsecure", False)
    cs.setdefault("fingerprint", "chrome")
    cs["serverName"] = DOMAIN
    tls["settings"] = cs
    ss["security"] = "tls"
    ss["tlsSettings"] = tls
    ss.pop("realitySettings", None)
    kind = "tcp/other: TLS + SNI only"
    if is_ws:
        # WebSocket inbound: CDN-ready. Keep its path (generate one if missing), Host = domain.
        ws = ss.get("wsSettings") if isinstance(ss.get("wsSettings"), dict) else {}
        ws.setdefault("acceptProxyProtocol", False)
        if not ws.get("path") or ws.get("path") == "/":
            ws["path"] = new_path(r["port"])
        ws["host"] = DOMAIN
        hdrs = ws.get("headers") if isinstance(ws.get("headers"), dict) else {}
        hdrs["Host"] = DOMAIN
        ws["headers"] = hdrs
        ss["wsSettings"] = ws
        # External Proxy: the client link address/port. The CDN's public HTTPS port, not the inbound's own port.
        # forceTls "same" keeps the inbound's own TLS.
        ss["externalProxy"] = [{
            "forceTls": "same",
            "dest": DOMAIN,
            "port": CDN_PORT,
            "remark": "",
        }]
        ws_count += 1
        kind = f"ws: path {ws['path']}, Host {DOMAIN}, link port {CDN_PORT}"
    else:
        # direct (non-WS) inbound: its link must keep pointing at the server, not at the CDN
        eps = ss.get("externalProxy")
        if isinstance(eps, list) and all(isinstance(e, dict) and e.get("dest") == DOMAIN for e in eps):
            ss.pop("externalProxy", None)
    con.execute("update inbounds set stream_settings=? where id=?", (json.dumps(ss, ensure_ascii=False), r["id"]))
    updated.append(f"{label}  [{kind}]")
con.commit()
chk = con.execute("pragma integrity_check").fetchone()[0]
if chk != "ok":
    print("[ERROR] sqlite integrity_check failed:", chk, file=sys.stderr)
    sys.exit(1)
con.close()
print(f"UPDATED {len(updated)}")
print(f"WSCOUNT {ws_count}")
for u in updated:
    print(f"  [OK] {u}")
for s, why in skipped:
    print(f"  [skip] {s}: {why}")
PY
}

# Full flow. $1 = domain (optional; asked when empty). Returns to the caller on any failure.
# Gets (or issues) the TLS certificate for $1 and sets CDN_CERT / CDN_KEY. Returns 1 on failure.
cdn_prepare_cert() {
  local domain=$1 acme choice cert="$CDN_CERT" key="$CDN_KEY"
  if [ -z "$cert" ] || [ -z "$key" ]; then
    acme=$(acme_bin)
    choice=""
    if [ -t 0 ] && [ "$ASSUME_YES" != 1 ]; then
      log ""
      log "---------- TLS certificate / گواهی TLS ----------"
      log ""
      if [ -n "$acme" ]; then
        log "  1) Issue a new certificate automatically with acme.sh (port 80 must be free, domain must point to this server)"
        log "     گرفتن خودکار گواهی با acme.sh (دامنه باید به همین سرور اشاره کند)"
        log "  2) I already have a certificate + key files"
        log "     گواهی و کلید را از قبل دارم"
        read -r -p "Your choice [1-2] (Enter=1): " choice || choice=""
        choice=${choice:-1}
      else
        log "acme.sh was not found, so please give existing certificate files."
        log "acme.sh نصب نیست؛ مسیر فایل‌های گواهی و کلید را وارد کن."
        choice=2
      fi
    else
      if [ -n "$acme" ]; then choice=1; else choice=2; fi
    fi
    if [ "$choice" = 1 ]; then
      if ! cdn_issue_cert "$domain"; then
        warn "Certificate request FAILED. Check that $domain points to this server (turn the CDN cloud icon OFF while issuing) and port 80 is free."
        warn "گرفتن گواهی ناموفق بود. مطمئن شو دامنه به آی‌پی همین سرور اشاره می‌کند (موقع گرفتن گواهی ابر CDN را خاموش کن) و پورت 80 آزاد است."
        return 1
      fi
      cert=$CDN_CERT; key=$CDN_KEY
    else
      if [ ! -t 0 ]; then
        warn "Give --cert FILE and --key FILE. / مسیر گواهی و کلید را با --cert و --key بده."
        return 1
      fi
      log ""
      read -r -p "Certificate file (example: /etc/ssl/${domain}/fullchain.pem): " cert || cert=""
      read -r -p "Private key file (example: /etc/ssl/${domain}/privkey.pem): " key || key=""
    fi
  fi
  if ! cdn_check_cert_files "$cert" "$key"; then
    return 1
  fi
  CDN_CERT=$cert; CDN_KEY=$key
  return 0
}

# ---------------------------------------------------------------------------
# CDN multiplex mode: ALL countries over WebSocket through ONE CDN port.
# A CDN (Arvan, Cloudflare) proxies only a few HTTPS ports and forwards
# client:PORT -> origin:SAME PORT, so 28 countries cannot have 28 CDN ports.
# Fix: nginx listens on ONE supported port (default 443), terminates TLS with
# your domain certificate, and routes by WebSocket PATH to every country's
# xray inbound (which listens only on 127.0.0.1). Plain TCP inbounds stay
# public (direct, by server IP) because raw TCP cannot pass through a CDN.
# ---------------------------------------------------------------------------
MUX_HTTPS_PORTS="443 8443 2053 2083 2087 2096"   # the CDN edge speaks TLS on these
MUX_HTTP_PORTS="80 8080 8880 2052 2082 2086 2095" # the CDN edge speaks PLAIN HTTP on these (no TLS handshake!)
MUX_SUPPORTED_PORTS="$MUX_HTTPS_PORTS $MUX_HTTP_PORTS"
CDN_TLS=auto          # auto | on | off : does the client talk TLS to the CDN on the CDN port?
CDN_EXTRA_PORTS=""    # extra TLS ports nginx also listens on (e.g. 443); each gets its own link in the panel
MUX_TLS_ON=1
NGINX_CONF="${PREFIX}/etc/nginx/conf.d/vpn-multi-location.conf"
CDN_SERVER_IP=""
MUX_DOMAIN=""
MUX_CDN_LIST=""
MUX_DIRECT_LIST=""

detect_server_ip() {
  local u addr=""
  for u in https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com; do
    addr=$(curl -4 -fsS -m 6 "$u" 2>/dev/null | tr -d '[:space:]') || addr=""
    if echo "$addr" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then echo "$addr"; return 0; fi
  done
  addr=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}') || addr=""
  [ -n "$addr" ] && echo "$addr"
  return 0
}

valid_ipv4() {
  echo "${1:-}" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  local o
  for o in $(echo "$1" | tr '.' ' '); do [ "$o" -le 255 ] || return 1; done
  return 0
}

xui_setting() {
  python3 - "$XUI_DB" "$1" <<'PY' 2>/dev/null || true
import sqlite3, sys
try:
    con = sqlite3.connect(sys.argv[1])
    r = con.execute("select value from settings where key=?", (sys.argv[2],)).fetchone()
    print(r[0] if r else "")
except Exception:
    print("")
PY
}

# Who listens on a TCP port? (prints the process names; empty if free)
port_owner() {
  ss -ltnpH "sport = :$1" 2>/dev/null | sed -n 's/.*users:(("\([^"]*\)".*/\1/p' | sort -u | tr '\n' ' '
}

mux_install_nginx() {
  if command -v nginx >/dev/null 2>&1; then return 0; fi
  if [ -n "$PREFIX" ]; then return 0; fi
  log "Installing nginx (reverse proxy for the CDN port)... / در حال نصب nginx ..."
  if ! DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nginx >/dev/null 2>&1; then
    apt-get update -qq >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nginx >/dev/null 2>&1 || return 1
  fi
  MUX_NGINX_FRESH=1
  return 0
}
MUX_NGINX_FRESH=0

# Generate the nginx config from the x-ui database: one exact-match location per
# WebSocket inbound that listens on 127.0.0.1.
mux_render_nginx() {
  local domain=$1 cert=$2 key=$3 port=$4 tls=${5:-1} extras=${6:-}
  python3 - "$XUI_DB" "$domain" "$cert" "$key" "$port" "$tls" "$extras" <<'PY'
import json, sqlite3, sys
db, domain, cert, key, port, tls, extras = sys.argv[1:8]
listen_ports = [(int(port), tls != "0")] + [(int(x), True) for x in extras.replace(",", " ").split() if x.isdigit() and x != port]
con = sqlite3.connect(db)
rows = []
for iid, remark, lport, listen, ss in con.execute("select id, remark, port, listen, stream_settings from inbounds order by port"):
    try:
        s = json.loads(ss or "{}")
    except Exception:
        continue
    if s.get("network") != "ws":
        continue
    sec = s.get("security") or "none"
    path = (s.get("wsSettings") or {}).get("path") or ""
    if not path.startswith("/"):
        continue
    if (listen or "") == "127.0.0.1" and sec == "none":
        rows.append((path, lport, remark or "", "http"))
    elif sec == "tls" and (listen or "") in ("", "0.0.0.0"):
        # an existing public WS+TLS inbound whose link already says domain:cdn-port: reach it through nginx too
        ep = (s.get("externalProxy") or [{}])[0]
        if ep.get("dest") == domain and int(ep.get("port") or 0) in [lp for lp, _t in listen_ports]:
            rows.append((path, lport, remark or "", "https"))
out = []
out.append("# Managed by VPN Multi-Location (multi cdn --mux). Regenerated on every run; do not edit by hand.")
locs = []
for path, lport, remark, scheme in rows:
    locs.append("")
    locs.append(f"    # {remark or 'WebSocket'}")
    locs.append(f"    location = {path} {{")
    locs.append(f"        proxy_pass {scheme}://127.0.0.1:{lport};")
    if scheme == "https":
        locs.append("        proxy_ssl_server_name on;")
        locs.append(f"        proxy_ssl_name {domain};")
    locs.append("        proxy_http_version 1.1;")
    locs.append("        proxy_set_header Upgrade $http_upgrade;")
    locs.append('        proxy_set_header Connection "upgrade";')
    locs.append(f"        proxy_set_header Host {domain};")
    locs.append("        proxy_set_header X-Real-IP $remote_addr;")
    locs.append("        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;")
    locs.append("        proxy_read_timeout 86400s;")
    locs.append("        proxy_send_timeout 86400s;")
    locs.append("        proxy_buffering off;")
    locs.append("    }")
for lp, use_tls in listen_ports:
    out.append("server {")
    out.append(f"    listen {lp}{' ssl' if use_tls else ''} default_server;")
    out.append(f"    server_name {domain};")
    if use_tls:
        out.append(f"    ssl_certificate {cert};")
        out.append(f"    ssl_certificate_key {key};")
        out.append("    ssl_protocols TLSv1.2 TLSv1.3;")
        out.append(f"    ssl_session_cache shared:vml_ssl_{lp}:10m;")
        out.append("    ssl_session_timeout 1d;")
    out.append("    location / { return 404; }")
    out.extend(locs)
    out.append("}")
print("\n".join(out))
sys.stderr.write(f"{len(rows)}\n")
PY
}

mux_nginx_apply() {
  local domain=$1 cert=$2 key=$3 port=$4 tmp bak="" n
  mux_install_nginx || { warn "Could not install nginx. / نصب nginx ناموفق بود."; return 1; }
  tmp=$(mktemp)
  n=$(mux_render_nginx "$domain" "$cert" "$key" "$port" "$MUX_TLS_ON" "$CDN_EXTRA_PORTS" 2>&1 >"$tmp" | tail -1)
  mkdir -p "$(dirname "$NGINX_CONF")"
  if [ -f "$NGINX_CONF" ]; then
    mkdir -p "$BACKUP_DIR"
    bak="$BACKUP_DIR/nginx-vpn-multi-location-$(date +%Y%m%d-%H%M%S).conf"
    cp -a "$NGINX_CONF" "$bak"
  fi
  cp "$tmp" "$NGINX_CONF"; rm -f "$tmp"
  if [ "$MUX_NGINX_FRESH" = 1 ]; then
    # the distro default site would also answer on port 80; remove it only when WE just installed nginx
    rm -f "${PREFIX}/etc/nginx/sites-enabled/default"
  fi
  if command -v nginx >/dev/null 2>&1 && [ -z "$PREFIX" ]; then
    if ! nginx -t >/dev/null 2>&1; then
      warn "nginx -t failed with the new config:"
      nginx -t 2>&1 | sed 's/^/    /' >&2 || true
      if [ -n "$bak" ]; then cp -a "$bak" "$NGINX_CONF"; else rm -f "$NGINX_CONF"; fi
      return 1
    fi
    if is_systemd; then
      systemctl enable nginx >/dev/null 2>&1 || true
      if systemctl is-active --quiet nginx; then systemctl reload nginx; else systemctl start nginx; fi
      if ! systemctl is-active --quiet nginx; then
        warn "nginx did not start. Check: journalctl -u nginx -n 30"
        return 1
      fi
    fi
  fi
  ok "nginx: port $port -> ${n:-?} WebSocket paths ($NGINX_CONF)"
  return 0
}

# Interactive/one-shot setup: each country is "cdn" (WebSocket through the CDN via nginx),
# "direct" (plain TLS TCP on its own public port, linked by server IP) or "both".
cdn_mux() {
  local domain=${1:-} ans cport tp panel_port sub_port ip map="" cc idx=0 n p h
  local default_mode=both need_cdn=0 mode owner key prev used
  local -a ccs=()
  local -A mode_of=()
  need_root
  if ! xui_present; then
    warn "x-ui database not found at $XUI_DB. Install the panel first. / پنل x-ui پیدا نشد."
    return 1
  fi
  log ""
  log "========== Hybrid setup: CDN and/or direct per country =========="
  log "==========   حالت ترکیبی: هر کشور CDN یا مستقیم یا هر دو   =========="
  log ""
  log "A CDN proxies only a few HTTPS ports, so every CDN country shares ONE port:"
  log "  - cdn    : WebSocket inbound on 127.0.0.1 behind nginx (your domain certificate), routed by a unique PATH. Link = domain:CDN-port."
  log "  - direct : plain TCP+TLS inbound on its own public port, no CDN. Link = server IP:port."
  log "  - both   : the two inbounds above for the same country."
  log "CDN فقط چند پورت را عبور می‌دهد؛ پس همهٔ کشورهای cdn روی یک پورت هستند و nginx با مسیر (path) تقسیم می‌کند."
  log "  cdn: WebSocket پشت nginx روی 127.0.0.1 — direct: TCP+TLS مستقیم روی پورت خودش با آی‌پی سرور — both: هر دو."
  log ""
  if [ -z "$domain" ]; then
    if [ ! -t 0 ]; then die "Usage: multi cdn <domain> --mux"; fi
    read -r -p "Domain / دامنه (example: cdn.example.ir — Enter=cancel): " domain || domain=""
    [ -n "$domain" ] || { log "Cancelled. / لغو شد."; return 0; }
  fi
  domain=$(echo "$domain" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
  if ! valid_domain "$domain"; then
    warn "Invalid domain: $domain / دامنه معتبر نیست."
    return 1
  fi

  # certificate (used by nginx AND by the direct TLS inbounds)
  if ! cdn_prepare_cert "$domain"; then
    warn "Nothing was changed. / هیچ تغییری اعمال نشد."
    return 1
  fi

  # which countries are installed
  if [ -n "$XUI_MAP_ARG" ]; then
    map=$XUI_MAP_ARG
    # need nginx unless every entry is "direct:PORT"
    need_cdn=0
    local entry
    for entry in $(echo "$map" | tr ',;' '  '); do
      case "$(echo "${entry#*=}" | tr '[:upper:]' '[:lower:]')" in direct:*) ;; *) need_cdn=1 ;; esac
    done
  else
    while read -r n p h cc _rest; do
      case "${n:-}" in ''|\#*) continue ;; esac
      ccs+=("$(normalize_cc "${cc:-$n}")")
    done < "$LOCFILE"
    ccs+=(WARP)
    [ "${#ccs[@]}" -gt 1 ] || { warn "No countries installed. Install some first. / کشوری نصب نشده."; return 1; }
    # decide the mode of every country
    if [ -n "$MUX_CDN_LIST$MUX_DIRECT_LIST" ]; then
      default_mode=both
    elif [ -t 0 ] && [ "$ASSUME_YES" != 1 ]; then
      log ""
      log "Mode for the countries: c = CDN only, d = direct only, b = both (Enter=b)"
      log "حالت کشورها: c فقط CDN، d فقط مستقیم، b هر دو (اینتر = هر دو)"
      read -r -p "Default mode for ALL countries [c/d/b]: " ans || ans=""
      case "$ans" in c|C|cdn) default_mode=cdn ;; d|D|direct) default_mode=direct ;; *) default_mode=both ;; esac
    fi
    for cc in "${ccs[@]}"; do mode_of[$cc]=$default_mode; done
    if [ -n "$MUX_CDN_LIST$MUX_DIRECT_LIST" ]; then
      local c
      for c in $(echo "$MUX_CDN_LIST" | tr ',;' '  '); do mode_of[$(normalize_cc "$c")]=cdn; done
      for c in $(echo "$MUX_DIRECT_LIST" | tr ',;' '  '); do
        c=$(normalize_cc "$c")
        if [ "${mode_of[$c]:-}" = cdn ] && echo ",$MUX_CDN_LIST," | grep -qiE ",$c,"; then mode_of[$c]=both; else mode_of[$c]=direct; fi
      done
    elif [ -t 0 ] && [ "$ASSUME_YES" != 1 ]; then
      read -r -p "Choose the mode per country one by one? [y/N]: " ans || ans=""
      case "$ans" in
        y|Y|yes)
          for cc in "${ccs[@]}"; do
            read -r -p "  $(label_en "$cc") [c/d/b] (Enter=${default_mode}): " ans || ans=""
            case "$ans" in c|C) mode_of[$cc]=cdn ;; d|D) mode_of[$cc]=direct ;; b|B) mode_of[$cc]=both ;; esac
          done
          ;;
      esac
    fi
    for cc in "${ccs[@]}"; do
      case "${mode_of[$cc]}" in cdn|both) need_cdn=1 ;; esac
    done
  fi

  # CDN / nginx port (only when at least one country uses the CDN)
  cport=$CDN_PORT
  panel_port=$(xui_panel_port)
  sub_port=$(xui_setting subPort)
  if [ "$need_cdn" = 1 ]; then
    if [ -t 0 ] && [ "$ASSUME_YES" != 1 ]; then
      log ""
      log "The CDN port is the port clients use AND the port nginx listens on (the CDN forwards the same port to your server)."
      log "  TLS ports  : $MUX_HTTPS_PORTS   (client <-> CDN is encrypted)"
      log "  plain ports: $MUX_HTTP_PORTS   (the CDN edge speaks plain HTTP: NO TLS handshake is possible there)"
      log "پورت CDN: پورتی که کلاینت وصل می‌شود و nginx روی همان گوش می‌دهد. پورت‌های TLS: $MUX_HTTPS_PORTS — پورت‌های بدون TLS (HTTP ساده): $MUX_HTTP_PORTS"
      read -r -p "CDN port (Enter=${CDN_PORT}): " ans || ans=""
      cport=${ans:-$CDN_PORT}
    fi
    if ! echo "$cport" | grep -qE '^[0-9]+$' || [ "$cport" -lt 1 ] || [ "$cport" -gt 65535 ]; then
      warn "Invalid port: $cport"; return 1
    fi
    if ! echo " $MUX_SUPPORTED_PORTS " | grep -q " $cport "; then
      warn "Port $cport is not a port that Arvan/Cloudflare proxy ($MUX_SUPPORTED_PORTS). The CDN will NOT forward it."
      warn "پورت $cport جزو پورت‌های قابل عبور CDN نیست؛ CDN آن را عبور نمی‌دهد."
      confirm "Use it anyway? / با این حال ادامه بدهم؟" || return 1
    fi
    # TLS or plain between the client and the CDN edge?
    case "$CDN_TLS" in
      on|1|yes) MUX_TLS_ON=1 ;;
      off|0|no) MUX_TLS_ON=0 ;;
      *) if echo " $MUX_HTTP_PORTS " | grep -q " $cport "; then MUX_TLS_ON=0; else MUX_TLS_ON=1; fi ;;
    esac
    if [ "$MUX_TLS_ON" = 1 ] && echo " $MUX_HTTP_PORTS " | grep -q " $cport "; then
      warn "Port $cport is a PLAIN-HTTP port on the CDN edge: a TLS client will fail the handshake there (tested on Arvan: 'wrong version number')."
      warn "پورت $cport در لبهٔ CDN بدون TLS است؛ کلاینت TLS آنجا وصل نمی‌شود. از --cdn-tls off استفاده کن یا پورت TLS (مثل 443 یا 8443) بگیر."
      confirm "Keep TLS on this port anyway? / با این حال TLS بماند؟" || return 1
    fi
    if [ "$MUX_TLS_ON" = 0 ]; then
      log "Port $cport: client <-> CDN is PLAIN WebSocket (no TLS). The VLESS stream is not encrypted on that leg;"
      log "  to also offer an encrypted link add  --cdn-extra-ports 443  (TLS, one more link per WebSocket inbound)."
      log "پورت $cport بدون TLS است (WebSocket ساده). برای لینک رمزنگاری‌شده کنارش:  --cdn-extra-ports 443"
    fi
    if [ "$cport" = "$panel_port" ] || [ "$cport" = "$sub_port" ]; then
      warn "Port $cport is used by the x-ui panel/subscription. Pick another CDN port."
      warn "پورت $cport مال پنل/ساب x-ui است؛ پورت دیگری انتخاب کن."
      return 1
    fi
    CDN_PORT=$cport
    local xp
    CDN_EXTRA_PORTS=$(echo "$CDN_EXTRA_PORTS" | tr ',;' '  ' | xargs -r -n1 2>/dev/null | grep -vx "$cport" | tr '\n' ',' | sed 's/,$//' || true)
    for xp in $cport $(echo "$CDN_EXTRA_PORTS" | tr ',' ' '); do
      if ! echo "$xp" | grep -qE '^[0-9]+$' || [ "$xp" = "$panel_port" ] || [ "$xp" = "$sub_port" ]; then
        warn "Bad or reserved CDN port: $xp"; return 1
      fi
      owner=$(port_owner "$xp")
      if [ -n "$owner" ] && ! echo "$owner" | grep -q nginx; then
        warn "Port $xp is already used by: $owner"
        warn "Free it first (for example move that x-ui inbound to another port) or choose another CDN port."
        warn "پورت $xp الان در اختیار «$owner» است. آن را آزاد کن (مثلاً اینباند x-ui را به پورت دیگر ببر) یا پورت دیگری بگیر."
        return 1
      fi
    done
  fi

  # server IP (direct links must use it: the domain is CDN-proxied)
  ip=${CDN_SERVER_IP:-$(detect_server_ip)}
  if [ -t 0 ] && [ "$ASSUME_YES" != 1 ]; then
    read -r -p "Server public IP for the direct links (Enter=${ip:-?}): " ans || ans=""
    ip=${ans:-$ip}
  fi
  if ! valid_ipv4 "$ip"; then
    warn "Could not determine a valid server IPv4 (got '${ip}'). Use: --server-ip A.B.C.D"
    return 1
  fi
  CDN_SERVER_IP=$ip

  # build the map: CC=cdn | CC=direct:PORT | CC=PORT (both). TCP port: previous run -> WS suggestion + 1
  if [ -z "$XUI_MAP_ARG" ]; then
    used=" $cport $panel_port $sub_port "
    for cc in "${ccs[@]}"; do
      mode=${mode_of[$cc]}
      if [ "$mode" = cdn ]; then
        map="${map:+$map,}${cc}=cdn"
        continue
      fi
      key=$(cc_lower "$cc")-tcp
      prev=$(awk -v k="$key" '$1==k {print $2; exit}' "$XUI_PORTS" 2>/dev/null || true)
      if [ "$cc" = WARP ]; then tp=${prev:-2055}; else tp=${prev:-$(( ${CC_SUGGESTED[$cc]:-2082} + 1 ))}; fi
      while echo "$used" | grep -q " $tp "; do tp=$((tp + 1)); done
      used="$used$tp "
      if [ "$mode" = direct ]; then map="${map:+$map,}${cc}=direct:${tp}"; else map="${map:+$map,}${cc}=${tp}"; fi
    done
  fi

  log ""
  log "Plan / برنامه:"
  log "  domain          : $domain"
  if [ "$need_cdn" = 1 ]; then
    log "  CDN/nginx port  : $cport  ($( [ "$MUX_TLS_ON" = 1 ] && echo 'TLS' || echo 'plain WebSocket, no TLS' ), path routing)${CDN_EXTRA_PORTS:+  + extra TLS ports: $CDN_EXTRA_PORTS}"
  else
    log "  CDN/nginx port  : not needed (all countries are direct)"
  fi
  log "  server IP       : $ip   (used in the direct links)"
  log "  map             : $map"
  log "      CC=cdn -> WebSocket via CDN only | CC=direct:PORT -> TCP direct only | CC=PORT -> WebSocket via CDN + TCP direct on PORT"
  log "  The old country inbounds made by this script are REPLACED (WebSocket paths are kept); your own inbounds are not touched."
  log "  اینباندهای قبلی کشورها که این اسکریپت ساخته جایگزین می‌شوند (مسیر WS حفظ می‌شود)؛ اینباندهای خودت دست نمی‌خورد."
  log ""

  MUX_DOMAIN=$domain
  run_xui_automation "$map" "$XUI_TEMPLATE_PORT" || { MUX_DOMAIN=""; return 1; }
  MUX_DOMAIN=""
  if [ "$need_cdn" = 1 ] || [ -f "$NGINX_CONF" ]; then
    if ! mux_nginx_apply "$domain" "$CDN_CERT" "$CDN_KEY" "$cport"; then
      warn "x-ui inbounds are written, but nginx was NOT configured. Fix the problem above and run again:  multi cdn $domain --mux"
      return 1
    fi
  fi
  mux_summary "$domain" "$cport" "$ip" "$need_cdn"
}

mux_summary() {
  local domain=$1 cport=$2 ip=$3 need_cdn=${4:-1}
  log ""
  log "================================================================"
  ok "Done / انجام شد"
  if [ "$MUX_TLS_ON" = 1 ]; then
    log "  cdn    countries:  address ${domain}  port ${cport}  TLS  SNI/Host ${domain}  path = per-country (see the panel link)"
  else
    log "  cdn    countries:  address ${domain}  port ${cport}  NO TLS (plain ws)  Host ${domain}  path = per-country (see the panel link)"
  fi
  log "  direct countries:  address ${ip}  port = per-country  TLS (SNI ${domain})"
  log ""
  if [ "$need_cdn" = 1 ]; then
    log "In your CDN panel (Arvan) you must (for the cdn countries):"
    log "  1) DNS: record  ${domain}  (type A)  ->  ${ip}  with the CLOUD / proxy icon ON"
    log "  2) CDN settings: enable WebSocket support"
    if [ "$MUX_TLS_ON" = 1 ]; then
      log "  3) HTTPS port ${cport} must be one the CDN proxies ($MUX_HTTPS_PORTS)"
      log "  4) Connection to the origin: HTTPS (the origin certificate is the one for ${domain})"
      log "در پنل آروان: ۱) رکورد A دامنه به ${ip} با ابر روشن  ۲) فعال‌کردن WebSocket  ۳) پورت ${cport} از پورت‌های TLS مجاز  ۴) ارتباط با مبدأ: HTTPS"
    else
      log "  3) port ${cport} is a PLAIN-HTTP CDN port: clients connect WITHOUT TLS (security none)"
      log "  4) Connection to the origin: HTTP (nginx listens in plain HTTP on ${cport})"
      log "در پنل آروان: ۱) رکورد A دامنه به ${ip} با ابر روشن  ۲) فعال‌کردن WebSocket  ۳) پورت ${cport} بدون TLS است (کلاینت security=none)  ۴) ارتباط با مبدأ: HTTP"
    fi
    [ -z "$CDN_EXTRA_PORTS" ] || log "  extra TLS port(s) ${CDN_EXTRA_PORTS}: encrypted alternative link for every WebSocket inbound"
  fi
  log "Open the direct TCP ports in the server firewall. / پورت‌های TCP مستقیم را در فایروال باز کن."
  log "================================================================"
}

menu_cdn() {
  local c
  log ""
  log "  1) All countries through the CDN on ONE port (nginx path routing)  — recommended"
  log "     همه کشورها از CDN روی یک پورت (nginx) — پیشنهادی"
  log "  2) Only add TLS + domain to the existing inbounds (simple)"
  log "     فقط TLS و دامنه روی اینباندهای فعلی (ساده)"
  log "  0) Back / بازگشت"
  read -r -p "Your choice [0-2]: " c || c=0
  case "$c" in
    1) cdn_mux "" ;;
    2) cdn_enable "" ;;
    *) return 0 ;;
  esac
}

cdn_enable() {
  local domain=${1:-} ans choice scope
  need_root
  if ! xui_present; then
    warn "x-ui database not found at $XUI_DB. Install the panel first. / پنل x-ui پیدا نشد."
    return 1
  fi
  log ""
  log "========== Enable CDN with domain (optional) =========="
  log "==========    فعال‌سازی CDN با دامنه (اختیاری)    =========="
  log ""
  log "On the WebSocket inbounds this sets: TLS + SNI + Host = your domain, ALPN http/1.1, a unique WS path,"
  log "and the link address (External Proxy) = your domain on the CDN port (default 443)."
  log "Plain TCP inbounds only get TLS + SNI (they stay direct, using the server address)."
  log "روی اینباندهای WebSocket: TLS، SNI و Host دامنه، ALPN برابر http/1.1، مسیر WS یکتا و نشانی لینک = دامنه روی پورت CDN (پیش‌فرض 443)."
  log "اینباندهای TCP فقط TLS و SNI می‌گیرند و مستقیم می‌مانند."
  log ""
  if [ -z "$domain" ]; then
    if [ ! -t 0 ]; then die "Usage: multi cdn <domain>"; fi
    read -r -p "Domain / دامنه (example: cdn.example.ir — Enter=cancel): " domain || domain=""
    [ -n "$domain" ] || { log "Cancelled. / لغو شد."; return 0; }
  fi
  domain=$(echo "$domain" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
  if ! valid_domain "$domain"; then
    warn "Invalid domain: $domain  (example: cdn.example.ir) / دامنه معتبر نیست."
    return 1
  fi

  # --- certificate ---------------------------------------------------------
  if ! cdn_prepare_cert "$domain"; then
    warn "Nothing was changed. / هیچ تغییری اعمال نشد."
    return 1
  fi
  local cert=$CDN_CERT key=$CDN_KEY

  # --- scope ---------------------------------------------------------------
  scope=$CDN_ONLY_CREATED
  if [ -t 0 ] && [ "$ASSUME_YES" != 1 ]; then
    log ""
    log "Apply to which inbounds? / روی کدام اینباندها اعمال شود؟"
    log "  1) All inbounds in the panel (default)       همه‌ی اینباندها"
    log "  2) Only the country inbounds this script created   فقط اینباندهای کشورها"
    read -r -p "Your choice [1-2] (Enter=1): " ans || ans=""
    if [ "${ans:-1}" = 2 ]; then scope=1; else scope=0; fi
  fi
  local cdn_port=$CDN_PORT
  if [ -t 0 ] && [ "$ASSUME_YES" != 1 ]; then
    log ""
    read -r -p "CDN public port / پورت عمومی CDN (example: 443 — Enter=443): " ans || ans=""
    cdn_port=${ans:-$CDN_PORT}
  fi
  if ! echo "$cdn_port" | grep -qE '^[0-9]+$' || [ "$cdn_port" -lt 1 ] || [ "$cdn_port" -gt 65535 ]; then
    warn "Invalid CDN port: $cdn_port / پورت CDN نامعتبر است."
    return 1
  fi
  log ""
  log "Domain      : $domain"
  log "Certificate : $cert"
  log "Key         : $key"
  log "Scope       : $([ "$scope" = 1 ] && echo 'country inbounds only' || echo 'all inbounds')"
  log "CDN port    : $cdn_port  (used in the client links of the WebSocket inbounds)"
  log ""
  log "x-ui will be stopped for a few seconds; the database is backed up first."
  log "پنل چند ثانیه متوقف می‌شود و قبلش از دیتابیس پشتیبان گرفته می‌شود."
  if ! confirm "Apply now? / اعمال شود؟"; then
    log "Cancelled. / لغو شد."
    return 0
  fi

  mkdir -p "$CDN_BACKUP_DIR"
  local bak out rc=0
  bak="$CDN_BACKUP_DIR/x-ui-cdn-$(date +%Y%m%d-%H%M%S).db"
  if is_systemd; then systemctl stop x-ui || true; fi
  cp -a "$XUI_DB" "$bak"
  rm -f "${XUI_DB}-wal" "${XUI_DB}-shm"
  ok "Backup: $bak"
  out=$(apply_xui_tls "$domain" "$cert" "$key" "$scope" "$cdn_port") || rc=$?
  if [ "$rc" -ne 0 ]; then
    warn "Writing to x-ui failed; restoring the backup. / نوشتن ناموفق بود؛ پشتیبان برگردانده شد."
    cp -a "$bak" "$XUI_DB"
  fi
  if is_systemd; then systemctl start x-ui || true; fi
  [ "$rc" -eq 0 ] || return 1

  local n w
  n=$(printf '%s\n' "$out" | awk '/^UPDATED/ {print $2}')
  w=$(printf '%s\n' "$out" | awk '/^WSCOUNT/ {print $2}')
  log ""
  log "========== CDN settings applied / تنظیمات CDN اعمال شد =========="
  log ""
  printf '  %-22s %s\n' "Domain:" "$domain"
  printf '  %-22s %s\n' "Certificate:" "$cert"
  printf '  %-22s %s\n' "Key:" "$key"
  printf '  %-22s %s\n' "Inbounds updated:" "${n:-0}  (WebSocket: ${w:-0})"
  printf '  %-22s %s\n' "CDN port (links):" "$cdn_port"
  printf '  %-22s %s\n' "DB backup:" "$bak"
  log ""
  printf '%s\n' "$out" | grep -E '^\s+\[' || true
  log ""
  log "WebSocket inbounds: address (External Proxy) = $domain, port = $cdn_port, Host = $domain, ALPN http/1.1."
  log "TCP inbounds keep the server address (direct use)."
  log "اینباندهای WebSocket: نشانی = $domain، پورت = $cdn_port، Host = $domain و ALPN = http/1.1. اینباندهای TCP مستقیم می‌مانند."
  log ""
  log "Next steps / کارهای بعدی:"
  log "  1) Point the domain's DNS (A record) / CDN (Arvan, Cloudflare) at this server."
  log "     دامنه را در DNS/CDN (آروان یا کلادفلر) به آی‌پی این سرور وصل کن."
  log "  2) For the WebSocket links keep  SNI = Host = $domain  and  ALPN = http/1.1  (through a CDN)."
  log "     در لینک‌های WebSocket: SNI و Host هر دو $domain و ALPN برابر http/1.1 باشد."
  log "  3) Create/copy the client link inside the x-ui panel. Running this again is safe."
  log ""
}

usage() {
  cat <<EOF2
VPN Multi-Location  v${VERSION}

Install a Psiphon multi-location backend, a WARP local SOCKS, a 3-minute
auto-IP watchdog, and (optionally) wire them into an existing 3x-ui panel.

Interactive menu (recommended):
  sudo bash <(curl -Ls https://raw.githubusercontent.com/mehrantiz74-a11y/vpn-multi-location/main/install.sh)   # first run

Non-interactive:
  sudo multi --all --yes                         # all 28 countries, no prompts
  sudo multi --recommended --yes                 # the 11 recommended countries
  sudo multi --countries DE,NL,US --yes --skip-xui
  sudo multi add CH                              # add one country later
  sudo multi remove JP
  sudo multi status
  sudo multi update                              # update binaries + this script
  sudo multi uninstall --yes                     # remove everything
  sudo multi pick de                             # force the watchdog to re-pick a server
  sudo multi xui                                 # auto-add inbounds/outbounds/routes to x-ui
  sudo multi cdn cdn.example.ir                  # optional: TLS + SNI + ALPN for a CDN domain on x-ui inbounds
  sudo multi cdn cdn.example.ir --cert FULLCHAIN --key PRIVKEY --created-only --yes
  sudo multi xui --map 'DE=2083,US=2443,WARP=2054' --template-port 443 --yes
  #   --map 'DE=2083' = WS on 2083 + TCP on the next free port;  'DE=2083:12083' = explicit TCP port;  'DE=2083:0' = no TCP

Options:
  --all                 Select all 28 countries (every Psiphon region)
  --recommended         Select the 11 recommended countries
  --no-tcp              For 'xui': create only the WebSocket inbound per country (no plain TCP one)
  --countries LIST      Comma-separated codes, e.g. DE,NL,US,GB
  --yes, -y             Do not ask questions (accept defaults)
  --skip-warp           Do not install WARP
  --skip-tune           Do not apply sysctl / swap
  --skip-xui            Do not offer 3x-ui automation
  --force-ram           Add countries even if free RAM is low
  --map MAP             For 'xui':  DE=2083,NL=8443,WARP=2054
  --template-port N     For 'xui': clone TLS/protocol from this inbound port
  --cert FILE --key FILE  For 'cdn': existing certificate + key (otherwise acme.sh is offered)
  --created-only        For 'cdn': only inbounds created by this script (default: all)
  --mux                 For 'cdn': ALL countries through the CDN on one port (nginx path routing, WebSocket + direct TCP)
  --cdn-countries L     For 'cdn --mux': countries served through the CDN only (e.g. DE,NL,US); unlisted = both
  --direct-countries L  For 'cdn --mux': countries served directly only (TCP by server IP); in both lists = both
  --cdn-tls auto|on|off For 'cdn --mux': TLS between client and CDN (auto = off on the CDN's plain-HTTP ports such as 2086, on elsewhere)
  --cdn-extra-ports L   For 'cdn --mux': extra TLS ports nginx also listens on (e.g. 443): one more link per WebSocket inbound
  --server-ip A.B.C.D   For 'cdn --mux': server public IPv4 for the direct TCP links (default: auto-detect)
  --cdn-port N          For 'cdn': public HTTPS port of the CDN used in client links (default 443)
  --help, -h            Show this help

Local SOCKS ports are always 127.0.0.1:400XX (see the table after install).
The public inbound ports (2083, 2443, ...) are chosen by you.
EOF2
}

parse_args() {
  COMMAND="menu"
  CMD_ARGS=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --all) WANT_ALL=1; shift ;;
      --recommended) WANT_REC=1; shift ;;
      --no-tcp) WITH_TCP=0; shift ;;
      --countries) WANT_COUNTRIES=${2:-}; shift 2 ;;
      --countries=*) WANT_COUNTRIES=${1#--countries=}; shift ;;
      --yes|-y) ASSUME_YES=1; shift ;;
      --skip-warp) SKIP_WARP=1; shift ;;
      --skip-tune) SKIP_TUNE=1; shift ;;
      --skip-xui) SKIP_XUI=1; shift ;;
      --force-ram) FORCE_RAM=1; shift ;;
      --map) XUI_MAP_ARG=${2:-}; shift 2 ;;
      --map=*) XUI_MAP_ARG=${1#--map=}; shift ;;
      --cert) CDN_CERT=${2:-}; shift 2 ;;
      --key) CDN_KEY=${2:-}; shift 2 ;;
      --created-only) CDN_ONLY_CREATED=1; shift ;;
      --mux) CDN_MUX=1; shift ;;
      --cdn-countries) MUX_CDN_LIST=${2:-}; CDN_MUX=1; shift 2 ;;
      --cdn-countries=*) MUX_CDN_LIST=${1#--cdn-countries=}; CDN_MUX=1; shift ;;
      --direct-countries) MUX_DIRECT_LIST=${2:-}; CDN_MUX=1; shift 2 ;;
      --direct-countries=*) MUX_DIRECT_LIST=${1#--direct-countries=}; CDN_MUX=1; shift ;;
      --cdn-tls) CDN_TLS=${2:-auto}; shift 2 ;;
      --cdn-tls=*) CDN_TLS=${1#--cdn-tls=}; shift ;;
      --cdn-extra-ports) CDN_EXTRA_PORTS=${2:-}; shift 2 ;;
      --cdn-extra-ports=*) CDN_EXTRA_PORTS=${1#--cdn-extra-ports=}; shift ;;
      --server-ip) CDN_SERVER_IP=${2:-}; shift 2 ;;
      --server-ip=*) CDN_SERVER_IP=${1#--server-ip=}; shift ;;
      --cdn-port) CDN_PORT=${2:-443}; shift 2 ;;
      --cdn-port=*) CDN_PORT=${1#--cdn-port=}; shift ;;
      --template-port) XUI_TEMPLATE_PORT=${2:-}; shift 2 ;;
      --template-port=*) XUI_TEMPLATE_PORT=${1#--template-port=}; shift ;;
      --help|-h) usage; exit 0 ;;
      --version) echo "$VERSION"; exit 0 ;;
      add|remove|status|pick|xui|help|install|menu|update|update-post|uninstall|cdn|surfshark)
        if [ "$COMMAND" = "menu" ]; then COMMAND=$1; else CMD_ARGS+=("$1"); fi
        shift
        ;;
      -*) die "Unknown option: $1  (try --help)" ;;
      *) CMD_ARGS+=("$1"); shift ;;
    esac
  done
  # Flags that pick countries mean "install now, no menu".
  if [ "$COMMAND" = menu ] && { [ "$WANT_ALL" = 1 ] || [ "$WANT_REC" = 1 ] || [ -n "$WANT_COUNTRIES" ] || [ "$ASSUME_YES" = 1 ]; }; then
    COMMAND="install"
  fi
}

# SELECTED holds uppercase country codes, no duplicates, in order.
SELECTED=()

selected_has() {
  local c
  for c in "${SELECTED[@]+"${SELECTED[@]}"}"; do
    [ "$c" = "$1" ] && return 0
  done
  return 1
}

selected_add() {
  local cc
  cc=$(normalize_cc "$1")
  valid_cc "$cc" || { warn "Invalid code: $1 (use two letters, e.g. DE)"; return 1; }
  if selected_has "$cc"; then
    return 0
  fi
  SELECTED+=("$cc")
}

selected_del() {
  local cc out=() s
  cc=$(normalize_cc "$1")
  for s in "${SELECTED[@]+"${SELECTED[@]}"}"; do
    [ "$s" = "$cc" ] || out+=("$s")
  done
  SELECTED=("${out[@]+"${out[@]}"}")
}

print_selected() {
  if [ "${#SELECTED[@]}" -eq 0 ]; then
    log "Selected / انتخاب‌شده: (none)"
  else
    log "Selected / انتخاب‌شده (${#SELECTED[@]}): ${SELECTED[*]}"
  fi
}

select_recommended() {
  local cc
  SELECTED=()
  for cc in "${RECOMMENDED[@]}"; do selected_add "$cc"; done
}

select_all_countries() {
  local cc
  SELECTED=()
  for cc in "${RECOMMENDED[@]}" "${MORE[@]}"; do selected_add "$cc"; done
}

# Non-interactive selection from flags (--all, --recommended, --countries, --yes).
select_from_flags() {
  local tok
  if [ "$WANT_ALL" = 1 ]; then
    select_all_countries
  elif [ "$WANT_REC" = 1 ]; then
    select_recommended
  elif [ -n "$WANT_COUNTRIES" ]; then
    IFS=',' read -r -a _cs <<< "$WANT_COUNTRIES"
    for tok in "${_cs[@]}"; do
      selected_add "$tok"
    done
  elif [ "$ASSUME_YES" = 1 ]; then
    select_recommended
  fi
}

# ---------------------------------------------------------------------------
# Interactive main menu
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# Menu colors: only for the interactive menu, only on a color-capable TTY.
# NO_COLOR (any value) or TERM=dumb or a pipe/redirect => plain text, no escapes.
# ---------------------------------------------------------------------------
C_RESET=""; C_BOLD=""; C_DIM=""; C_CYAN=""; C_GREEN=""; C_YELLOW=""; C_WHITE=""

setup_colors() {
  C_RESET=""; C_BOLD=""; C_DIM=""; C_CYAN=""; C_GREEN=""; C_YELLOW=""; C_WHITE=""
  [ -t 1 ] || return 0
  [ -z "${NO_COLOR:-}" ] || return 0
  case "${TERM:-dumb}" in dumb|unknown|"") return 0 ;; esac
  C_RESET=$'\033[0m'
  C_BOLD=$'\033[1m'
  C_DIM=$'\033[2m'
  C_CYAN=$'\033[96m'
  C_GREEN=$'\033[92m'
  C_YELLOW=$'\033[93m'
  C_WHITE=$'\033[97m'
}

utf8_ok() {
  case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in *[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*) return 0 ;; esac
  return 1
}

print_banner() {
  local line
  if utf8_ok; then
    while IFS= read -r line; do
      printf '%s\n' "${C_BOLD}${C_CYAN}${line}${C_RESET}"
    done <<'BANNER'
███╗   ███╗ ██████╗ ██╗  ██╗███████╗███████╗███╗   ██╗██╗
████╗ ████║██╔═══██╗██║  ██║██╔════╝██╔════╝████╗  ██║██║
██╔████╔██║██║   ██║███████║███████╗█████╗  ██╔██╗ ██║██║
██║╚██╔╝██║██║   ██║██╔══██║╚════██║██╔══╝  ██║╚██╗██║██║
██║ ╚═╝ ██║╚██████╔╝██║  ██║███████║███████╗██║ ╚████║██║
╚═╝     ╚═╝ ╚═════╝ ╚═╝  ╚═╝╚══════╝╚══════╝╚═╝  ╚═══╝╚═╝
BANNER
  else
    while IFS= read -r line; do
      printf '%s\n' "${C_BOLD}${C_CYAN}${line}${C_RESET}"
    done <<'BANNER'
 __  __  ___  _   _ ____  _____ _   _ ___ 
|  \/  |/ _ \| | | / ___|| ____| \ | |_ _|
| |\/| | | | | |_| \___ \|  _| |  \| || | 
| |  | | |_| |  _  |___) | |___| |\  || | 
|_|  |_|\___/|_| |_|____/|_____|_| \_|___|
BANNER
  fi
}

# One numbered menu line: number in bright yellow, text in green.
menu_item() {
  printf ' %s%s)%s %s%s%s\n' "${C_BOLD}${C_YELLOW}" "$1" "${C_RESET}" "${C_GREEN}" "$2" "${C_RESET}"
}

show_main_menu() {
  setup_colors
  local bar="${C_CYAN}${C_BOLD}"
  log ""
  print_banner
  log ""
  printf '%s\n' "${bar}==========${C_RESET} ${C_BOLD}${C_WHITE}VPN Multi-Location${C_RESET} ${bar}==========${C_RESET}"
  menu_item 1 "Install"
  menu_item 2 "Uninstall"
  menu_item 3 "Update"
  menu_item 4 "All countries (28)"
  menu_item 5 "Add one country (show country list, pick one by one)"
  menu_item 6 "Recommended 11 countries"
  menu_item 7 "Status"
  menu_item 8 "Enable CDN with domain ${C_DIM}(optional, all countries over one port)"
  menu_item 9 "Surfshark (100 countries: Install / Change Key / Remove / Status) / مدیریت سورف‌شارک"
  menu_item 0 "Exit / خروج"
  printf '%s\n' "${bar}========================================${C_RESET}"
  printf '%s\n' "${C_DIM}Tip: type  xui  to auto-add inbounds to the x-ui panel (optional).${C_RESET}"
  log ""
}

show_country_list() {
  local i=1 cc mark
  log ""
  log "---------- Country list / لیست کشورها ----------"
  log ""
  log "Recommended / پیشنهادی:"
  for cc in "${RECOMMENDED[@]}"; do
    mark=""
    if locfile_has "$cc"; then mark="  [installed]"; fi
    printf '  %2d) %-3s %-26s%s\n' "$i" "$cc" "$(label_cc "$cc")" "$mark"
    i=$((i + 1))
  done
  log ""
  log "More / کشورهای بیشتر:"
  for cc in "${MORE[@]}"; do
    mark=""
    if locfile_has "$cc"; then mark="  [installed]"; fi
    printf '  %2d) %-3s %-26s%s\n' "$i" "$cc" "$(label_cc "$cc")" "$mark"
    i=$((i + 1))
  done
  log ""
}

# Handles one token typed in "Add one country": number, code, or -CC to remove.
handle_pick_token() {
  local tok=$1 idx=1 cc
  case "$tok" in
    -*) selected_del "${tok#-}" ;;
    *[!0-9]*) selected_add "$tok" || true ;;
    *)
      for cc in "${RECOMMENDED[@]}" "${MORE[@]}"; do
        if [ "$idx" = "$tok" ]; then selected_add "$cc"; return 0; fi
        idx=$((idx + 1))
      done
      warn "No country with number $tok"
      ;;
  esac
  return 0
}

menu_add_countries() {
  show_country_list
  log "Pick countries one by one. / کشورها را یکی‌یکی انتخاب کن."
  log "  Type a number or a 2-letter code, e.g.:   3      or   DE      or   1 2 5"
  log "  Remove one:  -DE        Empty Enter = back to the menu"
  log "  عدد یا کد دو حرفی کشور را بنویس (مثال: 3 یا DE). اینتر خالی = برگشت به منو."
  local line tok
  while true; do
    log ""
    print_selected
    read -r -p "Add country (example: 3 or DE — Enter=back): " line || line=""
    if [ -z "${line// /}" ]; then
      break
    fi
    for tok in $line; do
      handle_pick_token "$tok"
    done
  done
  log ""
  if [ "${#SELECTED[@]}" -gt 0 ]; then
    print_selected
    log "Now choose 1) Install to install them. / حالا گزینه 1 (Install) را بزن."
  fi
}

# Shows the RAM estimate for SELECTED and asks to continue. 0 = continue.
ram_confirm() {
  local cc new=0 avail need swap
  for cc in "${SELECTED[@]}"; do
    locfile_has "$cc" || new=$((new + 1))
  done
  avail=$(mem_available_mb)
  need=$((new * PSI_RAM_MB + MIN_KEEP_FREE_MB))
  swap=$(awk '/SwapTotal:/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)
  log ""
  log "---------- RAM check / بررسی رم ----------"
  log ""
  printf '  %-30s %s\n' "Countries to install:" "${#SELECTED[@]}  (${new} new)"
  printf '  %-30s %s MB\n' "RAM available now:" "$avail"
  printf '  %-30s %s MB  (~%s MB each + %s MB reserve)\n' "RAM needed (estimate):" "$need" "$PSI_RAM_MB" "$MIN_KEEP_FREE_MB"
  printf '  %-30s %s MB\n' "Swap:" "$swap"
  log ""
  if [ "$avail" -lt "$need" ]; then
    warn "Free RAM looks LOW for this many countries. Consider fewer countries (menu option 5)."
    warn "رم آزاد برای این تعداد کشور کم به نظر می‌رسد؛ بهتر است کشورهای کمتری انتخاب کنی."
    FORCE_RAM=0
  fi
  if ! confirm "Continue with the install? / نصب ادامه پیدا کند؟"; then
    log "Cancelled. / لغو شد."
    return 1
  fi
  # the user has accepted the RAM estimate: don't ask again per country
  FORCE_RAM=1
  return 0
}

menu_install() {
  if [ "${#SELECTED[@]}" -eq 0 ] && [ -t 0 ]; then
    # Nothing selected yet: ask which countries first, then install.
    local pick
    log ""
    log "---------- Which countries to install? / کدام کشورها نصب شوند؟ ----------"
    log ""
    menu_item 1 "Recommended 11 countries (default) / ۱۱ کشور پیشنهادی"
    menu_item 2 "All 28 countries / همه ۲۸ کشور"
    menu_item 3 "Pick countries one by one / انتخاب تک‌تک کشورها"
    log ""
    printf '%s' "${C_BOLD}${C_YELLOW}Your choice [1-3] (Enter=1): ${C_RESET}"
    read -r pick || pick=""
    case "$(echo "$pick" | tr -d '[:space:]')" in
      ""|1) select_recommended ;;
      2) select_all_countries ;;
      3) menu_add_countries ;;
      *) warn "Please type 1, 2 or 3. / فقط 1، 2 یا 3 را وارد کن." ;;
    esac
  fi
  if [ "${#SELECTED[@]}" -eq 0 ]; then
    warn "No countries selected yet. First choose 4 (all), 5 (pick) or 6 (recommended 11)."
    warn "هنوز کشوری انتخاب نشده؛ اول یکی از گزینه‌های 4، 5 یا 6 را بزن."
    return 0
  fi
  print_selected
  if ram_confirm; then
    do_install
    exit 0
  fi
}

menu_uninstall() {
  local c
  log ""
  log "========== Uninstall =========="
  log " 1) Remove everything"
  log " 2) Remove a single country"
  log " 3) Back"
  log "==============================="
  read -r -p "Your choice [1-3]: " c || c=3
  case "$c" in
    1) uninstall_all ;;
    2) menu_remove_country ;;
    *) ;;
  esac
}

menu_remove_country() {
  local ccs=() cc i=1 pick
  while IFS= read -r cc; do
    [ -n "$cc" ] && ccs+=("$cc")
  done < <(list_installed_ccs)
  if [ "${#ccs[@]}" -eq 0 ]; then
    warn "No installed countries. / کشوری نصب نشده."
    return 0
  fi
  log ""
  log "Installed countries / کشورهای نصب‌شده:"
  log ""
  for cc in "${ccs[@]}"; do
    ensure_ports_for "$cc"
    printf '  %2d) %-3s %s\n' "$i" "$cc" "$(label_en "$cc")"
    i=$((i + 1))
  done
  log ""
  read -r -p "Remove which one? (example: 2 or DE — Enter=back): " pick || pick=""
  [ -n "$pick" ] || return 0
  if echo "$pick" | grep -qE '^[0-9]+$'; then
    if [ "$pick" -lt 1 ] || [ "$pick" -gt "${#ccs[@]}" ]; then
      warn "No country with number $pick"
      return 0
    fi
    pick=${ccs[$((pick - 1))]}
  fi
  pick=$(normalize_cc "$pick")
  if ! locfile_has "$pick"; then
    warn "$pick is not installed. / این کشور نصب نیست."
    return 0
  fi
  if confirm "Remove $pick? / کشور $pick حذف شود؟"; then
    remove_country "$pick"
    write_example_outbounds
    log "Also delete its inbound/outbound/rule in the x-ui panel if you created them."
    log "اگر برای این کشور اینباند/خروجی در پنل ساخته‌ای، آن را هم از پنل پاک کن."
  fi
}

uninstall_all() {
  need_root
  log ""
  warn "This removes ALL countries, the WARP service and the auto-IP watchdog."
  warn "همه‌ی کشورها، WARP و ربات تعویض خودکار آی‌پی حذف می‌شود."
  if ! confirm "Remove everything? / همه چیز حذف شود؟"; then
    log "Cancelled. / لغو شد."
    return 0
  fi
  local cc
  for cc in $(list_installed_ccs); do
    stop_psiphon_unit "$cc"
  done
  if is_systemd; then
    systemctl disable --now loc-watchdog.timer >/dev/null 2>&1 || true
    systemctl stop loc-watchdog.service >/dev/null 2>&1 || true
    systemctl disable --now warp-socks.service >/dev/null 2>&1 || true
  fi
  rm -f "$UNIT_DIR/psiphon@.service" "$UNIT_DIR/warp-socks.service" \
        "$UNIT_DIR/loc-watchdog.service" "$UNIT_DIR/loc-watchdog.timer" \
        "$WATCHDOG" "$LOGROTATE_FILE"
  rm -rf "${PSI_DIR:?}" "${CONF_DIR:?}"
  if [ -f "$NGINX_CONF" ]; then
    rm -f "$NGINX_CONF"
    if [ -z "$PREFIX" ] && command -v nginx >/dev/null 2>&1 && nginx -t >/dev/null 2>&1; then
      systemctl reload nginx >/dev/null 2>&1 || true
    fi
    log "Removed the nginx CDN config (nginx itself is kept). / تنظیم nginx مربوط به CDN حذف شد."
  fi
  if [ -d "$WARP_DIR" ]; then
    if [ "$ASSUME_YES" = 1 ] || confirm "Also delete the WARP account files in $WARP_DIR? / فایل‌های اکانت WARP هم پاک شود؟"; then
      rm -rf "${WARP_DIR:?}"
    fi
  fi
  if is_systemd; then
    systemctl daemon-reload
  fi
  if [ -z "$PREFIX" ] && id -u psiphon >/dev/null 2>&1; then
    userdel psiphon >/dev/null 2>&1 || true
  fi
  rm -f "$MULTI_BIN" "${PREFIX}/usr/local/bin/multi" "$SELF_BIN"
  log ""
  ok "Everything was removed. / همه چیز حذف شد."
  log "Kept on purpose: BBR/sysctl tuning and the swapfile."
  log "Inbounds/outbounds you created in the x-ui panel are NOT touched — delete them in the panel if you want."
  log "اینباندها و خروجی‌هایی که در پنل ساخته‌ای دست نخورده‌اند؛ در صورت نیاز از داخل پنل حذف کن."
}

# Update: re-pull this script from GitHub, refresh the psiphon binary, restart services.
update_cmd() {
  need_root
  log ""
  log "========== Update / به‌روزرسانی =========="
  log ""
  log "1/3  Updating this script from GitHub..."
  if fetch_self "$SELF_BIN"; then
    ln -sf "$SELF_BIN" "$MULTI_BIN"
    ln -sf "$SELF_BIN" /usr/local/bin/multi 2>/dev/null || true
    ok "Script updated. / اسکریپت به‌روز شد."
    # continue with the NEW code
    exec "$SELF_BIN" update-post
  fi
  warn "Could not fetch the new script — continuing with the current one."
  update_post
}

update_post() {
  local cc
  log ""
  log "2/3  Updating the Psiphon binary and helper services..."
  if is_systemd; then
    for cc in $(list_installed_ccs); do
      systemctl stop "psiphon@$(cc_lower "$cc")" >/dev/null 2>&1 || true
    done
  fi
  FORCE_BIN=1
  install_psiphon_binary
  install_watchdog
  log ""
  log "3/3  Restarting services..."
  if is_systemd; then
    for cc in $(list_installed_ccs); do
      systemctl restart "psiphon@$(cc_lower "$cc")" >/dev/null 2>&1 || true
    done
    if systemctl cat warp-socks.service >/dev/null 2>&1; then
      systemctl restart warp-socks >/dev/null 2>&1 || true
    fi
    systemctl restart loc-watchdog.timer >/dev/null 2>&1 || true
  fi
  log ""
  ok "Update finished. / به‌روزرسانی تمام شد.  (version $VERSION)"
  log "Type  multi  to open the menu again. / برای باز کردن منو بنویس: multi"
}


# =============================================================================
# Surfshark WireGuard Multi-Country Management (100 Countries)
# مدیریت ۱۰۰ کشور سورف‌شارک (نصب، تعویض کلید، حذف تمیز، وضعیت)
# =============================================================================

SURFSHARK_NGINX_CONF="/etc/nginx/conf.d/vpn-multi-location.conf"
SURFSHARK_XUI_DB="/etc/x-ui/x-ui.db"

surfshark_status() {
  local xui_st="inactive" nginx_st="inactive" ram_mb
  if is_systemd; then
    xui_st=$(systemctl is-active x-ui 2>/dev/null || echo "inactive")
    nginx_st=$(systemctl is-active nginx 2>/dev/null || echo "inactive")
  fi
  ram_mb=$(mem_available_mb)
  python3 - "$SURFSHARK_XUI_DB" "$SURFSHARK_NGINX_CONF" "$xui_st" "$nginx_st" "$ram_mb" <<'PYEOF'
import sys, os, re, json, sqlite3

db_path, nginx_path, xui_st, nginx_st, ram_mb = sys.argv[1:6]
ws_cnt = tcp_cnt = wg_outs = wg_rules = ng_blocks = 0
db_ok = os.path.isfile(db_path)

if db_ok:
    try:
        con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
        cur = con.cursor()
        ws_cnt = cur.execute("SELECT COUNT(*) FROM inbounds WHERE port BETWEEN 21000 AND 21099").fetchone()[0]
        tcp_cnt = cur.execute("SELECT COUNT(*) FROM inbounds WHERE port BETWEEN 31000 AND 31099").fetchone()[0]
        row = cur.execute("SELECT value FROM settings WHERE key='xrayTemplateConfig'").fetchone()
        if row and row[0]:
            cfg = json.loads(row[0])
            wg_outs = sum(1 for o in cfg.get("outbounds", []) if str(o.get("tag", "")).startswith("wg-"))
            wg_rules = sum(1 for r in cfg.get("routing", {}).get("rules", []) if str(r.get("outboundTag", "")).startswith("wg-"))
        con.close()
    except Exception as e:
        print(f"خطا در خواندن دیتابیس x-ui: {e}")

if os.path.isfile(nginx_path):
    try:
        with open(nginx_path, "r", encoding="utf-8", errors="ignore") as f:
            txt = f.read()
        ng_blocks = len(re.findall(r"proxy_pass\s+http://127\.0\.0\.1:210\d\d\s*;", txt))
    except Exception:
        pass

print("")
print("========== وضعیت سورف‌شارک (Surfshark Status) ==========")
if not db_ok:
    print(f"  دیتابیس 3x-ui یافت نشد: {db_path}")
print(f"  اینباندهای WS (پورت 21000-21099) : {ws_cnt}")
print(f"  اینباندهای TCP (پورت 31000-31099): {tcp_cnt}")
print(f"  مجموع اینباندهای سورف‌شارک       : {ws_cnt + tcp_cnt}")
print(f"  خروجی‌های WireGuard (wg-*)       : {wg_outs}")
print(f"  قوانین مسیریابی (wg-*)           : {wg_rules}")
print(f"  بلوک‌های Nginx (WS)              : {ng_blocks}")
print(f"  سرویس x-ui                       : {xui_st}")
print(f"  سرویس nginx                      : {nginx_st}")
print(f"  رم آزاد سرور                     : {ram_mb} MB")
print("========================================================")
print("")
PYEOF
}

surfshark_validate_key() {
  python3 - "$1" <<'PYEOF'
import sys, base64
key = sys.argv[1].strip()
try:
    raw = base64.b64decode(key, validate=True)
    if len(raw) == 32:
        sys.exit(0)
except Exception:
    pass
sys.exit(1)
PYEOF
}

surfshark_install() {
  need_root
  if [ ! -f "$SURFSHARK_XUI_DB" ]; then
    warn "دیتابیس 3x-ui در مسیر $SURFSHARK_XUI_DB پیدا نشد."
    return 1
  fi

  local existing
  existing=$(python3 - "$SURFSHARK_XUI_DB" <<'PYEOF'
import sys, json, sqlite3
con = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
cur = con.cursor()
c1 = cur.execute("SELECT COUNT(*) FROM inbounds WHERE (port BETWEEN 21000 AND 21099) OR (port BETWEEN 31000 AND 31099)").fetchone()[0]
row = cur.execute("SELECT value FROM settings WHERE key='xrayTemplateConfig'").fetchone()
c2 = 0
if row and row[0]:
    cfg = json.loads(row[0])
    c2 = sum(1 for o in cfg.get("outbounds", []) if str(o.get("tag", "")).startswith("wg-"))
con.close()
print(c1 + c2)
PYEOF
)
  if [ "${existing:-0}" -gt 0 ]; then
    warn "کشورهای سورف‌شارک قبلاً نصب شده‌اند!"
    log "  - برای تعویض کلید اکانت جدید، گزینه 2 را بزنید."
    log "  - برای نصب مجدد، ابتدا گزینه 3 (حذف کامل) را بزنید."
    return 0
  fi

  log ""
  log "========== نصب ۱۰۰ کشور سورف‌شارک (WireGuard) =========="
  log "کلید خصوصی WireGuard (Özel anahtar / PrivateKey) اکانت سورف‌شارک را وارد کنید:"
  printf '%s' "${C_BOLD}${C_YELLOW}PrivateKey: ${C_RESET}"
  local wg_key=""
  read -r wg_key || return 1
  wg_key=$(printf '%s' "$wg_key" | tr -d '[:space:]')
  if ! surfshark_validate_key "$wg_key"; then
    warn "کلید وارد شده معتبر نیست! کلید WireGuard باید Base64 دقیقاً ۳۲ بایتی (۴۴ کاراکتر) باشد."
    return 1
  fi

  local ts bdir
  ts=$(date +%Y%m%d-%H%M%S)
  bdir="/root/backup-surfshark-install-${ts}"
  mkdir -p "$bdir"
  cp -a "$SURFSHARK_XUI_DB" "$bdir/x-ui.db"
  [ -f "$SURFSHARK_NGINX_CONF" ] && cp -a "$SURFSHARK_NGINX_CONF" "$bdir/vpn-multi-location.conf"
  ok "بکاپ کامل قبل از نصب در $bdir ذخیره شد."

  log "در حال دریافت لیست سرورهای WireGuard و افزودن کشورها به 3x-ui..."
  if ! SURFSHARK_WG_KEY="$wg_key" python3 - "$SURFSHARK_XUI_DB" "$SURFSHARK_NGINX_CONF" "$bdir" <<'PYEOF'
import os, sys, json, re, uuid, sqlite3, urllib.request

db_path, nginx_path, bdir = sys.argv[1:4]
wg_key = os.environ["SURFSHARK_WG_KEY"].strip()

def flag_from_cc(cc):
    cc = (cc or "").upper()
    if len(cc) != 2 or not cc.isalpha():
        return ""
    return chr(0x1F1E6 + ord(cc[0]) - ord('A')) + chr(0x1F1E6 + ord(cc[1]) - ord('A'))

req = urllib.request.Request(
    "https://api.surfshark.com/v4/server/clusters/generic",
    headers={"User-Agent": "Mozilla/5.0"}
)
with urllib.request.urlopen(req, timeout=30) as resp:
    clusters = json.loads(resp.read().decode("utf-8"))

by_cc = {}
for item in clusters:
    pub = item.get("pubKey")
    host = item.get("connectionName")
    cc = (item.get("countryCode") or "").upper()
    cname = (item.get("country") or "").strip()
    load = item.get("load", 999)
    if not (pub and host and len(cc) == 2 and cname):
        continue
    if cc not in by_cc or load < by_cc[cc]["load"]:
        by_cc[cc] = {"cc": cc, "country": cname, "host": host, "pubKey": pub, "load": load}

countries = sorted(by_cc.values(), key=lambda x: x["country"].lower())[:100]
if not countries:
    raise RuntimeError("No WireGuard clusters returned from API")

con = sqlite3.connect(db_path)
cur = con.cursor()

row = cur.execute("SELECT value FROM settings WHERE key='xrayTemplateConfig'").fetchone()
if not row or not row[0]:
    raise RuntimeError("xrayTemplateConfig not found in x-ui.db")
with open(os.path.join(bdir, "xrayTemplateConfig.json"), "w", encoding="utf-8") as f:
    f.write(row[0])
cfg = json.loads(row[0])

inb_cols = [r[1] for r in cur.execute("PRAGMA table_info(inbounds)").fetchall()]
all_inbounds = cur.execute("SELECT * FROM inbounds ORDER BY id ASC").fetchall()

def row_to_dict(r):
    return dict(zip(inb_cols, r))

existing_remarks = []
ws_tpl = None
tcp_tpl = None
for r in all_inbounds:
    d = row_to_dict(r)
    existing_remarks.append((d.get("remark") or "").lower())
    try:
        ss = json.loads(d.get("stream_settings") or "{}")
    except Exception:
        ss = {}
    net = ss.get("network", "")
    sec = ss.get("security", "")
    port = d.get("port", 0)
    if net == "ws" and d.get("listen") == "127.0.0.1":
        if ws_tpl is None or (20000 <= port <= 20999 and not (20000 <= ws_tpl["port"] <= 20999)):
            ws_tpl = d
    elif net == "tcp" and sec == "tls":
        if tcp_tpl is None or (30000 <= port <= 30999 and not (30000 <= tcp_tpl["port"] <= 30999)):
            tcp_tpl = d

if ws_tpl is None and tcp_tpl is None:
    raise RuntimeError("هیچ اینباند الگوی WS یا TCP+TLS در پنل پیدا نشد.")

tables = {r[0] for r in cur.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()}
has_client_inbounds = "client_inbounds" in tables

tpl_ws_clients = []
tpl_tcp_clients = []
if has_client_inbounds:
    if ws_tpl:
        tpl_ws_clients = cur.execute(
            "SELECT client_id, flow_override, created_at FROM client_inbounds WHERE inbound_id=?",
            (ws_tpl["id"],)
        ).fetchall()
    if tcp_tpl:
        tpl_tcp_clients = cur.execute(
            "SELECT client_id, flow_override, created_at FROM client_inbounds WHERE inbound_id=?",
            (tcp_tpl["id"],)
        ).fetchall()
    if not tpl_ws_clients and "clients" in tables:
        tpl_ws_clients = [(r[0], "", 0) for r in cur.execute("SELECT id FROM clients").fetchall()]
    if not tpl_tcp_clients and "clients" in tables:
        tpl_tcp_clients = [(r[0], "", 0) for r in cur.execute("SELECT id FROM clients").fetchall()]

def remark_overlaps(country_name):
    low = country_name.lower()
    for rem in existing_remarks:
        if re.search(r"\b" + re.escape(low) + r"\b", rem):
            return True
    return False

ws_domain = ""
if ws_tpl:
    try:
        wss = json.loads(ws_tpl["stream_settings"])
        ws_domain = wss.get("wsSettings", {}).get("host", "")
        if not ws_domain and wss.get("externalProxy"):
            ws_domain = wss["externalProxy"][0].get("dest", "")
    except Exception:
        ws_domain = ""

nginx_snippets = []
outbounds = cfg.setdefault("outbounds", [])
rules = cfg.setdefault("routing", {}).setdefault("rules", [])

insert_cols = [c for c in inb_cols if c != "id"]
insert_sql = f"INSERT INTO inbounds ({','.join(insert_cols)}) VALUES ({','.join('?' for _ in insert_cols)})"

added_ws = 0
added_tcp = 0

for idx, c in enumerate(countries):
    cc_low = c["cc"].lower()
    cname = c["country"]
    flag = flag_from_cc(c["cc"])
    suffix = " 2" if remark_overlaps(cname) else ""
    base_label = f"{flag} {cname}{suffix}".strip()
    wg_tag = f"wg-{cc_low}"
    inbound_tags = []

    if ws_tpl:
        ws_port = 21000 + idx
        ws_tag = f"in-{ws_port}-ws"
        ws_path = f"/{uuid.uuid4().hex[:8]}-{cc_low}2"
        d = dict(ws_tpl)
        d["up"] = 0
        d["down"] = 0
        d["port"] = ws_port
        d["tag"] = ws_tag
        d["remark"] = f"{base_label} WS"
        d["listen"] = "127.0.0.1"
        d["enable"] = 1
        ss = json.loads(d["stream_settings"])
        ss.setdefault("wsSettings", {})["path"] = ws_path
        d["stream_settings"] = json.dumps(ss, ensure_ascii=False)
        cur.execute(insert_sql, [d[col] for col in insert_cols])
        new_id = cur.lastrowid
        if has_client_inbounds and tpl_ws_clients:
            cur.executemany(
                "INSERT OR IGNORE INTO client_inbounds (client_id, inbound_id, flow_override, created_at) VALUES (?, ?, ?, ?)",
                [(cid, new_id, fl, cr) for (cid, fl, cr) in tpl_ws_clients]
            )
        inbound_tags.append(ws_tag)
        added_ws += 1
        host_header = ws_domain if ws_domain else "$host"
        nginx_snippets.append(
            f"    # {base_label} WS\n"
            f"    location = {ws_path} {{\n"
            f"        proxy_pass http://127.0.0.1:{ws_port};\n"
            f"        proxy_http_version 1.1;\n"
            f"        proxy_set_header Upgrade $http_upgrade;\n"
            f"        proxy_set_header Connection \"upgrade\";\n"
            f"        proxy_set_header Host {host_header};\n"
            f"        proxy_set_header X-Real-IP $remote_addr;\n"
            f"        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;\n"
            f"        proxy_read_timeout 86400s;\n"
            f"        proxy_send_timeout 86400s;\n"
            f"        proxy_buffering off;\n"
            f"    }}\n"
        )

    if tcp_tpl:
        tcp_port = 31000 + idx
        tcp_tag = f"in-{tcp_port}-tcp"
        d = dict(tcp_tpl)
        d["up"] = 0
        d["down"] = 0
        d["port"] = tcp_port
        d["tag"] = tcp_tag
        d["remark"] = f"{base_label} TCP"
        d["enable"] = 1
        cur.execute(insert_sql, [d[col] for col in insert_cols])
        new_id = cur.lastrowid
        if has_client_inbounds and tpl_tcp_clients:
            cur.executemany(
                "INSERT OR IGNORE INTO client_inbounds (client_id, inbound_id, flow_override, created_at) VALUES (?, ?, ?, ?)",
                [(cid, new_id, fl, cr) for (cid, fl, cr) in tpl_tcp_clients]
            )
        inbound_tags.append(tcp_tag)
        added_tcp += 1

    outbounds.append({
        "tag": wg_tag,
        "protocol": "wireguard",
        "settings": {
            "secretKey": wg_key,
            "address": ["10.14.0.2/16"],
            "peers": [{
                "publicKey": c["pubKey"],
                "endpoint": f"{c['host']}:51820"
            }],
            "mtu": 1420
        }
    })
    rules.append({
        "type": "field",
        "inboundTag": inbound_tags,
        "outboundTag": wg_tag
    })

cur.execute("UPDATE settings SET value=? WHERE key='xrayTemplateConfig'", (json.dumps(cfg, ensure_ascii=False),))
con.commit()
con.close()

if nginx_snippets and os.path.isfile(nginx_path):
    with open(nginx_path, "r", encoding="utf-8") as f:
        ntxt = f.read()
    block = "\n    # --- BEGIN SURFSHARK WG BLOCKS ---\n" + "\n".join(nginx_snippets) + "    # --- END SURFSHARK WG BLOCKS ---\n"
    pos = ntxt.rfind("}")
    if pos == -1:
        raise RuntimeError("Invalid nginx config: missing closing brace")
    ntxt = ntxt[:pos] + block + ntxt[pos:]
    with open(nginx_path, "w", encoding="utf-8") as f:
        f.write(ntxt)

print(f"OK: {len(countries)} countries added (WS={added_ws}, TCP={added_tcp})")
PYEOF
  then
    warn "خطا در هنگام نصب؛ در حال برگرداندن بکاپ..."
    cp -a "$bdir/x-ui.db" "$SURFSHARK_XUI_DB"
    [ -f "$bdir/vpn-multi-location.conf" ] && cp -a "$bdir/vpn-multi-location.conf" "$SURFSHARK_NGINX_CONF"
    return 1
  fi

  if [ -f "$SURFSHARK_NGINX_CONF" ] && command -v nginx >/dev/null 2>&1; then
    if nginx -t; then
      systemctl reload nginx >/dev/null 2>&1 || true
    else
      warn "تست nginx ناموفق بود! در حال برگرداندن بکاپ..."
      cp -a "$bdir/x-ui.db" "$SURFSHARK_XUI_DB"
      [ -f "$bdir/vpn-multi-location.conf" ] && cp -a "$bdir/vpn-multi-location.conf" "$SURFSHARK_NGINX_CONF"
      return 1
    fi
  fi

  if is_systemd; then
    systemctl restart x-ui
    sleep 2
    ok "وضعیت سرویس x-ui: $(systemctl is-active x-ui 2>/dev/null || echo unknown)"
  fi
  ok "نصب ۱۰۰ کشور سورف‌شارک با موفقیت انجام شد."
}

surfshark_change_key() {
  need_root
  if [ ! -f "$SURFSHARK_XUI_DB" ]; then
    warn "دیتابیس 3x-ui در مسیر $SURFSHARK_XUI_DB پیدا نشد."
    return 1
  fi

  log ""
  log "========== تعویض کلید اکانت جدید سورف‌شارک =========="
  log "کلید خصوصی جدید WireGuard (Özel anahtar / PrivateKey) را وارد کنید:"
  printf '%s' "${C_BOLD}${C_YELLOW}New PrivateKey: ${C_RESET}"
  local new_key=""
  read -r new_key || return 1
  new_key=$(printf '%s' "$new_key" | tr -d '[:space:]')
  if ! surfshark_validate_key "$new_key"; then
    warn "کلید وارد شده معتبر نیست! کلید WireGuard باید Base64 دقیقاً ۳۲ بایتی (۴۴ کاراکتر) باشد."
    return 1
  fi

  local ts bdir
  ts=$(date +%Y%m%d-%H%M%S)
  bdir="/root/backup-surfshark-key-${ts}"
  mkdir -p "$bdir"
  cp -a "$SURFSHARK_XUI_DB" "$bdir/x-ui.db"
  ok "بکاپ دیتابیس در $bdir/x-ui.db ذخیره شد."

  if ! SURFSHARK_NEW_KEY="$new_key" python3 - "$SURFSHARK_XUI_DB" <<'PYEOF'
import os, sys, json, sqlite3

db_path = sys.argv[1]
new_key = os.environ["SURFSHARK_NEW_KEY"].strip()

con = sqlite3.connect(db_path)
cur = con.cursor()
row = cur.execute("SELECT value FROM settings WHERE key='xrayTemplateConfig'").fetchone()
if not row or not row[0]:
    raise RuntimeError("xrayTemplateConfig not found")
cfg = json.loads(row[0])

updated = 0
for o in cfg.get("outbounds", []):
    if str(o.get("tag", "")).startswith("wg-") and o.get("protocol") == "wireguard":
        o.setdefault("settings", {})["secretKey"] = new_key
        updated += 1

if updated == 0:
    con.close()
    print("WARN: هیچ خروجی WireGuard (wg-*) در پنل پیدا نشد.")
    sys.exit(2)

cur.execute("UPDATE settings SET value=? WHERE key='xrayTemplateConfig'", (json.dumps(cfg, ensure_ascii=False),))
con.commit()
con.close()
print(f"OK: کلید خصوصی برای {updated} کشور با موفقیت جایگزین شد.")
PYEOF
  then
    warn "تعویض کلید انجام نشد."
    return 1
  fi

  if is_systemd; then
    systemctl restart x-ui
    sleep 2
    local st
    st=$(systemctl is-active x-ui 2>/dev/null || echo unknown)
    if [ "$st" = "active" ]; then
      ok "سرویس x-ui ری‌استارت شد و فعال است (active)."
    else
      warn "وضعیت سرویس x-ui: $st"
    fi
  fi
}

surfshark_remove() {
  need_root
  if [ ! -f "$SURFSHARK_XUI_DB" ]; then
    warn "دیتابیس 3x-ui در مسیر $SURFSHARK_XUI_DB پیدا نشد."
    return 1
  fi

  log ""
  log "========== حذف کامل کشورهای سورف‌شارک =========="
  log "این عملیات فقط اینباندهای سورف‌شارک (پورت‌های 21000-21099 و 31000-31099)،"
  log "خروجی‌های wg-* و بلوک‌های Nginx مربوط به آن‌ها را حذف می‌کند."
  log "کاربران فعلی و جدید، ۲۸ کشور سایفون، WARP و Direct کاملاً حفظ می‌شوند."
  printf '%s' "${C_BOLD}${C_RED}برای تایید کلمه yes یا بله را وارد کنید: ${C_RESET}"
  local ans=""
  read -r ans || return 1
  ans=$(printf '%s' "$ans" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
  if [ "$ans" != "yes" ] && [ "$ans" != "بله" ]; then
    log "عملیات لغو شد."
    return 0
  fi

  local ts bdir
  ts=$(date +%Y%m%d-%H%M%S)
  bdir="/root/backup-surfshark-remove-${ts}"
  mkdir -p "$bdir"
  cp -a "$SURFSHARK_XUI_DB" "$bdir/x-ui.db"
  [ -f "$SURFSHARK_NGINX_CONF" ] && cp -a "$SURFSHARK_NGINX_CONF" "$bdir/vpn-multi-location.conf"
  ok "بکاپ قبل از حذف در $bdir ذخیره شد."

  if ! python3 - "$SURFSHARK_XUI_DB" "$SURFSHARK_NGINX_CONF" <<'PYEOF'
import os, sys, re, json, sqlite3

db_path, nginx_path = sys.argv[1:3]
con = sqlite3.connect(db_path)
cur = con.cursor()

rows = cur.execute(
    "SELECT id, tag FROM inbounds WHERE (port BETWEEN 21000 AND 21099) OR (port BETWEEN 31000 AND 31099)"
).fetchall()
inb_ids = [r[0] for r in rows]
inb_tags = {r[1] for r in rows if r[1]}

tables = {r[0] for r in cur.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()}
del_ci = 0
if inb_ids:
    ph = ",".join("?" for _ in inb_ids)
    if "client_inbounds" in tables:
        cur.execute(f"DELETE FROM client_inbounds WHERE inbound_id IN ({ph})", inb_ids)
        del_ci = cur.rowcount
    if "inbound_client_ips" in tables:
        cur.execute(f"DELETE FROM inbound_client_ips WHERE inbound_id IN ({ph})", inb_ids)
    if "client_traffics" in tables:
        cur.execute(f"DELETE FROM client_traffics WHERE inbound_id IN ({ph})", inb_ids)
    cur.execute(f"DELETE FROM inbounds WHERE id IN ({ph})", inb_ids)

row = cur.execute("SELECT value FROM settings WHERE key='xrayTemplateConfig'").fetchone()
del_outs = del_rules = 0
if row and row[0]:
    cfg = json.loads(row[0])
    old_outs = cfg.get("outbounds", [])
    new_outs = [o for o in old_outs if not str(o.get("tag", "")).startswith("wg-")]
    del_outs = len(old_outs) - len(new_outs)
    cfg["outbounds"] = new_outs

    old_rules = cfg.get("routing", {}).get("rules", [])
    new_rules = []
    for r in old_rules:
        ot = str(r.get("outboundTag", ""))
        itags = set(r.get("inboundTag", []) if isinstance(r.get("inboundTag"), list) else [])
        if ot.startswith("wg-") or (itags and itags.issubset(inb_tags)):
            del_rules += 1
        else:
            new_rules.append(r)
    cfg.setdefault("routing", {})["rules"] = new_rules
    cur.execute("UPDATE settings SET value=? WHERE key='xrayTemplateConfig'", (json.dumps(cfg, ensure_ascii=False),))

con.commit()
con.close()

del_ng = 0
if os.path.isfile(nginx_path):
    with open(nginx_path, "r", encoding="utf-8") as f:
        lines = f.readlines()
    out_lines = []
    i = 0
    n = len(lines)
    while i < n:
        ln = lines[i]
        if ("AUTO-ADDED MULTI-COUNTRY WG BLOCKS" in ln) or ("BEGIN SURFSHARK WG BLOCKS" in ln) or ("END SURFSHARK WG BLOCKS" in ln):
            i += 1
            continue
        if re.match(r"^\s*location\s*=\s*/\S+\s*\{", ln):
            j = i
            block_lines = []
            depth = 0
            while j < n:
                block_lines.append(lines[j])
                depth += lines[j].count("{") - lines[j].count("}")
                j += 1
                if depth <= 0:
                    break
            block_txt = "".join(block_lines)
            if re.search(r"proxy_pass\s+http://127\.0\.0\.1:210\d\d\s*;", block_txt):
                while out_lines and out_lines[-1].strip() == "":
                    out_lines.pop()
                if out_lines and re.match(r"^\s*#.*WS\s*$", out_lines[-1]):
                    out_lines.pop()
                del_ng += 1
                i = j
                continue
        out_lines.append(ln)
        i += 1
    with open(nginx_path, "w", encoding="utf-8") as f:
        f.writelines(out_lines)

print(f"OK: {len(inb_ids)} اینباند، {del_ci} اتصال کاربر-اینباند، {del_outs} خروجی WG، {del_rules} قانون مسیریابی و {del_ng} بلوک Nginx حذف شد.")
PYEOF
  then
    warn "خطا در حذف؛ در حال برگرداندن بکاپ..."
    cp -a "$bdir/x-ui.db" "$SURFSHARK_XUI_DB"
    [ -f "$bdir/vpn-multi-location.conf" ] && cp -a "$bdir/vpn-multi-location.conf" "$SURFSHARK_NGINX_CONF"
    return 1
  fi

  if [ -f "$SURFSHARK_NGINX_CONF" ] && command -v nginx >/dev/null 2>&1; then
    if nginx -t; then
      systemctl reload nginx >/dev/null 2>&1 || true
    else
      warn "تست nginx ناموفق بود! در حال برگرداندن بکاپ nginx..."
      [ -f "$bdir/vpn-multi-location.conf" ] && cp -a "$bdir/vpn-multi-location.conf" "$SURFSHARK_NGINX_CONF"
      nginx -t && systemctl reload nginx >/dev/null 2>&1 || true
      return 1
    fi
  fi

  if is_systemd; then
    systemctl restart x-ui
    sleep 2
    ok "وضعیت سرویس x-ui: $(systemctl is-active x-ui 2>/dev/null || echo unknown)"
  fi
  ok "حذف کامل کشورهای سورف‌شارک با موفقیت انجام شد (کاربران و سایفون دست‌نخورده ماندند)."
}

menu_surfshark() {
  need_root
  setup_colors
  if [ "${1:-}" = "status" ]; then
    surfshark_status
    return 0
  fi
  local sc
  while true; do
    local bar="${C_CYAN}${C_BOLD}"
    log ""
    printf '%s\n' "${bar}==========${C_RESET} ${C_BOLD}${C_WHITE}مدیریت سورف‌شارک (Surfshark)${C_RESET} ${bar}==========${C_RESET}"
    menu_item 1 "نصب ۱۰۰ کشور سورف‌شارک (Install 100 countries)"
    menu_item 2 "تعویض کلید اکانت جدید (Change WireGuard PrivateKey)"
    menu_item 3 "حذف کامل کشورهای سورف‌شارک (Clean Remove)"
    menu_item 4 "وضعیت فعلی سورف‌شارک (Status)"
    menu_item 0 "بازگشت به منوی اصلی (Back)"
    printf '%s\n' "${bar}====================================================${C_RESET}"
    log ""
    printf '%s' "${C_BOLD}${C_YELLOW}انتخاب شما [0-4]: ${C_RESET}"
    read -r sc || sc=0
    case "$(echo "$sc" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')" in
      1) surfshark_install || true; read -r -p "برای ادامه Enter بزنید... " _ || true ;;
      2) surfshark_change_key || true; read -r -p "برای ادامه Enter بزنید... " _ || true ;;
      3) surfshark_remove || true; read -r -p "برای ادامه Enter بزنید... " _ || true ;;
      4) surfshark_status || true; read -r -p "برای ادامه Enter بزنید... " _ || true ;;
      0|q|quit|exit|back) return 0 ;;
      "") ;;
      *) warn "لطفاً عددی بین 0 تا 4 وارد کنید." ;;
    esac
  done
}
main_menu() {
  need_root
  local c
  while true; do
    log ""
    log "برای نصب، گزینه مورد نظر را وارد کنید."
    show_main_menu
    log "RAM free: $(mem_available_mb) MB    Installed countries: $(installed_count)"
    print_selected
    log ""
    printf '%s' "${C_BOLD}${C_YELLOW}Your choice [0-9]: ${C_RESET}"
    read -r c || c=0
    case "$(echo "$c" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')" in
      1) menu_install ;;
      2) menu_uninstall ;;
      3) update_cmd ;;
      4) select_all_countries; menu_install ;;
      5) menu_add_countries ;;
      6) select_recommended; menu_install ;;
      7)
        status_cmd_with_ports
        read -r -p "Press Enter to go back... " _ || true
        ;;
      8) menu_cdn || true ;;
      9|surfshark) menu_surfshark || true ;;
      0|q|quit|exit) log "Bye. / خدانگهدار. (type 'multi' to come back)"; exit 0 ;;
      xui) menu_xui ;;
      "") ;;
      *) warn "Please type a number from 0 to 9. / یک عدد از 0 تا 9 وارد کن." ;;
    esac
  done
}

menu_xui() {
  XUI_MAP_ARG=""
  prompt_xui_map || true
}

status_cmd_with_ports() {
  local cc
  for cc in $(list_installed_ccs); do ensure_ports_for "$cc"; done
  status_cmd
}

do_install() {
  detect_arch >/dev/null
  need_root
  mkdir -p "$CONF_DIR" "$PSI_DIR" "$BACKUP_DIR"
  log ""
  log "========== Installing / در حال نصب =========="
  log ""
  apt_install
  install_tune
  install_psiphon_binary
  install_warp
  local cc added=0
  for cc in "${SELECTED[@]}"; do
    if add_country "$cc"; then
      added=$((added + 1))
    fi
  done
  install_watchdog
  write_example_outbounds
  install_self
  log ""
  log "========== Install finished / نصب تمام شد =========="
  log ""
  ok "Backend is ready: ${added} countries + WARP + auto-IP watchdog."
  ok "بک‌اند آماده است. ربات تعویض خودکار آی‌پی هر ۳ دقیقه خودکار کار می‌کند."
  print_port_table
  log ""
  probe_backends
  if [ "$SKIP_XUI" != 1 ]; then
    if [ -n "$XUI_MAP_ARG" ]; then
      run_xui_automation "$XUI_MAP_ARG" "$XUI_TEMPLATE_PORT" || true
    else
      prompt_xui_map || true
    fi
  fi
  log ""
  log "========== Useful commands / دستورهای مفید =========="
  log ""
  log "  multi                          open this menu again / باز کردن منو"
  log "  multi status                   show status / وضعیت"
  log "  multi add CH                   add one country / افزودن کشور"
  log "  multi xui                      auto-add inbounds to x-ui / اتصال خودکار به پنل"
  log "  loc-watchdog.sh pick de        force a new IP for Germany / تعویض دستی آی‌پی"
  log "  tail -f /var/log/loc-watchdog.log"
  log ""
  log "Logs use the server's local timezone. For Tehran:"
  log "  timedatectl set-timezone Asia/Tehran"
  log ""
}

main() {
  init_catalog
  parse_args "$@"
  case "$COMMAND" in
    help) usage; exit 0 ;;
    menu)
      if [ ! -t 0 ]; then
        die "No TTY. Run it in a terminal, or use:  --all --yes   or   --countries DE,NL,US --yes"
      fi
      main_menu
      ;;
    status)
      need_root
      status_cmd_with_ports
      ;;
    add)
      need_root
      [ "${#CMD_ARGS[@]}" -ge 1 ] || die "Usage: $0 add <CC>   e.g.  $0 add CH"
      apt_install
      install_psiphon_binary
      local a
      for a in "${CMD_ARGS[@]}"; do add_country "$a"; done
      write_example_outbounds
      install_self
      print_port_table
      if [ "$SKIP_XUI" != 1 ] && [ -t 0 ] && xui_present; then
        prompt_xui_map || true
      fi
      ;;
    remove)
      need_root
      [ "${#CMD_ARGS[@]}" -ge 1 ] || die "Usage: $0 remove <CC>"
      local a
      for a in "${CMD_ARGS[@]}"; do remove_country "$a"; done
      write_example_outbounds
      ;;
    pick)
      need_root
      [ "${#CMD_ARGS[@]}" -ge 1 ] || die "Usage: $0 pick <cc>   e.g.  $0 pick de"
      if [ -x "$WATCHDOG" ]; then
        "$WATCHDOG" pick "$(cc_lower "${CMD_ARGS[0]}")"
      elif [ -x /usr/local/sbin/loc-watchdog.sh ]; then
        /usr/local/sbin/loc-watchdog.sh pick "$(cc_lower "${CMD_ARGS[0]}")"
      else
        die "Watchdog is not installed yet."
      fi
      ;;
    xui)
      need_root
      if [ -n "$XUI_MAP_ARG" ]; then
        run_xui_automation "$XUI_MAP_ARG" "$XUI_TEMPLATE_PORT"
      else
        prompt_xui_map
      fi
      ;;
    cdn)
      if [ "$CDN_MUX" = 1 ]; then cdn_mux "${CMD_ARGS[0]:-}"; else cdn_enable "${CMD_ARGS[0]:-}"; fi
      ;;
    surfshark)
      menu_surfshark "${CMD_ARGS[0]:-}"
      ;;
    update) update_cmd ;;
    update-post) need_root; update_post ;;
    uninstall) uninstall_all ;;
    install)
      select_from_flags
      if [ "${#SELECTED[@]}" -eq 0 ]; then
        if [ -t 0 ]; then
          main_menu
        else
          die "No countries selected. Use --all --yes or --countries DE,NL,US --yes"
        fi
      fi
      if [ "$ASSUME_YES" != 1 ] && [ -t 0 ]; then
        ram_confirm || exit 0
      fi
      do_install
      ;;
    *)
      die "Unknown command: $COMMAND"
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ] || [ -z "${BASH_SOURCE[0]:-}" ]; then
  main "$@"
fi
