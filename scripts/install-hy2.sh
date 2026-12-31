#!/usr/bin/env bash
# Single-file interactive installer. Python reads code from fd 3, not the terminal.
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
if [[ ! -t 0 ]]; then
  exec </dev/tty || { echo '请在交互式终端运行' >&2; exit 1; }
fi
command -v python3 >/dev/null || { echo '需要 Python 3.9+，Debian/Ubuntu: apt install python3' >&2; exit 1; }
exec python3 -I -X utf8 /dev/fd/3 3<<'PY'
import getpass
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import platform
import re
import secrets
import shutil
import ssl
import subprocess
import sys
import tempfile
import time
from urllib.parse import quote, urlencode

UNIT = 'hysteria-server@myconfigs.service'
BIN = Path('/usr/local/bin/hysteria')
TEMPLATE = Path('/etc/systemd/system/hysteria-server@.service')
BASE = Path('/etc/hysteria')
CONFIG = BASE / 'myconfigs.yaml'
CERT = BASE / 'myconfigs.crt'
KEY = BASE / 'myconfigs.key'
BACKUP = BASE / 'myconfigs.yaml.bak'
MARK = '# MyConfigs-HY2/1 '
VERSION = 'v2.14.1'
INSTALLER = 'https://raw.githubusercontent.com/apernet/hysteria/8dcf134363dfbb333ad7c312a745d463aa8f5218/scripts/install_server.sh'
INSTALLER_SHA = '7eff77a205445d5a2f846b57433369e465bb767e5c228d2f3785012a6a5f3fc5'
SHA = {
    'amd64': '365d2ad2c8c3c5318930ed85f9ed2c204154af4159da327d44253f66fc200115',
    'arm64': '01dc94b66fbe0b59e8ccfcc9884bf86436f705aa85d5ad91b41e4392edc2ac18',
}


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def ask(label, default='', valid=bool):
    while True:
        s = input(label + (f' [{default}]' if default else '') + '：').strip() or default
        if valid(s):
            return s
        print('输入不符合要求，请重试。')


def confirm(text):
    return input(text + ' [y/N]：').strip().lower() in ('y', 'yes')


def address(s):
    try:
        ipaddress.ip_address(s)
        return '%' not in s
    except ValueError:
        return (len(s) <= 253 and '.' in s and not re.fullmatch(r'[0-9.]+', s)
                and all(re.fullmatch(r'[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?', x)
                        for x in s.split('.')))


def password():
    require(sys.stdin.isatty(), '请输入密码时使用终端')
    while True:
        p = getpass.getpass('密码（直接回车随机生成；自定义 16–128 位可见 ASCII，不含冒号）：')
        if not p:
            return secrets.token_urlsafe(24)
        if re.fullmatch(r'[!-9;-~]{16,128}', p) and p == getpass.getpass('再次输入密码：'):
            return p
        print('密码不合要求或两次不一致。')


def run(*argv, **kwargs):
    return subprocess.run(argv, check=True, **kwargs)


def output(*argv):
    return subprocess.check_output(argv, text=True).strip()


def state(action):
    return subprocess.run(['systemctl', action, '--quiet', UNIT]).returncode == 0


def udp_busy(port):
    return bool(output('ss', '-Huan', 'sport', '=', ':' + str(port)))


def choose_port(current=None):
    while True:
        n = int(ask('监听 UDP 端口', str(current or 8888),
                    lambda s: bool(re.fullmatch('[0-9]{1,5}', s)) and 1 <= int(s) <= 65535))
        if (current == n and state('is-active')) or not udp_busy(n):
            return n
        print(f'UDP {n} 已占用，不会停止原服务，请换一个端口。')


def download(url, path, sha):
    run('curl', '-q', '--proto', '=https', '--proto-redir', '=https', '-fsSL', '--retry', '2',
        '--connect-timeout', '12', '--max-time', '180', '-o', path, url)
    require(hashlib.sha256(path.read_bytes()).hexdigest() == sha, '下载文件 SHA-256 不匹配，已停止。')


