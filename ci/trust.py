"""GitHub Actions provenance for validation records and release packages."""

import hashlib
import io
import json
import os
import re
import subprocess
import time
import zipfile
import zlib
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone


LANES = {
    'core': ('core', 'launch', 'bundle'),
    'adapters': ('adapters', 'scanner', 'cli', 'version', 'updater'),
    'ui': ('ui', 'dmg', 'sign', 'publish', 'voiceover'),
}
UNITS = {unit: lane for lane, units in LANES.items() for unit in units}
WORKFLOW = '.github/workflows/ci.yml'
AGGREGATE = 'Build, Test & Static Invariants'
COLLECT = 'Collect validation'
SUPERSEDED = 'Cancel superseded main push'
BUILD_LANES = {'Build arm64', 'Build x86_64'}
CHECK_LANES = {f'Check {lane}' for lane in LANES}
VERSION = 'Check version'
PACKAGE = 'Package Universal DMG'
SKIPPED_BUILDS = {'build', 'Build', 'Build ${{ matrix.arch }}'}
SKIPPED_CHECKS = {'swift', 'Check', 'Check ${{ matrix.lane }}'}
DAY = 86400
RECORD_LIMIT = 1024 * 1024
PACKAGE_LIMIT = 64 * 1024 * 1024


class InvalidEvidence(ValueError):
    """The API response or supplied evidence did not prove its claims."""


class UnavailableEvidence(InvalidEvidence):
    """No current record or artifact is available; validate again instead."""


def require(condition, message):
    if not condition:
        raise InvalidEvidence(message)


def positive(value):
    return type(value) is int and value > 0


def matches(value, pattern):
    return isinstance(value, str) and re.fullmatch(pattern, value) is not None


def sha(value):
    return matches(value, '[0-9a-f]{40}')


def digest(value):
    return matches(value, '[0-9a-f]{64}')


