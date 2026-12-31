"""What the operator is told when the connection to n9 or the operator gives up.

issue.py itself, with stand-ins for `gh` and for n9.sh, the connection."""
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

HERE = Path(__file__).resolve().parent
SHA = 'a' * 40

GH = r'''#!/usr/bin/env python3
import json, os, sys
path, state = sys.argv[4], os.environ['STATE']
repo = {'full_name': 'company/project', 'id': 27, 'private': True}
group = 'orgs/company/actions/runner-groups/8'
run = 'repos/company/project/actions/runs/15'
given = os.path.exists(state + '/delivered')
if path.endswith('generate-jitconfig'):
    name = json.load(sys.stdin)['name']
    open(state + '/asked', 'w').close()
    print(json.dumps({'runner': {'id': 5, 'name': name}, 'encoded_jit_config': 'c3ludGhldGlj'}))
    sys.exit()
version = json.load(open(state + '/nodes/n9/host/runner-version.json'))['version']
print(json.dumps({
    'repos/actions/runner/releases?per_page=100': [
        {'tag_name': 'v' + version, 'published_at': '2026-12-16T14:41:58Z', 'draft': False, 'prerelease': False}],
    group: {'id': 8, 'visibility': 'selected', 'inherited': False, 'allows_public_repositories': False,
            'restricted_to_workflows': False},
    group + '/repositories': {'total_count': 1, 'repositories': [repo]},
    'repos/company/project/commits/main': {'sha': 'a' * 40},
    run: {'id': 15, 'event': 'workflow_dispatch', 'run_attempt': 1, 'path': '.github/workflows/runner-pilot.yml',
          'head_branch': 'main', 'head_sha': 'a' * 40, 'status': 'queued', 'repository': repo, 'head_repository': repo},
    run + '/attempts/1/jobs': {'total_count': 1, 'jobs': [{
        'name': 'arm', 'status': 'in_progress' if given else 'queued', 'run_id': 15, 'run_attempt': 1, 'head_sha': 'a' * 40,
        'labels': ['n9-project-pilot'], 'runner_id': 5 if given and os.environ['N9'] != 'unseen' else None,
        'check_run_url': 'https://api.github.com/repos/company/project/check-runs/171'}]},
}[path]))
'''

# Answers as runner-receive.sh does, up to the point its name says.
N9 = r'''#!/usr/bin/env bash
echo $$ > "$STATE/connection"
sleep 300 & # the tunnel below ssh
read -r _identity
[[ $N9 != proving ]] || { touch "$STATE/proving"; cat > /dev/null; exit 1; }
echo ready
read -r _claim
[[ $N9 != unclaimed ]] || exit 1
echo claimed
read -r _registration
touch "$STATE/delivered"
echo delivered
if [[ $N9 == unseen ]]; then cat > /dev/null; sleep 3; exit 1; fi
read -r word
[[ $word == seen ]] || exit 1
if [[ $N9 == silent ]]; then touch "$STATE/seen"; cat > /dev/null; exit; fi
[[ $N9 == unconfirmed ]] || echo alone
[[ $N9 == prompt ]] || sleep 300
'''


class Operator:
    def __init__(self, n9):
        self.dir = Path(tempfile.mkdtemp())
        for path, text in (('bin/gh', GH), ('nodes/n9/n9.sh', N9)):
            file = self.dir / path
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text(text)
            file.chmod(0o755)
        (self.dir / 'roles/ci-runner').mkdir(parents=True)
        shutil.copy(HERE / 'issue.py', self.dir / 'roles/ci-runner')
        (self.dir / 'nodes/n9/host').mkdir()
        shutil.copy(HERE.parents[1] / 'nodes/n9/host/runner-version.json', self.dir / 'nodes/n9/host')
        self.process = subprocess.Popen(
            [sys.executable, '-B', self.dir / 'roles/ci-runner/issue.py', 'company/project', '8', '15', SHA, '--start'],
            env={**os.environ, 'PATH': f'{self.dir}/bin:{os.environ["PATH"]}', 'STATE': str(self.dir), 'N9': n9,
                 'XDG_STATE_HOME': str(self.dir)},
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)

    def wait_for(self, name):
        deadline = time.monotonic() + 30
        while not (self.dir / name).exists():
            assert self.process.poll() is None and time.monotonic() < deadline, f'never {name}'
            time.sleep(0.05)

    def end(self):
        """The exit status, what was said, and what is left of the connection."""
        status = self.process.wait(90)
        group = int((self.dir / 'connection').read_text())
        try:
            os.killpg(group, 0)
            left = True
            os.killpg(group, signal.SIGKILL)
        except ProcessLookupError:
            left = False
        said = self.process.communicate()[0]
        shutil.rmtree(self.dir)
        return status, said, left


class Handover(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # At once, as most of them only wait.
        cls.operators = {n9: Operator(n9) for n9 in ('prompt', 'slow', 'unconfirmed', 'unclaimed', 'proving', 'unseen', 'silent')}
        for n9, reached in (('proving', 'proving'), ('unseen', 'delivered'), ('silent', 'seen')):
            cls.operators[n9].wait_for(reached)
            time.sleep(0.5)
            for _ in range(3):  # an impatient operator
                cls.operators[n9].process.send_signal(signal.SIGINT)
                time.sleep(0.3)
        cls.ends = {n9: operator.end() for n9, operator in cls.operators.items()}

    def ended(self, n9):
        status, said, left = self.ends[n9]
        self.assertFalse(left, 'a connection outlived the operator\'s tool')
        self.assertNotIn('Traceback', said)
        return status, said

    def test_the_job_goes_on(self):
        for n9 in ('prompt', 'slow'):  # to close; the job goes on all the same
            with self.subTest(n9):
                status, said = self.ended(n9)
                self.assertEqual(status, 0, said)
                self.assertIn('GitHub gave the job to runner 5', said)

    def test_without_n9s_word_the_job_may_go_on(self):
        status, said = self.ended('unconfirmed')
        self.assertEqual(status, 3, said)
        self.assertIn('Uncertain', said)
        self.assertIn('15 minutes', said)
        self.assertNotIn('n9 stops', said)

    def test_a_claim_is_used_up_even_if_github_was_never_asked(self):
        status, said = self.ended('unclaimed')
        self.assertEqual(status, 1, said)
        self.assertIn('used up', said)
        self.assertNotIn('Nothing was used up', said)

    def test_interrupted_before_the_claim(self):
        status, said = self.ended('proving')
        self.assertEqual(status, 1, said)
        self.assertIn('Interrupted. Nothing was used up', said)

    def test_interrupted_again_after_github_was_asked(self):
        status, said = self.ended('unseen')
        self.assertEqual(status, 3, said)
        self.assertIn('Uncertain: Interrupted. GitHub may have', said)
        self.assertIn('n9 stops', said)

    def test_interrupted_when_the_job_may_go_on(self):
        status, said = self.ended('silent')
        self.assertEqual(status, 3, said)
        self.assertIn('Uncertain: Interrupted. GitHub gave the job to runner 5', said)
        self.assertNotRegex(said, 'stop')


if __name__ == '__main__':
    unittest.main()
