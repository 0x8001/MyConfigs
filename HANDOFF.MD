# MyConfigs 交接

- `scripts/install-hy2.sh` 是单文件 Bash 入口，Python 代码经文件描述符 3 执行，保留终端输入。保持 LF，禁止提交包含密码的运行配置、证书私钥和导出内容。
- 官方安装器升级时可能重启已运行实例。新装才调用固定 SHA 的官方脚本和 `--local`，已有核心只复用。修改版本时同步核对发布资产摘要、实例模板及服务账户权限。不要修改默认 `hysteria-server.service`。
- 验收：运行 `bash -n scripts/install-hy2.sh`、`python3 -B tests/test_hy2.py`。离线测试模拟 systemd；本机回环曾用 Mihomo 和 HY2 v2.14.1 验证自签指纹、userpass、TCP/UDP 和错误指纹拒绝，不代表 Linux 安装或公网通过。部署后需核对 UDP 放行及真实客户端连接。

## X-Proxy 安装器

- `scripts/x-proxy-install.sh` 与原 HY2 脚本独立；改 Bash 内嵌 Python 时保持 LF、fd 3 和终端 stdin。状态为 root 专有，systemd 247+ 通过 LoadCredential 提供配置/证书。更新前后要验证对应 PID 的监听，不能只看 `is-active`。`--refresh-cert` 只同步，不负责定期签发。
- 官方发布资产用 GitHub API 的 SHA-256，HY2 标签有 `app/` 前缀，Xray `x25519` 新版公钥标签为 `Password (PublicKey)`。SS2022 多用户不能在每个 client 里重复写 method。新版 Mihomo 的 REALITY 节点需保留 `support-x25519mlkem768: true`，本地测试缺少时握手失败，加上后通过；不要关闭验证来解决。
- 本机 Windows 以 Xray 26.12.31、V2Ray 5.53.0、Mihomo 1.19.35、HY2 2.14.1 与 Nginx 1.30.9 做 127.0.0.1 回环。Xray 默认拒绝回环目的地址，测试改用内置 HTTP 固定响应，未放宽生产配置；原生 V2Ray 和 HY2 测本地 HTTP 回显。覆盖全部 12 种入口，不等于公网出站、Linux systemd、证书续签或性能验收。Windows 沙箱限制 Git Bash 管道和 tempfile 时需授权重跑。运行 `bash -n scripts/x-proxy-install.sh` 和 `python3 -B -m unittest discover -s tests`。
- UK 首次运行在旧版 252 门槛处停止，具体版本未知。以 PID 1 的 Version 为准，247–251 用 /run/credentials/%n，252+ 保留 %d，不能只删版本检查。旧发行版 nginx 可能是元包且不支持 -e，按实际二进制帮助探测参数。版本分支及元包有模拟测试，尚未在 UK 或 Linux 虚拟机实装。
