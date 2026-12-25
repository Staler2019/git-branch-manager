# chore-ci-skip-heavy-jobs-for-non-code — 只改文件與設定的 PR 不跑重量級 CI

## Situation

- #234 只改 `.gitignore` 與 `app_flutter/.idea/app_flutter.iml`，但 `main` 的 ruleset 要求 ci.yml 的 8 個重量級 check 才能 merge。使用者問：「is it necessary to token so many step to merge into main, or i just check before release is better」。
- `release.yml:13-16` 在 push 到 main 時觸發，`release.yml:49-56` 的 `default_bump: patch` 讓每次 merge 都發版；最近 6 次 release run 各對應一次 merge（`gh run list --workflow release.yml`）。所以「只在 release 前檢查」等於放掉 merge 前的閘門，沒有被採用。
- main 的 ruleset required checks：Format and layering、Commit messages、Thread sanitizer、Sanitizers (asan+ubsan)、Flutter UI - Linux/Windows/macOS (arm64)、capi (FFI) - Linux/Windows/macOS (arm64)、Dart format。
- 改動前量測（最近 3 次成功 ci.yml run，2026-12-04 至 05）：總時間 23–28 分鐘，合計約 90–100 job-分鐘，最長是 Flutter UI - macOS 的 23–27 分鐘。
- `[CI-required-checks-need-a-run]`：workflow 層 `paths:` 會讓 required check 缺席，PR 變 BLOCKED，所以只能在 job 層或 step 層跳過。

## Task

- 使用者裁示（AskUserQuestion，2026-12-25）：跳過清單選「保守清單」，即 `docs/**`、`.claude/` 以外的 `*.md`、任何位置的 `.gitignore`、`app_flutter/.idea/**`；`scripts/`、`.claude/` 不列入。
- 使用者裁示：分類邏輯用腳本（`scripts/check-ci-scope.py`），不寫在 ci.yml 內，因為腳本可以單元測試。
- 使用者裁示：驗收用 #234，等本 PR merge 後實測。
- cq.yml 的 job 不受影響，一律照跑。

## Action

1. `scripts/check-ci-scope.py` 與 `scripts/test_check_ci_scope.py`：路徑清單為空或有任何清單外路徑就印 `true`，只有全部在清單內才印 `false`。cq.yml 新增 step 跑這份測試。
2. ci.yml 新增 `changes` job：取 `git diff --name-only --no-renames "$BASE...$HEAD_SHA"`，分類器取自 base 的 `scripts/check-ci-scope.py`；base 沒有就 `heavy=true`。
3. `sanitizers`、`thread-sanitizer` 用 job 層 `if:` 跳過。
4. `capi-build`、`flutter-ci` 兩個 matrix job 照常啟動，每個 step 以 `env.HEAVY == 'true'` 閘門，讓展開後的 check 名稱維持 `capi (FFI) - Linux` 這樣。`Require crash dumps` 也加閘門，否則跳過時找不到 dump 會變紅。
5. 只有 `heavy` 明確為 `false` 才跳過；`changes` 失敗或輸出空字串都跑完整 matrix（fail-safe）。
6. plan-verifier 第一輪 REVISE 的 blocker 與處置：
   - 分類器原本跑 PR checkout 下來的那份，改壞的分類器會替自己放行；改為跑 base 的那份，並新增 A2b 驗證。
   - diff 原本假設 checkout 落在 merge commit（`HEAD^1 HEAD`），該前提在 repo 內無紀錄；改用 `cq.yml` 既有的 base.sha / head.sha 與 `fetch-depth: 0`。
   - 另外兩項修正：commit 4 只記 merge 前的事實；A3 的 YAML 檢查改用 ruby，因為本機沒有 actionlint 與 PyYAML。

