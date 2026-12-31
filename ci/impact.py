"""Plan, execute and account for validation. Only plan and collect read Actions."""
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import nullcontext
from datetime import datetime, timezone
from pathlib import Path

LANES = {'core': ('core', 'launch', 'bundle'),
         'adapters': ('adapters', 'scanner', 'cli', 'version', 'updater'),
         'ui': ('ui', 'dmg', 'sign', 'publish', 'voiceover')}
UNITS = tuple(u for lane in LANES.values() for u in lane)
TARGETS = {k: 'DoorayBoard' + ('UI' if k == 'ui' else k.title()) + 'Tests' for k in LANES}
ENV = os.environ


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def fresh(stamp, now):
    completed = datetime.strptime(stamp, '%Y-%m-%dT%H:%M:%SZ').replace(tzinfo=timezone.utc)
    return 0 <= now - completed.timestamp() < 86400


def history(runs, current_id):
    ordered = sorted((r for r in runs if r['id'] != current_id),
                     key=lambda r: r['run_number'], reverse=True)
    pushes = [r for r in ordered if r['event'] == 'push']
    require(pushes, 'no previous main push')
    latest = pushes[0]
    manual = [r for r in ordered if r['event'] in ('schedule', 'workflow_dispatch')]
    for run in [latest] + manual:
        if run['run_number'] >= latest['run_number']:
            require(run['status'] == 'completed' and run['conclusion'] == 'success',
                    'intervening incomplete or unsuccessful validation')
    return latest, manual


def select(current, keys, make_dmg, now, previous=None, origins=None, delta=None, enabled=False,
           reason='full validation required'):
    compare = current['mode'] == 'compare'
    plan = dict(current, base_sha=None, policy=keys['policy'], package_input=keys['package'], units={},
                package='universal' if make_dmg else 'native')
    if compare:
        plan['candidate_units'] = []
    candidates = {}
    if previous and previous['policy'] == keys['policy'] and (enabled or compare):
        changed, package, docs = delta
        plan['base_sha'] = previous['sha']
        for unit, origin in origins.items():
            if (unit not in changed and previous['units'][unit]['input'] == keys[unit]
                    and fresh(origin['completed_at'], now)):
                candidates[unit] = origin
        if compare:
            plan['candidate_units'] = sorted(candidates)
        elif docs and (not previous['full'] or len(candidates) != len(UNITS)):
            candidates.clear()
        elif not package and candidates:
            plan['package'] = 'not-needed'
        reason = 'input changed or proof unavailable'
    only_docs = (not compare and len(candidates) == len(UNITS) and docs and not package
                 and previous['full'])
    if only_docs:
        plan['valid_until'] = min(datetime.strptime(o['completed_at'], '%Y-%m-%dT%H:%M:%SZ')
                                  .replace(tzinfo=timezone.utc).timestamp() for o in candidates.values()) + 86400
    for unit in UNITS:
        origin = None
        decision, why = 'run', reason
        if only_docs:
            decision, why = 'unaffected', 'documentation only'
        elif compare:
            why = 'compare candidate' if unit in candidates else 'compare full'
        elif unit in candidates:
            decision, why, origin = 'reuse', 'identical verified inputs', candidates[unit]
        plan['units'][unit] = dict(input=keys[unit], decision=decision, reason=why, origin=origin)
    return plan


def documents_only(plan):
    return all(r['decision'] == 'unaffected' for r in plan['units'].values())


def identity():
    sha = ENV['VALIDATION_SHA']
    mode = ENV['VALIDATION_MODE']
    require(mode in ('auto', 'compare', 'full') and re.fullmatch('[0-9a-f]{40}', sha), 'bad request')
    require(subprocess.check_output(['git', 'rev-parse', 'HEAD']).decode().strip() == sha, 'wrong checkout')
    return dict(schema=1, sha=sha, run_id=int(ENV['GITHUB_RUN_ID']),
                attempt=int(ENV['GITHUB_RUN_ATTEMPT']), mode=mode)


def runs_for(query):
    import trust
    runs = []
    for page in range(1, 11):
        data = trust.api(f"repos/{ENV['GITHUB_REPOSITORY']}/actions/workflows/ci.yml/runs?{query}&per_page=100&page={page}")
        runs.extend(data['workflow_runs'])
        if len(runs) == data['total_count']:
            require(len({r['id'] for r in runs}) == len(runs), 'inconsistent pagination')
            return runs
    raise ValueError('incomplete run history')


