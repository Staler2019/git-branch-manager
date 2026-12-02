import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/models/git_error.dart';
import '../../data/models/parsed_diff.dart';
import '../../data/models/ref_snapshot.dart';
import '../../data/models/stash_entry.dart';
import '../../data/repositories/app_preferences_repository.dart';
import '../../data/repositories/compare_tabs_repository.dart';
import '../../data/repositories/diff_view_mode_repository.dart';
import '../../data/repositories/file_list_view_mode_repository.dart';
import '../../data/repositories/repo_identity.dart';
import '../../data/repositories/repo_session_repository.dart';
import '../../routing/route_paths.dart';
import '../../theme/gbm_theme.dart';
import '../../theme/tokens.dart';
import '../../widgets/file_change_glyph.dart';
import '../../widgets/file_list_mode_switcher.dart';
import '../../widgets/file_list_mode_toggle_button.dart';
import '../../widgets/gbm_badge.dart';
import '../../widgets/gbm_read_failure_banner.dart';
import '../../widgets/gbm_button.dart';
import '../../widgets/gbm_row.dart';
import '../../widgets/lucide_icon.dart';
import '../../widgets/split_pane.dart';
import '../diff/diff_page.dart';
import '../diff/widgets/readonly_file_diff_pane.dart';
import '../panels/panel_widgets.dart';
import '../panels/refresh_sweep_listener.dart';
import 'widgets/compare_commits_pane.dart';
import 'widgets/compare_ref_picker.dart';

/// Builds the full mixed branch/tag/stash/working-copy option list a
/// [CompareRefPicker] shows -- shared by both sides (spec page 12: "混一份
/// ref picker"), except the left side excludes Working Copy: gbm_capi only
/// supports a ref as the "before" side of a working-tree diff
/// (DiffService::commitVsWorkingTree takes one commit, always compared
/// against the live tree as "after" -- there is no reverse direction), so
/// offering Working Copy on the left would silently have nowhere to go.
/// What the Swap button says while it is disabled, and the single source for
/// the reason Working Copy is missing from the left picker's options -- the
/// two are one fact, not two ([CULT-single-source-of-truth]).
///
/// [FLU-menu-enabled-is-visual-only]'s 「disabled-with-a-tooltip beats
/// hidden」: greying the button out and removing the option said only that
/// the app would not do it, never that git's own model cannot, which from
/// the outside reads as 「有一邊是 working copy 時無法進行比較」.
///
/// The left picker keeps *dropping* Working Copy rather than drawing it
/// disabled, and that is deliberate: this is not a function that exists and
/// is unavailable, it is one git cannot express, which is the exception
/// `docs/records/2026-10-04-worktrees-tab-pinned.md` records for the Worktrees tab's ⨯ -- a
/// dead row invites the click it will not honour. The Swap button is where
/// the reason is reachable, because Swap is the action a user reaches for
/// when they want that direction.
const String kSwapBlockedTooltip =
    'Working Copy is always the right side: git compares a commit against '
    'the live work tree, so there is no reverse direction to swap into.';

List<CompareRefOption> compareRefOptions(
  RefSnapshot refs,
  List<StashEntry> stashes, {
  required bool includeWorkingCopy,
}) {
  return <CompareRefOption>[
    if (includeWorkingCopy)
      const CompareRefOption(
        kind: CompareRefOptionKind.workingCopy,
        label: 'Working Copy',
      ),
    for (final RefInfo ref in refs.localBranches)
      CompareRefOption(
        kind: CompareRefOptionKind.branch,
        label: ref.shortName,
        value: ref.shortName,
      ),
    for (final RefInfo ref in refs.remoteBranches)
      CompareRefOption(
        kind: CompareRefOptionKind.branch,
        label: ref.shortName,
        value: ref.shortName,
      ),
    for (final RefInfo ref in refs.tags)
      CompareRefOption(
        kind: CompareRefOptionKind.tag,
        label: ref.shortName,
        value: ref.shortName,
      ),
    for (final StashEntry stash in stashes)
      CompareRefOption(
        kind: CompareRefOptionKind.stash,
        label: 'stash@{${stash.index}}: ${stash.message}',
        value: 'stash@{${stash.index}}',
      ),
  ];
}

/// The Compare tab (spec page 12): two-ref or ref-vs-working-copy diff,
/// routed as `/repo/:repoId/compare/:tabId` -- a ShellRoute child like
/// History/Working Copy (not a standalone window, unlike the conflict
/// resolution route), since it's one of several tabs in the normal
/// workspace tab strip. `tabId` selects which open [CompareTabSpec]
/// (compare_tabs_repository.dart) to render.
class ComparePage extends ConsumerStatefulWidget {
  const ComparePage({super.key, required this.identity, required this.tabId});