def timestamp(value):
    require(matches(value, r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ'), 'Invalid evidence timestamp')
    try:
        return datetime.fromisoformat(value[:-1]).replace(tzinfo=timezone.utc).timestamp()
    except ValueError as exc:
        raise InvalidEvidence('Invalid evidence timestamp') from exc


def fresh(value, now):
    age = now - timestamp(value)
    require(age >= 0, 'Future evidence timestamp')
    if age >= DAY:
        raise UnavailableEvidence('Evidence has expired')


def unique_object(items):
    result = dict(items)
    require(len(result) == len(items), 'Duplicate JSON key in evidence')
    return result


def invalid_constant(_value):
    raise InvalidEvidence('Invalid JSON numeric constant in evidence')


def decode_json(raw):
    try:
        return json.loads(raw, object_pairs_hook=unique_object, parse_constant=invalid_constant)
    except (UnicodeError, ValueError, RecursionError) as exc:
        raise InvalidEvidence('Invalid evidence JSON') from exc


def api(endpoint):
    try:
        return decode_json(subprocess.check_output(['gh', 'api', endpoint], stderr=subprocess.DEVNULL))
    except (OSError, subprocess.CalledProcessError) as exc:
        raise InvalidEvidence('GitHub Actions API lookup failed') from exc


def archive_chunks(endpoint):
    try:
        with subprocess.Popen(['gh', 'api', endpoint], stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL) as process:
            try:
                while True:
                    chunk = process.stdout.read(64 * 1024)
                    if not chunk:
                        break
                    yield chunk
                require(process.wait() == 0, 'GitHub Actions artifact download failed')
            finally:
                if process.poll() is None:
                    process.kill()
    except OSError as exc:
        raise InvalidEvidence('GitHub Actions artifact download failed') from exc


def page(data, key):
    require(isinstance(data, dict) and type(data.get('total_count')) is int and
            isinstance(data.get(key), list), 'Invalid GitHub Actions listing')
    count, items = data['total_count'], data[key]
    require(count >= len(items) and all(isinstance(item, dict) for item in items),
            'Invalid GitHub Actions listing')
    return count, items


def listing(api, endpoint, key):
    count, items = page(api(endpoint), key)
    require(len(items) == min(count, 100), 'Incomplete GitHub Actions listing')
    if count <= 100:
        return items
    results = list(items)
    for number in range(2, (count + 99) // 100 + 1):
        total, items = page(api(f'{endpoint}&page={number}'), key)
        require(total == count and len(items) == min(100, count - len(results)),
                'Incomplete GitHub Actions listing')
        results.extend(items)
    return results


def jobs(api, repo, sha, run_id, attempt):
    """Read the same attempt's jobs, including unfinished jobs for the collector."""
    rows = listing(api, f'repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100', 'jobs')
    result, ids = {}, set()
    for job in rows:
        job_id, name = job.get('id'), job.get('name')
        require(positive(job_id) and job_id not in ids and isinstance(name, str) and name and
                positive(job.get('run_id')) and job['run_id'] == run_id and job.get('head_sha') == sha and
                positive(job.get('run_attempt')) and job['run_attempt'] == attempt,
                'Wrong or duplicate GitHub Actions job provenance')
        # GitHub prefixes called-workflow jobs with the reusable job name.
        name = name.rsplit(' / ', 1)[-1]
        require(name and name not in result, 'Duplicate GitHub Actions job name')
        result[name] = job
        ids.add(job_id)
    return result


def _step_with_conclusion(job, name, conclusion):
    steps = job.get('steps')
    require(isinstance(steps, list) and all(isinstance(step, dict) for step in steps),
            'Missing producer job steps')
    rows = [step for step in steps if step.get('name') == name]
    description = 'successful' if conclusion == 'success' else conclusion
    require(len(rows) == 1 and concluded(rows[0], conclusion), f'Missing {description} {name} step')
    return rows[0]


def successful_step(job, name):
    return _step_with_conclusion(job, name, 'success')


def concluded(job, result):
    return job is not None and job.get('status') == 'completed' and job.get('conclusion') == result


def job_passed(job):
    # Cancellation is maintenance, not a validation producer. A missing job,
    # a failed cancellation or a namespaced look-alike must still fail.
    return concluded(job, 'success') or (concluded(job, 'skipped') and job['name'] == SUPERSEDED)


def skipped_matrix(jobs_by_name, expanded, collapsed):
    names = jobs_by_name.keys()
    skipped = names & (expanded | collapsed)
    require((skipped == expanded or (len(skipped) == 1 and skipped <= collapsed)) and
            all(concluded(jobs_by_name[name], 'skipped') for name in skipped),
            'Missing or unexpected skipped matrix jobs')
    return skipped


def repository_id(item, key):
    repository = item.get(key)
    value = repository.get('id') if isinstance(repository, dict) else None
    return value if positive(value) else None


class Evidence:
    def __init__(self, repo, repo_id, now, *, api=api, archive=None):
        require(matches(repo, r'[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+') and positive(repo_id),
                'Invalid GitHub repository identity')
        self.repo = repo
        self.repo_id = repo_id
        self.now = now
        self.api = api
        self.archive = archive_chunks if archive is None else archive
        self.root = f'repos/{repo}/actions'
        self.runs = {}
        self.invalid_runs = {}
        self.artifact_lists = {}
        self.job_lists = {}
        self.records = {}
        self.invalid_records = {}

    def identity(self, run, events):
        require(isinstance(run, dict) and positive(run.get('id')) and positive(run.get('run_attempt')) and
                sha(run.get('head_sha')) and run.get('path') == WORKFLOW and run.get('event') in events and
                run.get('head_branch') == 'main' and repository_id(run, 'repository') == self.repo_id and
                repository_id(run, 'head_repository') == self.repo_id, 'Untrusted CI run provenance')
        return run['id'], run['run_attempt'], run['head_sha'], run['event']

    def run(self, run_id):
        if run_id in self.invalid_runs:
            raise self.invalid_runs[run_id]
        if run_id not in self.runs:
            try:
                self.runs[run_id] = self.api(f'{self.root}/runs/{run_id}')
            except InvalidEvidence as exc:
                self.invalid_runs[run_id] = exc
                raise
        return self.runs[run_id]

    def _artifacts(self, run_id):
        if run_id not in self.artifact_lists:
            rows = listing(self.api, f'{self.root}/runs/{run_id}/artifacts?per_page=100', 'artifacts')
            ids = [row.get('id') for row in rows]
            require(all(positive(item) for item in ids) and len(set(ids)) == len(ids),
                    'Wrong or duplicate GitHub Actions artifact ID')
            self.artifact_lists[run_id] = rows
        return self.artifact_lists[run_id]

    def artifact(self, run_id, head, name):
        rows = [row for row in self._artifacts(run_id) if row.get('name') == name]
        if not rows:
            raise UnavailableEvidence('Matching artifact is unavailable')
        require(len(rows) == 1, 'Ambiguous GitHub Actions artifact name')
        row = rows[0]
        source = row.get('workflow_run')
        require(isinstance(source, dict) and positive(source.get('id')) and source['id'] == run_id and
                source.get('head_sha') == head and source.get('head_branch') == 'main' and
                positive(source.get('repository_id')) and source['repository_id'] == self.repo_id and
                positive(source.get('head_repository_id')) and source['head_repository_id'] == self.repo_id and
                positive(row.get('size_in_bytes')) and type(row.get('expired')) is bool and
                matches(row.get('digest'), 'sha256:[0-9a-f]{64}'), 'Untrusted CI artifact provenance')
        if row['expired'] or timestamp(row.get('expires_at')) <= self.now:
            raise UnavailableEvidence('Matching artifact has expired')
        return row

    def check_archive(self, artifact, limit, sink=None):
        stream = self.archive(f'{self.root}/artifacts/{artifact["id"]}/zip')
        hash_value = hashlib.sha256()
        length = 0
        try:
            for chunk in stream:
                length += len(chunk)
                require(length <= limit, 'CI artifact archive exceeds size limit')
                hash_value.update(chunk)
                if sink is not None:
                    sink.write(chunk)
        finally:
            if hasattr(stream, 'close'):
                stream.close()
        require(length > 0 and artifact['digest'] == f'sha256:{hash_value.hexdigest()}',
                'CI artifact archive SHA-256 mismatch')

    def validation_file(self, artifact):
        buffer = io.BytesIO()
        self.check_archive(artifact, RECORD_LIMIT + 64 * 1024, buffer)
        try:
            with zipfile.ZipFile(buffer) as archive:
                entries = archive.infolist()
                require(len(entries) == 1 and entries[0].orig_filename == 'validation.json' and
                        entries[0].file_size <= RECORD_LIMIT and
                        ((entries[0].external_attr >> 16) & 0o170000) in (0, 0o100000),
                        'Invalid validation archive contents')
                with archive.open(entries[0]) as payload:
                    raw = payload.read(RECORD_LIMIT + 1)
                require(len(raw) <= RECORD_LIMIT, 'Validation record exceeds size limit')
                return decode_json(raw)
        except (zipfile.BadZipFile, RuntimeError, NotImplementedError, OSError, EOFError, zlib.error) as exc:
            raise InvalidEvidence('Unreadable validation archive') from exc

    def read(self, run_dict, events=('push',)):
        key = self.identity(run_dict, events)
        require(concluded(run_dict, 'success'), 'Main CI did not succeed')
        if key in self.invalid_records:
            raise self.invalid_records[key]
        if key not in self.records:
            try:
                self.records[key] = self._read(key)
            except InvalidEvidence as exc:
                self.invalid_records[key] = exc
                raise
        return self.records[key]

    def _completed_run(self, key):
        detail = self.run(key[0])
        require(self.identity(detail, (key[3],)) == key and concluded(detail, 'success'),
                'CI run or attempt changed while checking evidence')
        fresh(detail.get('updated_at'), self.now)
        return detail

    def _read(self, key):
        run_id, attempt, head, event = key
        if run_id in self.runs or run_id in self.artifact_lists:
            detail = self._completed_run(key)
        else:
            # Prefetch the listing, but validate run identity before consuming its artifacts.
            with ThreadPoolExecutor(max_workers=1) as executor:
                artifacts = executor.submit(self._artifacts, run_id)
                detail = self._completed_run(key)
                artifacts.result()
        artifact = self.artifact(run_id, head, f'validation-{head}-{attempt}')
        record = self.validation_file(artifact)
        require(isinstance(record, dict) and type(record.get('schema')) is int and record['schema'] == 1 and
                record.get('sha') == head and positive(record.get('run_id')) and record['run_id'] == run_id and
                positive(record.get('attempt')) and record['attempt'] == attempt and
                digest(record.get('policy')) and type(record.get('full')) is bool and
                record.get('mode') in ('auto', 'full', 'compare') and
                (record['mode'] != 'compare' or event in ('schedule', 'workflow_dispatch')) and
                record.get('package') in ('universal', 'native', 'not-needed') and 'artifact_id' in record,
                'Invalid validation record identity or schema')
        universal = record['package'] == 'universal'
        require(positive(record['artifact_id']) if universal else record['artifact_id'] is None,
                'Invalid validation package ID')
        compact = 'compact' in record
        parallel = 'parallel' in record
        require(not parallel or (record['parallel'] is True and compact),
                'Invalid parallel validation marker')
        if compact:
            require(record['compact'] is True and event == 'push' and attempt == 1 and
                    record['mode'] == 'auto' and not record['full'] and record['package'] == 'not-needed',
                    'Invalid compact validation record')
            package_name = f'dmg-{head}-{attempt}'
            require(not any(row.get('name') == package_name for row in self.artifact_lists[run_id]),
                    'Compact validation must not produce a DMG')
        units = record.get('units')
        require(isinstance(units, dict) and units.keys() == UNITS.keys(), 'Invalid validation unit list')
        if record['mode'] == 'compare':
            candidates = record.get('candidate_units')
            require(isinstance(candidates, list) and all(isinstance(unit, str) and unit in UNITS for unit in candidates)
                    and len(set(candidates)) == len(candidates) and record['full'], 'Invalid comparison record')
        else:
            require('candidate_units' not in record, 'Invalid unexpected comparison record')
        result = jobs(self.api, self.repo, head, run_id, attempt)
        self.job_lists[key] = result
        if compact:
            required_jobs = {AGGREGATE, 'Documentation per commit', SUPERSEDED}
            if parallel:
                required_jobs.add(VERSION)
            require(all(name == job['name'] and
                        ((name in required_jobs and job_passed(job)) or
                         (name == 'validation' and concluded(job, 'skipped')))
                        for name, job in result.items()) and required_jobs <= result.keys(),
                    'Missing or unexpected compact validation jobs')
            aggregate = result[AGGREGATE]
            successful_step(aggregate, 'Collect results')
            if parallel:
                successful_step(aggregate, 'Require every check')
                version_job = result[VERSION]
            else:
                compact_producer = successful_step(aggregate, 'Run units')
        else:
            required_jobs = {AGGREGATE, COLLECT, 'Documentation policy', 'Documentation per commit'}
            if event == 'push':
                required_jobs.add(SUPERSEDED)
            require(all(job_passed(result.get(name)) for name in required_jobs),
                    'Unsuccessful aggregate, collector or documentation job')
            successful_step(result[COLLECT], 'Collect results')
        steps, executed, unaffected = {}, set(), set()
        updated_at = timestamp(detail['updated_at'])
        compact_window = None
        compact_oldest = self.now
        for unit, lane in UNITS.items():
            value = units[unit]
            require(isinstance(value, dict) and digest(value.get('input')) and
                    isinstance(value.get('reason'), str) and 'origin' in value and
                    type(value.get('duration_ms')) is int and value['duration_ms'] >= 0,
                    'Invalid validation unit result')
            outcome, decision, origin = value.get('outcome'), value.get('decision'), value['origin']
            if outcome == 'unaffected':
                require(decision == 'unaffected' and origin is None and value['duration_ms'] == 0,
                        'Invalid documentation-only unit result')
                unaffected.add(unit)
                continue
            require(isinstance(origin, dict) and sha(origin.get('sha')) and positive(origin.get('run_id')) and
                    positive(origin.get('attempt')) and positive(origin.get('job_id')) and
                    digest(origin.get('environment')), 'Invalid validation unit origin')
            origin_time = timestamp(origin.get('completed_at'))
            require(origin_time <= self.now, 'Future validation unit origin')
            if outcome == 'reused':
                require(decision == 'reuse' and origin['run_id'] != run_id and value['duration_ms'] == 0,
                        'Invalid reused validation unit')
                continue
            require(outcome == 'executed' and decision == 'run', 'Invalid executed validation unit')
            executed.add(unit)
            if compact:
                if parallel:
                    require(unit == 'version', 'Parallel compact validation must execute only version checks')
                    step = successful_step(version_job, 'Run units')
                    producer_id = version_job['id']
                    time_matches = origin['completed_at'] == step.get('completed_at') and origin_time <= updated_at
                else:
                    if compact_window is None:
                        compact_window = (timestamp(compact_producer.get('started_at')),
                                          timestamp(compact_producer.get('completed_at')))
                    producer_id = aggregate['id']
                    start, end = compact_window
                    time_matches = start <= origin_time <= end <= updated_at
                compact_oldest = min(compact_oldest, origin_time)
            else:
                fresh(origin['completed_at'], self.now)
                if lane not in steps:
                    job = result.get(f'Check {lane}')
                    require(concluded(job, 'success'), 'Unsuccessful validation producer job')
                    step = successful_step(job, 'Run units')
                    steps[lane] = (job['id'], step.get('completed_at'))
                producer_id, completed_at = steps[lane]
                time_matches = origin['completed_at'] == completed_at and origin_time <= updated_at
            require((origin['sha'], origin['run_id'], origin['attempt'], origin['job_id']) ==
                    (head, run_id, attempt, producer_id) and time_matches,
                    'Validation origin does not match its producer job and step')
        require(record['full'] == (executed == UNITS.keys() and record['package'] != 'not-needed'),
                'Incorrect full coverage claim')
        require(not unaffected or (unaffected == UNITS.keys() and record['mode'] == 'auto' and
                                   record['package'] == 'not-needed'), 'Invalid partial documentation-only record')
        require(record['mode'] != 'full' or record['full'], 'Incomplete forced full validation record')
        if compact:
            require(unaffected or 'version' in executed, 'Compact validation must execute version checks')
            if parallel and unaffected:
                _step_with_conclusion(version_job, 'Run units', 'skipped')
            if self.now - compact_oldest >= DAY:
                raise UnavailableEvidence('Evidence has expired')
            return record
        skips = set()
        if unaffected:
            skips.update(skipped_matrix(result, CHECK_LANES, SKIPPED_CHECKS))
        else:
            require(all(concluded(result.get(name), 'success') for name in CHECK_LANES),
                    'Missing successful validation lane')
        if universal:
            require(all(concluded(result.get(name), 'success') for name in BUILD_LANES | {PACKAGE}),
                    'Missing Universal package jobs')
        else:
            skips.update(skipped_matrix(result, BUILD_LANES, SKIPPED_BUILDS))
            require(concluded(result.get(PACKAGE), 'skipped'), 'Unexpected non-Universal package job')
            skips.add(PACKAGE)
            if record['package'] == 'native':
                successful_step(result['Check ui'], 'Check native release build when not packaging')
        if event != 'push':
            skips.add(VERSION)
        require(all(job_passed(job) or (name in skips and concluded(job, 'skipped'))
                    for name, job in result.items()), 'Unsuccessful or unexpectedly skipped CI job')
        if record['full'] and universal:
            successful_step(result[COLLECT], 'Full validation proof')
        return record

    def origins(self, record):
        """Return directly proven, unexpired main-push unit origins; never follow a chain."""
        if not any(key[3] == 'push' and item is record for key, item in self.records.items()):
            return {}
        verified = {}
        for unit, result in record['units'].items():
            origin = result['origin']
            if origin is None:
                continue
            try:
                fresh(origin['completed_at'], self.now)
                if result['outcome'] == 'reused':
                    original_run = self.run(origin['run_id'])
                    require(self.identity(original_run, ('push',))[:3] ==
                            (origin['run_id'], origin['attempt'], origin['sha']), 'Original run changed')
                    original = self.read(original_run)['units'][unit]
                    require(original['outcome'] == 'executed' and original['input'] == result['input'] and
                            original['origin'] == origin, 'Unverified reused unit origin')
                verified[unit] = origin
            except InvalidEvidence:
                continue
        return verified

    def release_package(self, record):
        if not record['full'] or record['package'] != 'universal':
            raise UnavailableEvidence('CI did not prove full Universal validation')
        key = (record['run_id'], record['attempt'], record['sha'], 'push')
        require(self.records.get(key) is record, 'Unverified release validation record')
        require(all(job_passed(job) for job in self.job_lists[key].values()),
                'Full release validation requires all validation jobs to succeed')
        for unit in record['units'].values():
            fresh(unit['origin']['completed_at'], self.now)
        artifact = self.artifact(key[0], key[2], f'dmg-{key[2]}-{key[1]}')
        require(artifact['id'] == record['artifact_id'], 'CI package ID does not match validation proof')
        self.check_archive(artifact, PACKAGE_LIMIT)
        return artifact['id']


def watch_run(repo, run_id):
    try:
        subprocess.run(['gh', 'run', 'watch', str(run_id), '--repo', repo, '--interval', '10'], check=True)
    except (OSError, subprocess.CalledProcessError) as exc:
        raise InvalidEvidence('Waiting for main CI failed') from exc


def verify_release():
    """Read-only release gate: empty outputs mean fresh complete validation is required."""
    try:
        repo, head, repo_id = (os.environ[name] for name in ('GITHUB_REPOSITORY', 'SHA', 'REPO_ID'))
        require(sha(head) and matches(repo_id, '[0-9]+'), 'Invalid release lookup input')
        evidence = Evidence(repo, int(repo_id), time.time(), api=api)
        count, rows = page(evidence.api(f'{evidence.root}/workflows/ci.yml/runs?branch=main&event=push&head_sha={head}&per_page=1'),
                           'workflow_runs')
        require(len(rows) == min(count, 1), 'Incomplete CI source lookup')
        if not rows:
            raise UnavailableEvidence('No main push exists for this commit')
        run = rows[0]
        key = evidence.identity(run, ('push',))
        require(key[2] == head, 'CI source does not match release SHA')
        if run.get('status') != 'completed':
            require(run.get('status') in ('queued', 'in_progress', 'waiting', 'requested', 'pending'),
                    'Unknown main CI status')
            watch_run(repo, key[0])
            run = evidence.run(key[0])
            require(evidence.identity(run, ('push',)) == key, 'CI source changed while waiting')
            evidence.now = time.time()
        record = evidence.read(run)
        artifact_id = evidence.release_package(record)
        with open(os.environ['GITHUB_OUTPUT'], 'a', encoding='utf-8') as output:
            output.write(f'run={key[0]}\nartifact={artifact_id}\n')
        print(f'Reusing verified CI run {key[0]}, artifact {artifact_id} for {head}.')
    except UnavailableEvidence as exc:
        print(f'{exc}; running full validation.')
    except (InvalidEvidence, KeyError, OSError) as exc:
        print(f'FAIL: {exc}')
        return 1
    return 0
