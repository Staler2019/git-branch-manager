# The core library deliberately links NO Qt target. Every data-layer decision is
# testable from a plain GoogleTest binary with no QApplication, and CI enforces
# the boundary by grepping this directory for Qt includes.
add_library(gbm_core STATIC
    base/CrashFilter.cpp
    base/Error.cpp
    base/ExceptionDiagnostic.cpp
    base/FsUtil.cpp
    base/Logging.cpp
    base/PosixPipe.cpp
    base/StackGuarantee.cpp
    base/WinHandleList.cpp
    base/ThreadCheck.cpp
    base/WalkTiming.cpp

    git/AskpassHelper.cpp
    git/BlameStore.cpp
    git/CatFileBatch.cpp
    git/CommitMeta.cpp
    git/CommitMetaStore.cpp
    git/ConflictBatch.cpp
    git/ConflictMarkerParser.cpp
    git/DiffService.cpp
    git/FileHistoryStore.cpp
    git/GitCommand.cpp
    git/GitExecutable.cpp
    git/HistoryProvider.cpp
    git/OperationId.cpp
    git/OperationLogScope.cpp
    git/OperationRunner.cpp
    git/OriginalOperationMessage.cpp
    git/PreparedCommitMessage.cpp
    git/ProcessRunner.cpp
    git/RefStore.cpp
    git/ReflogStore.cpp
    git/RepoState.cpp
    git/SideBySideDiff.cpp
    git/TextTraits.cpp
    git/TransferProgress.cpp
    git/UnifiedDiffParser.cpp
    git/WorkingCopyStatus.cpp
    git/ops/BisectOps.cpp
    git/ops/BlobOps.cpp
    git/ops/BranchOps.cpp
    git/ops/CheckoutOp.cpp
    git/ops/CherryPickOps.cpp
    git/ops/CommitOps.cpp
    git/ops/CompareOps.cpp
    git/ops/ConfigOps.cpp
    git/ops/ConflictOps.cpp
    git/ops/InitCloneOps.cpp
    git/ops/LfsOps.cpp
    git/ops/MaintenanceOps.cpp
    git/ops/MergeOps.cpp
    git/ops/PatchOps.cpp
    git/ops/RebaseOps.cpp
    git/ops/RemoteOps.cpp
    git/ops/ResetOps.cpp
    git/ops/RevertOps.cpp
    git/ops/PreparedMessageOps.cpp
    git/ops/SquashMessageOps.cpp
    git/ops/StageOps.cpp
    git/ops/StashOps.cpp
    git/ops/SubmoduleOps.cpp
    git/ops/TagOps.cpp
    git/ops/UndoOps.cpp
    git/ops/WorktreeOps.cpp

    graph/GraphAsciiRenderer.cpp
    graph/GraphBuilder.cpp
    graph/GraphSnapshot.cpp

    discovery/RepoClassifier.cpp
    discovery/Scanner.cpp
    discovery/SkipRules.cpp

    cache/Database.cpp
    cache/RepoIndexDb.cpp

    workers/DelayTimer.cpp
    workers/ThreadPool.cpp
)

target_include_directories(gbm_core PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/../")

target_link_libraries(gbm_core
    PUBLIC gbm_sqlite3
    PRIVATE gbm_warnings gbm_sanitizers)

if(NOT WIN32)
    find_package(Threads REQUIRED)
    target_link_libraries(gbm_core PUBLIC Threads::Threads)
endif()

# Thread checks abort on a UI-thread violation. On in debug and test builds; off
# in release so a latent mistake degrades performance instead of killing a
# user's session mid-operation.
target_compile_definitions(gbm_core PUBLIC
    $<$<CONFIG:Debug,RelWithDebInfo>:GBM_ENABLE_THREAD_CHECKS>)

# guardedThread's fault hook (ExceptionDiagnostic.h). PUBLIC because the template
# that reads it is in the header: every TU linking gbm_core must see the same value.
# The macOS app's capi-only preset has tests on, so its dylib carries the hook, inert
# unless armed; the Windows and Linux app builds force tests off.
if(GBM_BUILD_TESTS)
    target_compile_definitions(gbm_core PUBLIC GBM_TEST_FAULT_HOOKS)
endif()