  final RepoIdentity identity;
  final String tabId;

  @override
  ConsumerState<ComparePage> createState() => _ComparePageState();
}

class _ComparePageState extends ConsumerState<ComparePage> {
  String? _selectedPath;
  late final ScrollController _fileListController;
  (String, String?, bool)? _lastRequested;

  /// A focus/F5 sweep re-read this tab and its reply has not landed yet; the
  /// reply re-reads the selected file's diff (see [_onSweptReply]).
  bool _sweepPending = false;

  @override
  void initState() {
    super.initState();
    final List<CompareTabSpec> tabs = ref.read(
      compareTabsProvider(widget.identity),
    );
    final CompareTabSpec? spec = _findSpec(tabs);
    _fileListController = ScrollController(
      initialScrollOffset: spec?.scrollOffset ?? 0,
    );
    if (spec != null) {
      Future.microtask(() => _request(spec));
    }
  }

  @override
  void dispose() {
    _fileListController.dispose();
    super.dispose();
  }

  CompareTabSpec? _findSpec(List<CompareTabSpec> tabs) {
    for (final CompareTabSpec tab in tabs) {
      if (tab.id == widget.tabId) return tab;
    }
    return null;
  }

  /// [force] is the sweep's re-read of a key already asked for; every other
  /// caller is deduped, since a tab rebuilds far more often than it changes.
  void _request(CompareTabSpec spec, {bool force = false}) {
    final (String, String?, bool) key = (spec.left, spec.right, spec.threeDot);
    if (!force && _lastRequested == key) return;
    _lastRequested = key;
    final RepoSessionController controller = ref.read(
      repoSessionProvider(widget.identity).notifier,
    );
    if (spec.rightIsWorkingCopy) {
      controller.requestCompareWithWorkingCopy(spec.left);
    } else {
      controller.requestCompareRefs(
        spec.left,
        spec.right!,
        threeDot: spec.threeDot,
      );
    }
  }

  /// The selected file's diff, read against [files] so a rename carries its
  /// old path too ([GIT-rename-pathspec-needs-both-paths]).
  void _requestFileDiff(
    CompareTabSpec spec,
    List<DiffFile> files,
    String path,
  ) {
    ref
        .read(repoSessionProvider(widget.identity).notifier)
        .requestCompareFileDiff(
          spec.left,
          spec.right!,
          path,
          oldPath:
              files
                  .where((DiffFile f) => f.displayPath == path)
                  .firstOrNull
                  ?.renamedFrom ??
              '',
          threeDot: spec.threeDot,
        );
  }

  /// The selected file's full-context diff, for the pane's Full file view:
  /// ref ↔ ref and Working Copy each have their own read, both with the old
  /// path of a rename.
  void _requestFullFileDiff(
    CompareTabSpec spec,
    List<DiffFile> files,
    String path,
  ) {
    final String oldPath =
        files
            .where((DiffFile f) => f.displayPath == path)
            .firstOrNull
            ?.renamedFrom ??
        '';
    final RepoSessionController controller = ref.read(
      repoSessionProvider(widget.identity).notifier,
    );
    if (spec.rightIsWorkingCopy) {
      controller.requestCompareWithWorkingCopyFileFullDiff(
        spec.left,
        path,
        oldPath: oldPath,
      );
    } else {
      controller.requestCompareFileFullDiff(
        spec.left,
        spec.right!,
        path,
        oldPath: oldPath,
        threeDot: spec.threeDot,
      );
    }
  }

  bool get _fullFileOn => ref.read(appPreferencesProvider).fullFileViewEnabled;

  /// A file picked in either list: its -U3 diff (ref ↔ ref only -- against
  /// Working Copy it is in the reply), and its full diff when Full file is on.
  void _select(CompareTabSpec spec, List<DiffFile> files, String path) {
    setState(() => _selectedPath = path);
    if (!spec.rightIsWorkingCopy) _requestFileDiff(spec, files, path);
    if (_fullFileOn) _requestFullFileDiff(spec, files, path);
  }

  /// The current result's files, for a re-read outside a reply.
  List<DiffFile>? _filesOf(CompareTabSpec spec) {
    final RepoSessionState s = ref.read(repoSessionProvider(widget.identity));
    if (spec.rightIsWorkingCopy) {
      return s
          .compareWithWorkingCopyResults[CompareWithWorkingCopyResult.key(
            spec.left,
          )]
          ?.diff
          .files;
    }
    return s
        .compareResults[CompareResult.key(
          spec.left,
          spec.right!,
          spec.threeDot,
        )]
        ?.files;
  }

