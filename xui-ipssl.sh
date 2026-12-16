#!/usr/bin/env bash
# =================================================================
#  3x-ui IP SSL  —  auto Let's Encrypt certificate for the panel IP
#  (shortlived profile, ~6.6 days) with its own renewal timer.
#  github.com/vtajook/3x-ui
#
#  install | status | renew | clean | uninstall | auto   (no argument = menu)
#  Optional env for non-interactive install:
#    IP=1.2.3.4 RENEW_HOUR=4 TG_TOKEN=... TG_CHAT=... EMAIL=...
# =================================================================
set -u
G='\033[0;32m'; Y='\033[1;33m'; R='\033[0;31m'; C='\033[0;36m'; N='\033[0m'
ok(){ echo -e "${G}[OK]${N} $*"; }; warn(){ echo -e "${Y}[!]${N} $*"; }; err(){ echo -e "${R}[X]${N} $*"; }
[ "$(id -u)" -eq 0 ] || { err "Run as root"; exit 1; }

CONF=/etc/xui-ipssl.conf
CERT_DIR=/root/cert/ip
ACME=/root/.acme.sh/acme.sh
LOG=/var/log/xui-ipssl.log
SELF=/usr/local/bin/xui-ipssl
XUI_BIN=/usr/local/x-ui/x-ui
DB=/etc/x-ui/x-ui.db
RAW_URL=https://raw.githubusercontent.com/vtajook/3x-ui/main/xui-ipssl.sh
SYSD_DIR=/etc/systemd/system
CRON_DIRS="/etc/cron.d /etc/cron.hourly /etc/cron.daily /etc/cron.weekly"
PF=""; STOPPED=""; XUI_STOPPED=0
# renew when less than this many seconds are left
RENEW_BEFORE=172800   # 2 days (scheduled, at RENEW_HOUR)
URGENT_BEFORE=129600  # 36 h  (retry every hour if scheduled renew failed)
# capture env overrides before the config file is sourced
ENV_IP="${IP:-}"; ENV_RENEW_HOUR="${RENEW_HOUR:-}"; ENV_EMAIL="${EMAIL:-}"
ENV_TG_TOKEN="${TG_TOKEN:-}"; ENV_TG_CHAT="${TG_CHAT:-}"

log(){ echo "$(date '+%F %T') $*" >> "$LOG"; }

# ---------------- config ----------------
load_conf(){
  C_IP=""; C_RENEW_HOUR=4; C_TZ="Asia/Tehran"; C_EMAIL=""; C_TG_TOKEN=""; C_TG_CHAT=""
  if [ -f "$CONF" ]; then
    # shellcheck disable=SC1090
    . "$CONF"
    C_IP="${IP:-}"; C_RENEW_HOUR="${RENEW_HOUR:-4}"; C_TZ="${LOCAL_TZ:-Asia/Tehran}"
    C_EMAIL="${EMAIL:-}"; C_TG_TOKEN="${TG_TOKEN:-}"; C_TG_CHAT="${TG_CHAT:-}"
  fi
}
save_conf(){
  umask 077
  cat > "$CONF" <<EOF
IP="$C_IP"
RENEW_HOUR=$C_RENEW_HOUR
LOCAL_TZ="$C_TZ"
EMAIL="$C_EMAIL"
TG_TOKEN="$C_TG_TOKEN"
TG_CHAT="$C_TG_CHAT"
EOF
}

tg(){
  [ -n "$C_TG_TOKEN" ] && [ -n "$C_TG_CHAT" ] || return 0
  curl -s -m 10 -X POST "https://api.telegram.org/bot${C_TG_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${C_TG_CHAT}" --data-urlencode "text=$1" >/dev/null 2>&1
}

