import 'package:flutter/material.dart';
import 'package:gbm_flutter/data/repositories/panel_tabs_repository.dart';
import 'package:gbm_flutter/features/panels/panel_storage_id.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/models/git_error.dart';
import '../../data/models/keyed_read_reply.dart';
import '../../data/models/parsed_diff.dart';
import '../../data/models/read_keys.dart';
import '../../data/models/stash_entry.dart';
import '../../data/repositories/repo_identity.dart';
import '../../data/repositories/repo_session_repository.dart';
import '../../routing/route_paths.dart';
import '../../widgets/gbm_read_failure_banner.dart';
import '../../widgets/gbm_button.dart';
import '../history_graph/widgets/graph_date_format.dart';
import 'gbm_panel_tab_shell.dart';
import 'panel_filter_field.dart';
import 'panel_status_line.dart';
import 'panel_toolbar_spec.dart';
import 'panel_file_diff_detail.dart';
import 'panel_widgets.dart';
import '../../routing/dialog_route.dart';

/// `manage-stashes` as a tab (spec page 14 `IAMAP`), laid out on page 19's
/// shared template.
///
/// P19 `PANELSPEC` row:
/// - list: stash 編號 + 訊息 + 時間
/// - detail: 檔案清單 + diff（唯讀）
/// - toolbar: Apply、Pop、Drop、Create
///
/// The dialog this replaces put Apply/Pop/Drop as three mini-buttons *inside
/// every row*; P19 puts them in the toolbar, acting on the selection. That
/// is the safer arrangement as well as the specified one -- Drop is
/// destructive and irreversible, and a per-row Drop sits one stray click
/// away from the row you actually meant.
///
/// **Where the 破壞性 line falls between `Pop` and `Drop`.** Rule 2 keeps
/// destructive actions off the toolbar, and PANELSPEC's toolbar cell lists
/// all four actions -- so one of them has to move, and which one is a
/// judgement this panel owns rather than a detail of the matrix.
///
/// 破壞性 here means *destroys work the user cannot get back*. `Pop` deletes
/// the stash, but only after applying it to the work tree, and the commit it
/// pointed at survives in the stash reflog (`git stash apply <sha>` can
/// restore it), so nothing is lost -- it stays in the maintenance segment.
/// `Drop` throws the changes away with nothing applied anywhere; it moves to
/// the detail action row. The same boundary keeps `Abort` and `Reset` on the
/// interactive-rebase and bisect toolbars: those restore a prior state.
class StashesPanel extends ConsumerStatefulWidget {
  const StashesPanel({
    super.key,
    required this.identity,
    this.initialSelectedIndex,
  });

  final RepoIdentity identity;

  /// Pre-selects a stash (and requests its diff), set by the sidebar's 05-H
  /// "View diff". Re-applied in [State.didUpdateWidget] as well as
  /// [State.initState]: re-opening this panel focuses the existing tab
  /// rather than building a new one, so a second "View diff" on a different
  /// stash arrives as a widget update, not a fresh mount.
  final int? initialSelectedIndex;

  @override
  ConsumerState<StashesPanel> createState() => _StashesPanelState();
}

