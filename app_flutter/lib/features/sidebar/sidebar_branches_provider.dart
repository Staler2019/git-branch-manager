import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/models/ref_snapshot.dart';
import '../../data/repositories/branch_repository.dart';
import '../../data/repositories/repo_identity.dart';
import '../../data/repositories/sidebar_local_only_repository.dart';
import 'branch_tree_builder.dart';

/// The branches the sidebar's BRANCHES section draws from, before the text
/// query: local and remote-only merged ([mergeLocalAndRemoteBranches]), then
/// narrowed to local ones while the "Local branches only" toggle is on
/// ([localBranchesOnly], [sidebarLocalOnlyProvider]).
///
/// The single source for every reader that must agree with what is on screen
/// ([CULT-single-source-of-truth]): `SidebarPanel` builds its tree, its
/// hit/total count and its bulk selection from it, and History's
/// `historyFilterRequestProvider` decides "exactly one branch matched" from
/// it -- so a remote-only row the toggle hides can never keep the graph from
/// collapsing onto the one row the user can see.
///
/// Not every sidebar number reads it: the pending-cleanup badge counts the
/// unmerged refs on purpose (a fact about the repository, not about the
/// view).
final ProviderFamily<List<RefInfo>, RepoIdentity> sidebarBranchesProvider =
    Provider.family<List<RefInfo>, RepoIdentity>((ref, identity) {
      final RefSnapshot refs = ref.watch(repoRefsProvider(identity));
      final List<RefInfo> merged = mergeLocalAndRemoteBranches(
        refs.localBranches,
        refs.remoteBranches,
      );
      return ref.watch(sidebarLocalOnlyProvider(identity))
          ? localBranchesOnly(merged)
          : merged;
    });
