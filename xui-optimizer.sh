#!/usr/bin/env bash
# =============================================================
#  3x-ui (Sanaei) Server Optimizer
#  BBR + fq, TCP/UDP buffers, conntrack, file limits, swap,
#  x-ui service limits, journald/log cleanup
#  Safe to run multiple times (idempotent). Needs root.
# =============================================================
set -u
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
ok(){ echo -e "${GREEN}[OK]${NC} $*"; }
warn(){ echo -e "${YELLOW}[!]${NC} $*"; }
err(){ echo -e "${RED}[X]${NC} $*"; }

[ "$(id -u)" -eq 0 ] || { err "Run as root (sudo -i)"; exit 1; }

TS=$(date +%Y%m%d-%H%M%S)
BK=/root/xui-optimizer-backup-$TS
mkdir -p "$BK"
cp -a /etc/sysctl.conf "$BK/" 2>/dev/null
cp -a /etc/sysctl.d "$BK/" 2>/dev/null
cp -a /etc/security/limits.conf "$BK/" 2>/dev/null
ok "Backup saved to $BK"

RAM_MB=$(awk '/MemTotal/{printf "%d",$2/1024}' /proc/meminfo)
CPUS=$(nproc 2>/dev/null || echo 1)
echo "RAM: ${RAM_MB}MB | CPU: ${CPUS} | Kernel: $(uname -r)"

# ---------- Buffer sizes based on RAM ----------
if   [ "$RAM_MB" -lt 1024 ]; then RMEM=16777216;  CT=131072
elif [ "$RAM_MB" -lt 4096 ]; then RMEM=33554432;  CT=262144
else                              RMEM=67108864;  CT=1048576
fi

# ---------- BBR ----------
modprobe tcp_bbr 2>/dev/null
echo tcp_bbr > /etc/modules-load.d/bbr.conf 2>/dev/null
if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control; then
  CC=bbr; ok "BBR available"
else
  CC=cubic; warn "BBR not supported by this kernel, using cubic"
fi

# ---------- conntrack module (so its keys don't error) ----------
modprobe nf_conntrack 2>/dev/null

# ---------- Remove old conflicting lines from sysctl.conf ----------
sed -i -E '/^\s*net\.(core|ipv4|ipv6|netfilter)\./d; /^\s*fs\.(file-max|nr_open|inotify)/d; /^\s*vm\.(swappiness|vfs_cache_pressure|overcommit_memory|min_free_kbytes)/d' /etc/sysctl.conf

cat > /etc/sysctl.d/99-xui-optimizer.conf <<EOF
# ===== 3x-ui optimizer ($TS) =====
# --- Congestion control ---
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = $CC

# --- Forwarding (needed for tunnels / WARP / IPv6 outbound) ---
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1

# --- Socket buffers (TCP + UDP for Hysteria/TUIC/KCP/WG) ---
net.core.rmem_max = $RMEM
net.core.wmem_max = $RMEM
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
net.core.optmem_max = 65536
net.ipv4.tcp_rmem = 4096 87380 $RMEM
net.ipv4.tcp_wmem = 4096 65536 $RMEM
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384

# --- Queues / backlog (many users) ---
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 65536
net.ipv4.tcp_max_syn_backlog = 65536
net.core.netdev_budget = 600

# --- TCP behaviour ---
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 131072
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_sack = 1
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_no_metrics_save = 1
net.ipv4.tcp_ecn = 0
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_max_tw_buckets = 2000000
net.ipv4.tcp_max_orphans = 262144
net.ipv4.tcp_orphan_retries = 2
net.ipv4.tcp_retries2 = 8
net.ipv4.tcp_synack_retries = 2
net.ipv4.tcp_syn_retries = 3
net.ipv4.ip_local_port_range = 1024 65535

# --- Keepalive: drop dead clients faster ---
net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5

# --- Conntrack (stops "table full, dropping packet") ---
net.netfilter.nf_conntrack_max = $CT
net.netfilter.nf_conntrack_tcp_timeout_established = 3600
net.netfilter.nf_conntrack_tcp_timeout_time_wait = 30
net.netfilter.nf_conntrack_udp_timeout = 30
net.netfilter.nf_conntrack_udp_timeout_stream = 120

# --- ARP / neighbour table ---
net.ipv4.neigh.default.gc_thresh1 = 1024
net.ipv4.neigh.default.gc_thresh2 = 4096
net.ipv4.neigh.default.gc_thresh3 = 8192

# --- Security basics (do not break VPN) ---
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1

# --- Files ---
fs.file-max = 2097152
fs.nr_open = 2097152
fs.inotify.max_user_instances = 8192
fs.inotify.max_user_watches = 524288

# --- Memory ---
vm.swappiness = 10
vm.vfs_cache_pressure = 50
vm.overcommit_memory = 1
EOF

sysctl --system >/dev/null 2>"$BK/sysctl-errors.log"
if [ -s "$BK/sysctl-errors.log" ]; then
  warn "Some keys not supported on this kernel (harmless): see $BK/sysctl-errors.log"
