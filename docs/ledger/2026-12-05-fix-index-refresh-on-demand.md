# fix/index-refresh-on-demand — index stat cache 改成讀到過期路徑才 refresh（推翻 #194 的每 30 秒一次）

## Situation

#231 查出 `TheIndexStatCacheIsRefreshedAtMostOnceInTheInterval` 的紅燈是測試自己的時序問題（PR #232）。使用者追問只改測試能不能解決實際問題：「測試會遇到代表實際上也會遇到，想我IDE也有GIT VSCODE也有GIT，他們都有可能弄髒資料。而且你說有 30 秒才處理，時間太長了」。

當時的行為來自 #194 的裁決（[ledger: diff auto-refresh 拿 index.lock](2026-11-04-fix-diff-auto-refresh-takes-index-lock.md)）：每次寫入成功與視窗焦點都會觸發 `update-index -q --refresh`，最多每 30 秒一次，不管有沒有東西要更新。其他 git client 在 refresh 之後碰到的檔案，要等到下一次超過 30 秒的觸發才會清掉，這段期間每次 status 都要逐檔比對內容。

## Task

提出可選方案讓使用者裁定。使用者選了 C：讀取後檢查是否有只有 stat 過期的路徑，有才 refresh，最小間隔 2 秒；另外加上 D：被取消的 refresh 不算開始一個間隔。依「先量再決定」，C 的成本先量測，再寫進計畫。

## Action

**量測**（10 萬檔 synthetic repo，每檔約 40 行，index 7843 KiB，7 次中位數，Windows x64 模擬，保留 system config `core.fscache=true`、`core.autocrlf=true`）：

| 狀態 | `diff-files --name-only -z` | `status --porcelain=v2` | `update-index -q --refresh` |
|---|---|---|---|
| 乾淨 | 234 ms | 249 ms | |
| 20 檔真的改了 | 176 ms | 183 ms | |
| 20 檔改了 + 5000 檔只有 stat 過期 | 236 ms（列出 5020） | 501 ms | 506 ms |
| refresh 之後 | 109 ms | 133 ms | 沒東西可更新時 122 ms |

第一輪用 `GIT_CONFIG_NOSYSTEM=1` 量到每個指令都是 2.2–3.0 s，關掉 system config 會把 fscache 也關掉，數字不能代表 app 的實際情況，所以不採用。macOS 上 #194 量到的 3597 ms 對 205 ms 和這裡的 501 對 133 差很多，所以不同平台的數字不能互相套用。

**設計**（三個實作 commit）：

```
refreshWorkingCopy()（讀取池）
  status read → 發布 WORKING_COPY_STATUS_UPDATED（UI 延遲不變）
  → statOnlyStalePaths()：diff-files 列出的路徑 − status 裡工作目錄有改或有衝突的路徑
  → 不是空的 → maybeRefreshIndex()（最小間隔 2 s，照舊交給 OperationRunner）
```

1. `statOnlyStalePaths()`：一個純函式，加上 `WorkingCopyStatusReader::statOnlyStalePaths()`。`diff-files` 加了 `worktreeReadFlags()`，`WorktreeReadFlagsTest` 也補了對應的 case。衝突的路徑排除在外：`update-index --refresh` 遇到它只會回「needs merge」，什麼都清不掉。
2. Session 拿掉每次觸發都 refresh 的行為，`kIndexRefreshMinInterval` 從 30 改成 2。既有測試的修改：`AnIndexRefreshThatCannotBeQueuedDoesNotStartTheInterval` 改成先弄髒 stat，因為現在沒有過期路徑就不會交出 refresh，原本設好的失敗不會被觸發；`TheIndexRefreshOnAnUnmergedIndexIsNotLoggedAsAnError` 多加一個過期檔，因為單靠衝突路徑已經不會觸發 refresh。
3. D：完成回呼收到 `Cancelled` 時把時間倒回（前提是之後沒有新的 submit 改過時間）。時間狀態改放在 `shared_ptr`：`~Session()` 先 drain operations 再 drain 讀取池，讀取池裡的 read 可能在 drain 之後才交出 refresh，回呼因此可能在成員已經銷毀之後才跑。

**測試寫錯、後來改正的兩處**：

- `AStatTouchedAfterTheLastRefreshIsCleanedByTheNextRead` 的第一版用 `kIndexRefreshMinInterval + 200ms` 當等待時間，在舊程式碼上就是等滿 30 秒後照樣通過，紅燈沒出現。改成固定等 2.2 秒後，舊程式碼上就是紅的。
- `ACancelledIndexRefreshDoesNotStartTheInterval` 的第一版用 sleep 300 ms 來排定順序，沒有 D 也 3/3 綠。探針顯示讀取池裡的 read 比第二次 stage 晚跑，refresh 排在第二次 stage 之後，根本沒有被取消。改成等這次 read 的 `diff-files` 記錄完成後才送出第二次 stage：沒有 D 時 5/5 紅，有 D 時 5/5 綠。第一次改的時候在 `waitFor` 的判斷式裡又呼叫了 `payloadsOfType`，兩者拿同一把 mutex，所以改成直接對傳進來的 events 計數。

