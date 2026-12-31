#!/usr/bin/env bash
# MyConfigs | interactive Linux installer, no remote shell bootstrap.
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
umask 077
command -v python3 >/dev/null || { echo '需要 Python 3.9+' >&2; exit 1; }
if [[ $# == 0 && ! -t 0 ]]; then exec </dev/tty; fi
exec python3 -I -X utf8 /dev/fd/3 "$@" 3<<'PY'
import argparse
import base64
import copy
from functools import lru_cache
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
import uuid
import zipfile

ROOT = Path('/opt/x-proxy')
UNITS = Path('/etc/systemd/system')
SYSTEM_NGINX = Path('/usr/sbin/nginx')
REPOS = {'xray': 'XTLS/Xray-core', 'v2ray': 'v2fly/v2ray-core', 'hy2': 'HyNetworks/hysteria'}
NAMES = {'1': 'Vision', '2': 'VLESS-TLS', '3': 'REALITY', '4': 'VLESS-WS',
         '5': 'VMess-WS', '6': 'Trojan', '7': 'Trojan-WS', '8': 'VLESS-gRPC',
         '9': 'XHTTP-TLS', '10': 'XHTTP-REALITY', '11': 'Hy2', '12': 'SS2022'}
PRESETS = {'21': '1 5', '22': '1 4', '23': '1 5 11', '24': '3 11', '25': '1 3 11'}
WS = {'4', '5', '7'}
WEB = WS | {'1', '2', '6'}
REAL = {'3', '10'}
TLS = WEB | {'8', '9'}
FLOW = 'xtls-rprx-vision'
CIPHER = '2022-blake3-aes-128-gcm'
MENU = '''
  1  VLESS TCP TLS Vision + Nginx      2  VLESS TCP TLS + Nginx
  3  VLESS TCP REALITY Vision         4  VLESS WS TLS + Nginx
  5  VMess WS TLS + Nginx             6  Trojan TCP TLS + Nginx
  7  Trojan WS TLS + Nginx            8  VLESS gRPC TLS
  9  VLESS XHTTP TLS                 10  VLESS XHTTP REALITY
 11  Hysteria 2                      12  Shadowsocks 2022

 21  Vision + VMess WS               22  Vision + VLESS WS
 23  Vision + VMess WS + HY2         24  REALITY Vision + HY2
 25  Vision + REALITY Vision + HY2   26  自选组合'''


def check(ok, msg):
    if not ok:
        raise RuntimeError(msg)


def ask(label, default='', valid=bool):
    while True:
        value = input(label + (f' [{default}]' if default else '') + '：').strip() or str(default)
        if valid(value):
            return value
        print('输入无效，请重试。')


def yes(label):
    return input(label + ' [y/N]：').strip().lower() in ('y', 'yes')


def run(*args, **kw):
    return subprocess.run(args, check=True, **kw)


def output(*args, **kw):
    return run(*args, stdout=subprocess.PIPE, text=True, **kw).stdout.strip()


def put(path, text, mode=0o600):
    path.write_text(text, encoding='utf8')
    path.chmod(mode)


def load(folder):
    return json.loads((folder / 'state.json').read_text(encoding='utf8')) if folder else {}


def dump(obj):
    return json.dumps(obj, ensure_ascii=False, indent=2) + '\n'


def b64(data):
    return base64.b64encode(data).decode()


def domain(s):
    return (len(s) <= 253 and '.' in s and not re.fullmatch(r'[0-9.]+', s)
            and all(re.fullmatch(r'[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?', p) for p in s.split('.')))


def endpoint(s):
    try:
        ipaddress.IPv4Address(s)
        return True
    except ValueError:
        return domain(s)


def selection(value):
    modes = set(re.split(r'[,，\s]+', PRESETS.get(value, value).strip()))
    check(modes and modes <= NAMES.keys(), '请使用 1–12 的协议编号。')
    check(not {'1', '2'} <= modes, '同一入口的 VLESS TCP TLS 请选择 Vision 或普通模式之一。')
    return sorted(modes, key=int)


def user_secrets():
    return {m: (secrets.token_urlsafe(24) if m in {'6','7','11'} else
                b64(secrets.token_bytes(16)) if m == '12' else str(uuid.uuid4())) for m in NAMES}


def resources(s):
    # (name, default port, owner, transports, loopback only)
    modes = set(s['modes'])
    front = modes & {'1', '2'}
    if front or modes & WS:
        yield 'web', 443, 'xray' if front else 'nginx', 'tcp', False
    if front or '6' in modes:
        yield 'site', 18080, 'nginx', 'tcp', True
    for m in s['modes']:
        if m in WS:
            owner = s['vmess'] if m == '5' else 'xray'
            yield m, 18100 + int(m), owner, 'tcp', True
        elif m not in {'1', '2'}:
            ports = {'3': 8443, '6': 9443, '8': 9444, '9': 9445, '10': 9446, '11': 443, '12': 8388}
            n = 443 if m in (REAL | {'6','8','9'}) and not (front or modes & WS) and m == s['modes'][0] else ports[m]
            yield m, n, 'hy2' if m == '11' else 'xray', {'11':'udp','12':'tcp udp'}.get(m, 'tcp'), False


def bindings(s):
    ports = {}
    if s:
        for k, _, owner, nets, local in resources(s):
            n = s['ports'][k]
            for net in nets.split():
                check(1 <= n <= 65535 and (net, n) not in ports, f'{net} {n} 端口冲突或无效。')
                ports[net, n] = (owner, local)
    return ports


def services(s):
    return {o for o, _ in bindings(s).values()}


def describe(s):
    print(f"\n{s['name']} · {s['host']} · " + ' + '.join(NAMES[m] for m in s['modes']))
    for (net, n), (owner, local) in bindings(s).items():
        print(f"  {net.upper()} {n:<5}  {owner:<7}  {'仅回环' if local else 'IPv4 入口'}")
    print('  证书：', s['cert']['kind'], '  用户数：', len(s['users']))
    for k in sorted(services(s) & REPOS.keys()):
        print(' ', k, s.get('versions', {}).get(k, {}).get('tag', '待选择'))
    if set(s['modes']) & {'9','10'}:
        print('  导入 XHTTP 前请核对客户端支持，旧版可能无法加载。')


def configure(old, modes, preview=False):
    s = copy.deepcopy(old)
    s['modes'] = modes
    ms = set(modes)
    s['name'] = ask('节点名称', s.get('name', 'MyServer'), lambda v: 0 < len(v) <= 60 and v.isprintable())
    host = ask('公网域名' if ms & TLS else '公网域名或 IPv4', old.get('host',''), domain if ms & TLS else endpoint).lower()
    s['host'] = host
    if '5' in ms:
        s['vmess'] = {'1':'xray','2':'v2ray'}[ask('VMess 核心 1.Xray  2.原生 V2Ray',
                '2' if s.get('vmess') == 'v2ray' else '1', {'1','2'}.__contains__)]
    if ms & REAL:
        s['target'] = ask('REALITY 目标域名（你可用的 TLS 1.3 / H2 站点，不可指回本机）',
                          s.get('target',''), lambda v: domain(v) and v.lower() != host).lower()
    if ms & TLS or '11' in ms:
        if domain(host):
            print('  1. 已有 PEM 证书（含 acme.sh）  2. Certbot HTTP-01（需域名及空闲 TCP 80）')
        opts = ['1','2'] if domain(host) else []
        if not ms & TLS:
            opts.append('3')
            print('  3. HY2 自签证书 + SHA-256 指纹')
        prev = old.get('cert', {}) if old.get('host') == host else {}
        kinds = {'1':'pem','2':'certbot','3':'pin'}
        default = next((x for x in opts if kinds[x] == prev.get('kind')), '3' if '3' in opts else '1')
        kind = kinds[ask('证书', default, opts.__contains__)]
        c = {'kind': kind}
        if kind == 'pem':
            for key, label in [('crt','完整证书链'), ('key','未加密私钥')]:
                default_path = ('/example/tls.'+key) if preview else ''
                c[key] = ask(label + '绝对路径', prev.get(key,default_path),
                             lambda p: Path(p).is_absolute() and (preview or Path(p).is_file()))
        elif kind == 'certbot':
            c['email'] = ask('Let’s Encrypt 联系邮箱', prev.get('email',''), lambda v: re.fullmatch(r'[^@\s-][^@\s]*@[^@\s]+[.][^@\s]+',v))
        s['cert'] = c
    else:
        s['cert'] = {'kind':'none'}
    ports = {}
    for k, n, _, nets, local in resources(s):
        label = {'web':'共享 TLS', 'site':'Nginx 回落'}.get(k, NAMES.get(k))
        ports[k] = int(ask(f"{label} {'回环 ' if local else ''}{nets} 端口", old.get('ports',{}).get(k,n),
                           lambda v: re.fullmatch('[0-9]{1,5}',v) and 1 <= int(v) <= 65535))
    s['ports'] = ports
    bindings(s)
    paths = {}
    for m in modes:
        if m in WS | {'9','10'}:
            paths[m] = ask(NAMES[m]+' 路径', old.get('paths',{}).get(m,'/'+secrets.token_hex(6)),
                           lambda v: re.fullmatch('/[a-zA-Z0-9_-]{1,64}', v) and v not in paths.values())
        if m == '8':
            paths[m] = ask('gRPC serviceName', old.get('paths',{}).get(m,'grpc'),lambda v: re.fullmatch('[a-zA-Z0-9_]{1,64}',v))
    s['paths'] = paths
    if not old:
        s['users'] = {ask('用户名','main',valid_user):user_secrets()}
        s['sskey'] = b64(secrets.token_bytes(16))
    return s


def valid_user(v):
    return bool(re.fullmatch(r'[A-Za-z0-9_-]{1,32}',v))


# Official release metadata is the sole source of version and package digest.
def arch():
    a = {'x86_64':'amd64','amd64':'amd64','aarch64':'arm64','arm64':'arm64'}.get(platform.machine().lower())
    check(a, '仅支持 Linux amd64 / arm64')
    return a


def package(core, cpu):
    if core == 'hy2':
        return 'hysteria-linux-' + cpu
    return ('Xray' if core == 'xray' else 'v2ray') + '-linux-' + ('64' if cpu == 'amd64' else 'arm64-v8a') + '.zip'


def curl(url, *args):
    return output('curl','-q','-fsSL','--proto','=https','--proto-redir','=https','--connect-timeout','12',
                  '--max-time','180','--retry','2','-A','MyConfigs-x-proxy',*args,url)


def api(core, suffix):
    return json.loads(curl(f'https://api.github.com/repos/{REPOS[core]}/releases{suffix}'))


def release(core, data, cpu, preview=False):
    tag = data['tag_name']
    pat = r'app/v2\.' if core == 'hy2' else r'v'
    check(not data['draft'] and (preview or not data['prerelease']) and re.fullmatch(pat+r'[0-9][\w.-]*',tag),
          '不是支持的发行版本。')
    name = package(core,cpu)
    item = next((a for a in data['assets'] if a['name'] == name),None)
    check(item and re.fullmatch('sha256:[a-f0-9]{64}',item.get('digest') or ''),
          f'{tag} 缺少 {name} 或可信 SHA-256，拒绝安装。')
    return {'tag':tag,'sha':item['digest'][7:]}


def choose_version(core):
    latest = api(core,'/latest')
    print(f"\n{REPOS[core]}  官方稳定版 {latest['tag_name']}")
    pick = ask('1.最新稳定版  2.指定稳定版  3.最近稳定版  4.预发布版','1',{'1','2','3','4'}.__contains__)
    data = latest
    if pick == '2':
        tag = ask('版本号（如 v2.14.1）',valid=lambda v: re.fullmatch(r'v?\d+[.\d]+',v))
        tag = ('app/v' if core == 'hy2' else 'v') + tag.lstrip('v')
        data = api(core,'/tags/'+quote(tag,safe=''))
    elif pick in ('3','4'):
        options = [d for d in api(core,'?per_page=50') if not d['draft'] and d['prerelease'] == (pick == '4')
                   and (core != 'hy2' or d['tag_name'].startswith('app/v2.'))][:10]
        check(options, '最近 50 条发行记录中没有相应版本。')
        for i,d in enumerate(options,1):
            print(i,d['tag_name'])
        data = options[int(ask('序号','1',lambda v: v.isdecimal() and 1 <= int(v) <= len(options)))-1]
    return release(core,data,arch(),pick=='4')


def install_core(folder,core,version):
    name = package(core,arch())
    url = f"https://github.com/{REPOS[core]}/releases/download/{version['tag']}/{name}"
    asset, binary = folder/name, folder/core
    print('下载及校验', url)
    curl(url, '-o', asset)
    check(hashlib.sha256(asset.read_bytes()).hexdigest() == version['sha'], '发行包 SHA-256 不匹配。')
    if core == 'hy2':
        asset.replace(binary)
    else:
        with zipfile.ZipFile(asset) as z, z.open(core) as src, binary.open('wb') as dest:
            shutil.copyfileobj(src,dest)
        asset.unlink()
    binary.chmod(0o755)
    check(version['tag'].split('/')[-1].lstrip('v') in output(binary,'version'), f'{core} 版本检查失败')


def reality_keys(binary):
    result = dict(line.split(':',1) for line in output(binary,'x25519').splitlines() if ':' in line)
    def key(prefix):
        v = next((v.strip() for k,v in result.items() if k.lower().replace(' ','').startswith(prefix)), '')
        check(re.fullmatch('[A-Za-z0-9_-]{43}',v), '无法解析 Xray X25519 输出。')
        return v
    return {'private':key('privatekey'), 'public':key('password') if any('Password' in k for k in result) else key('publickey'),
            'sid':secrets.token_hex(8)}


def stream(s,m):
    if m in WS:
        return {'network':'ws','wsSettings':{'path':s['paths'][m]}}
    if m == '12':
        return {'network':'tcp'}
    st = {'network':'tcp'}
    if m in REAL:
        r = s['reality']
        st.update(security='reality',realitySettings={'target':s['target']+':443','serverNames':[s['target']],
                  'privateKey':r['private'],'shortIds':[r['sid']]})
    else:
        st.update(security='tls',tlsSettings={'alpn':['h2'] if m=='8' else ['h2','http/1.1'] if m=='9' else ['http/1.1'],
                  'certificates':[{'certificateFile':'tls.crt','keyFile':'tls.key'}]})
    if m == '8':
        st.update(network='grpc',grpcSettings={'serviceName':s['paths'][m]})
    if m in {'9','10'}:
        st.update(network='xhttp',xhttpSettings={'path':s['paths'][m],'mode':'auto'})
    return st


def inbound(s,m):
    proto = {'5':'vmess','6':'trojan','7':'trojan','12':'shadowsocks'}.get(m,'vless')
    clients = []
    for name,keys in s['users'].items():
        entry = {'email':name+'@'+m+'.invalid'}
        entry['password' if proto in {'trojan','shadowsocks'} else 'id'] = keys[m]
        if m in {'1','3'}:
            entry['flow'] = FLOW
        clients.append(entry)
    settings = {'clients':clients}
    if proto == 'vless':
        settings['decryption'] = 'none'
    if m in {'1','2','6'}:
        settings['fallbacks'] = [{'dest':s['ports']['site']}]
    if m == '12':
        settings.update(method=CIPHER,password=s['sskey'],network='tcp,udp')
    return {'tag':'in-'+m,'listen':'127.0.0.1' if m in WS else '0.0.0.0',
            'port':s['ports']['web' if m in {'1','2'} else m], 'protocol':proto,
            'settings':settings,'streamSettings':stream(s,m)}


def nginx_config(s, temp):
    ports = s['ports']
    servers = []
    for label in ('web','site'):
        if label not in ports or (label=='web' and set(s['modes']) & {'1','2'}):
            continue
        listen = (f"0.0.0.0:{ports['web']} ssl; ssl_certificate tls.crt; ssl_certificate_key tls.key; ssl_protocols TLSv1.2 TLSv1.3;"
                  if label=='web' else f"127.0.0.1:{ports['site']};")
        locations = ''
        if label == 'web' or set(s['modes']) & {'1','2'}:
            for m in s['modes']:
                if m in WS:
                    locations += f'''    location = {s['paths'][m]} {{
      proxy_pass http://127.0.0.1:{ports[m]};
      proxy_http_version 1.1;
      proxy_set_header Host $host;
      proxy_set_header Upgrade $http_upgrade;
      proxy_set_header Connection "upgrade";
      proxy_read_timeout 1h;
      proxy_buffering off;
    }}
'''
        servers.append(f'''  server {{
    listen {listen}
    server_name {s['host']};
{locations}    location / {{ default_type text/plain; return 200 "OK\\n"; }}
  }}''')
    return f'''daemon off;
worker_processes 1;
error_log stderr warn;
pid {temp}/nginx.pid;
events {{ worker_connections 4096; }}
http {{
  access_log off;
  server_tokens off;
  client_body_temp_path {temp}/body;
  proxy_temp_path {temp}/proxy;
  fastcgi_temp_path {temp}/fastcgi;
  uwsgi_temp_path {temp}/uwsgi;
  scgi_temp_path {temp}/scgi;
''' + '\n'.join(servers) + '\n}\n'


def configs(s):
    result = {}
    for core in services(s):
        if core == 'nginx':
            result[core] = nginx_config(s,'/run/xproxy-nginx')
        elif core == 'hy2':
            result[core] = dump({'listen':f"0.0.0.0:{s['ports']['11']}", 'tls':{'cert':'tls.crt','key':'tls.key'},
                'auth':{'type':'userpass','userpass':{k:v['11'] for k,v in s['users'].items()}}})
        else:
            inbounds = [inbound(s,m) for m in s['modes'] if m!='11' and (s['vmess'] if m=='5' else 'xray') == core]
            result[core] = dump({'log':{'loglevel':'warning'}, 'inbounds':inbounds,'outbounds':[{'protocol':'freedom'}]})
    return result


def client(s, user, m):
    key, host = s['users'][user][m], s['host']
    name = NAMES[m]+'-'+s['name'] + ('-'+user if len(s['users'])>1 else '')
    port = s['ports']['web' if m in WS | {'1','2'} else m]
    address = f'{host}:{port}'
    tag = '#'+quote(name,safe='')
    node = {'name':name,'server':host,'port':port,'udp':True}
    if m=='11':
        password = user+':'+key
        node.update(type='hysteria2',password=password,sni=host)
        q = {'sni':host}
        if s['cert']['kind']=='pin':
            node.update({'skip-cert-verify':True,'fingerprint':s['pin']})
            q.update(insecure='1',pinSHA256=s['pin'])
        return node,'hysteria2://'+quote(password,safe=':')+'@'+address+'/?'+urlencode(q)+tag
    if m=='12':
        password = s['sskey']+':'+key
        node.update(type='ss',cipher=CIPHER,password=password)
        return node, 'ss://'+CIPHER+':'+quote(password,safe='')+'@'+address+tag
    proto = {'5':'vmess','6':'trojan','7':'trojan'}.get(m,'vless')
    network = 'ws' if m in WS else 'grpc' if m=='8' else 'xhttp' if m in {'9','10'} else 'tcp'
    server = s['target'] if m in REAL else host
    node.update(type=proto,network=network)
    q = {'security':'reality' if m in REAL else 'tls','sni':server,'type':network}
    if proto=='trojan':
        node.update(password=key,sni=server)
    else:
        node.update(uuid=key,tls=True,servername=server)
        q['encryption']='none'
    if m in {'1','3'}:
        node['flow'] = q['flow'] = FLOW
    if m in REAL:
        r = s['reality']
        node['reality-opts']={'public-key':r['public'],'short-id':r['sid'],'support-x25519mlkem768':True}
        node['client-fingerprint']='chrome'
        q.update(pbk=r['public'],sid=r['sid'],fp='chrome')
    if m in WS:
        path = s['paths'][m]
        node['ws-opts']={'path':path,'headers':{'Host':host}}
        q.update(path=path,host=host)
    if m=='5':
        node.update(alterId=0,cipher='auto')
        v = dict(v='2',ps=name,add=host,port=str(port),id=key,aid='0',scy='auto',net='ws',type='none',
                 host=host,path=path,tls='tls',sni=host)
        return node,'vmess://'+b64(dump(v).encode())
    if m=='8':
        node['grpc-opts']={'grpc-service-name':s['paths'][m]}
        q['serviceName']=s['paths'][m]
    if m in {'9','10'}:
        q.update(path=s['paths'][m],mode='auto')
        node['xhttp-opts']={'path':s['paths'][m],'mode':'auto'}
    return node,f'{proto}://{key}@{address}?'+urlencode(q)+tag


def export(s,user):
    folder = ROOT/'export'/user
    folder.mkdir(parents=True,exist_ok=True,mode=0o700)
    rows = [client(s,user,m) for m in s['modes']]
    for suffix,group in [('',False),('-hy',True),('-all',None)]:
        nodes = [node for node,_ in rows if node and (group is None or (node['type']=='hysteria2')==group)]
        put(folder/('my-nodes'+suffix+'.yaml'),dump({'proxies':nodes}))
    put(folder/'links.txt','\n'.join(uri for _,uri in rows)+'\n')
    print('仅 root 可读，请勿公开：',folder)
    if yes('在屏幕上显示包含密钥的分享链接？'):
        print((folder/'links.txt').read_text())


def busy(net,port):
    return output('ss','-Hlnp'+('t' if net=='tcp' else 'u'),'sport','=',':'+str(port))


def certificates(folder,s,prev):
    c = s['cert']
    if c['kind']=='none':
        return
    crt, key = folder/'tls.crt',folder/'tls.key'
    host = s['host']
    if c['kind']=='pin':
        if prev and load(prev)['host']==host and load(prev)['cert']==c and s.get('pin'):
            for p in (crt,key):
                shutil.copyfile(prev/p.name,p)
        else:
            alt = ('DNS:' if domain(host) else 'IP:') + host
            run('openssl','req','-x509','-newkey','ec','-pkeyopt','ec_paramgen_curve:P-256','-nodes',
                '-keyout',key,'-out',crt,'-days','365','-subj','/CN=x-proxy','-addext','subjectAltName='+alt)
        s['pin'] = hashlib.sha256(ssl.PEM_cert_to_DER_cert(crt.read_text())).hexdigest()
    else:
        if c['kind']=='certbot':
            path = Path('/etc/letsencrypt/live')/('xproxy-'+host)
            check(('tcp',80) not in bindings(s), 'Certbot 独立验证和续期需要保留 TCP 80。')
            if not (path/'fullchain.pem').exists():
                check(shutil.which('certbot'), '请先安装 certbot 或改用已有证书。')
                check(not busy('tcp',80), 'HTTP-01 要求 TCP 80 空闲。')
                run('certbot','certonly','--standalone','--non-interactive','--agree-tos','--email',c['email'],
                    '--cert-name',path.name,'-d',host)
            src = path/'fullchain.pem',path/'privkey.pem'
        else:
            src = Path(c['crt']),Path(c['key'])
        for p,source in zip((crt,key),src):
            shutil.copyfile(source,p)
        run('openssl','verify','-purpose','sslserver','-verify_hostname',host,'-untrusted',crt,crt)
    crt.chmod(0o600)
    key.chmod(0o600)
    run('openssl','x509','-in',crt,'-checkend','3600','-noout')
    ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(str(crt),str(key),password='')


# Keep distro services untouched. Use a private binary when apt supplies nginx.
def install_nginx(folder):
    installed = SYSTEM_NGINX
    if installed.is_file():
        shutil.copyfile(installed,folder/'nginx')
        (folder/'nginx').chmod(0o755)
        return
    print('未安装 nginx，从本机 APT 源提取独立 nginx 二进制，不启动系统 nginx.service。')
    with tempfile.TemporaryDirectory(dir=folder) as td:
        tmp = Path(td)
        # Older Debian/Ubuntu releases ship nginx as a metapackage.
        for package_name in ('nginx','nginx-light'):
            run('apt-get','download',package_name,cwd=tmp)
            deb = next(tmp.glob(package_name+'_*.deb'),None)
            check(deb, f'找不到下载的 {package_name} 安装包。')
            target = tmp/package_name
            run('dpkg-deb','-x',deb,target)
            src = target/'usr/sbin/nginx'
            if src.is_file():
                break
        check(src.is_file(),'未找到 nginx 二进制，请先准备系统 nginx。')
        shutil.copyfile(src,folder/'nginx')
        (folder/'nginx').chmod(0o755)


def unit(core):
    return 'xproxy-'+core+'.service'


def filename(core):
    return core + ('.conf' if core=='nginx' else '.json')


@lru_cache(maxsize=1)
def systemd_version():
    # Check PID 1, not the on-disk systemctl client after a package upgrade.
    version = output('systemctl','show','--property=Version','--value')
    number = re.match(r'^([0-9]+)',version)
    check(number, f'无法识别正在运行的 systemd 版本：{version!r}')
    major = int(number[1])
    check(major >= 247, f'当前 systemd {major} 缺少 LoadCredential，需要 247+。未安装或修改服务。')
    return major


def nginx_flags(binary):
    # nginx 1.18 lacks -e. Probe the actual binary, not the OS version.
    help_text = output(binary,'-h',stderr=subprocess.STDOUT)
    return ['-e','stderr'] if re.search(r'(?m)^\s*-e\s+',help_text) else []


def service_text(core,config,*,version,nginx_args=()):
    # v247's system manager loads credentials into /run/credentials/<unit>.
    directory = '%d' if version >= 252 else '/run/credentials/%n'
    nginx_cmd = ' '.join([*nginx_args,'-p',directory+'/','-c','nginx.conf'])
    command = {'nginx':nginx_cmd, 'hy2':'server --disable-update-check -c hy2.json',
               'xray':'run -c xray.json','v2ray':'run -c v2ray.json'}[core]
    files = [filename(core)]
    if 'tls.key' in config:
        files += ['tls.crt','tls.key']
    credentials = '\n'.join(f'LoadCredential={f}:{ROOT}/current/{f}' for f in files)
    return f'''# MyConfigs x-proxy v1
[Unit]
Description=MyConfigs {core}
After=network-online.target
Wants=network-online.target

[Service]
Type=exec
DynamicUser=yes
RuntimeDirectory=xproxy-{core}
WorkingDirectory={directory}
{credentials}
ExecStart={ROOT}/current/{core} {command}
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
UMask=0077
Restart=on-failure
RestartSec=4s
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
'''


def verify(folder,s):
    for core in services(s):
        binary = folder/core
        if core == 'hy2':  # no dry-run command, verify live socket before committing
            run(binary,'version',stdout=subprocess.DEVNULL)
        elif core=='nginx':
            with tempfile.TemporaryDirectory(dir=folder) as td:
                tmp = Path(td)
                put(tmp/'test.conf', nginx_config(s,td))
                if 'tls.key' in (tmp/'test.conf').read_text():
                    for name in ['tls.crt','tls.key']:
                        (tmp/name).symlink_to(folder/name)
                run(binary,'-t',*nginx_flags(binary),'-p',td+'/','-c','test.conf')
        else:
            args = ['run','-test'] if core=='xray' else ['test']
            run(binary,*args,'-c',filename(core),cwd=folder)


def ctl(action,core):
    run('systemctl',action,unit(core))


def status(action,core):
    return subprocess.run(['systemctl',action,'--quiet',unit(core)]).returncode==0


def owns(net,n,core):
    pid = output('systemctl','show','-p','MainPID','--value',unit(core))
    return pid.isdigit() and pid!='0' and ('pid='+pid+',') in busy(net,n)


def health(s,selected):
    if not selected:
        return
    for _ in range(20):
        time.sleep(0.4)
        if all(status('is-active',c) for c in selected) and all(
                owns(net,n,c) for (net,n),(c,_) in bindings(s).items() if c in selected):
            return
    raise RuntimeError('服务未持有预期监听端口，请查看日志：'+', '.join(map(unit,sorted(selected))))


def preflight(old,s):
    before = bindings(old)
    for (net,n),_ in bindings(s).items():
        owner = before.get((net,n))
        check(not busy(net,n) or (owner and owns(net,n,owner[0])), f'{net} {n} 已被占用，保留现有服务。')
    for core in services(old) | services(s):
        f = UNITS/unit(core)
        if core in services(old):
            check(not f.is_symlink() and f.is_file() and f.read_bytes()==(ROOT/'current'/unit(core)).read_bytes(),
                  f'{f} 被手工修改，请先核对。')
        else:
            check(not os.path.lexists(f) and not output('systemctl','show','--value','-p','FragmentPath',unit(core)),
                  f'拒绝覆盖同名服务：{f}')


def revision(label):
    p = ROOT/label
    if not os.path.lexists(p):
        return None
    d = p.resolve(strict=True)
    check(p.is_symlink() and d.parent==ROOT and d.name.startswith('rev-') and (d/'state.json').is_file(),
          f'{p} 不是本脚本的版本目录。')
    return d


def link(label,folder):
    target = ROOT/label
    if folder is None:
        target.unlink(missing_ok=True)
    else:
        tmp = ROOT/('.link-'+secrets.token_hex(6))
        tmp.symlink_to(folder.name)
        tmp.replace(target)


def write_unit(core,folder):
    target = UNITS/unit(core)
    if not folder or not (folder/unit(core)).exists():
        target.unlink(missing_ok=True)
    else:
        tmp = target.with_suffix('.'+secrets.token_hex(6))
        put(tmp,(folder/unit(core)).read_text(),0o644)
        tmp.replace(target)


def changed(prev,folder,core):
    if not prev or not folder or not all((d/unit(core)).exists() for d in (prev,folder)):
        return True
    if not (prev/core).samefile(folder/core):
        return True
    files = [unit(core),filename(core)]
    if 'tls.key' in (folder/unit(core)).read_text():
        files += ['tls.crt','tls.key']
    return any(not (prev/f).exists() or (prev/f).read_bytes()!=(folder/f).read_bytes() for f in files)


def activate(prev,folder):
    old,s = load(prev),load(folder)
    before,after = services(old),services(s)
    preflight(old,s)
    prior = revision('previous')
    touched = {k for k in before | after if changed(prev,folder,k)}
    active = {k for k in before if status('is-active',k)}
    enabled = {k for k in before if status('is-enabled',k)}
    start = (after - before) | (after & active & touched)
    try:
        for k in touched & active:
            ctl('stop',k)
        for k in enabled - after:
            ctl('disable',k)
        link('current',folder)
        for k in touched:
            write_unit(k,folder)
        run('systemctl','daemon-reload')
        for k in after-before:
            ctl('enable',k)
        for k in sorted(start):
            ctl('start',k)
        health(s,start)
        link('previous',prev)
    except BaseException:
        print('切换失败，正在恢复原配置和服务状态。',file=sys.stderr)
        for k in touched & after:
            subprocess.run(['systemctl','stop',unit(k)])
            if k not in before:
                subprocess.run(['systemctl','disable',unit(k)])
        link('current',prev)
        link('previous',prior)
        for k in touched:
            write_unit(k,prev)
        run('systemctl','daemon-reload')
        for k in enabled & touched:
            ctl('enable',k)
        for k in active & touched:
            ctl('start',k)
        health(old,active & touched)
        raise
    if prior and prior not in (folder,prev):
        shutil.rmtree(prior)
    print('已完成。上一个版本：',prev or '无')
    if folder:
        print('请自行检查云安全组和防火墙；选 33 导出最新节点。')
        if s['cert']['kind'] in ('certbot','pem'):
            print('续期后使用 38 或在续期钩子里运行 bash /绝对路径/x-proxy-install.sh --refresh-cert。')


def deploy(prev,s,updates=(),refresh=False):
    old = load(prev)
    preflight(old,s)
    versions = {}
    for k in sorted(services(s) & REPOS.keys()):
        versions[k] = (choose_version(k) if k in updates or k not in old.get('versions',{}) else old['versions'][k])
    s['versions'] = versions
    if not refresh and old == s and 'nginx' not in updates:
        print('配置及版本未变化，无需切换。')
        return
    if not refresh:
        describe(s)
        if 'nginx' in services(s) and ('nginx' not in services(old) or 'nginx' in updates):
            print('Nginx：复制 /usr/sbin/nginx 或从系统 APT 源提取；不修改系统服务。')
        removed = set(old.get('modes',[])) - set(s['modes'])
        if removed:
            print('将移除：', ', '.join(NAMES[m] for m in sorted(removed)))
        if s['cert']['kind']=='certbot':
            print('如需签发将使用 Certbot HTTP-01；继续代表同意 Let’s Encrypt 服务条款。')
        if not yes('确认应用？变更的运行中服务会短暂中断，新服务将开机启动'):
            return
    d = Path(tempfile.mkdtemp(dir=ROOT,prefix='rev-'))
    try:
        certificates(d,s,prev)
        if refresh and all((d/f).read_bytes()==(prev/f).read_bytes() for f in ['tls.crt','tls.key']):
            print('证书未变化。')
            return
        for core in services(s):
            if core=='nginx':
                if core in services(old) and core not in updates:
                    os.link(prev/core,d/core,follow_symlinks=False)
                else:
                    install_nginx(d)
            elif versions[core]==old.get('versions',{}).get(core):
                os.link(prev/core,d/core)
            else:
                install_core(d,core,versions[core])
        if set(s['modes']) & REAL and 'reality' not in s:
            s['reality'] = reality_keys(d/'xray')
        for core,text in configs(s).items():
            put(d/filename(core),text)
            flags = nginx_flags(d/core) if core=='nginx' else []
            put(d/unit(core),service_text(core,text,version=systemd_version(),nginx_args=flags))
        put(d/'state.json',dump(s))
        verify(d,s)
        d.chmod(0o711)
        activate(prev,d)
    finally:
        if (ROOT/'current').resolve()!=d and (ROOT/'previous').resolve()!=d:
            shutil.rmtree(d)


def manage_users(s):
    users = s['users']
    print('当前用户：',', '.join(users))
    action = ask('1.新增  2.重置该用户所有凭据  3.删除  0.取消','0',{'0','1','2','3'}.__contains__)
    if action=='0':
        return False
    user = ask('用户名',valid=valid_user)
    check((user in users)==(action!='1'),'用户名已存在或未找到。')
    if action=='3':
        check(len(users)>1,'不能删除最后一位用户。')
        del users[user]
    else:
        users[user]=user_secrets()
    return True


def refresh_cert(prev,s):
    check(s and s['cert']['kind'] in ('pem','certbot'),'没有可同步的外部证书。')
    if s['cert']['kind']=='certbot':
        source = Path('/etc/letsencrypt/live')/('xproxy-'+s['host'])/'fullchain.pem'
        check(source.is_file(), '没有找到已签发的证书，不会自动重新申请。')
    deploy(prev,s,refresh=True)


def main():
    check(sys.version_info >= (3,9),'需要 Python 3.9+')
    parser = argparse.ArgumentParser(description='MyConfigs · X-Proxy 安装与管理')
    group = parser.add_mutually_exclusive_group()
    group.add_argument('--preview',action='store_true',help='离线交互预览，不安装、不联网')
    group.add_argument('--refresh-cert',action='store_true',help='证书续期后同步已有证书')
    args = parser.parse_args()
    if args.preview:
        print('离线预览 · 不联网，不写入文件')
        print(MENU)
        choice = ask('方案','23')
        modes = selection(ask('协议编号（空格分隔）') if choice=='26' else choice)
        describe(configure({},modes,preview=True))
        return
    check(sys.platform=='linux' and os.geteuid()==0 and Path('/run/systemd/system').is_dir(),
          '请在使用 systemd 的 Linux 上以 root 执行，或用 --preview 离线预览。')
    import fcntl
    arch()
    for cmd in ('openssl','systemctl','ss','curl'):
        check(shutil.which(cmd),'缺少依赖：'+cmd)
    version = systemd_version()
    if not args.refresh_cert:
        print(f'systemd {version}' + (' · 兼容模式' if version < 252 else ''))
    ROOT.mkdir(mode=0o711,exist_ok=True)
    check(not ROOT.is_symlink() and ROOT.stat().st_uid==0 and not ROOT.stat().st_mode & 0o022,'安装路径权限不安全。')
    marker = ROOT/'.myconfigs-v1'
    check(marker.is_file() or not any(ROOT.iterdir()), '已有其他程序使用 /opt/x-proxy，未接管。')
    marker.touch(mode=0o600,exist_ok=True)
    lock = (ROOT/'.lock').open('a')
    fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
    ROOT.chmod(0o711)
    if args.refresh_cert:
        prev = revision('current')
        refresh_cert(prev,load(prev))
        return
    check(sys.stdin.isatty(),'请在交互终端中运行。')
    while True:
        prev = revision('current')
        s = load(prev)
        print('\n========== MyConfigs · X-Proxy · '+arch()+' ==========')
        if s:
            describe(s)
            print('''\n 31  增减协议 / 修改配置             32  用户管理
 33  导出节点                        34  服务管理
 35  查看日志                        36  核心升级 / 指定版本
 37  回滚上次变更                    38  同步证书 / 重签自签证书
 39  查看状态与资源占用              99  卸载服务（保留上版备份）''')
        else:
            print(MENU)
            if revision('previous'):
                print(' 37  恢复卸载前的备份（重新安装会替换该备份）')
        choice = ask('请选择（0 退出）','0')
        if choice=='0':
            return
        if not s and choice=='37':
            prior = revision('previous')
            check(prior,'没有备份。')
            describe(load(prior))
            if yes('重新启用备份中的服务和凭据？'):
                verify(prior,load(prior))
                activate(None,prior)
        elif not s or choice=='31':
            if s:
                print(MENU)
                choice = ask('要保留的全部协议编号或组合',' '.join(s['modes']))
            modes = selection(ask('协议编号（空格分隔）') if choice=='26' else choice)
            deploy(prev,configure(s,modes))
        elif choice=='32':
            if manage_users(s):
                deploy(prev,s)
        elif choice=='33':
            print('可导出：',', '.join(s['users']))
            export(s,ask('用户名',next(iter(s['users'])),s['users'].__contains__))
        elif choice in ('34','35','39'):
            keys = sorted(services(s))
            if choice=='39':
                for k in keys:
                    run('systemctl','show',unit(k),'-p','Id,ActiveState,MemoryCurrent,CPUUsageNSec,TasksCurrent')
                continue
            k = ask('选择 '+' / '.join(keys),keys[0],keys.__contains__)
            if choice=='35':
                run('journalctl','--no-pager','-n','50','-u',unit(k))
                continue
            action = ask('start / stop / restart','restart',{'start','stop','restart'}.__contains__)
            if yes(f'{action} {unit(k)}？'):
                ctl(action,k)
                if action!='stop':
                    health(s,{k})
        elif choice=='36':
            keys = sorted(services(s))
            k = ask('更新 '+' / '.join(keys)+' / all','all',lambda v: v in keys+['all'])
            deploy(prev,s,keys if k=='all' else [k])
        elif choice=='37':
            prior = revision('previous')
            check(prior,'没有可回滚版本。')
            describe(load(prior))
            if yes('回滚会同时恢复当时的用户和凭据，继续吗？'):
                verify(prior,load(prior))
                activate(prev,prior)
        elif choice=='38':
            if s['cert']['kind']=='pin':
                print('重新签发后必须重新导入指纹。')
                s.pop('pin',None)
                deploy(prev,s)
            elif yes('同步已续期的证书并重启使用它的服务？'):
                refresh_cert(prev,s)
        elif choice=='99':
            if input('仅移除本脚本的服务，保留当前版本备份和导出。输入 REMOVE 确认：')=='REMOVE':
                activate(prev,None)
                return
        else:
            print('请输入菜单编号。')


if __name__=='__main__':
    try:
        os.umask(0o077)
        main()
    except (KeyboardInterrupt,EOFError):
        sys.exit('\n已取消。')
    except (RuntimeError,OSError,ValueError,subprocess.CalledProcessError,zipfile.BadZipFile) as err:
        sys.exit('错误：'+str(err))
PY
