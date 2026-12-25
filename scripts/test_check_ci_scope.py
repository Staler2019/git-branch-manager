#!/usr/bin/env python3
"""check-ci-scope.py 的單元測試。從 repo 根目錄跑：
python3 scripts/test_check_ci_scope.py"""
import importlib.util, os, sys, unittest

sys.dont_write_bytecode = True  # 不在 scripts/ 留下 __pycache__

_spec = importlib.util.spec_from_file_location(
    'scope', os.path.join(os.path.dirname(__file__), 'check-ci-scope.py'))
scope = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(scope)


class NeedsHeavyJobs(unittest.TestCase):
    def heavy(self, *paths):
        return scope.needs_heavy_jobs(list(paths))

    def test_empty_list_is_heavy(self):
        self.assertTrue(self.heavy())

    def test_only_blank_lines_is_heavy(self):
        self.assertTrue(self.heavy('', '  '))

    def test_docs_only_is_light(self):
        self.assertFalse(self.heavy('docs/x.md'))

    def test_markdown_anywhere_is_light(self):
        self.assertFalse(self.heavy('README.md'))
        self.assertFalse(self.heavy('app_flutter/integration_test/README.md'))

    def test_claude_dir_markdown_is_heavy(self):
        self.assertTrue(self.heavy('.claude/rules/x.md'))

    def test_gitignore_anywhere_is_light(self):
        self.assertFalse(self.heavy('.gitignore'))
        self.assertFalse(self.heavy('app_flutter/.gitignore'))

    def test_idea_is_light(self):
        self.assertFalse(self.heavy('app_flutter/.idea/app_flutter.iml'))

    def test_source_is_heavy(self):
        self.assertTrue(self.heavy('src/core/x.cpp'))

    def test_mixed_is_heavy(self):
        self.assertTrue(self.heavy('docs/x.md', 'src/x.cpp'))

    def test_workflow_is_heavy(self):
        self.assertTrue(self.heavy('.github/workflows/ci.yml'))

    def test_scripts_is_heavy(self):
        self.assertTrue(self.heavy('scripts/x.py'))

    def test_prefix_match_needs_the_slash(self):
        self.assertTrue(self.heavy('docs'))
        self.assertTrue(self.heavy('docsx/a.txt'))


if __name__ == '__main__':
    unittest.main()
