# Spec ↔ implementation conformance matrix

Audits every action, menu, dialog, and state rule against
`docs/claude-design-demo/Flutter Desktop Spec (standalone).html` (12 pages),
decoded via `tools/extract_design_spec.py`. Scope decision from this audit's
kickoff: functionality beyond the spec is acceptable **only if its entry
point is a context menu or the menu bar** — any other entry surface (a
toolbar button, an overflow menu not in the spec, etc.) is a conformance
gap even if the underlying feature is legitimate and already shipped per
`docs/FEATURES.md`.

Verdict column: `符合` (matches) / `缺少` (missing) / `多出` (extra) /
`措辭不符` (wording mismatch).
Classification column (for gaps only): **(i)** wireable now — backing capi
or Dart service already exists; **(ii)** needs new capi surface; **(iii)**
already-documented absence (see CLAUDE.md's Known gaps).

This report is descriptive only — no fixes are applied here. See
`docs/reports/code-review-2026-08.md` for the accompanying code review.

> **Audit baseline moved on 260820 (commit `fc3bfb3`).** The spec this
> matrix was written against had 12 pages; it now has **21** (this banner
> said 16 until Tier 6a — the count was wrong, not just stale). Nine pages
> were added — **P13** Branch rename dialog + branch/commit multi-select,
> **P14** entry-point IA for the 24 already-shipped advanced screens,
> **P15** empty states and error windows, **P16** the revision log itself,
> **P17/P18** dialog 版面 (流程類 12 + 修復類 8), **P19** 管理面板樣版,
> **P20** 未實作功能, **P21** Pull 流程與錯誤 — and P16's
> `REVISIONS` table also *changes* rules the rows below were judged against.
> Rows affected by that table are corrected in place and marked
> "(260820 修訂)"; the nine new pages are **not** audited here, with two
> exceptions closed since: **P14** (entry-point IA) by Tier 6b, and **P19**
> (管理面板樣版) by Tier 6c, which implemented every `PANELSPEC` row it had
> data for and recorded the rest on #76. ~~**P19 is therefore closed.**~~
> **Corrected (feat/p19-panel-template-conformance): P19 was never closed,
> because `PANELSPEC` is not the whole page.** Tier 6c audited and
> implemented the table; P19's **six 樣板規則**, which sit in prose outside
> it, had never been read against the code at all — there was no Page 19
> section in this file until the one below. Eight of the twelve panels
> violated rule 2's 「破壞性動作不放工具列」, none of the twelve had rule 2's
> filter or rule 6's status bar, and rules 3/4/5 were unmet app-wide. This
> is [SPEC-audit-unit-is-not-the-page] exactly: the audit unit was the
> table's rows, and the page's prose was outside it. Anything
> below without that marker was judged against the original 12 pages and
> may have drifted. See the Tier 0c PR for the rename rows, which are the
> only ones this round implemented.
>
> **P13 section B is now implemented** (Tier 2+3, issues #54–#57): the
> `MULTIKEYS` / `MULTIACTS` / `MULTIBRANCHMENU` selection rules, the History
> status-bar selection summary, and both `Edit → Select all` and the two
> Compare entry points that depended on them. Rows it touched (Edit → Select
> all, 05-B, 05-E, COMPARES 1, COMPARES 3) are corrected in place below.
> **P13 section A** (the rename dialog) shipped earlier in Tier 0c. P14–P16
> remain unaudited, and section B was not audited row-by-row before being
> implemented — it was read from the source spec directly, so no matrix rows
> exist for `MULTIKEYS`/`MULTIACTS`/`MULTIBRANCHMENU` themselves.
>
> **`MULTIKEYS` is now partially audited row-by-row** (fix/sidebar-p02-branch-rows): the four selection paths 單擊 / Ctrl-Cmd＋單擊 / Ctrl-Cmd＋A / Shift＋↑↓ were each read against the spec and given a counting test, and the 單擊 rule was found **inverted** in the code (single click ran checkout). `BRANCH_STATES`' 「點兩下即 checkout」 and 「整列以 selected 底色標示」 were audited with it. `BRANCH_STATES`' 「永遠置頂於所屬資料夾內」 was audited and **fixed** in the same branch (see row 12), and then **deliberately removed again on the user's decision** (feature/head-branch-removal) — see row 12's deviation note; 「點兩下即 checkout」 and 「整列以 selected 底色標示」 are unaffected. Still unaudited in section B: `MULTIACTS` and `MULTIBRANCHMENU`. Carried to **#76**. **The same 「範圍用畫成的順序量」 rule was then found broken on a second surface** (feat/p03-working-copy-redesign C18): the Working Copy board measured ranges in tree order while list mode — the default — painted entry order. See the Page 03 row. Worth noting for the audit method: this is two independent surfaces failing the same `MULTIKEYS` clause, so a per-surface audit is what finds it and a per-clause verdict would not have.

---

## Page 04 — Menu bar & shortcuts (`gbm_menu_model.dart`, `gbm_shortcuts.dart`)

**Menu bar (`gbmMenus`, 7 menus, 52 items) (260820 修訂):** matches spec's
MENUS table verbatim across all 7 menus (File 8 / Edit 8 / View 11 /
Repository 10 / Branch 7 / Remote 4 / Help 4) **as that table stood at
audit time**. P16's `REVISIONS` changes two things about this paragraph:

- **`Stage selected lines` is no longer an app-side addition.** It was
  logged here as "the spec's own table missing a row it documents
  elsewhere" (page-03 prose, SCOPES row 7 / P3 item 5), with the verdict
  **符合** on the grounds that the code sided with the prose. REVISIONS
  now puts it *in* the MENUS table — "已加入 Repository 選單" — so the
  spec-internal inconsistency is resolved in the code's favour and the
  item itself stays 符合. But the same revision assigns it
  **`Ctrl/Cmd+Alt+S`**, and `gbm_shortcuts.dart` binds it to
  `Ctrl/Cmd+Shift+Enter` (the shift group's `LogicalKeyboardKey.enter`
  entry). That is a **real shortcut mismatch** that did not exist when
  this row was written — the audit had no shortcut to compare against.
  ~~**措辭不符** on the binding.~~ → **符合** (feat/p03-working-copy-redesign,
  #75-3): rebound to `Ctrl/Cmd+Alt+S`. **And its subject now exists** — at
  the time of the rebinding the action had no implementation, because the
  「selected lines」 it names had no representation; the temporary scope
  (a text selection over the diff) is that representation, published
  through `temporaryScopeSubmitProvider`, whose `null` is the disabled
  state so all three dispatch paths still read one handler map. **Both
  readings of the key are honoured**, as #75's closing comment promised:
  `Ctrl/Cmd+Alt+S` globally (REVISIONS) and `Ctrl/Cmd+Shift+Enter` inside
  `ScopedDiffView`'s own focus scope (P03-5 / `SCOPES` row 7). Scoped, not
  global, for the same reason `Ctrl/Cmd+A` is: a binding closer to a focused
  editor than `DefaultTextEditingShortcuts` steals that editor's Enter.
- ~~**`Edit → Select all` is missing entirely.**~~ → **符合** (fixed,
  Tier 2 / #54). REVISIONS adds it with `Ctrl/Cmd+A` ("搭 P13 多選"), so
  the Edit menu now has 9 items and the app-wide total is 53. The
  sequencing note below held: it shipped *with* the multi-select work, in
  the same branch, because `Ctrl/Cmd+A` is also `MULTIKEYS`' "全選當前清
  單" and binding it first would have given it nothing to select.
  `GbmActionId.editSelectAll`'s handler follows `_invokeTextIntent`'s
  existing shape — non-null in the handler map (so all three dispatch
  paths stay in agreement) and forwarding by focus: it invokes
  `GbmSelectAllIntent` first and falls back to `SelectAllTextIntent`, so
  the same key still selects text when a `TextField` holds focus. The
  commit list and the branch tree each register their own
  `GbmSelectAllIntent` action inside their own focus scope, which is also
  what keeps the list binding from stealing `DefaultTextEditingShortcuts`'
  select-all.

**Help was carrying a fifth item and this row did not notice**
(fix/macos-about-dialog-parity). `Check for updates…` sat between
`Report an issue` and `About`, labelled in source as "Not in the spec at
all". The count above still read `Help 4`, and so did
`gbm_menu_model.dart`'s own `// Help (4 items)` comment and
`gbm_action_id.dart`'s `// Help (4)` — three places asserting four while
the list held five, because nothing tested the Help menu's contents. The
item is now removed and `gbm_menu_model_test.dart` pins Help's four labels,
so the count is checked rather than asserted. `GbmActionId` is 65 values
after the removal; CLAUDE.md said 64 and had been stale before this round
too, so that number is now re-derived rather than carried forward. **This is a return to
conformance, not a deviation**: the update check keeps three entry points
that the spec has no opinion about (`about_dialog.dart`'s primary button,
Preferences → Advanced, and `AutoUpdateCheck` at startup), and About's is
the load-bearing one because `WelcomeScreen` renders no menu bar at all.

**Help → About was a platform fork, and this row could not see that either.**
`gbmMenus` is platform-neutral, so a row auditing the *model* says nothing
about what the item does: `PlatformMenuBarHost` listed `helpAbout` as
system-provided and appended a `PlatformProvidedMenuItem(about)`, so macOS
opened the native About panel while Windows and Linux opened
`AboutDialogContent`. Page 01's prose settles it — 「三平台統一樣式」 with the
Flutter-drawn scope pinned to 「視窗**內**所有內容」, and only the menu bar's
*position* in the platform-specific list. Fixed in the same branch; the
Apple menu keeps its own native About, which is where macOS convention puts
one and which `PlatformMenuBar` never touches.

**Keyboard shortcuts (`gbmActionShortcuts()`, 36/52 ids bound — 35/52 at audit time; F2 is the one added since, see the rename row below):**

| Spec item | Verdict | Evidence | Reason |
|---|---|---|---|
| Edit → Find in files, `Ctrl/Cmd+Shift+H` (260820 修訂) | **缺少** | `gbm_shortcuts.dart` has no `editFindInFiles` entry | Originally logged as a spec defect: the 12-page MENUS table assigned `Ctrl/Cmd+Shift+F` to BOTH "Find in files" and "Repository → Fetch", so the code kept `repositoryFetch` and left this unbound. **P16's REVISIONS resolves it** — Fetch keeps `Shift+F` ("工具列 F / P / P 三顆同組，不能拆") and Find in files moves to `Ctrl/Cmd+Shift+H`. The collision excuse is therefore gone; this is now an ordinary unbound shortcut. ~~Needs its own issue.~~ **Bound** in feat/p03-working-copy-redesign (#75-1). |
| Branch → Stash changes, `Ctrl/Cmd+Shift+S` (260820 修訂) | **缺少** | `gbm_shortcuts.dart` has no `branchStashChanges` entry | Same story: the original table double-assigned `Ctrl/Cmd+Shift+T` to both this and "View → File list as tree", and the code kept the latter. **P16's REVISIONS moves Stash changes to `Ctrl/Cmd+Shift+S`** and keeps `Shift+T` for the tree toggle. Note `Ctrl/Cmd+Shift+S` is currently bound to `repositoryStageAll` here, so honouring the revision means re-deciding that binding, not just adding one. ~~Needs its own issue.~~ **Bound** in feat/p03-working-copy-redesign (#75-2); the re-decision it called for is recorded as a deviation — the spec assigns Stage all no key, and the user ratified moving it to `Ctrl/Cmd+Alt+A`. The fix's mechanism was itself the repo's recurring shape: `GbmKeyboardShortcut.alt` existed and **no caller had ever passed it**. |
| Branch → Rename branch…, `F2` (from DIALOGS table + CTX 05-B) | **符合** (fixed, Tier 0c) | `gbm_shortcuts.dart`'s bare-key group | Was the one shortcut gap not explained by a spec-internal collision, and it compounded with the missing dialog route below. Now bound, as the only entry in the map with no Ctrl/Cmd at all — it is constructed directly rather than through `_makeShortcut()`, which always adds one. P16's REVISIONS confirms the binding ("Branch → Rename branch… = F2"). Label also corrected from `Rename current branch…` to spec's `Rename branch…`. |
| File → Exit, `Alt+F4 / Cmd+Q` | 符合 (by design) | `gbm_shortcuts.dart:103-104` doc comment; no `fileExit` entry | Correctly left out of the app's `Shortcuts`/`Actions` binding — these are OS-native window-close accelerators, not something the Flutter shortcut layer should intercept. |
| Context-menu-scoped keys (Space/F2/Ctrl+Enter for file actions; Alt+Left/Right/↓, Ctrl/Cmd+↑/↓/Z for the conflict window) | 待查 | — | These are architecturally separate from the global 52-id map (bound locally at the widget that owns that context). Verification folded into pages 03/08 below. |

---

## Page 05 — Context menus (11 targets, `gbm_context_menus.dart` + render sites)

**Architectural finding (root cause of drift, see also code review report):**
`lib/features/context_menus/gbm_context_menus.dart` declares all 11 spec
groups (05-A…05-K) with labels that match the spec verbatim, but **no file
under `lib/` imports it** — only `test/` reads it. Every render site
hand-writes its own item list independently, so the catalog and the actual
UI have drifted apart. Only 05-D/05-H/05-I/05-J have a dedicated
`*_menu_items.dart` file that a render site actually calls.

**Update (Tier 1, branch `fix/tier-1-spec-conformance-gaps`, issues
#51–#53).** 05-F and 05-G now have their own `*_menu_items.dart` too
(`working_copy_file_menu_items.dart`, `diff_line_menu_items.dart`), so six
of eleven groups follow the reference pattern and `context_menu_parity_test.dart`
checks both against the catalog directly with no `skip`. 05-K's two
(i)-classified items were wired but its parity assertion stays skipped —
see its row.

**Update (Tier 4, branch `fix/tier-4-file-at-revision`, issues #58 + #59).**
05-K's remaining four items landed, so its parity assertion is no longer
skipped either — seven of eleven groups are now catalog-checked. 05-K's
render site stays a private `_buildMenuItems` inside
`changed_files_panel.dart` rather than becoming a `*_menu_items.dart` pure
function, because its items need the container's commit oid and its
in-flight export state, which that template has nowhere to hold. **05-B and
05-E are the only drifted groups left.**

**Update (Tier 2+3, branch `feat/tier-2-3-multi-select-compare`, issues #54,
#55, #56, #57).** 05-B and 05-E both landed, so **no group is skipped any
more**. Both rows' premises were wrong in the same direction — each named a
prerequisite that did not exist — and both are corrected in place below
rather than edited away, since the correction is what moved the work.

Two premises in the rows below were **wrong** and are corrected in place
rather than silently edited away, because both changed where the fix had to
go: 05-F pointed at a widget nothing in `lib/` ever built, and 05-G's
"only Discard is missing" undercounted the drift. Details in each row.

| Group | Verdict | Evidence | Detail |
|---|---|---|---|
| 05-A Repository | 符合 (deliberate reduction) + 1 minor 多出 | `repo_switcher_popover.dart:740-877` `RepoSwitcherRow._openContextMenu()` | Omits Fetch/Pull/Push vs. the catalog's 7 items — documented in the catalog's own comment: a repo row in the switcher list has no open session to act on. Renders: Open / Open in file manager / Open in terminal / Settings… / [separator] / Remove from list (5 items). The leading `Open` item is not in spec's 05-A list at all — low-severity addition (mirrors the row's own double-click action, a reasonable convenience), noted for completeness rather than flagged as something to remove. |
| 05-B Local branch | ~~**缺少**~~ → **符合** (Tier 3 / #57) | `sidebar/widgets/local_branch_menu_items.dart`, rendered by `branch_tree_item.dart` | **This row's premise — and #57's — was wrong about `Compare with…`.** It read as needing a new picker UI; it does not. `sidebar_panel.dart`'s `_compareStash()`/`_compareTag()` had already established the convention: open a Compare tab with only the left side filled (`compareTabsProvider.open(left: <ref>)`) and let `CompareRefPicker`, which the Compare page already renders, take the right. A branch copies that verbatim — zero new dialogs. `Rebase current onto here` was likewise not blocked on Dart-side plumbing: `RoutePaths.rebaseOntoDialogFor` gained a `target` query parameter (template: `renameBranchDialogFor`) and the existing dialog pre-selects it. **Fixed**: all 8 items now render with spec's exact labels — the render site is a pure `*_menu_items.dart` function asserted for **exact equality**, replacing the parity test's previous `startsWith` comparison, which is what let the two wording drifts (`Rename branch`, `Merge into current branch`) sit unreported. The `skip: true` is gone. Also closed while there: `New branch from here`, `Merge into current` and `Delete branch` were ungated mid-conflict despite spec page 07 disabling all three; they now go through `isActionEnabled()` like the rest. |
| 05-C Remote-only / gone branch | ~~符合 (verify)~~ → **部分偏離（使用者裁定）** (fix/branch-prune-and-gone-marking) | `branch_tree_item.dart`, `features/context_menus/gbm_context_menus.dart` | **This row applied 05-C to rows spec never pointed it at, and that is what the user's bug report was about.** The old text is accurate as far as it goes — `_buildGoneMenuItems()` existed and rendered spec's Prune+Copy subset — but the *dispatch* in front of it read `_gone`, so **a local branch whose upstream had vanished got the remote-only menu**: no Checkout, no Merge, no Delete branch, just Prune and Copy. The branch was still sitting there on disk with commits in it. Spec 05-B is titled 「Local branch」 and 05-C 「Remote-only / gone branch」; a local branch with a gone upstream is the first, not the second, and the row's own 「gone 的列只留 Prune 與 Copy」 note is about the remote-only row. `_gone` no longer selects a menu at all — only `_isRemoteOnly` does. **Two user-ratified deviations from the catalog itself**, both recorded in `gbm_context_menus.dart`'s own doc comment because that file is the parity test's acceptance baseline: (1) `Prune this ref` is **deleted** — the ruling is that the word prune never appears in a menu, and fetch now prunes unclaimed refs in the background (see P02 item 12 below); (2) `Delete on remote…` is renamed `Delete remote branch…` and opens a dialog rather than deleting immediately. The group is 4 items. The enum value `remoteOnlyOrGoneBranch` keeps its old name — it is the parity test's key — with a comment saying why it outlived the concept. |
| 05-D Tag | 符合 | `tag_menu_items.dart` | Labels and order match spec exactly (5 items). Reference-quality implementation. |
| 05-E Commit | ~~**缺少**~~ → **符合** (Tier 3 / #56) | `history_graph/widgets/commit_menu_items.dart`, rendered by `commit_row.dart` | **The premise this row and #56 shared was wrong.** Both said `Merge into current` needed an oid→branch-name resolution step because `mergeBranch` takes a name. It does not: `gbm_merge_branch`'s `target` is pushed straight into `git merge <target>` (`src/core/git/ops/MergeOps.cpp:59,82`) and only an empty string is rejected — an oid is a perfectly legal committish, and `startRebase(upstream)` behaves the same way. So there was no prerequisite, only wiring. **Fixed**: all 7 top-level items plus the full `More actions` submenu of 5 now render, with `Revert commit` back inside the submenu where spec puts it. The submenu could only be built because Tier 4 had already made `GbmMenuItem.submenu`'s flyout actually open — before that its trigger row carried a permanently-null `onTap`. Multi-select changes the labels rather than the item set (`Cherry-pick 3 commits`, following 05-F's counted-label pattern), and the contiguity-gated trio (`Cherry-pick`/`Revert`, plus `Squash` which this app does not offer at all) renders `enabled: false` **and** `onTap: null` with spec's own tooltip 「選取需為連續 commit」 when the range has a gap. Contiguity is judged against the **unfiltered** snapshot, so three rows that look adjacent under a search filter are correctly refused. The `skip: true` is gone. |
| 05-F Working copy file | ~~缺少~~ → **符合** (Tier 1 / #51) | `working_copy_view.dart:576` `_openContextMenu()` → `working_copy/widgets/working_copy_file_menu_items.dart` | **This row audited the wrong file — twice.** The first pass grepped `label: '...'` and so missed ternary-labelled items; the "corrected" second pass fixed that but still pointed at `changed_file_row.dart`, which **no file under `lib/` ever constructed**. `WorkingCopyBoard` (commit `39d6303`) replaced that row widget and commit `5581538` moved the 05-F menu into `working_copy_view.dart`; `ChangedFileRow` had been orphaned since, referenced only by `test/`. So the live menu already had `Open terminal here` and full multi-select pluralization, and the real gap was two items, not three. **Fixed**: `Open file` and `Show in file manager` added (`DesktopLauncher.openFile()` is new; `openInFileManager()` already existed, and both now normalize `/`→`\` on Windows, without which `explorer.exe /select,` silently opens Documents instead of revealing). The orphaned widget and its test file were deleted in their own commit. **Deliberate reduction**: `Blame…`/`File History…`/`Line History…` were dropped from this menu — they are beyond-spec, and 6 spec items + 3 extras is 9, over `showGbmContextMenu`'s asserted 8-item cap (spec page 05's own "最多 8 項"); `GbmMenuItem.submenu`'s flyout does not render yet, so nesting them was not available. All three stay reachable from `tab_row.dart`'s overflow menu, minus the pre-filled path. |
| 05-G Diff line | ~~缺少~~ → **符合** (Tier 1 / #52) | `diff_line.dart:140` `_showContextMenu()` → `diff/widgets/diff_line_menu_items.dart` | **The gap was larger than the corrected second pass reported.** Reading spec's own 05-G block verbatim (`{ label: 'Stage 12 lines' }, { 'Stage hunk' }, { 'Unstage hunk' }, { 'Copy lines' }, { sep }, { 'Discard 12 lines…', danger }`) shows four differences, not one: the missing `Discard`, plus `Stage line` vs `Stage`/`Stage N lines`, `Copy line` vs `Copy lines`, and spec listing **both** hunk directions as separate entries where the code ternaried between them. **Fixed, all four.** Both hunk items now always render with the inapplicable direction disabled (`enabled: false` *and* `onTap: null` — `enabled` alone is a visual signal only, see `gbm_menu.dart`); the count comes from `_DiffHunkSection`'s checkbox selection using 05-F's own "right-click inside the selection keeps the batch" rule. `Discard` needed a **new capi** — `gbm_stage_lines`/`gbm_unstage_lines` are `git apply --cached` (index only), so `gbm_discard_lines` was added (`git apply --reverse` without `--cached`, patch built with `unstaging=true` since that flag means "will be reverse-applied, check the new side"). It is offered only on the unstaged side and always routes through the discard-changes dialog's new line mode, never straight to the controller. **Follow-up defect, found by writing the missing coverage rather than by reading the diff**: that new line mode reaches the dialog through a URL, and the router's inline parsing cross-nulled `hunk` against `line`, so a half-parsed line selection silently degraded to *whole-file* discard behind the same danger button. Parsing moved to `DiscardChangesRequest.fromQuery` (`features/dialogs/discard_changes/discard_changes_request.dart`); an unhonourable line request is now `isMalformed` and the dialog offers `Close` and no destructive button. |
| 05-H Stash entry | 符合 | `stash_menu_items.dart` | Labels and order match spec exactly (6 items). Reference-quality. |
| 05-I Conflict hunk | 符合 | `conflict_hunk_menu_items.dart` | Labels and order match spec exactly (5 items). Reference-quality. |
| 05-J Branch folder | 符合 (fix/worktree-and-working-copy-refresh) | `branch_folder_menu_items.dart` | ~~Matches spec's 4 items (aside from a possible deliberate omission — see pending device/widget-tier note in Phase 3).~~ Spec revised 2026-10-21 (P16 `REVISIONS`, 使用者裁定): `Delete merged branches…` and its separator are removed from spec and code alike — the label promised a dialog ([UX-ellipsis-promises-a-dialog]) and none existed; it sent `git branch -d` for the whole folder. 3 items now. |
| 05-K Commit file | ~~**部分修復**~~ → **符合** (Tier 4 / #58 + #59) | `changed_files_panel.dart` menu build | **Fixed in two rounds.** Tier 1 (#53) wired the two (i)-classified top-level items — `Compare with working copy` (opens a Compare tab via `compareTabsProvider.open(left: <oid>)` with a null `right`, then `context.go`, mirroring `sidebar_panel.dart`'s `_compareStash`; `push` would stack the tab over History rather than switch to it) and `Open terminal here` (the repository work dir, like 05-A/05-F — a historical commit's file has no directory of its own). Tier 4 closed the rest, and **both of that round's premises needed correcting**. (1) `Open file at this revision` / `Save this revision as…` were classified **(ii)** "no blob-read entry point", which was true, but the entry point they needed is not the one #58 sketched: neither displays content in-app, so `gbm_export_file_at_revision(session, revision, path, destPath)` writes raw bytes to a destination instead of returning content inline — binary-safe by construction, where a JSON string payload could not have carried an image at all. (2) `Restore and stage` / `Export as patch…` were blocked on `GbmMenuItem.submenu`'s flyout, which was the *real* blocker for the whole group and turned out to be a `gbm_menu.dart` change, not a 05-K one: the trigger row had a permanently-null `onTap`. Both landed; the parity test's 05-K group is now asserted against the full catalog with **no `skip`**. Two documented deliberate outcomes: `Restore file to this state` and `Restore and stage` open the same dialog (`restore_file_dialog.dart` has always offered both as two buttons, because the confirmation text is identical), and `Export as patch…` writes the whole commit's patch, since `gbm_patch_export` is `git format-patch -1 <commit>`. Remaining, not fixed: the *catalog's* own 05-K submenu lists four children where spec lists five — `Restore file to before this state` is absent from `gbm_context_menus.dart`. Left alone on purpose, since that catalog is this test's acceptance baseline — tracked as **#71**, which also notes that this audit's method (render site vs. catalog) could not have caught a catalog-vs-spec drift in any group. |

**Net**: after Tier 3, **all 11 groups are checked against the catalog with
no `skip`** — the parity test has no skipped assertions left, so H1's root
cause (a catalog nothing under `lib/` imports) can no longer drift
unnoticed in any group. Eight of the eleven are now pure
`*_menu_items.dart` functions; 05-A, 05-C and 05-K keep private render-site
builders for reasons recorded in their own rows. The post-Tier-4 text
follows: 7 of 11 groups (05-D/F/G/H/I/J/K) are checked against the catalog
with no `skip`; six of those are also reference-quality pure
`*_menu_items.dart` functions and remain the template for the rest. 05-B and
05-E are the only unfixed groups left. The original
post-Tier-1 text follows: 6 of 11 groups (05-D/F/G/H/I/J) are
reference-quality … 05-K is partially fixed (its two wireable items landed;
the other four need capi or a submenu flyout).
The original text follows: 4 of 11 groups (05-D/H/I/J) are reference-quality
and can be used as the template for fixing the other 7. 05-A and 05-C's apparent
"gaps" are deliberate, documented reductions — not gaps. **Correction
note**: the first pass of this audit derived 05-F and 05-G's findings
from a `label: '...'` grep, which is blind to menu items whose label is
a ternary expression (`staged ? 'Unstage line' : 'Stage line'`) rather
than a literal string — this under-counted both menus significantly (see
the "corrected" markers in their rows above). 05-B, 05-E, and 05-K were
already read in full in the first pass and needed no correction beyond
adding the "why" context their own doc comments supplied. The lesson:
grep is a fine way to generate a *candidate* list, but every render site
needs a full read before its row is trusted — exactly the risk this
audit's plan flagged going in.

---

## Page 06 — Dialogs (16 entries in spec's DIALOGS table)

| Spec dialog | Verdict | Evidence | Reason |
|---|---|---|---|
| Switch repository | 符合 | `repo_switcher_popover.dart` | Correctly a popover, not a modal dialog — matches spec's own note that this is deliberately lightweight, not one of the 33 modal dialog routes. |
| Clone repository | ~~符合 (documented gap, iii)~~ 符合 (feat/new-repository-dialog) | `clone_repository_dialog.dart` | ~~Already recorded in CLAUDE.md: no `git init`/clone capi entry point exists; File → Clone repository… stays disabled by design.~~ Corrected 2026-10-23: the entry point exists (`gbm_clone_start`, a background job, P15 B) and the dialog follows DLGS; spec revised the same day (P16 `REVISIONS`, 使用者裁定) to add 「瀏覽…」 beside 目標路徑, picking the parent folder. |
| New branch | ~~符合~~ → **符合** (fixed, feat/p19-panel-template-conformance 第二輪) | `RoutePaths.newBranchDialog`, `features/dialogs/new_branch/`, `sidebar/widgets/branch_row_actions.dart` | **The old evidence was 「Route exists」, and that is exactly [SPEC-cell-names-capability]: the cell named a capability instead of asking whether the entry points reach it.** They did not. 05-B's `New branch from here…` called `promptText()` — a generic single-field 「Branch name」 box — so none of P17's four fields (名稱／從哪裡分出／建立後 checkout／同時 push 並設為 upstream) were reachable from the sidebar, and the start point the menu item's own name promises was invisible. Two further defects behind the same wall: the dialog's own start-point control was a three-way dropdown plus a free-text `TextField` with **no controller and no initialValue**, so a hash carried in from a commit row sat in `_startRef` while both boxes rendered empty (P17's field is a single 「從哪裡分出」 row — this deliberately overrules P06's dropdown wording, P17 being the 260820 revision); and `createBranch(setUpstream:, upstream:)` had taken both arguments since it was written with **zero** call sites passing them, which is P17's fourth checkbox absent by [CULT-orphan-wiring] rather than by decision. **Fixed**: 05-B pushes the real route with `startPoint`, the start point is a shared searchable `GbmRefPicker` (the same one Checkout uses), and the push-and-set-upstream checkbox is wired. |
| **Rename branch** | **符合** (fixed, Tier 0c) | `RoutePaths.renameBranchDialog`, `features/dialogs/rename_branch/` | Built against **P13 section A**, the design added on 260820 — which is why this was deliberately deferred in Tier 0 rather than built blind (see issue #45's history). All three spec entry points now reach it: 05-B context menu (naming the clicked branch), Branch menu, and F2 (both falling back to HEAD). The classification was optimistic: `gbm_branch_rename` did exist, but P13's "遠端連帶處理" needed it extended with `renameRemote`/`remoteName`/`askpassDir` plus a `--unset-upstream` step, since `git branch -m` carries tracking config across. |
| Delete branch | 符合 | `deleteBranchDialog` | — |
| Checkout | 符合 | `checkoutDialog` | — |
| Merge | 符合 | `mergeDialog` | — |
| Rebase | 符合 | `rebaseOntoDialog` | — |
| Stash changes | 符合 | `stashChangesDialog` | — |
| Restore file to this state | 符合 | `restoreFileDialog` | — |
| Discard changes | 符合 | `discardChangesDialog` | — |
| Force push | 符合 | `forcePushDialog` | — |
| Delete remote branch | 符合 | `deleteRemoteBranchDialog` | — |
| Prune remote branches | 符合 | `pruneRemoteBranchesDialog` | — |
| Repository settings | 符合 | `repositorySettingsDialog` | — |
| Preferences | 符合 | `preferencesDialog` | — |

**15/16 present, 1 documented absence (Clone).** Rename branch was the one
real gap and is fixed (Tier 0c).

### Dialogs beyond the spec's 16 — entry-point audit

Per this audit's scope rule, the question isn't whether these dialogs
should exist (they're documented, shipped `docs/FEATURES.md` scope) but
whether their **entry point** is a context menu or the menu bar.

- `aboutDialog`, `keyboardShortcutsDialog` — reached via Help menu (page
  04's Help section). **符合** — legitimate menu-bar entries, just not
  listed in DIALOGS because the spec documents them via the Help menu
  itself instead.
- `manageBaseFoldersDialog` — see the Preferences page (11) section below
  for whether this duplicates the "Repository sources" tab.
- `credentialDialog`, `checkoutRecoveryDialog`, `deleteBranchRecoveryDialog`
  — auto-triggered recovery/credential flows per CLAUDE.md's "Credential
  and recovery flows" section, not user-initiated navigation. Out of scope
  for the context-menu/menu-bar entry-point rule (they have no menu entry
  by design — they interrupt).
- `manageStashesDialog`, `manageWorktreesDialog`, `manageRemotesDialog`,
  `createTagDialog`, `operationLogDialog`, `blameDialog`, `fileHistoryDialog`,
  `lineHistoryDialog`, `reflogDialog`, `undoLastDialog`,
  `interactiveRebaseDialog`, `manageSubmodulesDialog`, `bisectDialog`,
  `manageLfsDialog`, `patchesDialog`, `cleanUntrackedDialog` (16 dialogs) —
  **多出，入口面不合規**. Their *sole* entry point is
  `lib/features/workspace/widgets/tab_row.dart`'s `_MoreMenu`, an 18-item
  overflow menu attached to the tab row — not a context menu target from
  page 05, and not one of the 7 menu-bar menus from page 04. See "Page 02
  item 13" finding for the full detail; recorded once here to avoid
  duplicating the list.
  - Two of the 18 items (`Repository Settings…`, `Preferences…`) are
    **duplicate entry points** — both already exist on the menu bar
    (Repository → Settings…, File → Preferences…) per page 04.
  - Labels use Title Case (`Stash Changes…`) against the project's own
    documented sentence-case convention (`gbm_menu_model.dart`'s doc
    comment: "Sentence case throughout, including button labels").

---

## Architectural findings that span multiple pages

### F-A. `tab_row.dart`'s `_MoreMenu` is a third, spec-unsanctioned entry surface (**largely fixed, Tier 6b / #62**)

> **Resolved in Tier 6b**, and the resolution was already written down: this
> finding was logged as needing a design decision, but spec **page 14**
> (`進階功能的入口與載體`, added 260820) *is* that decision. It was missed
> because this matrix's own banner said the spec had 16 pages when it has 21.
> The overflow menu is now **2 items** and the standalone buttons **1**; a
> new **Tools** menu (page 14's `TOOLSMENU`, placed between Remote and Help)
> takes nine, the file context menu's new `History ▸` flyout takes three,
> `Stash changes…` returns to the Branch menu, two duplicates are dropped and
> `Operation Log…` went with F-B. What remains is what spec assigns no home
> to (`Create tag…` → #84, `Undo last operation…` → #85) and `Cherry-pick…`,
> whose dialog has no other entry point and whose spec is self-contradictory
> (#86). Page 14 also routes the twelve management panels to **tabs** —
> **all twelve are now ported (Tier 6c)**, their dialogs and routes deleted,
> so the repo-scoped dialog count is 22 rather than 34. Each panel's
> `PANELSPEC` fields that had no backing data are listed on #76 rather than
> faked; see CLAUDE.md's "Tier 6c" section for the per-panel reasoning.

The spec's page-02 item 13 / page-03 item 9 describe the tab row as: two
persistent tabs (History / Working Copy) + an additional closable Compare
tab when opened — nothing else. The actual `TabRow` widget also renders:

- An 18-item overflow menu (`_MoreMenu`) that is the *only* entry point for
  every dialog beyond the spec's DIALOGS table (see page 06 above).
- Three standalone buttons: Merge…, Cherry-pick…, Reset… — none named in
  the spec's tab-row item, though `Merge`/`Cherry-pick`/`Reset` do have
  legitimate menu-bar (`branchMergeIntoCurrent`) or context-menu (05-E)
  homes already.

Per this audit's scope rule, this is the single largest source of
"functionality beyond spec, but through a non-conforming entry point."

### F-B. Log panel has two competing implementations (260820 修訂 — verdict hardened)

Spec page 10 defines Log as a bottom drawer (`main.log` splitter,
draggable height, zero space when collapsed). The code has both
`lib/features/log_drawer/` (matches the spec) and a separate
`operationLogDialog` modal route, reachable only from `_MoreMenu`. Same
concept, two surfaces — full detail in the page-10 pass below.

**P16's REVISIONS settles which one is wrong.** At audit time this was
logged as an ambiguity: the spec described a drawer, the app had both, and
nothing said the dialog was forbidden. REVISIONS now states it outright —
「只留抽屜；**operation-log dialog 從規格中刪除**（LOGRULES 新增「只有一
套」一列）」. So this is no longer "two implementations of one concept,
pick a winner" but a **named removal**: `operationLogDialog`, its route
constant, its `_MoreMenu` entry and `features/operation_log/` are now
非規格內容 and should go, with the drawer keeping the feature. That also
answers the open question tracked on **#61**, which was waiting for
exactly this ruling.

**Done in Tier 6a (#61).** The route constant, its `app_router.dart`
registration, the `_MoreMenu` entry and `features/operation_log/` are all
removed, along with the now-orphaned `RepoSessionController
.clearOperationLog()`. One deliberate capability loss: the dialog's `Clear`
button was not ported, because LOGRULES' 匯出 row lists only
`Copy all、Save as…` and its 保留 row already bounds the list (500 entries,
2,000 via Preferences, 7-day file rotation). The drawer's reachability was
proved *before* the deletion by
`test/integration/workspace_log_drawer_reachability_test.dart`, which
asserts View → Log (`Ctrl/Cmd+Shift+L`) expands the `main.log` pane — a
size assertion, since `LogDrawer` is always mounted and only its height
distinguishes open from collapsed.

---

## Page 01 — Platform & window chrome

| Item | Verdict | Evidence | Reason |
|---|---|---|---|
| macOS: menu bar in system tray only | 符合 | `platform_menu_bar_host.dart:58`, `workspace_screen.dart:249` | `PlatformMenuBarHost` builds a native `PlatformMenuBar`; `MenuBarRow` is conditionally hidden via `if (!isMacOS)`. |
| Windows/Linux: in-window menu bar, all 7 spec menus | 符合 | `workspace_screen.dart:249-265`, `gbm_menu_model.dart:98-280` | `MenuBarRow` renders on Windows/Linux with all 7 menus. |
| Windows/Linux: custom title bar (minimize/maximize/close, lucide icons) | ~~**缺少**~~ → **符合 (by design)** (Tier 5 / #60) | Spec page 01's own prose, quoted below; `pubspec.yaml` correctly has no `bitsdojo_window`/`window_manager`/`window_size` dependency | **This row was wrong, and wrong in the direction that would have cost the most work.** It read the page-01 mockup as a requirement to *draw* a title bar; the spec says the opposite. Page 01's intent line: 「三平台統一樣式，只有 menu bar 位置與**標題列跟隨系統**」. Its 「依平台不同的部分（僅三項）」 panel, item 2: 「**標題列按鈕位置與號誌燈樣式沿用系統原生**」— and the other two items in that same three-item list (macOS `PlatformMenuBar`, the system file picker) unambiguously mean "use the OS's own facility", so item 2 is the same sentence shape. The facing 「統一的部分」 panel scopes Flutter self-drawing to 「視窗**內**所有內容」 — the title bar is deliberately placed in the *other* list. The three mockup cards illustrate what each OS's **native** decoration looks like: the macOS card draws red/amber/green traffic lights with exactly the same `{{ ic… }}` placeholder technique the Windows/Linux cards use for minimize/square/close, and nobody reads the macOS card as "hand-draw the traffic lights". #60's "lucide icons" came from this misreading. Relying on native decorations, which is what the app already did, **is** the conforming behaviour. Issue #60 closed as not-planned rather than implemented. |
| Windows/Linux/macOS: native title bar reads `git-branch-manager` | ~~(not audited)~~ → **符合** (Tier 5, `0bf8971`) | `windows/runner/main.cpp:30`, `linux/runner/my_application.cc:48,52`, `macos/Runner/MainFlutterWindow.swift`, `macos/Runner/Base.lproj/MainMenu.xib:333` | **A real page-01 gap this audit missed entirely** while chasing the imaginary one above: all three mockup cards title the window `git-branch-manager`, but every platform still carried Flutter's scaffold default `gbm_flutter`. `lib/app.dart:14`'s `MaterialApp.title` does not reach the OS window title on desktop, so this could only be fixed in native runner code. **Stated honestly, so this row does not repeat the mistake above**: the title *text* is evidenced only by the mockups — no page-01 prose names it — so the reason to change it is that `gbm_flutter` is an unedited scaffold leftover while every other surface in the project (`MaterialApp.title`, the Info.plist usage descriptions, the README, the repo itself) already says `git-branch-manager`. `PRODUCT_NAME`/`BINARY_NAME` were deliberately left alone: they are also the built artifact names and `release.yml:161,204,226,254` hardcodes `gbm_flutter.app`/`.exe`. macOS additionally needs a deferred (next main-queue turn) re-assignment — measured, not defensive: a synchronous set in `awakeFromNib`, in the xib, or in `applicationDidFinishLaunching` is all reverted to `CFBundleName` before the window is on screen. Covered by `test/platform/window_title_test.dart`, which asserts the runner sources directly because no Dart test tier can reach them and PR CI never builds Windows at all. ~~**Still not addressed**: macOS's Apple-menu/About/Quit app name remains `gbm_flutter`~~ → **addressed** (fix/macos-about-dialog-parity, #67 closed): `macos/Runner/Info.plist`'s `CFBundleName` now holds the literal `git-branch-manager` instead of `$(PRODUCT_NAME)`, which is #67's candidate fix 1 — it decouples the *display* name from the *artifact* name, so `PRODUCT_NAME` stays `gbm_flutter` and `release.yml:161,204,226,254` keeps working untouched. Verified on a real `flutter build macos --debug`: the built bundle is still `gbm_flutter.app` with `CFBundleExecutable = gbm_flutter`, and its `Contents/Info.plist` reads `CFBundleName = git-branch-manager`. Still a different surface from the window title, and page 01's macOS card still does not draw the Apple menu — so this remains polish, not a conformance verdict. The CI hole that made the runner-source test necessary is tracked as #69 (it is one platform wider than stated above: PR CI runs no `flutter build macos` either). |

## Page 09 — Splitters (8 entries, `GbmSplitPane` + `tokens.dart`)

~~All 8 conform: default extent/ratio, minimum size, axis direction, and
double-click-to-reset all match the SPLITTERS table~~ → **6 符合, 2 使用者裁定的偏離**
(feat/working-copy-vertical-file-lists). Six still conform on every axis, backed by a
single `GbmSplitPane` widget with a `spec` parameter keyed to each `storageId`
(`main.sidebar`, `main.detail`, `main.files`, `main.log`, `cw.files`, `cw.panes`).
`main.log` defaults to collapsed/zero-extent as specified; `cw.panes` uses the
`[1, 1.12, 1]` flex ratio verbatim. Persistence goes through
`panelLayoutRepositoryProvider`, and `View → Reset panel sizes` clears it.

**The two Working Copy rows are overruled, and it is the `dir` column that goes.**
`SPLITTERS` reads `{ id: 'wc.columns', where: 'Unstaged ↔ Staged', dir: '垂直',
def: '1 : 1', min: '200px' }` and `{ id: 'wc.diff', where: '檔案區 ↔ Diff', dir: '水平',
def: '46 / 54', min: '150px' }`. `dir` is the *divider's own* direction, so those two
cells say「Unstaged and Staged sit side by side」and「the file area sits above the
diff」— which is what shipped, and what the user asked to be changed:
「目前左右不好看檔案內容」. Both dividers are now rotated: `wc.stack` (vertical
divider ⇒ Unstaged **above** Staged, flex `[1,1]`, min **96**) inside `wc.files`
(horizontal divider ⇒ file lists **left**, diff right, extent **260** / min **180**).
The storage ids changed with the axes, deliberately — [FLU-splitpane-axis-change] makes
re-keying an obligation, since `46/54` was a height ratio and `min: 200` a width floor,
and neither means anything on the other axis.

**Four of the five new numbers have no spec source and are recorded as such**
([SPEC-absent-not-faked]): extent 260, min 180, the stack's min 96, and the drop hint's
replacement wording 「拖曳檔案到下欄 = stage」 (spec's own string is 「拖曳檔案到右欄 =
stage」, which after the rotation names a column that is not there). Only the `[1,1]`
ratio survives from the spec's own cells. **96 is measured, not chosen**: bisected
against the board's own overflow guard at 85 red / 86 green, so the true floor is 86 and
the constant carries 10px of headroom; the exact-constant part of it is 78px of chrome
(header `rowHeightCompact` 26 + hint margin `space2` 8 + padding and borders 18 + one
26px file row). Full derivation and the two window widths it was drawn against:
`docs/claude-design-demo/working-copy-layout-spec.html`.

**符合 6 / 使用者裁定的偏離 2** — no orphaned or extra splitters found. Note this is a
*deviation*, not a gap: the rows were implemented, conformant, and then overruled, which
is [STRUCT-working-copy]'s checkbox situation exactly. Do not "fix" either row back.

---

## Page 02 — History (16 numbered items + the 〈Graph 連線規則〉 prose block)

| # | Item | Verdict | Evidence | Reason |
|---|---|---|---|---|
| 1 | Menu bar (Alt/Ctrl+F2 opens first menu) | 符合 | `workspace_screen.dart:385` | — |
| 2 | Toolbar: Fetch/Pull/Push (Push primary) + Branch/Stash, all disabled during conflict | ~~符合~~ → **符合** (feat/p02-action-toolbar) | `features/workspace/widgets/action_toolbar.dart`, `workspace_screen.dart`, `gbm_action_availability.dart:33-45` | **This row checked the gate and passed for it, while the surface being gated did not exist.** The old verdict's title ("Fetch/Pull/Push disabled during conflict") is not what item 2 says: item 2 *is* the toolbar row under the menu bar (`spec_raw.html:1245-1255`), and 「三顆同組。Push 為主要樣式。」describes buttons, not a permission rule. Nothing under `lib/` rendered them — Fetch/Pull/Push had exactly two entry points, the keyboard shortcut and the Repository menu — so `gbm_action_availability.dart` was greying out a bar that was never drawn. Same shape as rows 11, 12 and 14 below. `ActionToolbar` now renders all five buttons on all three platforms, wired from the same `Map<GbmActionId, VoidCallback?>` the keyboard/system-menu/in-window-menu paths dispatch through, so the conflict gate arrives through `isActionEnabled()` with no second source. Branch/Stash are mockup-only (no prose names them) but the spec's own icon choices — `git-branch-plus`, `inbox` — name their actions, and no prose contradicts them, so the prose-wins rule had nothing to overrule. **Recorded reduction**: P17 wants Alt+click on toolbar Pull to open a Pull dialog with the apply mode pre-selected; `route_paths.dart` has no pull dialog route, so only the plain click (「直接用 Preferences 的預設套用方式走」) is wired. **Third instance of this shape, and it is not specific to `isActionEnabled()`** _(feat/p03-working-copy-redesign)_: P03's 「all 7 `SCOPES` granularities implemented」 rested on `WorkingCopySelectionState.getCheckState()` and `FileTreeNode.getCheckState()` — existing, correct, unit-tested, and called by **nothing under `lib/`**. Any helper can stand in for the surface; the tell is that the cell names a *capability* rather than the widget that draws it. It cuts both ways, too — because the cell never named a widget, removing every checkbox from Working Copy left it looking unchanged. |
| 3 | Search commits (Ctrl/Cmd+F) | 符合 | `commit_search.dart:8-28` | message/author/hash-prefix. |
| 4 | Sidebar: 3 sections, branches merged into ONE tree | 符合 | `sidebar_panel.dart:32-38,417-420`, `branch_tree_builder.dart:127-171` | `mergeLocalAndRemoteBranches()`. |
| 5 | Splitter A | 符合 | `workspace_screen.dart:326-331` | — |
| 6 | Commit list — lane rendering + ref chips | **部分符合 (缺少 the chip-merge rule)** | `commit_row.dart`, `graph_ref_chips.dart:1-16` | Lane/curve rendering exists. But `refChipsForCommit()` returns **every** ref pointing at a commit as its own chip with no logic to (a) merge a synced local+origin pair into one cloud-icon chip, or (b) render a separate dashed chip only when diverged. A synced branch currently shows two chips where spec wants one. Confirmed by direct read, not just the agent's grep. Classification **(i)** — data is already available (`RefSnapshot`), this is a pure rendering-logic gap. |
| 7 | Splitter B | 符合 | `workspace_screen.dart:318-323` | — |
| 8 | Commit detail panel | 符合 | `commit_detail_panel.dart` | monospace, subject+body. |
| 9 | Splitter C | 符合 | `workspace_screen.dart:318-323` | — |
| 10 | Changed files (arrow-key nav, dedicated 05-K menu) | 符合 | `changed_files_panel.dart` | Note: 05-K's own item content has separate gaps — see page 05 section above. |
| 11 | Status bar (branch/ahead-behind/counts) | ~~符合~~ → **符合** (fix/fetch-gone-marking-and-log-levels) | `status_bar.dart`, `workspace_screen.dart` | **This row was wrong.** It checked that ahead/behind rendered, not that P02's own 「status bar 的 ahead/behind 改顯示 `upstream gone`」 clause did — which was absent entirely, including for a branch whose upstream had *already* been pruned (`RefInfo.isGone`), not just for this round's new pending marks. `StatusBar` now takes `upstreamGone`, which **replaces** rather than joins the counts: they are measured against a ref that no longer exists, and the case that matters most rendered nothing at all before (a branch exactly in sync reports 0/0, so neither block drew). The caller evaluates it through the shared `isEffectivelyGone()`, so the sidebar and the status bar cannot disagree. |
| 12 | Branches — single tree, Prune required to remove gone refs | ~~符合~~ → ~~符合~~ → ~~符合~~ → ~~部分偏離（使用者裁定）~~ → **部分偏離（使用者裁定，第二次）** (fix/branch-prune-and-gone-marking) | `branch_tree_builder.dart:127-171`, `sidebar/gone_marking.dart`, `repo_session_repository.dart`, `sidebar/widgets/branch_tree_item.dart`, `sidebar_panel.dart`, `test/features/sidebar/branch_tree_item_test.dart`, `.../branch_tree_item_row_chrome_test.dart`, `.../branch_actions_alignment_test.dart`, `.../sidebar_panel_multi_select_test.dart` | **This row checked the wrong half twice, and passed both times.** _(fix/sidebar-p02-branch-rows)_ Even after the gone-marking round below, this row still had **no evidence about the tree rows themselves** — only about `isGone`. P02-12's own wording is 「Branches — 單一樹狀清單 … 名稱中的斜線自動摺成資料夾」, and the spec's `BRANCH_TREE` mock draws the folded leaves as **末段名稱** (`graph-lanes`, not `feature/graph-lanes`); the code printed `ref.shortName`, i.e. the full path, so the folder row and its child both spelled the prefix. Four further defects sat in the same rows, three of them P13 `MULTIKEYS` / `BRANCH_STATES` rather than P02: a `Checkbox` the selection model does not contain; single-click bound to checkout where `MULTIKEYS` says 「單擊 ＝ 只選這一項」 and `BRANCH_STATES` says 「點兩下即 checkout」; a hand-rolled `InkWell` that never received `surfaceHover`, so hover was the ~4% `ThemeData` default and invisible on a real display; and an actions button rendered only when it had a callback, so the column it should form was broken by every row without one. **Removing the checkbox is not a deletion**: `value: selected` was the *only* consumer of `selected`, so the row is routed through `GbmRow` and paints `surfaceSelected` first — the commits are ordered so no intermediate revision has invisible selection. Alignment is asserted by measuring `getRect().right` of two buttons at **different folder depths**, not by a pixel constant. **Found while doing it**: Shift-range read `_selectableBranchNames()` (git ref order) while its own doc comment claimed 「the rows as rendered」 — a real latent bug whose first visible symptom is Compare greying out, since `COMPARES` enables it only at exactly 2. The old test passed because it used `containsAll`, a superset check. **`BRANCH_STATES`' 「永遠置頂於所屬資料夾內」 was then fixed in the same branch**, on request, after this row was first written: the pin is now first among its *siblings* at every depth (`branch_tree_builder.dart`'s comparator) and applies with or without a query, instead of being hoisted above the whole tree only while filtering. The filter half stopped being a special case — HEAD is added back into the builder's input rather than prepended above the tree, which is what gives it a folder to sit in. **The reading this commits to**: where P02-14 rule 7's bare 「永遠置頂顯示」 and `BRANCH_STATES`' folder-scoped clause disagree, the specific rule wins, so a matching folder sorting before HEAD's folder renders *above* HEAD and that is conformant — `sidebar_current_branch_pin_test.dart` asserts exactly that row order, and every fixture there puts HEAD inside a folder because a root-level HEAD cannot tell the two readings apart. _Below, the previous round's finding, unchanged:_ **This row checked the wrong half and passed for it.** "Prune required to remove" was true — nothing auto-pruned — but P02's three-stage 〈遠端分支被刪除時怎麼看得到〉 had **no source of truth for stages 1 and 2 at all**, so a deleted remote branch was invisible until the user pruned it manually and thereby skipped straight to stage 3. Root cause: `RefInfo.isGone` comes solely from git's `%(upstream:track)` `[gone]`, which git only reports **after** the remote-tracking ref is already deleted locally, and `FetchOperation` deliberately does not pass `--prune`. The fix supplies the missing fact from `git remote prune --dry-run` (the existing `gbm_remote_prune_preview`), fired automatically after a successful fetch for exactly the remotes that fetch touched, and accumulated into `RepoSessionState.gonePendingByRemote`. Nothing is deleted — stage 3 stays the user's call, asserted by a test that the whole flow dispatches no prune/delete command. **Deliberately not `fetch --prune`**: P10's mockup shows `git fetch --prune origin` but the same panel then says 「標記為 gone（尚未 prune）」, contradicting itself; per the Tier 5 precedent the prose wins. **Superseded on the pin, by the user's decision** _(feature/head-branch-removal)_: `BRANCH_STATES`' 「永遠置頂於所屬資料夾內」 and `BRANCH_TREE`'s mock are **no longer honoured** — the comparator sorts HEAD like any other leaf, and every level is 「folders (alphabetically) → leaves (alphabetically)」. The reading committed to above (「where rule 7 and `BRANCH_STATES` disagree, the specific rule wins」) is therefore moot: neither is implemented. Folders-before-leaves stays, because the user drew the line at *branch priority* and a folder is structure. **The visual half of `BRANCH_STATES` is untouched** (bold + full-row `surfaceSelected`), and is now the only marking HEAD gets — which is also what `branch_selection_rules.dart`'s 「HEAD is never bulk-selectable」 rests on. `sidebar_current_branch_pin_test.dart` is renamed `sidebar_current_branch_no_priority_test.dart` and asserts the inverse; `branch_tree_builder_test.dart`'s group keeps every fixture with HEAD alphabetically last so a reinstated pin fails rather than passing by coincidence. Ledger: 「側邊欄目前分支不再置頂」. **Superseded again on the Prune half, by the user's decision** _(fix/branch-prune-and-gone-marking)_: P02-12's 「Prune required to remove gone refs」 and the three-stage 〈mark → badge → explicit Prune〉 reading above are **no longer what ships**. A successful fetch now prunes automatically in the background, restricted to refs that the `--dry-run` preview says are gone upstream **and** that no local branch claims; a ref with a local branch keeps its cloud-off marking untouched, because the user can still repush it. The user's reason is that prune is not a concept a user should have to hold — 「delete 不要讓使用者知道 prune，背景做掉」. `Remote → Prune remote branches` survives as the manual fallback, so stage 3 is still reachable, just no longer mandatory; the word prune appears nowhere in a context menu. **Only fetch-triggered previews auto-prune**, discriminated by the pre-existing `_autoPrunePreviewsInFlight` counter — the Prune dialog requests a preview of its own, and an undiscriminated rule would delete the refs it is listing out from under the user, whose next click then fails on refs that no longer exist. **Three defects in this same row, all found from one user bug report**, all fixed here and none of them about prune: `mergeLocalAndRemoteBranches()` matched a remote ref only against a local branch's *upstream config*, so a branch pushed without `-u` produced either a duplicate leaf (nested names, a `List`) or silently lost its local row (root names, a `Map`) — which is the whole of the reported 「灰雲／黃雲斜線」 symptom; `RefInfo.upstream` was likewise the only input to gone marking, so the same branches could not be marked at all through the correct path; and the `local` badge of `BRANCH_STATES` row 3 had **never been implemented** (a repo-wide grep for the literal found nothing), while `dim` was applied to gone rows where the `BRANCH_TREE` mock marks `dim: true` only on `state:'remote'`. `RemoteBranchIndex` (`data/models/remote_counterpart.dart`) is now the single source for 「which remote ref does this local branch correspond to」, read by the merge, the gone marking, the row chrome, the auto-prune filter and the delete dialog. Ledger: 「prune 壞掉的表象下有六個缺陷」. |
| 13 | Tab row: 2 persistent tabs + badge, **中央區最上方** | ~~符合~~ → **符合** (feat/p03-working-copy-redesign) | `workspace_screen.dart`'s `_centreColumn()`, `workspace_tab.dart:56-61`, `test/integration/` tab-row placement group | **This row checked the tabs, never where the row was.** P02-13 and P03-9 both say 「中央區最上方」 and both mockups draw `gbm-tabs` inside the pane right of the sidebar; the implementation put `TabRow` in `WorkspaceScreen`'s outermost `Column`, so it spanned the whole window **on top of the sidebar**. The badge/2-tab half was and is conformant. The bug shipped because **all 2039 tests stayed green across the fix** — not one asserted a position, and `find.byType(TabRow)` finds it just as well in the wrong place. The three new tests therefore assert `getRect()` against a *neighbour's* rect, never a pixel constant. Both layout branches (sidebar shown/hidden) share one `TabRow` instance rather than building two that can drift. |
| 14 | Branch filter (Ctrl/Cmd+Shift+E) | ~~符合~~ → ~~符合~~ → **rule 7 偏離（使用者裁定），其餘符合** (feature/head-branch-removal) | `branch_filter.dart`, `branch_tree_builder.dart`, `sidebar_panel.dart`, `branch_filter_repository.dart` | **This row was wrong: it checked that a filter box existed, not that it obeyed P02-14's nine rules.** Six of the nine were gaps. #3 failed on spec's *own* example — `"feature/graph-lanes".contains("gl")` is false — now `matchesBranchFilter()` (substring, then initials over `/ - _ . space` plus camelCase), shared with Tags and Stashes. #4 (expand all while filtering) exposed a pre-existing bug: the panel keyed folders on the display segment while the builder keyed them on the full path, so `feature/sub` and `chore/sub` opened together; `BranchTreeFolder.folderPath` fixes it. #6 (命中/總數) and #7 (current branch pinned, never filtered out) were absent. _Rule 7's mechanism changed afterwards in fix/sidebar-p02-branch-rows_: it used to **replace** the tree row with a pinned row above the tree, which is what forced the pin outside the folder `BRANCH_STATES` wants it in; HEAD is now added back into the tree's own input, so it joins the tree and the comparator places it. The rule still holds and the row is still 符合 — but any future edit reasoning from "replacing, not joining" is reasoning about deleted code. #8 (Esc clears) and #9 (↓ enters the first result) are bound with `CallbackShortcuts` innermost so they beat `DefaultTextEditingShortcuts` without touching the tree's own Esc. #1/#2/#5 already conformed. The query now lives in `branchFilterQueryProvider`, because the History graph converges on it. **Recorded reduction**: ↓ enters the first *branch* result only. **Rule 7 is now deliberately not implemented** _(feature/head-branch-removal)_: on the user's decision the current branch is filtered exactly like any other row, so `sidebar_panel.dart` no longer adds HEAD back into the builder's input. That also removes the folder-with-no-matching-child the exemption used to draw, and made `firstLeafName`'s `skip` parameter dead — it is deleted rather than left as orphan wiring. 「Where am I」 is answered by the expanded-to-HEAD default instead (`ancestorFolderPaths`), which a query overrides anyway since rule 4 opens every folder while one is typed. Rules 1–6 and 8–9 are unaffected; rule 6's 命中/總數 always counted genuine matches and its test is kept as a regression. Ledger: 「側邊欄目前分支不再置頂」. |
| 15 | Repo switcher popover | 符合 | `repo_switcher_popover.dart` | Also now the only place the repository name is shown — see the `TopBar` row below. |
| — | **`TopBar`: a row the spec never asked for** | **removed** (feat/p03-working-copy-redesign) | `top_bar.dart` (deleted), CLAUDE.md's 〈Working Copy (spec P03)〉 table | P02's component table has no row for a top bar; the implementation had grown one. Removed with all five contents rehomed and **nothing lost**: repository name → `RepoSwitcherButton` (item 15), back-to-welcome → `File → Close window` (its handler was *already* `go(welcome)`, so no new action id and no deviation from P04's `MENUS`), theme → `View → Theme`, spinner → status bar. `Refresh` was the only element with no other home — `refreshRepoHistory()` had exactly one caller in all of `lib/` — so `View → Refresh` + bare F5 was added as a **deliberate, recorded deviation** from `MENUS`. Found while doing it: repo state was *not* already on the status bar as assumed; `RepoState::describe()` is non-empty for `indexLocked` too, and nothing rendered that, so deleting blind would have silently dropped 「another git process is running」. |
| 16 | Graph column picker, Date hybrid format + ISO tooltip | 符合 | `graph_columns_selector.dart:56,61`, `graph_date_format.dart:5-26` | Graph/Message locked; relative/absolute date switch + full-ISO tooltip both present. |
| — | **〈Graph 連線規則〉 sentence 1: 「目前開發中的分支永遠佔 lane 0…其他分支一律往右配置」** | ~~never audited~~ → **符合** (fix/history-graph-commit-date-order) | `GraphBuilder.cpp` (`options_.trunkTip`), `LaneAllocator::reserve`, `HistoryProvider.h`'s `HistoryQuery::trunkTip`, `Session.cpp`'s `dispatchRefresh` | **This block was never audited at all** — this section's heading declares its unit as「16 numbered items」, and the prose blocks on the same page fall outside it; grepping all of `docs/reports/` for `lane 0` / `連線規則` / `永遠佔` returned nothing. `GraphBuilder.h`'s three invariants were already a sentence-by-sentence transcription of it and **the second had no implementation**: the first row emitted took lane 0, and the first row emitted is the newest tip, whichever branch that is. Lane 0 is now reserved before the first row and handed to HEAD's tip whenever it arrives, incoming edges included. **Recorded cost, user-ratified**: 「其他分支一律往右」 forbids lending the lane out, so lane 0 is blank for exactly as many rows as there are commits newer than HEAD's tip; History's new uncommitted-changes row fills that gap whenever the working copy is dirty. Three source comments claiming `historySeedRefs()`'s argument order pinned the trunk leftmost were measured false under both orderings and corrected. See `docs/records/2026-10-04-lane-zero-reserved-for-head.md` and [SPEC-audit-unit-is-not-the-page]. |
| — | **〈Graph 連線規則〉 sentences 2–4 (貝茲曲線接進 lane 0, 支線側轉折, 主線不歪)** | 符合 | `graph_edge_geometry.dart`, `graph_column_painter.dart` | Unchanged by this round and now checked rather than assumed: `patchIncoming()` plus the release loop bend every arriving edge into the claimed lane, and the claimed lane never moves for them. |
| — | **Row order follows the Date column** | ~~不符合~~ → **符合** (fix/history-graph-commit-date-order) | `HistoryProvider.cpp`'s `toRevListArgs()` | Not a numbered item either, but a plain contradiction between two things P02 does specify: the Date column renders `row.commitTime`, and the walk was ordered by `--topo-order`, which finishes one branch before starting the next. Measured on this repository: **15 time inversions over 835 rows, 7 of them on merge rows** — the reported 「merge 全擠在最上方」. Now `--date-order`; see `HistoryProvider.cpp`. |

**15/16 符合, 1 real rendering gap (item 6's chip-merge rule)**, plus three previously-unaudited rows added above. Item 2's original 符合 was withdrawn and re-earned by feat/p02-action-toolbar; the count is unchanged because the row was already counted as passing when it was not. **The same is true of item 13** _(feat/p03-working-copy-redesign)_: the tabs conformed, their row's placement did not, and the count never moved because the cell had only ever been asked about the tabs. Three P02 rows have now passed for the wrong half (2, 12, 13) — when re-auditing this page, check the row's *title* against the spec's own wording before reading its evidence.

---

## Page 03 — Working Copy (10 items + 7 SCOPES rows)

**Rewritten in place by feat/p03-working-copy-redesign.** Both of this
section's original claims were wrong, in opposite directions, and neither
was a footnote-sized correction — the previous text is quoted inside the
rows below rather than kept above them.

| Item / SCOPES row | Verdict | Evidence | Reason |
|---|---|---|---|
| 1, 3, 10 — per-file / column tri-state / folder tri-state checkbox | **刻意偏離（使用者裁定）** | `working_copy_board.dart`, `file_list_mode_switcher.dart`, ledger "Working Copy 重新設計" | The spec specifies a checkbox in P03-1, P03-3, P03-10 and `SCOPES` rows 1/4/5. **The user ratified removing all of them**: files move side by **dragging** (a folder row is itself draggable and carries its whole subtree), a whole column goes through `Repository → Stage all` (`Ctrl/Cmd+Alt+A`) or the context menu, and half-staged state is carried by the `+34 −12` counts — which express *more* than a tri-state box, since they distinguish "3 of 40 lines staged" from "37 of 40". **No scope lost its entry point**; each removed affordance's replacement is named in the widget's class doc. Recorded as a deviation, not as conformance and not as a gap. **A deviation moves the burden of proof onto the replacement, and the first sweep of the device tier found it unmet** (C18): the empty column drew its placeholder *instead of* the `DragTarget`, so a repository with nothing staged could not be dropped on — with every checkbox gone that meant it could not be staged at all. Nothing anywhere had ever performed a drop; the widget tests asserted only that a `Draggable` exists. Both are now covered, empty column included. |
| 7 SCOPES granularities | **符合, but this row's old evidence did not prove it** | `diff_scopes.dart`, `scoped_diff_view.dart`, `selection_touch.dart` | The old text asserted 「all 7 … implemented」 with column/folder tri-state resting on `WorkingCopySelectionState.getCheckState()` and `FileTreeNode.getCheckState()` — both of which existed, were correct, were unit-tested, and **had no caller anywhere under `lib/`**. See the new case appended to the gate-vs-surface trap below. **Both are deleted as of C18**, along with `CheckState` and `WorkingCopySelectionState`'s five other checkbox-only methods, so the row can no longer be read off a helper nobody draws. The granularities are now reachable through drag (file, multi-select, range, column, folder), the scope card (hunk-and-narrower), and a text selection (arbitrary lines), each named against the widget that draws it. **And that sentence was still wrong, in a new way** _(feat/p03-working-copy-redesign, after a user report that 「左右 diff view 沒辦法選取 line 去左或右」)_: `SCOPES` has a `how` column, and a granularity being *reachable* is not the input the spec names. Row 6's `how` is 「點 hunk 標頭列（@@ …）」 and `_HunkHeading` was a bare `Text` with no gesture on it at all — its `note` (right-click Stage hunk) was implemented and its `how` was not. Row 7's `how` is 「按住拖過多行，**或 Shift + ↑ ↓**」 and only the drag existed; Flutter's own `SelectableRegion` does not supply the other half, verified by removing the tracker's latch entirely and watching the count stay put. So every non-drag way in was missing, which is exactly what the report was. Both now exist, are covered at the widget tier, and are covered end-to-end at the device tier by `integration_test/stage_lines_flow_test.dart` — six tests: card button and text selection, in both directions, plus the heading click and Shift+↓. **Read a `how` cell as a requirement**; this row's two previous verdicts both failed by treating it as illustration. |
| Multi-select range order (P13 `MULTIKEYS`, applied to this page's two columns) | **符合** (fixed in C18) | `working_copy_board.dart`'s `_keysInRenderOrder`, `working_copy_board_test.dart` | 「範圍要用畫成的順序量」 was violated in the **default** display mode. `_keysInRenderOrder` built a `FileTree` unconditionally, on a comment asserting that both list and tree mode rendered through it; `FileListModeSwitcher.build` hands `items` straight to a `ListView.builder` in list mode and never builds a tree. Measured by pumping both modes and sorting the on-screen text by y: list paints entry order, tree paints leaf order. Shift-dragging from `lib/a.dart` to `lib/b.dart` therefore skipped a `zz.txt` painted visibly between them. The test that should have caught it pumped the default mode while asserting tree order, repeating the same wrong premise in its own comment — so it pinned the defect as correct behaviour. Now one test per mode, each mutation-checked in its own direction. |
| 2, 4 — Splitters | ~~符合~~ → **使用者裁定的偏離** (feat/working-copy-vertical-file-lists) | `tokens.dart` `splitterWcFiles` / `splitterWcStack`, `working_copy_view.dart`, `working_copy_board.dart` | ~~1:1 and 46/54 match `SPLITTERS`. Unchanged, re-checked.~~ **Both dividers are rotated 90° on the user's ruling** — the file lists are a vertical stack (Unstaged above Staged) inside a fixed-width **left** column, with the diff filling the right. `46/54` is gone entirely (it was a height ratio); `1:1` survives as the stack's ratio. See the Page 09 section for the two overruled `SPLITTERS` cells, the four numbers with no spec source, and why the storage keys changed with the axes. |
| 5 — two columns, half-staged legible at a glance | 符合 | `working_copy_board.dart`, `GbmBadge` | `+N −M` per side per row; **0 draws nothing**, because 0 means "not measured" (binary, mode-only, untracked over 1 MiB), not "measured zero". |
| 6, 7 — 50-char summary hint, 72-column ruler | 符合 | `commit_message_box.dart` | Unchanged, re-checked. |
| 8 — diff area | 符合 | `working_copy_diff_pane.dart`, `scoped_diff_view.dart` | **符合 was true of every file the pane could answer for, and an untracked file was not one of them** _(claude/working-copy-untracked-files-qq2gnc, after a user report that 「working copy cannot view untracked file in 2 file era or unified era as unstaged」)_: `git diff` prints nothing for a path in neither the index nor HEAD, so the reply arrived as an ordinary empty diff and both modes drew 「Nothing unstaged」 next to a row badge reading `+12`. Both modes, because `_side()` is shared — the mode switch was never the variable. The same wall made `PartialStageOperation` and `DiscardLinesOperation` answer 「No pending changes found」, so the granularities this page's other row calls 符合 were unreachable for untracked files too. The core answers them with `git diff --no-index` now (`DiffService::workingTreeDiff`) and the rebuilt patch carries a `new file mode` header (`UnifiedDiffParser.cpp`). A diff refused for its size is also no longer drawn as 「nothing」 (`diff_truncation.dart`). Two modes (`2 file` / `unified`). Staging is by **scope** — changes separated by ≤2 unchanged lines merge, never across a hunk — with a button at the end of each run, plus a one-shot temporary scope from an ordinary text selection. The per-line checkbox that used to serve this is gone from `DiffPage`, which is now read-only. In `2 file` mode the two sides are split by a real `GbmSplitPane` (`wc.diffSides`), added in C18: spec page 09's `SPLITTERS` table has no row for it because that table predates 變體 B's two-sided diff, so the spec is *extended* here rather than deviated from — the numbers followed `wc.columns`, the same view's other 1:1 split (that id is `wc.stack` since feat/working-copy-vertical-file-lists; `wc.diffSides` kept both its axis and its numbers, and is the one Working Copy divider that round did not touch). **The default mode is `unified` as of the same round**, so the two-sided split is no longer what opens — the pane now sits in the right half of the view, and splitting *that* into two monospace columns by default would have reproduced the complaint the rotation was for. **The one-shot scope's placement was wrong until a user pointed at it** _(after C18)_: the style demo nests `.variant-B-temp` **inside** `.variant-B-card`, wrapping the selected rows in place while the card goes `.variant-B-card-muted` and its own button `.variant-B-btn-off`; what shipped was an extra card pinned to the top of the column. That was an implementation convenience — a fixed slot cannot reparent the keyed rows below it — and the hazard it avoided is answered by the rows' own `GlobalKey`s, which move the element rather than rebuild it. **A verdict of 符合 on 「a one-shot temporary scope exists」 could not see this**: the cell named the capability, and the demo's DOM is where the placement lives. |
| 9 — tab badge = deduped unstaged+staged count | 符合 | `WorkingCopyStatus.entries` | One entry per path already. |
| 10 — List/Tree toggle: ONE shared preference across Working Copy / History / Compare / Conflict window | ~~缺少 (partial)~~ → **符合** | `changed_files_panel.dart:187`, `compare_page.dart:334`, `conflict_resolve_window.dart:524`, `panel_file_diff_detail.dart:73`, `working_copy_view.dart:141` | **This row was stale, not wrong when written.** It said 「only `working_copy_view.dart:104` actually reads the provider … History, Compare, and the Conflict window never read this provider」. All four now `ref.watch(fileListViewModeProvider)`; the fix landed in an earlier round and this cell was never revisited. Re-verified by grepping every reader, not by sampling. The toggle itself is now `GbmSegmentedControl`, shared with the diff area's mode switch. **And that verdict covers one clause of item 10 out of five** _(feat/working-copy-vertical-file-lists)_: this row's title says 「ONE shared preference across …」, which is item 10's *last* sentence, and the audit unit never included its first two. Quoted in full, since the truncation is what let this sit: 「每個檔案清單標題右側一組兩鍵切換：**平鋪完整路徑，或依資料夾摺成樹狀。樹狀模式下只有一個子項的資料夾會自動串接成 `lib/app/views` 一列，不會逐層縮排浪費寬度。**資料夾列的 checkbox 是三態…收合狀態與模式各清單獨立記憶。同一個設定套用到 Working Copy 兩欄、History 的 Changed files、Compare 的 Files、以及 Conflict 視窗的檔案清單。」 **Both bolded clauses were broken on all six surfaces at once.** `FileListModeSwitcher.leafBuilder` took no label, so every call site drew the item's full path — tree mode nested the row under a folder row and then spelled the prefix again on the leaf, making 「摺成樹狀」 cost indentation and buy nothing; and `FileTree._collapseIfSingleChild` did `leafPath!.split('/').last` when a collapsed chain ended in a **file**, discarding the very concatenated prefix the spec's own `lib/app/views` example is about (the directory branch was already correct, which is why every fixture whose chain ended in a folder looked right). Fixed in that round; the contract is pinned as [STRUCT-leaf-label-from-switcher]. **Corrected the next day (2026-09-06), 使用者裁定**: ~~that round's fix concatenated the chain onto the *file* as well~~ — 「樹狀模式下，我想要的是像 vscode 一樣，folder 可以堆疊名稱，但是檔案不會有 folder」, reported against `docs/ledger/…md` + `docs/rules/…md` drawing as two prefixed file rows with no folder row at all. The collapse now stops at the file, so this clause's verdict rests on the **folder** chain only, which is what the spec's `lib/app/views` example actually shows; the file half was this repo's extension of it and is gone. Item 10's own 「不會逐層縮排浪費寬度」 is still honoured by the folder chain _(fix/working-copy-unified-single-view 追加三)_. **The tell is this row's own evidence column** — five `ref.watch` call sites, i.e. a capability (「the preference is shared」) standing in for the surface (「tree mode folds」), which is [SPEC-cell-names-capability] and, because the clause sat outside the heading's stated unit, [SPEC-audit-unit-is-not-the-page] as well. Note also that item 10 **contradicts itself** on 模式: 「收合狀態與**模式**各清單獨立記憶」 against 「**同一個設定**套用到 …」 four surfaces. The code implements the second (one shared provider) and this row has always ratified that reading; collapse state genuinely is per-list (`FileTreeList`'s own `_expandedFolders`). Recorded, not resolved — nothing in the round turned on it, and it needs a ruling rather than an implementer picking a side. |

**10/10 items accounted for**: ~~6 符合~~ → **4 符合**, ~~3~~ → **4 刻意偏離（使用者裁定）**
— items 1/3/10's checkbox, plus items 2/4's two rotated splitters
(feat/working-copy-vertical-file-lists) — and **2 符合-corrected**: item 10's shared
preference, which was stale, and item 10's 「平鋪／摺成樹狀」 clauses, which were
**broken on all six surfaces** and outside the audit unit this row's heading declared.
Zero open gaps on this page; a deviation is not a gap and is not counted as one, and
the two corrections were real defects that are now fixed rather than reclassified.
One item-10 clause is left **unresolved and flagged, not decided**: the spec
contradicts itself on whether the List/Tree *mode* is per-list or shared, and picking
a side is a ruling, not an implementation detail.

~~**Deliberately absent, recorded rather than faked**: side-by-side diff. The
only occurrence of the phrase anywhere in the spec is a **fake commit message
inside a mockup**, so `side_by_side_diff.dart` / `side_by_side_diff_view.dart`
were orphaned code answering no requirement, and were deleted with their
test.~~ → **使用者裁定加入（2026-08-26）**, corrected in place.

**The spec half of that sentence is still true and stays true**: no page asks
for a side-by-side diff, and the only occurrence of the phrase is still a fake
commit message inside a mockup. What changed is that 「no spec basis」 stopped
being sufficient grounds for deletion — the user ruled side-by-side into
**History's commit detail**, so it is now a user-ratified extension in exactly
the sense P03 item 8's `wc.diffSides` is, and is recorded here rather than
faked or hidden. `side_by_side_diff.dart` and its test were restored verbatim
from `7abb728^`; the view was rewritten, because the deleted one had three
defects no test at any tier could see (a context line took its number from
`kind` rather than from its column, so the *left* column printed the *new*
file's line numbers; blank padding was a fixed 20px beside a wrapped line; and
there was no `SelectionArea`). ~~Scope is History only — Compare, the panels and
the Working Copy are unchanged, and `DiffPage` was not touched.~~ Since
fix/read-failure-states-s3 (S3-dv, user ruling 「history 跟compare 要補齊 working
copy 的 [2 file | unified] + Full file」) Compare carries it too, through the
shared `ReadOnlyFileDiffPane`; the panels and the Working Copy's own switch are
unchanged~~, and `DiffPage` was not touched~~. `DiffPage` and `SideBySideDiffView`
were changed in the same round: built lazily (5,000-line full files), `DiffPage`
lost its caller-less `staged`, and `SideBySideDiffView` reads `truncated`.

**The reason this correction is written here and not only in the ledger**: an
orphan sweep reads this table. Left as it was, the row would have justified
deleting the restored files a second time on grounds the user had already
overruled, which is the trap 「orphan wiring」 rounds keep re-entering. Both
restored `.dart` files carry the same citation in their own doc comments, so
the correction is reachable from the code as well as from here.

---

## Page 07 — Clean/Conflict STATES (8 rows) + MSGS (4 rows)

| STATES row | Verdict | Evidence | Reason |
|---|---|---|---|
| 判定條件 | 符合 | `repo_session_repository.dart`'s `conflictActive` getter (documented in CLAUDE.md) | — |
| Banner | 符合 | `workspace_screen.dart:289-296` | `ConflictBanner` shown only when `conflictActive`. |
| Toolbar Fetch/Pull/Push disabled | ~~符合~~ → **符合** (feat/p02-action-toolbar) | `action_toolbar.dart`, `gbm_action_availability.dart:33-45` | **Same defect as P02 row 2, and for the same reason**: this row's evidence proved the three ids were gated, not that a toolbar existed to gate. It did not. The row now names the widget that renders 「三顆」, and `workspace_conflict_transition_test.dart`'s `spec P02-2 toolbar` group asserts the buttons themselves flip across the conflict↔clean transition (and back), rather than asserting the predicate that decides it. |
| 切分支 disabled | 符合 | `gbm_action_availability.dart:40` | `branchCheckout` gated same way. |
| Working copy gains a Conflicted section | **符合 — corrected** | `working_copy_view.dart:136-138,171-245` | The discovery agent initially reported this as missing. Direct spot-check disproves that: `_buildConflictedSection()` exists, is pinned at the top, rendered only `if (status.conflicted.isNotEmpty)`, capped-height scrolling list with a count badge — matches spec exactly. Recorded here as a concrete example of why this audit spot-checks agent output rather than transcribing it verbatim. |
| Commit disabled until resolved | 符合 | `gbm_action_availability.dart:37` | — |
| Status bar danger styling + op/count | 符合 | `status_bar.dart:118-168` | — |
| 解衝突入口 (Resolve… / double-click) | 符合 | `conflict_resolve_window.dart:1161-1172` | — |

**8/8 符合** once the corrected row is applied.

| MSGS row | Verdict | Reason |
|---|---|---|
| Merge / Rebase / Cherry-pick / Revert message formats | **待查 (unverifiable at this layer)** | The discovery agent flagged these as "缺少/多出" but its own evidence says the opposite: message construction happens on the **native C++ core side** (`originalOperationMessage`, filled by `MergeOps.cpp`/`RebaseOps.cpp`/etc. per `CLAUDE.md`), which was out of this agent's Flutter-only read scope. A verdict of 缺少 is not supportable without reading `src/core/git/ops/*Ops.cpp`. Downgraded to 待查 (pending) rather than asserted as a gap — flagging for a follow-up pass that reads the core, not the Flutter layer, before this row can be closed out. One partial confirmation: the cherry-pick attribution line's Preferences toggle (`cherryPickAddsSourceLine`) does exist client-side (`app_preferences_repository.dart:31,59`), matching that part of the spec. ~~(It was read by nothing: `CherryPickOps.cpp` never passed `-x`.)~~ Wired by user ruling 「接上」 (2026-10-24): `cherryPickRecordsOrigin` → `gbm_cherry_pick(recordOrigin)` → `-x`. |

---

## Page 08 — Conflict resolution window (11 items)

All 11 P8 items are implemented in `conflict_resolve_window.dart`: the
red-dot/green-check/count file rail, the 120px-min file-list/panes
splitter, both side panes with hover-fade apply buttons, the directly-
editable result pane (a real `TextField`, not apply-only), the ①②
order badges (Unicode circled digits, auto-renumbering), per-line discard
+ drag-out, and the bottom action bar (Previous/Next/Mark
resolved/Abort/Continue). The `[1, 1.12, 1]` three-pane ratio is
confirmed in `tokens.dart:543-544`. **11/11 符合.**

---

## Page 10 — Log & background status (5 items) + LOGRULES

| # | Item | Verdict | Evidence | Reason |
|---|---|---|---|---|
| 1 | Status bar repo-status region never displaced | 符合 | `status_bar.dart:152-217` | — |
| 2 | "+N task" chip expands on click | **缺少 — confirmed** | `status_bar.dart:279-286` | `'+$extraCount more'` is a plain `Text` widget with no `GestureDetector`/`InkWell`/`onTap` wrapping it — spot-checked directly, confirming the agent's finding. It displays the count but cannot be expanded into the task list the spec requires. |
| 3 | Persistent red error summary → jumps to log entry | 符合 | `status_bar.dart:224-230` | `hasUnreadLog` badge. |
| 4 | Log drawer (draggable height, zero when collapsed, filter/copy/save) | ~~符合~~ → **符合** (fix/fetch-gone-marking-and-log-levels) | `log_drawer.dart`, `data/models/operation_record.dart` | **This row verified the controls existed, not that the filter partitioned anything.** Three defects, all reported by a user reading a real log: (a) `_filteredRecords`' warning predicate (`failed && !cancelled && !timedOut`) was a strict **subset** of its error predicate (`cancelled \|\| timedOut \|\| exitCode != 0`), so selecting *error* also showed every warning — LOGRULES' three levels were not three sets; (b) a cancelled row had no textual level at all, only a red icon, so a `for-each-ref` that `Session::refreshHistory()` had SIGTERM'd (exit **143**) read as a failure; (c) `\x1f` field separators inside `--format=%(refname)…` are invisible in a `SelectableText` and vanish entirely when copied, so a pasted command looks corrupt. Level classification is now one function (`OperationRecord.level`, checking `cancelled` **before** `exitCode` — a terminated child carries both), the row renders `levelLabel`, and `escapeControlChars()` is applied to both the row and the export. **Cancelled is warning, not error**, deliberately: a read superseded by a newer one is not a fault, and LOGRULES' own error example is a genuinely rejected `git push`. The noise's *source* — refresh cancelling refresh — ~~is untouched and tracked as #103/#104~~ **is fixed** (fix/refresh-coalescing-and-app-log-events): `Session::refreshHistory()` now folds into `RefreshCoalescer` instead of cancelling, so no `cancelled` record is produced at all in routine operation. `HistoryRefreshApiTest.ABurstOfRefreshesTerminatesNoGitProcess` reproduced the symptom deterministically first — 7 records at `exitCode: 143`. |
| 5 | Error DIALOG window (Esc closes, next-action button, duplicate→counter) | **缺少 — confirmed** | `workspace_screen.dart:297-316` | Errors surface as an inline, persistent `GbmWarningBanner` (`if (session.lastError case final error? when error.codeName != 'Conflict')`), not a modal dialog window. This does satisfy the spec's *intent* ("no auto-dismissing toast — must stay until the user has seen it") but not the *mechanism* — there is no dialog with a "what failed / why / raw git output (collapsed, monospace)" 3-section layout, no primary-button-as-next-action, and no repeated-error counter (searched for and found no such field). Classification **(i)** — the underlying `GitError` model already carries the needed fields (per `git_error.dart`); this is a missing dialog widget, not a missing data path. |

**Additional finding — LOGRULES 記什麼, second half:** the row asks for
「每一次實際執行的 git 指令原文、工作目錄、結束代碼、耗時；**以及應用層事件
（開啟 repo、切分支、prune 掉哪些 ref）**」, and only the first half existed —
`OperationRecord` is git-invocation-shaped and has no way to say "the user
opened this repository". Page 10's own mockup draws one of the missing kind as
a warning row: 「origin/graph-lanes 已不存在於遠端，標記為 gone（尚未 prune）」.
**Fixed** (fix/refresh-coalescing-and-app-log-events): `GbmLogEntry` is now the
sealed supertype of `OperationRecord` and a new `AppLogEntry`, and all four
named events are emitted (`AppLogEvents`). **The gap was never a capi gap** —
`src/core/base/Logging.{h,cpp}` has sinks and no storage at all, so the whole
log lives in `RepoSessionState.operationLog` and the fix is Dart-only; issue
#105's "需要 capi 改動" premise is corrected there. Note `LOGRULES` 保留 caps
the *log*, not each kind separately, so app events and git records share the
same 500 slots.

**Additional finding — LOGRULES retention number (260820 修訂):** originally logged as a mismatch — spec said "記憶體中保留最近 2,000 筆" while the code capped `operationLog` at 500. **P16's REVISIONS reverses the direction**: the default is now 500 with Preferences able to raise it to 2,000 ("預設 500，Preferences 可調到 2,000"), which is what Tier 0h already built (the cap reads `AppPreferences.logMemoryLimit`). **符合** — no longer a gap; the spec moved to the code, not the other way round.

---

## Page 11 — Preferences (6 tabs + 9 items)

All 6 PREFNAV tabs (General / Repository sources / Git / Appearance /
Shortcuts / Advanced) render and are correctly scoped as app-level
config, separate from per-repo Repository Settings. **The
`manageBaseFoldersDialog` question is resolved**: it is a deliberate,
documented compact secondary view (path-only, no depth/scan-dir columns)
reachable independently, not a duplicate of the Preferences tab — no
same-surface duplication bug here (unlike the Log drawer/Operation Log
dialog pair in F-B).

| # | Item | Verdict | Evidence | Reason |
|---|---|---|---|---|
| 1 | Preferences tabs | 符合 | `preferences_dialog.dart:20-27,86-92` | — |
| 2 | Base folders list: path + depth + count + **offline marker** | **缺少** | `preferences_dialog.dart:564-572`, `manage_base_folders_dialog.dart:68-75` | Path/depth/count all present; the `BaseFolderRecord` model has no `isOnline`/offline field at all, so an unmounted-disk row cannot be distinguished from a healthy one. Classification **(i)** if the scan already detects the failure — needs confirming against `discovery_repository.dart`, but the UI-side field is clearly absent. |
| 3 | Add folder… (native picker) | 符合 (documented exception) | `preferences_dialog.dart:378-452` | Uses a text field, not a native OS picker — already recorded in CLAUDE.md as a platform limitation, not a new finding. |
| 4 | Auto-scan toggle + **per-folder depth** | **缺少** | `preferences_dialog.dart:472-494`, `discovery_repository.dart:129` | ~~Toggle exists;~~ The toggle was stored, drawn and read by nothing (#102); **removed by user ruling 「移除開關」** (feature/auto-fetch-implementation, 2026-10-24) — scans run on Rescan now and when a folder is added. Depth is hardcoded to 3 at folder-add time with no UI to edit it per-folder afterward, though the spec explicitly calls out independent per-folder depth as the reason two different folder types need different values. |
| 5 | Scan result summary: repo count + folders + **last scan time + duration** + **skipped-folder report** | **缺少** | `preferences_dialog.dart:455-463` | Repo count and enabled-folder count show; last-scan-time, duration, and "folders skipped due to depth cap" are all absent from the summary, even though the underlying `BaseFolderRecord` has `lastScanStarted`/`lastScanFinished` fields to source them from. |
| 6 | Remember manually-opened locations (default ON) | ~~符合~~ → **偏離（使用者裁定）** | `repo_session_repository.dart` `_recents.recordOpen` | ~~—~~ The switch was stored, drawn and read by nothing (#102): every opened repository is recorded regardless. **Removed by user ruling 「移除開關」** (2026-10-24); recording stays unconditional. |
| 7 | Manual-open history: **individual entry removal** | **缺少** | `preferences_dialog.dart:497-528` | Only a "Clear list" (clear-all) button exists; `recents_repository.dart:88-94` already has a per-entry `remove(workDir)` method with no UI call site. |
| 8 | Global gitignore: toggle/path/editor + **imported-value source label** | **缺少** | `preferences_dialog.dart:603-622`, `app_preferences_repository.dart:29-30` | **Toggle, path field and source label removed by user ruling 「移除開關」** (2026-10-24): nothing wrote `core.excludesFile` (#102). ~~Toggle, path field, and editor all present;~~ the model has no field to track and label *where* an existing value came from when imported from the user's own `.gitconfig`, so the spec's "must not silently overwrite, must label the source" requirement isn't representable yet. |
| 9 | Auto-fetch: per-repo scope, timer resets on switch, **可選同時 prune** | ~~符合~~ → **部分偏離（使用者裁定）＋ 一個更早就寫錯的判定** (fix/branch-prune-and-gone-marking) | `preferences_dialog.dart` `_GeneralSection`, `app_preferences_repository.dart`, #102 | **兩件事，這一列原本都沒說。** (a) 「可選同時 prune」的開關**已移除**，使用者裁定。同一輪讓成功的 fetch 自動清掉「遠端已刪且沒有任何本機分支認領」的 remote-tracking ref，而那個行為沒有任何開關文案描述得了：關掉不會停止它，打開則承諾了裁定刻意不做的完整 `--prune`。它出貨時是存得下、畫得出、**沒有任何程式讀**（#102 的三個 `autoFetch*` 孤兒之一），所以開關講的和 app 做的不是同一件事。依 `AppPreferences` 自己的規則移除——「a preference that silently does nothing is worse than one that is not offered」，計量網路暫停早就是這樣處理的。手動退路仍在（`Remote → Prune remote branches`）。(b) **這一列的 符合 從頭就只驗到設定，沒驗到行為**：`autoFetchEnabled` 與 `autoFetchMinutes` 同樣沒有任何讀取端，沒有任何計時器會因為它們而發出 fetch，所以「per-repo scope, timer resets on switch」這句話目前沒有實作可對照。與 P02 item 2 同一種形狀——cell 名的是能力，證據卻是一個存在的欄位。剩下這兩個孤兒留在 #102。 |

**3/9 符合, 5 real gaps 加 1 個部分偏離。**（原記為 4/9；第 9 列的 符合 已如上更正。）

---

## Page 12 — Compare (4 CHANGEVIEWS + 5 COMPARES rows)

| Item | Verdict | Evidence | Reason |
|---|---|---|---|
| CHANGEVIEWS 1: Commit | 符合 | `history_page.dart:13-52` | — |
| CHANGEVIEWS 2: Stash — inline expand on click | **缺少** | `sidebar_panel.dart:896-960` | Stash rows are not expandable in place; right-click "View diff" opens a dialog instead of the spec's inline-expand-then-click-file flow. |
| CHANGEVIEWS 3: Working copy | 符合 | `working_copy_view.dart` | — |
| CHANGEVIEWS 4: Between two refs — read-only 3-part view | ~~符合~~ → ~~**部分** (2026-11-22)~~ → 符合 (2026-11-22, R-B S3a-0) | ~~`compare_page.dart:209-403`~~ `compare_page.dart:581-600` (`_panes`), `widgets/compare_commits_pane.dart` | ~~ref pickers / file list / diff pane, all present.~~ **Wrong when written**: the spec's three parts are 「commits、files、diff」, and there is no commits pane — `CompareResult.commits` is parsed and has no reader under `lib/` ([CULT-orphan-wiring]). The panes are also fixed `SizedBox(width: 260)`, not P12's `.split-v`. ~~Fixed by R-B S3a-0 per `docs/claude-design-demo/compare-page-p12-spec.html`.~~ Fixed by R-B S3a-0 per `docs/claude-design-demo/compare-page-p12-spec.html`: commits (`L..R` oids, meta from the shared `commitMetaCache`) \| files \| diff, two draggable `GbmSplitPane`s (236 / 210, min 140); ~~ref ↔ ref diff title bar says 唯讀.~~ the diff title bar says 唯讀 on both branches, and History's does too (fix/read-failure-states-s3, user ruling 「實際上是唯讀，就加上」, History 和 Compare 全加). |
| COMPARES 1: Branch ↔ Branch (multi-select → right-click → Compare) | ~~**缺少**~~ → **符合** (Tier 3 / #55); entry point only — the `out` cell's 「commits 分兩欄（只在左 / 只在右）」 is overruled by user ruling 2026-11-22 「應該是比分支沒有的commit。不會包含我這邊多出來的commit」: one pane listing `L..R` (`compare-page-p12-spec.html` §3) | `sidebar_panel.dart` `_multiBranchMenuItems()` → `sidebar/widgets/multi_branch_menu_items.dart`; second entry point `GbmActionId.repositoryCompare` | **This row was partly out of date when written**: the *second* entry point for a branch↔branch compare — `Repository → Compare…`, `Ctrl/Cmd+Shift+C` — already existed and worked. Only spec's literal reading (「同時選兩個分支 → 右鍵 Compare」) was missing, and it needed sidebar branch multi-select, not History's. **Fixed** on the user's explicit "照字面做" ruling: `branchSelectionProvider` gives the branch tree the same `ListSelection` model History uses, and `MULTIBRANCHMENU` gained a `Compare` item that opens a tab with **both** sides filled. It is disabled with a stated reason for any count other than two, since a comparison has exactly two ends. |
| COMPARES 2: Branch ↔ Tag | 符合 | `sidebar_panel.dart:201-207` | `_compareTag()`. |
| COMPARES 3: Commit ↔ Commit (Ctrl/Cmd-click multi-select, merge-base + 2-dot/3-dot toggle) | ~~**缺少 (entry point)**~~ → **符合** (Tier 2+3 / #54 + #55) | `commit_graph_view.dart` (MULTIKEYS gestures) → `commit_menu_items.dart`'s `Compare with…`; engine unchanged in `compare_page.dart:262-321` | The engine half was already right, as this row said. The entry point now exists: Ctrl/Cmd-click two commit rows, right-click either one, `Compare with…`. **left = the older side, right = the newer**, taken from the snapshot's own order rather than click order — the same direction convention `_compareStash()` set by always putting the stash on the right. A single selection still opens the tab with only `left` filled and leaves the right to `CompareRefPicker`, so the one-commit and two-commit cases share one item rather than two. |
| COMPARES 4: Stash ↔ any ref, stash forced to the right side | 符合 | `sidebar_panel.dart:175-181`, `compare_page.dart:31-61` | `_compareStash()` places stash OID correctly. |
| COMPARES 5: any ref ↔ Working copy, checkout-to-overwrite is the only writable path | 符合 | `compare_page.dart:143-175,342-349,536-600` | Confirmed as the sole writable comparison, with a confirmation dialog before `restorePaths()`. |

~~**Now 8/9 符合** (CHANGEVIEWS 2's inline stash expand is the one gap left).~~ ~~**Now 7/9 符合** (2026-11-22): CHANGEVIEWS 4 was re-graded 部分, see its row.~~ **Now 8/9 符合** (2026-11-22, R-B S3a-0): CHANGEVIEWS 4 is 符合 again; CHANGEVIEWS 2's inline stash expand is the one gap left.
The prediction below held exactly: multi-select plus 05-E's `Compare with…`
closed COMPARES 1 and COMPARES 3 together, in one branch. The one thing it
got wrong is *which* multi-select COMPARES 1 needed — the branch tree's, not
History's — which is why Tier 3 had to build both. Original text: **6/9
符合, 3 gaps that are all the SAME underlying cause**: History has no
multi-select mechanism, so every Compare flow that depends on selecting
two commits (branch↔branch via commits, commit↔commit) has a working
back-end but no front-door. This corroborates 05-E's finding that
"Compare with…" is missing from the commit context menu — fixing
multi-select + wiring 05-E's `Compare with…` item likely closes both
COMPARES 1 and COMPARES 3's entry-point gaps at once.

---

## Page 19 — 管理面板樣版 (6 樣板規則 × 12 panels, + `PANELSPEC` 12×4)

**This section did not exist until feat/p19-panel-template-conformance**, and
its absence is the finding. Tier 6c ported all twelve management dialogs to
`/panel/:tabId` tabs and audited `PANELSPEC` — the page's *table*. P19's six
樣板規則 are prose **outside** that table, so nothing ever read them against
the code. That is [SPEC-audit-unit-is-not-the-page] one level up from
[SPEC-cell-names-capability]: there the cell's evidence was the wrong thing;
here there was no cell.

The page names `manage-worktrees` as the 樣版實例 and says the other eleven
「只換欄位不換造型」, so a rule broken in the shared shell is broken twelve
times.

### A. The six 樣板規則

| # | Rule (spec's wording) | 稽核當下 | 本輪之後 | Evidence (as audited) |
|---|---|---|---|---|
| 1 | 各自記憶捲動位置與 splitter；`Ctrl/Cmd+W` 關閉 | **缺少** (i) | **符合** — `Ctrl/Cmd+W` (8dde9b1), per-tab `PageStorageKey` (2cd4d14), splitter ids from one `panelStorageId()` (7301ece). 「各自」 ruled **per-tab**, but keyed on tab *identity* not tab id ([FLU-storage-id-not-tab-id]) | `panel_page.dart` has no `Ctrl/Cmd+W` at all, while `compare_page.dart:202-208` does. Panels are GoRouter children, so a tab switch remounts them and scroll position and selection are both lost. `storageId` is per *kind* (`'panel.blame'`), so two Blame tabs share one splitter position — 「各自」 may mean per-tab. |
| 2 | 工具列固定四段…**破壞性動作不放工具列** | **缺少** (i) | **符合** — all 12 on `PanelToolbarSpec`; 5 danger buttons moved to the detail action row, 3 `Abort`/`Reset` ratified as non-破壞性 (§B) | **8 of 12 panels put a `GbmButtonKind.danger` button in the toolbar**, one each: `stashes:117 Drop`, `remotes:124 Remove`, `submodules:136 Deinit`, `lfs:97 Untrack`, `worktrees:111 Remove`, `interactive_rebase:125 Abort`, `bisect:99 Reset`, `patches:300 Abort`. The four segments themselves are not modelled anywhere — `GbmPanelTabShell` takes a flat `List<Widget> toolbar`. |
| 2 | 右端固定是 filter | **缺少** (i) | **符合 (10/12)** — 2 deliberately disabled with a tooltip: `blame` (the list is file content) and `interactive-rebase` (rule 3's writable list — a filtered order is not the real order) | **0 of 12.** `grep -ril filter lib/features/panels/*.dart` returns nothing. |
| 3 | 左清單…欄寬可拖曳、下限 **220px** | **缺少** (i) | **符合** — c410924, with 63a8748 clamping values already stored below the new floor ([FLU-splitpane-stored-extent-ignores-min]) | `GbmLayout.splitterPanelList` is `minExtent: 180` (`tokens.dart:644`). |
| 3 | 行高…此處 **36px**（因為兩行式） | **缺少** (i) | **符合** — 1761c7f; bisect converted to `PanelListRow` and made selectable (ce8e52f) | `PanelListRow` is `rowHeightComfortable + space3` = 34 + 12 = **46**. Also, 3 of 12 panels do not use `PanelListRow` at all (`bisect`, `blame`, `interactive_rebase`); bisect's rows are a bare `Padding`+`Row` and are **not selectable**. |
| 3 | interactive-rebase 與 bisect 是唯二左清單可寫入的 | 符合 (rebase) / **缺少** (bisect) | 符合 (rebase, now with a real drop test) / bisect ruled **toolbar-marked**, list records only | `interactive_rebase_panel.dart:173` uses `ReorderableListView.builder`. bisect's list accepts no marking; whether the rule requires it is a reading question, not a clear gap. |
| 4 | 右明細一律是 **78px 標籤 + 值** 的定義列表 | **缺少** (i) | **符合** — fa7cd40 | `PanelDetailField` stacks the label *above* the value in a `Column`; there is no 78px label column. |
| 4 | 值可選取複製 | 符合 | 符合（未動） | `PanelDetailField` uses `SelectableText`, deliberately. |
| 4 | 動作列在明細底部，danger 靠右 | **缺少** (i) | **符合** — b27c1ef, slot on the shell so the 5 diff-shaped details get it too | No such slot exists. `worktrees_panel.dart:241-247` puts its Lock button *among the fields*. Note 5 of 12 panels do not use `PanelDetailColumn` at all (`stashes`, `patches`, `lfs`, `file_history`, `line_history`) — their detail is diff-shaped — so the slot cannot live on `PanelDetailColumn`. |
| 5 | 例外狀態用面板內 banner，不用 dialog、不用 toast | **缺少** (i) | **已符合，現在被釘住** — 076c926 added the slot; 898c909 pins it (source sweep + 3 behavioural) | `GbmPanelTabShell` has no banner slot. (`GbmWarningBanner` already exists in `lib/widgets/gbm_banner.dart` and is used elsewhere.) |
| 6 | 狀態列一律寫實際數量與耗時 | **缺少** (i) | **符合** — 076c926 + `panelStatusLine()` (292d481). 耗時 only where something is measured per row | `GbmPanelTabShell` has no status bar. |

Every gap is classification **(i)** — the backing data exists in every case
but one (worktrees' 待提交數, which is (ii) and is the round's C++ work).

**The 稽核當下 column is kept rather than overwritten**, because in this
section the *finding* is the point: nine of eleven rows read 缺少 across all
twelve panels at once, and that is the evidence for
[SPEC-audit-unit-is-not-the-page] — not a status line to be tidied away once
it is fixed. What the round changed is the 本輪之後 column.

Two rows do not read a plain 符合, and both are ratified readings rather than
residual gaps:

- **filter, 10/12.** `blame` and `interactive-rebase` render the field
  disabled with a tooltip rather than hiding it —
  「隱藏會讓人以為功能不存在」 ([FLU-menu-enabled-is-visual-only]), and
  `onChanged: null` is set alongside the grey so it is not merely visual. An
  earlier draft also listed `bisect` and `line-history`; both were removed
  after the source disagreed — `LineHistoryChunk` carries oid, author and
  subject, so it is a named set and its filter is live.
- **bisect's writable list.** Rule 3 names interactive-rebase and bisect as
  the only two writable left lists. Whether 「標記 good/bad」 means the *list*
  accepts marking, or the toolbar marks and the list records, is a reading
  question the page does not settle. Ruled: toolbar marks. The two
  uncontroversial gaps behind that reading were fixed anyway — bisect's rows
  are `PanelListRow`s now, and they are selectable.

### B. `PANELSPEC` — the spec's own internal contradiction, resolved in place

`PANELSPEC`'s manage-worktrees 工具列 cell reads `Add、Prune、Open、Remove`.
Rule 2, on the same page, reads 「破壞性動作不放工具列，只在明細區或右鍵」.
**P19's own mockup draws `Remove worktree…` in the detail action row**, not
the toolbar.

**Resolution: rule 2 and the mockup win; `Remove` moves to the detail action
row.** Two of the three sources agree, and the disagreeing one is the weaker
kind of evidence: a four-word cell is a shorthand list of the panel's
*actions*, whereas rule 2 is an explicit statement about *placement*. This
is #76's 「取較具體的那條」 precedent, recorded here rather than settled in a
code comment ([SPEC-correct-the-issue-in-place]).

Read the same way, `PANELSPEC`'s other toolbar cells are action lists too, so
each panel's destructive action moves to its detail action row without the
cell counting as 缺少.

**Placement was only half of it, and this section originally said nothing
about the other half** (added in the round's second pass): `Remove
worktree…` sat in the detail action row with the right style *and dispatched
`removeWorktree()` straight off the press* — no confirmation of any kind for
an action that removes a working directory from disk, despite the ellipsis
and P17/P18's shared shell requiring a `danger` primary that restates the
object. Now a real dialog ([UX-ellipsis-promises-a-dialog],
[record](../records/2026-10-04-remove-locked-worktree-has-no-force.md)). `Lock` was the mirror case — it took a
`reason` no caller ever passed — and is now `Lock…` with one.

**Two toolbar entries are deliberately *not* treated as 破壞性**:
`interactive-rebase`'s `Abort` and `bisect`'s `Reset`. Both restore a prior
state rather than destroying work, and both are their panel's only escape
hatch — moving them behind a list selection would hide the exit.
`patches`' `Abort` (`:300`, beside `Skip` at `:296`) is the same shape: it
aborts an in-progress import, not a patch. `stashes`' `Pop` likewise stays,
on the boundary this round draws: 破壞性 means **destroys work the user
cannot get back** — `Pop` moves the stash into the work tree and is
recoverable via the reflog, `Drop` is not.

### C. Detail fields still absent after this round

Carried on **#76**, unchanged except where noted: remotes 最後 fetch,
submodules 預期 commit, LFS 大小, bisect 剩餘步數 + 自訂測試指令,
file-history 欄位選擇器. **worktrees 待提交數 is closed by this round**;
建立於 (a mockup field, not a `PANELSPEC` one) is closed for linked
worktrees only — see the round's ledger for the four cases git cannot
answer.

---

## Cross-cutting synthesis

Counting every row across all 12 pages plus the shortcuts/dialogs audits:
roughly **78 items checked**, **~53 符合** (including 2 corrected after
spot-check disproved an agent's initial claim, and 05-G's gap shrinking
from "5 items missing" to "1 item missing" after a full read replaced the
grep-derived first pass), **~19 real gaps** (mostly classification (i) —
capi/service already exists, only the Flutter-side wiring is missing, and
several of those "(i)" gaps turned out to need a small prerequisite —
name resolution, a not-yet-built per-branch UI — rather than being pure
copy-paste wiring), **2 (ii)** (need new capi: `Open file at this
revision`, `Save this revision as…`), and a handful of spec-internal
inconsistencies (two shortcut-key collisions, one MENUS-table omission)
that are not code defects. **Three** rows were materially wrong in this
report's first draft and were corrected in place once their real source was
read instead of grepped or eyeballed. 05-F and 05-G are described in the
Page 05 correction note. The third — page 01's title bar — is the worst of
the three and a different failure mode from the other two: those two
undercounted a real gap, whereas page 01 invented one that does not exist,
by reading a mockup's *illustration of native OS decoration* as a
requirement to draw custom chrome. It would have cost a third-party window
package, Windows and Linux platform-project changes, and a new widget, all
to move the app **away** from what the spec asks for. The lesson generalises
past this report: a mockup shows what the user sees, not who draws it, so a
verdict must rest on the spec's prose — and page 01's prose was explicit.

The gaps cluster into a small number of root causes rather than being 24
independent problems:
1. **F1**: the context-menu catalog file is dead code — 7 of 11 groups
   drifted from spec because nothing enforces they match it. *(Closed after
   Tier 3: every group is now parity-asserted with no `skip`. The catalog is
   still imported only by `test/`, which is the point — it is the acceptance
   baseline, and eight render sites are now pure functions checked against
   it for exact label equality.)*
2. **History has no multi-select** — this alone explains 05-E's missing
   `Compare with…`/`Merge into current`, and both Compare-page entry-point
   gaps (COMPARES 1 and 3). *(Closed in Tier 2+3. One correction to the
   diagnosis: COMPARES 1 needed the **sidebar branch tree's** multi-select,
   not History's, so the root cause was one mechanism short of what this
   line claims — both were built.)*
3. ~~**F-A**: `tab_row.dart`'s 18-item overflow menu is a spec-unsanctioned
   third entry surface for otherwise-legitimate features.~~ **Largely fixed
   (Tier 6b / #62)** — down to 2 items plus 1 button, all three of which are
   things spec has not assigned a home to (#84/#85/#86). See F-A above.
4. **F-B**: the Log drawer and Operation Log dialog are two competing
   implementations of the same spec concept — and as of 260820 this is no
   longer a judgement call: P16's REVISIONS deletes the dialog from the
   spec by name and keeps the drawer (see F-B above, and #61).
5. Preferences (page 11) has 5 gaps that are all "field exists in the
   data model / backing repository, but no UI surfaces it yet" — the
   cheapest category to close.

See `docs/reports/code-review-2026-08.md` for the architectural review
that follows from these patterns (Phase 2).
