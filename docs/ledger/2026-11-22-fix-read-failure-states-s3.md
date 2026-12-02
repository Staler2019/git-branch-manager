# fix/read-failure-states-s3 — R-B S3a-0：Compare 頁照 P12 對齊

## Situation

R-B（讀取失敗在畫面內一行訊息）要做 S3：Compare 與 History 明細的讀取失敗。動工前發現 Compare 頁本身沒照 P12：spec 的三段是「commits、files、diff」，app 沒有 commits 欄，`CompareResult.commits` 解析了卻沒有讀者（[CULT-orphan-wiring]），窗格是固定 `SizedBox(width: 260)` 而不是 P12 的 `.split-v`。`7a4f6a6a` 先把 conformance matrix 的 P12 CHANGEVIEWS 4 改判為部分。使用者裁定 S3 切成 S3a-0、S3-dv、S3a、S3b、S3c，S3a-0（「可能要先修目前樣式符合才能做」）先做；設計稿是 `docs/claude-design-demo/compare-page-p12-spec.html`。

S3-dv（2026-11-22）：S3a-0 之後使用者要求「history 跟compare 要補齊 working copy 的 [2 file | unified] + Full file ，然後一樣行對齊」「應該不用卡片樣式」；History 只有 `side by side`／`unified`，Compare 只有 `DiffPage`，兩者都沒有 Full file。

S3a（2026-11-23）：Compare 頁的五個讀取（22 compare refs、24 與 Working Copy 比較、23 單檔 diff、43 單檔全檔、44 與 Working Copy 比較的單檔全檔）失敗時發 `ERROR_OCCURRED`，Dart 端不知道是哪個 key 失敗，畫面一直轉圈，或把舊的全檔 diff 留著。

S3c-1（2026-11-23 至 2026-12-01）：commit meta（18）與 file counts（19）讀取失敗時回 `[]`，meta 永遠是 null，History 明細與四個 P19 面板一直轉圈；git 讀不到的 oid 與讀取失敗分不開。設計稿 §2e（`bf0de0c3`）補上其餘四處：Compare commits（E1）、Patches（E2）、Restore File（E3）、Amend 的 commit 框（E4）。

S3c-3（2026-12-01）：S3a-0 延到 S3c 的兩個 P4——Compare ref 搜尋欄 Enter 送出的短 hex 若是某選項標籤的子字串會被選成那個選項；sweep 時初次請求還沒回來、先到的舊回覆清掉 `_sweepPending`。

## Task

依已核准的 S3a-0 計畫（7 個 commit，ASK 模式）讓 Compare 頁照 P12：
- commits 欄只列右邊有、左邊沒有的 commit：「應該是比分支沒有的commit。不會包含我這邊多出來的commit」；只傳 oid，meta 與 History 共用：「commit 看能不能跟 history 資料共用，這樣我之後 refresh 會觸發相同資料來源」；列只 hover 不選取（「(a)」），不畫 lane 點（「(ii)」）；WC 比較也要有：「要有 commits 欄，這裡不需要特製」。
- 工具列、ref chip（「(2)」）、range 文字切換（「i 一起做」）、merge base 移到狀態列且用共用元件（「用共用元件 (建議)」）。
- ref↔ref diff 標題列補回「唯讀」（「5b補回來」）。
- 開著的分頁跟 F5／切回視窗重讀（「加進 S3a-0 (建議)」）。

S3-dv（ASK 模式，「核准，ASK 模式 (建議)」）：設定「設定照你建議」——`fullFileViewEnabled` 三頁共用、`diffViewMode` History 與 Compare 共用、Working Copy 保留自己的；三種全檔讀取（commit 檔、compare 檔、ref 對 Working Copy 檔）各一個事件；兩欄切換紀錄就地更正。停止條件：5000 行 `2 file` 每幀超過 16 ms 先問。

S3a（ASK 模式，「核准，ASK 模式（建議）」）：照 `read-failure-states-spec.html` §2b，22／24 用 C1（結果區頂端一則 banner），23 用 C2（diff 那一格頂端）。43／44 使用者裁定「C2 banner，片段照留（建議）」；沒有結果時的標題裁定「沒結果時只寫 COMMITS（建議）」。