  /// Full file turned on from anywhere -- the pane's button or View → Full
  /// file: the selected file's full diff is read now. Turned on while nothing
  /// is selected, [_select] reads it later.
  void _onFullFileTurnedOn() {
    final String? path = _selectedPath;
    if (path == null) return;
    final CompareTabSpec? spec = _findSpec(
      ref.read(compareTabsProvider(widget.identity)),
    );
    if (spec == null) return;
    final List<DiffFile>? files = _filesOf(spec);
    if (files == null) return;
    _requestFullFileDiff(spec, files, path);
  }

  void _onSweep() {
    final CompareTabSpec? spec = _findSpec(
      ref.read(compareTabsProvider(widget.identity)),
    );
    if (spec == null) return;
    _sweepPending = true;
    _request(spec, force: true);
  }

  /// The sweep's reply: a selected file still in it has its diff re-read
  /// (ref ↔ ref only -- against Working Copy the diff is part of the reply),
  /// and its full diff with Full file on, on **both** branches: the Working
  /// Copy is the side whose content moves, and its full diff is not in the
  /// reply (plan S3-dv r1). One gone from it is deselected.
  void _onSweptReply(CompareTabSpec spec, List<DiffFile> files) {
    _sweepPending = false;
    final String? path = _selectedPath;
    if (path == null) return;
    if (!files.any((DiffFile f) => f.displayPath == path)) {
      setState(() => _selectedPath = null);
      return;
    }
    if (!spec.rightIsWorkingCopy) _requestFileDiff(spec, files, path);
    if (_fullFileOn) _requestFullFileDiff(spec, files, path);
  }

  void _onScrollEnd() {
    ref
        .read(compareTabsProvider(widget.identity).notifier)
        .updateScrollOffset(widget.tabId, _fileListController.offset);
  }

  void _closeThisTab(BuildContext context) {
    final String repoId = Uri.encodeComponent(widget.identity.workDir);
    context.go(RoutePaths.historyFor(repoId));
    ref.read(compareTabsProvider(widget.identity).notifier).close(widget.tabId);
  }

