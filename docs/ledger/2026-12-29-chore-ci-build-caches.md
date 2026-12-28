# chore/ci-build-caches — C++ 建置加 ccache，Flutter SDK 與 pub 加快取

## Situation

- 使用者問：「reference epubImageExtractor,add or use same pub get cache to reduce time ? is that practical?」，後續擴大成整個 ci.yml 的時間檢查。
- 改動前量測（ci.yml run 51801683419，head `91587ec0`，attempt 2，無任何快取）：
  - flutter-action 每個 job 44–85 秒，`flutter pub get` 7–28 秒。
  - C++ 建置 189–294 秒；ctest 逐一執行，Windows 368 秒、macOS 204 秒、Linux 93 秒。
  - job 時間：capi Linux 451 秒、capi Windows 771 秒、capi macOS 520 秒、ASan 463 秒、TSan 326 秒、Flutter UI Linux 856 秒、Windows 804 秒、macOS 1,415 秒。
- 最近 30 次 merge 中 13 次沒有改 C++；17 次有改的，重建 212 個 object 中的 1–126 個。所以 C++ 建置大多是重複編譯沒變的檔案。
- macOS Flutter UI（run 47475966150）：`flutter test` 1,204 秒、`flutter build macos` 156 秒。5,123 個測試、456 個檔案，testWidgets 佔 930 秒（87%）；最慢的單一檔案是 `selection_edge_scroll_test.dart`，101 秒。
- GitHub Actions 的快取範圍：PR 只能還原自己 ref（`refs/pull/N/merge`）或 default branch 的快取。ci.yml 只在 `pull_request` 觸發，所以 main 上從來沒有快取，每個新 PR 的第一次 push 都是冷建置。

## Task

- 使用者裁示：不把測試分片到新的 runner；不加 `-j`（「之前試過受限於 runner cpu數量 沒有太大效果」）；不看單一慢測試檔。
- 使用者裁示：「開分支做 ccache （main branch ok)和 Flutter SDK、pub 快取」。「main branch ok」允許在 push 到 main 時預熱快取。
- 使用者裁示：選項 a，三個 OS 都開 Flutter SDK 與 pub 快取。
- 使用者裁示：「我先核准，你寫ledger時順便驗」，cache-warm 在 main 上的驗證併入本 ledger。

## Action

1. `87139b01`：`CMakePresets.json` 的 base cacheVariables 加 `CMAKE_MSVC_DEBUG_INFORMATION_FORMAT=$<$<CONFIG:Debug,RelWithDebInfo>:Embedded>`，把 MSVC 的除錯資訊從 `/Zi` 改成 `/Z7`。
   - 原因：`/Zi` 會讓編譯時共用一個 PDB，ccache 無法快取（ccache wiki：「Do not use `/Zi` debugging (`/Z7` is okay)」）。`/Z7` 把除錯資訊放進各個 .obj，最後的 PDB 仍由 linker 的 `/debug` 產生（CMake 4.5.2 `Windows-MSVC.cmake:338-342`，RelWithDebInfo 的 linker flags 含 `/debug`）。
   - 這個變數要 CMP0141 為 NEW；本機以 `cmake_minimum_required(VERSION 3.25)` 測過，CMP0141 為 NEW。
2. `0941c9d9`：sanitizers、capi-build、thread-sanitizer 三個 job 加上 `hendrikmuhs/ccache-action@d13549f8`（v1.2.28），key 分別是 `asan-ubsan`、`capi-${{ runner.os }}`、`tsan`；建置 step 的 env 設 `CMAKE_C_COMPILER_LAUNCHER`、`CMAKE_CXX_COMPILER_LAUNCHER` 為 `ccache`。
   - 這個 action 還原時以 `ccache-<key>-` 為前綴找最新的一份，儲存時在 key 後面加時間戳，所以改了 C++ 的 PR 也能還原到舊的快取，只重編改到的檔案。
3. `6ddc6096`：新增 `.github/workflows/cache-warm.yml`，在 push 到 main 與 `workflow_dispatch` 時建置同樣 5 組設定（capi ×3 OS、asan-ubsan、tsan），並在 capi 的 3 個 OS 上跑 `flutter pub get`，讓 main 上有快取可給 PR 還原。pub get 一定要跑，否則存下的 pub 快取是空的。
4. `98224b8e`：ci.yml 的兩處、cq.yml 的一處 flutter-action 加 `cache: true`，同時還原 SDK 與 pub 快取。pub 快取的 key 含 `hashFiles('**/pubspec.lock')`，只比對完整 key、沒有 restore-keys。
5. `e20f243f` → `911aad78`：曾改成 SDK 快取只留 Linux、pub 快取三個 OS 都開，量測後改回三個 OS 都開。e20f243f 的 commit message 第 3 點把 pub get 變快歸因給 pub 快取，這是錯的；911aad78 的 message 與 ci.yml 的註解已更正，PR #237 內文以刪除線改寫。
6. PR #237 於 2026-12-28T16:55:22Z merge（`63ab8de1`）。