class _StashesPanelState extends ConsumerState<StashesPanel> {
  int? _selectedIndex;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _selectedIndex = widget.initialSelectedIndex;
    Future.microtask(() {
      _session.refreshStashes();
      if (widget.initialSelectedIndex case final int index) {
        _session.requestStashDiff(index);
      }
    });
  }

  @override
  void didUpdateWidget(StashesPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final int? incoming = widget.initialSelectedIndex;
    if (incoming != null && incoming != oldWidget.initialSelectedIndex) {
      // The selection is local and moves now; the request writes the
      // session's pending reply, which a lifecycle method may not do while
      // the tree builds, so it waits for the microtask as initState's does.
      setState(() => _selectedIndex = incoming);
      Future.microtask(() {
        if (mounted) _session.requestStashDiff(incoming);
      });
    }
  }

  RepoSessionController get _session =>
      ref.read(repoSessionProvider(widget.identity).notifier);

  void _select(int index) {
    setState(() => _selectedIndex = index);
    _session.requestStashDiff(index);
  }

  bool _matchesQuery(StashEntry stash) {
    if (_query.trim().isEmpty) return true;
    final String needle = _query.trim().toLowerCase();
    return stash.message.toLowerCase().contains(needle) ||
        'stash@{${stash.index}}'.contains(needle);
  }

  /// Rule 6's 「實際數量與耗時」, with **no 耗時 clause** -- this panel runs
  /// one `git stash list` and measures nothing per row, so a duration here
  /// would be invented. Worktrees prints 掃描 N ms because it really does
  /// time a per-worktree status pass; printing one where nothing was timed
  /// is decorating a count, not reporting one.
  String _statusLine({required int total, required int shown}) =>
      panelStatusLine(
        total: total,
        shown: shown,
        noun: 'stash',
        nounPlural: 'stashes',
      );

  @override
  Widget build(BuildContext context) {
    final RepoSessionState session = ref.watch(
      repoSessionProvider(widget.identity),
    );
    final List<StashEntry> stashes = session.stashes;
    final GitError? listError = session.stashesError;
    // Indices shift when a stash is dropped or popped, so a selection that
    // no longer exists must fall back to "nothing selected" rather than
    // silently pointing the toolbar at a different stash.
    final bool hasSelection = stashes.any(
      (StashEntry s) => s.index == _selectedIndex,
    );
    final int? selected = hasSelection ? _selectedIndex : null;
    // Only the reply for the selected stash is drawn; one for another
    // index is a request the selection has since moved past.
    final KeyedReadReply<StashDiffKey, ParsedDiff>? reply =
        session.lastStashDiff;
    final KeyedReadReply<StashDiffKey, ParsedDiff>? diff =
        selected != null && reply?.key == StashDiffKey(selected) ? reply : null;
    final ParsedDiff? parsed = diff?.value;
    final GitError? diffError = diff?.error;
    final List<StashEntry> visible = stashes.where(_matchesQuery).toList();

    return GbmPanelTabShell(
      storageId: panelStorageId(GbmPanelKind.manageStashes),
      // One banner. A failed refresh keeps the list it had (R class) and,
      // covering the whole panel, wins over the selected stash's diff.
      banner: listError != null
          ? GbmReadFailureBanner(
              message: '無法載入 stash 清單。${listError.message}',
              error: listError,
            )
          : diffError != null
          ? GbmReadFailureBanner(
              message: '無法載入 stash@{$selected} 的變更。${diffError.message}',
              error: diffError,
            )
          : null,
      detailIsEmpty: selected == null,
      emptyDetailMessage: 'Select a stash to see its changes',
      toolbar: PanelToolbarSpec(
        primary: <Widget>[
          // 主要建立動作. Creating a stash is spec's own "Stash changes"
          // dialog (P06 DIALOGS, Branch -> Stash changes) -- it has options
          // (message, include untracked, keep staged), so it opens rather
          // than firing. It is the only toolbar action independent of the
          // selection, which is also what makes it the primary one.
          GbmButton(
            label: 'Create…',
            kind: GbmButtonKind.primary,
            onPressed: () => pushDialogRoute(
              context,
              RoutePaths.stashChangesDialogFor(
                Uri.encodeComponent(widget.identity.workDir),
              ),
            ),
          ),
        ],
        maintenance: <Widget>[
          GbmButton(
            label: 'Apply',
            kind: GbmButtonKind.ghost,
            onPressed: selected == null
                ? null
                : () => _session.applyStash(selected),
          ),
          GbmButton(
            label: 'Pop',
            kind: GbmButtonKind.ghost,
            onPressed: selected == null
                ? null
                : () {
                    _session.applyStash(selected, pop: true);
                    setState(() => _selectedIndex = null);
                  },
          ),
        ],
        filter: PanelFilterField(
          query: _query,
          onChanged: (String value) => setState(() => _query = value),
        ),
      ),
      detailActions: PanelDetailActions(
        dangerActions: <Widget>[
          GbmButton(
            label: 'Drop',
            kind: GbmButtonKind.danger,
            onPressed: selected == null
                ? null
                : () {
                    _session.dropStash(selected);
                    setState(() => _selectedIndex = null);
                  },
          ),
        ],
      ),
      listHeader: PanelListHeaderText(text: 'Stashes · ${visible.length}'),
      statusBar: PanelStatusBarText(
        text: _statusLine(total: stashes.length, shown: visible.length),
      ),
      // A failure with nothing to list leaves the column blank: an empty-list
      // sentence would claim what the failed read never established
      // (read-failure-states-spec.html §2d).
      list: listError != null && stashes.isEmpty
          ? const SizedBox.shrink()
          : visible.isEmpty
          ? PanelEmptyList(
              message: stashes.isEmpty
                  ? 'No stashes'
                  : 'No stash matches the filter',
            )
          : ListView.builder(
              // Own scroll-memory slot (expectDistinctScrollStorage).
              key: const PageStorageKey<String>('panel-list'),
              itemCount: visible.length,
              // P19 list column: stash 編號 + 訊息 + 時間.
              itemBuilder: (context, i) => PanelListRow(
                title: 'stash@{${visible[i].index}}: ${visible[i].message}',
                subtitle: formatGraphDate(
                  DateTime.fromMillisecondsSinceEpoch(
                    visible[i].timestamp * 1000,
                  ),
                  DateTime.now(),
                ),
                selected: visible[i].index == selected,
                onTap: () => _select(visible[i].index),
              ),
            ),
      detail: selected == null
          ? const SizedBox.shrink()
          : parsed != null
          // 檔案清單 + diff（唯讀）: DiffPage alone renders hunks with no
          // per-file header, so the file list is the wrapper's job.
          ? PanelFileDiffDetail(
              diff: parsed,
              storageId: panelStorageId(
                GbmPanelKind.manageStashes,
                slot: 'detail',
              ),
            )
          // A failed diff ends the wait: the banner says why.
          : diffError != null
          ? const SizedBox.shrink()
          : const Center(child: CircularProgressIndicator()),
    );
  }
}
