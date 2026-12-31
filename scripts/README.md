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