S3c-1（ASK 模式，「核准，ASK 模式（建議）」，計畫 R0–R4 經 plan-verifier 兩次 REVISE 後一次收尾審查）：C++ 逐 oid 回 found／notFound／failed；counts 失敗「只寫 log，不加 banner」；「不自動重讀，F5／回到視窗時清掉再問（建議）」；「失敗與查不到都停轉」；讀不到句依「如果都是英文就統一英文」寫 This commit is no longer in the object database；E3 讀不到「停用（建議）」；E4「commit 框頂端 banner（建議）」。

S3c-3（ASK 模式，「如果沒事，那就可以做了」）：Enter 依「移過高亮才選項（建議）」；清空後 Enter 依「不變，回到 chip（建議）」；sweep 時序依「這機率很小，而且時間差很短，不處理」，不改程式。

## Action

七個 commit，每個先紅後綠，各自做 mutation：
1. `391fa811` 原生端：`CompareStore::commitsOnlyIn` 跑 `git rev-list base..tip`，刪掉 `CompareCommitEntry`／`readCommits`；`CompareResult::commits` 改成 oid 陣列；WC 比較的 payload 改成 `{"ref","commits","diff"}`，HEAD 解不出（unborn）時 commits 為 `[]`，rev-list 失敗走 `ERROR_OCCURRED`。Mutation 8/8。
2. `7ce7e2da` `CompareCommitsPane`：lazy list 建到哪列才登記該 oid，post-frame 一次送 `requestCommitMeta`（配 `ensureVisualUpdate`，[FLU-postframe-no-frame]），`_asked` 防回覆未到時重問。兩層 `GbmSplitPane`（`compare.commits` 236、`compare.files` 210，min 140）。首輪 mutation 9 個只紅 7 個（沒擋 `_asked` 去重、files 預設寬度），補「捲回不重問」與精確寬度斷言後 9/9。COMMITS 表頭原本比 FILES 矮 5px，改成 22px 並以兩欄首列對齊釘住。
3. `dff4ec47` 工具列與狀態列。狀態列 `PanelStatusBarText`（11px），偏離 P12 mock 的 24px／10.5px，依裁定記在設計稿 §6。一個測試原本 `pumpAndSettle` 等不到靜止，因為 pending 時有轉圈（[TEST-no-pumpandsettle-with-spinner]），是測試寫錯不是實作錯。Mutation 11/11。
4. `69a7bce9` `CompareRefPicker` 平常是 chip，點開才是 `RawAutocomplete` 搜尋欄。計畫的停止條件（chip↔欄位互換弄丟 overlay 錨點，或一次 Esc 無法同時關清單與回 chip）沒觸發：`CallbackShortcuts` 掛在 `RawAutocomplete` 的 Esc 之下，一次 Esc 兩件事都做。TextField 的點外面失焦預設只在桌面平台生效，測試跑 Android 規則所以首輪紅，改明確 `onTapOutside`。工具列第一版把 chip 包 `Flexible`、Spacer 放外層，Spacer 只分到三分之一剩餘空間，range 切換沒貼右；改成左半段包一層 `Expanded(Row)`（[FLU-renderflex-non-flex-first]）。Mutation 首輪 11 個有 1 個存活（Esc 後重開仍帶放棄的查詢），補測試後 12/12。
5. `f932b94b` 「唯讀」：text-xs、text-tertiary、間距 8（設計稿 `.gap` 8）。Mutation 4/4。
6. `4fa1aa6a` 重讀：`listenToRefreshSweep` → `_request(force: true)`；回覆到了才用新回覆的 files 重讀選中檔案的 diff（`renamedFrom` 推 `oldPath`，[GIT-rename-pathspec-needs-both-paths]），選中檔案不在新回覆裡就取消選取。結果物件沒有 `==`、controller 也不去重，所以 `select` 以 identity 判斷新回覆。首輪 9/9 紅，但另外補跑的「拿掉 `_lastRequested` 去重」存活：反向測試只改 session 沒改分頁，而 `_request` 只在分頁變動時被呼叫；補「捲動位置變了、ref 沒變」後只紅那一個，10/10。
7. `bec7b1db` matrix CHANGEVIEWS 4 恢復符合、P12 小計回 8/9，舊判定以刪除線保留。

