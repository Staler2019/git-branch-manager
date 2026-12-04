# feat/add-local-filter-on-branch-list — sidebar「Local branches only」開關，以及 graph 分支清單

## Situation

使用者回報：「current branch list cannot filter local branches」。Sidebar 的 BRANCHES 樹把本機與 remote-only（雲朵、未 checkout）合成一棵（`mergeLocalAndRemoteBranches`），origin 分支一多，本機分支就被淹沒。P02-14 的 filter 框只做文字比對。

第一段做完後，使用者對 search 與 History graph 的關係重新下了裁定。上一輪的設計是 sidebar search 只命中一條分支時，graph 收斂成那條分支的一條直線。新的裁定是：

- 「search只做查詢，不做filter」（2026-12-02）；
- graph 要改由使用者自己建的分支清單決定；
- 加入清單時要帶上 upstream：「對，本機＋upstream」；
- 走法保留 merge 與並排的 lane：「b，這才是我想要的樣子」。

所以這一輪分成兩段：

```
段一  Local branches only 開關（sidebar 專用）     b0c781ab … 90550f92
段二  graph 分支清單（取代 search 收斂 graph）     7b4a4f58 … 本檔
```

## Task

**段一的裁定（2026-12-02）**
- 語意：開關打開時隱藏 remote-only 列，有 upstream 的本機分支照常顯示。
- 位置：filter 框旁一顆 toggle，加上 View 選單的一項。
- 狀態每個 repo 各自記住，重開 app 仍在。
- 設計稿 `docs/claude-design-demo/sidebar-local-only-filter-spec.html`：
  - D1 圖示 git-branch；
  - D2 命中/總數的分母不含被隱藏的列；
  - D3 文案「Local branches only」；
  - D4 Esc 只清 query。

**段二的裁定（2026-12-02、2026-12-03）**，設計稿是 `docs/claude-design-demo/sidebar-graph-branch-filter-spec.html`：
- 每條分支列有一顆 graph 按鈕，點一下加入清單、再點一下移出。graph 走「清單裡的分支＋它們的 upstream」，merge 與 lane 保留。
- 「點擊local branch icon也不清除remote only branch 的filter狀態」：Local 開關只篩 sidebar，不碰清單，也不影響 graph。
- 一鍵把目前 search 到的分支加入清單，並更正為「目前search到的一次加入filter清單」：是加入，不是取代。另有一鍵清除。
- 「A，共用那一格」：sidebar 的 graph 列和多選列共用 filter 框下方那一格 24px。
- 「search時，filter 清單list不保留顯示，也就是畫面s4只顯示wip」：search 時只顯示命中的列，HEAD 不置頂。
- 「清單要跨repo、session記住」：我解讀成每個 repo 各自一份、跨重開保存，並已告知使用者。
- 「其他裁決可照你建議」：G1–G11 都取設計稿的建議值。
- 「local 開關打開可見沒問題」：只開 Local 開關、沒有 search 時，也出現 `Add N to graph`。
- 2026-12-03 的「都照建議」：
  - 最右按鈕的右邊距沿用已出貨多選列的 20px；
  - `Add N` 計入收合資料夾裡的列；
  - History 過濾列的 `Clear` 照設計稿排（選 ①）；
  - 其他三項沒有出處的值保留，見 Result。
- 選單：
  - 本機分支選單：「show in graph 這個放進more內」；
  - remote-only 選單：「直接放最上層」；
  - 多選選單：「同本機選單做 More」。
- 「可以改名」：`graph_filter_convergence.dart` 改名為 `history_filter_request.dart`。
- 執行模式 ASK：每個 commit 完成後回報 G2 檢查結果，等使用者回「ok」。

## Action