# ---------------- IP ----------------
valid_ip(){
  [[ "${1:-}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local a b c d o; IFS=. read -r a b c d <<<"$1"
  for o in $a $b $c $d; do [[ "$o" =~ ^(0|[1-9][0-9]{0,2})$ ]] && [ "$o" -le 255 ] || return 1; done
  case "$1" in
    0.*|10.*|127.*|169.254.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) return 1;;
    100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*) return 1;;
  esac
  return 0
}
detect_ip(){
  # 1) primary public IPv4 on the default-route interface (correct even with extra SNAT IPs)
  local ifc u x
  ifc=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  for x in $(ip -4 -o addr show ${ifc:+dev "$ifc"} scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1); do
    valid_ip "$x" && { echo "$x"; return 0; }
  done
  # 2) NAT servers: ask the internet
  for u in https://api.ipify.org https://ipv4.icanhazip.com https://checkip.amazonaws.com https://ifconfig.me/ip; do
    x=$(curl -4 -s -m 6 "$u" 2>/dev/null | tr -d '[:space:]')
    valid_ip "$x" && { echo "$x"; return 0; }
  done
}

# ---------------- deps / acme.sh ----------------
install_deps(){
  local miss=0 c
  for c in curl socat openssl crontab; do command -v "$c" >/dev/null 2>&1 || miss=1; done
  [ $miss -eq 0 ] && return 0
  echo "Installing curl socat openssl cron ..."
  if command -v apt-get >/dev/null; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl socat openssl cron >/dev/null 2>&1
  elif command -v dnf >/dev/null; then dnf install -y -q curl socat openssl cronie >/dev/null 2>&1
  elif command -v yum >/dev/null; then yum install -y -q curl socat openssl cronie >/dev/null 2>&1
  elif command -v apk >/dev/null; then apk add -q curl socat openssl dcron >/dev/null 2>&1
  fi
  command -v socat >/dev/null || { err "socat could not be installed"; return 1; }
}

ensure_acme(){
  if [ ! -x "$ACME" ]; then
    echo "Installing acme.sh ..."
    curl -fsSL https://get.acme.sh | sh -s ${C_EMAIL:+email=$C_EMAIL} >>"$LOG" 2>&1
    [ -x "$ACME" ] || { err "acme.sh install failed (see $LOG)"; return 1; }
  fi
  "$ACME" --upgrade >>"$LOG" 2>&1
  "$ACME" --set-default-ca --server letsencrypt >>"$LOG" 2>&1
  if "$ACME" --help 2>&1 | grep -q -- '--cert-profile'; then PF="--cert-profile"
  elif "$ACME" --help 2>&1 | grep -q -- '--certificate-profile'; then PF="--certificate-profile"
  else err "acme.sh is too old (no profile support)"; return 1; fi
  return 0
}

# ---------------- port 80 / firewall ----------------
port80_owner(){
  ss -Hltnp 'sport = :80' 2>/dev/null | grep -o 'users:(("[^"]*' | head -1 | cut -d'"' -f2
}
free_port80(){
  STOPPED=""; XUI_STOPPED=0
  local who i
  who=$(port80_owner)
  [ -z "$who" ] && return 0
  case "$who" in
    xray*|x-ui*)
      log "port 80 used by $who -> stopping x-ui panel"
      systemctl stop x-ui 2>/dev/null || rc-service x-ui stop 2>/dev/null
      XUI_STOPPED=1
      pkill -f 'xray-linux' 2>/dev/null
      for i in $(seq 1 15); do [ -z "$(port80_owner)" ] && break; sleep 1; done
      ;;
    nginx|apache2|httpd|caddy|lighttpd|haproxy)
      systemctl stop "$who" 2>/dev/null && STOPPED="$who" && log "stopped $who for HTTP challenge"
      sleep 1;;
    *)
      err "Port 80 is used by '$who' (not x-ui). Stop it first."
      log "port 80 busy by $who"; return 1;;
  esac
  who=$(port80_owner)
  if [ -n "$who" ]; then
    err "Port 80 is still busy ($who)"; log "port 80 still busy by $who"; restore_port80; return 1
  fi
  return 0
}
restore_port80(){
  [ -n "$STOPPED" ] && systemctl start "$STOPPED" 2>/dev/null; STOPPED=""
  if [ "$XUI_STOPPED" -eq 1 ]; then
    systemctl start x-ui 2>/dev/null || rc-service x-ui start 2>/dev/null
    log "x-ui panel started again"
  fi
}
open_fw(){
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow 80/tcp >/dev/null 2>&1 && ok "ufw: port 80 opened"
  fi
  if command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port=80/tcp >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1 && ok "firewalld: port 80 opened"
  fi
}

