#!/usr/bin/env python3
"""ci.yml 的 `CI result` job：main 的 ruleset 只要求它，所以它是 ci.yml 唯一的閘門。

用法：NEEDS='${{ toJSON(needs) }}' python3 scripts/check-ci-needs.py <workflow> <自己的 job id>
任何一項不成立就 exit 1：
- `needs` 列出 workflow 裡其他每一個 job。漏列的 job 失敗也擋不住合併。
- 每個 job 都是 success。skipped 只在 `changes` 成功且輸出 heavy=false（只改文件的 PR）
  時允許，`changes` 自己被跳過也不行：被跳過的 job 在 ruleset 眼中算通過，所以不能讓其他原因的 skip 混過去。
"""
import json
import os
import re
import sys

SCOPE_JOB = 'changes'
_JOB_KEY = re.compile(r'^  ([A-Za-z0-9_-]+):\s*$')


def workflow_jobs(text: str) -> set[str]:
    """`jobs:` 底下第一層的 job id。不用 PyYAML：runner 與本機不保證有。"""
    jobs: set[str] = set()
    inside = False
    for line in text.splitlines():
        if not line.strip() or line.lstrip().startswith('#'):
            continue
        if not line.startswith(' '):
            inside = line.rstrip() == 'jobs:'
            continue
        m = _JOB_KEY.match(line)
        if inside and m:
            jobs.add(m.group(1))
    return jobs


def problems(needs: dict, jobs: set[str], self_id: str) -> list[str]:
    out = [f'{job}: not in {self_id}.needs'
           for job in sorted(jobs - {self_id} - needs.keys())]
    scope = needs.get(SCOPE_JOB, {})
    non_code = (scope.get('result') == 'success'
                and scope.get('outputs', {}).get('heavy') == 'false')
    for job in sorted(needs):
        res = needs[job].get('result')
        if res == 'success':
            continue
        if res == 'skipped' and non_code:
            continue
        out.append(f'{job}: {res}')
    return out


def main() -> None:
    workflow, self_id = sys.argv[1], sys.argv[2]
    with open(workflow, encoding='utf-8') as f:
        jobs = workflow_jobs(f.read())
    found = problems(json.loads(os.environ['NEEDS']), jobs, self_id)
    for p in found:
        print(f'::error::{p}')
    if not found:
        print('every job passed' + ('' if jobs else ' (no jobs parsed)'))
    sys.exit(1 if found or not jobs else 0)


if __name__ == '__main__':
    main()