def ensure_core():
    if BIN.exists() or TEMPLATE.exists():
        require(BIN.is_file() and TEMPLATE.is_file(), '已有非完整官方安装，请手动检查，未覆盖。')
        require(re.search(r'\bv?2\.\d+\.', output(BIN, 'version')), '需要 Hysteria 2 官方版本。')
        print('复用已有内核和实例模板，不升级、不重启其他实例。')
        return
    require(not (BASE / 'config.yaml').exists() and not shutil.which('hysteria')
            and not output('systemctl', 'list-units', 'hysteria-server*.service', '--state=running', '--no-legend', '--plain')
            and not Path('/etc/systemd/system/hysteria-server.service').exists(),
            '检测到已有非标准安装，请先确认，不自动接管。')
    arch = {'x86_64': 'amd64', 'aarch64': 'arm64'}.get(platform.machine())
    require(arch, '首次安装只支持 Linux amd64 / arm64。')
    url = f'https://github.com/HyNetworks/hysteria/releases/download/app/{VERSION}/hysteria-linux-{arch}'
    with tempfile.TemporaryDirectory() as tmp:
        installer, binary = Path(tmp) / 'official.sh', Path(tmp) / 'hysteria'
        print(f'下载并校验官方安装器及 {VERSION} ({arch}) …')
        download(INSTALLER, installer, INSTALLER_SHA)
        download(url, binary, SHA[arch])
        # The official installer creates system directories; do not inherit umask 077.
        run('bash', installer, '--local', binary, umask=0o022,
            env={'PATH': os.environ['PATH'], 'HOME': '/root', 'LANG': 'C', 'TERM': 'xterm'})
        run('systemctl', 'daemon-reload')


def service_gid():
    import grp
    show = lambda k: output('systemctl', 'show', UNIT, '-p', k, '--value')
    require(show('LoadState') == 'loaded' and str(CONFIG) in show('ExecStart'),
            f'官方实例模板不可用或不是使用 {CONFIG}，已停止。')
    group = show('Group') or show('User') or 'root'
    return int(group) if group.isdigit() else grp.getgrnam(group).gr_gid


def write_private(path, data, gid):
    with tempfile.NamedTemporaryFile(dir=BASE, delete=False) as f:
        tmp = Path(f.name)
        try:
            f.write(data)
            f.flush()
            os.fchown(f.fileno(), 0, gid)
            os.fchmod(f.fileno(), 0o640 if gid else 0o600)
            os.fsync(f.fileno())
            os.replace(tmp, path)
        finally:
            tmp.unlink(missing_ok=True)


def self_signed(host, gid):
    try:
        ipaddress.ip_address(host)
        kind = 'IP'
    except ValueError:
        kind = 'DNS'
    with tempfile.TemporaryDirectory() as tmp:
        cert, key = Path(tmp) / 'cert.pem', Path(tmp) / 'key.pem'
        run('openssl', 'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1',
            '-nodes', '-sha256', '-days', '365', '-subj', '/CN=HY2', '-addext',
            f'subjectAltName={kind}:{host}', '-keyout', key, '-out', cert)
        write_private(KEY, key.read_bytes(), gid)
        write_private(CERT, cert.read_bytes(), gid)


def render(meta, cfg):
    # JSON objects are YAML-compatible; the comment holds only client metadata.
    return (MARK + json.dumps(meta) + '\n' + json.dumps(cfg, indent=2) + '\n').encode()


def load():
    header, body = CONFIG.read_text(encoding='utf8').split('\n', 1)
    require(header.startswith(MARK), '同名配置不是本脚本创建的，不会接管。')
    return json.loads(header[len(MARK):]), json.loads(body)


