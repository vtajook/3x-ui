#!/usr/bin/env bash
# =================================================================
#  3x-ui Domain SSL v2  —  Let's Encrypt certificates for domains via
#  Cloudflare DNS (no port 80, no DNS changes, works behind relays).
#  Many domains per server, menu, manual renew, automatic renew.
#  github.com/vtajook/3x-ui
#
#  Menu:            xui-domainssl
#  Commands:        add DOMAIN... | list | renew DOMAIN|all | remove DOMAIN
#                   paths | check | update | uninstall
#  First run:       bash <(curl -Ls https://raw.githubusercontent.com/vtajook/3x-ui/main/xui-domainssl.sh)
#  Non-interactive: CF_TOKEN="..." bash xui-domainssl.sh add s3.example.ir
#
#  Auto renew rule (changeable in Settings):
#    every CHECK_EVERY days (default 10) the expiry is checked and the
#    certificate is renewed if fewer than RENEW_BELOW days (default 15) are left.
#    Safety nets: a failed renew is retried every day, and any certificate with
#    fewer than 7 days left is renewed on any day.
# =================================================================
set -u
set -f   # never glob-expand names like *.example.ir
G='\033[0;32m'; Y='\033[1;33m'; R='\033[0;31m'; C='\033[0;36m'; B='\033[1m'; N='\033[0m'
ok(){ echo -e "${G}[OK]${N} $*"; }; warn(){ echo -e "${Y}[!]${N} $*"; }; err(){ echo -e "${R}[X]${N} $*"; }
[ "$(id -u)" -eq 0 ] || { err "Run as root"; exit 1; }

BASE=/etc/xui-domainssl
CONF=$BASE/config
DOMFILE=$BASE/domains
STATE=$BASE/state
HOLD=$BASE/hold-restart
CERT_BASE=/root/cert
ACME=/root/.acme.sh/acme.sh
LOG=/var/log/xui-domainssl.log
SELF=/usr/local/bin/xui-domainssl
RAW_URL=https://raw.githubusercontent.com/vtajook/3x-ui/main/xui-domainssl.sh
CF_API=https://api.cloudflare.com/client/v4
EMERGENCY_DAYS=7
VERSION="2.3 (ec-384)"

ENV_CF_TOKEN="${CF_TOKEN:-}"

log(){ echo "$(date '+%F %T') $*" >> "$LOG"; }
pause(){ [ -t 0 ] && { echo; read -rp "Press Enter to continue..." _; }; return 0; }

# ---------------- config / state ----------------
save_conf(){
  umask 077; mkdir -p "$BASE"
  {
    echo "CF_TOKEN_SAVED='$CF_TOKEN_SAVED'"
    echo "CHECK_EVERY=$CHECK_EVERY"
    echo "RENEW_BELOW=$RENEW_BELOW"
    echo "TG_TOKEN_SAVED='$TG_TOKEN_SAVED'"
    echo "TG_CHAT_SAVED='$TG_CHAT_SAVED'"
  } > "$CONF"
}
load_conf(){
  CF_TOKEN_SAVED=""; CHECK_EVERY=10; RENEW_BELOW=15; TG_TOKEN_SAVED=""; TG_CHAT_SAVED=""
  mkdir -p "$BASE" "$STATE"; chmod 700 "$BASE"
  # shellcheck disable=SC1090
  [ -f "$CONF" ] && . "$CONF"
  # migrate v1 config
  if [ -f /etc/xui-domainssl.conf ]; then
    local DOMAINS="" TG_TOKEN="" TG_CHAT="" d
    # shellcheck disable=SC1091
    . /etc/xui-domainssl.conf
    for d in $DOMAINS; do dom_add "$d"; done
    [ -z "$TG_TOKEN_SAVED" ] && TG_TOKEN_SAVED="$TG_TOKEN" && TG_CHAT_SAVED="$TG_CHAT"
    rm -f /etc/xui-domainssl.conf; save_conf
  fi
}
dom_list(){ [ -f "$DOMFILE" ] && grep -v '^[[:space:]]*$' "$DOMFILE"; return 0; }
dom_has(){ [ -f "$DOMFILE" ] && grep -qxF "$1" "$DOMFILE"; }
dom_add(){ dom_has "$1" || echo "$1" >> "$DOMFILE"; }
dom_del(){ [ -f "$DOMFILE" ] && grep -vxF "$1" "$DOMFILE" > "$DOMFILE.tmp"; mv -f "$DOMFILE.tmp" "$DOMFILE" 2>/dev/null; }
safe_name(){ echo "$1" | sed 's/^\*\./wildcard./'; }
cert_dir(){ echo "$CERT_BASE/$(safe_name "$1")"; }
st_file(){ echo "$STATE/$(safe_name "$1")"; }
st_load(){
  LAST_CHECK=0; FAILED=0; LAST_RENEW=0
  # shellcheck disable=SC1090
  [ -f "$(st_file "$1")" ] && . "$(st_file "$1")"
}
st_save(){ printf 'LAST_CHECK=%s\nFAILED=%s\nLAST_RENEW=%s\n' "$LAST_CHECK" "$FAILED" "$LAST_RENEW" > "$(st_file "$1")"; }