## Result

- ccache，同一個 commit 冷建置與熱建置（run 52293673592，attempt 1 → attempt 3）：

  | job | 建置+測試 step | ccache 命中 |
  |---|---|---|
  | capi Linux | 320 → 100 秒 | 216/217 |
  | capi Windows | 828 → 536 秒 | 219/223，全部為 direct hit；`/Z7` 生效，224 個中 223 個可快取 |
  | ASan | 404 → 156 秒 | 216/217 |
  | TSan | 326 → 150 秒 | 216/217 |

  每份 ccache 72–114 MB。Windows 用的是 runner 預裝的 Strawberry ccache 4.9.1。
- capi macOS（run 52309369949，job 161877320217）：還原 `ccache-capi-macOS-2026-12-28T12:35:10.734Z`，命中 216/217。從 log 時間戳看，configure 加建置約 15 秒（16:45:35 → 16:45:50），ctest 203.63 秒（`Total Test time (real)`），1241 個測試全過。
- Flutter 在 Windows 上，flutter-action 加 `flutter pub get` 的時間：

  | 設定 | 秒 | run |
  |---|---|---|
  | 無快取 | 68–95 | 51801683419 |
  | SDK + pub | 70–82 | 52293673592 attempt 3、52309369949 |
  | 只開 pub | 113–148 | 52305081479 |

  只開 pub 反而更慢。在 run 52305081479，pub 快取還原 21 秒（其中 tar 20 秒），SDK 下載 65 秒，pub get 23 秒。新下載的 SDK 會在第一次 `flutter pub get` 時建置 flutter tool；SDK 有快取時 pub get 只要 2–4 秒。所以 pub get 變快是 SDK 快取的效果，不是 pub 快取的。
- 最終 head `911aad78`（run 52309369949，attempt 7）與改動前（run 51801683419）的 job 時間，單位秒：

  | job | 改動前 | 改動後 |
  |---|---|---|
  | capi Linux | 451 | 161 |
  | capi Windows | 771 | 513 |
  | capi macOS | 520 | 350 |
  | ASan | 463 | 225 |
  | TSan | 326 | 172 |
  | Flutter UI Linux | 856 | 486 |
  | Flutter UI Windows | 804 | 1,193 |
  | Flutter UI macOS | 1,415 | 1,318 |

  Flutter UI 的時間大多花在 `flutter test`，這次沒有處理。Flutter UI Windows 慢了 389 秒，但同一個 run 的 setup 加 pub get 是 70–82 秒，所以變慢的不是快取的步驟。是哪一步、為什麼變慢：未查證，沒有逐 step 比較。
- macOS runner：PR #237 的 macOS job 多次沒分到 runner，滿 15 分鐘被取消，0 個 step。2026-12-28 這個 repo 排了 12 次 macOS job，只有 3 次分到 runner；同一段時間帳號內其他 repo 沒有 macOS job，所以不是免費方案 5 個 macOS 並行的額度用完。被取消的原因：未查證；repo 內沒有會取消排隊中 job 的設定。
- cache-warm 在 main 上的驗證（run 52341782547，head `63ab8de1`，`gh run view 52341782547 --json jobs`、`gh api .../actions/caches?ref=refs/heads/main`）：
  - capi Linux、capi Windows、asan-ubsan、tsan 成功，main 上存下 `ccache-capi-Linux-…`（113 MB）、`ccache-capi-Windows-…`（102 MB）、`ccache-asan-ubsan-…`（90 MB）、`ccache-tsan-…`（72 MB），以及 Linux 與 Windows 的 Flutter SDK（1,641 MB、1,836 MB）與 pub 快取（43 MB、42 MB）。
  - capi macOS 被取消：job 161886692190 runner 空白、0 個 step，16:55:25 建立、17:10:26 取消，和 PR 上的情況相同。main 上沒有 macOS 的快取。
  - 未查證：新 PR 的第一次 push 能命中 main 的快取。要等下一個改到程式碼的 PR；本 ledger 的 PR 只改 `docs/`，重量級 job 不會建置。
- 快取用量：merge 前 8.28 GB、32 份；cache-warm 之後 9.21 GB、23 份，上限 10 GB，超過後依 LRU 淘汰。其中 `refs/pull/237/merge` 的 11 份共 4,605 MiB（約 4.8 GB），PR 關閉後只有 PR #237 自己能用。main 的 macOS SDK 快取 2,117 MiB（約 2.2 GB），補進去後會超過 10 GB。