  Future<void> _confirmCheckout(
    BuildContext context, {
    required String path,
    required String source,
  }) async {
    final GbmColors colors = context.gbmColors;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('Overwrite working copy?'),
        content: Text(
          'This replaces the uncommitted contents of "$path" with its '
          'version at "$source". This cannot be undone.',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text('Checkout', style: TextStyle(color: colors.danger)),
          ),
        ],
      ),
    );
    if (confirmed ?? false) {
      ref.read(repoSessionProvider(widget.identity).notifier).restorePaths(
        <String>[path],
        source: source,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final List<CompareTabSpec> tabs = ref.watch(
      compareTabsProvider(widget.identity),
    );
    final CompareTabSpec? spec = _findSpec(tabs);

    ref.listen<List<CompareTabSpec>>(compareTabsProvider(widget.identity), (
      previous,
      next,
    ) {
      final CompareTabSpec? nextSpec = _findSpec(next);
      if (nextSpec != null) _request(nextSpec);
    });

    // Deliberately outside the sweep (the tab is its only reader), so it
    // follows the sweep itself while it is on screen (ruling 「加進 S3a-0」).
    listenToRefreshSweep(ref, widget.identity, _onSweep);
    ref.listen<bool>(
      appPreferencesProvider.select(
        (AppPreferences p) => p.fullFileViewEnabled,
      ),
      (bool? was, bool now) {
        if (was != true && now) _onFullFileTurnedOn();
      },
    );
    if (spec != null) {
      if (spec.rightIsWorkingCopy) {
        ref.listen<CompareWithWorkingCopyResult?>(
          repoSessionProvider(widget.identity).select(
            (RepoSessionState s) =>
                s.compareWithWorkingCopyResults[CompareWithWorkingCopyResult.key(
                  spec.left,
                )],
          ),
          (_, CompareWithWorkingCopyResult? next) {
            if (_sweepPending && next != null) {
              _onSweptReply(spec, next.diff.files);
            }
          },
        );
      } else {
        ref.listen<CompareResult?>(
          repoSessionProvider(widget.identity).select(
            (RepoSessionState s) =>
                s.compareResults[CompareResult.key(
                  spec.left,
                  spec.right!,
                  spec.threeDot,
                )],
          ),
          (_, CompareResult? next) {
            if (_sweepPending && next != null) _onSweptReply(spec, next.files);
          },
        );
      }
    }

    if (spec == null) {
      // Closed mid-navigation (e.g. Ctrl/Cmd+W raced a route change) --
      // nothing to render; the caller is already navigating away.
      return const SizedBox.shrink();
    }

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.keyW, control: true): () =>
            _closeThisTab(context),
        const SingleActivator(LogicalKeyboardKey.keyW, meta: true): () =>
            _closeThisTab(context),
      },
      child: Focus(autofocus: true, child: _buildBody(context, spec)),
    );
  }

  Widget _buildBody(BuildContext context, CompareTabSpec spec) {
    final GbmColors colors = context.gbmColors;
    final RepoSessionState session = ref.watch(
      repoSessionProvider(widget.identity),
    );
    final List<CompareRefOption> leftOptions = compareRefOptions(
      session.refs,
      session.stashes,
      includeWorkingCopy: false,
    );
    final List<CompareRefOption> rightOptions = compareRefOptions(
      session.refs,
      session.stashes,
      includeWorkingCopy: true,
    );

    // Spec page 12's toolbar (`.mkbar`, 34px, gap 7): git-compare icon,
    // `Compare`, the two refs with a one-way `→` (the commit list is
    // `left..right`, so the direction is real), a text Swap, then the range
    // toggle.
    const Widget gap = SizedBox(width: 7);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Container(
          constraints: const BoxConstraints(minHeight: 34),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: colors.surfacePanelRaised,
            border: Border(bottom: BorderSide(color: colors.borderSubtle)),
          ),
          // The left group sits in an Expanded row of its own: two loose
          // Flexible chips beside a Spacer would leave the Spacer a third of
          // the free space, and the toggle short of the far end.
          child: Row(
            children: <Widget>[
              Expanded(
                child: Row(
                  children: <Widget>[
                    LucideIcon(
                      'git-compare',
                      size: 12,
                      color: colors.textTertiary,
                    ),
                    gap,
                    Text(
                      'Compare',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: GbmTypography.weightSemibold,
                        color: colors.textSecondary,
                      ),
                    ),
                    gap,
                    // Flexible, not Expanded: a chip hugs its name and only gives
                    // way when the window is too narrow for both.
                    Flexible(
                      child: CompareRefPicker(
                        options: leftOptions,
                        value: spec.left,
                        onChanged: (String? left) => _updateRefs(
                          spec,
                          left: left ?? spec.left,
                          right: spec.right,
                        ),
                      ),
                    ),
                    gap,
                    Text(
                      '→',
                      style: TextStyle(
                        fontSize: 10.5,
                        color: colors.textTertiary,
                      ),
                    ),
                    gap,
                    Flexible(
                      child: CompareRefPicker(
                        options: rightOptions,
                        value: spec.right,
                        onChanged: (String? right) =>
                            _updateRefs(spec, left: spec.left, right: right),
                      ),
                    ),
                    gap,
                    _swapButton(spec),
                  ],
                ),
              ),
              if (!spec.rightIsWorkingCopy) ...<Widget>[
                _ThreeDotToggle(
                  threeDot: spec.threeDot,
                  onChanged: (bool value) => ref
                      .read(compareTabsProvider(widget.identity).notifier)
                      .updateRefs(
                        spec.id,
                        left: spec.left,
                        right: spec.right,
                        threeDot: value,
                      ),
                ),
              ],
            ],
          ),
        ),
        Expanded(child: _buildResult(context, spec, session)),
        PanelStatusBarText(text: _statusText(spec, session)),
      ],
    );
  }

  /// Working Copy is always the right side, so Swap is disabled there and the
  /// tooltip says why ([kSwapBlockedTooltip]).
  Widget _swapButton(CompareTabSpec spec) {
    if (spec.rightIsWorkingCopy) {
      return const Tooltip(
        message: kSwapBlockedTooltip,
        child: GbmButton(
          label: 'Swap',
          kind: GbmButtonKind.ghost,
          size: GbmButtonSize.sm,
          onPressed: null,
        ),
      );
    }
    return GbmButton(
      label: 'Swap',
      kind: GbmButtonKind.ghost,
      size: GbmButtonSize.sm,
      onPressed: () => _updateRefs(spec, left: spec.right!, right: spec.left),
    );
  }

  /// P12 mock: `merge base 7c3d9e2 · 18 commits · 12 files · +420 −86`.
  /// Against Working Copy there is no merge base, so the clause is dropped.
  String _statusText(CompareTabSpec spec, RepoSessionState session) {
    final List<String> commits;
    final List<DiffFile> files;
    String? mergeBaseClause;
    if (spec.rightIsWorkingCopy) {
      final String key = CompareWithWorkingCopyResult.key(spec.left);
      // C1, as for ref ↔ ref below.
      if (session.compareWithWorkingCopyErrors.containsKey(key)) return '';
      final CompareWithWorkingCopyResult? result =
          session.compareWithWorkingCopyResults[key];
      if (result == null) return 'Comparing…';
      commits = result.commits;
      files = result.diff.files;
    } else {
      final String key = CompareResult.key(
        spec.left,
        spec.right!,
        spec.threeDot,
      );
      // C1: no merge base to write, so the bar is left blank.
      if (session.compareErrors.containsKey(key)) return '';
      final CompareResult? result = session.compareResults[key];
      if (result == null) return 'Comparing…';
      commits = result.commits;
      files = result.files;
      mergeBaseClause = result.mergeBase.isEmpty
          ? 'no merge base'
          : 'merge base ${result.mergeBase.length > 7 ? result.mergeBase.substring(0, 7) : result.mergeBase}';
    }
    int added = 0;
    int removed = 0;
    for (final DiffFile f in files) {
      added += f.addedLines;
      removed += f.removedLines;
    }
    return <String>[
      ?mergeBaseClause,
      '${commits.length} ${commits.length == 1 ? 'commit' : 'commits'}',
      '${files.length} ${files.length == 1 ? 'file' : 'files'}',
      '+$added −$removed',
    ].join(' · ');
  }

  void _updateRefs(CompareTabSpec spec, {required String left, String? right}) {
    ref
        .read(compareTabsProvider(widget.identity).notifier)
        .updateRefs(spec.id, left: left, right: right, threeDot: spec.threeDot);
  }

  Widget _buildResult(
    BuildContext context,
    CompareTabSpec spec,
    RepoSessionState session,
  ) {
    // Spec page 03 item 10: same List/Tree preference as Working Copy,
    // History's Changed files, and the Conflict window's file rail.
    final FileListViewMode viewMode = ref.watch(fileListViewModeProvider);

    if (spec.rightIsWorkingCopy) {
      final String key = CompareWithWorkingCopyResult.key(spec.left);
      if (session.compareWithWorkingCopyErrors[key] case final GitError error) {
        return _failedResult(
          '無法比較 ${spec.left} 與 Working Copy。${error.message}',
          error,
        );
      }
      final CompareWithWorkingCopyResult? result =
          session.compareWithWorkingCopyResults[key];
      if (result == null) {
        return const Center(child: CircularProgressIndicator());
      }
      return _panes(
        commits: result.commits,
        files: _WorkingCopyFileList(
          controller: _fileListController,
          onScrollEnd: _onScrollEnd,
          files: result.diff.files,
          selectedPath: _selectedPath,
          viewMode: viewMode,
          onSelect: (String path) => _select(spec, result.diff.files, path),
          onCheckout: (String path) =>
              _confirmCheckout(context, path: path, source: spec.left),
        ),
        diff: _buildDiffView(
          result.diff,
          fullDiff: _selectedPath == null
              ? null
              : session
                    .compareWorkingCopyFileFullDiffs[compareWorkingCopyFileFullDiffKey(
                  spec.left,
                  _selectedPath!,
                )],
          fullDiffError: _selectedPath == null
              ? null
              : session
                    .compareWorkingCopyFileFullDiffErrors[compareWorkingCopyFileFullDiffKey(
                  spec.left,
                  _selectedPath!,
                )],
        ),
      );
    }

    final String key = CompareResult.key(spec.left, spec.right!, spec.threeDot);
    if (session.compareErrors[key] case final GitError error) {
      return _failedResult(
        '無法比較 ${spec.left} 與 ${spec.right}。${error.message}',
        error,
      );
    }
    final CompareResult? result = session.compareResults[key];
    if (result == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return _panes(
      commits: result.commits,
      files: _RefCompareFileList(
        controller: _fileListController,
        onScrollEnd: _onScrollEnd,
        files: result.files,
        selectedPath: _selectedPath,
        viewMode: viewMode,
        onSelect: (String path) => _select(spec, result.files, path),
      ),
      diff: _selectedPath == null
          ? Center(
              child: Text(
                'Select a file to view its diff',
                style: TextStyle(color: context.gbmColors.textTertiary),
              ),
            )
          : _buildSelectedFileDiff(session, spec),
    );
  }

  /// C1 (read-failure-states-spec.html §2b): the three panes all come from
  /// the one compare read, so its failure is one banner under the toolbar,
  /// across the three panes, which stand empty with uncounted headings.
  /// The Files pane is its heading alone: an empty file list would say No
  /// changes, which is not what happened. The diff pane is blank, as with no
  /// file selected but without the hint, since there is nothing to select
  /// (ruling 「留白」).
  Widget _failedResult(String message, GitError error) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        GbmReadFailureBanner(message: message, error: error),
        Expanded(
          child: _panes(
            commits: null,
            files: const Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[_FileListPanelHeader()],
            ),
            diff: const SizedBox.shrink(),
          ),
        ),
      ],
    );
  }

  /// Spec page 12's three panes, commits | files | diff, both dividers
  /// draggable. Two nested extent splitters, because an extent splitter takes
  /// exactly two children. Their storage ids are constants, so every Compare
  /// tab shares one pair of widths.
  Widget _panes({
    required List<String>? commits,
    required Widget files,
    required Widget diff,
  }) {
    return GbmSplitPane(
      axis: Axis.horizontal,
      spec: GbmLayout.splitterCompareCommits,
      storageId: 'compare.commits',
      children: <Widget>[
        CompareCommitsPane(identity: widget.identity, oids: commits),
        GbmSplitPane(
          axis: Axis.horizontal,
          spec: GbmLayout.splitterCompareFiles,
          storageId: 'compare.files',
          children: <Widget>[files, diff],
        ),
      ],
    );
  }

  Widget _buildSelectedFileDiff(RepoSessionState session, CompareTabSpec spec) {
    final String key = CompareFileDiffResult.key(
      spec.left,
      spec.right!,
      spec.threeDot,
      _selectedPath!,
    );
    // C2 (read-failure-states-spec.html §2b): only this file's diff failed,
    // so the banner is the diff pane's own; commits and files stay.
    if (session.compareFileDiffErrors[key] case final GitError error) {
      return _readOnlyPane(
        title: _selectedPath!,
        file: null,
        fullDiffFile: null,
        truncated: false,
        banner: GbmReadFailureBanner(
          message: '無法載入 $_selectedPath 的 diff。${error.message}',
          error: error,
        ),
      );
    }
    final CompareFileDiffResult? diffResult =
        session.compareFileDiffResults[key];
    if (diffResult == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return _buildDiffView(
      diffResult.diff,
      fullDiff: session.compareFileFullDiffs[key],
      fullDiffError: session.compareFileFullDiffErrors[key],
    );
  }

  /// Both branches say 唯讀 in the title bar ([ReadOnlyFileDiffPane]): P12's
  /// 「結果一律唯讀」 (ruling 「5b補回來」), and against Working Copy too by
  /// user ruling 「實際上是唯讀，就加上」.
  Widget _buildDiffView(
    ParsedDiff diff, {
    required ParsedDiff? fullDiff,
    GitError? fullDiffError,
  }) {
    if (_selectedPath == null) {
      return DiffPage(diff: diff);
    }
    final List<DiffFile> filtered = diff.files
        .where((DiffFile f) => f.displayPath == _selectedPath)
        .toList(growable: false);
    // One file is on screen now, so it gets the read-only pane's title bar
    // (path, 唯讀, Full file, 2 file / unified); before a pick
    // the pane holds every file and has none. Spec:
    // docs/claude-design-demo/rename-diff-display-spec.html, 畫面 2.
    final ({bool on, int maxLines}) fullFilePref = ref.watch(
      appPreferencesProvider.select(
        (AppPreferences p) =>
            (on: p.fullFileViewEnabled, maxLines: p.fullFileViewMaxLines),
      ),
    );
    final DiffFile? file = filtered.firstOrNull;
    return _readOnlyPane(
      title: file?.headerText ?? _selectedPath!,
      file: file,
      fullDiffFile: fullDiff?.files.firstOrNull,
      truncated: diff.truncated,
      // C2 over the -U3 excerpt (ruling 「C2 banner，片段照留」); only while
      // Full file is on, since with it off nothing asked for the full read.
      banner: fullDiffError != null && fullFilePref.on
          ? GbmReadFailureBanner(
              message: '無法載入 $_selectedPath 的完整檔案。${fullDiffError.message}',
              error: fullDiffError,
            )
          : null,
    );
  }

  Widget _readOnlyPane({
    required String title,
    required DiffFile? file,
    required DiffFile? fullDiffFile,
    required bool truncated,
    Widget? banner,
  }) {
    final ({bool on, int maxLines}) fullFilePref = ref.watch(
      appPreferencesProvider.select(
        (AppPreferences p) =>
            (on: p.fullFileViewEnabled, maxLines: p.fullFileViewMaxLines),
      ),
    );
    return ReadOnlyFileDiffPane(
      title: title,
      file: file,
      fullDiffFile: fullDiffFile,
      fullFile: fullFilePref.on,
      fullFileMaxLines: fullFilePref.maxLines,
      mode: ref.watch(diffViewModeProvider),
      onModeChanged: (DiffViewMode mode) =>
          ref.read(diffViewModeProvider.notifier).setMode(mode),
      onToggleFullFile: () =>
          ref.read(appPreferencesProvider.notifier).toggleFullFileView(),
      truncated: truncated,
      banner: banner,
    );
  }
}

