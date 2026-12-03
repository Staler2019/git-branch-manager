import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../actions/gbm_selection_gesture.dart';
import '../../../data/models/ref_snapshot.dart';
import '../../../theme/gbm_theme.dart';
import '../../../theme/ref_chip_colors.dart';
import '../../../theme/tokens.dart';
import '../../../widgets/gbm_icon_button.dart';
import '../../../widgets/gbm_menu.dart';
import '../../../widgets/gbm_row.dart';
import '../../../widgets/lucide_icon.dart';
import 'local_branch_menu_items.dart';
import 'tag_menu_items.dart';

class BranchTreeItem extends StatelessWidget {
  const BranchTreeItem({
    super.key,
    required this.ref,
    this.displayName,
    required this.onCheckout,
    this.selected = false,
    this.onSelect,
    this.multiSelectMenuBuilder,
    this.multiSelectMenuTitle,
    this.onCollapseSelectionToThis,
    this.onRename,
    this.onDelete,
    this.onNewBranchFromHere,
    this.onMerge,
    this.onDeleteOnRemote,
    this.onFetchRef,
    this.onPushTag,
    this.onCompareRef,
    this.onRebaseOntoHere,
    this.onDeleteTag,
    this.conflictActive = false,
    this.isGonePending = false,
    this.remoteCounterpart = '',
    this.inGraph = false,
    this.onToggleGraph,
  });

  final RefInfo ref;

  /// Checks out [ref]. For a local branch this is a plain checkout, wired
  /// to a single tap; for a remote-only branch ([RefInfo.kind] ==
  /// [RefKind.remoteBranch] -- see `branch_tree_builder.dart`'s
  /// `mergeLocalAndRemoteBranches`) the caller wires it to create-and-check-
  /// out a new local branch instead, and this widget dispatches it on a
  /// double tap, not a single one (Flutter Desktop Spec's BRANCH_STATES:
  /// "點兩下即 checkout 成本機分支").
  final VoidCallback onCheckout;
  final bool selected;
  final bool conflictActive;

  /// Whether the upstream this row points at is in
  /// [RepoSessionState.gonePendingRefs] -- `git remote prune --dry-run` says
  /// it no longer exists on the remote, but nothing has been deleted yet.
  ///
  /// Spec page 02 marks such a row in three stages and this widget covers
  /// the first two (半透明 + 刪除線 + cloud-off, and the `gone` badge on a
  /// local branch that tracks it); only an explicit Remote -> Prune remote
  /// branches performs the third. Computed by [SidebarPanel] through
  /// `gone_marking.dart`'s `isEffectivelyGone`, so this widget stays
  /// presentational with no Riverpod dependency -- same shape as
  /// [conflictActive].
  final bool isGonePending;

  /// The full name of this row's remote counterpart, resolved by the caller
  /// through `RemoteBranchIndex.counterpartOf` -- empty when the branch has
  /// none, which is what draws BRANCH_STATES row 3's `local` badge.
  ///
  /// Not derived from [RefInfo.upstream] here, and the difference is the
  /// point: `git push origin HEAD` writes no tracking config, so `upstream`
  /// is empty for a branch that has very much been pushed. Reading it would
  /// label such a row 「local」 -- 「還沒 push 過」 -- while its remote copy
  /// sits right there, and would then never clear, contradicting the spec's
  /// own 「Push 後 badge 自動消失」.
  ///
  /// Defaults to empty, meaning "the caller knows of no remote side". The
  /// sidebar passes the empty string explicitly for a remote-only row: such
  /// a row's `shortName` has had its `<remote>/` prefix stripped, so asking
  /// the index about it would match the row against *itself*.
  final String remoteCounterpart;

  /// [RefInfo.isGone] (git already reports `[gone]`, i.e. the ref is
  /// already pruned locally) or [isGonePending] (the dry run says it will
  /// be). Every gone-shaped rendering decision below reads this rather than
  /// `ref.isGone`, so a row stays marked continuously across a real prune as
  /// the truth hands over from one source to the other.
  bool get _gone => ref.isGone || isGonePending;

  /// BRANCH_STATES row 3, 「Local only（無 upstream）」: a local branch with
  /// no remote side at all. Mutually exclusive with [_gone] (which means it
  /// *had* one) and with a remote-only row (which is nothing but one).
  bool get _localOnly =>
      !_isRemoteOnly && !_gone && remoteCounterpart.isEmpty && !_isTag;

