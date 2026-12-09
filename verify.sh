#!/usr/bin/env bash
# Check the installed certificate/renewal setup without rewriting it.
set -Eeuo pipefail
fail() { printf '\n[ERROR] 验收失败：%s\n' "$*" >&2; exit 1; }
[[ $EUID == 0 ]] || fail '请使用 sudo bash verify.sh'
[[ $# == 0 ]] || fail 'Usage: verify.sh'
exec 9>/run/root-https-repair.lock
flock -n 9 || fail '安装、修复、续签或另一次验收正在运行，请稍后重试'
systemctl is-active --quiet root-https-renew.service && fail '续签正在运行，请稍后重试'
hook=/opt/root-https/renew-hook
[[ -x $hook ]] || fail '未找到续签 Hook，请先运行 install.sh 或 repair.sh'
certbot=''
for candidate in /opt/root-https/certbot-venv/bin/certbot /snap/bin/certbot /usr/bin/certbot /usr/local/bin/certbot; do
  if [[ -x $candidate ]]; then certbot=$candidate; break; fi
done
[[ -n $certbot ]] || fail '未找到 Certbot'
nginx -t
systemctl is-active --quiet nginx || fail 'Nginx 未运行'
check_timer() {
  systemctl is-enabled --quiet root-https-renew.timer || fail '自动续签定时器未启用'
  systemctl is-active --quiet root-https-renew.timer || fail '自动续签定时器未运行'
}
check_timer
shopt -s nullglob
records=(/etc/letsencrypt/renewal/*.conf)
((${#records[@]})) || fail '未找到续签配置'
for record in "${records[@]}"; do
  cert=$(sed -n 's/^cert *= *//p' "$record" | head -1)
  [[ -r $cert ]] || fail "证书不存在或无法读取：$record"
  openssl x509 -in "$cert" -checkend 0 -noout || fail "证书已过期或无效：$cert"
done
if [[ -f /opt/root-https/managed-ip ]]; then
  ip=$(cat /opt/root-https/managed-ip)
  cert="/etc/letsencrypt/live/$ip/fullchain.pem"
  [[ -r /etc/letsencrypt/renewal/$ip.conf ]] || fail '受管理 IP 的续签配置缺失'
  openssl x509 -in "$cert" -noout -ext subjectAltName | grep -Fq "IP Address:$ip" \
    || fail '证书 SAN 与受管理公网 IP 不匹配'
fi

# Certbot can fail or time out after stopping Nginx. Always attempt recovery,
# and never hide a failed recovery behind a successful dry-run exit code.
ROOT_HTTPS_HOOK_FAILURE_FILE=$(mktemp /run/root-https-verify.XXXXXXXX)
export ROOT_HTTPS_HOOK_FAILURE_FILE
cleanup() {
  rc=$?
  trap - EXIT
  if ! "$hook" restore; then
    printf '\n[ERROR] Nginx 恢复失败，请检查 nginx -t 和 systemctl status nginx\n' >&2
    rc=1
  fi
  if ((rc != 0)); then
    printf '\n[ERROR] 验收失败，尚未确认部署成功；修复上述错误后重新运行验收命令。\n' >&2
  fi
  rm -f "$ROOT_HTTPS_HOOK_FAILURE_FILE"
  exit "$rc"
}
trap cleanup EXIT
printf '\n[INFO] 开始模拟续签（staging），期间 Nginx 会短暂停止，请等待……\n'
timeout 600 "$certbot" renew --dry-run \
  --pre-hook "$hook pre" --post-hook "$hook restore" \
  --deploy-hook "$hook deploy" --run-deploy-hooks
"$hook" restore
[[ ! -s $ROOT_HTTPS_HOOK_FAILURE_FILE ]] || fail "续签 Hook 执行失败：$(cat "$ROOT_HTTPS_HOOK_FAILURE_FILE")"
nginx -t
systemctl is-active --quiet nginx || fail '模拟续签后 Nginx 未恢复运行'
check_timer
rm -f "$ROOT_HTTPS_HOOK_FAILURE_FILE"
trap - EXIT
printf '\n[INFO] 验收完毕，已部署成功 HTTPS（证书及自动续签验收通过）。\n'