/// P12 mock's `two-dot · three-dot`: the active range in accent, the other
/// tertiary. Replaces a Material [SegmentedButton] reading `...` / `..`.
class _ThreeDotToggle extends StatelessWidget {
  const _ThreeDotToggle({required this.threeDot, required this.onChanged});

  final bool threeDot;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    Widget word(String label, bool value) => MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        // Tapping the active word is a no-op, as GbmSegmentedControl's is.
        onTap: value == threeDot ? null : () => onChanged(value),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 10.5,
            color: value == threeDot ? colors.accent : colors.textTertiary,
          ),
        ),
      ),
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        word('two-dot', false),
        const SizedBox(width: 7),
        Text('·', style: TextStyle(fontSize: 10.5, color: colors.textTertiary)),
        const SizedBox(width: 7),
        word('three-dot', true),
      ],
    );
  }
}

/// Read-only changed-file list for the ref-vs-ref side (spec: "結果唯讀") --
/// no checkout action, unlike [_WorkingCopyFileList], since neither side is
/// the live working tree.
class _RefCompareFileList extends StatelessWidget {
  const _RefCompareFileList({
    required this.controller,
    required this.onScrollEnd,
    required this.files,
    required this.selectedPath,
    required this.onSelect,
    this.viewMode = FileListViewMode.list,
  });