def apply(meta, cfg, gid):
    old = CONFIG.read_bytes() if CONFIG.exists() else None
    active, enabled = state('is-active'), state('is-enabled')
    if old is not None:
        write_private(BACKUP, old, 0)
    port = cfg['listen'][1:]
    try:
        write_private(CONFIG, render(meta, cfg), gid)
        run('systemctl', 'restart', UNIT)
        for _ in range(12):
            time.sleep(0.5)
            pid = output('systemctl', 'show', UNIT, '-p', 'MainPID', '--value')
            sockets = output('ss', '-Hulnp', 'sport', '=', ':' + port)
            if pid.isdigit() and int(pid) > 0 and f'pid={pid},' in sockets and state('is-active'):
                break
        else:
            raise RuntimeError('服务未在指定 UDP 端口监听。')
        if not enabled:
            run('systemctl', 'enable', UNIT)
    except BaseException:
        print(f'启动未确认，正在回退本实例。日志：journalctl -u {UNIT} -n 40 --no-pager')
        subprocess.run(['systemctl', 'stop', UNIT])
        if not enabled:
            subprocess.run(['systemctl', 'disable', UNIT])
        if old is None:
            CONFIG.unlink(missing_ok=True)
        else:
            write_private(CONFIG, old, gid)
            if active:
                run('systemctl', 'restart', UNIT)
        raise
    print(f'已确认 {UNIT} 正在监听 UDP {port}。请自行检查防火墙和云安全组。')


def client(meta, cfg, user):
    host = meta['host']
    port = int(cfg['listen'][1:])
    auth = user + ':' + cfg['auth']['userpass'][user]
    name = meta['name']
    node = {'name': name, 'type': 'hysteria2', 'server': host, 'port': port,
            'password': auth, 'sni': host, 'skip-cert-verify': meta['pinned']}
    query = {'sni': host}
    if meta['pinned']:
        der = ssl.PEM_cert_to_DER_cert(CERT.read_text(encoding='ascii'))
        pin = hashlib.sha256(der).hexdigest()
        node['fingerprint'] = pin
        query.update(insecure='1', pinSHA256=pin)
    target = f'[{host}]' if ':' in host else host
    uri = f'hysteria2://{quote(auth, safe=":")}@{target}:{port}/?{urlencode(query)}#{quote(name, safe="")}'
    return node, uri


def export(meta, cfg, user):
    if not confirm('在此终端显示含密码的 Clash 配置和 HY2 分享链接？'):
        return
    node, uri = client(meta, cfg, user)
    print('\n# 以下内容仅供本人导入，请勿提交到公开仓库\nproxies:')
    for i, (key, value) in enumerate(node.items()):
        print(('  - ' if not i else '    ') + key + ': ' + json.dumps(value, ensure_ascii=False))
    print('\n' + uri)
    if meta['pinned']:
        print('自签证书：导入后核对客户端保留了 fingerprint / pinSHA256。若不支持，请使用可信域名证书。')


def username():
    return ask('用户名（小写字母、数字、_、-）', 'main', lambda s: re.fullmatch('[a-z0-9_-]{1,32}', s))


