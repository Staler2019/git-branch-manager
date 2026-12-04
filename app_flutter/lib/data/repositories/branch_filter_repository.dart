import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'repo_identity.dart';

/// The sidebar's one filter box (spec P02 item 14), which filters Branches,
/// Tags and Stashes together.
///
/// Narrows the sidebar only: the History graph does not read it
/// (「search只做查詢，不做filter」, 2026-12-02; spec
/// sidebar-graph-branch-filter-spec.html R1). It used to converge the graph
/// on a single match, which is why it is a provider rather than
/// `SidebarPanel` local `State`; that also keeps the query across hiding and
/// re-showing the sidebar.
///
/// Not persisted, unlike `chromeVisibilityProvider`: a query is something the
/// user is doing now, not a setting — it dies with the app, not with the
/// repository. It is deliberately *not* autoDispose either, so it survives the
/// repository being closed and reopened within one run.
final StateProviderFamily<String, RepoIdentity> branchFilterQueryProvider =
    StateProvider.family<String, RepoIdentity>((ref, identity) => '');
