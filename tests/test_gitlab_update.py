"""Exercise the check helper without touching system packages or APT sources."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

HOOK = Path(__file__).resolve().parents[1] / 'overlay/usr/local/sbin/gitlab-update'
FINGERPRINT = 'F6403F6544A38863DAA0B6E03F01618A51312F3F'


class GitlabUpdateTests(unittest.TestCase):
    def check(self, installed, candidate, *, fingerprint=FINGERPRINT, source_ok=True, key_sha='a'*64):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bindir = root / 'bin'
            bindir.mkdir()
            source = root / 'source'
            source.write_text('installed_version=19.3.0-ce.0\n'
                              f'repository_key_fingerprint={FINGERPRINT}\n'
                              'repository_key_sha256=' + key_sha + '\n')
            keyring = root / 'gitlab-ce.gpg'
            source_list = root / 'gitlab-ce.list'
            source_line = f'deb [signed-by={keyring}] https://packages.gitlab.com/gitlab/gitlab-ce/debian/ trixie main'
            source_list.write_text((source_line if source_ok else 'deb https://untrusted.invalid trixie main') + '\n')
            commands = {
                'dpkg-query': '#!/bin/sh\nprintf "%s" "$TEST_INSTALLED"\n',
                'apt-cache': '#!/bin/sh\nprintf "  Candidate: %s\\n" "$TEST_CANDIDATE"\n',
                'gpg': '#!/bin/sh\nprintf "fpr:::::::::%s:\\n" "$TEST_FINGERPRINT"\n',
            }
            for name, content in commands.items():
                file = bindir / name
                file.write_text(content); file.chmod(0o755)
            helper = root / 'gitlab-update'
            helper.write_text(HOOK.read_text().replace('/usr/local/share/turnkey-gitlab/source', str(source))
                              .replace('/usr/share/keyrings/gitlab-ce.gpg', str(keyring))
                              .replace('/etc/apt/sources.list.d/gitlab-ce.list', str(source_list)))
            env = dict(os.environ, PATH=f'{bindir}:/usr/bin:/bin', TEST_INSTALLED=installed,
                       TEST_CANDIDATE=candidate, TEST_FINGERPRINT=fingerprint)
            return subprocess.run(['bash', str(helper), '--check'], env=env, capture_output=True, text=True, timeout=5)

    def test_current_version_after_upgrade(self):
        result = self.check('19.6.2-ce.0', '19.6.2-ce.0')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('installed=19.6.2-ce.0\n', result.stdout)
        self.assertIn('status=up-to-date\n', result.stdout)
        self.assertIn('upgrade_policy=follow-required-stops-before-apt-install\n', result.stdout)

    def test_newer_candidate_remains_supervised(self):
        result = self.check('19.6.2-ce.0', '19.6.10-ce.0')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('candidate=19.6.10-ce.0\n', result.stdout)
        self.assertIn('status=supervised-upgrade-available\n', result.stdout)

    def test_older_candidate_does_not_suggest_downgrade(self):
        result = self.check('19.6.2-ce.0', '19.5.9-ce.0')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('status=no-upgrade-available\n', result.stdout)
        self.assertNotIn('supervised-upgrade-available', result.stdout)

    def test_repository_trust_is_still_required(self):
        for options in ({'fingerprint': 'B'*40}, {'source_ok': False}, {'key_sha': 'invalid'}):
            with self.subTest(options=options):
                result = self.check('19.6.2-ce.0', '19.6.2-ce.0', **options)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn('status=', result.stdout)

    def test_invalid_candidate_fails(self):
        for candidate in ('(none)', '', 'not-a-version'):
            with self.subTest(candidate=candidate):
                result = self.check('19.6.2-ce.0', candidate)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn('status=', result.stdout)


if __name__ == '__main__':
    unittest.main()