def ancestor(base, head):
    require(re.fullmatch('[0-9a-f]{40}', base) and re.fullmatch('[0-9a-f]{40}', head), 'bad SHA')
    subprocess.run(['git', 'merge-base', '--is-ancestor', base, head], check=True)


def previous_run(current, keys, event, payload, now):
    import inputs
    import trust
    sha, rid = current['sha'], current['run_id']
    require(event in ('push', 'pull_request', 'workflow_dispatch', 'schedule'), 'unsupported event')
    if event == 'push':
        require(payload.get('forced') is False and not payload.get('created') and payload['after'] == sha
                and payload['ref'] == 'refs/heads/main' and payload['before'] != '0' * 40, 'unsafe push')
    if event == 'pull_request':
        pr = payload['pull_request']
        require(pr['base']['ref'] == 'main', 'unknown base')
        head = pr['head']['sha']
        ancestor(head, sha)
        for run in runs_for('event=pull_request&head_sha=' + head):
            require(run['id'] == rid or run['conclusion'] == 'success', 'previous PR failure')
    with ThreadPoolExecutor(max_workers=3) as pool:
        pushes, scheduled, dispatched = pool.map(runs_for, ('branch=main&event=' + kind for kind in
                                                          ('push', 'schedule', 'workflow_dispatch')))
    other = scheduled + dispatched
    latest, manual = history(pushes + other, rid)
    base = latest['head_sha']
    ancestor(base, sha)
    if event == 'push':
        require(base == payload['before'], 'missing previous push')
    if event == 'pull_request':
        ancestor(base, pr['base']['sha'])
    require(fresh(latest['updated_at'], now), 'expired push')
    evidence = trust.Evidence(ENV['GITHUB_REPOSITORY'], int(ENV['REPO_ID']), now)

    def push_proof():
        previous = evidence.read(latest)
        require(previous['policy'] == keys['policy'], 'policy changed')
        return previous, evidence.origins(previous)

    if current['mode'] == 'compare':
        previous, origins = push_proof()
    else:
        # Manual runs and push origins are disjoint. Never share a mutable
        # evidence cache across the two readers.
        comparisons = trust.Evidence(ENV['GITHUB_REPOSITORY'], int(ENV['REPO_ID']), now)
        with ThreadPoolExecutor(max_workers=1) as pool:
            pending = pool.submit(push_proof)
            for run in manual:
                require(run['conclusion'] == 'success' and fresh(run['updated_at'], now), 'comparison unavailable')
                record = comparisons.read(run, events=('workflow_dispatch', 'schedule'))
                if record['mode'] == 'compare':
                    require(record['full'] and record['policy'] == keys['policy'] and record['candidate_units'],
                            'unproven comparison')
                    ancestor(record['sha'], sha)
                    break
            else:
                raise ValueError('missing comparison')
            previous, origins = pending.result()
    for source in {o['sha'] for o in origins.values()}:
        ancestor(source, base)
    changed, package, docs = inputs.changes(base, sha)
    if not package:
        require(inputs.snapshot(base)['package'] == keys['package'], 'package inputs changed')
    return previous, origins, (changed, package, docs)


def make_plan():
    import inputs
    current = identity()
    keys = inputs.snapshot(current['sha'])
    require(set(keys) == set(UNITS) | {'policy', 'package'}, 'policy mismatch')
    require(ENV['MAKE_DMG'] in ('true', 'false'), 'invalid package mode')
    now = time.time()
    args = current, keys, ENV['MAKE_DMG'] == 'true', now
    if current['mode'] == 'full' or current['attempt'] != 1:
        return select(*args)
    try:
        payload = json.loads(Path(ENV['GITHUB_EVENT_PATH']).read_text())
        previous, origins, delta = previous_run(current, keys, ENV['GITHUB_EVENT_NAME'], payload, now)
    except (ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError, inputs.PolicyError) as error:
        print('Full validation: evidence unavailable (' + type(error).__name__ + ')')
        return select(*args, reason='missing or invalid evidence')
    plan = select(*args, previous, origins, delta, True)
    if current['mode'] == 'compare':
        original = inputs.snapshot(previous['sha'])
        for unit in plan['candidate_units']:
            require(unit not in delta[0] and original[unit] == keys[unit], 'changed comparison candidate')
    return plan