S3-dv，十三個 commit：
1. `3c71fff5`／`08d99af5`／`1656a9d8` 原生端事件 42／43／44：`DiffOptions::fullFile()`、`ReadLane::Back`、rename 帶 old path、事件 44 以 `commitVsWorkingTree` 新的 `paths` 加 `--` 再濾 newPath。Mutation 5/5、5/5、6/6。
2. `93b2e0fa` `ReadOnlyFileDiffPane` 與 `chooseDiffForPane`（超過 `fullFileViewMaxLines` 顯示片段、按鈕停用、tooltip `File too large for full view`，照 WC）。Mutation 8/8。
3. `d2511554` History、`c02e8853` Compare 改用窗格；Compare 的 F5 重讀在 Full file 開著時兩支都重讀全檔（WC 的全檔不在重讀回覆裡，plan-verifier REVISE #1）。Mutation 7/7、9/9。`9ab24efc` 紀錄就地更正。
4. 停止條件觸發：profile 實測開啟一幀 build unified 1012 ms、2 file 1600 ms（1000 行 240–280 ms）。使用者裁定「改成 lazy（建議）」：`8c17b4e0`、`5289c626` 把檔案→hunk→行攤平成 `ListView.builder`，位置以 `9ab24efc` eager 版錄下的 rect 為 oracle。Mutation 5/4（存活的是沒有呼叫端的 `staged`）、6/6。第一個「改回 eager」mutation 寫成 `ListView(children:)`，它本身就是 lazy，0 紅不算數，換成單一 `Column` 才紅。
5. lazy 後 5000 行開啟 build unified 83–119 ms、2 file 102–106 ms（預算 ≤ 100），捲動 p90 8／12 ms、最差一幀 16–18 ms。剩下成本是 `widestLineWidth` 整段排版（80–97 ms，配對 0.15 ms）。使用者裁定「接受現在的數字」。量測檔 `integration_test/perf/readonly_full_file_perf_test.dart` 初版捲的是 `GbmCodeHScroll` 的水平捲軸，已改成找垂直的那個。
6. spec-auditor：43 值、35 符合、0 不符、8 無出處（3 個既有行為，5 個「唯讀」細節）。使用者裁定「實際上是唯讀，就加上」、範圍「History 和 Compare 全加」：`44c2c64a` 窗格一律顯示「唯讀」、拿掉 `readOnly`；`01ce9d7f` 設計稿與 matrix 就地更正。Mutation 3/3。
7. `8b52c371` 使用者「ok 拿掉」：DiffPage 的 `staged` 自 `7abb7282` 起沒有呼叫端，只決定 05-G 停用項目的 Stage／Unstage 字樣。
8. 接線稽核發現 `SideBySideDiffView` 不讀 `truncated`（History 的 2 file 既有，Compare 改用窗格後也碰得到）：`1ed80665`。Mutation 1/1。
9. verifier REFUTED（F1，P2）：History 是不保留的 route、選取卻留在 provider，在 WC 開 Full file 再回 History 不會讀全檔。`fc1dcb42` 掛上時 post-frame 檢查一次。Mutation 4/4。A1：我在 matrix 寫的「`DiffPage` was not touched」不實，`a363f5e4` 就地更正。

