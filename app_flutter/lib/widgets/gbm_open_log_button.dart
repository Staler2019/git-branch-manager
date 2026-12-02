import 'package:flutter/widgets.dart';

import '../actions/workspace_log_scope.dart';
import '../data/models/git_error.dart';
import 'gbm_button.dart';

/// `Open log` on a panel's failure banner (read-failure-states-spec.html:
/// `.gbm-btn .gbm-btn-secondary .gbm-btn-sm`, after P07's in-banner buttons).
///
/// Calls [WorkspaceLogScope.openLogFor] with the [error] its banner draws, so
/// the drawer opens at the line that failure wrote (§2d), never View → Log's
/// toggle. Outside a workspace there is no log to open, so it draws nothing.
class GbmOpenLogButton extends StatelessWidget {
  const GbmOpenLogButton({super.key, required this.error});

  final GitError error;

  @override
  Widget build(BuildContext context) {
    final WorkspaceLogScope? scope = WorkspaceLogScope.maybeOf(context);
    if (scope == null) return const SizedBox.shrink();
    return GbmButton(
      label: 'Open log',
      size: GbmButtonSize.sm,
      onPressed: () => scope.openLogFor(error),
    );
  }
}
