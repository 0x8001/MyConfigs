# MyConfigs 交接

- `scripts/install-hy2.sh` 是单文件 Bash 入口，Python 代码经文件描述符 3 执行，保留终端输入。保持 LF，禁止提交包含密码的运行配置、证书私钥和导出内容。
- 官方安装器升级时可能重启已运行实例。新装才调用固定 SHA 的官方脚本和 `--local`，已有核心只复用。修改版本时同步核对发布资产摘要、实例模板及服务账户权限。不要修改默认 `hysteria-server.service`。
- 验收：运行 `bash -n scripts/install-hy2.sh`、`python3 -B tests/test_hy2.py`。离线测试模拟 systemd；本机回环曾用 Mihomo 和 HY2 v2.14.1 验证自签指纹、userpass、TCP/UDP 和错误指纹拒绝，不代表 Linux 安装或公网通过。部署后需核对 UDP 放行及真实客户端连接。
