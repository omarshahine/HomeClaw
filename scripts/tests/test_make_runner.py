"""Exercise Catalyst selection, lock ownership and pipeline failure status."""
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class MakeRunnerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='homeclaw-make-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        (self.root / 'scripts').mkdir()
        shutil.copy(ROOT / 'scripts/make.sh', self.root / 'scripts/make.sh')
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.tool('xcodegen', '#!/bin/bash\nexit 0\n')
        (self.root / 'node_modules').mkdir(exist_ok=True)
        self.tool('xcbeautify', '#!/bin/bash\ncat\n')
        self.tool('xcodebuild', '''#!/bin/bash
printf '%s\\n' "$*" >> "$CALLS"
echo 'error: injected build failure'
echo 'xcodebuild raw diagnostic'
while [[ $# -gt 0 ]]; do
  if [[ "$1" == -resultBundlePath && "${WRITE_RESULT:-0}" == 1 ]]; then
    shift
    mkdir -p "$1"
  fi
  shift
done
exit "${FAIL_BUILD:-0}"
''')
        self.tool('xcrun', '''#!/usr/bin/env python3
import json, os, sys
with open(os.environ['CALLS'], 'a') as f: f.write(' '.join(sys.argv[1:]) + '\\n')
if sys.argv[1] == 'xcresulttool':
    total = int(os.environ.get('TEST_COUNT', '1'))
    print(json.dumps(dict(totalTestCount=total, passedTests=total, failedTests=0, skippedTests=0, result='Passed')))
''')
        developer_dir = self.root / 'Xcode.app/Contents/Developer'
        developer_dir.mkdir(parents=True)
        self.env = dict(os.environ, PATH=f'{self.bin}:' + os.environ['PATH'],
                        XCBEAUTIFY=str(self.bin / 'xcbeautify'),
                        CALLS=str(self.root / 'calls'), DEVELOPER_DIR=str(developer_dir), ONLY='')

    def tool(self, name, content):
        path = self.bin / name
        path.write_text(content)
        path.chmod(0o755)

    def run_command(self, action, *args, **env):
        result = subprocess.run(['bash', 'scripts/make.sh', action, *args], cwd=self.root,
                                env=dict(self.env, **env), text=True, capture_output=True)
        calls = (self.root / 'calls').read_text() if (self.root / 'calls').exists() else ''
        return result, calls

    def test_build_uses_catalyst_without_simulator(self):
        result, calls = self.run_command('build')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('platform=macOS,variant=Mac Catalyst', calls)
        self.assertIn('-scheme HomeClaw -configuration Debug', calls)
        self.assertIn('CODE_SIGNING_ALLOWED=NO', calls)
        self.assertNotIn('simctl', calls)

    def test_failure_status_and_first_errors(self):
        result, calls = self.run_command('build', FAIL_BUILD='65')
        self.assertEqual(result.returncode, 65)
        self.assertIn('failed (exit 65)', result.stderr)
        self.assertIn('error: injected build failure', result.stderr)
        log = next((self.root / 'build/make').glob('*/xcodebuild.log'))
        self.assertIn('xcodebuild raw diagnostic', log.read_text())
        result, _ = self.run_command('build')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_build_failure_wins_over_formatter_failure(self):
        self.tool('xcbeautify', '#!/bin/bash\ncat\nexit 64\n')
        result, _ = self.run_command('build', FAIL_BUILD='65')
        self.assertEqual(result.returncode, 65)

    def test_formatter_failure_propagates(self):
        self.tool('xcbeautify', '#!/bin/bash\ncat\nexit 64\n')
        result, _ = self.run_command('build')
        self.assertEqual(result.returncode, 64)

    def test_zero_selected_tests_fail(self):
        result, _ = self.run_command('ui-test', ONLY='HomeClawUITests/OnboardingRegressionTests/missing', TEST_COUNT='0')
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('ui-test passed', result.stdout)

    def test_unit_and_isolated_ui_selection(self):
        result, calls = self.run_command('test')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('-only-testing:HomeClawTests', calls)
        selector = 'HomeClawUITests/OnboardingRegressionTests/testOneHomeSkipsSelection'
        result, calls = self.run_command('ui-test', ONLY=selector)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('-scheme HomeClawOnboardingTests -configuration DebugUI', calls)
        self.assertIn('-only-testing:' + selector, calls)
        self.assertIn('CODE_SIGN_STYLE=Manual', calls)

    def test_invalid_filter_rejected(self):
        result, calls = self.run_command('test', ONLY='HomeClawTests/Class/method')
        self.assertEqual(result.returncode, 2)
        self.assertEqual(calls, '')

    def test_empty_ui_method_rejected_before_running_xcode(self):
        result, calls = self.run_command('ui-test', ONLY='HomeClawUITests/OnboardingRegressionTests/')
        self.assertEqual(result.returncode, 2)
        self.assertIn('ONLY must be', result.stderr)
        self.assertEqual(calls, '')

    def test_invalid_developer_dir_rejected_before_running_xcode(self):
        missing = str(self.root / 'missing')
        for override in (dict(DEVELOPER_DIR=missing), dict(DEVELOPER_DIR='', XCODE_APP=missing)):
            with self.subTest(override=override):
                result, calls = self.run_command('build', **override)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('DEVELOPER_DIR does not exist', result.stderr)
                self.assertIn(missing, result.stderr)
                self.assertEqual(calls, '')

    def test_missing_or_empty_pin_has_actionable_error(self):
        for empty_pin in (False, True):
            with self.subTest(empty_pin=empty_pin):
                if empty_pin:
                    (self.root / '.xcode-version').write_text(' \n')
                result, calls = self.run_command('build', DEVELOPER_DIR='', XCODE_APP='')
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('.xcode-version is missing, unreadable, or empty', result.stderr)
                self.assertIn('set DEVELOPER_DIR', result.stderr)
                self.assertEqual(calls, '')

    def test_lock_is_private_with_a_permissive_umask(self):
        result = subprocess.run(['bash', 'scripts/make.sh', 'build'], cwd=self.root,
                                env=self.env, umask=0o022, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        mode = stat.S_IMODE((self.root / 'build/make.lock').stat().st_mode)
        self.assertEqual(mode, 0o600)

    def test_dead_owner_is_stale(self):
        (self.root / 'build').mkdir()
        (self.root / 'build/make.lock').write_text('99999999')
        result, _ = self.run_command('build')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_live_lock_reports_path(self):
        import fcntl
        (self.root / 'build').mkdir()
        path = self.root / 'build/make.lock'
        with path.open('w+') as lock:
            lock.write(str(os.getpid()))
            lock.flush()
            fcntl.flock(lock, fcntl.LOCK_EX)
            for args in ((), ('--lock-held',)):
                with self.subTest(args=args):
                    result, calls = self.run_command('build', *args)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(str(path), result.stderr)
                    self.assertEqual(calls, '')

    def test_killed_owner_releases_lock(self):
        import signal
        import time
        self.tool('xcodegen', '#!/usr/bin/env python3\nimport time\ntime.sleep(30)\n')
        process = subprocess.Popen(['bash', 'scripts/make.sh', 'build'], cwd=self.root,
                                   env=self.env, stdout=subprocess.DEVNULL,
                                   stderr=subprocess.DEVNULL, start_new_session=True)
        try:
            deadline = time.monotonic() + 5
            while not (self.root / 'build/make.lock').exists():
                if time.monotonic() > deadline:
                    self.fail('runner did not acquire lock')
                time.sleep(0.01)
            # Wait until the runner has entered the build pipeline.
            while not (self.root / 'calls').exists():
                if time.monotonic() > deadline:
                    self.fail('runner did not start toolchain')
                time.sleep(0.01)
            result, _ = self.run_command('build')
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('make.lock', result.stderr)
        finally:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()
        self.tool('xcodegen', '#!/bin/bash\nexit 0\n')
        result, _ = self.run_command('build')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_mktemp_failure_does_not_leave_owned_lock(self):
        self.tool('mktemp', '#!/bin/bash\nexit 73\n')
        result, _ = self.run_command('build')
        self.assertEqual(result.returncode, 73)
        (self.bin / 'mktemp').unlink()
        result, _ = self.run_command('build')
        self.assertEqual(result.returncode, 0, result.stderr)

if __name__ == '__main__':
    unittest.main()
