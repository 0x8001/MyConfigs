"""Offline tests: no root, network, package manager or real systemd required."""
import contextlib
import io
import itertools
import json
from pathlib import Path
import tempfile
import types
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / 'scripts' / 'x-proxy-install.sh'


def module():
    x = types.ModuleType('xproxy')
    text = SCRIPT.read_text(encoding='utf8').split("3<<'PY'\n", 1)[1].rsplit('\nPY', 1)[0]
    exec(compile(text, str(SCRIPT), 'exec'), vars(x))
    return x


class Installer(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.x = module()

    def state(self, modes='23', vmess='xray'):
        x = self.x
        s = dict(name='A', host='test.example.org', target='target.example.org',
                 modes=x.selection(modes), vmess=vmess, cert={'kind':'pem'},
                 users={k:x.user_secrets() for k in ['main','test']}, sskey=x.b64(b'0'*16),
                 reality=dict(private='serveronly', public='public', sid='1234'),
                 paths={m:'/path'+m if m!='8' else 'grpc' for m in x.NAMES})
        s['ports'] = {k:n for k,n,*_ in x.resources(s)}
        return s

    def test_combinations(self):
        x = self.x
        for n in range(1,13):
            for modes in itertools.combinations(x.NAMES, n):
                if '1' in modes and '2' in modes:
                    continue
                s = {'modes':modes, 'vmess':'xray'}
                s['ports'] = {k:p for k,p,*_ in x.resources(s)}
                self.assertTrue(x.bindings(s))

    def test_individual_and_presets(self):
        x = self.x
        for m in [*x.NAMES,*x.PRESETS]:
            s = self.state(m)
            configs = x.configs(s)
            self.assertEqual(set(configs),x.services(s))
            for core, config in configs.items():
                unit = x.service_text(core,config,version=252)
                self.assertIn('DynamicUser=yes',unit)
                self.assertEqual('tls.key' in config,'LoadCredential=tls.key:' in unit)
                self.assertNotIn('serveronly',unit)
            for k in s['modes']:
                node,uri = x.client(s,'main',k)
                self.assertNotIn('serveronly',uri)
                self.assertNotIn(s['users']['test'][k],uri)
                self.assertIsNotNone(node)
                if k in ('9','10'):
                    self.assertEqual(node['xhttp-opts']['path'],s['paths'][k])
                if k in x.REAL:
                    self.assertTrue(node['reality-opts']['support-x25519mlkem768'])

    def test_systemd_versions(self):
        x = self.x
        self.addCleanup(x.systemd_version.cache_clear)
        for version,expected in [('247.3-7+deb11u6',247),('249.11-0ubuntu3',249),('252',252),('255.4',255)]:
            x.systemd_version.cache_clear()
            with patch.object(x,'output',return_value=version) as call:
                self.assertEqual(x.systemd_version(),expected)
                self.assertEqual(x.systemd_version(),expected)
                call.assert_called_once_with('systemctl','show','--property=Version','--value')
        for version in ('245.4','unknown'):
            x.systemd_version.cache_clear()
            with patch.object(x,'output',return_value=version), self.assertRaises(RuntimeError):
                x.systemd_version()

    def test_old_systemd_credentials(self):
        x = self.x
        for v in (247,249,251,252,255):
            directory = '/run/credentials/%n' if v<252 else '%d'
            for core,config in x.configs(self.state('23','v2ray')).items():
                unit = x.service_text(core,config,version=v)
                self.assertIn('WorkingDirectory='+directory+'\n',unit)
                self.assertIn('LoadCredential='+x.filename(core)+':',unit)
                self.assertIn('DynamicUser=yes',unit)
                if v<252:
                    self.assertNotIn('%d',unit)
                if core=='nginx':
                    self.assertIn('-p '+directory+'/ -c nginx.conf',unit)

    def test_nginx_help_probe(self):
        x = self.x
        for help_text,expected in [('  -e filename   : set error log',True),('  -t : test',False)]:
            with patch.object(x,'output',return_value=help_text):
                flags = x.nginx_flags('nginx')
            unit = x.service_text('nginx','tls.key',version=249,nginx_args=flags)
            self.assertEqual('-e stderr' in unit,expected)
            self.assertIn('LoadCredential=tls.key:',unit)

    def test_nginx_metapackage(self):
        x = self.x
        def fake(*args,**kwargs):
            if args[0]=='apt-get':
                (kwargs['cwd']/(args[2]+'_1.deb')).touch()
            elif args[-1].name=='nginx-light':
                binary=args[-1]/'usr/sbin/nginx'
                binary.parent.mkdir(parents=True)
                binary.write_bytes(b'nginx')
        with tempfile.TemporaryDirectory() as td, patch.object(x,'run',side_effect=fake), \
             patch.object(x,'SYSTEM_NGINX',Path(td)/'missing'), contextlib.redirect_stdout(io.StringIO()):
            x.install_nginx(Path(td))
            self.assertEqual((Path(td)/'nginx').read_bytes(),b'nginx')

    def test_fallback_and_ws(self):
        x = self.x
        s = self.state('23','v2ray')
        configs = x.configs(s)
        vless, = json.loads(configs['xray'])['inbounds']
        self.assertEqual(vless['settings']['fallbacks'],[{'dest':s['ports']['site']}])
        self.assertIn('listen 127.0.0.1:18080;',configs['nginx'])
        self.assertIn('location = /path5',configs['nginx'])
        vmess, = json.loads(configs['v2ray'])['inbounds']
        self.assertEqual(vmess['listen'],'127.0.0.1')
        self.assertIn('127.0.0.1:'+str(vmess['port']),configs['nginx'])
        self.assertEqual(x.client(s,'test','5')[0]['port'],443)
        self.assertIn('listen 0.0.0.0:443 ssl;',x.configs(self.state('5'))['nginx'])
        self.assertNotIn('xray',x.services(self.state('5','v2ray')))

    def test_wrong_ports(self):
        x = self.x
        s = self.state('25')
        self.assertEqual(s['ports']['11'],s['ports']['web'])
        s['ports']['3'] = 443
        with self.assertRaises(RuntimeError):
            x.bindings(s)
        for v in ('1 2','0','13','26','01',''):
            with self.assertRaises(RuntimeError):
                x.selection(v)

    def test_endpoints(self):
        x = self.x
        for v in ('*.x.org','a.b;','1.1.1.999','a..b','a.-b','a.\nb'):
            self.assertFalse(x.endpoint(v))
        self.assertTrue(x.endpoint('203.0.113.1'))
        self.assertFalse(x.domain('203.0.113.1'))
        self.assertFalse(x.valid_user('../root'))

    def test_preview(self):
        x = self.x
        with patch.object(x.sys,'argv',['x','--preview']), patch.object(x,'run',side_effect=AssertionError), \
             patch('builtins.input',side_effect=['24','','203.0.113.1','www.example.org','','','','']), \
             contextlib.redirect_stdout(io.StringIO()) as text:
            x.main()
        self.assertIn('REALITY + Hy2',text.getvalue())
        self.assertIn('pin',text.getvalue())

    def test_ss2022(self):
        x = self.x
        s = self.state('12')
        cfg, = json.loads(x.configs(s)['xray'])['inbounds']
        self.assertTrue(all('method' not in c for c in cfg['settings']['clients']))
        self.assertEqual(x.client(s,'main','12')[0]['password'],s['sskey']+':'+s['users']['main']['12'])

    def test_reality(self):
        x = self.x
        for label in ['Public key','Password (PublicKey)']:
            with patch.object(x,'output',return_value='PrivateKey: '+'A'*43+'\n'+label+': '+'B'*43):
                self.assertEqual(x.reality_keys('xray')['public'],'B'*43)
        s = self.state('3')
        self.assertNotIn('tls.key',x.configs(s)['xray'])
        self.assertEqual(x.client(s,'main','3')[0]['reality-opts']['public-key'],'public')

    def test_release_metadata(self):
        x = self.x
        for c,tag,arch,name in [('xray','v26.1.1','amd64','Xray-linux-64.zip'),
                                ('v2ray','v5.0.0','arm64','v2ray-linux-arm64-v8a.zip'),
                                ('hy2','app/v2.14.1','arm64','hysteria-linux-arm64')]:
            item = {'name':name,'digest':'sha256:'+'a'*64}
            data = dict(tag_name=tag,prerelease=False,draft=False,assets=[item])
            self.assertEqual(x.release(c,data,arch)['sha'],'a'*64)
            with self.assertRaises(RuntimeError):
                x.release(c,dict(data,prerelease=True),arch)
            item['digest'] = None
            with self.assertRaises(RuntimeError):
                x.release(c,data,arch)

    def test_reject_bad_hash_before_execute(self):
        x = self.x
        with tempfile.TemporaryDirectory() as td, patch.object(x,'arch',return_value='amd64'), \
             patch.object(x,'curl',side_effect=lambda url,flag,file:file.write_bytes(b'corrupt')), \
             patch.object(x,'run',side_effect=AssertionError), contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(RuntimeError,'SHA-256'):
                x.install_core(Path(td),'xray',dict(tag='v1',sha='a'*64))
            self.assertFalse((Path(td)/'xray').exists())

    def test_export(self):
        x = self.x
        with tempfile.TemporaryDirectory() as td, patch.object(x,'ROOT',Path(td)), \
             patch.object(x,'yes',return_value=False), contextlib.redirect_stdout(io.StringIO()) as out:
            s = self.state('1 5 9 11')
            s['cert'] = {'kind':'pin'}
            s['pin'] = 'a'*64
            x.export(s,'main')
            folder = Path(td)/'export/main'
            self.assertEqual(len((folder/'links.txt').read_text().splitlines()),4)
            for suffix,n in [('',3),('-hy',1),('-all',4)]:
                content = (folder/('my-nodes'+suffix+'.yaml')).read_text()
                self.assertEqual(len(json.loads(content)['proxies']),n)
                self.assertNotIn(s['users']['test']['11'],content)
            self.assertNotIn(s['users']['main']['11'],out.getvalue())

    def test_foreign_port(self):
        x = self.x
        with patch.object(x,'busy',return_value='nginx'), self.assertRaisesRegex(RuntimeError,'已被占用'):
            x.preflight({},self.state())

    def test_existing_core_is_not_updated_by_user_edit(self):
        x = self.x
        s = self.state('3')
        s['versions'] = {'xray': {'tag':'v1','sha':'a'*64}}
        edited = dict(s, users={'main':s['users']['main']})
        with patch.object(x,'load',return_value=s), patch.object(x,'preflight'), \
             patch.object(x,'choose_version',side_effect=AssertionError), patch.object(x,'yes',return_value=False), \
             patch.object(x,'activate',side_effect=AssertionError), contextlib.redirect_stdout(io.StringIO()):
            x.deploy(Path('old'),edited)
        self.assertEqual(s['versions'],edited['versions'])

    def test_health_requires_owner(self):
        x = self.x
        with patch.object(x,'output',return_value='45'),patch.object(x,'busy',return_value='pid=456,fd=1'):
            self.assertFalse(x.owns('tcp',443,'xray'))
        with patch.object(x,'output',return_value='45'),patch.object(x,'busy',return_value='pid=45,fd=1'):
            self.assertTrue(x.owns('tcp',443,'xray'))

    def test_failed_update_rolls_back(self):
        x = self.x
        old,new = Path('rev-first'),Path('rev-second')
        before,after = self.state('3'),self.state('24')
        calls,links = [],{'current':old,'previous':None}
        with patch.object(x,'load',side_effect=lambda f:before if f==old else after), \
             patch.object(x,'preflight'), patch.object(x,'revision',side_effect=links.get), \
             patch.object(x,'changed',return_value=True),patch.object(x,'status',return_value=True), \
             patch.object(x,'ctl',side_effect=lambda *a:calls.append(a)),patch.object(x,'run'), \
             patch.object(x,'link',side_effect=lambda k,v:links.update({k:v})),patch.object(x,'write_unit'), \
             patch.object(x.subprocess,'run'), contextlib.redirect_stderr(io.StringIO()), \
             patch.object(x,'health',side_effect=[RuntimeError('broken'),None]) as health:
            with self.assertRaisesRegex(RuntimeError,'broken'):
                x.activate(old,new)
        self.assertEqual(links,{'current':old,'previous':None})
        self.assertEqual(health.call_args.args,(before,{'xray'}))
        self.assertEqual(calls[-1],('start','xray'))


if __name__=='__main__':
    unittest.main()
