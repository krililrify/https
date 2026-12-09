"""Exercise acceptance failure/recovery paths with isolated fake system commands.

Run: python3 -m unittest discover -s tests -v
No root access, network requests, or host service changes are required.
"""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SUCCESS = "验收完毕，已部署成功 HTTPS"
COMMAND = r'''#!/usr/bin/env python3
import os, pathlib, subprocess, sys
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
with open(os.environ['CALL_LOG'], 'a') as log:
    log.write(name + ' ' + ' '.join(args) + '\n')
if name == 'flock':
    sys.exit(int(os.environ.get('LOCK_RC', '0')))
if name == 'nginx':
    sys.exit(int(os.environ.get('NGINX_RC', '0')))
if name == 'systemctl':
    if args[-1] == 'root-https-renew.service':
        sys.exit(3)
    if 'root-https-renew.timer' in args:
        sys.exit(int(os.environ.get('TIMER_RC', '0')))
if name == 'openssl' and 'subjectAltName' in args:
    print('IP Address:' + os.environ.get('SAN_IP', '8.8.8.8'))
if name == 'certbot':
    hook = args[args.index('--pre-hook') + 1].rsplit(' ', 1)[0]
    pathlib.Path(hook).with_name('stopped').touch()
    if os.environ.get('HOOK_FAILURE'):
        pathlib.Path(os.environ['ROOT_HTTPS_HOOK_FAILURE_FILE']).write_text('deploy failed (1)\n')
    sys.exit(int(os.environ.get('CERTBOT_RC', '0')))
if name == 'renew-hook' and args == ['restore']:
    if os.environ.get('RESTORE_RC'):
        sys.exit(int(os.environ['RESTORE_RC']))
    pathlib.Path(sys.argv[0]).with_name('stopped').unlink(missing_ok=True)
if name == 'timeout':
    if os.environ.get('TIMEOUT_RC'):
        hook = args[args.index('--pre-hook') + 1].rsplit(' ', 1)[0]
        pathlib.Path(hook).with_name('stopped').touch()
        sys.exit(int(os.environ['TIMEOUT_RC']))
    sys.exit(subprocess.call(args[1:]))
sys.exit(0)
'''


class VerifyTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.bin = self.base / 'bin'
        self.bin.mkdir()
        self.env = dict(os.environ, PATH=f'{self.bin}:' + os.environ['PATH'],
                        CALL_LOG=str(self.base / 'calls'))
        source = (ROOT / 'verify.sh').read_text()
        source = source.replace("[[ $EUID == 0 ]] || fail '请使用 sudo bash verify.sh'", ':')
        for prefix in ('/opt/', '/etc/', '/run/'):
            source = source.replace(prefix, str(self.base) + prefix)
        self.script = self.base / 'verify.sh'
        self.script.write_text(source)
        self.hook = self.base / 'opt/root-https/renew-hook'
        certbot = self.base / 'opt/root-https/certbot-venv/bin/certbot'
        for path in [self.hook, certbot] + [self.bin / name for name in
                     ('nginx', 'systemctl', 'openssl', 'flock', 'timeout')]:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(COMMAND)
            path.chmod(0o755)
        (self.base / 'run').mkdir()
        (self.hook.parent / 'managed-ip').write_text('8.8.8.8\n')
        cert = self.base / 'etc/letsencrypt/live/8.8.8.8/fullchain.pem'
        cert.parent.mkdir(parents=True)
        cert.touch()
        records = self.base / 'etc/letsencrypt/renewal'
        records.mkdir(parents=True)
        (records / '8.8.8.8.conf').write_text(f'cert = {cert}\n')

    def run_check(self, **env):
        return subprocess.run(['bash', str(self.script)], env=dict(self.env, **env),
                              capture_output=True, text=True)

    def assert_failed(self, result):
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn(SUCCESS, result.stdout + result.stderr)

    def test_success_runs_staging_and_hooks_before_success(self):
        result = self.run_check()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(SUCCESS, result.stdout)
        calls = (self.base / 'calls').read_text()
        self.assertIn('--dry-run', calls)
        self.assertIn('--run-deploy-hooks', calls)
        self.assertIn('renew-hook restore', calls)
        self.assertFalse((self.hook.parent / 'stopped').exists())

    def test_certbot_failure_restores_nginx(self):
        self.assert_failed(self.run_check(CERTBOT_RC='1'))
        self.assertFalse((self.hook.parent / 'stopped').exists())
        self.assertIn('renew-hook restore', (self.base / 'calls').read_text())

    def test_timeout_restores_nginx(self):
        result = self.run_check(TIMEOUT_RC='124')
        self.assert_failed(result)
        self.assertEqual(result.returncode, 124)
        self.assertFalse((self.hook.parent / 'stopped').exists())

    def test_failed_recovery_never_reports_success(self):
        self.assert_failed(self.run_check(RESTORE_RC='1'))

    def test_hook_failure_cannot_be_hidden_by_certbot_success(self):
        self.assert_failed(self.run_check(HOOK_FAILURE='1'))

    def test_inactive_timer_prevents_dry_run(self):
        self.assert_failed(self.run_check(TIMER_RC='1'))
        self.assertNotIn('certbot renew', (self.base / 'calls').read_text())

    def test_wrong_ip_prevents_dry_run(self):
        self.assert_failed(self.run_check(SAN_IP='1.1.1.1'))
        self.assertNotIn('certbot renew', (self.base / 'calls').read_text())

    def test_lock_contention_leaves_services_untouched(self):
        self.assert_failed(self.run_check(LOCK_RC='1'))
        self.assertNotIn('systemctl', (self.base / 'calls').read_text())
        self.assertNotIn('renew-hook', (self.base / 'calls').read_text())

    def real_hook(self):
        source = (ROOT / 'repair.sh').read_text().split("<<'HOOK'\n", 1)[1].split('\nHOOK\n', 1)[0]
        source = source.replace('/run/', str(self.base / 'run') + '/')
        hook = self.base / 'real-hook'
        hook.write_text(source)
        hook.chmod(0o755)
        return hook

    def test_generated_hook_records_failure(self):
        failure_file = self.base / 'hook-failures'
        result = subprocess.run([str(self.real_hook()), 'pre'], capture_output=True,
                                env=dict(self.env, NGINX_RC='1',
                                         ROOT_HTTPS_HOOK_FAILURE_FILE=str(failure_file)))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('pre failed (1)', failure_file.read_text())

    def test_scheduled_run_skips_when_acceptance_owns_lock(self):
        result = subprocess.run([str(self.real_hook()), 'run', '/unused/certbot'],
                                capture_output=True, env=dict(self.env, LOCK_RC='1'))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('nginx', (self.base / 'calls').read_text())
        self.assertNotIn('systemctl', (self.base / 'calls').read_text())


if __name__ == '__main__':
    unittest.main()
