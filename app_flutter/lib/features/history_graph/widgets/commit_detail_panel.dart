import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../data/models/changed_file.dart';
import '../../../data/models/commit_meta.dart';
import '../../../data/models/commit_meta_lookup.dart';
import '../../../data/models/git_error.dart';
import '../../../data/models/parsed_diff.dart';
import '../../../data/models/working_copy_status.dart';
import '../../../data/repositories/app_preferences_repository.dart';
import '../../../data/repositories/diff_view_mode_repository.dart';
import '../../../data/repositories/history_repository.dart';
import '../../../data/repositories/repo_identity.dart';
import '../../../data/repositories/repo_session_repository.dart';
import '../../../data/repositories/working_copy_repository.dart';
import '../../../routing/route_paths.dart';
import '../../../theme/gbm_theme.dart';
import '../../../theme/tokens.dart';
import '../../../widgets/gbm_read_failure_banner.dart';
import '../../../widgets/gbm_button.dart';
import '../../diff/widgets/readonly_file_diff_pane.dart';

/// Container: watches the selected commit/file providers for [identity] and
/// resolves the metadata or diff to show.
class CommitDetailPanel extends ConsumerStatefulWidget {
  const CommitDetailPanel({super.key, required this.identity});

  final RepoIdentity identity;

  @override
  ConsumerState<CommitDetailPanel> createState() => _CommitDetailPanelState();
}

class _CommitDetailPanelState extends ConsumerState<CommitDetailPanel> {
  RepoIdentity get identity => widget.identity;