  /// What to print instead of `ref.shortName`.
  ///
  /// P02 item 12: a branch inside a folder shows only its last segment,
  /// because the folder row above already carries the prefix. Null prints
  /// the ref's own name. Rendering only -- the a11y label below, the filter
  /// and every comparison stay on the full slash-separated name.
  final String? displayName;

  /// Reports a modifier-carrying click for spec page 13's multi-select.
  ///
  /// **Only [SelectionGesture.toggle] and [SelectionGesture.range] reach
  /// here.** A plain click on a local branch row stays what it has always
  /// been in this app -- a checkout -- rather than becoming "select only
  /// this". `MULTIKEYS`' 單擊 row is written for lists generally and the
  /// spec says nothing about the branch tree specifically, so changing the
  /// sidebar's primary interaction on that basis would be a guess with a
  /// large blast radius. History's commit list, which had no competing
  /// single-click meaning, follows `MULTIKEYS` exactly.
  final void Function(SelectionGesture gesture)? onSelect;

  /// Spec page 13's right-click rule for a multi-selection: 「右鍵點在**已
  /// 選中**的項目上不改變 selection，選單標題顯示數量；點在**未選中**的項
  /// 目上先改為只選它、再開選單」.
  ///
  /// Both halves live here rather than in the panel because this widget owns
  /// `onSecondaryTapDown`. [multiSelectMenuBuilder] is non-null only when
  /// this row is *inside* a selection of more than one -- then it replaces
  /// the per-row menu wholesale and [multiSelectMenuTitle] becomes the
  /// menu's header. Otherwise [onCollapseSelectionToThis] runs first, so the
  /// per-row menu that follows can never act on a selection the user can no
  /// longer see.
  final List<GbmMenuItem> Function()? multiSelectMenuBuilder;
  final String? multiSelectMenuTitle;
  final VoidCallback? onCollapseSelectionToThis;
  final VoidCallback? onRename;
  final VoidCallback? onDelete;

  /// Right-click-only actions (design's `ctxItemsFor('branch')`) beyond
  /// what the `more_vert` fallback menu already offers -- see this class's
  /// `onSecondaryTapDown` wiring below.
  final VoidCallback? onNewBranchFromHere;
  final VoidCallback? onMerge;

  /// 05-B's "Rebase current onto here" -- replays the current branch on top
  /// of this one. Opens the shared rebase-onto dialog pre-filled with this
  /// branch (see RoutePaths.rebaseOntoDialogFor's `target`), rather than a
  /// new per-branch dialog.
  final VoidCallback? onRebaseOntoHere;

  /// 05-C actions -- see [_buildMenuItems]'s branch on
  /// `ref.kind == RefKind.remoteBranch`. Both are wired only for a
  /// remote-only row; a gone *local* branch now takes 05-B like any other
  /// local branch, so neither reaches it.
  ///
  /// There is no `onPruneRef`. It was wired for both row shapes and is gone
  /// along with the menu item -- see [_buildRemoteOnlyMenuItems].
  final VoidCallback? onDeleteOnRemote;
  final VoidCallback? onFetchRef;

  /// 05-D actions -- see [_buildMenuItems]'s branch on
  /// `ref.kind == RefKind.tag`. [onPushTag] is nullable; see
  /// tag_menu_items.dart's `onPush` doc comment for why (no single
  /// unambiguous remote to push to).
  final VoidCallback? onPushTag;

  /// 05-B's and 05-D's "Compare with…" -- opens a Compare tab with this ref
  /// on the left, leaving the right side to the Compare page's own ref
  /// picker. Same mechanism `_compareStash`/`_compareTag` already use; no
  /// per-branch compare dialog is involved.
  final VoidCallback? onCompareRef;
  final VoidCallback? onDeleteTag;

  /// Whether [ref] is a "remote-only" leaf -- see
  /// `branch_tree_builder.dart`'s `mergeLocalAndRemoteBranches` doc comment
  /// -- rather than a real local branch.
  bool get _isRemoteOnly => ref.kind == RefKind.remoteBranch;

  bool get _isTag => ref.kind == RefKind.tag;

  /// Width of the trailing actions slot. Fixed so the ⋯ buttons form one
  /// straight column down the sidebar regardless of a row's folder depth,
  /// name length, or tracking badge.
  /// Whether this branch is in the History graph's branch list.
  final bool inGraph;