def lane_runs(plan, lane, environment, now):
    selected = []
    for unit in LANES[lane]:
        row = plan['units'][unit]
        if (row['decision'] != 'reuse' or row['origin']['environment'] != environment
                or not fresh(row['origin']['completed_at'], now)):
            selected.append(unit)
    return selected


def compact_route(plan):
    if (plan['mode'] != 'auto' or plan['attempt'] != 1 or plan['package'] != 'not-needed'
            or not plan['base_sha'] or set(plan['units']) != set(UNITS)):
        return ''
    if documents_only(plan):
        return 'docs'
    if all(row['decision'] == ('run' if unit == 'version' else 'reuse')
           for unit, row in plan['units'].items()):
        images = {row['origin']['environment'] for row in plan['units'].values() if row['decision'] == 'reuse'}
        if len(images) == 1:
            return 'version'
    return ''


def checks():
    import inputs
    commands = (['./test-docs.sh'], ['./test-checks.sh', 'lint'], ['./test-checks.sh', 'invariants'],
                [sys.executable, '-m', 'unittest', 'discover', '-s', 'ci', '-p', 'test_*.py'])
    env = ENV.copy()
    for name in ('GH_TOKEN', 'GITHUB_TOKEN', 'GITHUB_OUTPUT', 'GITHUB_ENV', 'GITHUB_PATH'):
        env.pop(name, None)
    with ThreadPoolExecutor(max_workers=len(commands)) as pool:
        tasks = [pool.submit(subprocess.run, command, env=env, check=True) for command in commands]
        inputs.check_docs()
        for task in tasks:
            task.result()


def preflight():
    import inputs
    current = identity()
    event = json.loads(Path(ENV['GITHUB_EVENT_PATH']).read_text())
    if (ENV['GITHUB_EVENT_NAME'] != 'push' or current['attempt'] != 1 or current['mode'] != 'auto'
            or event.get('forced') is not False or event.get('created') is not False):
        return
    changed, package, docs = inputs.changes(event['before'], current['sha'])
    if package or not (docs or changed == {'version'}):
        return
    with ThreadPoolExecutor(max_workers=1) as pool:
        pending = pool.submit(make_plan)
        checks()
        plan = pending.result()
    route = compact_route(plan)
    if route:
        image = plan['units']['core']['origin']['environment'] if route == 'version' else ''
        output(compact=route, image=image, plan=json.dumps(plan, separators=(',', ':')))


def check_states(plan, states):
    expected = dict(documentation='success', swift='skipped' if documents_only(plan) else 'success',
                    build='success' if plan['package'] == 'universal' else 'skipped',
                    package='success' if plan['package'] == 'universal' else 'skipped')
    require(states == expected, 'unexpected dependency results: ' + str(states))


def matches(record, current):
    return all(type(record.get(k)) is type(v) and record[k] == v for k, v in current.items())


