#!/usr/bin/env bash
# Hardening for a VPN admin-panel VPS (RocketMM / Light VPN panel installed with install-backend.sh).
# Safe to re-run. It does NOT touch the panel's data, keys or containers.
#
#   curl -fsSL https://raw.githubusercontent.com/neymaruu123-gif/rocketmm-releases/main/harden-vps.sh -o harden-vps.sh && sudo bash harden-vps.sh
#
# What it does:
#   1. 2 GB swap (+ swappiness 20) so a small VPS slows down instead of freezing
#   2. earlyoom: if memory still runs out, stops the biggest process (never postgres / sshd / docker)
#   3. fail2ban: bans IPs that guess SSH passwords (1 day after 4 failures)
#   4. SSH limits; password login OFF only if root already has an SSH key (so you cannot lock yourself out)
#   5. automatic security updates
#   6. daily database backup at 03:30, last 14 kept   (rocketmm backup)
#   7. `vps-check` command: memory, bans, failed logins, changed system programs, new services, miners
# Things a script cannot do (do them in the Alibaba console): Firewall port 22 = your IP only, account MFA.
#
# Panel VPS only: on a server where VPN users log in with SSH passwords, use KEEP_PASSWORDS=1.
set -euo pipefail

say()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '    \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '    \033[33m!\033[0m %s\n' "$*"; }
[ "$(id -u)" = 0 ] || { echo "Run as root (sudo bash harden-vps.sh)."; exit 1; }
export DEBIAN_FRONTEND=noninteractive

# ---------------------------------------------------------------- 1. swap
say "Swap"
if [ -z "$(swapon --show --noheadings 2>/dev/null)" ]; then
  [ -e /swapfile ] || { fallocate -l 2G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none; chmod 600 /swapfile; mkswap /swapfile >/dev/null; }
  swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  ok "2 GB swap added"
else
  ok "swap already on: $(swapon --show --noheadings | awk '{print $1" "$3}' | tr '\n' ' ')"
fi
echo 'vm.swappiness=20' > /etc/sysctl.d/90-vps-swappiness.conf
sysctl -q -w vm.swappiness=20

# ---------------------------------------------------------------- 2/3/5. packages
say "Installing fail2ban, earlyoom, automatic security updates"
apt-get update -qq
apt-get install -y -qq fail2ban python3-systemd earlyoom unattended-upgrades >/dev/null

cat > /etc/default/earlyoom <<'EOF'
# managed by harden-vps.sh: act at 5% free RAM + 10% free swap; never kill the database, SSH or Docker
EARLYOOM_ARGS="-r 3600 -m 5 -s 10 --avoid (^|/)(postgres|sshd|systemd|dockerd|containerd|containerd-shim-runc-v2|caddy)$"
EOF
systemctl enable --now earlyoom >/dev/null 2>&1; systemctl restart earlyoom
systemctl is-active -q earlyoom && ok "earlyoom running" || warn "earlyoom did not start"

cat > /etc/fail2ban/jail.d/sshd-vps.local <<'EOF'
# managed by harden-vps.sh
[sshd]
enabled  = true
backend  = systemd
maxretry = 4
findtime = 10m
bantime  = 1d
EOF
systemctl enable --now fail2ban >/dev/null 2>&1; systemctl restart fail2ban
sleep 2
fail2ban-client status sshd >/dev/null 2>&1 && ok "fail2ban guarding SSH" || warn "fail2ban did not start (see: journalctl -u fail2ban)"

cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
ok "security updates install automatically"

# ---------------------------------------------------------------- 4. SSH
say "SSH"
mkdir -p /etc/ssh/sshd_config.d
grep -qE '^\s*Include\s+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config || sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
cat > /etc/ssh/sshd_config.d/10-vps-limits.conf <<'EOF'
# managed by harden-vps.sh
MaxStartups 10:30:60
LoginGraceTime 20
MaxAuthTries 3
X11Forwarding no
EOF
keys_only=0
rm -f /etc/ssh/sshd_config.d/00-vps-keys-only.conf   # decided again on every run (no key = passwords stay on)
if [ "${KEEP_PASSWORDS:-0}" != 1 ] && grep -qE '^(ssh-(ed25519|rsa)|ecdsa-sha2-)' /root/.ssh/authorized_keys 2>/dev/null; then
  # 00- so it wins over cloud images' 50-cloud-init.conf (sshd keeps the first value it reads)
  printf '# managed by harden-vps.sh\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nPermitRootLogin prohibit-password\n' \
    > /etc/ssh/sshd_config.d/00-vps-keys-only.conf
  keys_only=1
fi
if sshd -t 2>/tmp/sshd-test.err; then
  systemctl reload ssh 2>/dev/null || systemctl reload sshd
  ok "SSH limits on"
  if [ $keys_only = 1 ]; then ok "password login OFF (only your SSH key can log in)"
  else warn "password login still ON: root has no SSH key yet (or KEEP_PASSWORDS=1). Add your key, then re-run this script."; fi
else
  rm -f /etc/ssh/sshd_config.d/00-vps-keys-only.conf /etc/ssh/sshd_config.d/10-vps-limits.conf
  warn "SSH settings not applied (sshd -t failed: $(head -1 /tmp/sshd-test.err)); SSH left as it was"
fi

# ---------------------------------------------------------------- 6. daily backup
say "Daily database backup"
if [ -x /usr/local/bin/rocketmm ] && [ -d /opt/rocketmm ]; then
  cat > /etc/cron.d/vps-backup <<'EOF'
# managed by harden-vps.sh: panel database backup every night, last 14 kept in /opt/rocketmm
30 3 * * * root /usr/local/bin/rocketmm backup >/var/log/vps-backup.log 2>&1; find /opt/rocketmm -maxdepth 1 -name 'backup-*.sql.gz' -mtime +14 -delete
EOF
  ok "every night 03:30 -> /opt/rocketmm/backup-*.sql.gz (copy them to your computer each week)"
else
  warn "no panel (/opt/rocketmm) found: backup not scheduled"
fi

# ---------------------------------------------------------------- 7. vps-check
cat > /usr/local/bin/vps-check <<'EOF'
#!/usr/bin/env bash
# Quick health + intrusion check (read-only). Uses /proc and dpkg, not ps, in case ps was replaced.
echo "== memory =="; free -m; swapon --show
echo "== load =="; cat /proc/loadavg
echo "== top memory (from /proc) =="
for d in /proc/[0-9]*; do r=$(awk '/VmRSS/{print $2}' "$d/status" 2>/dev/null); [ -n "$r" ] && echo "$((r/1024))MB $(basename "$d") $(tr '\0' ' ' < "$d/cmdline" 2>/dev/null | cut -c1-70)"; done | sort -rn | head -8
echo "== SSH: failed logins (24h) / banned IPs =="
journalctl -u ssh -u sshd --since -24h --no-pager 2>/dev/null | grep -cE 'Failed password|Invalid user'
fail2ban-client status sshd 2>/dev/null | grep -E 'Currently banned|Total banned'
echo "== changed system programs (should be empty) =="
dpkg -V procps coreutils util-linux openssh-server 2>/dev/null | grep -v ' c /etc/' || true
echo "== services created in the last 7 days =="
find /etc/systemd/system -maxdepth 1 -name '*.service' -mtime -7 2>/dev/null
echo "== miner signs (should be empty) =="
grep -lsE 'xmrig|stratum\+tcp|--donate-level' /etc/systemd/system/*.service /etc/cron*/* /var/spool/cron/crontabs/* 2>/dev/null | head
find /opt /root /tmp /var/tmp /dev/shm -maxdepth 3 \( -iname '*xmrig*' -o -name kaudit -o -iname '*miner*' \) 2>/dev/null | head
echo "-- programs in temp folders (should be empty) --"
find /tmp /var/tmp /dev/shm -maxdepth 2 -type f -perm -u+x 2>/dev/null | head
echo "== panel =="; (cd /opt/rocketmm 2>/dev/null && docker compose ps 2>/dev/null) || true
EOF
chmod 755 /usr/local/bin/vps-check
ok "vps-check command installed"

say "Done"
free -m | sed -n '1,3p'
cat <<EOF

Still to do in the Alibaba console (a script cannot):
  - Firewall: port 22 -> Source = your IP/32 only. Keep 80 and 443 open.
  - Account: turn on MFA (Authenticator app). Also 2-step on your e-mail and GitHub.
Run  vps-check  any time to see memory, SSH attacks and signs of malware.
EOF