  @override
  void initState() {
    super.initState();
    // History is a route, not kept alive, and its selection outlives it: Full
    // file turned on from the Working Copy while History was away had no
    // listener to hear it, and `listen` never fires for the value already
    // present ([FLU-listen-misses-the-current-value]). So mounting checks
    // too. After the frame, because the read writes session state.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && ref.read(appPreferencesProvider).fullFileViewEnabled) {
        _readFullDiffIfMissing();
      }
    });
  }

  /// The selected file's full diff, unless it is already read or nothing is
  /// selected.
  void _readFullDiffIfMissing() {
    final String? oid = ref.read(selectedCommitProvider(identity));
    final String? path = ref.read(selectedCommitFilePathProvider(identity));
    if (oid == null || path == null) return;
    if (ref
        .read(repoSessionProvider(identity))
        .commitFileFullDiffs
        .containsKey(commitFileFullDiffKey(oid, path))) {
      return;
    }
    requestCommitFileFullDiff(
      ref,
      identity,
      oid,
      path,
      oldPath:
          ref
              .read(commitFilesProvider(identity))
              .where((ChangedFile f) => f.path == path)
              .firstOrNull
              ?.renamedFrom ??
          '',
    );
  }

  /// The selected commit has no answer and nothing on the way -- an answer
  /// evicted while its row was off screen, which the viewport path will not
  /// ask for again. Asked once (ruling 「History 明細再問一次，Compare 照舊
  /// （建議）」, read-failure-states-spec.html §2c); after that it is in
  /// flight and the spinner is true. Not a failure, so 「不自動重讀」 does not
  /// apply. After the frame: asking writes the session's state, which a build
  /// must not; re-checked there, so a second build in the frame sends nothing
  /// more.
  void _askForSelected(String oid) {
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final RepoSessionState session = ref.read(repoSessionProvider(identity));
      if (commitMetaLookup(session, oid) is! CommitMetaNotLoaded) return;
      ref.read(repoSessionProvider(identity).notifier).requestCommitMeta(
        <String>[oid],
      );
    });
    // A post-frame callback does not ask for a frame by itself
    // ([FLU-postframe-no-frame]).
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  @override
  Widget build(BuildContext context) {
    final String? selectedFilePath = ref.watch(
      selectedCommitFilePathProvider(identity),
    );
    final String? selectedCommitOid = ref.watch(
      selectedCommitProvider(identity),
    );
    // Through the lookup, so a reply for another oid does not rebuild this.
    final CommitMetaLookup meta = selectedCommitOid == null
        ? const CommitMetaPending()
        : ref.watch(
            repoSessionProvider(identity).select(
              (RepoSessionState s) => commitMetaLookup(s, selectedCommitOid),
            ),
          );
    if (selectedCommitOid != null && meta is CommitMetaNotLoaded) {
      _askForSelected(selectedCommitOid);
    }
    final ({bool on, int maxLines}) fullFilePref = ref.watch(
      appPreferencesProvider.select(
        (AppPreferences p) =>
            (on: p.fullFileViewEnabled, maxLines: p.fullFileViewMaxLines),
      ),
    );
    final String? fullKey =
        selectedCommitOid == null || selectedFilePath == null
        ? null
        : commitFileFullDiffKey(selectedCommitOid, selectedFilePath);
    final ({
      ParsedDiff? diff,
      GitError? error,
      ParsedDiff? full,
      GitError? fullError,
    })
    read = fullKey == null
        ? (diff: null, error: null, full: null, fullError: null)
        : ref.watch(
            repoSessionProvider(identity).select(
              (RepoSessionState s) => (
                diff: s.commitFileDiffs[fullKey],
                error: s.commitFileDiffErrors[fullKey],
                full: s.commitFileFullDiffs[fullKey],
                fullError: s.commitFileFullDiffErrors[fullKey],
              ),
            ),
          );
    // The selected file with nothing behind it -- evicted from the bounded
    // cache, or a commit selected from elsewhere -- reads again (ruling
    // 「oid + path 快取，但因為有上限，所以沒有值需要重讀」). Only once the
    // commit's files are in, since a rename's old name comes from them;
    // ensureCommitFileDiff sends nothing while that read is out.
    final List<ChangedFile> files = ref.watch(commitFilesProvider(identity));
    if (selectedCommitOid != null &&
        selectedFilePath != null &&
        read.diff == null &&
        read.error == null &&
        files.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ensureCommitFileDiff(
          ref,
          identity,
          selectedCommitOid,
          selectedFilePath,
          oldPath:
              files
                  .where((ChangedFile f) => f.path == selectedFilePath)
                  .firstOrNull
                  ?.renamedFrom ??
              '',
        );
      });
    }
    // Turned on from anywhere -- this pane's button or View → Full file --
    // the selected file needs its full diff read. A file tapped while it is
    // already on asks for itself (changed_files_panel.dart); `listen` never
    // fires for the value already present ([FLU-listen-misses-the-current-value]).
    ref.listen<bool>(
      appPreferencesProvider.select(
        (AppPreferences p) => p.fullFileViewEnabled,
      ),
      (bool? was, bool now) {
        if (was != true && now) _readFullDiffIfMissing();
      },
    );
    // Non-null only while History's uncommitted row is the selection. It is
    // read through workingCopyRowSelectedProvider rather than inferred from
    // `selectedCommitOid == null`, which is also true with nothing selected
    // at all -- two different empty states that must not share a face.
    final int? uncommittedChangeCount =
        ref.watch(workingCopyRowSelectedProvider(identity))
        ? ref.watch(
            repoWorkingCopyStatusProvider(
              identity,
            ).select((WorkingCopyStatus status) => status.pendingChangeCount),
          )
        : null;

    return CommitDetailPanelCore(
      selectedFilePath: selectedFilePath,
      selectedCommitOid: selectedCommitOid,
      uncommittedChangeCount: uncommittedChangeCount,
      // Exactly what GbmActionId.viewWorkingCopy's handler does
      // (workspace_screen.dart) -- `go`, not `push`: the Working Copy is a
      // ShellRoute child, so pushing would stack it over History instead of
      // switching tab to it.
      onOpenWorkingCopy: () => context.go(
        RoutePaths.workingCopyFor(Uri.encodeComponent(identity.workDir)),
      ),
      meta: meta,
      diff: read.diff,
      diffError: read.error,
      diffViewMode: ref.watch(diffViewModeProvider),
      onDiffViewModeChanged: (DiffViewMode mode) =>
          ref.read(diffViewModeProvider.notifier).setMode(mode),
      fullDiff: read.full,
      fullDiffError: read.fullError,
      fullFile: fullFilePref.on,
      fullFileMaxLines: fullFilePref.maxLines,
      onToggleFullFile: () =>
          ref.read(appPreferencesProvider.notifier).toggleFullFileView(),
    );
  }
}