  /// Puts the branch in, or takes it out of, the graph list. Null for rows
  /// that are not branches (tags), which then get no button at all.
  final VoidCallback? onToggleGraph;

  static const double _kActionsSlotWidth = 32;

  @override
  Widget build(BuildContext context) {
    final GbmColors colors = context.gbmColors;
    final RefChipColors chip = refChipColorsFor(
      colors,
      ref.kind,
      isCurrent: ref.isHead,
    );

    final StringBuffer label = StringBuffer(ref.shortName);
    if (ref.isHead) label.write(', current branch');
    if (_gone) {
      label.write(', upstream gone');
    } else if (_isRemoteOnly) {
      label.write(
        ', remote only, double-click to checkout as new local branch',
      );
    } else if (ref.hasTrackingInfo && (ref.ahead > 0 || ref.behind > 0)) {
      if (ref.ahead > 0) label.write(', ${ref.ahead} ahead');
      if (ref.behind > 0) label.write(', ${ref.behind} behind');
    } else if (_localOnly) {
      label.write(', local only');
    }

    // BRANCH_STATES table: gone -> cloud-off + warning; remote-only ->
    // cloud + tertiary (dimmed via the Opacity wrap below); everything else
    // keeps the existing git-branch + chip-derived color.
    final String iconName = _gone
        ? 'cloud-off'
        : (_isRemoteOnly ? 'cloud' : 'git-branch');
    final Color iconColor = _gone
        ? colors.warning
        : _isRemoteOnly
        ? colors.textTertiary
        : (chip.text == colors.textOnAccent ? colors.accent : chip.text);

    final Widget row = Row(
      children: <Widget>[
        LucideIcon(iconName, size: 13, color: iconColor),
        const SizedBox(width: GbmSpacing.space2),
        // 4:1 against the tracking label below. The label used to be a
        // plain non-flex Text: RenderFlex sizes non-flex children first,
        // so "up 1234 down 5678" took whatever it wanted and left the name
        // whatever remained -- which at the sidebar's 180px minimum, with
        // a few levels of folder indent in front, is close to nothing. The
        // name is what the row is for and it has no icon or tooltip
        // standing in for it, so it is the half that keeps the space.
        Expanded(
          flex: 4,
          child: Text(
            displayName ?? ref.shortName,
            style: TextStyle(
              fontSize: GbmTypography.textSm,
              fontWeight: ref.isHead
                  ? GbmTypography.weightSemibold
                  : GbmTypography.weightRegular,
              color: colors.textPrimary,
              // Spec page 02 stage 1: 「該列轉半透明、名稱加刪除線」.
              decoration: _gone ? TextDecoration.lineThrough : null,
              decorationColor: colors.textPrimary,
            ),
            overflow: TextOverflow.ellipsis,
          ),
        ),
        if (_gone)
          Flexible(
            child: Text(
              'gone',
              style: TextStyle(
                fontSize: GbmTypography.textXs,
                color: colors.danger,
              ),
              overflow: TextOverflow.ellipsis,
              maxLines: 1,
            ),
          )
        else if (ref.hasTrackingInfo && (ref.ahead > 0 || ref.behind > 0))
          Flexible(
            child: Text(
              '${ref.ahead > 0 ? '↑${ref.ahead}' : ''}${ref.behind > 0 ? ' ↓${ref.behind}' : ''}',
              style: TextStyle(
                fontSize: GbmTypography.textXs,
                color: colors.textTertiary,
              ),
              overflow: TextOverflow.ellipsis,
              maxLines: 1,
            ),
          )
        // BRANCH_STATES row 3. Text, not an icon, and the spec says why:
        // 「badge 用文字而非圖示，避免與 ahead 混淆」 -- an arrow here would
        // read as an ahead count of nothing.
        else if (_localOnly)
          Flexible(
            child: Text(
              'local',
              style: TextStyle(
                fontSize: GbmTypography.textXs,
                color: colors.textTertiary,
              ),
              overflow: TextOverflow.ellipsis,
              maxLines: 1,
            ),
          ),
      ],
    );

    // The body selects; the actions button does not. Wrapping the whole row
    // instead would mean opening a row's ⋯ menu also selected it, which pops
    // the "N selected" action bar out of nowhere and shifts every row down --
    // a menu should not mutate the selection it is about to act on.
    final Widget rowWithActions = Row(
      children: <Widget>[
        Expanded(
          child: Listener(
            // MULTIKEYS: 「單擊 ＝ 只選這一項，anchor 移到這一項」. Plain,
            // Ctrl/Cmd and Shift clicks all arrive here.
            //
            // On pointer-down rather than through GbmRow.onTap because an
            // InkWell carrying both onTap and onDoubleTap makes Flutter's
            // gesture arena withhold the tap for kDoubleTapTimeout (~300ms).
            // The row would then highlight a third of a second after the
            // click, on the sidebar's most-used interaction. Desktop file
            // lists select on the first press and open on the second; a
            // Listener expresses that because it never enters the arena.
            // Ancestors stay on the hit-test path, so GbmRow still sees the
            // double tap.
            //
            // Not a second source of truth: select and checkout are two
            // different actions on two different triggers. The second press
            // of a double-click re-selects the row it is already on, which
            // is idempotent.
            behavior: HitTestBehavior.opaque,
            onPointerDown: onSelect == null
                ? null
                : (PointerDownEvent event) {
                    if (event.buttons != kPrimaryButton) return;
                    onSelect!(currentSelectionGesture());
                  },
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              // BRANCH_STATES: 「點兩下即 checkout」. HEAD is already checked
              // out and spec page 07 forbids moving HEAD mid-sequencer, so
              // both are inert rather than ignored on arrival.
              onDoubleTap: ref.isHead || conflictActive ? null : onCheckout,
              child: row,
            ),
          ),
        ),
        // The graph button (sidebar-graph-branch-filter-spec.html R2, G1, G2,
        // I1, I2): a sibling of the body like ⋯, so clicking it never selects
        // the row. Its slot is kept while it is hidden, so hovering a row
        // does not shift its badge.
        if (onToggleGraph != null)
          _GraphToggle(inGraph: inGraph, onPressed: onToggleGraph!),
        // Every row kind's _buildMenuItems() returns a non-empty list, so
        // every row gets the button -- and it lives in a fixed-width slot so
        // the column is straight by construction rather than by luck.
        //
        // It used to appear only when one of four specific branch callbacks
        // was set, which a tag row never has: the TAGS section had a hole in
        // the column, and a tag's own 05-D menu had no visible entry point at
        // all. The folder indent is EdgeInsets.only(left:), so nothing else
        // can move this edge.
        SizedBox(
          width: _kActionsSlotWidth,
          child: Builder(
            builder: (buttonContext) => IconButton(
              tooltip: 'Branch actions',
              icon: Icon(Icons.more_vert, size: 16, color: colors.textTertiary),
              iconSize: 16,
              constraints: const BoxConstraints(
                minWidth: _kActionsSlotWidth,
                minHeight: _kActionsSlotWidth,
              ),
              padding: EdgeInsets.zero,
              onPressed: () {
                final RenderBox renderBox =
                    buttonContext.findRenderObject()! as RenderBox;
                final Offset globalPos = renderBox.localToGlobal(Offset.zero);
                showGbmContextMenu(buttonContext, globalPos, _buildMenuItems());
              },
            ),
          ),
        ),
      ],
    );