  final ScrollController controller;
  final VoidCallback onScrollEnd;
  final List<DiffFile> files;
  final String? selectedPath;
  final ValueChanged<String> onSelect;

  /// List vs Tree display, from the shared [fileListViewModeProvider] --
  /// see [_FileListPanelHeader]'s doc comment.
  final FileListViewMode viewMode;

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    if (files.isEmpty) {
      return Column(
        children: <Widget>[
          _FileListPanelHeader(count: files.length),
          Expanded(
            child: Center(
              child: Text(
                'No changes',
                style: TextStyle(color: colors.textTertiary),
              ),
            ),
          ),
        ],
      );
    }
    return Column(
      children: <Widget>[
        _FileListPanelHeader(count: files.length),
        Expanded(
          child: viewMode == FileListViewMode.list
              ? NotificationListener<ScrollEndNotification>(
                  onNotification: (ScrollEndNotification notification) {
                    onScrollEnd();
                    return false;
                  },
                  child: ListView.builder(
                    controller: controller,
                    itemCount: files.length,
                    itemBuilder: (context, index) =>
                        // List mode's label is the whole path -- this branch
                        // is the switcher's list arm, hand-rolled here only
                        // so the scroll offset survives.
                        _buildFileRow(
                          context,
                          files[index],
                          files[index].displayPath,
                        ),
                  ),
                )
              // Tree mode has no scroll-offset persistence: FileTreeList
              // builds its own internal ListView with no controller seam.
              : FileListModeSwitcher<DiffFile>(
                  mode: viewMode,
                  items: files,
                  pathOf: (DiffFile file) => file.displayPath,
                  leafBuilder: (
                    BuildContext context,
                    DiffFile file,
                    String label,
                  ) => _buildFileRow(context, file, label),
                ),
        ),
      ],
    );
  }

  Widget _buildFileRow(BuildContext context, DiffFile file, String label) {
    final GbmColors colors = context.gbmColors;
    final bool isSelected = file.displayPath == selectedPath;
    // `GbmRow` at the same compact height as History's Changed files, for
    // the same reason: `ListTile(dense: true)` keeps Material's own list
    // metrics and reads loose beside a 26px commit row. Spec page 03 item 10
    // already makes these two lists one surface as far as List/Tree mode is
    // concerned; the row metrics should not disagree either.
    return GbmRow(
      height: GbmSpacing.rowHeightCompact,
      selected: isSelected,
      onTap: () => onSelect(file.displayPath),
      child: Row(
        children: <Widget>[
          FileChangeGlyph(kind: file.kind),
          Expanded(
            // `label`, not the path: in tree mode the folder rows above
            // already carry the prefix. `FileListModeSwitcher` decides
            // which it is; a row cannot see its own depth.
            child: Text(
              label,
              style: TextStyle(
                fontSize: GbmTypography.textSm,
                color: colors.textPrimary,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (file.addedLines > 0)
            GbmBadge(label: '+${file.addedLines}', kind: GbmBadgeKind.added),
          if (file.removedLines > 0) ...<Widget>[
            const SizedBox(width: GbmSpacing.space1),
            GbmBadge(
              label: '-${file.removedLines}',
              kind: GbmBadgeKind.removed,
            ),
          ],
        ],
      ),
    );
  }
}

/// "FILES" label + the shared [FileListModeToggleButton], reused atop both
/// [_RefCompareFileList] and [_WorkingCopyFileList] -- spec page 03 item 10:
/// the same List/Tree preference applies to Working Copy, History's Changed
/// files, Compare's Files, and the Conflict window's file rail.
///
/// [count] is P12's `Files · 12`, as [CompareCommitsPane] counts its commits;
/// null when there is no result to count (C1), so the heading reads `FILES`.
class _FileListPanelHeader extends StatelessWidget {
  const _FileListPanelHeader({this.count});

  final int? count;

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        GbmSpacing.space3,
        GbmSpacing.space1,
        GbmSpacing.space1,
        GbmSpacing.space1,
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              count == null ? 'FILES' : 'FILES · $count',
              style: TextStyle(
                fontSize: GbmTypography.textXs,
                fontWeight: GbmTypography.weightSemibold,
                color: colors.textTertiary,
                letterSpacing: 0.5,
              ),
            ),
          ),
          const FileListModeToggleButton(),
        ],
      ),
    );
  }
}

