"""Stub-based regression tests for provision/verify-pool.sh.

Run: python3 -m unittest discover -s tests -v
The script under test runs verbatim; gh and systemctl are stubs on a temporary
PATH, and BASE_DIR, PERSONAL_BASE and the manifest live in a temp directory.
No network, no systemd and no real runner state are touched.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / 'provision/verify-pool.sh'
ORG = 'm0nklabs'
PERSONAL = 'm0nk111'
REPO = 'example-repo'
RUNNERS = [f'm0nklabs-runner-{n}' for n in range(1, 5)]
DOCUMENTED_LABELS = ('self-hosted', 'Linux', 'X64', 'org', 'gpu')

FAKE_GH = r'''#!__PYTHON__
import json
import os
import re
import subprocess
import sys


def load():
    with open(os.environ['FAKE_POOL_FIXTURE'], encoding='utf-8') as handle:
        return json.load(handle)


def main():
    args = sys.argv[1:]
    if args == ['api', '-i', '/user']:
        fixture = load()
        print('HTTP/2.0 200 OK')
        print('X-OAuth-Scopes: ' + fixture['scopes'])
        print()
        return 0
    if not args or args[0] != 'api':
        print('fake gh: unsupported arguments: ' + ' '.join(args), file=sys.stderr)
        return 2
    rest = args[1:]
    jq = None
    if '--jq' in rest:
        index = rest.index('--jq')
        jq = rest[index + 1]
        rest = rest[:index] + rest[index + 2:]
    rest = [arg for arg in rest if arg != '--paginate']
    if len(rest) != 1:
        print('fake gh: unsupported arguments: ' + ' '.join(args), file=sys.stderr)
        return 2
    path = rest[0]
    fixture = load()
    match = re.fullmatch(r'/orgs/([^/]+)/actions/runners', path)
    if match:
        runners = fixture['org_runners']
    else:
        match = re.fullmatch(r'/repos/([^/]+)/([^/]+)/actions/runners', path)
        if not match:
            print('fake gh: unsupported path: ' + path, file=sys.stderr)
            return 1
        runners = [{'name': name} for name in fixture['repo_runners'].get(match.group(2), [])]
    payload = json.dumps({'total_count': len(runners), 'runners': runners})
    if jq is None:
        print(payload)
        return 0
    return subprocess.run(['jq', '-r', jq], input=payload, text=True).returncode


sys.exit(main())
'''

FAKE_SYSTEMCTL = r'''#!__PYTHON__
import json
import os
import sys


def load():
    with open(os.environ['FAKE_POOL_FIXTURE'], encoding='utf-8') as handle:
        return json.load(handle)


def main():
    args = sys.argv[1:]
    if not args:
        return 2
    fixture = load()
    if args[0] == 'is-active':
        return 0 if args[-1] in fixture['active_units'] else 1
    if args[0] == 'list-unit-files':
        for unit in fixture['unit_files']:
            print(unit + ' enabled')
        return 0
    if args[0] == '--user' and 'list-timers' in args:
        for line in fixture['timers']:
            print(line)
        return 0
    print('fake systemctl: unsupported arguments: ' + ' '.join(args), file=sys.stderr)
    return 2


sys.exit(main())
'''


class VerifyPoolTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='verify-pool-test-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

        self.base = self.root / 'base'
        (self.base / 'provision').mkdir(parents=True)
        for n in range(1, 5):
            (self.base / f'actions-runner-{n}').mkdir()
        self.manifest = self.base / 'provision' / 'personal-runners.manifest'
        self.manifest.write_text('# fixture manifest\nexample-repo\n', encoding='utf-8')
        self.personal_base = self.root / 'personal'
        (self.personal_base / f'run-{REPO}').mkdir(parents=True)

        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.write_stub('gh', FAKE_GH)
        self.write_stub('systemctl', FAKE_SYSTEMCTL)

        self.fixture_path = self.root / 'fixture.json'
        self.write_fixture()

    def write_stub(self, name, source):
        path = self.bin / name
        path.write_text(source.replace('__PYTHON__', sys.executable), encoding='utf-8')
        path.chmod(0o755)

    def default_fixture(self):
        org_units = [f'actions.runner.{ORG}.m0nklabs-runner-{n}.service' for n in range(1, 5)]
        personal_unit = f'actions.runner.{PERSONAL}-{REPO}.{PERSONAL}-{REPO}-runner.service'
        return {
            'scopes': 'admin:org, repo, workflow',
            'org_runners': [
                {'name': name, 'status': 'online',
                 'labels': [{'name': label} for label in DOCUMENTED_LABELS]}
                for name in RUNNERS
            ],
            'repo_runners': {REPO: [f'{PERSONAL}-{REPO}-runner']},
            'active_units': org_units + [personal_unit],
            'unit_files': list(org_units),
            'timers': [
                'Mon 2026-12-31 08:00:00 UTC  59min  Mon 2026-12-31 07:00:00 UTC  7h ago  runner-gc.timer  runner-gc.service',
                'Mon 2026-12-31 08:15:00 UTC  1h     Mon 2026-12-31 07:15:00 UTC  45min   runner-gc-tools.timer  runner-gc-tools.service',
                'Mon 2026-12-31 08:30:00 UTC  1h     Mon 2026-12-31 08:30:00 UTC  1d      run-gc.timer  run-gc.service',
            ],
        }

    def write_fixture(self, data=None):
        self.fixture_path.write_text(
            json.dumps(data if data is not None else self.default_fixture()),
            encoding='utf-8',
        )

    def run_verify(self, *args):
        env = {
            **os.environ,
            'PATH': f'{self.bin}{os.pathsep}{os.environ["PATH"]}',
            'BASE_DIR': str(self.base),
            'PERSONAL_BASE': str(self.personal_base),
            'ORG': ORG,
            'PERSONAL': PERSONAL,
            'LC_ALL': 'C',
            'FAKE_POOL_FIXTURE': str(self.fixture_path),
        }
        return subprocess.run(
            ['bash', str(SCRIPT), *args], env=env, capture_output=True, text=True,
        )

    def test_documented_pool_passes(self):
        result = self.run_verify()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('RESULT: OK — pool in de gedocumenteerde staat', result.stdout)
        for name in RUNNERS:
            self.assertIn(f'  OK    {name}: online', result.stdout)
            for label in ('self-hosted', 'linux', 'gpu'):
                self.assertIn(f'  OK    {name}: heeft het {label}-label', result.stdout)
        self.assertIn(f'  OK    {REPO}: geregistreerd', result.stdout)
        self.assertIn(f'  OK    {REPO}: unit actief', result.stdout)
        self.assertNotIn('  FAIL  ', result.stdout)
        self.assertNotIn('  WARN  ', result.stdout)

        strict = self.run_verify('--strict')
        self.assertEqual(strict.returncode, 0, strict.stdout + strict.stderr)
        self.assertIn('RESULT: OK — pool in de gedocumenteerde staat', strict.stdout)

    def test_online_runner_missing_required_label_fails(self):
        for missing in ('gpu', 'self-hosted', 'Linux'):
            with self.subTest(missing=missing):
                data = self.default_fixture()
                runner = data['org_runners'][1]  # m0nklabs-runner-2 stays online
                runner['labels'] = [
                    label for label in runner['labels'] if label['name'] != missing
                ]
                self.write_fixture(data)
                result = self.run_verify()
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn('  OK    m0nklabs-runner-2: online', result.stdout)
                self.assertIn(
                    f"  FAIL  m0nklabs-runner-2: label '{missing.lower()}' ONTBREEKT",
                    result.stdout,
                )
                self.assertIn('RESULT: FAIL', result.stdout)

    def test_missing_manifest_warns(self):
        self.manifest.unlink()
        result = self.run_verify()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(
            f'  WARN  manifest ontbreekt of is niet leesbaar ({self.manifest})',
            result.stdout,
        )
        self.assertIn('RESULT: OK met 1 waarschuwing(en)', result.stdout)
        self.assertNotIn(f'{REPO}: geregistreerd', result.stdout)
        self.assertNotIn('RESULT: OK — pool in de gedocumenteerde staat', result.stdout)

        strict = self.run_verify('--strict')
        self.assertEqual(strict.returncode, 1, strict.stdout + strict.stderr)
        self.assertIn('RESULT: FAIL — 1 waarschuwing(en) en --strict staat aan', strict.stdout)

    @unittest.skipIf(os.geteuid() == 0, 'root can read a mode 000 file')
    def test_unreadable_manifest_warns(self):
        self.assertTrue(self.manifest.exists())
        self.addCleanup(self.manifest.chmod, 0o600)
        self.manifest.chmod(0)
        result = self.run_verify()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(
            f'  WARN  manifest ontbreekt of is niet leesbaar ({self.manifest})',
            result.stdout,
        )
        self.assertIn('RESULT: OK met 1 waarschuwing(en)', result.stdout)
        self.assertNotIn(f'{REPO}: geregistreerd', result.stdout)
        self.assertNotIn('RESULT: OK — pool in de gedocumenteerde staat', result.stdout)

        strict = self.run_verify('--strict')
        self.assertEqual(strict.returncode, 1, strict.stdout + strict.stderr)
        self.assertIn('RESULT: FAIL — 1 waarschuwing(en) en --strict staat aan', strict.stdout)


if __name__ == '__main__':
    unittest.main()
