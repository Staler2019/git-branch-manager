/// Context menu specifications for all 11 context menu targets in the app.
///
/// Each group defines the exact structure, label text, and ordering of items
/// for a specific context (right-click target). Separators are not modeled
/// explicitly in the data: they are automatically inserted before any danger
/// item at render time (the "danger item is always preceded by separator"
/// invariant is enforced by menu validation in gbm_menu.dart).
///
/// Format: each group lists its top-level items in order. For groups with
/// submenus (05-E: "More actions", 05-K: "More actions"), the submenu's
/// children are listed under that item. No item may contain a nested submenu.
///
/// Danger items (marked with `isDanger: true`) must be the last top-level
/// item in their group. Non-submenu-trigger items may have an `enabled` field
/// (a compile-time predicate) for runtime filtering by the caller.
library;

enum GbmContextMenuTarget {
  /// Right-click a repository row in the repo-switcher popover (not yet wired).
  repository, // 05-A
  /// Right-click a local branch row in the sidebar.
  localBranch, // 05-B
  /// Right-click a remote-only branch row in the sidebar. Wired via
  /// `branch_tree_item.dart`'s `_buildMenuItems()`.
  ///
  /// The name still says "OrGone" and the target no longer covers a gone
  /// row: a gone *local* branch takes 05-B, by the user's ruling. The enum
  /// value is left alone because it is the parity test's key and renaming it
  /// would churn every call site for a comment's worth of clarity -- this is
  /// that comment.
  remoteOnlyOrGoneBranch, // 05-C
  /// Right-click a branch folder row (e.g., feature/, bugfix/) in the sidebar.
  /// Not yet wired.
  branchFolder, // 05-J
  /// Right-click a tag row in the sidebar TAGS section (not yet wired).
  tag, // 05-D
  /// Right-click a commit row in the history graph.
  /// Not yet wired. Has a submenu ("More actions").
  commit, // 05-E
  /// Right-click a file row in the working-copy panel.
  workingCopyFile, // 05-F
  /// Right-click a file row inside a historical commit's Changed Files panel.
  /// Not yet wired. Has a submenu ("More actions").
  historyCommitFile, // 05-K
  /// Right-click a line or line selection inside a diff pane.
  /// Not yet wired. First item's label becomes "Stage N lines" when multiple
  /// lines are drag-selected (not yet implemented).
  diffLine, // 05-G
  /// Right-click a stash entry in the sidebar STASH section (not yet wired).
  stashEntry, // 05-H
  /// Right-click a conflict hunk inside the conflict-resolution window.
  /// Not yet wired.
  conflictHunk, // 05-I
}

/// Describes a single item in a context menu: label, danger flag, and
/// (optionally for submenus) children list.
///
/// Separators are NOT modeled here: the render-time code infers them from
/// the "danger item must be last and have a separator before it" invariant.
class GbmContextMenuItemSpec {
  const GbmContextMenuItemSpec({
    required this.label,
    this.isDanger = false,
    this.isSubmenuTrigger = false,
    this.children = const <GbmContextMenuItemSpec>[],
    this.enabled,
  });

  /// Human-readable label for this menu item.
  final String label;

  /// True if this item is a danger action (delete/discard/etc.).
  /// If true, this must be the last non-submenu-trigger item in its group.
  final bool isDanger;

  /// True if this item triggers a submenu flyout with [children] on hover/tap.
  /// Only one level of nesting is allowed; children may not themselves have
  /// `isSubmenuTrigger: true`.
  final bool isSubmenuTrigger;

  /// Child items for submenu triggers. Only non-empty when
  /// [isSubmenuTrigger] is true.
  final List<GbmContextMenuItemSpec> children;

  /// Optional compile-time predicate for runtime filtering. The caller
  /// evaluates this at render time to disable/hide items based on state.
  /// For example, 05-C (remote-only branch) uses this to disable most items
  /// when the branch is "gone" rather than "remote-only".
  /// If null, the item is always enabled.
  final bool Function()? enabled;
}