def aggregate(plan, reports, jobs, artifact, now):
    current = {k: plan[k] for k in ('schema', 'sha', 'run_id', 'attempt', 'mode')}
    require(set(plan['units']) == set(UNITS), 'wrong unit list')
    universal = plan['package'] == 'universal'
    require((type(artifact) is int and artifact > 0) if universal else artifact is None, 'package mismatch')
    result = dict(current, units={}, policy=plan['policy'], package=plan['package'], artifact_id=artifact)
    if current['mode'] == 'compare':
        result['candidate_units'] = plan['candidate_units']
    rows = result['units']
    if documents_only(plan):
        require(not reports and plan['package'] == 'not-needed' and current['mode'] == 'auto'
                and now < plan['valid_until'],
                'invalid documentation plan')
        for unit, row in plan['units'].items():
            rows[unit] = dict(row, outcome='unaffected', duration_ms=0, origin=None)
    else:
        require(len(reports) == len(LANES) and {r['lane'] for r in reports} == set(LANES),
                'missing or duplicate lane')
        for report in reports:
            lane = report['lane']
            env = report['environment']
            require(matches(report, current) and re.fullmatch('[a-f0-9]{64}', env), 'wrong lane identity')
            require(0 < report['started'] <= now, 'invalid lane time')
            selected = lane_runs(plan, lane, env, report['started'])
            require(set(selected) == set(report['units']), 'unexpected or missing unit results')
            producers = [j for j in jobs if j['name'].split(' / ')[-1] == 'Check ' + lane]
            require(len(producers) == 1, 'missing or duplicate producer')
            job = producers[0]
            require(job['status'] == 'completed' and job['conclusion'] == 'success'
                    and job['run_id'] == current['run_id'] and job['run_attempt'] == current['attempt']
                    and job['head_sha'] == current['sha'] and type(job['id']) is int and job['id'] > 0,
                    'invalid producer')
            steps = [s for s in job['steps'] if s['name'] == 'Run units']
            require(len(steps) == 1 and steps[0]['status'] == 'completed'
                    and steps[0]['conclusion'] == 'success' and fresh(steps[0]['completed_at'], now),
                    'unverified execution')
            rows.update(unit_results(plan, LANES[lane], report, job['id'], steps[0]['completed_at'], now))
    result['full'] = all(row['outcome'] == 'executed' for row in rows.values()) and plan['package'] != 'not-needed'
    require(current['mode'] == 'auto' or result['full'], 'incomplete forced validation')
    return result


def unit_results(plan, units, report, job_id, completed_at, now):
    rows = {}
    for unit in units:
        row = plan['units'][unit]
        if unit in report['units']:
            duration = report['units'][unit]
            require(type(duration) is int and duration >= 0, 'invalid duration')
            origin = dict(sha=plan['sha'], run_id=plan['run_id'], attempt=plan['attempt'],
                          job_id=job_id, completed_at=completed_at, environment=report['environment'])
            rows[unit] = dict(row, outcome='executed', origin=origin, duration_ms=duration)
            if row['decision'] == 'reuse':
                rows[unit].update(decision='run', reason='environment changed or proof expired')
        else:
            require(row['decision'] == 'reuse' and fresh(row['origin']['completed_at'], now), 'expired reuse')
            rows[unit] = dict(row, outcome='reused', duration_ms=0)
    return rows


def compact_record(plan, report, job, now):
    import trust
    route = compact_route(plan)
    require(route, 'ineligible compact plan')
    if route == 'docs':
        require(report is None and job is None, 'unexpected documentation execution')
        return dict(aggregate(plan, [], [], None, now), compact=True, parallel=True)
    current = {k: plan[k] for k in ('schema', 'sha', 'run_id', 'attempt', 'mode')}
    require(matches(report, current) and re.fullmatch('[a-f0-9]{64}', report['environment'])
            and report['environment'] == plan['units']['core']['origin']['environment']
            and set(report['units']) == {'version'}, 'wrong parallel version report')
    require(job['name'] == trust.VERSION and job['status'] == 'completed' and job['conclusion'] == 'success'
            and job['run_id'] == plan['run_id'] and job['run_attempt'] == plan['attempt']
            and job['head_sha'] == plan['sha'] and trust.positive(job['id']), 'invalid version producer')
    completed = trust.successful_step(job, 'Run units')['completed_at']
    require(fresh(completed, now), 'expired version execution')
    rows = unit_results(plan, UNITS, report, job['id'], completed, now)
    return dict(current, units=rows, policy=plan['policy'], compact=True, parallel=True,
                full=False, package='not-needed', artifact_id=None)


def proof(record, current, artifact):
    require(matches(record, current) and record['schema'] == 1 and record['full'] is True
            and record['package'] == 'universal' and type(artifact) is int and artifact > 0
            and record['artifact_id'] == artifact and set(record['units']) == set(UNITS), 'invalid full proof')
    for row in record['units'].values():
        require(row['outcome'] == 'executed' and row['decision'] == 'run'
                and matches(row['origin'], {k: current[k] for k in ('sha', 'run_id', 'attempt')}),
                'non-local execution')


def output(**values):
    with open(ENV['GITHUB_OUTPUT'], 'a') as f:
        for name, value in values.items():
            print(f'{name}={value}', file=f)


def temp(name):
    return Path(ENV['RUNNER_TEMP']) / name