# ---------------- certificate ----------------
secs_left(){
  [ -f "$CERT_DIR/fullchain.pem" ] || { echo -1; return; }
  local end; end=$(openssl x509 -enddate -noout -in "$CERT_DIR/fullchain.pem" 2>/dev/null | cut -d= -f2)
  [ -z "$end" ] && { echo -1; return; }
  echo $(( $(date -d "$end" +%s) - $(date +%s) ))
}
cert_has_ip(){
  [ -f "$CERT_DIR/fullchain.pem" ] && \
  openssl x509 -in "$CERT_DIR/fullchain.pem" -noout -text 2>/dev/null | grep -Eq "IP Address:${C_IP//./\\.}(,|[[:space:]]*$)"
}

issue_cert(){
  free_port80 || return 1
  local rc=0
  "$ACME" --issue -d "$C_IP" --standalone --httpport 80 --server letsencrypt \
          "$PF" shortlived --days 30 --keylength 2048 --force >>"$LOG" 2>&1 || rc=1
  if [ $rc -eq 0 ]; then
    mkdir -p "$CERT_DIR"
    "$ACME" --install-cert -d "$C_IP" \
            --key-file "$CERT_DIR/privkey.pem" --fullchain-file "$CERT_DIR/fullchain.pem" >>"$LOG" 2>&1 || rc=1
    chmod 600 "$CERT_DIR/privkey.pem" 2>/dev/null; chmod 644 "$CERT_DIR/fullchain.pem" 2>/dev/null
  else
    log "issue failed"
  fi
  [ "${HOLD_XUI:-0}" -eq 1 ] || restore_port80
  [ $rc -eq 0 ] && cert_has_ip
}

set_panel_cert(){
  if [ -x "$XUI_BIN" ] && "$XUI_BIN" cert -webCert "$CERT_DIR/fullchain.pem" -webCertKey "$CERT_DIR/privkey.pem" >>"$LOG" 2>&1; then
    ok "Panel certificate set"; return 0
  fi
  if [ -f "$DB" ] && command -v python3 >/dev/null; then
    python3 - "$DB" "$CERT_DIR/fullchain.pem" "$CERT_DIR/privkey.pem" <<'PY' && { ok "Panel certificate set (db)"; return 0; }
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
for k, v in (("webCertFile", sys.argv[2]), ("webKeyFile", sys.argv[3])):
    if c.execute("update settings set value=? where key=?", (v, k)).rowcount == 0:
        c.execute("insert into settings(key,value) values(?,?)", (k, v))
c.commit()
PY
  fi
  err "Could not set the panel certificate automatically."
  echo "    Panel > Settings > Certificate: $CERT_DIR/fullchain.pem  /  $CERT_DIR/privkey.pem"
  return 1
}
reset_panel_cert(){
  if [ -x "$XUI_BIN" ] && "$XUI_BIN" cert -reset >>"$LOG" 2>&1; then return 0; fi
  [ -f "$DB" ] && command -v python3 >/dev/null && python3 - "$DB" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("update settings set value='' where key in ('webCertFile','webKeyFile')"); c.commit()
PY
}

restart_xui(){ systemctl restart x-ui 2>/dev/null || rc-service x-ui restart 2>/dev/null || true; }

renew_now(){
  local reason="$1"
  log "renew start ($reason) ip=$C_IP"
  ensure_acme >/dev/null 2>&1 || { log "acme.sh not ready"; tg "❌ SSL $C_IP: acme.sh error"; return 1; }
  if issue_cert; then
    [ "$XUI_STOPPED" -eq 1 ] || restart_xui
    local d; d=$(TZ="$C_TZ" date -d "@$(( $(date +%s) + $(secs_left) ))" '+%F %H:%M')
    log "renew OK, expires $d"
    tg "✅ SSL panel $C_IP renewed. Valid until $d"
    return 0
  else
    log "renew FAILED"
    tg "❌ SSL panel $C_IP renew FAILED ($reason). Hours left: $(( $(secs_left) / 3600 )). Will retry every hour."
    return 1
  fi
}

