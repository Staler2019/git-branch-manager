# fix/231-index-stat-cache-flaky — TheIndexStatCacheIsRefreshedAtMostOnceInTheInterval 的 race：先弄髒 stat 再 refresh

## Situation

PR #230 的 run 47365976643 裡，Linux `Sanitizers (asan+ubsan)` 紅了一次：`WorkingCopyApiTest.TheIndexStatCacheIsRefreshedAtMostOnceInTheInterval`，`WorkingCopyApiTest.cpp:896` 的 `refreshUntilStatClean("same.txt")` 在 10 秒內回傳 `false`。只重跑失敗的 job 就轉綠。使用者要求開 issue 追蹤（#231），issue 裡寫的原因是未驗證的推測，接著使用者要求查證（「那你查證一下」）。

## Task

確認 #231 裡推測的 race 是否成立；如果成立就修正。

## Action

**讀程式碼**：

- `Session::maybeRefreshIndex()`（`Session.cpp:1102`）：每個 `kIndexRefreshMinInterval` 最多一次，把 `update-index -q --refresh`（`MaintenanceOps.cpp:102`）交給 operation runner 非同步執行，並在交出去的當下就記下 `lastIndexRefresh_`。
- `Session.h:686` 說明 read 不會寫 index（#194），所以 status read 不會順便清掉 stat。
- 測試的前段是：`gbm_working_copy_refresh` → `makeStatDirty(1h)` → `refreshUntilStatClean`。`refreshUntilStatClean`（第 246 行）只會輪詢 `diff-files`，不會再觸發 refresh。

**推論**：如果 queued 的 `update-index --refresh` 在 `makeStatDirty` 之前就跑完，就沒有任何東西會再清掉 stat，10 秒後一定失敗。

**探針（先備份測試檔，量完從備份還原）**：

| 版本 | 探針 | 次數 | 結果 |
|---|---|---|---|
| 原本的順序 | `gbm_working_copy_refresh` 與 `makeStatDirty` 之間插 500 ms | 5 | **5/5 紅**，訊息與 CI 相同，每次約 11 秒 |
| 對調順序（先 `makeStatDirty` 再 refresh） | refresh 與 `refreshUntilStatClean` 之間插 500 ms | 5 | 5/5 綠 |

**修正**：照同一個檔案裡兄弟測試（`AnIndexRefreshThatCannotBeQueuedDoesNotStartTheInterval` 等）的順序，先弄髒 stat 再 refresh，只改測試。

## Result

- 修正版（沒有探針）用 `--gtest_repeat=20` 跑：20/20 綠。整組 `WorkingCopyApiTest`：31/31 綠。
- Mutation：把 `shouldRefreshIndex` 改成永遠回傳 `true`（interval 永遠不會擋），修正後的測試仍然在第二段變紅（「the second refresh is inside the interval」），所以它仍然測得到本來要測的東西。跑了 1 個 mutation，1 個測試變紅。
- 這是測試本身的時序問題，產品程式碼沒有改。
- 限制：本機是 Windows x64 模擬，不是 CI 的 Linux ASan。探針證明了 race 的機制存在，但 CI 那次失敗是不是正好走這條路徑，只能從症狀吻合來推斷。
- `tests/capi/WorkingCopyApiTest.cpp` 整個檔案原本就沒有照 clang-format 22 排過（CI 只檢查 `src/`）。這次只改了 3 行，沒有對整個檔案跑 formatter。