/// Describes the structure of one context menu group.
class GbmContextMenuGroupSpec {
  const GbmContextMenuGroupSpec({
    required this.id,
    required this.target,
    required this.title,
    required this.items,
  });

  /// Spec group ID, e.g. '05-A', '05-B', etc.
  final String id;

  /// The target this menu is for (one of [GbmContextMenuTarget] enum).
  final GbmContextMenuTarget target;

  /// Human-readable title for this context menu, e.g. "Local branch".
  final String title;

  /// Top-level menu items in order. Separators are NOT included in this list;
  /// they are inferred at render time. Danger items must be last.
  final List<GbmContextMenuItemSpec> items;
}

// ============================================================================
// All 11 Context Menu Groups (in spec order 05-A through 05-I)
// ============================================================================

/// 05-A: Repository (right-click a row in the switcher popover -- EXISTS,
/// see `RepoSwitcherRow._openContextMenu`; fetch/pull/push are left off
/// there, since a repository in that list has no open session to act on)
/// 7 top-level items.
const GbmContextMenuGroupSpec _repo = GbmContextMenuGroupSpec(
  id: '05-A',
  target: GbmContextMenuTarget.repository,
  title: 'Repository',
  items: <GbmContextMenuItemSpec>[
    GbmContextMenuItemSpec(label: 'Open in file manager'),
    GbmContextMenuItemSpec(label: 'Open in terminal'),
    GbmContextMenuItemSpec(label: 'Fetch'),
    GbmContextMenuItemSpec(label: 'Pull'),
    GbmContextMenuItemSpec(label: 'Push'),
    GbmContextMenuItemSpec(label: 'Settings…'),
    GbmContextMenuItemSpec(label: 'Remove from list', isDanger: true),
  ],
);

/// 05-B: Local branch (right-click branch row in sidebar -- EXISTS)
/// 8 top-level items (at ceiling). ~~No submenu.~~ One `More actions`
/// submenu since the graph branch filter: G6 wanted `Show in graph` on this
/// menu and it was already at 8, so per the spec's own 「要塞第 9 項時，作法是
/// 把同族動作收成一個 flyout」 `Copy branch name` moved under it with
/// `Show in graph` (使用者裁定 2026-12-03:「show in graph 這個放進more內」).
/// The listed row reads `Remove from graph` there instead.
const GbmContextMenuGroupSpec _localBranch = GbmContextMenuGroupSpec(
  id: '05-B',
  target: GbmContextMenuTarget.localBranch,
  title: 'Local branch',
  items: <GbmContextMenuItemSpec>[
    GbmContextMenuItemSpec(label: 'Checkout'),
    GbmContextMenuItemSpec(label: 'New branch from here…'),
    GbmContextMenuItemSpec(label: 'Rename…'),
    GbmContextMenuItemSpec(label: 'Merge into current'),
    GbmContextMenuItemSpec(label: 'Rebase current onto here'),
    GbmContextMenuItemSpec(label: 'Compare with…'),
    GbmContextMenuItemSpec(
      label: 'More actions',
      isSubmenuTrigger: true,
      children: <GbmContextMenuItemSpec>[
        GbmContextMenuItemSpec(label: 'Copy branch name'),
        GbmContextMenuItemSpec(label: 'Show in graph'),
      ],
    ),
    GbmContextMenuItemSpec(label: 'Delete branch…', isDanger: true),
  ],
);