S3a：
1. `ff9a02c4`（22）、`2b74adbd`（24）、`df48eddd`（23＋43，兩者共用 `emitCompareFileDiff` 與同一個 FFI typedef，所以同一個 commit）、`e668362a`（44，改用自己的 Int32 typedef，不再借 `RequestCommitFileDiffDart`）：失敗回在自己的 READY 事件上，帶請求的 key 與 `error`；`postRead` 的 onFailure 用同一個 payload 函式（[CPP-read-throw-still-replies]）；五個 export 改回傳 `int32_t`。Dart 端各一個 per-key error map，請求與成功時清掉，失敗時寫入並記一行 log，不寫 `lastError`；43／44 失敗時一併丟掉該 key 的舊全檔 diff，免得 banner 下畫出舊的完整檔案（plan R2）。Mutation Dart 11/11、7/7、15/15、7/7，C++ 4/4、4/4、6/6、4/4。
2. 格式：commit 1、2 送出時沒過 clang-format 22。Python 寫檔繞過了 `.claude/hooks/format-cpp.sh`。使用者裁定「改寫這兩個本地 commit（建議）」，用 `git rebase --exec` 重排，`git diff -w` 確認只有換行。commit 4 時我又對 `tests/` 跑了 `-i`，順手重排了 28 行既有程式碼；CI 只檢查 `src/`（`cq.yml` 的 `check-path: 'src'`），送出前以 HEAD 版本重建，只留新增的測試。
3. 計畫寫文案要進設計稿「§6」，但 Inferred 清單是 §5；`5928a1ff` 寫進 §5，計畫就地更正。
4. spec-auditor 25 值：13 符合、5 不符、6 已宣告推斷、1 裁定。C1 的 Files 格借用空清單而畫出 No changes（我的 commit 1 引入）：`16f0121f` 只畫標題。C1 的 diff 格是否照 mock 畫「Diff — 唯讀」：裁定「留白（建議）」。Compare 成功時 FILES 沒有計數（P12 既有）：裁定「這個 PR 一起修（建議）」，`30f7146e`，11px／w600 記為既有差異。Mutation 1/1、3/3（其中一個是 ref↔ref 與 WC 兩段完全相同的標題，腳本做不到唯一錨點，改成手動改第 4 處、從 scratchpad 備份還原）。
5. wiring-auditor：`ReadBindings.compareFileFullDiffRequests` 只寫不讀，`2f989606` 改由測試斷言請求參數，Mutation 1/1。verifier P3：event 43 的 header 註解沒寫 `error`，`2775b41f`。

S3b：
1. `6a55e744`（20）、`c1f84cb0`（21＋42，共用 `commitFileDiffPayload` 與同一個 FFI typedef）：失敗回在自己的 READY 事件上，帶 oid（21／42 加 path）、值為 null、`error`；三個 export 改回傳 int32，回 0 時 Dart 讀暫存的錯誤。C++ mutation 4/4、7/7，Dart 8/8、14/14。一個 mutation 寫成 `if (false)` 只得到編譯錯誤，改寫後重跑；一個 C++ 定位字串不唯一，腳本在寫檔前擋下，換字串重跑。
2. 20：`lastCommitFiles` 改成以 oid 為 key 的 `KeyedReadReply`；選了 commit 卻沒有它的讀取（Blame／Line history 的 Go to commit、重新掛上）時，Changed files 掛上後送一次 `ensureCommitFiles`。讀取中只畫標題列（裁定「清空，不轉圈（建議）」「標題加空白（建議）」）。
3. 21：舊的共用欄位 `selectedCommitFileDiff` 讓 History 與 File history 面板互相蓋掉，換成以 oid＋path 為 key、上限 4 的 `commitFileDiffs`／`commitFileDiffErrors`，兩個畫面各讀自己的 key，被擠出就重讀（裁定「oid + path 快取，但因為有上限，所以沒有值需要重讀」）。Commit detail 不再在所選檔案沒有 diff 時改畫別的檔案。
4. spec-auditor 40 值：24 符合、5 不符、6 無出處、5 裁定。H2 的標題列：mock 畫「Commit detail」窗格名，app 是 diff 標題列，裁定「沿用 diff 標題列（建議）」。File history 清單失敗時清單欄寫 No commits touched this file（S1 起就這樣）：裁定「這輪一起修，失敗時留白（建議）」，`26c711c3`，Mutation 1/1。其餘無出處的項目在 `e78fd841` 補進設計稿 §5。同類的其他七個面板：裁定「併入 S3c，全部失敗時留白（建議）」。
5. wiring-auditor：`ReadBindings.commitFileFullDiffRequests` 只寫不讀（S3a 同一個形狀），`60b9c629` 改由測試斷言請求參數，Mutation 1/1。