```
段一
b0c781ab chore     設計稿（Local branches only）
9f2f9168 feat      localBranchesOnly：從合併清單去掉 remote-only
cf71512f feat      sidebarLocalOnlyProvider（SharedPreferences，key sidebarLocalOnly:<workDir>）
309b8e3a fix       LucideIcon 未指定 color 時改用 IconTheme 顏色（toggle 的 on 色原本畫不出來）
6fa4620e feat      sidebarBranchesProvider：sidebar 分支清單的單一來源
7ee7d0ab feat      filter 列的 toggle
fa4c9e9e feat      View 選單 Local branches only（走 _buildActionHandlers）
90550f92 test      toggle 的 hover 圖示顏色

段二
7b4a4f58 chore     設計稿（graph 分支過濾）
431c4c29 fix       sidebar search 不再收斂 History graph（historyFilterFor 移除）
67acc794 feat      graphBranchFilterProvider：每個 repo 的清單（key graphBranchFilter:<workDir>），
                   WorkspaceScreen 在 mount 與 refs 變動時 prune 掉不存在的分支
e124280a feat      historyFilterRequestFor：清單＋upstream，noMerges 永遠 false
59284c57 feat      分支列的 graph 按鈕（22×22、滑過列才出現、已加入時常駐 accent）
41ec38b4 feat      GraphBranchListBar：Graph n/總數、Add N to graph、Clear，放進共用格
b234f9ed chore     依裁定更正設計稿（三處，劃掉改寫）
d1c228a5 feat      History 過濾列 GraphBranchFilterStrip ＋ _TrailingWrap 排版；GbmTagChip 加 ×
325bb7bf feat      選單入口：本機與多選選單用 More actions，remote-only 放最上層
be48a28f refactor  graph_filter_convergence.dart → history_filter_request.dart
```

**History 的 walk**
- `HistoryFilterRequest(includeRefs: 清單 ∪ 各自的 upstream, noMerges: false)`。
- `noMerges` 永遠不設。`HistoryQuery::isLinearWalk()` 的條件是 `includeRefs.size()==1 && noMerges`，設了就會回到一條直線。
- 清單裡已不存在的名稱照送：core 會丟掉不存在的 ref，清單本身則由 `WorkspaceScreen._pruneGraphFilter` 清理。
- `refs.refs.isEmpty`（`RefSnapshot.empty`，refs 還沒載入）時不 prune，否則每次啟動都會清空存下的清單。

**分母（G8）**
- `mergeLocalAndRemoteBranches(local, remote).length`：本機分支和它的 remote 只算一次。
- sidebar 的 graph 列和 History 過濾列讀同一個函式，不受 Local 開關或 search 影響。

**History 過濾列的排版**
- Flutter 的 `Wrap` 做不到 `margin-left:auto`。
- 第一版用 `Row[Expanded(Wrap), Clear]` 對齊底部，實測 `Clear` 比 chips 低 3.5px（1 個 chip、寬 600，用 `getRect` 量），而且每一行都保留一欄給 `Clear`。
- 改成自寫的 `_TrailingWrap`：可換行、間距 4、每個項目在自己那一行置中，最後一項推到所在那一行的右端。
- 每個項目用自然寬度排版。原本以行寬為上限，結果 `RenderFlex overflowed by 386 pixels`，這是 spec-auditor 推論出來、再用測試重現的。

**量測**（Inter 11px，在測試裡載入 `assets/fonts/Inter-Regular.ttf`）
- 多選列各按鈕含內距的寬度：`Show in graph` 90.6、`Add to graph` 83.6、`Clear` 43.5、`Delete` 49.3。
- sidebar 最窄 180 時，扣掉列內距可用 156。
- 三顆按鈕合計 183.5，放不下，這就是 G7 改放進右鍵選單的根據。

## Result

~~全套測試 +5129、略過 19，全綠；analyzer 0 個問題。~~ G3 前全套測試 +5129、略過 19，全綠，analyzer 0 個問題；G3 後的數字見下方 G3 段。每個 commit 的 G2 檢查都回報給使用者，逐一回「ok」。

**被推翻或改寫的舊決定**
- 上一輪的「search 命中一條分支時 graph 收斂成一條直線」與它的「一條直線」裁定：被「search只做查詢，不做filter」與「b，這才是我想要的樣子」取代，`historyFilterFor` 已刪除。
- 之前判斷「filter 是使用者當下在做的事，不必保存」：被「清單要跨repo、session記住」推翻。
- P02-14 的「目前分支永遠置頂顯示」：app 本來就沒實作，這次被裁定為不做（「s4只顯示wip」）。
- 05-B catalog 原本「8 項，沒有子選單」：改成 `More actions › Copy branch name / Show in graph`。
- 05-C 原本 4 項：加 `Show in graph` 成為 5 項。`gbm_context_menus.dart` 與 `gbm_context_menus_test.dart` 都已劃掉舊值改寫。