/// 05-C: Remote-only branch (right-click a cloud row -- EXISTS,
/// `BranchTreeItem._buildRemoteOnlyMenuItems`)
/// ~~4~~ 5 top-level items: `Show in graph` (G6) sits on the top level here,
/// with room to spare under the 8 cap (使用者裁定 2026-12-03:「直接放最上層」).
///
/// **Two user-ratified deviations from the spec's own 05-C, both deliberate
/// and neither to be "fixed" back on the spec's authority:**
///
/// 1. The spec lists a fifth item, "Prune this ref", and a note scoping a
///    *gone* row to 「只留 Prune 與 Copy，其餘停用」. Prune is an
///    implementation detail of git's remote-tracking refs and the user ruled
///    it must never appear in a menu -- 「delete 不要讓使用者知道 prune，
///    背景做掉」. A stale ref with no local branch is cleaned up
///    automatically after a fetch, and `Remote → Prune remote branches`
///    remains as the manual fallback.
/// 2. This group no longer applies to a gone row at all. 「the local have
///    branch should have 05-b not 05-c」: a branch whose upstream vanished is
///    still a local branch, and it keeps the full 05-B menu.
///
/// "Delete on remote…" is spelled "Delete remote branch…" so the row's one
/// destructive action says what it deletes -- with prune gone, it is the only
/// delete on this menu and 「仍叫 delete remote branch」 was the user's word
/// for it.
const GbmContextMenuGroupSpec _remoteOnlyBranch = GbmContextMenuGroupSpec(
  id: '05-C',
  target: GbmContextMenuTarget.remoteOnlyOrGoneBranch,
  title: 'Remote-only branch',
  items: <GbmContextMenuItemSpec>[
    GbmContextMenuItemSpec(label: 'Checkout as new local…'),
    GbmContextMenuItemSpec(label: 'Fetch this branch'),
    GbmContextMenuItemSpec(label: 'Show in graph'),
    GbmContextMenuItemSpec(label: 'Copy branch name'),
    GbmContextMenuItemSpec(label: 'Delete remote branch…', isDanger: true),
  ],
);

/// 05-J: Branch folder (right-click folder row like feature/ -- not yet wired)
/// ~~4~~ 3 top-level items. `Delete merged branches…` was removed from spec
/// and code (P16 REVISIONS, 使用者裁定 2026-10-21): its ellipsis promised a
/// dialog that never existed, and it sent `git branch -d` for the folder.
const GbmContextMenuGroupSpec _branchFolder = GbmContextMenuGroupSpec(
  id: '05-J',
  target: GbmContextMenuTarget.branchFolder,
  title: 'Branch folder',
  items: <GbmContextMenuItemSpec>[
    GbmContextMenuItemSpec(label: 'Expand all / Collapse all'),
    GbmContextMenuItemSpec(label: 'Fetch branches in folder'),
    GbmContextMenuItemSpec(label: 'Copy folder prefix'),
  ],
);

/// 05-D: Tag (right-click TAGS-section item -- not yet wired)
/// 5 top-level items.
const GbmContextMenuGroupSpec _tag = GbmContextMenuGroupSpec(
  id: '05-D',
  target: GbmContextMenuTarget.tag,
  title: 'Tag',
  items: <GbmContextMenuItemSpec>[
    GbmContextMenuItemSpec(label: 'Checkout tag (detached)'),
    GbmContextMenuItemSpec(label: 'Push tag'),
    GbmContextMenuItemSpec(label: 'Compare with…'),
    GbmContextMenuItemSpec(label: 'Copy tag name'),
    GbmContextMenuItemSpec(label: 'Delete tag…', isDanger: true),
  ],
);

/// 05-E: Commit (right-click history commit row -- not yet wired)
/// 7 top-level items, no danger at top level. Has a submenu ("More actions").
const GbmContextMenuGroupSpec _commit = GbmContextMenuGroupSpec(
  id: '05-E',
  target: GbmContextMenuTarget.commit,
  title: 'Commit',
  items: <GbmContextMenuItemSpec>[
    GbmContextMenuItemSpec(label: 'Checkout this commit'),
    GbmContextMenuItemSpec(label: 'Merge into current'),
    GbmContextMenuItemSpec(label: 'Cherry-pick'),
    GbmContextMenuItemSpec(label: 'Create branch here…'),
    GbmContextMenuItemSpec(label: 'Compare with…'),
    GbmContextMenuItemSpec(label: 'Copy SHA'),
    GbmContextMenuItemSpec(
      label: 'More actions',
      isSubmenuTrigger: true,
      children: <GbmContextMenuItemSpec>[
        GbmContextMenuItemSpec(label: 'Rebase onto here'),
        GbmContextMenuItemSpec(label: 'Reset branch to here…'),
        GbmContextMenuItemSpec(label: 'Revert commit'),
        GbmContextMenuItemSpec(label: 'Export as patch…'),
        GbmContextMenuItemSpec(label: 'Compare with working copy'),
      ],
    ),
  ],
);