S3c-2（裁定「切三片，先做 S3c-2（建議）」）：
1. 設計先行：使用者要求「「全部」把這 3 個也算進去 => spec 記得出給我看」。設計稿新增 2d 節，經 spec-auditor 兩輪（第一輪 79 值找出 5 不符、4 無出處；第二輪 Bisect 區塊 23 值）。第二輪指出我先前說的「讀取失敗時 app 不知道有沒有在 bisect」與 core 不符：`BisectStore::status` 只在 bisect log 檔存在時才跑 `git bisect log`，所以失敗時多半正有一個 bisect；已在設計稿就地劃掉更正。Bisect 裁定「處理，描述目前讀取不到」「是」。設計稿 `8c429226` 在實作前提交。
2. `c314a21e` Open log 跳到自己那一筆 log（裁定「併入 S3c 修（建議）」）：controller 以 `Expando<GbmLogEntry>` 把每個讀取失敗的 `GitError` 對到它寫的 log，`logEntryFor` 讀回；`_refreshFailure` 改走 `_logReadFailure`，所以三種寫 log 的路徑只剩一處記錄。`WorkspaceLogScope.openLogFor(GitError)`，找不到（被上限裁掉，或 export 回 0、由原生端記錄）就退回最新一筆 error。新 widget `GbmReadFailureBanner` 取代 19 處直接組 banner 的寫法（計畫寫 18，Compare 頁兩個呼叫點共用一個 helper）。Mutation 6/6。
3. `e2e93599` banner 一行（裁定「併入 S3c，改成一行（建議）」）：`GbmWarningBanner.maxLines` 預設不限，只有讀取失敗的 banner 傳 1；workspace 錯誤列與更新對話框沒有 Open log，照舊換行。Mutation 3/3。
4. `f31666b9` 失敗時清單欄留白（裁定「併入 S3c，全部失敗時留白（建議）」）：條件一律是「有錯誤且沒有可列的內容」，R 類保留的舊清單照畫。Bisect 失敗且手上不是進行中：不畫 Start 表單，明細 Bisect state could not be read，篩選停用說明改「讀不到 bisect 狀態，沒有已標記的步驟可以篩選」。三條舊測試仍斷言被裁定拿掉的句子，就地改為斷言不出現。Mutation 15 個、14 紅；存活的 `unreadable = statusError != null` 是等價 mutation（進行中時明細與停用說明都不畫），沒有補只為它而寫的測試。
5. `2b0a09ff` Bisect 篩選後沒有步驟寫 No step matches the filter（裁定「是」）。Mutation 2/2。
6. wiring-auditor：7 個符號都有生產端讀者，沒有孤兒；`ReadOnlyFileDiffPane` 的註解還寫 `GbmWarningBanner`，另一個 commit 更正。spec-auditor 對實作：39 值、38 符合、0 不符、1 未查（LFS 分頁標題不在檔案清單內）。它另列設計稿沒寫到的兩點：LFS 沒安裝時清單欄照畫沒安裝說明（那是另一次讀取的實際結果，不改）；Open log 退回最新一筆時沿用 status bar 的去重，同一筆再按不再捲動（既有行為，不改）。

