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

    def test_release_blocks_failed_or_untrusted_sources(self):
        cases = {'failed': ('conclusion', 'failure'), 'cancelled': ('conclusion', 'cancelled'),
                 'fork': ('head_repository', {'id': REPO_ID + 1}), 'pr': ('event', 'pull_request'),
                 'wrong-sha': ('head_sha', OLD_SHA), 'wrong-branch': ('head_branch', 'devel'),
                 'wrong-workflow': ('path', '.github/workflows/validation.yml')}
        for case in (*cases, 'lookup-error', 'wrong-run', 'wrong-package', 'skipped', 'old-attempt', 'incomplete',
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
