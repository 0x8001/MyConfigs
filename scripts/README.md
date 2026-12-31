# X-Proxy 交互安装

`scripts/x-proxy-install.sh` 是独立的 Bash 单文件入口，内嵌 Python 标准库。只管理 `/opt/x-proxy/` 和 `xproxy-*.service`，不导入、停止或覆盖已有 Xray、Nginx、V2Ray 或 HY2 实例。不修改防火墙、SSH、系统网络参数或已有订阅。下方的 `install-hy2.sh` 仍然是另一套独立安装方式。

## 首次运行

目标环境：Debian 11+ / Ubuntu 22.04+，Linux amd64 或 arm64，systemd 247+、Python 3.9+、OpenSSL、curl、CA 证书和 `ss`。以 `systemctl show --property=Version --value` 返回的运行中版本为准，247–251 自动使用兼容凭据目录，低于 247 停止安装。安装前检查所用 TCP/UDP 端口以及 DNS，当前公网监听为 IPv4。把脚本保存为 `/root/x-proxy-install.sh`，只允许管理员修改。

```bash
# 在 Debian/Ubuntu 上按需准备依赖，只有 HTTP-01 需要 certbot
apt-get update && apt-get install -y bash python3 openssl ca-certificates curl iproute2
# apt-get install -y certbot
bash /root/x-proxy-install.sh --preview  # 可选：离线预览（不下载、不写文件）
bash /root/x-proxy-install.sh            # root 交互安装/管理
```

- 直接输入 `1`–`12` 安装单协议，`21`–`25` 为组合。`26` 自选，例如 `1 3 5 11`。`1` 和 `2` 互斥。`23` = VLESS Vision + VMess WS + HY2；`24` = REALITY Vision + HY2，可填公网 IPv4 和独立的 REALITY 目标域名。目标要求支持 TLS 1.3 / HTTP/2，不得解析回本机。无需把入口节点写进安装脚本。
- `1/2` 使用 Xray 终止 TLS，回落到仅本机可访问的独立 Nginx，WS 按路径转到各自的回环端口。没有 `1/2` 时由 Nginx 为 WS 终止 TLS。网站默认只返回 `OK`。Trojan TCP、REALITY、gRPC、XHTTP、SS2022 各用独立端口；HY2 可用同号 UDP。仅放行菜单标注的公网入口，不开放回环端口。确认前会检查端口占用。
- VMess 可选 Xray 或原生 V2Ray。新核心默认读官方 GitHub Releases 最新稳定版，也可选择指定稳定版或预发布版。使用 `XTLS/Xray-core`、`v2fly/v2ray-core`、`HyNetworks/hysteria` 对应架构资产的 GitHub SHA-256；缺摘要或不匹配就停止。校验用于检测文件不一致，并非独立第三方签名。已有核心不会因新增用户而升级。
- Nginx 在需要时复制 `/usr/sbin/nginx`，否则通过系统 APT 下载 `nginx` 包并提取二进制（若为元包则尝试 `nginx-light`），不启动系统 `nginx.service`。如果包不含二进制或动态库不全，需先准备支持 TLS 的 Nginx。菜单 `36` 对 Nginx 是重新复制或提取，并不负责更新系统包。每种核心最多运行一个实例，Nginx 一个 worker，无常驻管理面板。

## 证书与续期

使用已受系统信任的完整 PEM 证书链和未加密私钥（含 acme.sh 已部署文件），或选择 Certbot standalone HTTP-01。后者须预装 Certbot，域名指向本机，签发及续期时公网 TCP 80 可达且空闲。脚本不修改已有证书管理器或自动创建定时任务。签发、续期和外部证书状态不随核心回滚。

证书由原管理器续签，**续签后需同步副本**。可选菜单 `38`，或在证书管理器的成功部署钩子中调用：

```bash
bash /root/x-proxy-install.sh --refresh-cert
```

仅证书变化时才触发切换。只有 HY2 需要证书时可以使用自签模式，导入后必须保留指纹；有效期 365 天，重新签发后要重新导出。不要把仅跳过校验的配置当作固定指纹。

## 维护与验证

