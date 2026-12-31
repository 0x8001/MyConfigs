"""Offline tests: no root privileges, no service or external network access."""
import contextlib
import io
from pathlib import Path
import subprocess
import tempfile
import types
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs, unquote, urlparse


SCRIPT = Path(__file__).resolve().parents[1] / 'scripts' / 'install-hy2.sh'


def module():
    source = SCRIPT.read_text(encoding='utf8').split("3<<'PY'\n", 1)[1].rsplit('\nPY', 1)[0]
    mod = types.ModuleType('installer')
    exec(compile(source, str(SCRIPT), 'exec'), mod.__dict__)
    return mod


class InstallerTests(unittest.TestCase):
    def setUp(self):
        # Use a temporary, unprivileged directory instead of /etc/hysteria.
        m = self.m = module()
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        for attr in ('CONFIG', 'CERT', 'KEY', 'BACKUP'):
            setattr(m, attr, Path(tmp.name) / getattr(m, attr).name)
        self.calls = []
        m.write_private = lambda path, data, gid: path.write_bytes(data)
        m.run = lambda *args, **kwargs: self.calls.append(args)
        m.service_gid = lambda: 999
        m.state = lambda op: op == 'is-active' and bool(self.calls)
        m.output = lambda *args: '44' if args[0] == 'systemctl' else 'users:(("hysteria",pid=44,fd=6))'
        m.ensure_core = lambda: None
        m.udp_busy = lambda port: port == 8888
        self.meta = {'name': '🇺🇸 Test #1', 'host': '2001:db8::1', 'pinned': False}
        self.cfg = {'listen': ':8889', 'auth': {'type': 'userpass', 'userpass': {'main': 'a@b#c%?&"'}}}
        self.output = io.StringIO()
        self.stack = contextlib.ExitStack()
        self.addCleanup(self.stack.close)
        self.stack.enter_context(contextlib.redirect_stdout(self.output))
        self.stack.enter_context(patch('time.sleep'))

    def menu(self, answers):
        with patch('builtins.input', side_effect=answers):
            self.m.manage()

    def test_address(self):
        for host in ('example.org', '192.0.2.1', '2001:db8::1'):
            self.assertTrue(self.m.address(host))
        for host in ('', '-x.example', '999.999.0.1', 'https://bad.example', 'host.com;whoami'):
            self.assertFalse(self.m.address(host))

    def test_uri(self):
        node, uri = self.m.client(self.meta, self.cfg, 'main')
        link = urlparse(uri)
        self.assertEqual(unquote(link.password), self.cfg['auth']['userpass']['main'])
        self.assertEqual(link.hostname, self.meta['host'])
        self.assertEqual(unquote(link.fragment), self.meta['name'])
        self.assertNotIn('insecure', parse_qs(link.query))
        self.assertFalse(node['skip-cert-verify'])

    def test_new_install_busy_port_and_cancel(self):
        m = self.m
        m.password = lambda: 'private-test-value'
        m.self_signed = lambda *args: None
        prompts = ['1', '', '192.0.2.1', '', '8889', '', '']
        self.menu(prompts + ['n'])
        self.assertFalse(m.CONFIG.exists())
        self.assertFalse(self.calls)
        self.menu(prompts + ['y', 'n'])
        self.assertEqual(m.load()[1]['listen'], ':8889')
        self.assertNotIn('private-test-value', self.output.getvalue())
        self.assertIn(('systemctl', 'restart', m.UNIT), self.calls)
        self.assertNotIn('hysteria-server.service', str(self.calls))

    def test_users_and_backup(self):
        m = self.m
        m.CONFIG.write_bytes(m.render(self.meta, self.cfg))
        m.password = lambda: 'random-test-value'
        self.menu(['4', '', '2', 'test', 'y', 'n', '0'])
        self.assertIn('test', m.load()[1]['auth']['userpass'])
        self.assertEqual(m.BACKUP.read_bytes(), m.render(self.meta, self.cfg))
        self.menu(['4', 'test', 'y', '0'])
        self.assertEqual(m.load()[1], self.cfg)

    def test_failed_restart_rolls_back(self):
        m = self.m
        m.state = lambda action: True
        old = m.render(self.meta, self.cfg)
        m.CONFIG.write_bytes(old)
        m.output = lambda *args: '0'
        with patch.object(subprocess, 'run') as ctl, self.assertRaises(RuntimeError):
            self.menu(['5', '9999', 'y'])
        self.assertEqual(m.CONFIG.read_bytes(), old)
        self.assertEqual(self.calls[-1], ('systemctl', 'restart', m.UNIT))
        ctl.assert_called_once_with(['systemctl', 'stop', m.UNIT])

    def test_do_not_adopt_foreign_config(self):
        self.m.CONFIG.write_text('listen: :9000\nauth: {}\n')
        with self.assertRaises(RuntimeError):
            self.menu([])
        self.assertFalse(self.calls)

    def test_hash_mismatch(self):
        self.m.CONFIG.write_bytes(b'not the expected file')
        with self.assertRaises(RuntimeError):
            self.m.download('https://example.invalid/', self.m.CONFIG, '0' * 64)


if __name__ == '__main__':
    unittest.main()