# ---------------- old setups ----------------
# does this text look like an SSL-renew job for this panel/IP (and is not ours)?
is_old_ssl(){
  local t="$1"
  printf '%s' "$t" | grep -qE 'xui-ipssl|xui-domainssl|Domain certificate safety check' && return 1
  printf '%s' "$t" | grep -qiE 'acme\.sh[^|;&]*--(renew|issue)' && return 0
  printf '%s' "$t" | grep -qiE 'acme|certbot|cert|ssl' && \
  printf '%s' "$t" | grep -qF -e "$C_IP" -e 'x-ui' && return 0
  return 1
}
# text script files referenced by a unit/cron line (binaries are ignored)
ref_scripts(){
  local f
  for f in $(printf '%s' "$1" | grep -oE '(/root|/usr/local/bin|/opt|/usr/local/sbin)/[^ ;&|"]+'); do
    [ -f "$f" ] || continue
    case "$f" in */.acme.sh/*|"$SELF"|*/x-ui/*) continue;; esac
    LC_ALL=C grep -qI '' "$f" 2>/dev/null && echo "$f"
  done
}
# the text plus the contents of the scripts it calls
expand_text(){
  local f
  printf '%s\n' "$1"
  for f in $(ref_scripts "$1"); do head -c 20000 "$f" 2>/dev/null; echo; done
}
# delete referenced scripts that are SSL scripts themselves
rm_ref_script(){
  local f
  for f in $(ref_scripts "$1"); do
    if is_old_ssl "$(head -c 20000 "$f" 2>/dev/null)"; then
      rm -f "$f" && echo "    - script: $f" && log "cleanup: removed script $f"
    fi
  done
}

cleanup_old(){
  local d f n=0 txt base
  REMOVED_UNITS=""
  echo "Looking for old SSL setups for $C_IP ..."
  # 1) acme.sh entries for this IP (3x-ui menu / manual)
  for d in "/root/.acme.sh/${C_IP}" "/root/.acme.sh/${C_IP}_ecc"; do
    [ -d "$d" ] || continue
    if [ "${d%_ecc}" != "$d" ]; then "$ACME" --remove -d "$C_IP" --ecc >>"$LOG" 2>&1
    else "$ACME" --remove -d "$C_IP" >>"$LOG" 2>&1; fi
    rm -rf "$d"; n=$((n+1)); echo "    - acme.sh entry: $(basename "$d")"
  done
  # 2) systemd services/timers
  for f in "$SYSD_DIR"/*.service "$SYSD_DIR"/*.timer; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    base=$(basename "$f")
    case "$base" in xui-ipssl.*|xui-net-tune.*|xui-zram.*|x-ui.service) continue;; esac
    txt=$(cat "$f")
    is_old_ssl "$(expand_text "$txt")" || continue
    rm_ref_script "$txt"
    systemctl disable --now "$base" >/dev/null 2>&1
    rm -f "$f"; n=$((n+1)); echo "    - systemd: $base"; log "cleanup: removed unit $base"
    REMOVED_UNITS="$REMOVED_UNITS $base"
  done
  # timers that start a service removed above
  for f in "$SYSD_DIR"/*.timer; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    base=$(basename "$f" .timer)
    [ "$base" = "xui-ipssl" ] && continue
    local svc; svc=$(sed -n 's/^Unit=[[:space:]]*//p' "$f" | head -1); svc="${svc:-$base.service}"
    case " $REMOVED_UNITS " in *" $svc "*)
      systemctl disable --now "$base.timer" >/dev/null 2>&1; rm -f "$f"; n=$((n+1)); echo "    - systemd: $base.timer";;
    esac
  done
  systemctl daemon-reload 2>/dev/null
  # 3) cron files
  for d in $CRON_DIRS; do
    for f in "$d"/*; do
      [ -f "$f" ] || continue
      case "$(basename "$f")" in xui-ipssl|xui-log-clean|e2scrub_all|popularity-contest|logrotate|man-db|dpkg|apt-compat|sysstat|.placeholder) continue;; esac
      txt=$(cat "$f")
      is_old_ssl "$(expand_text "$txt")" || continue
      rm_ref_script "$txt"
      rm -f "$f"; n=$((n+1)); echo "    - cron file: $f"; log "cleanup: removed $f"
    done
  done
  # 4) root crontab lines (acme.sh's own --cron line is kept)
  if crontab -l >/dev/null 2>&1; then
    local keep="" line removed=0
    while IFS= read -r line; do
      if [ -n "$line" ] && [ "${line#\#}" = "$line" ] && is_old_ssl "$(expand_text "$line")"; then
        rm_ref_script "$line"; removed=$((removed+1)); echo "    - crontab: $line"
      else keep="${keep}${line}"$'\n'; fi
    done < <(crontab -l 2>/dev/null)
    if [ $removed -gt 0 ]; then printf '%s' "$keep" | crontab -; n=$((n+removed)); fi
  fi
  if [ $n -gt 0 ]; then ok "Removed $n old SSL item(s)"; log "cleanup removed $n items"
  else ok "No old SSL setup found"; fi
}

do_clean(){
  load_conf
  [ -n "$C_IP" ] || C_IP=$(detect_ip)
  valid_ip "$C_IP" || { err "Could not detect the server IP"; exit 1; }
  [ -x "$ACME" ] || ACME=true
  cleanup_old
}

# ---------------- timer ----------------
install_self(){
  if [ -f "$0" ] && [ "$0" != "$SELF" ]; then cp -f "$0" "$SELF"
  elif [ "$0" != "$SELF" ]; then curl -fsSL "$RAW_URL" -o "$SELF"; fi
  chmod +x "$SELF"
}
install_timer(){
  if command -v systemctl >/dev/null && [ -d /run/systemd/system ]; then
    cat > /etc/systemd/system/xui-ipssl.service <<EOF
[Unit]
Description=3x-ui IP SSL auto renew
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$SELF auto
EOF
    cat > /etc/systemd/system/xui-ipssl.timer <<'EOF'
[Unit]
Description=3x-ui IP SSL check (hourly)
[Timer]
OnBootSec=3min
OnCalendar=*-*-* *:07:00
RandomizedDelaySec=180
Persistent=true
[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable --now xui-ipssl.timer >/dev/null 2>&1 && ok "Hourly check timer enabled"
  else
    echo "7 * * * * root $SELF auto >/dev/null 2>&1" > /etc/cron.d/xui-ipssl
    ok "Hourly cron job added"
  fi
}

# ================= actions =================
do_auto(){
  load_conf
  [ -n "$C_IP" ] || exit 0
  # keep log small
  [ -f "$LOG" ] && [ "$(stat -c%s "$LOG")" -gt 1048576 ] && tail -n 300 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
  local left hour reason=""
  left=$(secs_left)
  hour=$(TZ="$C_TZ" date +%H); hour=$((10#$hour))
  if [ "$left" -lt 0 ] || ! cert_has_ip; then reason="missing/expired"
  elif [ "$left" -lt "$URGENT_BEFORE" ]; then reason="urgent <36h"
  elif [ "$left" -lt "$RENEW_BEFORE" ] && [ "$hour" -eq "$C_RENEW_HOUR" ]; then reason="scheduled <2d"
  fi
  [ -z "$reason" ] && exit 0
  renew_now "$reason"
}

do_install(){
  load_conf
  echo -e "${C}== 3x-ui IP SSL install ==${N}"
  install_deps || exit 1
  local det; det=$(detect_ip)
  if [ -n "$ENV_IP" ] && valid_ip "$ENV_IP"; then C_IP="$ENV_IP"
  else
    [ -n "$C_IP" ] && det="$C_IP"
    local all; all=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | tr '\n' ' ')
    [ -n "$all" ] && echo "IPs on this server: $all"
    if [ -t 0 ]; then read -rp "Server public IPv4 [${det}]: " x; C_IP="${x:-$det}"; else C_IP="$det"; fi
  fi
  valid_ip "$C_IP" || { err "Invalid public IP: '$C_IP'"; exit 1; }
  [ -n "$ENV_RENEW_HOUR" ] && C_RENEW_HOUR="$ENV_RENEW_HOUR"
  [[ "$C_RENEW_HOUR" =~ ^([0-9]|1[0-9]|2[0-3])$ ]] || C_RENEW_HOUR=4
  [ -n "$ENV_EMAIL" ] && C_EMAIL="$ENV_EMAIL"
  [ -n "$ENV_TG_TOKEN" ] && C_TG_TOKEN="$ENV_TG_TOKEN"
  [ -n "$ENV_TG_CHAT" ] && C_TG_CHAT="$ENV_TG_CHAT"
  if [ -t 0 ] && [ -z "$ENV_TG_TOKEN" ]; then
    read -rp "Telegram bot token for alerts (Enter = skip): " x
    if [ -n "$x" ]; then
      C_TG_TOKEN="$x"; read -rp "Telegram chat id: " C_TG_CHAT
    fi
  fi
  [[ -z "$C_TG_TOKEN" || "$C_TG_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]] || { warn "Bad bot token, alerts disabled"; C_TG_TOKEN=""; C_TG_CHAT=""; }
  [[ -z "$C_TG_CHAT" || "$C_TG_CHAT" =~ ^-?[0-9]+$ ]] || { warn "Bad chat id, alerts disabled"; C_TG_TOKEN=""; C_TG_CHAT=""; }
  [[ -z "$C_EMAIL" || "$C_EMAIL" =~ ^[^[:space:]\"@]+@[^[:space:]\"@]+\.[^[:space:]\"@]+$ ]] || C_EMAIL=""
  save_conf
  ok "IP: $C_IP | renew hour: ${C_RENEW_HOUR}:00 ($C_TZ)"

  open_fw
  ensure_acme || exit 1
  cleanup_old
  echo "Requesting certificate from Let's Encrypt ..."
  [ -n "$(port80_owner)" ] && warn "Port 80 is used by $(port80_owner): the panel will be stopped for a few seconds."
  HOLD_XUI=1
  if ! issue_cert; then
    restore_port80
    err "Certificate request failed. Last log lines:"
    tail -n 15 "$LOG" | sed 's/^/    /'
    echo
    warn "Check: port 80 open in the provider firewall, nothing else on port 80,"
    warn "and the server reachable from outside Iran (Let's Encrypt checks from abroad)."
    exit 1
  fi
  ok "Certificate issued: expires $(TZ="$C_TZ" date -d "@$(( $(date +%s) + $(secs_left) ))" '+%F %H:%M')"
  set_panel_cert
  local was=$XUI_STOPPED; restore_port80; [ "$was" -eq 1 ] || restart_xui
  HOLD_XUI=0
  install_self
  install_timer
  log "installed for $C_IP"
  tg "✅ SSL for panel $C_IP is active, auto renew is on."

  local port path
  if [ -x "$XUI_BIN" ]; then
    port=$("$XUI_BIN" setting -show true 2>/dev/null | awk -F': *' 'tolower($1) ~ /^port$/{print $2; exit}')
    path=$("$XUI_BIN" setting -show true 2>/dev/null | awk -F': *' 'tolower($1) ~ /webbasepath/{print $2; exit}')
  fi
  echo
  echo -e "${G}Panel address:${N} https://${C_IP}:${port:-PORT}${path:-/}"
  echo "Renews automatically every ~5 days (when < 2 days left) at ${C_RENEW_HOUR}:00 ($C_TZ)."
  echo "If port 80 is used by your configs, the panel stops for ~15-30 seconds, then starts again."
  echo "If it fails, it retries every hour once < 36 hours are left."
  echo "Status: xui-ipssl status"
}

do_status(){
  load_conf
  echo -e "${C}======= IP SSL STATUS =======${N}"
  if [ -z "$C_IP" ]; then echo "Not installed."; return; fi
  echo "IP            : $C_IP"
  local left; left=$(secs_left)
  if [ "$left" -lt 0 ]; then echo -e "Certificate   : ${R}missing/expired${N}"
  else
    echo "Expires       : $(TZ="$C_TZ" date -d "@$(( $(date +%s) + left ))" '+%F %H:%M') ($C_TZ)"
    echo "Time left     : $(( left / 86400 ))d $(( left % 86400 / 3600 ))h"
    cert_has_ip && echo -e "Matches IP    : ${G}yes${N}" || echo -e "Matches IP    : ${R}no${N}"
    echo "Issuer        : $(openssl x509 -issuer -noout -in "$CERT_DIR/fullchain.pem" 2>/dev/null | sed 's/^issuer= *//')"
  fi
  echo "Renew window  : < 2 days left, at ${C_RENEW_HOUR}:00 $C_TZ (retry hourly if < 36h)"
  echo "Port 80 now   : $(port80_owner || true)"
  if command -v systemctl >/dev/null && systemctl is-enabled xui-ipssl.timer >/dev/null 2>&1; then
    echo "Timer         : $(systemctl is-active xui-ipssl.timer)"
  elif [ -f /etc/cron.d/xui-ipssl ]; then echo "Timer         : cron"
  else echo -e "Timer         : ${R}missing${N}"; fi
  echo "Telegram      : $([ -n "$C_TG_TOKEN" ] && echo on || echo off)"
  echo "--- last log ---"; tail -n 5 "$LOG" 2>/dev/null
  echo -e "${C}=============================${N}"
}