**照建議保留、沒有 spec 出處的值**
- `×` 的 tooltip 與無障礙標籤「Remove from graph」。
- History 過濾列 `Clear` 用 `TextButton` 的預設字重與 hover（同已出貨的多選列）。
- 清單裡已不存在的分支仍畫 chip，直到 prune 把它移出。
- gone 分支列也有 graph 按鈕：R2 寫「每條分支列」，括號裡的列舉沒提到 gone。
- 選單方面：
  - 本機選單 `Copy branch name` 移進 More，More 裡 Copy 在前；
  - 選單圖示用 Material `Icons.commit`，因為 `GbmMenuItem` 只收 `IconData`；
  - graph 項目在衝突中仍可按，因為不移動 ref；
  - remote-only 選單裡 `Show in graph` 排在 Fetch 之後、Copy 之前。

**已知落差，沒有處理（使用者 2026-12-03 回「ok」）**
- spec 規定第二層選單「hover 120ms 後展開，鍵盤 → 進入、← 退出」。`GbmMenu` 的 flyout 只能點擊展開，也沒有鍵盤操作，`gbm_menu.dart` 的 doc comment 有記錄這件事。現在本機與多選的 `Show in graph` 只能從這一層進去，G6 想要的「鍵盤找得到」只做到一半。
- `graphToggleMenuItem` 沒有 callback 時會變灰，但沒有附上原因 tooltip。目前三個呼叫處都一定會傳 callback，所以實際碰不到。
- 設計稿的 claude.ai 線上版還是 v3，repo 檔案已經改過。

**我犯的錯，都已在當下更正**
- G10 的前提錯了：設計稿寫多選列「在底部」，實際是在 filter 框下方的 24px 格。設計稿已劃掉改寫。
- 我的 mock 畫了 S4 置頂 HEAD，跟 app 的 `filterBranches` 不符。
- 對比度：accent 文字只有 3.75，先換 textLink，最後換成 textSecondary，與已出貨的多選列一致。
- C7 漏改了幾處過時的註解，用 fixup 加 autosquash 補上。
- C8 寫了一條「guard 會截斷 refs」的測試，前提是錯的（`RefStore.cpp:321` 不會截斷），已刪除。
- C8 第一次跑 mutation 無效：shell 把 `$T` 當成單一參數傳入，`\n` 錨點也沒有展開。之後改寫成 `scratchpad/mut.py`，它會先斷言錨點只出現一次，再重跑。
- C11 的 M9（分母只算看得到的列）第一次沒被抓到，因為測試沒開 Local 開關時兩個數字一樣。補了 `0/4` 斷言。
- C12：
  - 程式註解寫「Row 對齊底部與設計稿畫面一樣」，這是錯的；
  - 我回報使用者「只有一行時兩者看起來一樣」，被 stop hook 擋下，實測發現一行時也低 3.5px，已當面更正；
  - 「行距 4px」的 mutation 第一次沒被抓到，補了斷言。
- C13：
  - 我跟使用者說「多選右鍵選單 7 項，加 1 項剛好 8 項」，這是錯的。app 另外加了 `Compare`，已經 8 項。當面更正後重新請使用者裁定。
  - N7、N8 的錨點被 format 重新排版，被 `mut.py` 的錨點斷言擋下，修正錨點後才變紅。

**蒸餾**
- 沒有新規則。理由如下：
  - spec 的 8 項上限與 flyout 規則已寫在 `gbm_context_menus.dart` 的 doc comment；
  - flyout 只能點擊展開已寫在 `gbm_menu.dart`；
  - `_TrailingWrap` 的理由寫在它的 doc comment，並由測試鎖住；
  - 清單在 refs 未載入時不 prune 的陷阱，由 `workspace_graph_filter_prune_test.dart` 鎖住。
