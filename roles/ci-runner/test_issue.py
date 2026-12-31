import contextlib
from datetime import datetime, timedelta, timezone
import io
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import issue
from issue import AdmissionError, authorize, claim


class Admission(unittest.TestCase):
    def setUp(self):
        self.sha = 'a' * 40
        self.repo = 'company/project'
        self.group = {'id': 8, 'name': 'project-ci', 'visibility': 'selected',
                      'allows_public_repositories': False, 'inherited': False,
                      'restricted_to_workflows': False, 'selected_workflows': []}
        repo = {'full_name': self.repo, 'id': 27, 'private': True, 'visibility': 'private'}
        self.run = {'id': 15, 'event': 'workflow_dispatch', 'run_attempt': 1,
                    'path': '.github/workflows/runner-pilot.yml', 'head_branch': 'main',
                    'head_sha': self.sha, 'head_repository': repo, 'repository': repo,
                    'status': 'queued'}
        self.job = {'name': 'arm', 'status': 'queued', 'run_id': 15, 'run_attempt': 1,
                    'head_sha': self.sha, 'labels': ['n9-project-pilot'],
                    'check_run_url': 'https://api.github.com/repos/company/project/check-runs/171'}
        self.access = {'total_count': 1, 'repositories': [repo]}
        self.jobs = {'total_count': 1, 'jobs': [self.job]}
        self.responses = {
            'repos/company/project/commits/main': {'sha': self.sha},
            'orgs/company/actions/runner-groups/8': self.group,
            'orgs/company/actions/runner-groups/8/repositories': self.access,
            'repos/company/project/actions/runs/15': self.run,
            'repos/company/project/actions/runs/15/attempts/1/jobs': self.jobs,
        }

    def admit(self):
        return authorize(self.responses.__getitem__, self.repo, 8, 15, self.sha).request

    def test_lost_issue_reply_cannot_issue_again(self):
        with tempfile.TemporaryDirectory() as state:
            name = self.admit()['name']
            claim(Path(state), name)
            with self.assertRaises(AdmissionError):
                claim(Path(state), name)
            claim(Path(state), 'n9-27-16')

    def test_job_must_be_for_the_selected_host(self):
        self.job.update(name='laptop', labels=['tux-box-vm'])
        request = authorize(self.responses.__getitem__, self.repo, 8, 15, self.sha, 'laptop').request
        self.assertEqual(request['labels'], ['tux-box-vm'])
        with self.assertRaises(AdmissionError):
            self.admit()

    def test_only_the_requested_label_not_generic_self_hosted(self):
        request = self.admit()
        self.assertEqual(request['labels'], ['n9-project-pilot'])
        self.assertEqual(request['runner_group_id'], 8)
        self.assertEqual(request['name'], self.admit()['name'])
        self.assertIn('15', request['name'])

    def test_group_must_allow_the_pilot_at_this_ref(self):
        self.group['restricted_to_workflows'] = True
        workflow = f'{self.repo}/{self.run["path"]}@'
        for ref in ('refs/heads/topic', 'refs/tags/main', self.sha):
            self.group['selected_workflows'] = [workflow + ref]
            with self.subTest(ref=ref), self.assertRaises(AdmissionError):
                self.admit()
        for ref in ('refs/heads/main', 'main'):
            self.group['selected_workflows'] = [workflow + ref]
            self.assertEqual(self.admit()['runner_group_id'], 8)

    def test_another_matrix_job_can_match_the_same_label(self):
        sibling = {**self.job, 'name': 'other', 'labels': ['N9-Project-Pilot']}
        self.jobs.update(total_count=2, jobs=[self.job, sibling])
        with self.assertRaises(AdmissionError):
            self.admit()

    def test_reject_other_jobs_and_incomplete_lookups(self):
        for item, changes in [
            (self.group, {'allows_public_repositories': True}),
            (self.group, {'visibility': 'all'}), (self.group, {'inherited': True}),
            (self.access, {'total_count': 2}), (self.access, {'repositories': []}),
            (self.access['repositories'][0], {'private': False}),
            (self.run, {'repository': {**self.run['repository'], 'id': 36}}),
            (self.run, {'head_repository': {**self.run['repository'], 'id': 36}}),
            (self.run, {'event': 'pull_request_target'}), (self.run, {'head_branch': 'topic'}),
            (self.run, {'head_sha': 'b' * 40}), (self.run, {'run_attempt': 2}),
            (self.run, {'path': '.github/workflows/deploy.yml'}), (self.run, {'id': 23}),
            (self.responses['repos/company/project/commits/main'], {'sha': 'b' * 40}),
            (self.jobs, {'total_count': 2}), (self.job, {'labels': ['self-hosted']}),
            (self.job, {'check_run_url': None}),
            (self.job, {'check_run_url': 'https://api.github.com/repos/other/project/check-runs/171'}),
            (self.job, {'check_run_url': f'https://api.github.com/repos/{self.repo}/check-runs/0'}),
            (self.job, {'run_attempt': 2}), (self.job, {'status': 'in_progress'}),
            (self.job, {'name': 'deploy'}), (self.job, {'head_sha': 'b' * 40}),
        ]:
            with self.subTest(changes=changes):
                original = item.copy()
                item.update(changes)
                try:
                    with self.assertRaises(AdmissionError):
                        self.admit()
                finally:
                    item.clear()
                    item.update(original)

    def test_hook_refuses_cross_dispatch_even_at_identical_sha(self):
        hook = Path(__file__).parents[2] / 'nodes/n9/host/runner-check.sh'
        fields = dict(GITHUB_REPOSITORY=self.repo, GITHUB_REPOSITORY_ID='27',
                      GITHUB_REF='refs/heads/main', GITHUB_EVENT_NAME='workflow_dispatch',
                      GITHUB_RUN_ID='15', GITHUB_RUN_ATTEMPT='1', GITHUB_JOB='arm',
                      CI_CHECK_RUN_ID='171',
                      GITHUB_SHA=self.sha, GITHUB_WORKFLOW_SHA=self.sha,
                      GITHUB_WORKFLOW_REF=f'{self.repo}/{self.run["path"]}@refs/heads/main')
        admission = authorize(self.responses.__getitem__, self.repo, 8, 15, self.sha)
        def check(env, expected='arm'):
            return subprocess.run([shutil.which('bash'), str(hook), expected, '/dev/stdin'], env=env,
                                  input=admission.identity + '\n', text=True,
                                  capture_output=True).returncode
        self.assertEqual(check(fields), 0)
        self.assertNotEqual(check({**fields, 'CI_CHECK_RUN_ID': '172'}), 0)
        self.assertNotEqual(check(fields, 'laptop'), 0)
        self.assertEqual(check({**fields, 'GITHUB_JOB': 'laptop'}, 'laptop'), 0)
        for field in fields:
            with self.subTest(field=field):
                self.assertNotEqual(check({**fields, field: 'wrong'}), 0)
                self.assertNotEqual(check({k: v for k, v in fields.items() if k != field}), 0)

    def dry_run(self, days, *more):
        """What main says when the next runner version is this old."""
        def get(path, body=None):
            if path.startswith('repos/actions/runner/releases'):
                return releases(datetime.now(timezone.utc) - timedelta(days=days, minutes=1), issue.pinned_version())
            return self.responses[path]

        said = io.StringIO()
        with (mock.patch.object(issue, 'github', get), mock.patch.object(issue, 'run_on_n9') as started,
              mock.patch('sys.argv', ['issue.py', self.repo, '8', '15', self.sha, *more]),
              contextlib.redirect_stdout(said), contextlib.redirect_stderr(said)):
            try:
                issue.main()
            except AdmissionError as exc:
                return str(exc), False, started.called
        return said.getvalue(), True, started.called

    def test_every_run_looks_at_the_runners_age(self):
        said, went_on, _ = self.dry_run(29)
        self.assertTrue(went_on)
        self.assertNotIn('99.0.0', said)
        for more in ((), ('--start',)):
            with self.subTest(more=more):
                said, went_on, started = self.dry_run(30, *more)
                self.assertIn('99.0.0', said)
                self.assertEqual((went_on, started), (True, bool(more)))
                said, went_on, started = self.dry_run(55, *more)
                self.assertIn('99.0.0', said)
                self.assertEqual((went_on, started), (False, False))


