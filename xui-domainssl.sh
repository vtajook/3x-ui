#!/usr/bin/env bash
# =================================================================
#  3x-ui Domain SSL  —  Let's Encrypt certificate for a domain via
#  Cloudflare DNS (no port 80, no DNS changes, works behind relays).
#  Auto-renew by acme.sh + a daily safety check.
#  github.com/vtajook/3x-ui
#
#  install | status | renew | uninstall | check   (no argument = menu)
#  Non-interactive install:
#    DOMAIN="s2.example.ir" CF_TOKEN="..." bash xui-domainssl.sh install
#    (several names: DOMAIN="a.example.ir b.example.ir")
# =================================================================
set -u
set -f   # never glob-expand names like *.example.ir
G='\033[0;32m'; Y='\033[1;33m'; R='\033[0;31m'; C='\033[0;36m'; N='\033[0m'
ok(){ echo -e "${G}[OK]${N} $*"; }; warn(){ echo -e "${Y}[!]${N} $*"; }; err(){ echo -e "${R}[X]${N} $*"; }
[ "$(id -u)" -eq 0 ] || { err "Run as root"; exit 1; }

CONF=/etc/xui-domainssl.conf
CERT_BASE=/root/cert
ACME=/root/.acme.sh/acme.sh
LOG=/var/log/xui-domainssl.log
SELF=/usr/local/bin/xui-domainssl
RAW_URL=https://raw.githubusercontent.com/vtajook/3x-ui/main/xui-domainssl.sh
CF_API=https://api.cloudflare.com/client/v4
RENEW_BEFORE_DAYS=20     # safety check renews if fewer days are left (acme.sh normally renews at ~30)

ENV_DOMAIN="${DOMAIN:-}"; ENV_CF_TOKEN="${CF_TOKEN:-}"
ENV_TG_TOKEN="${TG_TOKEN:-}"; ENV_TG_CHAT="${TG_CHAT:-}"

log(){ echo "$(date '+%F %T') $*" >> "$LOG"; }

# ---------------- config ----------------
load_conf(){
  C_DOMAINS=""; C_TG_TOKEN=""; C_TG_CHAT=""
  if [ -f "$CONF" ]; then
    # shellcheck disable=SC1090
    . "$CONF"
    C_DOMAINS="${DOMAINS:-}"; C_TG_TOKEN="${TG_TOKEN:-}"; C_TG_CHAT="${TG_CHAT:-}"
  fi
  PRIMARY="${C_DOMAINS%% *}"
  CERT_DIR="$CERT_BASE/$(echo "$PRIMARY" | sed 's/^\*\./wildcard./')"
}
save_conf(){
  umask 077
  cat > "$CONF" <<EOF
DOMAINS="$C_DOMAINS"
TG_TOKEN="$C_TG_TOKEN"
TG_CHAT="$C_TG_CHAT"
EOF
}
tg(){
  [ -n "$C_TG_TOKEN" ] && [ -n "$C_TG_CHAT" ] || return 0
  curl -s -m 10 -X POST "https://api.telegram.org/bot${C_TG_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${C_TG_CHAT}" --data-urlencode "text=$1" >/dev/null 2>&1
}

