#!/usr/bin/env bash
set -Eeuo pipefail
[[ $EUID == 0 ]] || { echo 'Run as root' >&2; exit 1; }
fail() { echo "ERROR: $*" >&2; exit 1; }
[[ ${1:-} == '' || ${1:-} == --dry-run ]] || fail 'Usage: repair.sh [--dry-run]'
VERIFY_SOURCE="$(dirname -- "${BASH_SOURCE[0]}")/verify.sh"
[[ -r $VERIFY_SOURCE ]] || fail 'verify.sh is missing; update the complete project before retrying'
exec 9>/run/root-https-repair.lock
flock -n 9 || fail 'Another repair is running'
systemctl is-active --quiet root-https-renew.service && fail 'Renewal is running; retry later'
nginx -t
systemctl is-active --quiet nginx || fail 'Nginx must be running before repair'
# Only accept known executable locations; never evaluate an existing ExecStart.
certbot=''
for candidate in /opt/root-https/certbot-venv/bin/certbot /snap/bin/certbot /usr/bin/certbot /usr/local/bin/certbot; do
  if [[ -x $candidate ]]; then certbot=$candidate; break; fi
done
[[ -n $certbot ]] || fail 'Certbot not found'
"$certbot" --version
shopt -s nullglob
records=(/etc/letsencrypt/renewal/*.conf)
((${#records[@]})) || fail 'No renewal records found'
for record in "${records[@]}"; do
  cert=$(sed -n 's/^cert *= *//p' "$record" | head -1)
  [[ -r $cert ]] || fail "Missing certificate: $record"
  openssl x509 -in "$cert" -noout -dates
  openssl x509 -in "$cert" -checkend 0 -noout || echo "WARNING: expired certificate: $cert" >&2
done
# Refuse unknown owners (including listeners without process information).
listeners=$(ss -H -lntp '( sport = :80 )')
if [[ -n $listeners ]] && { [[ $listeners != *'"nginx"'* ]] || [[ -n $(printf '%s\n' "$listeners" | grep -v '"nginx"' || true) ]]; }; then
  fail "TCP 80 has unknown owners: $listeners"
fi
backup=$(mktemp -d /var/backups/root-https-renew.XXXXXXXX)
chmod 700 "$backup"
paths=(etc/systemd/system/root-https-renew.service etc/systemd/system/root-https-renew.timer opt/root-https/renew-hook opt/root-https/verify.sh)
for path in "${paths[@]}"; do
  if [[ -e /$path ]]; then mkdir -p "$backup/$(dirname "$path")"; cp -a "/$path" "$backup/$path"; fi
done
systemctl is-enabled root-https-renew.timer > "$backup/timer-enabled" 2>/dev/null || true
systemctl is-active root-https-renew.timer > "$backup/timer-active" 2>/dev/null || true
cat > "$backup/rollback.sh" <<'ROLLBACK'
#!/usr/bin/env bash
set -eu
cd -- "$(dirname -- "$0")"
systemctl stop root-https-renew.timer
for path in etc/systemd/system/root-https-renew.service etc/systemd/system/root-https-renew.timer opt/root-https/renew-hook opt/root-https/verify.sh; do
  if [[ -e $path ]]; then cp -a "$path" "/$path"; else rm -f "/$path"; fi
done
systemctl daemon-reload
if grep -qx enabled timer-enabled; then systemctl enable root-https-renew.timer; else systemctl disable root-https-renew.timer; fi
if grep -qx active timer-active; then systemctl start root-https-renew.timer; fi
ROLLBACK
chmod 700 "$backup/rollback.sh"
trap 'rc=$?; echo "Repair failed; rolling back via $backup/rollback.sh" >&2; bash "$backup/rollback.sh" || true; exit "$rc"' ERR
mkdir -p /opt/root-https
install -m 755 "$VERIFY_SOURCE" /opt/root-https/verify.sh
cat > /opt/root-https/renew-hook <<'HOOK'
#!/usr/bin/env bash
set -Eeuo pipefail
marker=/run/root-https-nginx-stopped
# Certbot may log a failed hook without failing renew itself. Let acceptance
# record hook failures independently of Certbot's exit code.
trap 'rc=$?; if ((rc != 0)) && [[ -n ${ROOT_HTTPS_HOOK_FAILURE_FILE:-} ]]; then printf "%s failed (%s)\n" "${1:-unknown}" "$rc" >> "$ROOT_HTTPS_HOOK_FAILURE_FILE"; fi' EXIT
case "${1:-}" in
run)
  exec 9>/run/root-https-repair.lock
  # A manual acceptance check or repair may own the lock. Retry next timer tick.
  flock -n 9 || exit 0
  trap '"$0" restore' EXIT
  "$0" restore
  "$2" renew --quiet --pre-hook "$0 pre" --post-hook "$0 restore" --deploy-hook "$0 deploy"
  ;;
restore-if-idle)
  exec 9>/run/root-https-repair.lock
  flock -n 9 || exit 0
  "$0" restore
  ;;
pre)
  nginx -t
  listeners=$(ss -H -lntp '( sport = :80 )')
  if [[ -n $listeners ]] && [[ -n $(printf '%s\n' "$listeners" | grep -v '"nginx"' || true) ]]; then
    echo "ERROR: TCP 80 occupied by unknown process: $listeners" >&2; exit 1
  fi
  if systemctl is-active --quiet nginx; then
    touch "$marker"
    systemctl stop nginx
  fi
  ;;
restore)
  if [[ -e $marker ]]; then
    nginx -t
    systemctl start nginx
    systemctl is-active --quiet nginx
    rm -f "$marker"
  fi
  ;;
deploy)
  if systemctl is-active --quiet nginx; then nginx -t; systemctl reload nginx; fi
  ;;
*) exit 2;;
esac
HOOK
chmod 755 /opt/root-https/renew-hook
cat > /etc/systemd/system/root-https-renew.service <<EOF
[Unit]
Description=Root HTTPS certificate renewal
Wants=network-online.target
After=network-online.target nginx.service
[Service]
Type=oneshot
ExecStart=/opt/root-https/renew-hook run $certbot
ExecStopPost=/opt/root-https/renew-hook restore-if-idle
TimeoutStartSec=600
TimeoutStopSec=60
EOF
cat > /etc/systemd/system/root-https-renew.timer <<'TIMER'
[Unit]
Description=Root HTTPS renewal checks four times daily
[Timer]
OnCalendar=*-*-* 00,06,12,18:00:00
RandomizedDelaySec=1800
Persistent=true
Unit=root-https-renew.service
[Install]
WantedBy=timers.target
TIMER
systemctl daemon-reload
systemctl enable --now root-https-renew.timer
systemctl list-timers --all root-https-renew.timer
systemctl is-active --quiet nginx
trap - ERR
echo "Repair installed. Rollback: sudo bash $backup/rollback.sh"
echo 'Inspect other schedulers: systemctl list-timers --all; grep -R certbot /etc/cron*'
if [[ ${1:-} == --dry-run ]]; then
  flock -u 9
  exec 9>&-
  bash /opt/root-https/verify.sh
fi