fi
ok "sysctl applied (cc=$(sysctl -n net.ipv4.tcp_congestion_control), qdisc=$(sysctl -n net.core.default_qdisc))"

# ---------- Conntrack hash size ----------
if [ -w /sys/module/nf_conntrack/parameters/hashsize ]; then
  echo $((CT/4)) > /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null
  echo "options nf_conntrack hashsize=$((CT/4))" > /etc/modprobe.d/nf_conntrack.conf
  ok "conntrack hashsize=$((CT/4))"
fi

# ---------- Apply fq to active interface now ----------
IFACE=$(ip -o -4 route show to default 2>/dev/null | awk '{print $5}' | head -1)
if [ -n "$IFACE" ] && command -v tc >/dev/null; then
  tc qdisc replace dev "$IFACE" root fq 2>/dev/null && ok "fq qdisc on $IFACE"
  # bigger tx queue
  ip link set dev "$IFACE" txqueuelen 10000 2>/dev/null
fi

# ---------- File descriptor limits ----------
sed -i '/# xui-optimizer/,+4d' /etc/security/limits.conf
cat >> /etc/security/limits.conf <<'EOF'
# xui-optimizer
*    soft nofile 1048576
*    hard nofile 1048576
root soft nofile 1048576
root hard nofile 1048576
EOF
mkdir -p /etc/systemd/system.conf.d
cat > /etc/systemd/system.conf.d/99-xui-limits.conf <<'EOF'
[Manager]
DefaultLimitNOFILE=1048576
DefaultLimitNPROC=infinity
EOF
grep -q pam_limits.so /etc/pam.d/common-session 2>/dev/null || \
  echo "session required pam_limits.so" >> /etc/pam.d/common-session 2>/dev/null
ok "nofile limit = 1048576"

# ---------- x-ui service override ----------
if systemctl list-unit-files 2>/dev/null | grep -q '^x-ui.service'; then
  mkdir -p /etc/systemd/system/x-ui.service.d
  cat > /etc/systemd/system/x-ui.service.d/override.conf <<'EOF'
[Service]
LimitNOFILE=1048576
LimitNPROC=infinity
TasksMax=infinity
Restart=always
RestartSec=3
Nice=-5
EOF
  ok "x-ui service limits + auto-restart set"
else
  warn "x-ui.service not found (limits will apply when installed)"
fi

# ---------- Swap (only if none and RAM < 4GB) ----------
if [ "$(swapon --show --noheadings 2>/dev/null | wc -l)" -eq 0 ] && [ "$RAM_MB" -lt 4096 ]; then
  SWMB=$([ "$RAM_MB" -lt 2048 ] && echo 2048 || echo 1024); SW="${SWMB}M"
  if fallocate -l ${SWMB}M /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=$SWMB status=none; then
    chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile && \
    { grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab; } && ok "Swap $SW created"
  fi
else
  ok "Swap: skipped (already exists or enough RAM)"
fi

# ---------- journald size limit ----------
mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/99-xui.conf <<'EOF'
[Journal]
SystemMaxUse=100M
MaxRetentionSec=3day
EOF
systemctl restart systemd-journald 2>/dev/null
journalctl --vacuum-size=100M >/dev/null 2>&1
ok "journald limited to 100M"

# ---------- Daily xray log cleanup ----------
cat > /etc/cron.daily/xui-log-clean <<'EOF'
#!/bin/sh
for f in /usr/local/x-ui/access.log /usr/local/x-ui/error.log /usr/local/x-ui/bin/access.log /usr/local/x-ui/bin/error.log /var/log/xray/*.log; do
  [ -f "$f" ] && [ "$(stat -c%s "$f")" -gt 52428800 ] && : > "$f"
done
EOF
chmod +x /etc/cron.daily/xui-log-clean
ok "Daily cleanup of xray logs > 50MB"

# ---------- Time sync (important for Reality/TLS) ----------
timedatectl set-ntp true 2>/dev/null && ok "NTP time sync enabled"

# ---------- irqbalance on multi-core ----------
if [ "$CPUS" -gt 1 ] && command -v irqbalance >/dev/null; then
  systemctl enable --now irqbalance >/dev/null 2>&1 && ok "irqbalance on"
fi

# ---------- Reload & restart x-ui ----------
systemctl daemon-reexec 2>/dev/null
systemctl daemon-reload
if systemctl is-enabled x-ui >/dev/null 2>&1; then
  systemctl restart x-ui && ok "x-ui restarted"
fi

echo
echo "================ RESULT ================"
echo "Congestion : $(sysctl -n net.ipv4.tcp_congestion_control)"
echo "Qdisc      : $(sysctl -n net.core.default_qdisc)"
echo "Conntrack  : $(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null)"
echo "File max   : $(sysctl -n fs.file-max)"
XPID=$(pgrep -f 'xray-linux' | head -1)
[ -n "$XPID" ] && echo "Xray nofile: $(awk '/open files/{print $4}' /proc/$XPID/limits)"
echo "Backup     : $BK"
echo "========================================"
echo -e "${YELLOW}A reboot is recommended: reboot${NC}"
