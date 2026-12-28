#!/usr/bin/env python3
"""check-ci-needs.py 的單元測試。從 repo 根目錄跑：
python3 scripts/test_check_ci_needs.py"""
import importlib.util, os, sys, unittest

sys.dont_write_bytecode = True  # 不在 scripts/ 留下 __pycache__

_spec = importlib.util.spec_from_file_location(
    'result', os.path.join(os.path.dirname(__file__), 'check-ci-needs.py'))
result = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(result)

WORKFLOW = """name: ci
on:
  pull_request:
jobs:
  changes:
    name: Change scope
    outputs:
      heavy: x
  build:
    strategy:
      matrix:
        include:
          - { name: Linux }
  ci-result:
    needs: [changes, build]
"""
JOBS = {'changes', 'build', 'ci-result'}


def needs(heavy='true', **results):
    out = {'changes': {'result': 'success', 'outputs': {'heavy': heavy}}}
    for job, res in results.items():
        out[job] = {'result': res, 'outputs': {}}
    return out


class WorkflowJobs(unittest.TestCase):
    def test_reads_top_level_job_ids_only(self):
        self.assertEqual(result.workflow_jobs(WORKFLOW), JOBS)

    def test_stops_at_the_next_top_level_key(self):
        text = WORKFLOW + "defaults:\n  run:\n    shell: bash\n"
        self.assertEqual(result.workflow_jobs(text), JOBS)


class Problems(unittest.TestCase):
    def check(self, n):
        return result.problems(n, JOBS, 'ci-result')

    def test_all_success_passes(self):
        self.assertEqual(self.check(needs(build='success')), [])

    def test_skip_on_a_non_code_pr_passes(self):
        self.assertEqual(self.check(needs('false', build='skipped')), [])

    def test_skip_on_a_code_pr_fails(self):
        self.assertEqual(self.check(needs('true', build='skipped')), ['build: skipped'])

    def test_skip_when_scope_gave_no_answer_fails(self):
        n = needs(build='skipped')
        n['changes'] = {'result': 'failure', 'outputs': {}}
        self.assertIn('build: skipped', self.check(n))

    def test_skip_when_scope_output_is_empty_fails(self):
        self.assertEqual(self.check(needs('', build='skipped')), ['build: skipped'])

    def test_failure_fails(self):
        self.assertEqual(self.check(needs(build='failure')), ['build: failure'])

    def test_cancelled_fails(self):
        self.assertEqual(self.check(needs(build='cancelled')), ['build: cancelled'])

    def test_scope_job_itself_skipped_fails(self):
        n = needs('false', build='skipped')
        n['changes']['result'] = 'skipped'
        self.assertEqual(self.check(n), ['build: skipped', 'changes: skipped'])

    def test_job_missing_from_needs_fails(self):
        self.assertEqual(self.check(needs()), ['build: not in ci-result.needs'])


if __name__ == '__main__':
    unittest.main(verbosity=2)
