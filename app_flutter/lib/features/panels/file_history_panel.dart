import 'package:flutter/material.dart';
import 'package:gbm_flutter/data/repositories/panel_tabs_repository.dart';
import 'package:gbm_flutter/features/panels/panel_storage_id.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/models/file_history_entry.dart';
import '../../data/models/git_error.dart';
import '../../data/models/keyed_read_reply.dart';
import '../../data/models/parsed_diff.dart';
import '../../data/models/read_keys.dart';
import '../../data/repositories/compare_tabs_repository.dart';
import '../../data/repositories/repo_identity.dart';
import '../../data/repositories/repo_session_repository.dart';
import '../../routing/route_paths.dart';
import '../../widgets/gbm_banner.dart';
import '../../widgets/gbm_button.dart';
import '../../widgets/gbm_diff_header_bar.dart';
import '../../widgets/gbm_open_log_button.dart';
import '../diff/diff_page.dart';
import '../history_graph/widgets/graph_date_format.dart';
import 'gbm_panel_tab_shell.dart';
import 'panel_filter_field.dart';
import 'panel_status_line.dart';
import 'panel_toolbar_spec.dart';
import 'panel_widgets.dart';

/// `file-history` as a tab (spec page 14 `IAMAP`), on page 19's template.
/// Opened per file from 05-F's `History ▸ File history…`, so two files are
/// two tabs — see [GbmPanelKind.isPerSubject].
///
/// P19 `PANELSPEC` row:
/// - list: 該檔的 commit 清單
/// - detail: 逐版 diff（唯讀）
/// - toolbar: 欄位選擇器、含重命名、Compare
///
/// **Which segment each action lands in (P19 rule 2), and why the primary
/// segment is empty.** A file history creates nothing, so 主要建立動作 is
/// empty and draws no placeholder. With 欄位選擇器 absent (below),
/// `Renames followed` is the whole maintenance segment, and `Compare…` is
/// 「跳出去」 — it opens a Compare tab and navigates to it.
///
/// **「含重命名」 is not a toggle, and rendering it as one would be a lie.**
/// `gbm_request_file_history` documents itself as "following renames the
/// way `git log --follow` does" — it is unconditional, with no parameter to
/// turn it off. So the control shows the state (on) and is disabled with
/// that reason, rather than offering a switch that would silently do
/// nothing.
///
/// **「欄位選擇器」 is absent.** The list is [PanelListRow], whose two lines
/// are fixed by P19's own template ("只換欄位不換造型"); a per-panel column
/// chooser would be a second list implementation, and spec gives no
/// column set to choose from. Tracked on #76.
class FileHistoryPanel extends ConsumerStatefulWidget {
  const FileHistoryPanel({
    super.key,
    required this.identity,
    required this.path,
  });

  final RepoIdentity identity;

  /// Repository-relative path this tab is about.
  final String path;

  @override
  ConsumerState<FileHistoryPanel> createState() => _FileHistoryPanelState();
}

class _FileHistoryPanelState extends ConsumerState<FileHistoryPanel> {
  String? _selectedOid;
  String _query = '';

  /// The request this panel last sent. The session's
  /// [RepoSessionState.lastFileHistory] is drawn -- content and failure banner
  /// alike -- only while its key is this one: a lifecycle send reaches the
  /// controller a microtask late, and the frame in between must not show the
  /// previous file (read-failure-states-spec.html, ruling 4).
  FileHistoryKey? _sentKey;

  /// Every send goes through here, so [_sentKey] is always the request the
  /// controller was last asked for. From a lifecycle method the controller
  /// call is deferred: a provider write during build throws.
  void _send(FileHistoryKey key, {bool fromLifecycle = false}) {
    _sentKey = key;
    void request() =>
        _session.requestFileHistory(key.path, startRevision: key.startRevision);
    if (fromLifecycle) {
      Future.microtask(request);
    } else {
      request();
    }
  }

  @override
  void initState() {
    super.initState();
    _send(FileHistoryKey(path: widget.path), fromLifecycle: true);
  }