- G4 收尾（2026-12-29）：
  - 刪除 `refs/pull/237/merge` 的 11 份快取（使用者裁示「刪除+重跑」）。快取用量從 9.21 GB、23 份降到 4.38 GB、12 份（`gh api .../actions/cache/usage`）。
  - `/Z7` 不寫成規則，只記在 ledger（使用者裁示「記log就行 這只是效能優化吧？」）。memory-steward 建議過另一個做法：寫一支 CI 檢查，擋住 `CMAKE_MSVC_DEBUG_INFORMATION_FORMAT` 被移除。沒有採用。
  - 這個 flag 不影響發布的產物。`release.yml:196-200` 用 `flutter build windows --release` 建置，走的是 `app_flutter/windows/CMakeLists.txt`，不讀 `CMakePresets.json`；`app_flutter/windows/` 底下也沒有任何 `MSVC_DEBUG`、`/Z7`、`/Zi` 設定。用 `cmake --preset` 的只有 ci.yml、cache-warm.yml、perf-nightly.yml。generator expression 也只對 Debug、RelWithDebInfo 生效。
  - Microsoft 文件（`/Z7, /Zi, /ZI (Debug Information Format)`）：/Z7 時「No PDB file is produced by the compiler. However, a PDB file can still be generated from these object files or libraries if the linker is passed the /DEBUG option.」；/Zi 時「Use of /Zi doesn't affect optimizations.」。文件沒有說 /Z7 會不會影響最佳化，所以 /Z7 與 /Zi 的機器碼相同：未查證，本機沒有 MSVC 可以比對二進位。
  - 已知差異：/Z7 的 .obj 與 .lib 較大（文件：「can be substantially larger」）。
  - 如果有人把 `/Z7` 改回 `/Zi`，後果是 Windows 的 ccache 失效，CI 變慢，建置結果不會壞。

- 只改文件的 PR 仍要等 macOS runner（使用者問「那個ci skip一定要排到runner才能skip嗎」）：
  - 原因：capi-build、flutter-ci 是 matrix job，原本用 step 層閘門，讓展開後的 check 名稱一定回報，因為 main 的 ruleset 逐一要求這些名稱。空 job 也得先分到 runner。PR #238 的兩個 macOS 空 job 因此被取消（run 52344806828，0 個 step）。
  - 使用者裁示：採彙總 job（方案 B），而且就在 #238 做（「這個pr直接改 等不到下個feature branch了」）。
  - `b02bf774`：ci.yml 新增 `ci-result`（name `CI result`），`needs` 列出其他 5 個 job，`if: always()`，執行 `scripts/check-ci-needs.py`。cq.yml 加步驟跑它的測試。測試 11 個；mutation 6 個全部轉紅，共 8 個測試紅。
  - `09940d33`：4 個重量級 job 都改在 job 層跳過，拿掉 HEAVY env 與 19 處 step 閘門。跳過的 matrix job 名稱會不會展開仍未查證；ruleset 改成只要求 `CI result` 之後，這件事就不影響合併。
  - ruleset 由使用者在 GitHub 改：ci.yml 原本的 8 項換成 `CI result`，cq.yml 的 3 項保留。
- 規則改寫方式（使用者裁示「要留刪除線=>只留正確的」「memory全交給memory agent處理，不需要再問我」）：
  - `~/.claude/CLAUDE.md` 第 4 條、memory-steward checklist §5、`.claude/skills/round-close/SKILL.md` §5 改成就地重寫、只留正確的內容。
  - memory-steward 清掉 ops-toolchain-ci.md、drift-open.md、arch-actions.md 與本 ledger 的刪除線，並改寫 `[CI-required-checks-need-a-run]`。ops-toolchain-ci.md 從 5,996 降到 5,917 字元，L0 從 24,456 降到 24,399。
  - `docs/ledger/README.md:33` 的刪除線沒有改：memory.py 只接受 STAR 格式的內容寫入，那份說明文件不是 STAR。

- 只改文件的 PR 的驗收（2026-12-29）：
  - PR #238 於 2026-12-28T18:39:15Z merge（`7e6c6ffd`）。merge 前的 run 52353348556：`CI result` 6 秒，log 印出 `every job passed`，15 項檢查全綠。
  - main 的 ruleset 由使用者改為只要求 `Format and layering`、`Commit messages`、`Dart format`、`CI result`（`gh api .../rules/branches/main`）。
  - 驗收方法：開一個只改本 ledger 的 PR，看重量級 job 會不會排 runner、跳過的 matrix job 顯示什麼名稱、`CI result` 會不會通過。結果記在下一段。

- 驗收結果（PR #239，ci.yml run 52360359557，`gh run view 52360359557 --json jobs`）：
  - 4 個重量級 job 都是 skipped，runner 空白、0 個 step，沒有排 runner。整個 ci.yml run 從 18:40:30 到 18:41:09，共 39 秒；PR #238 的 macOS job 在 step 層閘門下等了 15 分鐘被取消。
  - E2 已查證：job 層跳過的 matrix job，check 名稱不會展開，顯示為 `capi (FFI) - ${{ matrix.name }}` 與 `Flutter UI - ${{ matrix.name }}`，各 1 項。ruleset 不要求這些名稱，所以不影響合併。
  - `CI result` 通過（6 秒），PR 為 `CLEAN`。
