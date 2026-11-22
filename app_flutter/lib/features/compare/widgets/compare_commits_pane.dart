import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/models/commit_meta.dart';
import '../../../data/repositories/history_repository.dart';
import '../../../data/repositories/repo_identity.dart';
import '../../../theme/gbm_theme.dart';
import '../../../theme/tokens.dart';
import '../../../widgets/gbm_row.dart';

/// Spec page 12's `Commits · N` pane: the commits the right side has and the
/// left lacks (`git rev-list left..right`, or `ref..HEAD` against Working
/// Copy), newest first.
///
/// The wire carries oids only. A row's subject comes from
/// [commitMetaProvider], the cache History fills, so a refresh re-reads one
/// source (user ruling: 「commit 看能不能跟 history 資料共用」). The rows the
/// lazy list builds are collected while it builds them and asked for after
/// the frame, through [requestCommitMeta], which skips oids already cached --
/// so a 1,500-commit range asks for a screenful, not for 1,500.
///
/// Rows hover but select nothing: files and diff are not filtered by commit
/// (user ruling 「(a)」), and there is no lane dot (「(ii)」).
/// The files pane header's [FileListModeToggleButton] height.
const double _kHeaderControlHeight = 22;

class CompareCommitsPane extends ConsumerStatefulWidget {
  const CompareCommitsPane({
    super.key,
    required this.identity,
    required this.oids,
  });

  final RepoIdentity identity;

  /// `null` when there is no result to list -- a failed compare (C1,
  /// read-failure-states-spec.html §6): the heading then carries no count,
  /// by ruling 「沒結果時只寫 COMMITS」. An empty list is a real result and
  /// still counts.
  final List<String>? oids;

  @override
  ConsumerState<CompareCommitsPane> createState() => _CompareCommitsPaneState();
}

class _CompareCommitsPaneState extends ConsumerState<CompareCommitsPane> {
  /// Oids built since the last flush, asked for in one batch after the frame.
  final Set<String> _built = <String>{};

  /// Oids already asked for, so a row rebuilt by scrolling back is not asked
  /// for twice while its reply is still on the way.
  final Set<String> _asked = <String>{};
  bool _flushScheduled = false;

  void _noteBuilt(String oid) {
    if (_asked.contains(oid)) return;
    _built.add(oid);
    if (_flushScheduled) return;
    _flushScheduled = true;
    // A post-frame callback does not ask for a frame by itself
    // ([FLU-postframe-no-frame]).
    SchedulerBinding.instance.addPostFrameCallback((_) => _flush());
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  void _flush() {
    _flushScheduled = false;
    if (!mounted || _built.isEmpty) return;
    final List<String> oids = _built.toList(growable: false);
    _built.clear();
    _asked.addAll(oids);
    requestCommitMeta(ref, widget.identity, oids);
  }

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    final Map<String, CommitMeta> meta = ref.watch(
      commitMetaProvider(widget.identity),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(
            GbmSpacing.space3,
            GbmSpacing.space1,
            GbmSpacing.space1,
            GbmSpacing.space1,
          ),
          // As tall as the files pane's header, whose List/Tree toggle is
          // 22px, so the two lists' rows start on one line (pinned by
          // compare_page_test's 'panes' group).
          child: SizedBox(
            height: _kHeaderControlHeight,
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                widget.oids == null
                    ? 'COMMITS'
                    : 'COMMITS · ${widget.oids!.length}',
                style: TextStyle(
                  fontSize: GbmTypography.textXs,
                  fontWeight: GbmTypography.weightSemibold,
                  color: colors.textTertiary,
                  letterSpacing: 0.5,
                ),
              ),
            ),
          ),
        ),
        Expanded(
          child: ListView.builder(
            itemCount: widget.oids?.length ?? 0,
            itemBuilder: (BuildContext context, int index) {
              final String oid = widget.oids![index];
              final CommitMeta? commit = meta[oid];
              if (commit == null) _noteBuilt(oid);
              return GbmRow(
                key: ValueKey<String>(oid),
                height: GbmSpacing.rowHeightCompact,
                // Hover and press only (ruling 「(a)」): an InkWell with no
                // callback does not hover at all.
                onTap: () {},
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        commit?.subject ?? '',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: GbmTypography.textXs,
                          color: colors.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: GbmSpacing.space2),
                    Text(
                      oid.length > 7 ? oid.substring(0, 7) : oid,
                      style: TextStyle(
                        fontFamily: GbmTypography.fontMono,
                        fontSize: GbmTypography.textXs,
                        color: colors.textTertiary,
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