- 再次执行进入管理菜单。`31` 输入最终保留的协议集合，`32` 管理用户，`33` 按用户导出到 `/opt/x-proxy/export/<用户名>/`。`my-nodes.yaml` 不含 HY2，`my-nodes-hy.yaml` 仅 HY2，`my-nodes-all.yaml` 包含全部，均为 YAML 兼容的 JSON。`links.txt` 为分享 URI。更改用户或回滚后须重新导出，旧导出不会自动更新或删除。不同客户端支持有差异，尤其是 XHTTP、REALITY 和自签 HY2。导出、日志、版本备份及私钥都不应上传到公开仓库。
- `34/35` 启停与日志，`36` 升级，`37` 回滚，`38` 同步证书，`39` 查看 CPU 累计时间、内存及任务数，`99` 停止并移除本脚本服务。卸载保留一版备份和导出，可在初始菜单选 `37` 恢复。连续变更只保留上一版；回滚会恢复该版的证书与用户，包括当时尚未撤销的凭据。
- 变更时在独立目录校验 Xray、V2Ray、Nginx 配置。HY2 无 dry-run，启动后同其他服务一起检查服务状态和实际监听 PID。切换失败尝试恢复上版，不保证断电恢复。仅重启有变化的运行中服务。服务使用 systemd 动态账户和独立凭据副本。建议先在干净测试机验证运行状态、真实客户端收发、负载下 CPU/内存和回滚，再用于生产。
- 本地开发：`bash -n scripts/x-proxy-install.sh` 和 `python3 -B -m unittest discover -s tests`。离线测试不会连接服务器、下载软件包或操作真实 systemd。

---

# Hysteria 2 交互式安装与管理

适用于带 systemd 的 Linux（新装支持 amd64、arm64，推荐 Debian 12+ / Ubuntu 22.04+）。使用独立的 `hysteria-server@myconfigs.service`，不替换默认实例，不改 SSH、内核、防火墙和 Nginx。已有官方 HY2 和实例模板时直接复用；新装使用锁定的官方安装器和 v2.14.1 二进制，分别验证 SHA-256。不会自动升级共享内核。

## 运行

使用 root 在交互式终端执行。需要 Bash、Python 3.9+、OpenSSL 1.1.1+、curl、CA 证书和 `ss`。Debian/Ubuntu 如缺少依赖：

```bash
apt-get update && apt-get install -y bash python3 openssl ca-certificates curl iproute2
```

下载后可先检查脚本。再次执行同一文件即可管理已有实例。

```bash
curl -fSL --proto '=https' --proto-redir '=https' https://raw.githubusercontent.com/0x8001/MyConfigs/main/scripts/install-hy2.sh -o /root/install-hy2.sh && bash /root/install-hy2.sh
```

1. 输入节点名、公网 IP 或域名、UDP 端口。默认 `8888`；被占用时可另选 `18888`。不会停止已有节点。请自行在云安全组和主机防火墙放行所选 UDP 端口。
2. 选择证书。自签模式会生成有效期 365 天的独立证书，并在导出中给出指纹。可信域名证书模式使用本机已有完整证书链和未加密私钥，服务账户须有读取权限，续签由原证书管理器负责。不要将私钥设置为全局可读。
3. 输入用户名和密码。密码留空会随机生成。确认后才安装；服务启动时检查本实例的进程是否持有指定的 UDP 监听端口。
4. 确认是否在当前终端显示 Mihomo 节点和 HY2 URI。已有 `proxies:` 时只复制列表项；使用 `userpass`，客户端密码是完整的 `用户名:密码`。自签模式下必须保留证书指纹；若客户端导入时丢弃 `pinSHA256`，不要仅开启跳过验证，改用受信任证书。不要将输出、节点订阅、私钥或备份提交至公开仓库。

## 管理与故障排查

```bash
bash /root/install-hy2.sh
systemctl status hysteria-server@myconfigs.service --no-pager
journalctl -u hysteria-server@myconfigs.service -n 40 --no-pager
```

- 管理菜单支持导出、新增用户、重设密码、删除用户、修改端口、查看状态和启停。更改用户或端口会重启本实例并启用自启；已有连接会短暂中断。仅停止不取消开机自启。
- 配置在 `/etc/hysteria/myconfigs.yaml`，格式为一行元数据注释 + 兼容 YAML 的 JSON。使用菜单维护，不要删除首行。上一次配置保存在 `/etc/hysteria/myconfigs.yaml.bak`，仅 root 可读。重启或监听检查失败会尝试恢复旧配置及运行状态；不会卸载共享内核。
- 自签证书和私钥位于 `/etc/hysteria/myconfigs.{crt,key}`。与官方默认服务共用系统账户，不是独立的安全隔离环境。新装时官方安装器也会创建默认示例配置和服务模板，不启动默认实例。
- 需要停用测试实例时：`systemctl disable --now hysteria-server@myconfigs.service`。不要用官方全局卸载命令清理单个实例。
- 开发检查（无需 root）：`bash -n scripts/install-hy2.sh` 和 `python3 -B tests/test_hy2.py`。测试不修改系统服务。
