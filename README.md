# Root HTTPS

在 Ubuntu 22.04 / 24.04 VPS 上自动安装 Nginx、申请 Let's Encrypt 公网 IPv4 HTTPS 证书并设置自动续签。

## 安装

```bash
sudo apt-get update && sudo apt-get install -y git && git clone https://github.com/krililrify/https.git && cd https && sudo bash install.sh
```

默认自动获取公网 IPv4。需要指定 IP 时，在项目目录执行：

```bash
sudo env PUBLIC_IP=你的公网IPv4 bash install.sh
```

安装的最后一步会**自动验收**：检查证书有效期与 IP、Nginx 配置和运行状态、自动续签定时器，然后用 Let's Encrypt staging 执行一次模拟续签（`renew --dry-run --run-deploy-hooks`），验证停止、恢复及重载 Nginx 的 Hook。无需再手动输入验收命令。模拟续签最长等待十分钟，期间 Nginx 会短暂中断；请保持公网 TCP 80 可访问。

模拟续签和 deploy-hook 参数的行为见 [Certbot 官方文档](https://eff-certbot.readthedocs.io/en/stable/using.html#testing)。

只有全部检查通过，脚本最后才会显示：

```text
[INFO] 验收完毕，已部署成功 HTTPS（证书及自动续签验收通过）。
```

任一步失败或超时都会返回非零退出码，不会显示上述成功提示。模拟续签不会替换正式证书；失败时仍会尝试恢复 Nginx。修复报错后可用下面的手动命令重试。

### 手动验收

新版本安装或修复完成后，在服务器任意目录执行：

```bash
sudo bash /opt/root-https/verify.sh
```

也可在项目目录执行 `sudo bash verify.sh`。这会重新检查并模拟续签一次，不重装软件、不改写续签服务配置；成功标志与自动验收相同。验收与修复、定时续签共用互斥锁，避免同时操作 Nginx。

这里的“部署成功”表示证书及自动续签流程验收通过。业务站点尚需按下方步骤配置；该验收不检查业务端口、防火墙或外部 HTTPS 访问是否正常。

安装完成后，自行参考 `examples/site1.conf.example` 配置 `/etc/nginx/conf.d/site1.conf`，再执行：

```bash
sudo nginx -t && sudo systemctl reload nginx
```

## 续签修复

Ubuntu 22.04/24.04、Debian 12 使用 systemd 每天四次检查。保留 standalone 公网 IP 申请及 shortlived 配置。Webroot 需要确认所有 HTTP 虚拟主机的 challenge 路由；本项目不接管用户配置，因此采用按需停止 Nginx 的 Hook。无需续签时不停止；实际续签期间会短暂中断业务。

旧版在本项目目录更新后执行：

```bash
git pull --ff-only
sudo bash repair.sh
# 可选：修复后立即执行同一套验收，会短暂停止 Nginx
sudo bash repair.sh --dry-run
```

修复不重装 Nginx、不申请新证书、不修改证书、账户或反代配置。配置备份在 `/var/backups/root-https-renew.*`，脚本打印 rollback.sh 的完整路径。失败自动恢复服务配置；dry-run 失败保留修复结果并返回非零。

仅在实际需要续签时运行 pre-hook。post-hook 与 systemd ExecStopPost 恢复被本次续签停止的 Nginx；成功启动会加载新证书，未停止时 deploy-hook reload。续签限制为十分钟。未知 80 端口监听者报错且不会被终止。系统掉电、配置损坏、磁盘故障及 Nginx 无法启动仍需运维介入。

当前限制：Certbot 路径按常见位置探测，不支持自定义 config-dir 和任意服务名；其他 cron/Certbot 调度仅提示检查，尚未自动协调。实际 VPS 的 staging 验证以安装末尾或手动验收命令的结果为准。

检查：`systemctl status root-https-renew.timer nginx`；日志：`journalctl -u root-https-renew.service`。