S3c-1（commit 1–8g，每個先紅後綠、各自 mutation，紀錄在 scratchpad `mut/record.txt`）：
1. `9c89aaba` C++ `CatFileBatch::readCommits` 依錯誤碼分 found／notFound／failed，丟例外時 `onFailure` 把每個 oid 放進 failed；`gbm_request_commit_meta` 回 int32，export 0 時 Dart 視為全部失敗。`38a403d9` counts 失敗回 `{"error","oids"}`，寫一行 log，F5 前不重問。
2. `e7c3487f`、`654fb535`、`6796c949`：Dart 不自動重讀、F5 清掉再問；Compare 逐列寫失敗；History 明細 H3 banner／H4 一行；四個 P19 面板的 Commit details 欄。
3. 計畫缺口（R5）：commit 5 後發現 reflog 的「Loading, or no longer…」把兩件事混在一起——答案被 5000 筆上限擠出快取時沒有 request 在路上，畫面卻說在讀。使用者指正「照事實改，所以要調整」，並要求用詞照 spec 或裁定、不自己發明（我先前說「用詞是我選的」）。裁定「照事實說，所以加錯誤顯示」「A 不畫、B 顯示錯誤（建議）」、句子「Not loaded — select the entry again to reload」「History 明細再問一次，Compare 照舊（建議）」「照 History 明細：沒在讀就問一次（建議）」；設計稿 `324f7578` 先提交，再做 `fd38efac`（`commitMetaInFlight` 進 state、`CommitMetaNotLoaded`）、`e2104c88`、`866e8cbe`。
4. `204c5469` E2、`3155083f` E3、`d3fbe1a6` E4。E3／E4 的「被擠出就再問」是我延伸的，事後經裁定保留。E4 第一版讓 banner 出現或消失時改變 commit 框的樹形狀，F5 測試因此抓到 `CommitMessageBox` 的 listener 從不移除（S3c 之前就有）；裁定「要，另開一個 commit 修掉 listener」→ `3542dbfc`。
5. wiring-auditor：沒有孤兒；指出回覆無法解碼時 oid 永遠在讀（5b 引入）→ 裁定「F5 也重問在讀的（建議）」→ `1a5e02b8`。
6. spec-auditor 對實作 55 值：48 符合、0 不符、7 無出處。第 21 列是 5c 引入的錯（bisect 沒有待測 commit 時拿空 oid 查出「沒在讀」）→ `3b897d71`。第 16、41、47、54、55 列裁定「三級字色（建議）」與三個「保留／照現在（建議）」，`1942c66f` 寫進設計稿、`e4a65b50` 改字色。第 18 列是共用 `PanelDetailField` 的間距，這輪沒動。
7. verifier 在 `e4a65b50` 判 CONFIRMED。它的 A1：同一 oid 同時有 meta 與錯誤時 F5 會多問。我先回答使用者「實際上不會發生」，查證後更正：那只在呼叫端不重複送 oid 時成立，而 reflog／blame 每次選取都送 request，前後兩則回覆就碰得到。裁定「修，另開一個 commit」→ `0b535261`（快取裡有 meta 的 oid 不留錯誤或讀不到），新的 verifier 複驗 CONFIRMED。

S3c-3：
1. `90887a64`：原因是 `RawAutocomplete` 從一開始就高亮第一個符合項，`onFieldSubmitted` 選高亮項（Flutter 3.47.7 `autocomplete.dart:515-517`）。`CompareRefPicker` 在 `TextField` 外包一層 `Focus(onKeyEvent:)`，↑↓／PageUp／PageDown 記下 `_moved` 並回 `ignored`（`RawAutocomplete` 自己的 Shortcuts 照常移動高亮）；文字一改就清掉。Enter：移過高亮→高亮項；名稱完全相同（分大小寫）→該選項；空白→回到 chip 不改值；其餘→當 revision。
2. 清空後 Enter 原本會選第一項（我先由讀程式推斷，新測試的紅燈證實是 `main`）；`text.isEmpty ? null` 那一支實際跑不到。
3. 7 條新測試，5 條改動前紅、2 條（移過高亮、名稱完全相同）改動前就綠，由 mutation 證明。Mutation 6/6；`key-handled` 另外紅了兩條 Esc 測試（回 `handled` 連 Esc 一起吞掉）。hover 那條沒有可 mutate 的路徑。

## Result

- G3：ctest 1186/1186；`flutter test` +4758 ~19 全綠；analyze 0；format 乾淨；裝置層 `integration_test/context_menu_flows_test.dart -d macos` 5/5（它讀的 `Working Copy` 現在是 chip 名稱）。孤兒接線兩個方向都 grep 過：`CompareCommitEntry`、舊 `readCommits` 沒有殘留讀者（剩下的 `readCommits` 是 `CatFileBatch` 的另一個函式），新符號都有呼叫者。
- `verifier` 在 `bec7b1db` 判 CONFIRMED（O1–O7、O9），自行重跑 ctest 與完整 flutter test；裝置層沒有重跑。
- 推斷、沒有出處：ref chip 與 two-dot／three-dot 文字只有手形游標、沒有 hover 底色（P12 mock 沒畫）；搜尋欄寬 180、清單樣式沿用 `gbm_menu.dart`（設計稿 §6 已列）。
- 延到 S3c（使用者裁定「併入 S3c (建議)」）：
  - P3：`CompareCommitsPane._asked` 從不清除；某 oid 的 meta 被 5000 筆 FIFO 淘汰或讀取失敗回 `[]` 後，該列在 pane 存活期間一直只顯示 hash。
  - P4：Enter 送出的短 hex 若是某選項標籤的子字串（如 `fe` 對 `feature/foo`），`RawAutocomplete` 會選高亮的選項而非當成 revision。
  - P4：sweep 觸發時若初次請求還沒回來，先到的舊回覆會清掉 `_sweepPending`，取消選取依舊檔案清單判斷（diff 內容仍是新讀的）；未重現。
