import copy
import hashlib
import io
import json
import os
import re
import subprocess
import tempfile
import unittest
import warnings
import zipfile
from collections import Counter
from contextlib import redirect_stdout
from datetime import datetime, timezone
from pathlib import Path
from unittest.mock import patch

import trust


REPO = 'test/board'
REPO_ID = 52
SHA = '1' * 40
OLD_SHA = '0' * 40
NOW = 1850000000
ROOT = f'repos/{REPO}/actions'
RUNS = f'{ROOT}/workflows/ci.yml/runs?branch=main&event=push&head_sha={SHA}&per_page=1'


def date(epoch):
    return datetime.fromtimestamp(epoch, timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def archive_bytes(entries):
    target = io.BytesIO()
    with zipfile.ZipFile(target, 'w', zipfile.ZIP_DEFLATED) as archive:
        for name, payload in entries:
            archive.writestr(name, payload)
    return target.getvalue()


def listing(key, items):
    return {'total_count': len(items), key: items}


def step(name, when):
    return dict(name=name, status='completed', conclusion='success', completed_at=date(when))


class Fixture:
    def __init__(self):
        self.responses, self.archives = {}, {}
        self.calls = Counter()

    def api(self, endpoint):
        self.calls[endpoint] += 1
        if endpoint not in self.responses:
            raise trust.InvalidEvidence('Simulated API lookup failure')
        return self.responses[endpoint]

    def archive(self, endpoint):
        self.calls[endpoint] += 1
        if endpoint not in self.archives:
            raise trust.InvalidEvidence('Simulated archive download failure')
        yield self.archives[endpoint]

    def evidence(self):
        return trust.Evidence(REPO, REPO_ID, NOW, api=self.api, archive=self.archive)

    def publish(self, run_id=100, head=SHA, attempt=1, *, when=NOW - 30, mode='auto',
                event='push', package='universal', reused=None, unaffected=False):
        return Run(self, run_id, head, attempt, when, mode, event, package, reused or {}, unaffected)

    def publish_compact(self, run_id=100, head=SHA, attempt=1, *, when=NOW - 30, event='push',
                        reused=None, unaffected=False, skipped_validation=False, parallel=False):
        run = self.publish(run_id, head, attempt, when=when, event=event, package='not-needed',
                           reused=reused, unaffected=unaffected)
        del run.jobs[3:]
        aggregate = run.jobs[0]
        aggregate['steps'] = [dict(step('Run units', when + 1), started_at=date(when - 2)),
                              step('Collect results', when + 2)]
        if skipped_validation:
            run.add_job('validation', conclusion='skipped')
        run.record['compact'] = True
        producer = aggregate
        if parallel:
            run.record['parallel'] = True
            aggregate['steps'][0] = step('Require every check', when - 2)
            version_step = dict(step('Run units', when), started_at=date(when - 2))
            if unaffected:
                version_step.update(conclusion='skipped', started_at=None, completed_at=None)
            producer = run.add_job(trust.VERSION, steps=[version_step])
        for unit in run.record['units'].values():
            if unit['outcome'] == 'executed':
                unit['origin']['job_id'] = producer['id']
        run.refresh()
        return run


class Run:
    def __init__(self, fixture, run_id, head, attempt, when, mode, event, package, reused, unaffected):
        self.fixture = fixture
        self.base = f'{ROOT}/runs/{run_id}'
        self.jobs_path = f'{self.base}/jobs?filter=latest&per_page=100'
        self.artifacts_path = f'{self.base}/artifacts?per_page=100'
        self.info = dict(id=run_id, run_attempt=attempt, head_sha=head, path=trust.WORKFLOW,
                         event=event, head_branch='main', repository={'id': REPO_ID},
                         head_repository={'id': REPO_ID}, status='completed', conclusion='success',
                         updated_at=date(when + 2))
        self.jobs = []
        self.artifacts = []
        self.id = run_id
        self.head = head
        self.attempt = attempt
        self.add_job(trust.AGGREGATE)
        self.add_job('Documentation per commit')
        self.add_job(trust.SUPERSEDED, conclusion='success' if event == 'push' else 'skipped')
        self.add_job('validation / Documentation policy')
        unit_results = {}
        for lane, units in trust.LANES.items():
            if unaffected:
                continue
            steps = [step('Run units', when)]
            if package == 'native' and lane == 'ui':
                steps.append(step('Check native release build when not packaging', when))
            job = self.add_job(f'validation / Check {lane}', steps=steps)
            for unit in units:
                origin = dict(sha=head, run_id=run_id, attempt=attempt, job_id=job['id'],
                              completed_at=date(when), environment='a' * 64)
                unit_results[unit] = dict(input='b' * 64, decision='run', reason='changed',
                                          duration_ms=10, outcome='executed', origin=origin)
        if unaffected:
            self.add_job('validation / Check', conclusion='skipped')
            unit_results = {unit: dict(input='b' * 64, decision='unaffected', reason='docs only',
                                       duration_ms=0, outcome='unaffected', origin=None) for unit in trust.UNITS}
        for unit, origin in reused.items():
            unit_results[unit].update(decision='reuse', outcome='reused', reason='same input',
                                      duration_ms=0, origin=copy.deepcopy(origin))
        full = not unaffected and not reused and package != 'not-needed'
        if package == 'universal':
            self.add_job('validation / Build arm64')
            self.add_job('validation / Build x86_64')
        else:
            self.add_job('validation / Build ${{ matrix.arch }}', conclusion='skipped')
        self.add_job('validation / Package Universal DMG', conclusion='success' if package == 'universal' else 'skipped')
        steps = [step('Collect results', when + 1)]
        if full and package == 'universal':
            steps.append(step('Full validation proof', when + 1))
        self.add_job('validation / Collect validation', steps=steps)
        artifact_id = run_id * 10 + 2 if package == 'universal' else None
        self.record = dict(schema=1, sha=head, run_id=run_id, attempt=attempt, mode=mode, full=full,
                           policy='c' * 64, package=package, artifact_id=artifact_id, units=unit_results)
        if mode == 'compare':
            self.record['candidate_units'] = ['core']
        self.validation = self.add_artifact(f'validation-{head}-{attempt}', run_id * 10 + 1, b'initial')
        self.package = None
        if artifact_id is not None:
            self.package = self.add_artifact(f'dmg-{head}-{attempt}', artifact_id,
                                             archive_bytes([('synthetic.dmg', b'synthetic package')]))
        fixture.responses[self.base] = self.info
        self.refresh()
        if head == SHA:
            fixture.responses[RUNS] = listing('workflow_runs', [copy.deepcopy(self.info)])

    def add_job(self, name, *, conclusion='success', steps=None):
        value = dict(name=name, run_id=self.id, run_attempt=self.attempt, head_sha=self.head,
                     id=self.id * 100 + len(self.jobs) + 1, status='completed', conclusion=conclusion,
                     steps=steps or [])
        self.jobs.append(value)
        return value

    def add_artifact(self, name, artifact_id, content):
        artifact = dict(name=name, id=artifact_id, expired=False, expires_at=date(NOW + 300),
                        workflow_run=dict(id=self.id, head_sha=self.head, head_branch='main',
                                          repository_id=REPO_ID, head_repository_id=REPO_ID))
        self.artifacts.append(artifact)
        self.set_archive(artifact, content)
        return artifact

    def set_archive(self, artifact, content):
        self.fixture.archives[f'{ROOT}/artifacts/{artifact["id"]}/zip'] = content
        artifact.update(size_in_bytes=len(content), digest='sha256:' + hashlib.sha256(content).hexdigest())

    def refresh(self):
        if self.validation in self.artifacts:
            self.set_archive(self.validation, archive_bytes([('validation.json', json.dumps(self.record))]))
        self.fixture.responses[self.jobs_path] = listing('jobs', self.jobs)
        self.fixture.responses[self.artifacts_path] = listing('artifacts', self.artifacts)


class EvidenceTests(unittest.TestCase):
    def test_direct_and_carried_evidence_preserve_original_source(self):
        fixture = Fixture()
        original = fixture.publish(99, OLD_SHA, when=NOW - 86399)
        carried = {unit: result['origin'] for unit, result in original.record['units'].items()}
        current = fixture.publish(package='not-needed', reused=carried)
        evidence = fixture.evidence()
        self.assertEqual(evidence.origins(evidence.read(current.info)), carried)
        self.assertEqual(fixture.calls[original.base], 1)
        self.assertEqual(fixture.calls[original.jobs_path], 1)

    def test_unverified_origin_is_not_renewed_or_accepted(self):
        def expire(original, _current):
            original.validation['expires_at'] = date(NOW)

        def alter_time(original, current):
            current.record['units']['core']['origin']['completed_at'] = original.info['updated_at']

        def alter_attempt(_original, current):
            current.record['units']['core']['origin']['attempt'] += 1

        def alter_environment(_original, current):
            current.record['units']['core']['origin']['environment'] = 'd' * 64

        def alter_input(_original, current):
            current.record['units']['core']['input'] = 'd' * 64

        def fail_source(original, _current):
            original.info['conclusion'] = 'failure'

        def wrong_source(original, _current):
            original.info['event'] = 'pull_request'

        def remove_source(original, _current):
            del original.fixture.responses[original.base]

        for tamper in (expire, alter_time, alter_attempt, alter_environment, alter_input, fail_source,
                       wrong_source, remove_source):
            with self.subTest(tamper=tamper.__name__):
                fixture = Fixture()
                original = fixture.publish(99, OLD_SHA)
                current = fixture.publish(package='not-needed', reused={'core': original.record['units']['core']['origin']})
                tamper(original, current)
                current.refresh()
                evidence = fixture.evidence()
                origins = evidence.origins(evidence.read(current.info))
                self.assertNotIn('core', origins)
                self.assertIn('ui', origins)

    def test_reopened_result_must_be_executed_not_reused(self):
        fixture = Fixture()
        original = fixture.publish(98, '2' * 40)
        source = original.record['units']['core']['origin']
        intermediate = fixture.publish(99, OLD_SHA, package='not-needed', reused={'core': source})
        current = fixture.publish(package='not-needed', reused={'core': dict(source, run_id=intermediate.id, sha=OLD_SHA)})
        evidence = fixture.evidence()
        self.assertNotIn('core', evidence.origins(evidence.read(current.info)))
        self.assertNotIn(original.base, fixture.calls)

    def test_expired_and_future_producer_time(self):
        for when, exception in ((NOW - 86400, trust.UnavailableEvidence), (NOW + 1, trust.InvalidEvidence)):
            with self.subTest(when=when):
                fixture = Fixture()
                original = fixture.publish(99, OLD_SHA, when=when)
                with self.assertRaises(exception):
                    fixture.evidence().read(original.info)

    def test_bad_archive_shape_digest_size_and_duplicate_json(self):
        with warnings.catch_warnings():
            warnings.simplefilter('ignore', UserWarning)
            malformed = [b'not a ZIP', archive_bytes([('../validation.json', '{}')]),
                         archive_bytes([('validation.json', '{}'), ('validation.json', '{}')]),
                         archive_bytes([('validation.json', '{"schema":1,"schema":1}')]),
                         archive_bytes([('validation.json', ' ' * (trust.RECORD_LIMIT + 1))])]
        for content in malformed + [None]:
            with self.subTest(length=len(content) if content else None):
                fixture = Fixture()
                run = fixture.publish()
                if content is None:
                    run.validation['digest'] = 'sha256:' + '0' * 64
                else:
                    run.set_archive(run.validation, content)
                with self.assertRaises(trust.InvalidEvidence):
                    fixture.evidence().read(run.info)

    def test_compare_is_not_an_origin_and_requires_native_proof(self):
        fixture = Fixture()
        run = fixture.publish(mode='compare', event='workflow_dispatch', package='native')
        evidence = fixture.evidence()
        with self.assertRaises(trust.InvalidEvidence):
            evidence.read(run.info)
        record = evidence.read(run.info, events=('workflow_dispatch',))
        self.assertTrue(record['full'])
        self.assertEqual(evidence.origins(record), {})
        ui = next(job for job in run.jobs if job['name'].endswith(' / Check ui'))
        ui['steps'].pop()
        with self.assertRaises(trust.InvalidEvidence):
            fixture.evidence().read(run.info, events=('workflow_dispatch',))


    def test_later_push_resolves_the_original_compact_execution(self):
        fixture = Fixture()
        previous = fixture.publish(98, '2' * 40, when=NOW - 80)
        reused = {unit: result['origin'] for unit, result in previous.record['units'].items()
                  if unit not in ('core', 'version')}
        original = fixture.publish_compact(99, OLD_SHA, when=NOW - 55, reused=reused)
        compact_core = original.record['units']['core']['origin']
        current = fixture.publish_compact(reused={**reused, 'core': compact_core})
        evidence = fixture.evidence()
        origins = evidence.origins(evidence.read(current.info))
        self.assertEqual(origins, {**reused, 'core': compact_core,
                                   'version': current.record['units']['version']['origin']})
        self.assertEqual(fixture.calls[original.jobs_path], 1)
        self.assertEqual(fixture.calls[previous.jobs_path], 1)

        # A claimed execution on the compact run must not resolve its reused record.
        forged = dict(reused['ui'], sha=OLD_SHA, run_id=99, job_id=original.jobs[0]['id'],
                      completed_at=compact_core['completed_at'])
        current.record['units']['ui']['origin'] = forged
        current.refresh()
        evidence = fixture.evidence()
        self.assertNotIn('ui', evidence.origins(evidence.read(current.info)))

    def test_compact_executed_origins_use_inclusive_step_bounds_and_freshness(self):
        for when, offset, accepted in ((NOW - 30, -2, True), (NOW - 30, 1, True),
                                       (NOW - 30, -3, False), (NOW - 30, 2, False),
                                       (NOW - trust.DAY + 1, -1, False)):
            with self.subTest(when=when, offset=offset):
                fixture = Fixture()
                run = fixture.publish_compact(when=when)
                run.record['units']['version']['origin']['completed_at'] = date(when + offset)
                run.refresh()
                evidence = fixture.evidence()
                if accepted:
                    record = evidence.read(run.info)
                    self.assertEqual(evidence.origins(record)['version'], run.record['units']['version']['origin'])
                else:
                    error = (trust.UnavailableEvidence if when + offset == NOW - trust.DAY
                             else trust.InvalidEvidence)
                    with self.assertRaises(error):
                        evidence.read(run.info)

    def test_later_push_resolves_exact_parallel_version_origin(self):
        fixture = Fixture()
        previous = fixture.publish(98, '2' * 40, when=NOW - 80)
        reused = {unit: result['origin'] for unit, result in previous.record['units'].items() if unit != 'version'}
        parallel = fixture.publish_compact(99, OLD_SHA, when=NOW - 55, parallel=True, reused=reused)
        origin = parallel.record['units']['version']['origin']
        current = fixture.publish(package='not-needed', reused={'version': origin})
        evidence = fixture.evidence()
        self.assertEqual(evidence.origins(evidence.read(current.info))['version'], origin)

        parallel.record['units']['version']['origin']['completed_at'] = date(NOW - 56)
        parallel.refresh()
        evidence = fixture.evidence()
        self.assertNotIn('version', evidence.origins(evidence.read(current.info)))

    def test_standard_accepts_version_skip_only_on_nonpush(self):
        for event, package in (('workflow_dispatch', 'native'), ('push', 'universal'), ('push', 'not-needed')):
            with self.subTest(event=event, package=package):
                fixture = Fixture()
                run = fixture.publish(event=event, package=package)
                version = run.add_job(trust.VERSION, steps=[dict(step('Run units', NOW - 30), conclusion='skipped')])
                run.refresh()
                self.assertEqual(fixture.evidence().read(run.info, (event,)), run.record)
                version['conclusion'] = 'skipped'
                if event == 'push':
                    with self.assertRaises(trust.InvalidEvidence):
                        fixture.evidence().read(run.info)
                else:
                    self.assertEqual(fixture.evidence().read(run.info, (event,)), run.record)

    def test_compact_requires_first_attempt_main_push(self):
        for event, attempt in (('push', 2), ('workflow_dispatch', 1), ('schedule', 1), ('pull_request', 1)):
            with self.subTest(event=event, attempt=attempt):
                fixture = Fixture()
                run = fixture.publish_compact(attempt=attempt, event=event)
                with self.assertRaisesRegex(trust.InvalidEvidence, 'Invalid compact validation record'):
                    fixture.evidence().read(run.info, events=(event,))

    def test_job_listing_must_prove_all_pages_and_reject_duplicate_ids(self):
        fixture = Fixture()
        run = fixture.publish()
        for number in range(100):
            run.add_job(f'Synthetic check {number}')
        fixture.responses[run.jobs_path] = dict(total_count=len(run.jobs), jobs=run.jobs[:100])
        second = run.jobs_path + '&page=2'
        fixture.responses[second] = dict(total_count=len(run.jobs), jobs=run.jobs[100:])
        self.assertTrue(fixture.evidence().read(run.info)['full'])
        fixture.responses[second]['jobs'].pop()
        with self.assertRaises(trust.InvalidEvidence):
            fixture.evidence().read(run.info)
        fixture.responses[second]['jobs'].append(run.jobs[0])
        with self.assertRaises(trust.InvalidEvidence):
            fixture.evidence().read(run.info)


class ReleaseEvidenceTests(unittest.TestCase):
    def verify(self, fixture, expected_code, expected_output='', wait=False):
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / 'output'
            env = dict(SHA=SHA, REPO_ID=str(REPO_ID), GITHUB_REPOSITORY=REPO, GITHUB_OUTPUT=str(output))
            with patch.dict(os.environ, env), patch.object(trust, 'api', fixture.api), \
                    patch.object(trust, 'archive_chunks', fixture.archive), patch.object(trust.time, 'time', return_value=NOW), \
                    patch.object(trust, 'watch_run') as watch, redirect_stdout(io.StringIO()):
                self.assertEqual(trust.verify_release(), expected_code)
                if wait:
                    watch.assert_called_once_with(REPO, 100)
                else:
                    watch.assert_not_called()
            self.assertEqual(output.read_text() if output.exists() else '', expected_output)

    def test_only_the_optional_cancellation_job_may_skip_on_full_push(self):
        fixture = Fixture()
        run = fixture.publish()
        cancel = next(job for job in run.jobs if job['name'] == trust.SUPERSEDED)
        cancel['conclusion'] = 'skipped'
        self.verify(fixture, 0, 'run=100\nartifact=1002\n')
        for bad in ('failure', 'cancelled'):
            cancel['conclusion'] = bad
            self.verify(fixture, 1)
        cancel['conclusion'] = 'skipped'
        cancel['name'] = 'validation / ' + trust.SUPERSEDED
        self.verify(fixture, 1)

    def test_compact_push_accepts_skipped_cancellation_not_missing_or_failed(self):
        fixture = Fixture()
        run = fixture.publish_compact(parallel=True, unaffected=True)
        cancel = next(job for job in run.jobs if job['name'] == trust.SUPERSEDED)
        cancel['conclusion'] = 'skipped'
        self.verify(fixture, 0)
        cancel['conclusion'] = 'failure'
        self.verify(fixture, 1)
        run.jobs.remove(cancel)
        run.refresh()
        self.verify(fixture, 1)

    def test_release_reuses_only_verified_complete_package(self):
        fixture = Fixture()
        fixture.publish()
        self.verify(fixture, 0, 'run=100\nartifact=1002\n')
        fixture.responses[RUNS]['workflow_runs'][0]['status'] = 'in_progress'
        self.verify(fixture, 0, 'run=100\nartifact=1002\n', wait=True)

    def test_release_falls_back_for_absent_expired_old_and_partial(self):
        for case in ('no-run', 'no-record', 'expired-record', 'expired-package', 'no-package', 'old-names',
                     'docs', 'partial-package', 'all-units-no-package'):
            with self.subTest(case=case):
                fixture = Fixture()
                if case == 'docs':
                    fixture.publish(package='not-needed', unaffected=True)
                elif case == 'partial-package':
                    previous = fixture.publish(99, OLD_SHA)
                    fixture.publish(reused={'core': previous.record['units']['core']['origin']})
                elif case == 'all-units-no-package':
                    fixture.publish(package='not-needed')
                else:
                    run = fixture.publish()
                    if case == 'no-run':
                        fixture.responses[RUNS] = listing('workflow_runs', [])
                    elif case == 'no-record':
                        run.artifacts.remove(run.validation)
                    elif case == 'expired-record':
                        run.validation['expired'] = True
                    elif case == 'expired-package':
                        run.package['expires_at'] = date(NOW)
                    elif case == 'no-package':
                        run.artifacts.remove(run.package)
                    else:
                        run.validation['name'] = 'legacy-validation'
                        run.package['name'] = f'dmg-{SHA}'
                    run.refresh()
                self.verify(fixture, 0)

    def test_release_falls_back_for_compact_partial_with_or_without_skipped_validation(self):
        for docs_only in (False, True):
            for skipped_validation in (False, True):
                with self.subTest(docs_only=docs_only, skipped_validation=skipped_validation):
                    fixture = Fixture()
                    reused = None
                    if not docs_only:
                        previous = fixture.publish(99, OLD_SHA)
                        reused = {unit: result['origin'] for unit, result in previous.record['units'].items()
                                  if unit != 'version'}
                    run = fixture.publish_compact(reused=reused, unaffected=docs_only,
                                                  skipped_validation=skipped_validation)
                    self.verify(fixture, 0)
                    self.assertNotIn(f'{ROOT}/artifacts/{run.id * 10 + 2}/zip', fixture.calls)

    def test_release_parallel_compact_proves_partial_but_not_a_package(self):
        fixture = Fixture()
        previous = fixture.publish(99, OLD_SHA)
        reused = {unit: result['origin'] for unit, result in previous.record['units'].items() if unit != 'version'}
        for docs_only in (False, True):
            with self.subTest(docs_only=docs_only):
                run = fixture.publish_compact(parallel=True, skipped_validation=True, unaffected=docs_only,
                                              reused=None if docs_only else reused)
                evidence = fixture.evidence()
                record = evidence.read(run.info)
                origins = {} if docs_only else {**reused, 'version': run.record['units']['version']['origin']}
                self.assertEqual(evidence.origins(record), origins)
                self.verify(fixture, 0)
                self.assertNotIn(f'{ROOT}/artifacts/{run.id * 10 + 2}/zip', fixture.calls)

    def test_release_blocks_invalid_parallel_compact_proof(self):
        for case in ('false-marker', 'integer-marker', 'no-compact-marker', 'no-parallel-marker',
                     'skipped-version-job', 'wrong-version-name', 'no-version-job', 'missing-version-step',
                     'duplicate-version-step', 'wrong-origin-job', 'non-exact-origin-time', 'extra-executed-unit',
                     'no-executed-unit', 'missing-gate', 'skipped-gate', 'missing-collect', 'dmg', 'docs-executed',
                     'docs-no-version-step'):
            with self.subTest(case=case):
                fixture = Fixture()
                docs_only = case.startswith('docs-')
                previous = fixture.publish(99, OLD_SHA)
                reused = {unit: result['origin'] for unit, result in previous.record['units'].items()
                          if unit != 'version' and not (unit == 'core' and case == 'extra-executed-unit')}
                run = fixture.publish_compact(parallel=True, unaffected=docs_only,
                                              reused=None if docs_only else reused)
                version = run.jobs[-1]
                aggregate = run.jobs[0]
                origin = run.record['units']['version']['origin']
                if case == 'false-marker':
                    run.record['parallel'] = False
                elif case == 'integer-marker':
                    run.record['parallel'] = 1
                elif case == 'no-compact-marker':
                    del run.record['compact']
                elif case == 'no-parallel-marker':
                    del run.record['parallel']
                elif case == 'skipped-version-job':
                    version['conclusion'] = 'skipped'
                elif case == 'wrong-version-name':
                    version['name'] = 'validation / Check version'
                elif case == 'no-version-job':
                    run.jobs.pop()
                elif case in ('missing-version-step', 'docs-no-version-step'):
                    version['steps'].clear()
                elif case == 'duplicate-version-step':
                    version['steps'].append(version['steps'][0])
                elif case == 'wrong-origin-job':
                    origin['job_id'] = aggregate['id']
                elif case == 'non-exact-origin-time':
                    origin['completed_at'] = version['steps'][0]['started_at']
                elif case == 'no-executed-unit':
                    run.record['units']['version'].update(outcome='reused', decision='reuse', duration_ms=0,
                                                          origin=previous.record['units']['version']['origin'])
                elif case == 'missing-gate':
                    aggregate['steps'].pop(0)
                elif case == 'skipped-gate':
                    aggregate['steps'][0]['conclusion'] = 'skipped'
                elif case == 'missing-collect':
                    aggregate['steps'].pop()
                elif case == 'dmg':
                    run.add_artifact(f'dmg-{SHA}-1', 1002, b'unexpected DMG')
                elif case == 'docs-executed':
                    version['steps'][0]['conclusion'] = 'success'
                run.refresh()
                self.verify(fixture, 1)

    def test_release_blocks_invalid_compact_metadata_and_job_topology(self):
        for case in ('false-marker', 'integer-marker', 'no-marker', 'full', 'forced', 'native', 'artifact-id', 'dmg',
                     'wrong-producer', 'wrong-origin-sha', 'run-precedes-origin', 'outside-step', 'future-step',
                     'stale-forgery',
                     'failed-run', 'failed-collect', 'no-collect', 'wrong-required-name', 'skipped-docs',
                     'missing-superseded', 'active-validation', 'unexpected-success', 'unexpected-skip',
                     'regular-collector', 'regular-check', 'reused-version', 'mixed-unaffected'):
            with self.subTest(case=case):
                fixture = Fixture()
                run = fixture.publish_compact(skipped_validation=True)
                version = run.record['units']['version']
                steps = run.jobs[0]['steps']
                if case == 'false-marker':
                    run.record['compact'] = False
                elif case == 'integer-marker':
                    run.record['compact'] = 1
                elif case == 'no-marker':
                    del run.record['compact']
                elif case == 'full':
                    run.record['full'] = True
                elif case == 'forced':
                    run.record['mode'] = 'full'
                elif case == 'native':
                    run.record['package'] = 'native'
                elif case == 'artifact-id':
                    run.record['artifact_id'] = 123
                elif case == 'dmg':
                    run.add_artifact(f'dmg-{SHA}-1', 1002, b'unexpected DMG')
                elif case == 'wrong-producer':
                    version['origin']['job_id'] = run.jobs[1]['id']
                elif case == 'wrong-origin-sha':
                    version['origin']['sha'] = OLD_SHA
                elif case == 'run-precedes-origin':
                    steps[0]['started_at'] = date(NOW - 29)
                elif case == 'outside-step':
                    version['origin']['completed_at'] = date(NOW - 28)
                elif case == 'future-step':
                    steps[0]['completed_at'] = date(NOW + 1)
                elif case == 'stale-forgery':
                    version['origin']['completed_at'] = date(NOW - trust.DAY)
                elif case == 'failed-run':
                    steps[0]['conclusion'] = 'failure'
                elif case == 'failed-collect':
                    steps[1]['conclusion'] = 'failure'
                elif case == 'no-collect':
                    steps.pop()
                elif case == 'wrong-required-name':
                    run.jobs[0]['name'] = f'validation / {trust.AGGREGATE}'
                elif case == 'skipped-docs':
                    run.jobs[1]['conclusion'] = 'skipped'
                elif case == 'missing-superseded':
                    run.jobs.pop(2)
                elif case == 'active-validation':
                    run.jobs[-1]['conclusion'] = 'success'
                elif case == 'unexpected-success':
                    run.add_job('Unrelated job')
                elif case == 'unexpected-skip':
                    run.add_job('build', conclusion='skipped')
                elif case == 'regular-collector':
                    run.add_job('validation / Collect validation', steps=[step('Collect results', NOW - 25)])
                elif case == 'regular-check':
                    run.add_job('validation / Check adapters')
                elif case == 'reused-version':
                    previous = fixture.publish(99, OLD_SHA)
                    version.update(outcome='reused', decision='reuse', duration_ms=0,
                                   origin=previous.record['units']['version']['origin'])
                elif case == 'mixed-unaffected':
                    run.record['units']['core'].update(outcome='unaffected', decision='unaffected',
                                                      duration_ms=0, origin=None)
                run.refresh()
                self.verify(fixture, 1)

    def test_release_blocks_failed_or_untrusted_sources(self):
        cases = {'failed': ('conclusion', 'failure'), 'cancelled': ('conclusion', 'cancelled'),
                 'fork': ('head_repository', {'id': REPO_ID + 1}), 'pr': ('event', 'pull_request'),
                 'wrong-sha': ('head_sha', OLD_SHA), 'wrong-branch': ('head_branch', 'devel'),
                 'wrong-workflow': ('path', '.github/workflows/validation.yml')}
        for case in (*cases, 'lookup-error', 'artifact-lookup-error', 'wrong-run', 'wrong-package', 'skipped',
                     'old-attempt', 'incomplete',
                     'missing-proof', 'forged-proof-time', 'duplicate-artifact', 'package-sha', 'wrong-repo'):
            with self.subTest(case=case):
                fixture = Fixture()
                run = fixture.publish()
                summary = fixture.responses[RUNS]['workflow_runs'][0]
                if case in cases:
                    key, value = cases[case]
                    summary[key] = value
                elif case == 'lookup-error':
                    del fixture.responses[RUNS]
                elif case == 'artifact-lookup-error':
                    del fixture.responses[run.artifacts_path]
                    self.verify(fixture, 1)
                    continue
                elif case == 'wrong-run':
                    run.info['id'] += 1
                elif case == 'wrong-package':
                    run.record['artifact_id'] += 2
                elif case == 'skipped':
                    run.jobs[0]['conclusion'] = 'skipped'
                elif case == 'old-attempt':
                    run.jobs[-1]['run_attempt'] += 1
                elif case == 'incomplete':
                    run.jobs.pop(0)
                elif case == 'missing-proof':
                    run.jobs[-1]['steps'].pop()
                elif case == 'forged-proof-time':
                    run.record['units']['launch']['origin']['completed_at'] = date(NOW - 60)
                elif case == 'duplicate-artifact':
                    run.artifacts.append(copy.deepcopy(run.package))
                elif case == 'package-sha':
                    run.package['digest'] = 'sha256:' + '0' * 64
                else:
                    run.validation['workflow_run']['repository_id'] += 1
                run.refresh()
                self.verify(fixture, 1)

    def test_workflow_step(self):
        root = Path(__file__).resolve().parent.parent
        workflow = (root / '.github/workflows/release.yml').read_text()
        shell = re.search(r'^      - name: Find trusted CI package\n(?:        .*\n)*?        run: \|\n((?:          .*\n)+)',
                          workflow, re.MULTILINE)
        self.assertIsNotNone(shell)
        fixture = Fixture()
        now = int(trust.time.time())
        run = fixture.publish(when=now - 30)
        for artifact in run.artifacts:
            artifact['expires_at'] = date(now + 300)
        processed = {key: json.dumps(value).encode() for key, value in fixture.responses.items()}
        processed.update(fixture.archives)
        with tempfile.TemporaryDirectory() as temp:
            temp = Path(temp)
            index = {}
            for number, (endpoint, payload) in enumerate(processed.items()):
                data = temp / str(number)
                data.write_bytes(payload)
                index[endpoint] = str(data)
            (temp / 'index').write_text(json.dumps(index))
            gh = temp / 'gh'
            gh.write_text('#!/usr/bin/env python3\nimport json, pathlib, sys\n'
                          'index = json.loads(pathlib.Path(__file__).with_name("index").read_text())\n'
                          'if len(sys.argv) != 3 or sys.argv[1] != "api" or sys.argv[2] not in index:\n'
                          '    sys.exit(1)\n'
                          'sys.stdout.buffer.write(pathlib.Path(index[sys.argv[2]]).read_bytes())\n')
            gh.chmod(0o755)
            output = temp / 'output'
            env = dict(os.environ, PATH=f'{temp}{os.pathsep}{os.environ["PATH"]}', SHA=SHA, REPO_ID=str(REPO_ID),
                       GITHUB_REPOSITORY=REPO, GITHUB_OUTPUT=str(output), IMPACT_SCRIPT=str(root / 'ci/impact.py'))
            result = subprocess.run(['bash', '-e', '-c', shell[1]], cwd=temp, env=env, text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(output.read_text(), 'run=100\nartifact=1002\n')


if __name__ == '__main__':
    unittest.main()
