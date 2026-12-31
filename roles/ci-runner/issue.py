#!/usr/bin/env python3
"""Issue one GitHub JIT configuration from the operator account, never the CI host."""
import argparse
from dataclasses import dataclass
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import select
import signal
import subprocess
import sys
import time


ROOT = Path(__file__).resolve().parents[2]


class AdmissionError(Exception):
    pass


class Uncertain(Exception):
    """GitHub may have registered a runner, so nothing may be tried again."""


ENDINGS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)


def ignore_endings():
    for name in ENDINGS:
        signal.signal(name, signal.SIG_IGN)


def interrupted(*_):
    """Once. What follows stops the runner, takes a minute at most and must not
    be cut short by an impatient second one."""
    ignore_endings()
    print('Interrupted. Closing the connection; this can take a minute.', file=sys.stderr, flush=True)
    raise KeyboardInterrupt('Interrupted.')


def require(ok, message):
    if not ok:
        raise AdmissionError(message)


def github(path, body=None):
    command = ['gh', 'api', '--hostname', 'github.com', path]
    if body is not None:
        command.extend(['--method', 'POST', '--input', '-'])
    result = subprocess.run(command, input=json.dumps(body) if body else '', text=True,
                            capture_output=True, timeout=30, check=True)
    return json.loads(result.stdout)


@dataclass(frozen=True)
class Admission:
    identity: str
    request: dict
    jobs: str
    check: str


def authorize(get, repo, group, run_id, sha, target='n9'):
    require(re.fullmatch(r'[A-Za-z0-9-]+/[A-Za-z0-9_][A-Za-z0-9_.-]*', repo)
            and re.fullmatch('[a-f0-9]{40}', sha) and group > 0 and run_id > 0,
            'Expected OWNER/REPO, positive group and run IDs and the reviewed full SHA.')
    owner, project = repo.split('/')
    groups = f'orgs/{owner}/actions/runner-groups/{group}'
    policy = get(groups)
    require(policy['id'] == group and policy['visibility'] == 'selected'
            and policy['inherited'] is False and policy['allows_public_repositories'] is False,
            'Use an organization runner group limited to selected private repositories.')
    workflow = '.github/workflows/runner-pilot.yml'
    if policy['restricted_to_workflows'] is not False:
        # A direct dispatch needs a branch grant. SHA grants are for reusable workflows.
        require(policy['restricted_to_workflows'] is True and any(
            f'{repo}/{workflow}@{ref}' in policy['selected_workflows']
            for ref in ('refs/heads/main', 'main')),
            'Runner group does not allow this pilot workflow on main.')
    access = get(groups + '/repositories')
    require(access['total_count'] == len(access['repositories']) == 1,
            'The group must serve exactly one repository.')
    selected = access['repositories'][0]
    require(selected['full_name'] == repo and selected['private'] is True,
            'Runner group is not restricted to the requested private repository.')
    path = f'repos/{repo}/actions/runs/{run_id}'
    run = get(path)
    require(run['id'] == run_id and run['event'] == 'workflow_dispatch'
            and run['path'] == workflow
            and run['head_branch'] == 'main' and run['run_attempt'] == 1
            and run['status'] in ('queued', 'in_progress') and run['head_sha'] == sha
            and run['repository']['id'] == selected['id'] == run['head_repository']['id']
            and get(f'repos/{repo}/commits/main')['sha'] == sha,
            'Expected a fresh pilot dispatch at the reviewed main commit.')
    label, job_id = {'n9': (f'n9-{project.lower()}-pilot', 'arm'),
                     'laptop': ('tux-box-vm', 'laptop')}[target]
    jobs = get(path + '/attempts/1/jobs')
    # Reject incomplete pages rather than guessing which job GitHub would send.
    candidates = [job for job in jobs['jobs'] if any(item.lower() == label for item in job['labels'])]
    require(jobs['total_count'] == len(jobs['jobs']) and len(candidates) == 1,
            f'Expected exactly one {label} job in the dispatch.')
    job = candidates[0]
    require(job['name'] == job_id and job['status'] == 'queued' and job['labels'] == [label]
            and job['run_id'] == run_id and job['run_attempt'] == 1 and job['head_sha'] == sha,
            f'The {job_id} job is not queued for this dispatch.')
    # A matrix can reuse github.job. Only the selected check run may start.
    check = re.fullmatch(re.escape(f'https://api.github.com/repos/{repo}/check-runs/')
                         + r'([1-9][0-9]*)', job.get('check_run_url') or '')
    require(check is not None, 'Expected a check run in the selected repository.')
    identity = f'{repo} {selected["id"]} {run_id} {sha} {check[1]}'
    return Admission(identity, {
        'name': f'{target}-{selected["id"]}-{run_id}', 'runner_group_id': group,
        'labels': [label], 'work_folder': '_work',
    }, path + '/attempts/1/jobs', job['check_run_url'])