7. 規則檔（commit 4）：直接寫入被 `guard-memory-writes.py` 擋下，改走 `memory.py rule-edit`。memory-steward 判定不加新行（檔案會超過 L1 上限 6,000），使用者裁示「加入後 送memory agent調整」。新句併入 `[CI-required-checks-need-a-run]` 既有的 Do 行（區塊上限 4 個欄位，另起一行會成為第 5 個），被推翻的舊句以刪除線保留；另刪三處已在別處可見的事實：`[CI-dart-sdk-floor]` 的 pin 位置清單（`cq.yml` 的 step "every Flutter pin names the same version" 會印出）、`[CI-no-ctest-timeout]` 的 timeout 歷史（`ci.yml` timeout 註解）與 perf-nightly 的 30（`perf-nightly.yml` 本身）。以 memory.py 同一組驗證依序模擬：5,958 → 5,987 字元。

## Result

- 本機：單元測試 12 個案例綠；mutation 檢查 3 個（空清單回 false、前綴比對少斜線、拿掉 `.claude/` 排除），第 1 個使 2 個測試紅、其餘各 1 個。A2b 的 2 個 mutation（信任 PR 那份分類器、拿掉 `git cat-file` 分支）各使 1 個案例紅。
- 未查證的外部行為，由 merge 後的 #234 驗收補上，結果另記：
  - E1：被 job 層 `if:` 跳過的 job 回報 Success，可以滿足 required check（依記憶的 GitHub 文件）。只用在 ASan 與 TSan 兩個非 matrix job；若 #234 上這兩個 check 不是綠的或 PR 仍 BLOCKED，改成 step 層閘門。
  - E2：被 job 層 `if:` 跳過的 matrix job，check 名稱可能不展開成 `capi (FFI) - Linux`，而是未展開的 `${{ matrix.name }}`，讓 required check 缺席。設計已避開，matrix job 不在 job 層跳過，不依賴 E2 成立與否。
- 殘留風險：PR 自己改 ci.yml 拿掉閘門，CI 無法擋，要靠 review。
- 本 PR 改到 ci.yml 與 `scripts/`，`Change scope` 預期輸出 `true`，13 個檢查完整執行；結果與 #234 的驗收記錄屬於 merge 後的下一個 round。

- #234 的改動前量測（ci.yml run 51785628075，head `d1a06c5d`，`gh run view 51785628075 --json jobs,createdAt,updatedAt,headSha`）：總時間 22.3 分鐘；8 個 job 合計 6,075 秒，即 101.2 job-分鐘；最長為 Flutter UI - Windows 1,336 秒、Flutter UI - macOS 1,322 秒。只改 `.gitignore` 與 `.iml` 的 PR 付出的就是這些。
- 主 session 的 G2 覆核：`check-ci-scope.py` 跑 4 個 mutation（加上 all→any），4 個都轉紅，合計 5 個測試紅；ci.yml 的 `Classify changed paths` 跑 3 個 mutation（加上 diff 兩端同為 head），3 個都轉紅，A2b 案例紅 3 個。

- merge 後的驗收（U2 補記，2026-12-25）：
  - A4（PR #235，ci.yml run 51792265971，head `89bc1226`）：base `9a87746c` 上沒有 `scripts/check-ci-scope.py`，`Change scope` 走 `heavy=true` 分支；ci.yml 9 個 job 與 cq.yml 4 個 job 共 13 項全綠（另有 GitGuardian 1 項，`gh pr checks 235` 共 14 項皆 pass），Flutter UI - macOS 1,296 秒；ci.yml 9 個 job 合計 5,218 秒 = 87.0 job-分鐘。
  - A5（#235 merge 後把 main 合進 #234 的分支，merge commit `72806750`，parents `d1a06c5d`、`ede8a46f`；ci.yml run 51796360131，event `pull_request`）：11 個 required check 中 9 個 pass、2 個 skipping（ASan、TSan）；ci.yml 的 6 個 matrix job 各 3–9 秒，建置與測試 step 全部 `skipped`；PR 為 `CLEAN MERGEABLE`，量測當時 #234 尚未 merge（之後於 2026-12-25T14:34:35Z merge，`93338f8f`）；cq.yml 4 個 job 照常執行。ci.yml 9 個 job 合計 40 秒 = 0.7 job-分鐘，改動前同一個 PR 是 101.2。
  - E1 成立：被 job 層 `if:` 跳過的 job（`skipping`）滿足 required check；`[CI-required-checks-need-a-run]` 的「unverified」以刪除線改為「true」。E2 未測：設計不在 job 層跳過 matrix job，沒有走到。