/// Changed-file list for the ref-vs-Working-Copy side, with a per-file
/// checkout (overwrite) action -- spec: "與 working copy 比較時逐檔
/// checkout 覆蓋（動作前必有確認 dialog）". [onCheckout] itself only opens
/// the confirmation; the destructive call happens after the user confirms
/// (see _ComparePageState._confirmCheckout).
class _WorkingCopyFileList extends StatelessWidget {
  const _WorkingCopyFileList({
    required this.controller,
    required this.onScrollEnd,
    required this.files,
    required this.selectedPath,
    required this.onSelect,
    required this.onCheckout,
    this.viewMode = FileListViewMode.list,
  });

  final ScrollController controller;
  final VoidCallback onScrollEnd;
  final List<DiffFile> files;
  final String? selectedPath;
  final ValueChanged<String> onSelect;
  final ValueChanged<String> onCheckout;

  /// List vs Tree display, from the shared [fileListViewModeProvider] --
  /// see [_FileListPanelHeader]'s doc comment.
  final FileListViewMode viewMode;

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    if (files.isEmpty) {
      return Column(
        children: <Widget>[
          _FileListPanelHeader(count: files.length),
          Expanded(
            child: Center(
              child: Text(
                'No changes',
                style: TextStyle(color: colors.textTertiary),
              ),
            ),
          ),
        ],
      );
    }
    return Column(
      children: <Widget>[
        _FileListPanelHeader(count: files.length),
        Expanded(
          child: viewMode == FileListViewMode.list
              ? NotificationListener<ScrollEndNotification>(
                  onNotification: (ScrollEndNotification notification) {
                    onScrollEnd();
                    return false;
                  },
                  child: ListView.builder(
                    controller: controller,
                    itemCount: files.length,
                    itemBuilder: (context, index) =>
                        // List mode's label is the whole path -- this branch
                        // is the switcher's list arm, hand-rolled here only
                        // so the scroll offset survives.
                        _buildFileRow(
                          context,
                          files[index],
                          files[index].displayPath,
                        ),
                  ),
                )
              // Tree mode has no scroll-offset persistence: FileTreeList
              // builds its own internal ListView with no controller seam.
              : FileListModeSwitcher<DiffFile>(
                  mode: viewMode,
                  items: files,
                  pathOf: (DiffFile file) => file.displayPath,
                  leafBuilder: (
                    BuildContext context,
                    DiffFile file,
                    String label,
                  ) => _buildFileRow(context, file, label),
                ),
        ),
      ],
    );
  }

  Widget _buildFileRow(BuildContext context, DiffFile file, String label) {
    final GbmColors colors = context.gbmColors;
    final bool isSelected = file.displayPath == selectedPath;
    return GbmRow(
      height: GbmSpacing.rowHeightCompact,
      selected: isSelected,
      onTap: () => onSelect(file.displayPath),
      child: Row(
        children: <Widget>[
          FileChangeGlyph(kind: file.kind),
          Expanded(
            // `label`, not the path: in tree mode the folder rows above
            // already carry the prefix. `FileListModeSwitcher` decides
            // which it is; a row cannot see its own depth.
            child: Text(
              label,
              style: TextStyle(
                fontSize: GbmTypography.textSm,
                color: colors.textPrimary,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          IconButton(
            tooltip: 'Checkout (overwrite working copy)',
            // The row is 26px tall now, so the button cannot keep
            // IconButton's default 48px hit target -- it would force the row
            // taller and put this list back where it started.
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 24, height: 24),
            icon: Icon(
              Icons.settings_backup_restore,
              size: 16,
              color: colors.textSecondary,
            ),
            onPressed: () => onCheckout(file.displayPath),
          ),
        ],
      ),
    );
  }
}