  @override
  void didUpdateWidget(FileHistoryPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Re-opening this panel for a different file focuses the existing tab
    // (per-subject tabs are keyed on kind + subject), so a new path can
    // arrive as an update rather than a fresh mount.
    if (widget.path != oldWidget.path) {
      setState(() => _selectedOid = null);
      _send(FileHistoryKey(path: widget.path), fromLifecycle: true);
    }
  }

  RepoSessionController get _session =>
      ref.read(repoSessionProvider(widget.identity).notifier);

  /// Matches the subject, the author's name **and the oid**, though the row
  /// draws only the first two.
  ///
  /// Same reasoning as the reflog panel: someone arriving with a hash from
  /// `git log` output has nothing else to paste, and this row deliberately
  /// leads with the subject rather than the oid.
  bool _matchesQuery(FileHistoryEntry entry) {
    if (_query.trim().isEmpty) return true;
    final String needle = _query.trim().toLowerCase();
    return entry.subject.toLowerCase().contains(needle) ||
        entry.author.name.toLowerCase().contains(needle) ||
        entry.oid.toLowerCase().contains(needle);
  }

  void _select(FileHistoryEntry entry) {
    setState(() => _selectedOid = entry.oid);
    // Ask under the name the file had in that commit -- the tab's current
    // name finds nothing in a commit older than a rename -- and give a rename
    // both of its names, or git draws one half as a whole-file add or delete.
    _session.requestCommitFileDiff(
      entry.oid,
      _pathAt(entry),
      oldPath: _oldPathAt(entry),
    );
  }

  String _oldPathAt(FileHistoryEntry entry) =>
      entry.status.startsWith('R') ? entry.renamedFrom : '';

  String _pathAt(FileHistoryEntry entry) =>
      entry.path.isEmpty ? widget.path : entry.path;

