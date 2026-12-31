#!/usr/bin/env python3
"""Issue one GitHub JIT configuration from the operator account, never the CI host."""
import argparse
from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import subprocess
import sys


class AdmissionError(Exception):
    pass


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
    })


def claim(directory, name):
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    try:
        (directory / name).touch(mode=0o600, exist_ok=False)
    except FileExistsError:
        raise AdmissionError('Already attempted. Check the run and runner; never replay an uncertain start.') from None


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
    admission = authorize(github, repo, args.group, args.run, args.sha, args.target)
    request = admission.request
    print(json.dumps({'request': request, 'identity': admission.identity, 'start': args.start}),
          flush=True)
    if not args.start:
        return
    def receiver(operation):
        if args.target == 'laptop':
            return ['sudo', '-n', '/run/current-system/sw/bin/ci-laptop-receive', operation]
        return [Path(__file__).resolve().parents[2] / 'nodes/n9/n9.sh', 'runner-' + operation]

    subprocess.run(receiver('ready'), check=True, stdin=subprocess.DEVNULL, timeout=90)
    # Claim before POST. If even the reply is lost, a new attempt needs a new dispatch.
    state = Path(os.environ.get('XDG_STATE_HOME') or Path.home() / '.local/state')
    claim(state / 'tux.bd/runner', request['name'])
    result = github(f'orgs/{repo.split("/")[0]}/actions/runners/generate-jitconfig', request)
    require(result['runner']['name'] == request['name'], 'JIT response did not identify this runner.')
    print(f'Issued runner {result["runner"]["id"]}; reconcile in GitHub if delivery is interrupted.', flush=True)
    subprocess.run(receiver('start'), input=admission.identity + '\n' + result['encoded_jit_config'] + '\n',
                   text=True, check=True, timeout=120)


if __name__ == '__main__':
    try:
        main()
    except AdmissionError as exc:
        sys.exit(str(exc))
    except (OSError, KeyError, TypeError, ValueError, subprocess.SubprocessError):
        sys.exit('Admission or delivery failed. Check GitHub access, runner records and n9 status before a new dispatch.')