    final Widget maybeTooltip = _gone && ref.upstream.isNotEmpty
        ? Tooltip(
            message: 'Upstream gone: ${ref.upstream}',
            child: rowWithActions,
          )
        : rowWithActions;

    // Spec's BRANCH_STATES: remote-only rows render at .62 opacity --
    // "本機還沒有這條分支" (the local machine doesn't have this branch yet).
    // Spec page 02 stage 1 dims a gone row for a different reason ("this no
    // longer exists on the remote"); the strikethrough on the name is what
    // tells the two apart, since a remote-only row can be either.
    //
    // Wraps the *content* only. It used to sit inside the row's own
    // Container, which dimmed the selected background along with it -- so a
    // dimmed row also got dimmed hover and selection feedback, i.e. the
    // states the user needs most on the rows that are hardest to read.
    // Remote-only rows only. A gone row used to be dimmed too, and that was
    // over-reading the spec: BRANCH_TREE's mock marks `dim: true` on its two
    // `state: 'remote'` entries and on neither of the others, including the
    // `state: 'gone'` one. The two states mean different things -- 「本機還
    // 沒有這條分支」 versus 「本機還在、遠端沒了」 -- and only the first is
    // a row you do not have. Dimming the second made the row the user most
    // needs to act on the hardest one to read. The strikethrough on the name
    // and the cloud-off icon carry gone; a remote-only row that is *also*
    // gone keeps the dim, because it is still a row the machine does not
    // have (that state is transient -- see the automatic post-fetch prune --
    // but it is drawn while it lasts, and if the prune fails it persists).
    final Widget maybeDim = _isRemoteOnly
        ? Opacity(opacity: 0.62, child: maybeTooltip)
        : maybeTooltip;

