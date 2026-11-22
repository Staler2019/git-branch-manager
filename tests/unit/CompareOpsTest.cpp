// Tests for CompareOps, the M6 Compare-tab query layer (spec page 12):
// merge-base, the commit lists unique to each side of a two-ref comparison,
// the changed-file summary, and a single file's full diff. Uses
// FakeProcessRunner throughout, same convention as BranchOpsTest.cpp --
// these are read-only queries, so there is no Operation subclass to drive.
#include "core/git/ops/CompareOps.h"
#include "support/FakeProcessRunner.h"

#include <algorithm>
#include <gtest/gtest.h>
#include <string>

namespace gbm {
namespace {

using testing::FakeProcessRunner;

RepoPaths testPaths() {
    return RepoPaths("/repo", "/repo/.git", "/repo/.git");
}

const std::string kMergeBaseOid(40, 'c');
const std::string kRightOnlyOid(40, 'b');

TEST(CompareStore, ThreeDotCompareReturnsMergeBaseCommitsAndFiles) {
    FakeProcessRunner runner;

    FakeProcessRunner::Response mergeBaseResponse;
    mergeBaseResponse.exitCode = 0;
    mergeBaseResponse.out = kMergeBaseOid + "\n";
    runner.whenArgsContain({"merge-base", "main", "feature"}, mergeBaseResponse);

    // The commit list is `main..feature` even for a three-dot compare: only
    // what the right side has that the left lacks (user ruling, 「不會包含我這邊
    // 多出來的commit」). The files list keeps the three-dot range.
    FakeProcessRunner::Response revListResponse;
    revListResponse.exitCode = 0;
    revListResponse.out = kRightOnlyOid + "\n";
    runner.whenArgsContain({"rev-list", "main..feature"}, revListResponse);

    FakeProcessRunner::Response statusResponse;
    statusResponse.exitCode = 0;
    statusResponse.out = std::string("M", 1) + '\0' + "src/app.cpp" + '\0' + "A" + '\0' +
                         "src/new_file.cpp" + '\0';
    runner.whenArgsContain({"diff", "--name-status", "-M", "-z", "main...feature"}, statusResponse);

    FakeProcessRunner::Response numstatResponse;
    numstatResponse.exitCode = 0;
    numstatResponse.out =
        std::string("5\t2\tsrc/app.cpp") + '\0' + "10\t0\tsrc/new_file.cpp" + '\0';
    runner.whenArgsContain({"diff", "--numstat", "-M", "-z", "main...feature"}, numstatResponse);

    CompareStore store(runner, testPaths());
    CompareRequest request;
    request.leftRef = "main";
    request.rightRef = "feature";
    request.threeDot = true;

    GitResult<CompareResult> result = store.compare(request, CancellationToken{});

    ASSERT_TRUE(result);
    EXPECT_FALSE(result->mergeBase.isNull());
    EXPECT_EQ(result->mergeBase.hex(), kMergeBaseOid);

    ASSERT_EQ(result->commits.size(), 1u);
    EXPECT_EQ(result->commits[0].hex(), kRightOnlyOid);

    ASSERT_EQ(result->files.size(), 2u);
    EXPECT_EQ(result->files[0].kind, FileChangeKind::Modified);
    EXPECT_EQ(result->files[0].newPath, "src/app.cpp");
    EXPECT_EQ(result->files[0].addedLines, 5u);
    EXPECT_EQ(result->files[0].removedLines, 2u);
    EXPECT_FALSE(result->files[0].binary);
    EXPECT_EQ(result->files[1].kind, FileChangeKind::Added);
    EXPECT_EQ(result->files[1].newPath, "src/new_file.cpp");
    EXPECT_TRUE(result->files[1].oldPath.empty());
    EXPECT_EQ(result->files[1].addedLines, 10u);
}

TEST(CompareStore, ReturnsNullMergeBaseWhenHistoriesAreUnrelated) {
    FakeProcessRunner runner;

    // git merge-base exits 1 with empty stderr when there is no common
    // ancestor -- that is the documented "no merge base" signal, not an
    // error to propagate.
    FakeProcessRunner::Response noAncestor;
    noAncestor.exitCode = 1;
    runner.whenArgsContain({"merge-base", "orphan-a", "orphan-b"}, noAncestor);

    FakeProcessRunner::Response empty;
    empty.exitCode = 0;
    runner.whenArgsContain({"rev-list", "orphan-a..orphan-b"}, empty);
    runner.whenArgsContain({"diff", "--name-status", "-M", "-z", "orphan-a...orphan-b"}, empty);
    runner.whenArgsContain({"diff", "--numstat", "-M", "-z", "orphan-a...orphan-b"}, empty);

    CompareStore store(runner, testPaths());
    CompareRequest request;
    request.leftRef = "orphan-a";
    request.rightRef = "orphan-b";

    GitResult<CompareResult> result = store.compare(request, CancellationToken{});

    ASSERT_TRUE(result);
    EXPECT_TRUE(result->mergeBase.isNull());
    EXPECT_TRUE(result->commits.empty());
    EXPECT_TRUE(result->files.empty());
}

TEST(CompareStore, CommitsAreOnlyThoseOnTheRightNewestFirst) {
    FakeProcessRunner runner;

    FakeProcessRunner::Response mergeBaseResponse;
    mergeBaseResponse.exitCode = 0;
    mergeBaseResponse.out = kMergeBaseOid + "\n";
    runner.whenArgsContain({"merge-base", "main", "feature"}, mergeBaseResponse);

    // rev-list's own order is newest first; the list is shown in that order.
    const std::string newer(40, 'd');
    const std::string older(40, 'e');
    FakeProcessRunner::Response revListResponse;
    revListResponse.exitCode = 0;
    revListResponse.out = newer + "\n" + older + "\n";
    runner.whenArgsContain({"rev-list", "main..feature"}, revListResponse);

    CompareStore store(runner, testPaths());
    CompareRequest request;
    request.leftRef = "main";
    request.rightRef = "feature";
    request.threeDot = true;

    GitResult<CompareResult> result = store.compare(request, CancellationToken{});

    ASSERT_TRUE(result);
    ASSERT_EQ(result->commits.size(), 2u);
    EXPECT_EQ(result->commits[0].hex(), newer);
    EXPECT_EQ(result->commits[1].hex(), older);

    const auto revList =
        std::find_if(runner.invocations().begin(), runner.invocations().end(), [](const auto& c) {
            return !c.args.empty() && c.args.front() == "rev-list";
        });
    ASSERT_NE(revList, runner.invocations().end());
    EXPECT_EQ(revList->args, (std::vector<std::string>{"rev-list", "main..feature"}));
}

TEST(CompareStore, CommitsOnlyInFailsWhenRevListFails) {
    FakeProcessRunner runner;
    FakeProcessRunner::Response bad;
    bad.exitCode = 128;
    bad.err = "fatal: bad revision 'nope..HEAD'\n";
    runner.whenArgsContain({"rev-list", "nope..HEAD"}, bad);

    CompareStore store(runner, testPaths());
    GitResult<std::vector<ObjectId>> result =
        store.commitsOnlyIn("nope", "HEAD", CancellationToken{});

    EXPECT_FALSE(result);
}

TEST(CompareStore, TwoDotCompareOnlyReportsRightOnlyCommits) {
    FakeProcessRunner runner;

    FakeProcessRunner::Response mergeBaseResponse;
    mergeBaseResponse.exitCode = 0;
    mergeBaseResponse.out = kMergeBaseOid + "\n";
    runner.whenArgsContain({"merge-base", "main", "feature"}, mergeBaseResponse);

    FakeProcessRunner::Response revListResponse;
    revListResponse.exitCode = 0;
    revListResponse.out = kRightOnlyOid + "\n";
    runner.whenArgsContain({"rev-list", "main..feature"}, revListResponse);

    FakeProcessRunner::Response empty;
    empty.exitCode = 0;
    runner.whenArgsContain({"diff", "--name-status", "-M", "-z", "main..feature"}, empty);
    runner.whenArgsContain({"diff", "--numstat", "-M", "-z", "main..feature"}, empty);

    CompareStore store(runner, testPaths());
    CompareRequest request;
    request.leftRef = "main";
    request.rightRef = "feature";
    request.threeDot = false;

    GitResult<CompareResult> result = store.compare(request, CancellationToken{});

    ASSERT_TRUE(result);
    ASSERT_EQ(result->commits.size(), 1u);
    EXPECT_EQ(result->commits[0].hex(), kRightOnlyOid);
}

TEST(CompareStore, RenamedFileMergesStatusAndNumstatRecords) {
    FakeProcessRunner runner;

    FakeProcessRunner::Response mergeBaseResponse;
    mergeBaseResponse.exitCode = 0;
    mergeBaseResponse.out = kMergeBaseOid + "\n";
    runner.whenArgsContain({"merge-base", "main", "feature"}, mergeBaseResponse);

    FakeProcessRunner::Response empty;
    empty.exitCode = 0;
    runner.whenArgsContain({"log", "--left-right", "main...feature"}, empty);

    FakeProcessRunner::Response statusResponse;
    statusResponse.exitCode = 0;
    statusResponse.out = std::string("R100") + '\0' + "src/old_name.cpp" + '\0' +
                         "src/new_name.cpp" + '\0';
    runner.whenArgsContain({"diff", "--name-status", "-M", "-z", "main...feature"}, statusResponse);

    // -z numstat rename record: added, removed, then an empty path field
    // (signalling "see the next two NUL records"), followed by old and new
    // path as separate records.
    FakeProcessRunner::Response numstatResponse;
    numstatResponse.exitCode = 0;
    numstatResponse.out = std::string("3\t1\t") + '\0' + "src/old_name.cpp" + '\0' +
                          "src/new_name.cpp" + '\0';
    runner.whenArgsContain({"diff", "--numstat", "-M", "-z", "main...feature"}, numstatResponse);

    CompareStore store(runner, testPaths());
    CompareRequest request;
    request.leftRef = "main";
    request.rightRef = "feature";

    GitResult<CompareResult> result = store.compare(request, CancellationToken{});

    ASSERT_TRUE(result);
    ASSERT_EQ(result->files.size(), 1u);
    EXPECT_EQ(result->files[0].kind, FileChangeKind::Renamed);
    EXPECT_EQ(result->files[0].similarity, 100);
    EXPECT_EQ(result->files[0].oldPath, "src/old_name.cpp");
    EXPECT_EQ(result->files[0].newPath, "src/new_name.cpp");
    EXPECT_EQ(result->files[0].addedLines, 3u);
    EXPECT_EQ(result->files[0].removedLines, 1u);
}

TEST(CompareStore, FailsWithInvalidArgumentWhenARefIsEmpty) {
    FakeProcessRunner runner;
    CompareStore store(runner, testPaths());
    CompareRequest request;
    request.leftRef = "main";
    request.rightRef = "";

    GitResult<CompareResult> result = store.compare(request, CancellationToken{});

    ASSERT_FALSE(result);
    EXPECT_EQ(result.error().code, GitError::Code::InvalidArgument);
    EXPECT_EQ(runner.invocationCount(), 0u);
}

TEST(CompareStore, CompareFileDiffParsesGitDiffOutputForOneFile) {
    FakeProcessRunner runner;

    FakeProcessRunner::Response diffResponse;
    diffResponse.exitCode = 0;
    diffResponse.out =
        "diff --git a/src/app.cpp b/src/app.cpp\n"
        "index 1111111..2222222 100644\n"
        "--- a/src/app.cpp\n"
        "+++ b/src/app.cpp\n"
        "@@ -1,2 +1,3 @@\n"
        " context line\n"
        "+added line\n"
        " another context line\n";
    runner.whenArgsContain({"diff", "main...feature", "--", "src/app.cpp"}, diffResponse);

    CompareStore store(runner, testPaths());
    CompareFileDiffRequest request;
    request.leftRef = "main";
    request.rightRef = "feature";
    request.path = "src/app.cpp";

    GitResult<ParsedDiff> result = store.compareFileDiff(request, CancellationToken{});

    ASSERT_TRUE(result);
    ASSERT_EQ(result->files.size(), 1u);
    EXPECT_EQ(result->files[0].newPath, "src/app.cpp");
    ASSERT_EQ(result->files[0].hunks.size(), 1u);
    EXPECT_EQ(result->files[0].hunks[0].lines.size(), 3u);
}

// The file list passes -M explicitly ([GIT-output-format-single-slot]); the
// file diff has to as well, and it has to name both paths, or a renamed file
// opens as a whole-file add.
TEST(CompareStore, CompareFileDiffOfARenameAsksWithMAndBothPaths) {
    FakeProcessRunner runner;
    FakeProcessRunner::Response diffResponse;
    diffResponse.exitCode = 0;
    runner.whenArgsContain({"diff"}, diffResponse);

    CompareStore store(runner, testPaths());
    CompareFileDiffRequest request;
    request.leftRef = "main";
    request.rightRef = "feature";
    request.path = "src/new.cpp";
    request.oldPath = "src/old.cpp";
    ASSERT_TRUE(store.compareFileDiff(request, CancellationToken{}));

    ASSERT_EQ(runner.invocationCount(), 1u);
    const std::vector<std::string>& args = runner.invocations()[0].args;
    EXPECT_NE(std::find(args.begin(), args.end(), "-M"), args.end());
    const auto dashes = std::find(args.begin(), args.end(), "--");
    ASSERT_NE(dashes, args.end());
    EXPECT_EQ(std::vector<std::string>(dashes + 1, args.end()),
              (std::vector<std::string>{"src/old.cpp", "src/new.cpp"}));
}

// The full-file view's read asks git for unlimited context
// (DiffOptions::fullFile()'s -U); the ordinary read leaves git's default.
TEST(CompareStore, CompareFileDiffAsksForUnlimitedContextOnlyWhenFullFile) {
    FakeProcessRunner runner;
    FakeProcessRunner::Response diffResponse;
    diffResponse.exitCode = 0;
    runner.whenArgsContain({"diff"}, diffResponse);

    CompareStore store(runner, testPaths());
    CompareFileDiffRequest request;
    request.leftRef = "main";
    request.rightRef = "feature";
    request.path = "a.txt";
    ASSERT_TRUE(store.compareFileDiff(request, CancellationToken{}));
    request.fullFile = true;
    ASSERT_TRUE(store.compareFileDiff(request, CancellationToken{}));

    ASSERT_EQ(runner.invocationCount(), 2u);
    const auto hasUFlag = [](const std::vector<std::string>& args) {
        return std::count_if(args.begin(), args.end(), [](const std::string& arg) {
            return arg.rfind("-U", 0) == 0;
        });
    };
    EXPECT_EQ(hasUFlag(runner.invocations()[0].args), 0);
    const std::vector<std::string>& full = runner.invocations()[1].args;
    EXPECT_EQ(hasUFlag(full), 1);
    EXPECT_NE(std::find(full.begin(), full.end(), "-U2147483647"), full.end());
    EXPECT_LT(std::find(full.begin(), full.end(), "-U2147483647"),
              std::find(full.begin(), full.end(), "--"))
        << "the flag must precede the pathspec separator";
}

TEST(CompareStore, CompareFileDiffFailsWithInvalidArgumentWhenPathIsEmpty) {
    FakeProcessRunner runner;
    CompareStore store(runner, testPaths());
    CompareFileDiffRequest request;
    request.leftRef = "main";
    request.rightRef = "feature";

    GitResult<ParsedDiff> result = store.compareFileDiff(request, CancellationToken{});

    ASSERT_FALSE(result);
    EXPECT_EQ(result.error().code, GitError::Code::InvalidArgument);
    EXPECT_EQ(runner.invocationCount(), 0u);
}

}  // namespace
}  // namespace gbm
