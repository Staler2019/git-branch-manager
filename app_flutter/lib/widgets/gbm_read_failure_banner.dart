import 'package:flutter/widgets.dart';

import '../data/models/git_error.dart';
import 'gbm_banner.dart';
import 'gbm_open_log_button.dart';

/// The banner a failed read shows at the top of its pane or panel
/// (read-failure-states-spec.html, candidate A): [message] in a
/// [GbmWarningBanner] with `Open log` for [error], which opens the drawer at
/// the line that failure wrote (§2d). The message is one line, cut with `…`
/// (ruling 「併入 S3c，改成一行（建議）」): the full text is in that line.
///
/// [error] must be the object the failure stored in state, not a copy: the
/// log line is found by identity (`RepoSessionController.logEntryFor`).
class GbmReadFailureBanner extends StatelessWidget {
  const GbmReadFailureBanner({
    super.key,
    required this.message,
    required this.error,
  });

  final String message;
  final GitError error;

  @override
  Widget build(BuildContext context) => GbmWarningBanner(
    message: message,
    maxLines: 1,
    action: GbmOpenLogButton(error: error),
  );
}