    return _RowHoverRegion(
      child: Semantics(
        button: !ref.isHead,
        label: label.toString(),
        child: GbmRow(
          height: GbmSpacing.rowHeightCompact,
          padding: const EdgeInsets.symmetric(horizontal: GbmSpacing.space2),
          // Two rows share one background token by design. BRANCH_STATES draws
          // 目前分支 as 「整列以 selected 底色標示」 and a bulk-selected row uses
          // the same surface; the bold name is what still tells HEAD apart.
          //
          // Before this, `selected` had exactly one consumer in the whole
          // widget -- the checkbox's `value:` -- so a selected row was
          // otherwise indistinguishable from an idle one.
          selected: ref.isHead || selected,
          onSecondaryTapDown: (details) => _openContextMenu(context, details),
          // No primary tap callback on purpose. A DoubleTapGestureRecognizer
          // anywhere on the row's ancestor path holds the gesture arena open
          // for kDoubleTapTimeout, which would make every press of the trailing
          // ⋯ button wait ~300ms for its own menu. Both primary gestures live
          // on the row *body* below instead, where the button is a sibling
          // rather than a descendant and competes with nothing.
          //
          // Hover survives this: InkResponse.isWidgetEnabled is
          // `_primaryButtonEnabled || _secondaryButtonEnabled`, and
          // onSecondaryTapDown satisfies the second half.
          child: maybeDim,
        ),
      ),
    );
  }

  /// 05-C (remote-only branch), scoped to what this app already has a real
  /// destination for. "Fetch this branch" is wired to [onFetchRef] --
  /// `gbm_remote_fetch()` gained an optional per-ref list, so this fetches
  /// just this one ref rather than approximating with a whole-remote fetch.
  ///
  /// **"Prune this ref" is deliberately gone from this menu**, and so is the
  /// whole 「gone 的列只留 Prune 與 Copy，其餘停用」 variant that used to sit
  /// beside it. That is a user ruling, not a spec reading: prune is an
  /// implementation detail of git's remote-tracking refs and 對使用者來說太難
  /// 使用，so it happens in the background (a stale ref with no local branch
  /// is cleaned up after a fetch) with `Remote → Prune remote branches` left
  /// as the manual fallback. Do not restore it here on 05-C's authority --
  /// the spec row is still what it was; what changed is that it is overruled.
  List<GbmMenuItem> _buildRemoteOnlyMenuItems() {
    return <GbmMenuItem>[
      GbmMenuItem(
        label: 'Checkout as new local…',
        icon: Icons.call_split,
        onTap: conflictActive ? null : onCheckout,
      ),
      GbmMenuItem(
        label: 'Fetch this branch',
        icon: Icons.cloud_download_outlined,
        enabled: onFetchRef != null,
        onTap: onFetchRef,
      ),
      // G6, on the top level: five items leave room under the 8 cap
      // (使用者裁定 2026-12-03:「直接放最上層」).
      graphToggleMenuItem(inGraph: inGraph, onToggle: onToggleGraph),
      GbmMenuItem(
        label: 'Copy branch name',
        icon: Icons.copy,
        onTap: () => Clipboard.setData(ClipboardData(text: ref.shortName)),
      ),
      if (onDeleteOnRemote != null) ...<GbmMenuItem>[
        const GbmMenuItem.separator(),
        GbmMenuItem(
          label: 'Delete remote branch…',
          icon: Icons.delete_outline,
          danger: true,
          // The branch is already gone from the server, so the delete is a
          // `git push --delete` that can only be refused. This row is what
          // the user sees while auto-prune is in flight, or after it failed.
          // Disabled with the reason attached rather than hidden -- 隱藏會讓
          // 人以為功能不存在 -- and `enabled: false` alone is only a visual
          // signal, so onTap goes null with it.
          enabled: !_gone,
          tooltip: _gone
              ? 'Already gone on the remote — nothing left to delete.'
              : null,
          onTap: _gone ? null : onDeleteOnRemote,
        ),
      ],
    ];
  }

  /// Dispatches to whichever of the three page-05 groups this row is: 05-D
  /// for a tag, 05-C for a remote-only row, and 05-B for **every** local
  /// branch (the fall-through, built by [localBranchMenuItems]).
  ///
  /// A gone row used to take a fourth branch here -- 05-C's disabled subset.
  /// It no longer does, and that is the user's own ruling: 「the local have
  /// branch should have 05-b not 05-c」. A branch whose upstream vanished is
  /// still a local branch that can be checked out, merged, renamed, compared
  /// and **deleted**; giving it the remote row's menu left the user looking
  /// at a branch they could see but not act on.
  List<GbmMenuItem> _buildMenuItems() {
    if (_isTag) {
      return tagMenuItems(
        tagName: ref.shortName,
        onCheckoutDetached: conflictActive ? null : onCheckout,
        onPush: onPushTag,
        // Always wired by SidebarPanel for a tag row -- unlike onPushTag,
        // neither has a "sometimes genuinely unavailable" case (see
        // tag_menu_items.dart's doc comment).
        onCompare: onCompareRef!,
        onDelete: onDeleteTag!,
      );
    }
    if (_isRemoteOnly) {
      return _buildRemoteOnlyMenuItems();
    }
    return localBranchMenuItems(
      branchName: ref.shortName,
      isCurrent: ref.isHead,
      conflictActive: conflictActive,
      onCheckout: onCheckout,
      onNewBranchFromHere: onNewBranchFromHere,
      onRename: onRename,
      onMerge: onMerge,
      onRebaseOntoHere: onRebaseOntoHere,
      onCompare: onCompareRef,
      onDelete: onDelete,
      inGraph: inGraph,
      onToggleGraph: onToggleGraph,
    );
  }

  void _openContextMenu(BuildContext context, TapDownDetails details) {
    final List<GbmMenuItem> Function()? multi = multiSelectMenuBuilder;
    if (multi != null) {
      showGbmContextMenu(
        context,
        details.globalPosition,
        multi(),
        title: multiSelectMenuTitle,
      );
      return;
    }
    onCollapseSelectionToThis?.call();
    showGbmContextMenu(context, details.globalPosition, _buildMenuItems());
  }
}