def pinned_version():
    return json.loads((ROOT / 'nodes/n9/host/runner-version.json').read_text())['version']


def outdated(get, version, now):
    """What to warn of, if anything. GitHub gives a runner no jobs once the next
    version has been out for 63 days, and sooner after a security update."""
    def number(name):
        return tuple(int(part) for part in name.split('.'))

    out = {number(release['tag_name'].removeprefix('v')): release
           for release in get('repos/actions/runner/releases?per_page=100')
           if not release['draft'] and not release['prerelease']}
    require(number(version) in out, f'GitHub lists no release {version} of its runner.')
    newer = [release for name, release in out.items() if name > number(version)]
    if not newer:
        return None
    first = min(newer, key=lambda release: release['published_at'])
    days = (now - datetime.fromisoformat(first['published_at'])).days
    said = (f'Runner {version} is getting too old: {first["tag_name"]} came out {days} days ago, and GitHub gives '
            f'older ones no jobs after 63. Update it as nodes/n9/README.md says.')
    require(days < 55, said)
    return said if days >= 30 else None


def given_to(get, admission):
    """The ID of the runner GitHub gave the approved job to, if any yet."""
    return next((job.get('runner_id') for job in get(admission.jobs)['jobs']
                 if job.get('check_run_url') == admission.check), None)


def claim(directory, name):
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    try:
        (directory / name).touch(mode=0o600, exist_ok=False)
    except FileExistsError:
        raise AdmissionError('Already attempted. Check the run and runner; never replay an uncertain start.') from None


def register(owner, request):
    result = github(f'orgs/{owner}/actions/runners/generate-jitconfig', request)
    require(result['runner']['name'] == request['name'], 'JIT response did not identify this runner.')
    print(f'Issued runner {result["runner"]["id"]}; reconcile in GitHub if delivery is interrupted.', flush=True)
    return result['runner']['id'], result['encoded_jit_config']