- PR 依裁定「先不開，繼續 S3-dv」，S3 做完再一起開。沒有值得提煉成規則的新事實。

S3-dv：
- 最終 `flutter test` +4815 ~19、analyze 0；ctest 1194/1194（第一次指錯建置目錄、第二次被 `| head` 截斷，兩次都沒有結果，第三次寫進檔案才完整）；`check-native-exception-guards.py` 通過。
- 裝置層 27 個檔逐檔跑，26 綠；`cherry_pick_record_origin_flow_test` 第一次 1 紅 1 綠（只留了結果行，看不到原因），之後單獨重跑 4 次都 2/2。原因未查明。
- verifier：首輪 REFUTED（F1），修正後複驗 CONFIRMED，含原 probe `fullReads=1`。
- 照現狀、未修：全檔 diff 本身被 2 MB 上限拒絕時窗格退回片段且按鈕仍按下，與 WC 相同（接線稽核與 verifier A2）；讀取在途中時重新掛上會再送一次同樣的讀取（verifier P4）。
- 沒有新規則：[FLU-listen-misses-the-current-value] 已涵蓋 F1 的形狀。

S3a：
- `flutter test` +4859 ~19、analyze 0、format 乾淨；ctest 1216/1216；`src/` clang-format 22 警告 0；兩個檢查腳本通過。
- verifier CONFIRMED（自行重跑 ctest 與 data／compare／diff 三層 flutter test）。
- 裝置層：`context_menu_flows_test.dart` 5/5。`perf/readonly_full_file_perf_test.dart`（profile）5000 行 2 file 捲動最差一幀 23.7／24.3／35.6 ms，高於 S3-dv 記的 16–18 ms；同一台機器在 worktree 量 S3a 之前的 `5f48ccd6`：24.3／24.0／25.8 ms，p90（12.4–13.3）與開啟 build（107–110 ms）兩邊一致。不是這輪造成的；最差一幀本身雜訊大，S3-dv 的數字是另一天量的。
- 沒測到：24 的 diff 與 rev-list 失敗分支、44 的 diff 失敗分支，和 ref 解析失敗共用同一個 `fail` lambda，但測試裡做不出真實的失敗。
- 延到 S3c（使用者裁定）：Open log 跳到「最新一筆 error」而不是 banner 自己那一筆（設計稿 §5 的裁定，S0 實作計畫沒定義對應方式）：「併入 S3c 修（建議）」；banner 文字會折行，設計稿推斷是一行加 …：「併入 S3c，改成一行（建議）」。
- 沒有新規則。clang-format 這次的教訓（Python 寫 C++ 會繞過格式 hook）已有 `cq.yml` 的 CI 擋著。

S3b：
- `flutter test` +4887 ~19（`c1f84cb0`）、analyze 0、format 乾淨；ctest 1229/1229；兩個檢查腳本通過。
- verifier CONFIRMED（`6a55e744`、`c1f84cb0` 各自在 worktree 建置與測試；跑的期間主 checkout 多了 `26c711c3`、`e78fd841`，它改在 `c1f84cb0` 的 worktree 重跑 Dart 測試）。A1（P4）：每個缺 key 的畫面都會重讀，超過 4 個畫面同時讀 `commitFileDiffs` 才可能互相擠出、來回重讀；目前只有兩個，照現狀。
- 裝置層：`commit_file_counts_test.dart` 2/2、`context_menu_flows_test.dart` 5/5。
- 推斷、沒有出處（設計稿 §5 已列）：H2／42／File history 兩句文案比照 Compare；21 讀取中照舊轉圈；History 等 commit 的檔案清單到了才重讀 diff（改名的舊路徑要從清單取）。
- 未處理：Open log 在 workspace 外不畫，spec-auditor 列為無出處；S1 起就這樣，這輪沒動，也沒補進 §5。
- 沒有新規則：讀自己的 key、失敗回在自己事件上，[CPP-read-throw-still-replies] 與 S3a 的做法已涵蓋。

