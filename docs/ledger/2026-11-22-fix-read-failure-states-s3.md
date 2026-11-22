# fix/read-failure-states-s3 — R-B S3a-0：Compare 頁照 P12 對齊

## Situation

R-B（讀取失敗在畫面內一行訊息）要做 S3：Compare 與 History 明細的讀取失敗。動工前發現 Compare 頁本身沒照 P12：spec 的三段是「commits、files、diff」，app 沒有 commits 欄，`CompareResult.commits` 解析了卻沒有讀者（[CULT-orphan-wiring]），窗格是固定 `SizedBox(width: 260)` 而不是 P12 的 `.split-v`。`7a4f6a6a` 先把 conformance matrix 的 P12 CHANGEVIEWS 4 改判為部分。使用者裁定 S3 切成 S3a-0、S3-dv、S3a、S3b、S3c，S3a-0（「可能要先修目前樣式符合才能做」）先做；設計稿是 `docs/claude-design-demo/compare-page-p12-spec.html`。

## Task

依已核准的 S3a-0 計畫（7 個 commit，ASK 模式）讓 Compare 頁照 P12：
- commits 欄只列右邊有、左邊沒有的 commit：「應該是比分支沒有的commit。不會包含我這邊多出來的commit」；只傳 oid，meta 與 History 共用：「commit 看能不能跟 history 資料共用，這樣我之後 refresh 會觸發相同資料來源」；列只 hover 不選取（「(a)」），不畫 lane 點（「(ii)」）；WC 比較也要有：「要有 commits 欄，這裡不需要特製」。
- 工具列、ref chip（「(2)」）、range 文字切換（「i 一起做」）、merge base 移到狀態列且用共用元件（「用共用元件 (建議)」）。
- ref↔ref diff 標題列補回「唯讀」（「5b補回來」）。
- 開著的分頁跟 F5／切回視窗重讀（「加進 S3a-0 (建議)」）。

## Action

七個 commit，每個先紅後綠，各自做 mutation：
1. `391fa811` 原生端：`CompareStore::commitsOnlyIn` 跑 `git rev-list base..tip`，刪掉 `CompareCommitEntry`／`readCommits`；`CompareResult::commits` 改成 oid 陣列；WC 比較的 payload 改成 `{"ref","commits","diff"}`，HEAD 解不出（unborn）時 commits 為 `[]`，rev-list 失敗走 `ERROR_OCCURRED`。Mutation 8/8。
2. `7ce7e2da` `CompareCommitsPane`：lazy list 建到哪列才登記該 oid，post-frame 一次送 `requestCommitMeta`（配 `ensureVisualUpdate`，[FLU-postframe-no-frame]），`_asked` 防回覆未到時重問。兩層 `GbmSplitPane`（`compare.commits` 236、`compare.files` 210，min 140）。首輪 mutation 9 個只紅 7 個（沒擋 `_asked` 去重、files 預設寬度），補「捲回不重問」與精確寬度斷言後 9/9。COMMITS 表頭原本比 FILES 矮 5px，改成 22px 並以兩欄首列對齊釘住。
3. `dff4ec47` 工具列與狀態列。狀態列 `PanelStatusBarText`（11px），偏離 P12 mock 的 24px／10.5px，依裁定記在設計稿 §6。一個測試原本 `pumpAndSettle` 等不到靜止，因為 pending 時有轉圈（[TEST-no-pumpandsettle-with-spinner]），是測試寫錯不是實作錯。Mutation 11/11。
4. `69a7bce9` `CompareRefPicker` 平常是 chip，點開才是 `RawAutocomplete` 搜尋欄。計畫的停止條件（chip↔欄位互換弄丟 overlay 錨點，或一次 Esc 無法同時關清單與回 chip）沒觸發：`CallbackShortcuts` 掛在 `RawAutocomplete` 的 Esc 之下，一次 Esc 兩件事都做。TextField 的點外面失焦預設只在桌面平台生效，測試跑 Android 規則所以首輪紅，改明確 `onTapOutside`。工具列第一版把 chip 包 `Flexible`、Spacer 放外層，Spacer 只分到三分之一剩餘空間，range 切換沒貼右；改成左半段包一層 `Expanded(Row)`（[FLU-renderflex-non-flex-first]）。Mutation 首輪 11 個有 1 個存活（Esc 後重開仍帶放棄的查詢），補測試後 12/12。
5. `f932b94b` 「唯讀」：text-xs、text-tertiary、間距 8（設計稿 `.gap` 8）。Mutation 4/4。
6. `4fa1aa6a` 重讀：`listenToRefreshSweep` → `_request(force: true)`；回覆到了才用新回覆的 files 重讀選中檔案的 diff（`renamedFrom` 推 `oldPath`，[GIT-rename-pathspec-needs-both-paths]），選中檔案不在新回覆裡就取消選取。結果物件沒有 `==`、controller 也不去重，所以 `select` 以 identity 判斷新回覆。首輪 9/9 紅，但另外補跑的「拿掉 `_lastRequested` 去重」存活：反向測試只改 session 沒改分頁，而 `_request` 只在分頁變動時被呼叫；補「捲動位置變了、ref 沒變」後只紅那一個，10/10。
7. `bec7b1db` matrix CHANGEVIEWS 4 恢復符合、P12 小計回 8/9，舊判定以刪除線保留。

## Result

- G3：ctest 1186/1186；`flutter test` +4758 ~19 全綠；analyze 0；format 乾淨；裝置層 `integration_test/context_menu_flows_test.dart -d macos` 5/5（它讀的 `Working Copy` 現在是 chip 名稱）。孤兒接線兩個方向都 grep 過：`CompareCommitEntry`、舊 `readCommits` 沒有殘留讀者（剩下的 `readCommits` 是 `CatFileBatch` 的另一個函式），新符號都有呼叫者。
- `verifier` 在 `bec7b1db` 判 CONFIRMED（O1–O7、O9），自行重跑 ctest 與完整 flutter test；裝置層沒有重跑。
- 推斷、沒有出處：ref chip 與 two-dot／three-dot 文字只有手形游標、沒有 hover 底色（P12 mock 沒畫）；搜尋欄寬 180、清單樣式沿用 `gbm_menu.dart`（設計稿 §6 已列）。
- 延到 S3c（使用者裁定「併入 S3c (建議)」）：
  - P3：`CompareCommitsPane._asked` 從不清除；某 oid 的 meta 被 5000 筆 FIFO 淘汰或讀取失敗回 `[]` 後，該列在 pane 存活期間一直只顯示 hash。
  - P4：Enter 送出的短 hex 若是某選項標籤的子字串（如 `fe` 對 `feature/foo`），`RawAutocomplete` 會選高亮的選項而非當成 revision。
  - P4：sweep 觸發時若初次請求還沒回來，先到的舊回覆會清掉 `_sweepPending`，取消選取依舊檔案清單判斷（diff 內容仍是新讀的）；未重現。
- PR 依裁定「先不開，繼續 S3-dv」，S3 做完再一起開。沒有值得提煉成規則的新事實。