do_renew(){
  load_conf
  [ -n "$C_IP" ] || { err "Not installed. Run install first."; exit 1; }
  renew_now "manual" && ok "Renewed" || { err "Failed:"; tail -n 15 "$LOG" | sed 's/^/    /'; }
}

do_uninstall(){
  load_conf
  if [ -t 0 ]; then read -rp "Remove auto SSL and switch panel back to HTTP? [y/N]: " a; [[ "$a" =~ ^[Yy]$ ]] || exit 0; fi
  systemctl disable --now xui-ipssl.timer >/dev/null 2>&1
  rm -f /etc/systemd/system/xui-ipssl.service /etc/systemd/system/xui-ipssl.timer /etc/cron.d/xui-ipssl
  systemctl daemon-reload 2>/dev/null
  reset_panel_cert
  [ -n "$C_IP" ] && [ -x "$ACME" ] && "$ACME" --remove -d "$C_IP" >/dev/null 2>&1
  rm -rf "$CERT_DIR" "/root/.acme.sh/${C_IP}" "/root/.acme.sh/${C_IP}_ecc" 2>/dev/null
  rm -f "$CONF" "$SELF"
  restart_xui
  ok "Removed. Panel is back on HTTP."
}

menu(){
  echo -e "${C}"
  echo "  ╔══════════════════════════════════════╗"
  echo "  ║   3x-ui  IP SSL  (auto renew)        ║"
  echo "  ║   github.com/vtajook/3x-ui           ║"
  echo -e "  ╚══════════════════════════════════════╝${N}"
  echo "  1) Install / reinstall"
  echo "  2) Status"
  echo "  3) Renew now"
  echo "  4) Remove old SSL scripts only"
  echo "  5) Uninstall"
  echo "  0) Exit"
  read -rp "  Choose: " c
  case "$c" in 1) do_install;; 2) do_status;; 3) do_renew;; 4) do_clean;; 5) do_uninstall;; *) exit 0;; esac
}

case "${1:-}" in
  install) do_install;; status) do_status;; renew) do_renew;;
  uninstall|remove) do_uninstall;; clean) do_clean;; auto) do_auto;; *) menu;;
esac