def install():
    require(not any(p.exists() for p in (CONFIG, CERT, KEY, BACKUP)), '实例文件已存在，不覆盖。')
    name = ask('节点名', 'HY2-US', lambda s: s.isprintable() and len(s) <= 80)
    host = ask('服务器公网 IP 或域名（不带端口）', valid=address)
    port = choose_port()
    pinned = ask('证书：1 自签并固定指纹，2 已有可信域名证书', '1', lambda x: x in ('1', '2')) == '1'
    cert, key = CERT, KEY
    if not pinned:
        require(':' not in host and not re.fullmatch(r'[0-9.]+', host), '可信域名证书模式需要填写域名而不是 IP。')
        cert = Path(ask('完整证书链绝对路径'))
        key = Path(ask('未加密私钥绝对路径'))
        require(all(p.is_absolute() and p.is_file() for p in (cert, key)), '证书或私钥不存在。')
        ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(cert, key, password='')
        run('openssl', 'verify', '-verify_hostname', host, '-untrusted', cert, cert)
    user = username()
    cfg = {'listen': f':{port}', 'tls': {'cert': str(cert), 'key': str(key)},
           'auth': {'type': 'userpass', 'userpass': {user: password()}}}
    meta = {'host': host, 'name': name, 'pinned': pinned}
    print(f'\n{name} | {host} | UDP {port} | 用户 {user} | {UNIT}')
    if not confirm(f'独立安装并启用自启？若无内核将安装官方 {VERSION}，不修改防火墙'):
        return
    ensure_core()
    gid = service_gid()
    require(not state('is-active') and not state('is-enabled'), '实例已在运行或启用，不接管。')
    try:
        if pinned:
            self_signed(host, gid)
        apply(meta, cfg, gid)
    except BaseException:
        if pinned and not CONFIG.exists():
            CERT.unlink(missing_ok=True)
            KEY.unlink(missing_ok=True)
        raise
    export(meta, cfg, user)


def manage():
    if not CONFIG.exists():
        if ask('1 安装独立实例 / 0 退出', '1', lambda x: x in ('0', '1')) == '1':
            install()
        return
    while True:
        meta, cfg = load()
        users = cfg['auth']['userpass']
        print(f'\n{meta["name"]} | UDP {cfg["listen"][1:]} | 用户：{", ".join(users)}')
        print('1 导出节点  2 新增用户  3 重设密码  4 删除用户  5 修改端口')
        print('6 运行状态  7 启动  8 停止  9 重启  0 退出')
        op = ask('选择', '0', lambda x: x in tuple('0123456789'))
        if op == '0':
            return
        if op == '6':
            subprocess.run(['systemctl', '--no-pager', 'status', UNIT, '-n', '0'])
            continue
        if op in '789':
            if confirm('仅操作本实例，停止或重启会中断已有连接，继续？'):
                run('systemctl', {'7': 'start', '8': 'stop', '9': 'restart'}[op], UNIT)
            continue
        if op == '2':
            user = username()
            if user in users:
                print('用户已存在。')
                continue
        elif op != '5':
            user = ask('选择现有用户', next(iter(users)), lambda x: x in users)
        if op == '1':
            export(meta, cfg, user)
            continue
        if op in '23':
            users[user] = password()
        elif op == '4':
            if len(users) == 1:
                print('请至少保留一个用户。')
                continue
            del users[user]
        else:
            port = choose_port(int(cfg['listen'][1:]))
            cfg['listen'] = f':{port}'
        if confirm('备份并重启本实例、启用开机自启？现有连接会短暂中断'):
            apply(meta, cfg, service_gid())
            if op in '23':
                export(meta, cfg, user)
            if op in '235':
                print('请同步更新客户端订阅；端口变化时需更新所有用户。')


def main():
    require(sys.platform == 'linux' and sys.version_info >= (3, 9), '需要 Linux + Python 3.9 或更新版。')
    require(os.geteuid() == 0 and Path('/run/systemd/system').is_dir(), '请在 systemd 主机上使用 root 运行。')
    import fcntl
    os.umask(0o077)
    for cmd in ('ss', 'openssl', 'curl', 'systemctl', 'bash'):
        require(shutil.which(cmd), '缺少命令：' + cmd + '；请安装 iproute2、openssl、curl。')
    with open('/run/myconfigs-hy2.lock', 'a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        require(not any(p.is_symlink() for p in (BASE, CONFIG, CERT, KEY, BACKUP)), '拒绝托管路径中的符号链接。')
        print('Hysteria 2 · MyConfigs（不管理默认 hysteria-server.service）')
        manage()


if __name__ == '__main__':
    try:
        main()
    except (KeyboardInterrupt, EOFError):
        sys.exit('\n已取消。')
    except (OSError, RuntimeError, ValueError, KeyError, subprocess.CalledProcessError) as exc:
        sys.exit('操作失败：' + str(exc))
PY