def save(name, value):
    temp(name).write_text(json.dumps(value, separators=(',', ':')))


def load_plan():
    plan = json.loads(temp('plan.json').read_text())
    require(matches(plan, identity()) and set(plan['units']) == set(UNITS), 'wrong plan')
    return plan


def environment():
    commands = (['sw_vers', '-buildVersion'], ['swift', '--version'], ['xcodebuild', '-version'],
                ['xcrun', '--show-sdk-build-version'])
    fields = [ENV[k] for k in ('RUNNER_OS', 'RUNNER_ARCH', 'ImageOS', 'ImageVersion')]
    with ThreadPoolExecutor(max_workers=len(commands)) as pool:
        fields.extend(pool.map(lambda cmd: subprocess.check_output(cmd, text=True).strip(), commands))
    require(all(fields), 'missing runner identity')
    return hashlib.sha256(json.dumps(fields).encode()).hexdigest()


def prepare(lane):
    import inputs
    plan = load_plan()
    if lane == 'core':
        inputs.check_graph()
    env = environment()
    started = time.time()
    save('runner.json', dict(environment=env, started=started))
    output(compile=str(lane in lane_runs(plan, lane, env, started)).lower())


def run_lane(lane):
    plan = load_plan()
    state = json.loads(temp('runner.json').read_text())
    require(state['environment'] == environment(), 'environment changed during preparation')
    state['started'] = time.time()
    selected = lane_runs(plan, lane, state['environment'], state['started'])
    results = execute_units(selected, temp('timings'))
    save(lane + '.json', dict(identity(), lane=lane, units=results, **state))


def execute_units(selected, directory):
    lifecycle = [u for u in selected if u not in TARGETS]
    lane = next((u for u in selected if u in TARGETS), None)
    directory.mkdir()
    commands = {}
    if lifecycle:
        commands['lifecycle'] = ['./test-lifecycle.sh', '--units', ','.join(lifecycle)]
    if lane:
        commands[lane] = ['./test.sh', '--swift-only', TARGETS[lane]]
    results = execute_pair(commands, lane, directory)
    results.pop('lifecycle', None)
    for u in lifecycle:
        results[u] = int((directory / (u + '.ms')).read_text())
    return results


def version_inputs():
    import inputs
    current = identity()
    changed, package, _ = inputs.changes(ENV['BEFORE'], current['sha'])
    output(version=str(not package and changed == {'version'}).lower())


def run_version():
    current = identity()
    require(ENV['RUNNER_OS'] == 'macOS' and ENV['GITHUB_EVENT_NAME'] == 'push'
            and current['attempt'] == 1, 'invalid version runner')
    with ThreadPoolExecutor(max_workers=1) as pool:
        probe = pool.submit(environment)
        results = execute_units(['version'], temp('version-timings'))
        env = probe.result()
    report = dict(current, environment=env, units=results)
    output(image=env, report=json.dumps(report, separators=(',', ':')))


def collect_compact():
    import trust
    plan = load_plan()
    route = compact_route(plan)
    require(route and route == ENV['COMPACT'] and ENV['GITHUB_EVENT_NAME'] == 'push'
            and plan['base_sha'] == ENV['BEFORE'], 'invalid compact routing')
    report = json.loads(ENV['REPORT']) if ENV['REPORT'] else None
    job = None
    if route == 'version':
        require(isinstance(report, dict), 'missing version report')
        job = trust.jobs(trust.api, ENV['GITHUB_REPOSITORY'], plan['sha'],
                         plan['run_id'], plan['attempt'])[trust.VERSION]
    record = compact_record(plan, report, job, time.time())
    summary(record)
    save('validation.json', record)


def execute_pair(commands, lane, directory):
    def execute(name):
        start = time.monotonic_ns()
        env = dict(ENV, LIFECYCLE_RESULTS=str(directory))
        output = None
        if name != lane:
            env.pop('CI_TEST_PRODUCTS_READY', None)
            output = log
        subprocess.run(commands[name], check=True, env=env, stdout=output, stderr=subprocess.STDOUT)
        return (time.monotonic_ns() - start) // 1000000

    # Swift Testing can write one identifier in several chunks. Drain the
    # other stream only after both children finish, including on failure.
    with (tempfile.TemporaryFile() if len(commands) == 2 else nullcontext()) as log:
        try:
            with ThreadPoolExecutor(max_workers=2) as pool:
                return dict(zip(commands, pool.map(execute, commands)))
        finally:
            if log is not None:
                log.seek(0)
                shutil.copyfileobj(log, sys.stdout.buffer)