valid_domain(){
  [[ "${1:-}" =~ ^(\*\.)?([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]
}

# ---------------- deps / acme.sh ----------------
install_deps(){
  local miss=0 c
  for c in curl openssl crontab; do command -v "$c" >/dev/null 2>&1 || miss=1; done
  [ $miss -eq 0 ] && return 0
  echo "Installing curl openssl cron ..."
  if command -v apt-get >/dev/null; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl openssl cron >/dev/null 2>&1
  elif command -v dnf >/dev/null; then dnf install -y -q curl openssl cronie >/dev/null 2>&1
  elif command -v yum >/dev/null; then yum install -y -q curl openssl cronie >/dev/null 2>&1
  fi
  command -v curl >/dev/null || { err "curl could not be installed"; return 1; }
}
ensure_acme(){
  if [ ! -x "$ACME" ]; then
    echo "Installing acme.sh ..."
    curl -fsSL https://get.acme.sh | sh -s >>"$LOG" 2>&1
    [ -x "$ACME" ] || { err "acme.sh install failed (see $LOG)"; return 1; }
  fi
  "$ACME" --upgrade >>"$LOG" 2>&1
  "$ACME" --set-default-ca --server letsencrypt >>"$LOG" 2>&1
  "$ACME" --install-cronjob >>"$LOG" 2>&1
  return 0
}

# ---------------- Cloudflare ----------------
cf_check_token(){
  local t="$1" r
  r=$(curl -s -m 15 -H "Authorization: Bearer $t" "$CF_API/user/tokens/verify")
  printf '%s' "$r" | grep -q '"success": *true' || { err "Cloudflare token is not valid"; log "cf verify: $r"; return 1; }
  ok "Cloudflare token is valid"
  # can the token see a zone for every domain?
  local zones d z found
  zones=$(curl -s -m 15 -H "Authorization: Bearer $t" "$CF_API/zones?per_page=50" | grep -o '"name": *"[^"]*"' | cut -d'"' -f4)
  for d in $C_DOMAINS; do
    d="${d#\*.}"; found=""
    for z in $zones; do case "$d" in "$z"|*".$z") found="$z";; esac; done
    if [ -n "$found" ]; then ok "Zone for $d: $found"
    else warn "Token cannot see the zone of $d (zones visible: $(echo $zones | tr '\n' ' '))"; return 1; fi
  done
  return 0
}

# ---------------- certificate ----------------
days_left(){
  [ -f "$CERT_DIR/fullchain.pem" ] || { echo -1; return; }
  local end; end=$(openssl x509 -enddate -noout -in "$CERT_DIR/fullchain.pem" 2>/dev/null | cut -d= -f2)
  [ -z "$end" ] && { echo -1; return; }
  echo $(( ( $(date -d "$end" +%s) - $(date +%s) ) / 86400 ))
}
cert_covers(){
  local txt d
  txt=$(openssl x509 -in "$CERT_DIR/fullchain.pem" -noout -text 2>/dev/null) || return 1
  for d in $C_DOMAINS; do printf '%s' "$txt" | grep -qF "DNS:$d" || return 1; done
}

issue_cert(){
  local rc d; local -a args=()
  for d in $C_DOMAINS; do args+=(-d "$d"); done
  [ -n "${1:-}" ] && args+=("$1")
  "$ACME" --issue --dns dns_cf "${args[@]}" --server letsencrypt --keylength ec-256 >>"$LOG" 2>&1
  rc=$?
  # 2 = still valid, nothing to do
  if [ $rc -ne 0 ] && [ $rc -ne 2 ]; then log "issue failed rc=$rc"; return 1; fi
  mkdir -p "$CERT_DIR"
  "$ACME" --install-cert -d "$PRIMARY" --ecc \
    --key-file "$CERT_DIR/privkey.pem" --fullchain-file "$CERT_DIR/fullchain.pem" \
    --reloadcmd "chmod 600 $CERT_DIR/privkey.pem; systemctl restart x-ui 2>/dev/null || true" >>"$LOG" 2>&1 || return 1
  cert_covers
}

# ---------------- timer ----------------
install_self(){
  if [ -f "$0" ] && [ "$0" != "$SELF" ]; then cp -f "$0" "$SELF"
  elif [ "$0" != "$SELF" ]; then curl -fsSL "$RAW_URL" -o "$SELF"; fi
  chmod +x "$SELF"
}
install_timer(){
  if command -v systemctl >/dev/null && [ -d /run/systemd/system ]; then
    cat > /etc/systemd/system/xui-domainssl.service <<EOF
[Unit]
Description=Domain certificate safety check
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$SELF check
EOF
    cat > /etc/systemd/system/xui-domainssl.timer <<'EOF'
[Unit]
Description=Domain certificate safety check (daily)
[Timer]
OnCalendar=*-*-* 00:40:00
RandomizedDelaySec=900
Persistent=true
[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable --now xui-domainssl.timer >/dev/null 2>&1 && ok "Daily safety check enabled"
  else
    echo "40 0 * * * root $SELF check >/dev/null 2>&1" > /etc/cron.d/xui-domainssl
    ok "Daily safety check added (cron)"
  fi
}

# ================= actions =================
do_install(){
  load_conf
  echo -e "${C}== 3x-ui Domain SSL (Cloudflare DNS) ==${N}"
  install_deps || exit 1

  local x
  if [ -n "$ENV_DOMAIN" ]; then C_DOMAINS="$ENV_DOMAIN"
  elif [ -t 0 ]; then read -rp "Domain(s) for this server [${C_DOMAINS}]: " x; C_DOMAINS="${x:-$C_DOMAINS}"; fi
  C_DOMAINS=$(echo "$C_DOMAINS" | tr ',' ' ' | xargs)
  [ -n "$C_DOMAINS" ] || { err "No domain given"; exit 1; }
  for x in $C_DOMAINS; do valid_domain "$x" || { err "Invalid domain: $x"; exit 1; }; done
  PRIMARY="${C_DOMAINS%% *}"; CERT_DIR="$CERT_BASE/$(echo "$PRIMARY" | sed 's/^\*\./wildcard./')"

  local tok="$ENV_CF_TOKEN"
  if [ -z "$tok" ]; then
    tok=$(sed -n "s/^SAVED_CF_Token='\{0,1\}\([^']*\)'\{0,1\}$/\1/p" /root/.acme.sh/account.conf 2>/dev/null | head -1)
    if [ -n "$tok" ]; then ok "Using the Cloudflare token saved on this server"
    elif [ -t 0 ]; then read -rsp "Cloudflare API token (hidden): " tok; echo; fi
  fi
  [ -n "$tok" ] || { err "No Cloudflare token"; exit 1; }
  cf_check_token "$tok" || exit 1

  [ -n "$ENV_TG_TOKEN" ] && C_TG_TOKEN="$ENV_TG_TOKEN"
  [ -n "$ENV_TG_CHAT" ] && C_TG_CHAT="$ENV_TG_CHAT"
  if [ -t 0 ] && [ -z "$C_TG_TOKEN" ]; then
    read -rp "Telegram bot token for alerts (Enter = skip): " x
    if [ -n "$x" ]; then C_TG_TOKEN="$x"; read -rp "Telegram chat id: " C_TG_CHAT; fi
  fi
  [[ -z "$C_TG_TOKEN" || "$C_TG_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]] || { warn "Bad bot token, alerts off"; C_TG_TOKEN=""; C_TG_CHAT=""; }
  [[ -z "$C_TG_CHAT" || "$C_TG_CHAT" =~ ^-?[0-9]+$ ]] || { warn "Bad chat id, alerts off"; C_TG_TOKEN=""; C_TG_CHAT=""; }
  save_conf

  ensure_acme || exit 1
  export CF_Token="$tok"
  echo "Requesting certificate for: $C_DOMAINS (about 1 minute) ..."
  if ! issue_cert; then
    err "Certificate request failed. Last log lines:"
    tail -n 20 "$LOG" | sed 's/^/    /'
    exit 1
  fi
  unset CF_Token
  ok "Certificate ready, $(days_left) days left"
  install_self
  install_timer
  log "installed for $C_DOMAINS"
  tg "✅ SSL for $C_DOMAINS is ready on $(hostname). Auto renew is on."

  echo
  echo -e "${G}Use these paths in the inbound (Security: TLS):${N}"
  echo "  Public key : $CERT_DIR/fullchain.pem"
  echo "  Private key: $CERT_DIR/privkey.pem"
  echo "  SNI        : ${PRIMARY#\*.}"
  echo "Renews automatically ~30 days before expiry, then restarts x-ui for a few seconds."
  echo "Status: xui-domainssl status"
}

do_check(){
  load_conf
  [ -n "$PRIMARY" ] || exit 0
  [ -f "$LOG" ] && [ "$(stat -c%s "$LOG")" -gt 1048576 ] && tail -n 300 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
  local left; left=$(days_left)
  if [ "$left" -ge "$RENEW_BEFORE_DAYS" ] && cert_covers; then exit 0; fi
  log "check: $left days left -> forcing renew"
  if issue_cert "--force"; then
    log "check renew OK"; tg "✅ SSL $C_DOMAINS renewed on $(hostname), $(days_left) days left"
  else
    log "check renew FAILED"; tg "❌ SSL $C_DOMAINS renew FAILED on $(hostname). Days left: $left. Check: xui-domainssl status"
  fi
}

do_status(){
  load_conf
  echo -e "${C}======= DOMAIN SSL STATUS =======${N}"
  [ -n "$PRIMARY" ] || { echo "Not installed."; return; }
  echo "Domains     : $C_DOMAINS"
  local left; left=$(days_left)
  if [ "$left" -lt 0 ]; then echo -e "Certificate : ${R}missing${N}"
  else
    echo "Expires     : $(openssl x509 -enddate -noout -in "$CERT_DIR/fullchain.pem" | cut -d= -f2)"
    echo "Days left   : $left"
    cert_covers && echo -e "Covers all  : ${G}yes${N}" || echo -e "Covers all  : ${R}no${N}"
  fi
  echo "Files       : $CERT_DIR/fullchain.pem , privkey.pem"
  grep -q '^SAVED_CF_Token' /root/.acme.sh/account.conf 2>/dev/null && echo "CF token    : saved" || echo -e "CF token    : ${R}not saved${N}"
  crontab -l 2>/dev/null | grep -q 'acme.sh --cron' && echo "acme.sh cron: on" || echo -e "acme.sh cron: ${R}missing${N}"
  if systemctl is-enabled xui-domainssl.timer >/dev/null 2>&1; then echo "Safety check: $(systemctl is-active xui-domainssl.timer)"
  elif [ -f /etc/cron.d/xui-domainssl ]; then echo "Safety check: cron"
  else echo -e "Safety check: ${R}missing${N}"; fi
  echo "Telegram    : $([ -n "$C_TG_TOKEN" ] && echo on || echo off)"
  echo "--- last log ---"; tail -n 5 "$LOG" 2>/dev/null
  echo -e "${C}=================================${N}"
}

do_renew(){
  load_conf
  [ -n "$PRIMARY" ] || { err "Not installed"; exit 1; }
  ensure_acme >/dev/null 2>&1
  if issue_cert "--force"; then ok "Renewed, $(days_left) days left"; tg "✅ SSL $C_DOMAINS renewed manually on $(hostname)"
  else err "Renew failed:"; tail -n 20 "$LOG" | sed 's/^/    /'; fi
}

do_uninstall(){
  load_conf
  if [ -t 0 ]; then
    warn "Inbounds that use $CERT_DIR will stop working after this."
    read -rp "Remove domain SSL? [y/N]: " a; [[ "$a" =~ ^[Yy]$ ]] || exit 0
  fi
  systemctl disable --now xui-domainssl.timer >/dev/null 2>&1
  rm -f /etc/systemd/system/xui-domainssl.service /etc/systemd/system/xui-domainssl.timer /etc/cron.d/xui-domainssl
  systemctl daemon-reload 2>/dev/null
  [ -n "$PRIMARY" ] && [ -x "$ACME" ] && "$ACME" --remove -d "$PRIMARY" --ecc >/dev/null 2>&1
  [ -n "$PRIMARY" ] && rm -rf "/root/.acme.sh/${PRIMARY}_ecc" "$CERT_DIR"
  rm -f "$CONF" "$SELF"
  ok "Removed."
}

menu(){
  echo -e "${C}"
  echo "  ╔══════════════════════════════════════╗"
  echo "  ║  3x-ui Domain SSL (Cloudflare DNS)   ║"
  echo "  ║  github.com/vtajook/3x-ui            ║"
  echo -e "  ╚══════════════════════════════════════╝${N}"
  echo "  1) Install / change domain"
  echo "  2) Status"
  echo "  3) Renew now"
  echo "  4) Uninstall"
  echo "  0) Exit"
  read -rp "  Choose: " c
  case "$c" in 1) do_install;; 2) do_status;; 3) do_renew;; 4) do_uninstall;; *) exit 0;; esac
}

case "${1:-}" in
  install) do_install;; status) do_status;; renew) do_renew;;
  uninstall|remove) do_uninstall;; check) do_check;; *) menu;;
esac