S3c-2：
- `flutter test` +4903 ~19 全綠、analyze 0、format 乾淨；`src/` 這片沒有改動，ctest 沒跑。
- 裝置層：以面板類別名搜到 4 個檔（以元件名與句子搜 `integration_test` 為 0），逐檔 `-d macos`：`commit_file_counts_test` 2/2、`context_menu_flows_test` 5/5、`operation_log_benign_exit_test` 1/1、`repo_lifecycle_test` 1/1。
- 沒有風險觸發（沒有 FFI、安全、持久化），沒有 plan-verifier／verifier。
- 沒有新規則：讀取失敗留白的條件與 Open log 對應都寫在設計稿 2d 與各處註解，由測試釘住。

S3c-1：
- 最終 `flutter test` +4978 ~19 全綠、analyze 0、format 乾淨；ctest 1232/1232；`src/` clang-format 22 無差異（測試檔只查這輪改到的行，0；未改動行原有違規，CI 只查 `src/`）；`check-native-exception-guards.py` 通過。
- 裝置層（以元件、句子、路由名 grep `integration_test`）：`commit_flow` 1/1、`prepared_message_flow` 5/5、`conflict_flow` 1/1、`context_menu_flows` 5/5，逐檔 `-d macos`。8b 之後的 commit 沒有重跑裝置層。
- verifier 兩次 CONFIRMED（`e4a65b50` 全範圍；`0b535261` 單一 commit，含快取淘汰與失敗同時發生的 probe）。
- Mutation：存活者都記在紀錄裡。等價：post-frame 再確認與 build 閘門是同一個防重送的兩層（5c、5d、7、8 各一），`compare-asks-pending`。實作後才補的測試（紅燈只由 mutation 證明）：helper 篩選（3）、worktrees 晚到（5）、overlap（5b）、選了步驟時不問 HEAD（5c）、已帶入後失敗不出 banner（8）、只換 description controller（8b）。
- Scratchpad 在 2026-11-29 被 macOS /tmp 清理刪掉，計畫 R4 與 mutation 腳本從本機 transcript 重建（沒有對外傳）。
- 沒處理：reflog `_select` 的註解說重問已快取 oid「對畫面沒影響」，畫面確實沒影響，不是這輪改的，照留。
- 沒有新規則：逐 oid 回覆、在讀追蹤、快取優先都由測試與註解釘住；~~樹形狀固定避免重掛已有 [FLU-] 之外的通用 Flutter 知識，不寫。~~ 「banner 出現或消失時保持同一個樹形狀」是一般 Flutter 知識，由 `working_copy_commit_flow_test.dart` 的 F5 測試釘住，不寫成規則。

S3c-3：
- `flutter test` +4985 ~19 全綠、analyze 0、format 乾淨；`src/` 沒有改動，ctest 沒重跑（S3c-1 的 1232/1232 之後只動 Dart）。
- 裝置層：以 `CompareRefPicker`、`receiveAction` grep `integration_test` 為 0。S3c-1 留下沒重跑的三個檔在 `90887a64` 上逐檔 `-d macos`：`commit_flow` 1/1、`prepared_message_flow` 5/5、`conflict_flow` 1/1。
- 沒有風險觸發，沒有 plan-verifier／verifier；只改行為、沒有畫新值，沒有 spec-auditor。
- 依裁定不處理：sweep 時初次請求還沒回來、舊回覆先到會清掉 `_sweepPending`（未重現）。
- 沒有新規則：Enter 的判斷寫在 `_submit` 的註解並由測試釘住。