/// Presentational: mutually exclusive between commit metadata and a file's
/// diff, driven entirely by constructor params. No Riverpod dependency, so
/// it's testable directly (mirrors `MenuBarRow`/`TopBar`/`TabRow`'s
/// container/presentational split).
///
/// [selectedFilePath] == null selects the metadata view; non-null selects
/// the diff view. [selectedCommitOid] and [meta] are independent because a
/// commit can be selected while its metadata is still loading, or after its
/// read failed (read-failure-states-spec.html §2c H3/H4).
class CommitDetailPanelCore extends StatelessWidget {
  const CommitDetailPanelCore({
    super.key,
    required this.selectedFilePath,
    required this.selectedCommitOid,
    required this.uncommittedChangeCount,
    required this.onOpenWorkingCopy,
    required this.meta,
    required this.diff,
    required this.diffViewMode,
    required this.onDiffViewModeChanged,
    required this.fullDiff,
    required this.fullFile,
    required this.fullFileMaxLines,
    required this.onToggleFullFile,
    this.diffError,
    this.fullDiffError,
  });

  final String? selectedFilePath;

  /// Null when no commit is selected.
  final String? selectedCommitOid;

  /// Non-null when History's uncommitted-changes row is selected, and then it
  /// wins over every other face -- that row is not a commit, so neither the
  /// metadata view nor a file diff has anything to say about it.
  ///
  /// **Summary only, by the user's ruling**: the file-level diff stays in the
  /// Working Copy tab. Two views listing the same files would be [UX-rubric]
  /// dimension D's redundant view, and the one that can stage is the one worth
  /// keeping.
  final int? uncommittedChangeCount;

  /// Where the summary's one button goes. Equivalent to Ctrl/Cmd+2.
  final VoidCallback? onOpenWorkingCopy;

  /// The selected commit's metadata; [CommitMetaPending] with nothing
  /// selected.
  final CommitMetaLookup meta;
  final ParsedDiff? diff;

  /// Which layout the diff face uses. A param rather than a `ref.watch` in
  /// here, so this half stays Riverpod-free and directly pumpable -- the
  /// same split MenuBarRow and TabRow keep.
  final DiffViewMode diffViewMode;

  /// Reports the key the user pressed. The persisting is [CommitDetailPanel]'s
  /// job; this widget holds no state of its own.
  final ValueChanged<DiffViewMode> onDiffViewModeChanged;

  /// The selected file's full-context diff, once read; null until then.
  final ParsedDiff? fullDiff;

  /// The shared `fullFileViewEnabled` preference and its line cap.
  final bool fullFile;
  final int fullFileMaxLines;

  /// Flips the shared preference; [CommitDetailPanel] reads the full diff
  /// when it turns on.
  final VoidCallback onToggleFullFile;

  /// The selected file's diff read failed: the title bar stands over a
  /// banner and nothing else (read-failure-states-spec.html, H2).
  final GitError? diffError;

  /// The selected file's full read failed: with Full file on, a banner over
  /// the -U3 excerpt, which stays (ruling 「C2 banner，片段照留」).
  final GitError? fullDiffError;

  @override
  Widget build(BuildContext context) {
    final int? uncommittedChangeCount = this.uncommittedChangeCount;
    if (uncommittedChangeCount != null) {
      return _UncommittedSummaryView(
        changeCount: uncommittedChangeCount,
        onOpenWorkingCopy: onOpenWorkingCopy,
      );
    }

    if (selectedFilePath == null) {
      return _CommitMetadataView(
        selectedCommitOid: selectedCommitOid,
        meta: meta,
      );
    }

    final GitError? diffError = this.diffError;
    if (diffError != null) {
      return ReadOnlyFileDiffPane(
        title: selectedFilePath!,
        file: null,
        fullDiffFile: null,
        fullFile: fullFile,
        fullFileMaxLines: fullFileMaxLines,
        mode: diffViewMode,
        onModeChanged: onDiffViewModeChanged,
        onToggleFullFile: onToggleFullFile,
        banner: GbmReadFailureBanner(
          message: '無法載入 $selectedFilePath 的 diff。${diffError.message}',
          error: diffError,
        ),
      );
    }

    final ParsedDiff? diff = this.diff;
    if (diff == null) {
      // No titlebar with the spinner: its switch would have nothing to lay
      // out either way, and a control that does nothing when pressed reads
      // as broken rather than as pending.
      return Center(
        child: CircularProgressIndicator(color: context.gbmColors.accent),
      );
    }

    // Only the selected file: the diff is read under its own path, so another
    // file in it would be someone else's.
    final DiffFile? file = diff.files
        .where((DiffFile f) => f.displayPath == selectedFilePath)
        .firstOrNull;
    final GitError? fullDiffError = this.fullDiffError;
    return ReadOnlyFileDiffPane(
      // `old → new` for a rename (DiffFile.headerText); the selected path
      // until the file is found in the reply.
      title: file?.headerText ?? selectedFilePath!,
      file: file,
      fullDiffFile: fullDiff?.files.firstOrNull,
      fullFile: fullFile,
      fullFileMaxLines: fullFileMaxLines,
      mode: diffViewMode,
      onModeChanged: onDiffViewModeChanged,
      onToggleFullFile: onToggleFullFile,
      truncated: diff.truncated,
      // Only while Full file is on: with it off nothing asked for the read.
      banner: fullDiffError != null && fullFile
          ? GbmReadFailureBanner(
              message: '無法載入 $selectedFilePath 的完整檔案。${fullDiffError.message}',
              error: fullDiffError,
            )
          : null,
    );
  }
}

