"""Dictate native Verify runner.

The project-checks workflow copies this file and policy.json from the PR base
commit and runs them against the PR head checkout. Only the plan files under
.forit-build/pr-checks/ on the base are executed, so a pull request cannot
change what its own required check runs.

A plan file is a small subset of the workflow syntax:

    name: ...
    on:
      pull_request:
    jobs:
      <id>:
        runs-on: ...          # informational; Verify already runs on the pool
        timeout-minutes: N    # 1..120, default 15
        steps:
          - name: ...
            run: <bash>

Any other key (uses, env, with, shell, if, ...) is refused.
"""
import json
import os
from pathlib import Path
import pwd
import re
import subprocess
import sys

import yaml

RAIL = Path(__file__).resolve().parent
PLAN_DIR = '.forit-build/pr-checks/'
SHA = re.compile(r'[0-9a-f]{40}')
SECRETS = ('FORGEJO_TOKEN', 'GITHUB_TOKEN', 'ACTIONS_RUNTIME_TOKEN', 'ACTIONS_ID_TOKEN_REQUEST_TOKEN',
           'NODE_AUTH_TOKEN', 'NPM_TOKEN')
PLAN_KEYS = {'name', 'on', 'jobs'}
JOB_KEYS = {'runs-on', 'timeout-minutes', 'steps'}
STEP_KEYS = {'name', 'run'}
DEFAULT_MINUTES, MAX_MINUTES = 15, 120


class PlanError(ValueError):
    pass


def git(root, *args):
    return subprocess.run(['git', *args], cwd=root, check=True, capture_output=True, text=True,
                          stdin=subprocess.DEVNULL, timeout=120).stdout


def plan_files(root, revision):
    """Regular .yml/.yaml blobs directly under PLAN_DIR at REVISION."""
    files = []
    for entry in git(root, 'ls-tree', '-z', revision, '--', PLAN_DIR).split('\0'):
        if not entry:
            continue
        meta, path = entry.split('\t', 1)
        mode, kind, _ = meta.split()
        if not path.endswith(('.yml', '.yaml')):
            continue
        if kind != 'blob' or mode != '100644':
            raise PlanError(f'{path} must be a regular file')
        files.append(path)
    return sorted(files)


def load_plan(root, revision):
    """Return [(file, job, minutes, [(name, run), ...]), ...] for REVISION."""
    jobs = []
    for path in plan_files(root, revision):
        document = yaml.safe_load(git(root, 'show', f'{revision}:{path}'))
        # YAML 1.1 reads a bare `on:` key as True.
        if isinstance(document, dict) and True in document:
            document['on'] = document.pop(True)
        if not isinstance(document, dict) or document.keys() - PLAN_KEYS or not isinstance(document.get('jobs'), dict):
            raise PlanError(f'{path}: expected only name, on and jobs')
        for job_id, job in document['jobs'].items():
            if not isinstance(job, dict) or job.keys() - JOB_KEYS or not isinstance(job.get('steps'), list):
                raise PlanError(f'{path} job {job_id}: expected only runs-on, timeout-minutes and steps')
            minutes = job.get('timeout-minutes', DEFAULT_MINUTES)
            if type(minutes) is not int or not 1 <= minutes <= MAX_MINUTES:
                raise PlanError(f'{path} job {job_id}: timeout-minutes must be 1..{MAX_MINUTES}')
            steps = []
            for index, step in enumerate(job['steps'], 1):
                if (not isinstance(step, dict) or step.keys() - STEP_KEYS
                        or not isinstance(step.get('run'), str) or not step['run'].strip()):
                    raise PlanError(f'{path} job {job_id} step {index}: expected only name and a run command')
                steps.append((str(step.get('name') or f'step {index}'), step['run']))
            if not steps:
                raise PlanError(f'{path} job {job_id}: no steps')
            jobs.append((path, str(job_id), minutes, steps))
    return jobs


def step_keys(jobs):
    return {(path, job, name, run) for path, job, _, steps in jobs for name, run in steps}