class Receiver:
    """nodes/n9/host/runner-receive.sh, at the other end of one connection. It
    holds n9's slot and a proven runner, and stops both if the connection ends
    before it was told that GitHub gave the runner its job."""

    alone = False  # n9 said that the job goes on without this connection

    def __init__(self):
        # A process group of its own, to end ssh and its tunnel together.
        self.process = subprocess.Popen([ROOT / 'nodes/n9/n9.sh', 'runner'],
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0,
                                        start_new_session=True)

    def __enter__(self):
        return self

    def ask(self, line, answer, seconds):
        """n9 says on stderr why it refuses."""
        deadline = time.monotonic() + seconds
        got = b''
        try:
            self.process.stdin.write(line.encode() + b'\n')
            while not got.endswith(b'\n'):
                left = max(0, deadline - time.monotonic())
                require(select.select([self.process.stdout], [], [], left)[0], f'n9 did not answer in {seconds} seconds.')
                data = self.process.stdout.read(100)
                require(data, 'n9 ended the connection.')
                got += data
        except BrokenPipeError:
            raise AdmissionError('n9 ended the connection.') from None
        require(got.decode() == answer + '\n', 'n9 gave an unexpected answer.')

    def leave(self):
        """How long the connection takes to close says nothing about the job."""
        self.ask('seen', 'alone', 15)
        self.alone = True

    def __exit__(self, *_):
        ignore_endings()
        self.process.stdin.close()
        try:
            self.process.wait(2 if self.alone else 30)  # n9 may take 20 to stop the runner
        except subprocess.TimeoutExpired:
            pass
        # Whatever is left could still deliver what was sent.
        try:
            os.killpg(self.process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        self.process.wait()
        self.process.stdout.close()


UNTOUCHED = 'Nothing was used up by this attempt.'
CLAIMED = 'This attempt did not ask GitHub for a runner, but the dispatch is used up. Use a new one.'
STOPPING = ('GitHub may have a runner for this dispatch. n9 stops its own within three minutes. '
            'Check the run, remove a leftover runner in GitHub, and use a new dispatch. Never repeat this one.')
RUNNING = ('GitHub gave the job to runner {}, but n9 did not confirm that it goes on. It may run for up to '
           '15 minutes. Look at it in GitHub before anything else. Never repeat this dispatch.')


def run_on_n9(admission, authorized, issue, claimed):
    for ending in ENDINGS:
        signal.signal(ending, interrupted)
    state = UNTOUCHED  # what is true should it end here
    try:
        with Receiver() as n9:
            n9.ask(admission.identity, 'ready', 120)
            deadline = time.monotonic() + 60  # until n9 gives up
            require(authorized() == admission, 'The dispatch has changed.')
            require(deadline - time.monotonic() > 30, 'GitHub answers too slowly.')
            state = CLAIMED
            claimed()
            n9.ask('claim', 'claimed', 10)
            state = STOPPING
            runner, registration = issue()
            n9.ask(registration, 'delivered', 15)
            deadline = time.monotonic() + 60
            while True:
                try:
                    if given_to(github, admission) == runner:
                        break
                except subprocess.SubprocessError:
                    pass  # one failed look says nothing about the job
                require(time.monotonic() < deadline, 'GitHub did not show the job on this runner in 60 seconds.')
                time.sleep(2)
            state = RUNNING.format(runner)
            n9.leave()
    except (Exception, KeyboardInterrupt) as exc:
        # A CalledProcessError names only the command, never the registration.
        why = f'{(str(exc) or type(exc).__name__).rstrip(".")}. {state}'
        raise (AdmissionError if state in (UNTOUCHED, CLAIMED) else Uncertain)(why) from None
    print(f'GitHub gave the job to runner {runner}. The outcome is in GitHub.')


def run_on_laptop(admission, issue, claimed):
    def receive(operation, **options):
        subprocess.run(['sudo', '-n', '/run/current-system/sw/bin/ci-laptop-receive', operation], check=True, **options)

    receive('ready', stdin=subprocess.DEVNULL, timeout=90)
    claimed()
    _, registration = issue()
    receive('start', input=admission.identity + '\n' + registration + '\n', text=True, timeout=120)


def main():
    parser = argparse.ArgumentParser(description=__doc__, epilog=(
        'Example: ./issue.py company/project 8 123456 0123456789abcdef0123456789abcdef01234567. '
        'Review the commit and the dry run first, then repeat with --start.'))
    parser.add_argument('repository', metavar='OWNER/REPO')
    parser.add_argument('group', type=int, help='organization runner group ID')
    parser.add_argument('run', type=int, help='queued manual pilot run ID')
    parser.add_argument('sha', help='full reviewed main SHA')
    parser.add_argument('--target', choices=['n9', 'laptop'], default='n9')
    parser.add_argument('--start', action='store_true', help='issue once to the selected host')
    args = parser.parse_args()
    repo = args.repository

    def authorized():
        return authorize(github, repo, args.group, args.run, args.sha, args.target)

    admission = authorized()
    warning = outdated(github, pinned_version(), datetime.now(timezone.utc))
    request = admission.request
    print(json.dumps({'request': request, 'identity': admission.identity, 'start': args.start}),
          flush=True)
    if warning:
        print(f'Warning: {warning}', file=sys.stderr, flush=True)
    if not args.start:
        return

    def issue():
        return register(repo.split('/')[0], request)

    # Claim before POST. If even the reply is lost, a new attempt needs a new dispatch.
    def claimed():
        state = Path(os.environ.get('XDG_STATE_HOME') or Path.home() / '.local/state')
        claim(state / 'tux.bd/runner', request['name'])

    if args.target == 'laptop':
        run_on_laptop(admission, issue, claimed)
    else:
        run_on_n9(admission, authorized, issue, claimed)


if __name__ == '__main__':
    try:
        main()
    except AdmissionError as exc:
        sys.exit(str(exc))
    except Uncertain as exc:
        print(f'Uncertain: {exc}', file=sys.stderr)
        sys.exit(3)
    except KeyboardInterrupt:
        sys.exit('Interrupted. Check GitHub and the runner before a new attempt.')
    except (OSError, KeyError, TypeError, ValueError, subprocess.SubprocessError):
        sys.exit('Admission or delivery failed. Check GitHub access, runner records and n9 status before a new dispatch.')