/// 05-F: File (staged / unstaged) in working copy (right-click file row -- EXISTS)
/// 7 top-level items, one of them a submenu. This defines the singular form;
/// the render site (`working_copy_file_menu_items.dart`) pluralizes Stage and
/// Discard with a count when a multi-selection is right-clicked, per spec's
/// own mock ("Stage 3 files" / "Discard changes in 3 files…"), while leaving
/// Open file and Show in file manager singular exactly as that mock does.
///
/// The `History` flyout comes from spec page 14, whose rule 3 prescribes it
/// as the remedy for the 8-item cap ("要塞第 9 項時，作法是把同族動作收成一個
/// flyout（如 History ▸），不是把項目擠掉") and whose `FILECTXSUB` table names
/// the three children. Page 14's `FILECTX` table also shows `Open diff` and
/// `Ignore ▸` and renames `Show in file manager` -- those are *not* adopted,
/// because that table and page 05's own list are two unreconciled versions of
/// this menu (issue #88) and only the flyout is called for by page 14's prose.
const GbmContextMenuGroupSpec _workingCopyFile = GbmContextMenuGroupSpec(
  id: '05-F',
  target: GbmContextMenuTarget.workingCopyFile,
  title: 'File (staged / unstaged)',
  items: <GbmContextMenuItemSpec>[
    GbmContextMenuItemSpec(label: 'Stage'),
    GbmContextMenuItemSpec(label: 'Open file'),
    GbmContextMenuItemSpec(label: 'Show in file manager'),
    GbmContextMenuItemSpec(label: 'Open terminal here'),
    GbmContextMenuItemSpec(label: 'Copy path'),
    GbmContextMenuItemSpec(
      label: 'History',
      isSubmenuTrigger: true,
      children: <GbmContextMenuItemSpec>[
        GbmContextMenuItemSpec(label: 'File history…'),
        GbmContextMenuItemSpec(label: 'Blame…'),
        GbmContextMenuItemSpec(label: 'Line history…'),
      ],
    ),
    GbmContextMenuItemSpec(label: 'Discard changes…', isDanger: true),
  ],
);

/// 05-K: Commit file (inside History Changed Files panel -- EXISTS)
/// 8 top-level items (at ceiling), no danger at top level. Has a submenu
/// ("More actions").
///
/// Rendered by `changed_files_panel.dart`'s `_buildMenuItems`, and checked
/// against this catalog with no `skip` by
/// `test/features/context_menus/context_menu_parity_test.dart`. Note this
/// list carries four submenu children where spec's own 05-K block has five
/// -- "Restore file to before this state" is missing here. That predates the
/// Tier 4 work and was left alone deliberately: this catalog is the parity
/// test's acceptance baseline, and editing it mid-fix would have redefined
/// the very thing being verified.
const GbmContextMenuGroupSpec _historyCommitFile = GbmContextMenuGroupSpec(
  id: '05-K',
  target: GbmContextMenuTarget.historyCommitFile,
  title: 'Commit file',
  items: <GbmContextMenuItemSpec>[
    GbmContextMenuItemSpec(label: 'View diff in this commit'),
    GbmContextMenuItemSpec(label: 'Compare with working copy'),
    GbmContextMenuItemSpec(label: 'Open file at this revision'),
    GbmContextMenuItemSpec(label: 'File history'),
    GbmContextMenuItemSpec(label: 'Blame at this commit'),
    GbmContextMenuItemSpec(label: 'Open terminal here'),
    GbmContextMenuItemSpec(label: 'Copy path'),
    GbmContextMenuItemSpec(
      label: 'More actions',
      isSubmenuTrigger: true,
      children: <GbmContextMenuItemSpec>[
        GbmContextMenuItemSpec(label: 'Restore file to this state'),
        GbmContextMenuItemSpec(label: 'Restore and stage'),
        GbmContextMenuItemSpec(label: 'Save this revision as…'),
        GbmContextMenuItemSpec(label: 'Export as patch…'),
      ],
    ),
  ],
);