def require_carried_plan(root, base, head, base_jobs):
    """A PR may add plan steps, but every base step must still be in the plan it leaves."""
    if plan_files(root, base) == plan_files(root, head) and not git(
            root, 'diff', '--name-only', base, head, '--', PLAN_DIR).strip():
        return
    try:
        head_jobs = load_plan(root, head)
    except (PlanError, yaml.YAMLError) as error:
        raise PlanError(f'This PR changes the check plan and the plan it leaves cannot be read: {error}') from error
    missing = step_keys(base_jobs) - step_keys(head_jobs)
    if missing:
        names = '; '.join(f'{path} {job}: {name}' for path, job, name, _ in sorted(missing))
        raise PlanError(f'This PR removes or edits required check steps: {names}. '
                        'Land plan reductions separately from code changes.')
    print('This PR changes the check plan. The base plan runs now; the new plan applies after merge.', flush=True)


def drop_root(root):
    if os.getuid() != 0:
        return
    user = pwd.getpwnam('ghrunner')
    subprocess.run(['chown', '-hR', '--', f'{user.pw_uid}:{user.pw_gid}', str(root)], check=True)
    temp = Path(os.environ['RUNNER_TEMP'])
    for directory in (RAIL, temp):
        directory.chmod(directory.stat().st_mode | 0o005)
    os.environ.update(HOME=user.pw_dir, USER=user.pw_name, LOGNAME=user.pw_name)
    os.initgroups(user.pw_name, user.pw_gid)
    os.setgid(user.pw_gid)
    os.setuid(user.pw_uid)


def run_jobs(root, jobs):
    failed = []
    for path, job, minutes, steps in jobs:
        print(f'::group::{path} {job}', flush=True)
        for name, command in steps:
            print(f'--- {name}', flush=True)
            try:
                result = subprocess.run(['bash', '--noprofile', '--norc', '-eo', 'pipefail', '-c', command],
                                        cwd=root, stdin=subprocess.DEVNULL, timeout=minutes * 60)
                code = result.returncode
            except subprocess.TimeoutExpired:
                code = 'timeout'
            if code != 0:
                failed.append(f'{path} {job}: {name} ({code})')
                break
        print('::endgroup::', flush=True)
    return failed


def main():
    policy = json.loads((RAIL / 'policy.json').read_text())
    repo, branch = policy['repo'], policy['branch']
    pr = json.loads(Path(os.environ['FORGEJO_EVENT_PATH']).read_text())['pull_request']
    base, head = pr['base']['sha'], pr['head']['sha']
    root = Path.cwd()
    if (os.environ.get('FORGEJO_EVENT_NAME') != 'pull_request_target' or os.environ.get('FORGEJO_REPOSITORY') != repo
            or pr.get('flow') != 0 or pr['base']['ref'] != branch
            or any(pr[side]['repo']['full_name'] != repo for side in ('base', 'head'))
            or not all(SHA.fullmatch(s) for s in (base, head))
            or os.environ.get('FORGEJO_SHA') != base or git(root, 'rev-parse', 'HEAD').strip() != head):
        raise PlanError('Expected an exact same-repository branch PR on the default branch')
    for name in SECRETS:
        os.environ.pop(name, None)
    if git(root, 'merge-base', base, head).strip() != base:
        raise PlanError('Update the PR from the current default branch')
    jobs = load_plan(root, base)
    if not jobs:
        raise PlanError(f'No check plan under {PLAN_DIR} on the base commit')
    require_carried_plan(root, base, head, jobs)
    print(f'Running {sum(len(s) for *_, s in jobs)} steps for {repo} {head} against {base}', flush=True)
    drop_root(root)
    failed = run_jobs(root, jobs)
    if failed:
        print('Failed: ' + '; '.join(failed), flush=True)
        sys.exit(1)
    print('All checks passed', flush=True)


if __name__ == '__main__':
    try:
        main()
    except PlanError as error:
        print(f'Verify refused: {error}', file=sys.stderr, flush=True)
        sys.exit(2)