  @override
  Widget build(BuildContext context) {
    final RepoSessionState session = ref.watch(
      repoSessionProvider(widget.identity),
    );
    final KeyedReadReply<FileHistoryKey, List<FileHistoryEntry>>? reply =
        session.lastFileHistory;
    final bool answersThisPanel = reply != null && reply.key == _sentKey;
    final List<FileHistoryEntry> entries =
        (answersThisPanel ? reply.value : null) ?? const <FileHistoryEntry>[];
    final GitError? error = answersThisPanel ? reply.error : null;
    final List<FileHistoryEntry> visible = entries
        .where(_matchesQuery)
        .toList(growable: false);
    final FileHistoryEntry? selected = entries
        .where((FileHistoryEntry e) => e.oid == _selectedOid)
        .firstOrNull;
    // The selected commit's own diff, under its own key: never History's,
    // which reads the same map for another file or commit.
    final String? diffKey = selected == null
        ? null
        : commitFileFullDiffKey(selected.oid, _pathAt(selected));
    final ParsedDiff? diff = diffKey == null
        ? null
        : session.commitFileDiffs[diffKey];
    final GitError? diffError = diffKey == null
        ? null
        : session.commitFileDiffErrors[diffKey];
    // Evicted by the bounded cache while selected: read again (ruling
    // 「oid + path 快取，但因為有上限，所以沒有值需要重讀」).
    if (selected != null && diff == null && diffError == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _session.ensureCommitFileDiff(
          selected.oid,
          _pathAt(selected),
          oldPath: _oldPathAt(selected),
        );
      });
    }

    return GbmPanelTabShell(
      // P19 樣板規則 1's 「各自記憶…splitter」. Suffixed with the subject
      // because this is one of the three kinds that can be open twice at
      // once: on a bare `panel.<kind>` id, resizing one tab silently
      // resizes the other. The nine singleton kinds keep their unsuffixed
      // ids -- re-keying those would orphan every saved size to buy a
      // distinction that cannot arise.
      storageId: panelStorageId(GbmPanelKind.fileHistory, subject: widget.path),
      detailIsEmpty: selected == null,
      emptyDetailMessage: 'Select a commit to see how it changed this file',
      // The list's failure and the selected diff's cannot both be live --
      // with the list failed there is nothing to select -- so one slot
      // (read-failure-states-spec.html §3 row 21, 「面板 banner」).
      banner: error != null
          ? GbmWarningBanner(
              message: '無法載入 ${widget.path} 的 file history。${error.message}',
              action: const GbmOpenLogButton(),
            )
          : diffError != null && selected != null
          ? GbmWarningBanner(
              message: '無法載入 ${_pathAt(selected)} 的 diff。${diffError.message}',
              action: const GbmOpenLogButton(),
            )
          : null,
      toolbar: PanelToolbarSpec(
        maintenance: <Widget>[
          const Tooltip(
            message:
                'File history always follows renames (git log --follow); '
                'there is no way to turn it off',
            child: GbmButton(
              label: 'Renames followed',
              kind: GbmButtonKind.ghost,
              onPressed: null,
            ),
          ),
        ],
        external: <Widget>[
          // Compare needs a revision to compare *from*; the other side is
          // filled in by the Compare page's own ref picker, the convention
          // sidebar_panel.dart's _compareTag()/_compareStash() established.
          GbmButton(
            label: 'Compare…',
            kind: GbmButtonKind.ghost,
            onPressed: selected == null
                ? null
                : () {
                    final String tabId = ref
                        .read(compareTabsProvider(widget.identity).notifier)
                        .open(left: selected.oid, right: null);
                    context.go(
                      RoutePaths.compareFor(
                        Uri.encodeComponent(widget.identity.workDir),
                        tabId,
                      ),
                    );
                  },
          ),
        ],
        filter: PanelFilterField(
          query: _query,
          onChanged: (String value) => setState(() => _query = value),
        ),
      ),
      listHeader: PanelListHeaderText(text: 'Commits · ${visible.length}'),
      statusBar: PanelStatusBarText(
        text: panelStatusLine(
          total: entries.length,
          shown: visible.length,
          noun: 'commit',
        ),
      ),
      // A failed read leaves the column blank: 'No commits touched this
      // file' would be a claim about a history never read (ruling 「這輪一起
      // 修，失敗時留白」); the banner says what happened.
      list: error != null
          ? const SizedBox.shrink()
          : visible.isEmpty
          ? PanelEmptyList(
              message: entries.isEmpty
                  ? 'No commits touched this file'
                  : 'No commit matches the filter',
            )
          : ListView.builder(
              // Own scroll-memory slot (expectDistinctScrollStorage).
              key: const PageStorageKey<String>('panel-list'),
              itemCount: visible.length,
              itemBuilder: (context, i) {
                final FileHistoryEntry e = visible[i];
                return PanelListRow(
                  title: e.subject,
                  subtitle: <String>[
                    e.author.name,
                    formatGraphDate(
                      DateTime.fromMillisecondsSinceEpoch(e.author.when * 1000),
                      DateTime.now(),
                    ),
                    // A rename is the one status worth surfacing in the
                    // list: it explains why the path changes further down.
                    if (e.renamedFrom.isNotEmpty)
                      'renamed from ${e.renamedFrom}',
                  ].join(' · '),
                  selected: e.oid == _selectedOid,
                  onTap: () => _select(e),
                );
              },
            ),
      detail: selected == null || diffError != null
          ? const SizedBox.shrink()
          : diff == null
          ? const Center(child: CircularProgressIndicator())
          // Spec: docs/claude-design-demo/rename-diff-display-spec.html,
          // 畫面 2 -- `old → new` for a rename.
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                GbmDiffHeaderBar(
                  text:
                      diff.files
                          .where(
                            (DiffFile f) => f.displayPath == _pathAt(selected),
                          )
                          .firstOrNull
                          ?.headerText ??
                      _pathAt(selected),
                ),
                Expanded(child: DiffPage(diff: diff)),
              ],
            ),
    );
  }
}
