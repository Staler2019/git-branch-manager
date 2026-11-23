import 'package:flutter/widgets.dart';

import '../data/models/git_error.dart';

/// Carries WorkspaceScreen's open-only log action to its subtree, so a panel's
/// failure banner (`Open log`) opens the drawer the way the status bar's red
/// error summary does.
///
/// Open-only on purpose: `GbmActionId.viewLog` toggles, and a button meaning
/// 「show me this error」 must never close a drawer someone is reading.
class WorkspaceLogScope extends InheritedWidget {
  const WorkspaceLogScope({
    super.key,
    required this.openLogFor,
    required super.child,
  });

  /// Opens the log drawer at the line [GitError] wrote when its read failed
  /// (`RepoSessionController.logEntryFor`), or at the newest error-level line
  /// when that line is not in the log (read-failure-states-spec.html §2d).
  final void Function(GitError error) openLogFor;

  static WorkspaceLogScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<WorkspaceLogScope>();

  @override
  bool updateShouldNotify(WorkspaceLogScope oldWidget) =>
      openLogFor != oldWidget.openLogFor;
}