- 這些都已經有測試或註解承載，依 CLAUDE.md 的 Memory filing，不再另寫成規則。

**G3（2026-12-03）**

```
0ad1875d refactor  HistoryFilterRequest.noMerges 補註解（app 內不再設為 true）
e560fb20 fix       sidebar graph 列的 Graph 被截成 Gr…
27b6d539 fix       本機與多選選單的 More actions 補上 more_horiz 圖示
```

- 全套測試：+5132、略過 19，全綠（HEAD `27b6d539`）。
- device 測試：27 個檔案在 macOS 上逐一跑過，全綠；兩個修正後重跑選單相關 5 個與 `history_filter_test`，全綠。
- wiring-auditor：41 個符號都有 `lib/` 讀取端。`noMerges` 唯一的 `true` 來源是被刪掉的「一條直線」收斂（main 的 `graph_filter_convergence.dart:106`），使用者裁定「① 保留並補註解」，與 `firstParentOnly` 同樣處理。
- 實際啟動 app（測試 repo 在 scratchpad，本機 4 條、remote-only 3 條、一個 merge commit），只截 app 視窗。Local 開關、graph 按鈕、`Add N to graph`、chip `×`、`Clear`、兩種右鍵選單、View 選單、重開後保存，都照設計稿運作。
- 實際操作找到兩個本輪造成、測試沒抓到的 bug：
  - `Graph`、計數、`Spacer` 是三個 flex 子項，平分按鈕剩下的寬度，sidebar 約 250 寬時 `Graph` 畫成 `Gr…`。測試用 `find.text('Graph')`，比對的是字串不是畫面（[TEST-fixture-cannot-disagree] 第 14 種），新測試改讀 `RenderParagraph.didExceedMaxLines`。
  - C13 的 `More actions` 漏了圖示，文字落在圖示欄，與其他項目不對齊。commit 選單的 `More actions` 有 `Icons.more_horiz`，照著補上。
- 使用者裁定「選①，保留現狀」：選取中的列上，graph 按鈕的亮起底色看不見。`accentSubtle` 與 `surfaceSelected` 在三套主題色值相同，只剩圖示的 accent 色區分。
- 範圍外、沒改：`changed_files_panel.dart:649` 的 `More actions` 在 main 上就沒有圖示。
- 我的錯：
  - 第一次寫 recents 用 `defaults <domain>`，寫到 container 那份（app 沒開 sandbox，實際讀 `~/Library/Preferences`）。當下刪掉，container 回到只剩 `themeMode`。
  - 調整視窗大小失敗後，截圖截到錯的區域，沒打開就刪掉了。
  - 註解寫了一個沒量過的寬度（71.5），被我自己拿掉。

**PR 與合併（2026-12-04）**

- PR #228，head `20a69aff`，由使用者合併進 main（`f3742813`）。
- CI run 47113299087：attempt 1 只有 `capi (FFI) - Windows` 紅，macOS capi 被取消；紅的是 `CrashFilterApiTest.AStackOverflowIsLoggedWithNoBox`（1231 個裡 1 個）。本 PR 對 main 沒有改 `src/`、`tests/`。只重跑失敗的 job，attempt 2 13 項全綠。
- 這是 #214 第二次發生，也是 `describeExit()` 加上之後第一次失敗：`exit code 0xC0000005, marker missing, stack left`（空），失敗 0.28 s、通過 0.02 s。依 `describeExit()` 的分類這是處理 overflow 時的第二次 fault，支持 #214 本文的推測；#214 第 1 步留言「第二次 fault 會很快結束」的論點因此不成立，已在該留言就地劃掉更正。
- 使用者裁定：#214 這一輪不做，只留言記錄（[#214 留言](https://github.com/Staler2019/git-branch-manager/issues/214#issuecomment-7412276141)）。判斷第二次 fault 在 `crashFilter` 之前還是之內的 dump 分析，使用者在另一個 Windows ARM session 進行。
- 我的錯：向使用者回報 CI 紅時，說「和 #214 同樣症狀」，當時還沒讀失敗訊息裡的 exit code；log 與 marker 都缺這點相同，exit code 是新證據。