def summary(record):
    url = 'https://github.com/' + ENV['GITHUB_REPOSITORY'] + '/actions/runs/'
    with open(ENV['GITHUB_STEP_SUMMARY'], 'a') as f:
        rows = record['units']
        print('### Validation ·', record['mode'], '·', 'full' if record['full'] else 'partial', file=f)
        print('New passes:', sum(r['outcome'] == 'executed' for r in rows.values()),
              '· package:', record['package'], file=f)
        if 'candidate_units' in record:
            print('\nCompare candidates:', ', '.join(record['candidate_units']), file=f)
        print('\n|Unit|Result|Input|Reason|ms|Origin (UTC)|\n|---|---|---|---|---:|---|', file=f)
        for u, row in rows.items():
            o = row['origin']
            link = (f"[{o['sha'][:10]}]({url}{o['run_id']}/job/{o['job_id']}) {o['completed_at']}" if o else '-')
            print(f"|{u}|{row['outcome']}|`{row['input'][:16]}`|{row['reason']}|{row['duration_ms']}|{link}|", file=f)
        print('\n<details><summary>Swift test files (whole targets)</summary>\n', file=f)
        for lane, target in TARGETS.items():
            paths = subprocess.check_output(['git', 'ls-tree', '-rz', '--name-only', 'HEAD', '--', 'Tests/' + target])
            for path in paths.split(b'\0'):
                if not path.endswith(b'.swift'):
                    continue
                print('-', lane, rows[lane]['outcome'], '`' + os.fsdecode(path).encode('unicode_escape').decode()
                      .replace('`', '').replace('<', '&lt;') + '`', file=f)
        print('\n</details>', file=f)


def collect():
    import trust
    plan = load_plan()
    states = json.loads(ENV['STATES'])
    check_states(plan, states)
    reports = [json.loads(p.read_text()) for p in temp('reports').rglob('*.json')]
    jobs = []
    if not documents_only(plan):
        jobs = list(trust.jobs(trust.api, ENV['GITHUB_REPOSITORY'], plan['sha'],
                               plan['run_id'], plan['attempt']).values())
    artifact = int(ENV['ARTIFACT_ID']) if ENV['ARTIFACT_ID'] else None
    record = aggregate(plan, reports, jobs, artifact, time.time())
    summary(record)
    save('validation.json', record)
    output(coverage='full' if record['full'] else 'partial', artifact_id=artifact or '')


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest='command', required=True)
    for cmd in ('plan', 'collect', 'proof', 'verify-release', 'checks', 'preflight',
                'version-inputs', 'version', 'collect-compact'):
        commands.add_parser(cmd)
    for cmd in ('prepare', 'run'):
        commands.add_parser(cmd).add_argument('--lane', required=True, choices=LANES)
    commands.add_parser('replay').add_argument('--history', type=Path, required=True)
    args = parser.parse_args()
    if args.command == 'plan':
        plan = make_plan()
        save('plan.json', plan)
        output(plan=temp('plan.json').read_text(), package=plan['package'],
               macos=str(not documents_only(plan)).lower(), legacy='false')
    elif args.command == 'checks':
        checks()
    elif args.command == 'preflight':
        preflight()
    elif args.command == 'version-inputs':
        version_inputs()
    elif args.command == 'version':
        run_version()
    elif args.command == 'collect-compact':
        collect_compact()
    elif args.command == 'prepare':
        prepare(args.lane)
    elif args.command == 'run':
        run_lane(args.lane)
    elif args.command == 'collect':
        collect()
    elif args.command == 'proof':
        proof(json.loads(temp('validation.json').read_text()), identity(), int(ENV['ARTIFACT_ID']))
    elif args.command == 'verify-release':
        import trust
        raise SystemExit(trust.verify_release())
    else:
        import inputs
        print(json.dumps(inputs.replay(json.loads(args.history.read_text())), indent=2))


if __name__ == '__main__':
    main()