/// Tracks whether the pointer is over the whole row (padding included), for
/// the graph button that only shows on row hover (spec G2).
class _RowHoverRegion extends StatefulWidget {
  const _RowHoverRegion({required this.child});

  final Widget child;

  static ValueListenable<bool>? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_RowHoverScope>()?.hovered;

  @override
  State<_RowHoverRegion> createState() => _RowHoverRegionState();
}

class _RowHoverRegionState extends State<_RowHoverRegion> {
  final ValueNotifier<bool> _hovered = ValueNotifier<bool>(false);

  @override
  void dispose() {
    _hovered.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => _hovered.value = true,
    onExit: (_) => _hovered.value = false,
    child: _RowHoverScope(hovered: _hovered, child: widget.child),
  );
}

class _RowHoverScope extends InheritedWidget {
  const _RowHoverScope({required this.hovered, required super.child});

  final ValueListenable<bool> hovered;

  @override
  bool updateShouldNotify(_RowHoverScope old) => old.hovered != hovered;
}

/// The row's graph button: `git-commit-horizontal` 13 in a 22x22,
/// radius-4 `.gbm-iconbtn`, `textTertiary` at rest (spec G1, I1). Shown on
/// row hover, and always while the branch is listed, in `.active` colours
/// (G2). Hidden, it keeps its slot but neither paints nor takes clicks.
class _GraphToggle extends StatelessWidget {
  const _GraphToggle({required this.inGraph, required this.onPressed});

  final bool inGraph;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final ValueListenable<bool> hovered =
        _RowHoverRegion.of(context) ?? ValueNotifier<bool>(false);
    return ValueListenableBuilder<bool>(
      valueListenable: hovered,
      builder: (BuildContext context, bool isHovered, Widget? child) =>
          Visibility(
            visible: inGraph || isHovered,
            maintainSize: true,
            maintainAnimation: true,
            maintainState: true,
            child: child!,
          ),
      child: GbmIconButton(
        dimension: 22,
        radius: GbmSpacing.radiusSm,
        idleIconColor: context.gbmColors.textTertiary,
        active: inGraph,
        tooltip: inGraph ? 'Remove from graph' : 'Show in graph',
        icon: const LucideIcon('git-commit-horizontal', size: 13),
        onPressed: onPressed,
      ),
    );
  }
}
