#!/usr/bin/env bash
# =================================================================
#  3x-ui TURBO Optimizer v2  —  github.com/vtajook/3x-ui
#  install | status | uninstall   (no argument = menu)
# =================================================================
set -u
G='\033[0;32m'; Y='\033[1;33m'; R='\033[0;31m'; C='\033[0;36m'; N='\033[0m'
ok(){ echo -e "${G}[OK]${N} $*"; }; warn(){ echo -e "${Y}[!]${N} $*"; }
[ "$(id -u)" -eq 0 ] || { echo -e "${R}Run as root${N}"; exit 1; }

VIRT=$(systemd-detect-virt 2>/dev/null || echo none)
case "$VIRT" in openvz|lxc|lxc-libvirt|docker|podman|systemd-nspawn) CT_VIRT=1;; *) CT_VIRT=0;; esac

do_install(){
TS=$(date +%Y%m%d-%H%M%S); BK=/root/xui-turbo-backup-$TS; mkdir -p "$BK" /etc/xui-turbo
echo "$BK" > /etc/xui-turbo/backup_dir; : > /etc/xui-turbo/disabled_services
cp -a /etc/sysctl.d "$BK/sysctl.d" 2>/dev/null
cp -a /etc/sysctl.conf /etc/fstab /etc/security/limits.conf "$BK/" 2>/dev/null
RAM_MB=$(awk '/MemTotal/{printf "%d",$2/1024}' /proc/meminfo)
CPUS=$(nproc 2>/dev/null || echo 1)
IFACE=$(ip -o -4 route show to default 2>/dev/null | awk '{print $5}' | head -1)
DB=/etc/x-ui/x-ui.db
echo "RAM ${RAM_MB}MB | CPU ${CPUS} | NIC ${IFACE:-?} | $(uname -r)"
echo "--- BEFORE ---"; free -m | awk 'NR==2{print "RAM used: "$3"MB"}'
XP=$(pgrep -f xray-linux | head -1); [ -n "$XP" ] && ps -o rss=,pcpu= -p "$XP" | awk '{printf "Xray: %dMB RAM, %s%% CPU\n",$1/1024,$2}'

# ================= 1) XRAY CONFIG (biggest RAM/disk win) =================
if [ -f "$DB" ] && command -v python3 >/dev/null; then
  cp -a "$DB" "$BK/x-ui.db"
  systemctl stop x-ui 2>/dev/null
  python3 - "$DB" <<'PY'
import sqlite3, json, sys
c = sqlite3.connect(sys.argv[1])
# does any client use IP limit? (needs access log)
uses_ip = False
try:
    for (s,) in c.execute("select settings from inbounds"):
        try:
            for cl in json.loads(s or "{}").get("clients", []):
                if int(cl.get("limitIp", 0) or 0) > 0: uses_ip = True
        except Exception: pass
except Exception: pass
r = c.execute("select value from settings where key='xrayTemplateConfig'").fetchone()
if r:
    j = json.loads(r[0])
    log = j.setdefault("log", {})
    log["loglevel"] = "warning"; log["dnsLog"] = False
    if not uses_ip: log["access"] = "none"
    lv = j.setdefault("policy", {}).setdefault("levels", {}).setdefault("0", {})
    lv.update({"handshake": 4, "connIdle": 120, "uplinkOnly": 1,
               "downlinkOnly": 1, "bufferSize": 64})
    lv.setdefault("statsUserUplink", True); lv.setdefault("statsUserDownlink", True)
    c.execute("update settings set value=? where key='xrayTemplateConfig'",
              (json.dumps(j, indent=2),))
    print("XRAY_OK access_log=" + ("kept(IP-limit in use)" if uses_ip else "off"))
else:
    print("XRAY_NOTPL")
c.commit()
c.isolation_level = None
c.execute("vacuum"); c.execute("pragma journal_mode=WAL"); c.close()
print("DB_OK")
PY
  ok "x-ui DB: WAL + vacuum done (backup: $BK/x-ui.db)"
else
  warn "x-ui DB or python3 not found -> Xray config step skipped"
fi

# ================= 2) Go runtime tuning for x-ui + xray =================
MEMLIM=$(( RAM_MB * 45 / 100 ))MiB
mkdir -p /etc/systemd/system/x-ui.service.d
cat > /etc/systemd/system/x-ui.service.d/override.conf <<EOF
[Service]
Environment=GOMEMLIMIT=$MEMLIM
Environment=GOGC=150
Environment=XRAY_LOCATION_ASSET=/usr/local/x-ui/bin
LimitNOFILE=1048576
LimitNPROC=infinity
TasksMax=infinity
Restart=always
RestartSec=3
EOF
if [ "$CT_VIRT" -eq 0 ]; then
  printf 'Nice=-10\nIOSchedulingClass=best-effort\nIOSchedulingPriority=0\n' >> /etc/systemd/system/x-ui.service.d/override.conf
fi
ok "Go GC: GOMEMLIMIT=$MEMLIM GOGC=150 (less CPU, capped RAM)"

# ================= 3) zram (compressed RAM) =================
ZRAM=0
if [ "$CT_VIRT" -eq 0 ] && modprobe zram 2>/dev/null && command -v zramctl >/dev/null; then
  ALG=zstd; grep -qw zstd /sys/block/zram0/comp_algorithm 2>/dev/null || ALG=lz4
  cat > /usr/local/bin/xui-zram.sh <<EOF
#!/bin/sh
modprobe zram
swapoff /dev/zram0 2>/dev/null; zramctl --reset /dev/zram0 2>/dev/null
zramctl /dev/zram0 --algorithm $ALG --size $(( RAM_MB / 2 ))M
mkswap /dev/zram0 >/dev/null && swapon -p 100 /dev/zram0
EOF
  chmod +x /usr/local/bin/xui-zram.sh
  cat > /etc/systemd/system/xui-zram.service <<'EOF'
[Unit]
Description=zram swap (xui-turbo)
After=local-fs.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/xui-zram.sh
ExecStop=/sbin/swapoff /dev/zram0
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload; systemctl enable --now xui-zram >/dev/null 2>&1 && ZRAM=1 && ok "zram $(( RAM_MB/2 ))MB ($ALG)"
else
  warn "zram not available on this kernel"
  if [ "$(swapon --show --noheadings | wc -l)" -eq 0 ] && [ "$RAM_MB" -lt 4096 ]; then
    fallocate -l 1024M /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=1024 status=none
    chmod 600 /swapfile; mkswap /swapfile >/dev/null; swapon -p 10 /swapfile
    grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw,pri=10 0 0' >> /etc/fstab
    ok "1GB swapfile created"
  fi
fi
SWAPPY=$([ $ZRAM -eq 1 ] && echo 100 || echo 10)

# ================= 4) Kernel / network sysctl =================
modprobe tcp_bbr 2>/dev/null; echo tcp_bbr > /etc/modules-load.d/bbr.conf
modprobe nf_conntrack 2>/dev/null
CC=cubic; grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control && CC=bbr
if [ "$RAM_MB" -lt 1024 ]; then BUF=16777216; CT=131072
elif [ "$RAM_MB" -lt 4096 ]; then BUF=33554432; CT=262144
else BUF=67108864; CT=1048576; fi
sed -i -E '/^\s*(net|fs|vm)\./d' /etc/sysctl.conf
rm -f /etc/sysctl.d/99-xui-optimizer.conf
cat > /etc/sysctl.d/99-xui-turbo.conf <<EOF
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = $CC
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
net.core.rmem_max = $BUF
net.core.wmem_max = $BUF
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
net.ipv4.tcp_rmem = 4096 87380 $BUF
net.ipv4.tcp_wmem = 4096 65536 $BUF
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 65536
net.core.netdev_budget = 600
net.core.netdev_budget_usecs = 8000
net.core.busy_poll = 0
net.core.rps_sock_flow_entries = 32768
net.ipv4.tcp_max_syn_backlog = 65536
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 16384
net.ipv4.tcp_no_metrics_save = 1
net.ipv4.tcp_autocorking = 0
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 10
net.ipv4.tcp_max_tw_buckets = 500000
net.ipv4.tcp_max_orphans = 65536
net.ipv4.tcp_orphan_retries = 1
net.ipv4.tcp_retries2 = 6
net.ipv4.tcp_synack_retries = 2
net.ipv4.tcp_syn_retries = 3
net.ipv4.tcp_keepalive_time = 120
net.ipv4.tcp_keepalive_intvl = 15
net.ipv4.tcp_keepalive_probes = 4
net.ipv4.ip_local_port_range = 1024 65535
net.netfilter.nf_conntrack_max = $CT
net.netfilter.nf_conntrack_tcp_timeout_established = 1800
net.netfilter.nf_conntrack_tcp_timeout_time_wait = 15
net.netfilter.nf_conntrack_tcp_timeout_close_wait = 15
net.netfilter.nf_conntrack_tcp_timeout_fin_wait = 15
net.netfilter.nf_conntrack_udp_timeout = 20
net.netfilter.nf_conntrack_udp_timeout_stream = 60
net.ipv4.neigh.default.gc_thresh1 = 1024
net.ipv4.neigh.default.gc_thresh2 = 4096
net.ipv4.neigh.default.gc_thresh3 = 8192
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.icmp_echo_ignore_broadcasts = 1
fs.file-max = 2097152
fs.nr_open = 2097152
fs.inotify.max_user_watches = 524288
vm.swappiness = $SWAPPY
vm.vfs_cache_pressure = 50
vm.dirty_ratio = 10
vm.dirty_background_ratio = 3
vm.dirty_expire_centisecs = 3000
vm.dirty_writeback_centisecs = 1500
vm.page-cluster = 0
vm.min_free_kbytes = $(( RAM_MB * 1024 / 100 > 65536 ? 65536 : RAM_MB * 1024 / 100 ))
vm.overcommit_memory = 1
kernel.sched_autogroup_enabled = 0
EOF
sysctl --system >/dev/null 2>"$BK/sysctl-err.log"
ok "sysctl: $CC + fq, buffers, conntrack, dirty-page tuning"

# ================= 5) Boot-time NIC/CPU tuner (RPS/RFS, offload, governor) =================
cat > /usr/local/bin/xui-net-tune.sh <<'EOF'
#!/bin/sh
IF=$(ip -o -4 route show to default | awk '{print $5}' | head -1)
[ -z "$IF" ] && exit 0
CPUS=$(nproc)
tc qdisc replace dev "$IF" root fq 2>/dev/null
ip link set dev "$IF" txqueuelen 10000 2>/dev/null
if command -v ethtool >/dev/null; then
  ethtool -K "$IF" gro on gso on tso on 2>/dev/null
  ethtool -K "$IF" rx-gro-list on 2>/dev/null
  MAXRX=$(ethtool -g "$IF" 2>/dev/null | awk '/Pre-set/{f=1} f&&/^RX:/{print $2; exit}')
  MAXTX=$(ethtool -g "$IF" 2>/dev/null | awk '/Pre-set/{f=1} f&&/^TX:/{print $2; exit}')
  [ -n "$MAXRX" ] && ethtool -G "$IF" rx "$MAXRX" 2>/dev/null
  [ -n "$MAXTX" ] && ethtool -G "$IF" tx "$MAXTX" 2>/dev/null
  ethtool -L "$IF" combined "$CPUS" 2>/dev/null
fi
if [ "$CPUS" -gt 1 ]; then
  MASK=$(printf '%x' $(( (1 << CPUS) - 1 )))
  Q=$(ls -d /sys/class/net/$IF/queues/rx-* 2>/dev/null | wc -l)
  for q in /sys/class/net/$IF/queues/rx-*; do
    echo "$MASK" > "$q/rps_cpus" 2>/dev/null
    echo $(( 32768 / (Q>0?Q:1) )) > "$q/rps_flow_cnt" 2>/dev/null
  done
  for q in /sys/class/net/$IF/queues/tx-*; do echo "$MASK" > "$q/xps_cpus" 2>/dev/null; done
fi
for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
  [ -w "$g" ] && echo performance > "$g"
done
echo madvise > /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null
echo defer+madvise > /sys/kernel/mm/transparent_hugepage/defrag 2>/dev/null
for d in /sys/block/[sv]d* /sys/block/nvme*; do
  [ -w "$d/queue/scheduler" ] && { echo none > "$d/queue/scheduler" 2>/dev/null || echo mq-deadline > "$d/queue/scheduler" 2>/dev/null; }
done
exit 0
EOF
chmod +x /usr/local/bin/xui-net-tune.sh
cat > /etc/systemd/system/xui-net-tune.service <<'EOF'
[Unit]
Description=xui-turbo NIC/CPU tuning
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/xui-net-tune.sh
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload; [ "$CT_VIRT" -eq 0 ] && systemctl enable --now xui-net-tune >/dev/null 2>&1
ok "RPS/RFS on $CPUS cores, NIC offload/rings, CPU governor, I/O scheduler"

# ================= 6) Kill background hogs =================
for s in snapd.service snapd.socket snapd.seeded.service unattended-upgrades.service \
         apt-daily.timer apt-daily-upgrade.timer motd-news.timer man-db.timer \
         apport.service ModemManager.service multipathd.service multipathd.socket \
         fwupd.service fwupd-refresh.timer packagekit.service udisks2.service \
         bluetooth.service cups.service avahi-daemon.service avahi-daemon.socket \
         e2scrub_reap.service lxd-agent.service; do
  if systemctl is-enabled "$s" >/dev/null 2>&1 || systemctl is-active "$s" >/dev/null 2>&1; then
    systemctl disable --now "$s" >/dev/null 2>&1 && echo "$s" >> /etc/xui-turbo/disabled_services
  fi
done
systemctl mask snapd.service >/dev/null 2>&1
ok "Useless background services disabled (snapd, auto-upgrade, apport, ...)"

# ================= 7) Disk: noatime + RAM journald + log cleanup =================
if awk '$2=="/" && $4!~/noatime/' /etc/fstab | grep -q .; then
  awk 'BEGIN{OFS="\t"} $2=="/" && $1!~/^#/ && $4!~/noatime/ {$4=$4",noatime"} {print}' /etc/fstab > /tmp/fstab.new \
   && [ -s /tmp/fstab.new ] && cp /tmp/fstab.new /etc/fstab
fi
mount -o remount,noatime / 2>/dev/null && ok "noatime on /"
mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/99-xui-turbo.conf <<'EOF'
[Journal]
Storage=volatile
RuntimeMaxUse=32M
ForwardToSyslog=no
EOF
rm -f /etc/systemd/journald.conf.d/99-xui.conf
systemctl restart systemd-journald; journalctl --vacuum-size=20M >/dev/null 2>&1
cat > /etc/cron.hourly/xui-log-clean <<'EOF'
#!/bin/sh
for f in /usr/local/x-ui/*.log /usr/local/x-ui/bin/*.log /var/log/xray/*.log /var/log/syslog /var/log/kern.log; do
  [ -f "$f" ] && [ "$(stat -c%s "$f")" -gt 31457280 ] && : > "$f"
done
EOF
chmod +x /etc/cron.hourly/xui-log-clean
apt-get clean >/dev/null 2>&1
ok "journald in RAM (32MB), hourly log trim, apt cache cleaned"

# ================= 8) Limits + time =================
sed -i '/# xui-/,+4d' /etc/security/limits.conf
printf '# xui-turbo\n* soft nofile 1048576\n* hard nofile 1048576\nroot soft nofile 1048576\nroot hard nofile 1048576\n' >> /etc/security/limits.conf
mkdir -p /etc/systemd/system.conf.d
printf '[Manager]\nDefaultLimitNOFILE=1048576\n' > /etc/systemd/system.conf.d/99-xui-limits.conf
timedatectl set-ntp true 2>/dev/null

# ================= Restart =================
systemctl daemon-reexec; systemctl daemon-reload
systemctl restart x-ui 2>/dev/null && ok "x-ui restarted"
sleep 5
echo; echo "--- AFTER ---"; free -m | awk 'NR==2{print "RAM used: "$3"MB"}'
XP=$(pgrep -f xray-linux | head -1); [ -n "$XP" ] && ps -o rss=,pcpu= -p "$XP" | awk '{printf "Xray: %dMB RAM\n",$1/1024}'
echo "CC: $(sysctl -n net.ipv4.tcp_congestion_control) | qdisc: $(sysctl -n net.core.default_qdisc)"
echo "Backup: $BK"
echo -e "${Y}Reboot recommended: reboot${N}"
echo "Undo everything: bash <(curl -Ls https://raw.githubusercontent.com/vtajook/3x-ui/main/xui-turbo.sh) uninstall"
echo "1.0" > /etc/xui-turbo/installed
}

do_status(){
  RAM_MB=$(awk '/MemTotal/{printf "%d",$2/1024}' /proc/meminfo)
  echo -e "${C}========== SERVER STATUS ==========${N}"
  echo "Virt       : $VIRT   Kernel: $(uname -r)"
  echo "Optimizer  : $([ -f /etc/xui-turbo/installed ] && echo installed || echo 'not installed')"
  free -m | awk 'NR==2{printf "RAM        : %d / %d MB (%d%%)\n",$3,$2,$3*100/$2}'
  swapon --show --noheadings 2>/dev/null | awk '{print "Swap       : "$1" "$3" used "$4}'
  echo "Load       : $(cut -d' ' -f1-3 /proc/loadavg)  (cores: $(nproc))"
  df -h / | awk 'NR==2{print "Disk /     : "$3" / "$2" ("$5")"}'
  XP=$(pgrep -f xray-linux | head -1)
  if [ -n "$XP" ]; then
    ps -o rss=,pcpu=,etime= -p "$XP" | awk '{printf "Xray       : %d MB RAM, %s%% CPU, up %s\n",$1/1024,$2,$3}'
    echo "Xray FDs   : $(ls /proc/$XP/fd 2>/dev/null | wc -l) / $(awk '/open files/{print $4}' /proc/$XP/limits)"
  else echo "Xray       : not running"; fi
  UP=$(pgrep -f '/usr/local/x-ui/x-ui' | head -1)
  [ -n "$UP" ] && ps -o rss= -p "$UP" | awk '{printf "x-ui panel : %d MB RAM\n",$1/1024}'
  echo "TCP conns  : $(ss -Htn state established 2>/dev/null | wc -l) established"
  if [ -r /proc/sys/net/netfilter/nf_conntrack_count ]; then
    echo "Conntrack  : $(cat /proc/sys/net/netfilter/nf_conntrack_count) / $(cat /proc/sys/net/netfilter/nf_conntrack_max)"
  fi
  echo "CC / qdisc : $(sysctl -n net.ipv4.tcp_congestion_control) / $(sysctl -n net.core.default_qdisc)"
  RT=$(nstat -az TcpRetransSegs TcpOutSegs 2>/dev/null | awk '/TcpRetransSegs/{r=$2}/TcpOutSegs/{o=$2}END{if(o>0)printf "%.2f",r*100/o}')
  [ -n "$RT" ] && echo "Retransmit : ${RT}%  (under 1% is good)"
  echo -e "${C}===================================${N}"
}

do_uninstall(){
  BK=$(cat /etc/xui-turbo/backup_dir 2>/dev/null)
  systemctl disable --now xui-zram xui-net-tune >/dev/null 2>&1
  rm -f /etc/systemd/system/xui-zram.service /etc/systemd/system/xui-net-tune.service \
        /usr/local/bin/xui-zram.sh /usr/local/bin/xui-net-tune.sh \
        /etc/sysctl.d/99-xui-turbo.conf /etc/sysctl.d/99-xui-optimizer.conf \
        /etc/systemd/system/x-ui.service.d/override.conf \
        /etc/systemd/journald.conf.d/99-xui-turbo.conf /etc/systemd/journald.conf.d/99-xui.conf \
        /etc/systemd/system.conf.d/99-xui-limits.conf \
        /etc/cron.hourly/xui-log-clean /etc/cron.daily/xui-log-clean \
        /etc/modprobe.d/nf_conntrack.conf
  sed -i '/# xui-/,+4d' /etc/security/limits.conf
  if [ -n "$BK" ] && [ -d "$BK" ]; then
    [ -f "$BK/sysctl.conf" ] && cp -a "$BK/sysctl.conf" /etc/sysctl.conf
    [ -f "$BK/fstab" ] && cp -a "$BK/fstab" /etc/fstab
  fi
  systemctl unmask snapd.service >/dev/null 2>&1
  if [ -f /etc/xui-turbo/disabled_services ]; then
    while read -r s; do [ -n "$s" ] && systemctl enable --now "$s" >/dev/null 2>&1; done < /etc/xui-turbo/disabled_services
  fi
  systemctl daemon-reexec; systemctl daemon-reload
  systemctl restart systemd-journald
  sysctl --system >/dev/null 2>&1
  ok "All system changes removed, disabled services re-enabled"
  if [ -n "$BK" ] && [ -f "$BK/x-ui.db" ]; then
    warn "x-ui database was NOT restored (it may have new users/traffic since)."
    echo "    To restore the old one: systemctl stop x-ui && cp $BK/x-ui.db /etc/x-ui/x-ui.db && systemctl start x-ui"
  fi
  rm -rf /etc/xui-turbo
  systemctl restart x-ui 2>/dev/null
  warn "Reboot recommended: reboot"
}

menu(){
  clear 2>/dev/null
  echo -e "${C}"
  echo "  ╔══════════════════════════════════════╗"
  echo "  ║     3x-ui TURBO Optimizer  v2        ║"
  echo "  ║     github.com/vtajook/3x-ui         ║"
  echo -e "  ╚══════════════════════════════════════╝${N}"
  [ "$CT_VIRT" -eq 1 ] && warn "Container ($VIRT): kernel/NIC/zram steps will be skipped"
  echo "  1) Install / re-apply optimizer"
  echo "  2) Server status"
  echo "  3) Uninstall (undo everything)"
  echo "  0) Exit"
  read -rp "  Choose: " c
  case "$c" in 1) do_install;; 2) do_status;; 3) do_uninstall;; *) exit 0;; esac
}

case "${1:-}" in
  install) do_install;; status) do_status;; uninstall|remove) do_uninstall;; *) menu;;
esac
