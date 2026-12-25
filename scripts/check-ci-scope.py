#!/usr/bin/env python3
"""判斷一個 PR 是否需要 ci.yml 的重量級 job。

stdin：換行分隔的、PR 改到的路徑。stdout：`true`（要跑完整 matrix）或 `false`
（只改了保守清單內的檔案，可以跳過）。fail-safe 方向：空清單、任何一個清單外的
路徑，都是 `true`。
"""
import sys

# 保守清單。每一條都必須是「改了它不可能改變任何 build / test 結果」的路徑。
# `scripts/`、`.claude/`、`.github/` 刻意不列入：它們會被 CI 或 session 讀取。
LIGHT_DIR_PREFIXES = (
    'docs/',             # 文件；沒有 build 讀它
    'app_flutter/.idea/',  # IDE 專案檔；flutter / cmake 不讀
)
LIGHT_BASENAMES = ('.gitignore',)  # 只影響 git 的追蹤，不影響 checkout 後的建置
LIGHT_SUFFIXES = ('.md',)          # 說明文字；但 `.claude/` 底下的由 session 載入，不算


def is_light(path: str) -> bool:
    if '.claude' in path.split('/'):
        return False
    if path.startswith(LIGHT_DIR_PREFIXES):
        return True
    if path.rsplit('/', 1)[-1] in LIGHT_BASENAMES:
        return True
    return path.endswith(LIGHT_SUFFIXES)


def needs_heavy_jobs(paths: list[str]) -> bool:
    paths = [p.strip() for p in paths if p.strip()]
    if not paths:
        return True
    return not all(is_light(p) for p in paths)


def main() -> None:
    paths = sys.stdin.read().splitlines()
    print('true' if needs_heavy_jobs(paths) else 'false')


if __name__ == '__main__':
    main()