tg(){
  [ -n "$TG_TOKEN_SAVED" ] && [ -n "$TG_CHAT_SAVED" ] || return 0
  curl -s -m 10 -X POST "https://api.telegram.org/bot${TG_TOKEN_SAVED}/sendMessage" \
    --data-urlencode "chat_id=${TG_CHAT_SAVED}" --data-urlencode "text=$1" >/dev/null 2>&1 </dev/null
}
valid_domain(){ [[ "${1:-}" =~ ^(\*\.)?([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]; }

# ---------------- certificate info ----------------
days_left(){
  local f; f="$(cert_dir "$1")/fullchain.pem"
  [ -f "$f" ] || { echo -1; return; }
  local end; end=$(openssl x509 -enddate -noout -in "$f" 2>/dev/null | cut -d= -f2)
  [ -z "$end" ] && { echo -1; return; }
  echo $(( ( $(date -d "$end" +%s) - $(date +%s) ) / 86400 ))
}
expiry_date(){
  local f; f="$(cert_dir "$1")/fullchain.pem"
  [ -f "$f" ] || { echo "-"; return; }
  date -d "$(openssl x509 -enddate -noout -in "$f" | cut -d= -f2)" '+%F'
}
cert_covers(){
  openssl x509 -in "$(cert_dir "$1")/fullchain.pem" -noout -text 2>/dev/null | grep -qF "DNS:$1"
}

# ---------------- setup ----------------
install_deps(){
  local miss=0 c
  for c in curl openssl crontab; do command -v "$c" >/dev/null 2>&1 || miss=1; done
  [ $miss -eq 0 ] && return 0
  echo "Installing curl openssl cron ..."
  if command -v apt-get >/dev/null; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 </dev/null
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl openssl cron >/dev/null 2>&1 </dev/null
  elif command -v dnf >/dev/null; then dnf install -y -q curl openssl cronie >/dev/null 2>&1 </dev/null
  elif command -v yum >/dev/null; then yum install -y -q curl openssl cronie >/dev/null 2>&1 </dev/null
  fi
  command -v curl >/dev/null || { err "curl could not be installed"; return 1; }
}
ensure_acme(){
  if [ ! -x "$ACME" ]; then
    echo "Installing acme.sh ..."
    curl -fsSL https://get.acme.sh </dev/null | sh -s >>"$LOG" 2>&1
    [ -x "$ACME" ] || { err "acme.sh install failed (see $LOG)"; return 1; }
    "$ACME" --set-default-ca --server letsencrypt >>"$LOG" 2>&1 </dev/null
  fi
  # upgrade acme.sh at most once a week
  if [ ! -f "$BASE/acme-upgraded" ] || [ $(( $(date +%s) - $(stat -c %Y "$BASE/acme-upgraded") )) -gt 604800 ]; then
    "$ACME" --upgrade >>"$LOG" 2>&1 </dev/null && touch "$BASE/acme-upgraded"
    "$ACME" --set-default-ca --server letsencrypt >>"$LOG" 2>&1 </dev/null
  fi
  crontab -l 2>/dev/null | grep -q 'acme.sh.* --cron' || "$ACME" --install-cronjob >>"$LOG" 2>&1 </dev/null
  return 0
}
install_self(){
  if [ "$0" != "$SELF" ]; then
    if [ -f "$0" ]; then cp -f "$0" "$SELF"; else curl -fsSL "$RAW_URL" -o "$SELF.new" </dev/null && mv -f "$SELF.new" "$SELF"; fi
  fi
  chmod +x "$SELF" 2>/dev/null
}
install_timer(){
  if command -v systemctl >/dev/null && [ -d /run/systemd/system ]; then
    cat > /etc/systemd/system/xui-domainssl.service <<EOF
[Unit]
Description=Domain certificate auto renew check
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$SELF check
EOF
    cat > /etc/systemd/system/xui-domainssl.timer <<'EOF'
[Unit]
Description=Domain certificate auto renew check (daily run, rules inside)
[Timer]
OnCalendar=*-*-* 00:40:00
RandomizedDelaySec=600
Persistent=true
[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable --now xui-domainssl.timer >/dev/null 2>&1
  else
    echo "40 0 * * * root $SELF check >/dev/null 2>&1" > /etc/cron.d/xui-domainssl
  fi
}
ensure_setup(){
  install_deps || return 1
  ensure_acme || return 1
  install_self
  install_timer
}

# ---------------- Cloudflare ----------------
cf_get(){ curl -s -m 20 -H "Authorization: Bearer $1" "$CF_API/$2" </dev/null; }
cf_verify(){
  local r; r=$(cf_get "$1" "user/tokens/verify")
  printf '%s' "$r" | grep -q '"success": *true' && return 0
  # account-owned tokens: verify by listing zones instead
  r=$(cf_get "$1" "zones?per_page=1")
  printf '%s' "$r" | grep -q '"success": *true'
}
cf_zone_of(){   # print the zone name the token can see for domain $2
  local t="$1" d="${2#\*.}" cand r
  cand="$d"
  while [[ "$cand" == *.* ]]; do
    r=$(cf_get "$t" "zones?name=$cand")
    if printf '%s' "$r" | grep -q '"success": *true' && ! printf '%s' "$r" | grep -q '"result": *\[\]'; then
      echo "$cand"; return 0
    fi
    cand="${cand#*.}"
  done
  return 1
}
ensure_token(){
  local t="${ENV_CF_TOKEN:-$CF_TOKEN_SAVED}"
  [ -z "$t" ] && t=$(sed -n "s/^SAVED_CF_Token='\{0,1\}\([^']*\)'\{0,1\}$/\1/p" /root/.acme.sh/account.conf 2>/dev/null | head -1)
  if [ -z "$t" ] && [ -t 0 ]; then
    read -rsp "Cloudflare token (paste + Enter, it stays hidden): " t; echo
    t=$(echo "$t" | tr -d '[:space:]')
    [ -n "$t" ] && ok "Token received (${#t} characters)"
  fi
  t=$(echo "$t" | tr -d '[:space:]')
  [ -n "$t" ] || { err "No Cloudflare token"; return 1; }
  [[ "$t" =~ ^[A-Za-z0-9_-]{20,}$ ]] || { err "Token format looks wrong"; return 1; }
  cf_verify "$t" || { err "Cloudflare rejected the token"; return 1; }
  if [ "$t" != "$CF_TOKEN_SAVED" ]; then CF_TOKEN_SAVED="$t"; save_conf; ok "Cloudflare token saved"; fi
  export CF_Token="$t"; unset CF_Account_ID CF_Zone_ID CF_Key CF_Email
  return 0
}

# ---------------- issue / renew ----------------
# $1 domain, $2 "" (new) or "--force" (renew)
issue_one(){
  local d="$1" dir rc; dir=$(cert_dir "$d")
  local -a extra=(); [ -n "${2:-}" ] && extra+=("$2")
  "$ACME" --issue --dns dns_cf -d "$d" --server letsencrypt --keylength ec-384 --days 80 "${extra[@]}" >>"$LOG" 2>&1 </dev/null
  rc=$?
  if [ $rc -ne 0 ] && [ $rc -ne 2 ]; then log "issue $d failed rc=$rc"; return 1; fi
  if [ ! -f "$dir/fullchain.pem" ] || ! grep -q '^Le_RealFullChainPath=' "/root/.acme.sh/${d}_ecc/${d}.conf" 2>/dev/null; then
    mkdir -p "$dir"
    "$ACME" --install-cert -d "$d" --ecc \
      --key-file "$dir/privkey.pem" --fullchain-file "$dir/fullchain.pem" \
      --reloadcmd "$SELF reloaded '$d'" >>"$LOG" 2>&1 </dev/null || return 1
  fi
  chmod 600 "$dir/privkey.pem" 2>/dev/null
  cert_covers "$d"
}
restart_xui(){ systemctl restart x-ui 2>/dev/null || rc-service x-ui restart 2>/dev/null || true; }

# called by acme.sh after it installs a (re)newed certificate
do_reloaded(){
  local d="${1:-}"
  [ -n "$d" ] && chmod 600 "$(cert_dir "$d")/privkey.pem" 2>/dev/null
  if [ -f "$HOLD" ]; then log "reloaded $d (restart held)"; return 0; fi
  restart_xui; log "reloaded $d -> x-ui restarted"
}

renew_one(){   # $1 domain, $2 reason
  local d="$1" why="$2" before after
  before=$(days_left "$d")
  log "renew $d ($why), $before days left [v$VERSION]"
  if issue_one "$d" "--force"; then
    after=$(days_left "$d")
    st_load "$d"; FAILED=0; LAST_RENEW=$(date +%s); LAST_CHECK=$(date +%s); st_save "$d"
    log "renew $d OK, $after days left"
    tg "✅ SSL renewed: $d on $(hostname) ($why). Valid until $(expiry_date "$d")"
    return 0
  else
    st_load "$d"; FAILED=1; st_save "$d"
    log "renew $d FAILED"
    tg "❌ SSL renew FAILED: $d on $(hostname) ($why). Days left: $before. Retrying daily. Run: xui-domainssl"
    return 1
  fi
}

sni_hint(){
  if [ "${1#\*.}" != "$1" ]; then echo "   SNI        : any subdomain of ${1#\*.} (e.g. s1.${1#\*.})"
  else echo "   SNI        : $1"; fi
}

# ================= actions =================
act_add(){
  local list="$*" d zone n=0
  if [ -z "$list" ] && [ -t 0 ]; then
    read -rp "Domain (e.g. s2.example.ir): " list
  fi
  list=$(echo "$list" | tr ',' ' ' | xargs)
  [ -n "$list" ] || { err "No domain given"; return 1; }
  for d in $list; do valid_domain "$d" || { err "Invalid domain: $d"; return 1; }; done
  if [ -t 0 ] && [ -z "$ENV_CF_TOKEN" ]; then
    local t
    if [ -n "$CF_TOKEN_SAVED" ]; then read -rsp "Cloudflare token (Enter = use the saved one): " t
    else read -rsp "Cloudflare token (paste + Enter, it stays hidden): " t; fi
    echo
    t=$(echo "$t" | tr -d '[:space:]')
    if [ -n "$t" ]; then ENV_CF_TOKEN="$t"; ok "Token received (${#t} characters)"; else ok "Using the saved token"; fi
  fi
  ensure_setup || return 1
  ensure_token || return 1
  for d in $list; do
    echo
    echo -e "${B}== $d ==${N}"
    zone=$(cf_zone_of "$CF_Token" "$d") || { err "This token cannot see a Cloudflare zone for $d"; continue; }
    ok "Cloudflare zone: $zone"
    echo "Requesting certificate (about 1 minute) ..."; log "issue $d [v$VERSION]"
    touch "$HOLD"
    if issue_one "$d" ""; then
      rm -f "$HOLD"
      dom_add "$d"
      LAST_CHECK=$(date +%s); FAILED=0; LAST_RENEW=$(date +%s); st_save "$d"
      ok "Certificate ready: valid until $(expiry_date "$d") ($(days_left "$d") days)"
      echo "   Public key : $(cert_dir "$d")/fullchain.pem"
      echo "   Private key: $(cert_dir "$d")/privkey.pem"
      sni_hint "$d"
      log "added $d"; n=$((n+1))
    else
      rm -f "$HOLD"
      err "Failed for $d. Last log lines:"; tail -n 12 "$LOG" | sed 's/^/    /'
    fi
  done
  [ $n -gt 0 ] && tg "✅ SSL added on $(hostname): $list"
  return 0
}

act_list(){
  local d left st nxt
  echo -e "${C}======================= CERTIFICATES =======================${N}"
  if [ -z "$(dom_list)" ]; then echo "No domains yet. Use: Add domain"; return; fi
  printf "%-28s %-11s %-6s %-11s %s\n" "DOMAIN" "EXPIRES" "DAYS" "NEXT CHECK" "STATUS"
  while read -r d; do
    left=$(days_left "$d"); st_load "$d"
    nxt=$(date -d "@$(( LAST_CHECK + CHECK_EVERY*86400 ))" '+%F' 2>/dev/null)
    if [ "$left" -lt 0 ]; then st="${R}missing${N}"
    elif [ "$FAILED" = 1 ]; then st="${R}last renew failed${N}"
    elif [ "$left" -lt "$RENEW_BELOW" ]; then st="${Y}due${N}"
    else st="${G}ok${N}"; fi
    printf "%-28s %-11s %-6s %-11s " "$d" "$(expiry_date "$d")" "$left" "$nxt"; echo -e "$st"
  done < <(dom_list)
  echo -e "${C}============================================================${N}"
  echo "Rule: check every $CHECK_EVERY days, renew if < $RENEW_BELOW days left (< $EMERGENCY_DAYS days: any day)"
}

act_paths(){
  local d
  [ -z "$(dom_list)" ] && { echo "No domains yet."; return; }
  while read -r d; do
    echo -e "${B}$d${N}"
    echo "   Public key : $(cert_dir "$d")/fullchain.pem"
    echo "   Private key: $(cert_dir "$d")/privkey.pem"
    sni_hint "$d"
  done < <(dom_list)
}

pick_domain(){   # prints chosen domain, or "all" when $1=allow_all
  local i=0 d c; local -a arr=()
  while read -r d; do arr+=("$d"); done < <(dom_list)
  [ ${#arr[@]} -eq 0 ] && { echo "No domains yet." >&2; return 1; }
  for d in "${arr[@]}"; do i=$((i+1)); echo "  $i) $d  ($(days_left "$d") days left)" >&2; done
  [ "${1:-}" = allow_all ] && echo "  a) ALL" >&2
  read -rp "  Choose: " c
  if [ "${1:-}" = allow_all ] && [ "$c" = a ]; then echo all; return 0; fi
  [[ "$c" =~ ^[0-9]+$ ]] && [ "$c" -ge 1 ] && [ "$c" -le ${#arr[@]} ] || return 1
  echo "${arr[$((c-1))]}"
}

act_renew(){
  local target="${1:-}" d
  if [ -z "$target" ]; then target=$(pick_domain allow_all) || return 1; fi
  ensure_setup >/dev/null 2>&1; ensure_token || return 1
  if [ "$target" = all ]; then
    while read -r d; do
      echo "Renewing $d ..."
      if renew_one "$d" "manual"; then ok "$d: valid until $(expiry_date "$d")"; else err "$d failed (see log)"; fi
    done < <(dom_list)
  else
    dom_has "$target" || { err "$target is not in the list"; return 1; }
    echo "Renewing $target ..."
    if renew_one "$target" "manual"; then ok "$target: valid until $(expiry_date "$target")"
    else err "Failed:"; tail -n 12 "$LOG" | sed 's/^/    /'; fi
  fi
}

act_remove(){
  local d="${1:-}" a
  [ -z "$d" ] && { d=$(pick_domain) || return 1; }
  dom_has "$d" || { err "$d is not in the list"; return 1; }
  if [ -t 0 ]; then
    warn "Inbounds that use $(cert_dir "$d") will stop working."
    read -rp "Remove $d? [y/N]: " a; [[ "$a" =~ ^[Yy]$ ]] || return 0
  fi
  [ -x "$ACME" ] && "$ACME" --remove -d "$d" --ecc >>"$LOG" 2>&1 </dev/null
  rm -rf "/root/.acme.sh/${d}_ecc" "$(cert_dir "$d")" "$(st_file "$d")"
  dom_del "$d"; log "removed $d"; ok "Removed $d"
}

act_token(){
  local t
  echo "Current token: $([ -n "$CF_TOKEN_SAVED" ] && echo "saved (${CF_TOKEN_SAVED:0:6}...)" || echo none)"
  read -rsp "New Cloudflare token (hidden, Enter = keep and test current): " t; echo
  [ -n "$t" ] && ENV_CF_TOKEN="$t"
  ensure_token && ok "Token works"
}

act_settings(){
  local x c
  echo "1) Check every N days              (now $CHECK_EVERY)"
  echo "2) Renew if fewer than N days left (now $RENEW_BELOW)"
  echo "3) Telegram alerts                 ($([ -n "$TG_TOKEN_SAVED" ] && echo on || echo off))"
  echo "4) Send a Telegram test message"
  read -rp "Choose: " x
  case "$x" in
    1) read -rp "Check every (1-30 days): " x
       if [[ "$x" =~ ^[0-9]+$ ]] && [ "$x" -ge 1 ] && [ "$x" -le 30 ]; then CHECK_EVERY=$x; save_conf; ok "Saved"; else err "Invalid"; fi;;
    2) read -rp "Renew below (5-60 days): " x
       if [[ "$x" =~ ^[0-9]+$ ]] && [ "$x" -ge 5 ] && [ "$x" -le 60 ]; then RENEW_BELOW=$x; save_conf; ok "Saved"; else err "Invalid"; fi;;
    3) read -rp "Bot token (Enter = turn off): " x
       if [ -z "$x" ]; then TG_TOKEN_SAVED=""; TG_CHAT_SAVED=""; save_conf; ok "Telegram off"
       elif [[ "$x" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then
         read -rp "Chat id: " c
         if [[ "$c" =~ ^-?[0-9]+$ ]]; then TG_TOKEN_SAVED="$x"; TG_CHAT_SAVED="$c"; save_conf; ok "Telegram on"; else err "Bad chat id"; fi
       else err "Bad bot token"; fi;;
    4) tg "🔔 Test from xui-domainssl on $(hostname)"; ok "Sent (if Telegram is set)";;
  esac
  if [ "$RENEW_BELOW" -lt $(( CHECK_EVERY + 3 )) ]; then
    warn "Renew-below ($RENEW_BELOW) is close to the check interval ($CHECK_EVERY): the 7-day safety net will do most renewals."
  fi
}

act_check(){   # run daily by the timer
  [ -f "$LOG" ] && [ "$(stat -c%s "$LOG")" -gt 1048576 ] && tail -n 400 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
  local d left now reason token_ok=0; now=$(date +%s)
  [ -z "$(dom_list)" ] && return 0
  while read -r d; do
    left=$(days_left "$d"); st_load "$d"; reason=""
    if [ "$left" -lt 0 ] || ! cert_covers "$d"; then reason="missing"
    elif [ "$FAILED" = 1 ]; then reason="retry after failure"
    elif [ "$left" -lt "$EMERGENCY_DAYS" ]; then reason="safety: $left days left"
    elif [ $(( now - LAST_CHECK )) -ge $(( CHECK_EVERY * 86400 - 3600 )) ]; then
      LAST_CHECK=$now; st_save "$d"
      log "check $d: $left days left"
      [ "$left" -lt "$RENEW_BELOW" ] && reason="scheduled: $left days left"
    fi
    [ -z "$reason" ] && continue
    if [ $token_ok -eq 0 ]; then
      ensure_acme >/dev/null 2>&1
      if ! ensure_token </dev/null >/dev/null 2>&1; then
        log "check: token problem"; tg "❌ xui-domainssl on $(hostname): Cloudflare token problem, cannot renew $d"; return 1
      fi
      token_ok=1
    fi
    renew_one "$d" "$reason"
  done < <(dom_list)
}

act_update(){
  if curl -fsSL "$RAW_URL" -o "$SELF.new" </dev/null && bash -n "$SELF.new"; then
    mv -f "$SELF.new" "$SELF"; chmod +x "$SELF"; ok "Updated. Run: xui-domainssl"
  else rm -f "$SELF.new"; err "Update failed"; fi
}

act_uninstall(){
  local a d
  if [ -t 0 ]; then
    read -rp "Remove xui-domainssl (timer, settings)? [y/N]: " a; [[ "$a" =~ ^[Yy]$ ]] || return 0
    read -rp "Also delete all its certificates? Inbounds using them will stop. [y/N]: " a
  else a=n; fi
  if [[ "$a" =~ ^[Yy]$ ]]; then
    while read -r d; do
      [ -x "$ACME" ] && "$ACME" --remove -d "$d" --ecc >/dev/null 2>&1 </dev/null
      rm -rf "/root/.acme.sh/${d}_ecc" "$(cert_dir "$d")"
    done < <(dom_list)
  fi
  systemctl disable --now xui-domainssl.timer >/dev/null 2>&1
  rm -f /etc/systemd/system/xui-domainssl.service /etc/systemd/system/xui-domainssl.timer /etc/cron.d/xui-domainssl
  systemctl daemon-reload 2>/dev/null
  rm -rf "$BASE"; rm -f "$SELF"
  ok "Removed."
}

act_log(){ tail -n 30 "$LOG" 2>/dev/null || echo "No log yet."; }

menu(){
  ensure_setup >/dev/null 2>&1 || ensure_setup
  local c
  while true; do
    echo -e "${C}"
    echo "  ╔════════════════════════════════════════╗"
    echo "  ║   3x-ui Domain SSL  (Cloudflare DNS)   ║"
    echo "  ║   github.com/vtajook/3x-ui             ║"
    echo -e "  ╚════════════════════════════════════════╝${N}"
    echo "  Version $VERSION"
    echo "  Domains: $(dom_list | wc -l)   Rule: every ${CHECK_EVERY}d, renew < ${RENEW_BELOW}d"
    echo
    echo "  1) Add domain + get certificate"
    echo "  2) List certificates / expiry"
    echo "  3) Renew now"
    echo "  4) Show certificate paths (for inbounds)"
    echo "  5) Remove a domain"
    echo "  6) Cloudflare token (change / test)"
    echo "  7) Settings (renew rule, Telegram)"
    echo "  8) Log"
    echo "  9) Update this script"
    echo " 10) Uninstall"
    echo "  0) Exit"
    read -rp "  Choose: " c
    echo
    case "$c" in
      1) act_add; pause;; 2) act_list; pause;; 3) act_renew; pause;; 4) act_paths; pause;;
      5) act_remove; pause;; 6) act_token; pause;; 7) act_settings; pause;; 8) act_log; pause;;
      9) act_update; exit 0;; 10) act_uninstall; exit 0;; 0|"") exit 0;;
    esac
  done
}

load_conf
case "${1:-}" in
  add) shift; act_add "$@";;
  list|status) act_list;;
  renew) act_renew "${2:-}";;
  remove) act_remove "${2:-}";;
  paths) act_paths;;
  check) act_check;;
  reloaded) do_reloaded "${2:-}";;
  update) act_update;;
  uninstall) act_uninstall;;
  install) ensure_setup && act_add "${DOMAIN:-}";;
  *) menu;;
esac