/// The uncommitted-changes row's detail face: a count and one way out.
///
/// Deliberately not a file list. History's job here is to say that the work
/// exists and where to act on it; the acting happens in the Working Copy tab,
/// which is the only surface that can stage, discard or commit any of it.
class _UncommittedSummaryView extends StatelessWidget {
  const _UncommittedSummaryView({
    required this.changeCount,
    required this.onOpenWorkingCopy,
  });

  final int changeCount;
  final VoidCallback? onOpenWorkingCopy;

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(GbmSpacing.space4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              'Uncommitted changes',
              style: Theme.of(context).textTheme.titleMedium
                  ?.copyWith(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: GbmSpacing.space2),
            Text(
              changeCount == 1
                  ? '1 changed file'
                  : '$changeCount changed files',
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: colors.textSecondary),
            ),
            const SizedBox(height: GbmSpacing.space4),
            // Ruling: a summary, never a file list --
            // docs/records/2026-10-04-history-uncommitted-row.md
            GbmButton(
              label: 'Open in Working Copy',
              onPressed: onOpenWorkingCopy,
            ),
          ],
        ),
      ),
    );
  }
}

/// Shows commit metadata: subject, full body, and other metadata.
class _CommitMetadataView extends StatelessWidget {
  const _CommitMetadataView({
    required this.selectedCommitOid,
    required this.meta,
  });

  final String? selectedCommitOid;
  final CommitMetaLookup meta;

  @override
  Widget build(BuildContext context) {
    final String? oid = selectedCommitOid;
    if (oid == null) {
      return Center(
        child: Text(
          'Select a commit to view details',
          style: Theme.of(context).textTheme.bodyMedium,
        ),
      );
    }

    // 「失敗與查不到都停轉」: the spinner is for pending only.
    final CommitMeta meta;
    switch (this.meta) {
      case CommitMetaAvailable(meta: final CommitMeta found):
        meta = found;
      case CommitMetaPending():
      case CommitMetaNotLoaded():
        return const Center(child: CircularProgressIndicator());
      // H3: a banner at the top of the pane, nothing under it.
      case CommitMetaReadFailed(:final GitError error):
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            GbmReadFailureBanner(
              message:
                  '無法載入 ${oid.length > 7 ? oid.substring(0, 7) : oid} '
                  '的 commit 資訊。${error.message}',
              error: error,
            ),
          ],
        );
      // H4: one centred line in PanelEmptyList's face.
      case CommitMetaNotInOdb():
        return Center(
          child: Text(
            kCommitNotInOdbSentence,
            style: TextStyle(
              fontSize: GbmTypography.textSm,
              color: context.gbmColors.textTertiary,
            ),
          ),
        );
    }

    final GbmColors colors = context.gbmColors;

    return SingleChildScrollView(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              meta.subject,
              style: Theme.of(context).textTheme.titleMedium
                  ?.copyWith(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 12),
            if (meta.body.isNotEmpty) ...[
              Text(
                meta.body,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  fontFamily: 'monospace',
                  color: colors.textSecondary,
                ),
              ),
              const SizedBox(height: 16),
            ],
            Divider(color: colors.borderSubtle),
            const SizedBox(height: 8),
            Text(
              'Author: ${meta.author.name}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }
}