**Mutation**（跑的次數與變紅的測試數分開記）：

| commit | 跑 | 紅 | 備註 |
|---|---|---|---|
| 1 | 3 有效（1 次作廢後重做） | 1, 4, 1 | 作廢的那次錨點跨兩行，參數沒有傳進腳本，所以根本沒套用 |
| 2 | 3 有效（2 次作廢後重做） | 2, 5, 1 | 作廢見下 |
| 3 | 3 有效（2 次作廢後重做） | 1, 1, 0 | 存活的是「還原前檢查期間是否有新 submit」，要測它得精準控制兩個執行緒交錯的時機，沒有測試 |

**commit 2 的 mutation 作廢原因**：`--target gbm_capi_tests` 只會重新連結 `src/capi/gbm_capi.dll`，測試執行檔載入的是 `tests/gbm_capi.dll` 這份複本，而它只有在測試執行檔本身重新連結時才會更新。所以只改 `Session.cpp` 的 mutant 跑到的是舊 DLL，結果看起來是「全部存活」。之後的 mutation 腳本在每次建置後都手動複製 DLL。完整建置不會有這個問題，因為測試執行檔也會一起重新連結。

## Result

- core 806/806、capi 439/439（本機 `capi-only`）。
- 三個實作 commit：`statOnlyStalePaths`、按需 refresh 加 2 秒間隔、取消時時間倒回。
- 沒有過期路徑的 repo 不會再因為 refresh 拿 `index.lock`；有過期路徑時，下一次讀取就會清掉，最多晚 2 秒。

**限制**：

- 每次讀取之後，背景多跑一次 `diff-files`。10 萬檔大約 109–236 ms，發生在 status 發布之後，不拿鎖，但會多佔用讀取池的時間。
- 在 2 秒間隔內被擋下的過期路徑，要等下一次觸發（寫入或視窗焦點）才會處理；沒有自動補跑。
- 量測只在 Windows x64 模擬上做過；macOS 和 Linux 的 `diff-files` 成本沒有量。
- `diff-files` 失敗（取消以外的錯誤）時直接略過、不 refresh，也不回報錯誤。

**追加：2 秒寫死成測試**。使用者指出 2 秒沒有測試釘住（`MaintenanceOpsTest` 原本的兩個測試讀的都是常數本身）後，新增 `TheIndexRefreshIntervalIsTwoSeconds`，用字面值 1999 ms／2 s 斷言。它加進來時就是綠的（常數本來就是 2），所以沒有先紅再綠，改用 mutation 證明它有效：常數改成 30、1、3 秒，各跑 1 次，每次都只紅它一個。

**規則 `[GIT-reads-never-refresh-the-index]`** 照 memory-steward 的處置改了 4 處，使用者已裁定：Rule 補上 on-demand 條件；Consequence 的 3597／205 ms 標明是 macOS（#194）；兩行 Do 合成一行，因為這個區塊原本有 5 個欄位，超過上限的 4 個；Evidence 加上這一輪的連結。加 Evidence 時區塊到了 1,210 字元，超過 1,200 的上限，所以照 memory-steward 事先給的備案，刪掉 Do 裡的「, because it hides the race」。我原本想加的刪除線「~~every 30 s~~」被否決了，因為規則原文從來沒有寫過 30 秒。

**追加：#232 併入本 PR**。我原本建議先單獨合併 #232，使用者質疑：「所以232把本來可以測出DIRTY READ 的問題處理掉了 這樣不該合併吧」。單獨合併的話，偶發紅燈指向的產品問題（refresh 之後才被碰到的檔案要等 30 秒）確實會從測試裡消失，而且沒有任何東西取代它。依使用者裁定（「是」），#232 的兩個 commit（測試改成先弄髒 stat、#231 的 ledger）cherry-pick 進本分支，#232 關閉，#231 改由本 PR 關閉。同一個情境改由 `AStatTouchedAfterTheLastRefreshIsCleanedByTheNextRead` 用確定的時序釘住（舊程式碼上每次都紅）。在按需 refresh 之下，舊的順序仍然有 race，只是方向反過來：讀取比 `makeStatDirty` 早跑，就不會 refresh。cherry-pick 之後，`TheIndexStatCacheIsRefreshedAtMostOnceInTheInterval` 重複 20 次全綠，`WorkingCopyApiTest` 34/34 綠。