/// 05-G: Diff line / line selection (right-click inside diff pane -- EXISTS)
/// 5 top-level items. This defines the singular form; the render site
/// (`diff/widgets/diff_line_menu_items.dart`) pluralizes the first and last
/// items with a count when multiple lines are selected, per spec's own mock
/// ("Stage 12 lines" / "Discard 12 lines…"). `Stage hunk` and `Unstage hunk`
/// are both listed here because spec lists both: the render site draws both
/// and disables whichever direction does not apply.
const GbmContextMenuGroupSpec _diffLine = GbmContextMenuGroupSpec(
  id: '05-G',
  target: GbmContextMenuTarget.diffLine,
  title: 'Diff line',
  items: <GbmContextMenuItemSpec>[
    GbmContextMenuItemSpec(label: 'Stage'),
    GbmContextMenuItemSpec(label: 'Stage hunk'),
    GbmContextMenuItemSpec(label: 'Unstage hunk'),
    GbmContextMenuItemSpec(label: 'Copy lines'),
    GbmContextMenuItemSpec(label: 'Discard…', isDanger: true),
  ],
);

/// 05-H: Stash entry (right-click stash row in sidebar, or its ⋯ button --
/// wired via `SidebarStashSection._openContextMenu`).
/// 6 top-level items.
const GbmContextMenuGroupSpec _stashEntry = GbmContextMenuGroupSpec(
  id: '05-H',
  target: GbmContextMenuTarget.stashEntry,
  title: 'Stash entry',
  items: <GbmContextMenuItemSpec>[
    GbmContextMenuItemSpec(label: 'Apply stash'),
    GbmContextMenuItemSpec(label: 'Pop stash'),
    GbmContextMenuItemSpec(label: 'Create branch from stash…'),
    GbmContextMenuItemSpec(label: 'View diff'),
    GbmContextMenuItemSpec(label: 'Compare with…'),
    GbmContextMenuItemSpec(label: 'Drop stash…', isDanger: true),
  ],
);

/// 05-I: Conflict hunk (right-click inside conflict-resolution window -- not yet wired)
/// 5 top-level items.
const GbmContextMenuGroupSpec _conflictHunk = GbmContextMenuGroupSpec(
  id: '05-I',
  target: GbmContextMenuTarget.conflictHunk,
  title: 'Conflict hunk',
  items: <GbmContextMenuItemSpec>[
    GbmContextMenuItemSpec(label: 'Take this side'),
    GbmContextMenuItemSpec(label: 'Take this line only'),
    GbmContextMenuItemSpec(label: 'Take both — this side first'),
    GbmContextMenuItemSpec(label: 'Open in external merge tool'),
    GbmContextMenuItemSpec(label: 'Discard from result', isDanger: true),
  ],
);

// ============================================================================
// Master Map: All 11 Groups
// ============================================================================

/// Complete map of all context menu groups, keyed by [GbmContextMenuTarget].
const Map<GbmContextMenuTarget, GbmContextMenuGroupSpec> gbmContextMenuGroups =
    <GbmContextMenuTarget, GbmContextMenuGroupSpec>{
      GbmContextMenuTarget.repository: _repo,
      GbmContextMenuTarget.localBranch: _localBranch,
      GbmContextMenuTarget.remoteOnlyOrGoneBranch: _remoteOnlyBranch,
      GbmContextMenuTarget.branchFolder: _branchFolder,
      GbmContextMenuTarget.tag: _tag,
      GbmContextMenuTarget.commit: _commit,
      GbmContextMenuTarget.workingCopyFile: _workingCopyFile,
      GbmContextMenuTarget.historyCommitFile: _historyCommitFile,
      GbmContextMenuTarget.diffLine: _diffLine,
      GbmContextMenuTarget.stashEntry: _stashEntry,
      GbmContextMenuTarget.conflictHunk: _conflictHunk,
    };