def releases(newer, version='2.9.1'):
    """GitHub's list, newest first, where 99.0.0 is the first after `version`."""
    def one(name, when, **more):
        return {'tag_name': f'v{name}', 'published_at': f'{when:%Y-%m-%dT%H:%M:%SZ}', 'draft': False, 'prerelease': False, **more}
    day = timedelta(days=1)
    return [one('99.1.0', newer + 20 * day), one('99.0.0', newer), one('98.0.0', newer - 9 * day, prerelease=True),
            {**one('97.0.0', newer, draft=True), 'published_at': None}, one(version, newer - 40 * day), one('1.10.0', newer - 90 * day)]


class Age(unittest.TestCase):
    """GitHub gives a version no jobs 63 days after the next one came out."""
    now = datetime(2027, 3, 1, 12, tzinfo=timezone.utc)

    def look(self, listed, version='2.9.1'):
        return issue.outdated(lambda path: listed, version, self.now)

    def test_warns_from_day_30_and_refuses_from_day_55(self):
        second = timedelta(seconds=1)
        for days, warned in ((0, False), (30, True), (55, None)):
            with self.subTest(days=days):
                for age, expected in ((timedelta(days=days), warned), (timedelta(days=days) - second, {0: False, 30: False, 55: True}[days])):
                    listed = releases(self.now - age)
                    if expected is None:
                        with self.assertRaisesRegex(AdmissionError, '99.0.0.*55 days'):
                            self.look(listed)
                    else:
                        self.assertEqual(bool(self.look(listed)), expected, age)

    def test_the_newest_is_never_too_old(self):
        self.assertIsNone(self.look(releases(self.now - timedelta(days=400)), '99.1.0'))

    def test_versions_are_numbers(self):
        # 2.10 came after 2.9, though not in the alphabet.
        listed = releases(self.now - timedelta(days=40), '2.10.0')
        listed.append({**listed[-1], 'tag_name': 'v2.9.0'})
        self.assertIn('99.0.0', self.look(listed, '2.10.0'))
        self.assertIsNone(self.look(listed[-3:], '2.10.0'))

    def test_a_version_github_does_not_list_is_refused(self):
        for version in ('2.9.2', '98.0.0'):  # unknown, and not yet released
            with self.subTest(version), self.assertRaisesRegex(AdmissionError, version):
                self.look(releases(self.now), version)
