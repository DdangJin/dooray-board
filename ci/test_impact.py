import copy
import subprocess
import sys
import tempfile
from pathlib import Path
import unittest
from unittest.mock import patch
from datetime import datetime, timezone

import impact as ci


class LaneLogs(unittest.TestCase):
    def test_parallel_children_keep_identifiers_intact(self):
        with tempfile.TemporaryDirectory() as directory:
            script = """
import impact, sys
swift = '''from pathlib import Path
import time
print('test-', end='', flush=True)
Path('ready').touch()
while not Path('done').exists(): time.sleep(0.01)
print('name')'''
shell = '''from pathlib import Path
import time
while not Path('ready').exists(): time.sleep(0.01)
print('shell-case', flush=True)
Path('done').touch()'''
impact.execute_pair({'core': [sys.executable, '-c', swift], 'lifecycle': [sys.executable, '-c', shell]}, 'core', '.')
"""
            result = subprocess.run([sys.executable, '-c', script], cwd=directory, timeout=10,
                                    env=dict(ci.ENV, PYTHONPATH=str(Path(__file__).resolve().parent)),
                                    text=True, stdout=subprocess.PIPE, check=True)
            self.assertEqual(result.stdout.splitlines(), ['test-name', 'shell-case'])


class Selection(unittest.TestCase):
    def setUp(self):
        self.now = 1800000000
        self.current = dict(schema=1, sha='a' * 40, run_id=12, attempt=1, mode='auto')
        self.keys = dict.fromkeys((*ci.UNITS, 'policy', 'package'), 'f' * 64)
        self.origin = dict(sha='b' * 40, run_id=11, attempt=1, job_id=2,
                           completed_at=self.stamp(86399), environment='e' * 64)
        self.previous = dict(sha='b' * 40, full=True, policy=self.keys['policy'],
                             units={u: dict(input=self.keys[u]) for u in ci.UNITS})
        self.origins = {u: self.origin.copy() for u in ci.UNITS}

    def stamp(self, age):
        return datetime.fromtimestamp(self.now - age, timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')

    def plan(self, changed=(), package=False, docs=False, enabled=True):
        return ci.select(self.current, self.keys, True, self.now, self.previous,
                         self.origins, (set(changed), package, docs), enabled)

    def test_readme(self):
        plan = self.plan(['version'])
        self.assertEqual([u for u, row in plan['units'].items() if row['decision'] == 'run'], ['version'])
        self.assertEqual(plan['package'], 'not-needed')
        self.assertEqual(ci.lane_runs(plan, 'core', 'e' * 64, self.now), [])
        self.assertEqual(set(ci.lane_runs(plan, 'core', 'd' * 64, self.now)), set(ci.LANES['core']))
        self.assertEqual(set(ci.lane_runs(plan, 'core', 'e' * 64, self.now + 1)), set(ci.LANES['core']))

    def test_boundaries(self):
        for age in (-1, 86400):
            self.origins['core']['completed_at'] = self.stamp(age)
            self.assertEqual(self.plan()['units']['core']['decision'], 'run')
        self.keys['ui'] = '1' * 64
        self.assertEqual(self.plan()['units']['ui']['decision'], 'run')
        self.assertEqual(self.plan(enabled=False)['package'], 'universal')
        self.assertTrue(ci.documents_only(self.plan(docs=True)) is False)
        self.assertFalse(ci.documents_only(self.plan(docs=True, package=True)))

    def test_document_only_requires_full_evidence(self):
        self.assertTrue(ci.documents_only(self.plan(docs=True)))
        self.previous['full'] = False
        self.assertFalse(ci.documents_only(self.plan(docs=True)))

    def test_compare_forces_every_unit(self):
        self.current['mode'] = 'compare'
        plan = self.plan(['version'], enabled=False)
        self.assertEqual(set(plan['candidate_units']), set(ci.UNITS) - {'version'})
        self.assertTrue(all(r['decision'] == 'run' for r in plan['units'].values()))

    def test_document_expiry_and_forced_push(self):
        with self.assertRaises(ValueError):
            ci.aggregate(self.plan(docs=True), [], [], None, self.now + 1)
        with self.assertRaises(ValueError):
            ci.previous_run(self.current, self.keys, 'push', {'forced': True}, self.now)
        self.previous['full'] = False
        self.assertEqual(self.plan(docs=True)['package'], 'universal')

    def test_eligibility_requires_recent_comparison(self):
        common = dict(status='completed', conclusion='success', updated_at=self.stamp(1))
        push = dict(common, id=11, run_number=1, event='push', head_sha=self.previous['sha'])
        dispatch = dict(common, id=15, run_number=2, event='workflow_dispatch')
        payload = dict(forced=False, before=push['head_sha'], after=self.current['sha'], ref='refs/heads/main')
        runs = {'push': [push], 'schedule': [], 'workflow_dispatch': [dispatch]}
        comparison = dict(self.previous, mode='compare', candidate_units=list(ci.UNITS))
        with patch.dict(ci.ENV, GITHUB_REPOSITORY='fixture/repo', REPO_ID='10'), \
                patch.object(ci, 'runs_for', side_effect=lambda q: runs[q.split('=')[-1]]), \
                patch.object(ci, 'ancestor'), patch('trust.Evidence') as evidence, \
                patch('inputs.snapshot', return_value=self.keys), \
                patch('inputs.changes', return_value=({'version'}, False, False)):
            evidence.return_value.read.side_effect = lambda r, **kw: comparison if kw else self.previous
            evidence.return_value.origins.return_value = self.origins
            args = self.current, self.keys, 'push', payload, self.now
            self.assertEqual(ci.previous_run(*args)[2][0], {'version'})
            for field, value in [('candidate_units', []), ('policy', '0' * 64), ('full', False)]:
                with patch.dict(comparison, {field: value}), self.assertRaises(ValueError):
                    ci.previous_run(*args)
            with patch.dict(dispatch, updated_at=self.stamp(86400)), self.assertRaises(ValueError):
                ci.previous_run(*args)
            runs['workflow_dispatch'] = []
            with self.assertRaises(ValueError):
                ci.previous_run(*args)

    def test_history_barriers(self):
        current = dict(id=12, run_number=15, event='push')
        good = dict(id=11, run_number=14, event='push', status='completed', conclusion='success')
        for conclusion in ('failure', 'cancelled', None):
            bad = dict(good, id=13, run_number=16, conclusion=conclusion)
            with self.assertRaises(ValueError):
                ci.history([current, good, bad], 12)
            with self.assertRaises(ValueError):
                ci.history([good, dict(bad, event='schedule')], 12)
        with self.assertRaises(ValueError):
            ci.history([], 12)
        self.assertEqual(ci.history([good, current], 12)[0], good)

    def reports(self, plan):
        reports, jobs = [], []
        for n, (lane, units) in enumerate(ci.LANES.items(), 1):
            runs = ci.lane_runs(plan, lane, 'e' * 64, self.now)
            reports.append(dict(self.current, lane=lane, environment='e' * 64,
                                units={u: 42 for u in runs}, started=self.now))
            jobs.append(dict(id=n, name='validation / Check ' + lane, conclusion='success',
                             status='completed', run_id=12, run_attempt=1, head_sha=self.current['sha'],
                             steps=[dict(name='Run units', conclusion='success', status='completed',
                                         completed_at=self.stamp(0))]))
        return reports, jobs

    def test_compact_routes_only_proven_document_changes(self):
        plan = self.plan(['version'])
        self.assertEqual(ci.compact_route(plan), 'version')
        self.assertEqual(ci.compact_route(self.plan(docs=True)), 'docs')
        for other in (self.plan(['core']), self.plan(['version'], True), self.plan(enabled=False),
                      self.plan(['version', 'ui']), dict(plan, mode='compare'), dict(plan, attempt=2)):
            self.assertEqual(ci.compact_route(other), '')
        self.origins.pop('launch')
        self.assertEqual(ci.compact_route(self.plan(['version'])), '')

    def test_compact_record_binds_live_job_and_cannot_authorize_release(self):
        plan = self.plan(['version'])
        job = dict(id=123, run_id=12, run_attempt=1, head_sha=self.current['sha'],
                   name='Build, Test & Static Invariants', status='in_progress')
        report = dict(self.current, environment='e' * 64, started=self.now,
                      completed_at=self.stamp(0), units={'version': 7})
        record = ci.compact_record(plan, report, job, self.now)
        self.assertFalse(record['full'])
        self.assertTrue(record['compact'])
        self.assertEqual(record['units']['version']['origin']['job_id'], 123)
        self.assertEqual(record['units']['core']['origin'], self.origin)
        with self.assertRaises(ValueError):
            ci.proof(record, self.current, 71)
        for bad in (dict(report, units={}), dict(report, units={'version': 0, 'ui': 3}),
                    dict(report, environment='a' * 64), dict(report, attempt=2)):
            with self.assertRaises(ValueError):
                ci.compact_record(plan, bad, job, self.now)
        for bad in (dict(job, run_id=99), dict(job, head_sha='b' * 40), dict(job, name='Other')):
            with self.assertRaises(ValueError):
                ci.compact_record(plan, report, bad, self.now)
        with self.assertRaises(ValueError):
            ci.compact_record(plan, report, job, self.now + 1)
        expired = dict(report, environment='a' * 64, units=dict.fromkeys(ci.UNITS, 2))
        result = ci.compact_record(plan, expired, job, self.now)
        self.assertTrue(all(r['outcome'] == 'executed' for r in result['units'].values()))
        self.assertFalse(result['full'])

    def test_compact_rechecks_every_invalidated_target(self):
        plan = self.plan(['version'])
        for env, expected in [('e' * 64, {'version'}), ('a' * 64, set(ci.UNITS))]:
            with patch.dict(ci.ENV, COMPACT='version', RUNNER_OS='macOS', BEFORE=plan['base_sha'],
                            GITHUB_EVENT_NAME='push'), patch.object(ci, 'load_plan', return_value=plan), \
                    patch.object(ci, 'identity', return_value=self.current), patch.object(ci, 'save') as save, \
                    patch.object(ci, 'temp'), patch.object(ci.time, 'time', return_value=self.now), \
                    patch.object(ci, 'environment', return_value=env), patch('inputs.check_graph') as graph, \
                    patch.object(ci, 'execute_units', side_effect=lambda units, _: dict.fromkeys(units, 7)):
                ci.run_compact()
                self.assertEqual(set(save.call_args.args[1]['units']), expected)
                self.assertEqual(graph.called, 'core' in expected)

    def test_compact_docs_cannot_refresh_origins(self):
        plan = self.plan(docs=True)
        record = ci.compact_record(plan, None, None, self.now)
        self.assertTrue(all(row['origin'] is None and row['outcome'] == 'unaffected'
                            for row in record['units'].values()))
        with self.assertRaises(ValueError):
            ci.compact_record(plan, None, None, self.now + 1)

    def test_aggregate(self):
        plan = self.plan(['version'], True)
        reports, jobs = self.reports(plan)
        result = ci.aggregate(plan, reports, jobs, 71, self.now)
        self.assertFalse(result['full'])
        self.assertEqual(result['units']['ui']['origin'], self.origin)
        with self.assertRaises(ValueError):
            ci.proof(result, self.current, 71)
        for bad in ([], reports[:2], reports + reports[:1], [dict(reports[0], attempt=2)] + reports[1:],
                    [dict(reports[0], schema=2)] + reports[1:]):
            with self.assertRaises(ValueError):
                ci.aggregate(plan, bad, jobs, 71, self.now)
        for bad in ([], jobs + jobs[:1], [dict(jobs[0], conclusion='skipped')] + jobs[1:]):
            with self.assertRaises(ValueError):
                ci.aggregate(plan, reports, bad, 71, self.now)
        with self.assertRaises(ValueError):
            ci.aggregate(plan, reports, jobs, 71, self.now + 1)
        reports[1]['units'].clear()
        with self.assertRaises(ValueError):
            ci.aggregate(plan, reports, jobs, 71, self.now)

    def test_full(self):
        plan = self.plan(enabled=False)
        result = ci.aggregate(plan, *self.reports(plan), 71, self.now)
        self.assertTrue(result['full'])
        ci.proof(result, self.current, 71)
        for key, value in [('artifact_id', 72), ('package', 'native'), ('full', False)]:
            with self.assertRaises(ValueError):
                ci.proof(dict(result, **{key: value}), self.current, 71)
        forged = copy.deepcopy(result)
        forged['units']['core']['origin'] = self.origin
        with self.assertRaises(ValueError):
            ci.proof(forged, self.current, 71)

    def test_skips(self):
        states = dict(documentation='success', swift='success', package='skipped', build='skipped')
        ci.check_states(self.plan(['version']), states)
        with self.assertRaises(ValueError):
            ci.check_states(self.plan(['version']), dict(states, swift='skipped'))
        with self.assertRaises(ValueError):
            ci.check_states(self.plan(enabled=False), states)
        ci.check_states(self.plan(docs=True), dict(states, swift='skipped'))
