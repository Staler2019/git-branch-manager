// Integration tests against a real git binary and a real (generated) repository.
//
// The most valuable assertion in this file is the cross-check: our row order must
// equal `git rev-list --date-order` exactly, and our parent sets must equal what
// `--parents` reports. It is cheap, and it catches parser and ordering bugs
// immediately — the kind that random DAG tests cannot see because they never
// touch git itself.
#include "core/base/CancellationToken.h"
#include "core/base/ExceptionDiagnostic.h"
#include "core/base/FsUtil.h"
#include "core/base/Logging.h"
#include "core/git/AskpassHelper.h"
#include "core/git/BlameStore.h"
#include "core/git/CatFileBatch.h"
#include "core/git/CommitMetaStore.h"
#include "core/git/DiffService.h"
#include "core/git/FileHistoryStore.h"
#include "core/git/GitExecutable.h"
#include "core/git/HistoryProvider.h"
#include "core/git/OperationRunner.h"
#include "core/git/RefStore.h"
#include "core/git/ReflogStore.h"
#include "core/git/RepoState.h"
#include "core/git/WorkingCopyStatus.h"
#include "core/git/ops/BisectOps.h"
#include "core/git/ops/BranchOps.h"
#include "core/git/ops/CheckoutOp.h"
#include "core/git/ops/CherryPickOps.h"
#include "core/git/ops/CommitOps.h"
#include "core/git/ops/CompareOps.h"
#include "core/git/ops/ConfigOps.h"
#include "core/git/ops/ConflictOps.h"
#include "core/git/ops/LfsOps.h"
#include "core/git/ops/MergeOps.h"
#include "core/git/ops/PatchOps.h"
#include "core/git/ops/PreparedMessageOps.h"
#include "core/git/ops/RebaseOps.h"
#include "core/git/ops/RemoteOps.h"
#include "core/git/ops/ResetOps.h"
#include "core/git/ops/SquashMessageOps.h"
#include "core/git/ops/StageOps.h"
#include "core/git/ops/StashOps.h"
#include "core/git/ops/SubmoduleOps.h"
#include "core/git/ops/TagOps.h"
#include "core/git/ops/UndoOps.h"
#include "core/git/ops/WorktreeOps.h"

#include <future>
#include <memory>
#include <optional>
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <gtest/gtest.h>
#include <iterator>
#include <map>
#include <sstream>
#include <string>
#include <vector>

#ifdef _WIN32
#include <windows.h>

#include <cstdint>
#endif

namespace gbm {
namespace {

using FileClock = std::filesystem::file_time_type::clock;

/// Moves [file]'s mtime [offset] away from now.
///
/// The untracked-line-count tests all need a file whose mtime is definitely
/// older (or definitely newer) than the pass that reads it, and "definitely"
/// cannot come from letting real time pass: a filesystem that rounds
/// timestamps to the second would make the outcome depend on where in the
/// second the test happened to start.
void setMtimeOffset(const std::filesystem::path& file, std::chrono::seconds offset) {
    std::filesystem::last_write_time(file, FileClock::now() + offset);
}

/// Creates a small real repository using the generator plus `git fast-import`.
class RealRepoTest : public ::testing::Test {
protected:
    static void SetUpTestSuite() {
        auto detected = GitExecutable::detect();
        if (!detected) {
            GTEST_SKIP() << "no usable git found: " << detected.error().message;
        }
        installation_ = *detected;
    }

    void SetUp() override {
        if (installation_.executable.empty()) {
            GTEST_SKIP() << "git is unavailable";
        }
        const auto* info = ::testing::UnitTest::GetInstance()->current_test_info();
        repo_ = std::filesystem::temp_directory_path() / ("gbm-int-" + std::string(info->name()));
        std::filesystem::remove_all(repo_);
        std::filesystem::create_directories(repo_);

        runner_ = makeProcessRunner(installation_.executable);
        paths_ = RepoPaths(repo_, repo_ / ".git", repo_ / ".git");

        ASSERT_TRUE(run({"init", "--quiet", "--initial-branch=main"}));
        ASSERT_TRUE(run({"config", "user.email", "test@example.invalid"}));
        ASSERT_TRUE(run({"config", "user.name", "Test"}));
        ASSERT_TRUE(run({"config", "commit.gpgsign", "false"}));
        // Git refuses a submodule's recursive clone over the plain `file`
        // transport by default since CVE-2022-39253, and deliberately will not
        // honour a repo-local config override for it -- otherwise a malicious
        // repository could just grant itself the permission. The M5 submodule
        // tests below use a sibling directory as the submodule URL, so this is
        // relaxed process-wide for the test binary, the same way git's own test
        // suite does it (GIT_ALLOW_PROTOCOL) rather than by touching global git
        // config. The app itself never sets this.
#ifdef _WIN32
        _putenv_s("GIT_ALLOW_PROTOCOL", "file:git:http:https:ssh");
#else
        setenv("GIT_ALLOW_PROTOCOL", "file:git:http:https:ssh", 1);
#endif
    }

    void TearDown() override {
        std::error_code ec;
        std::filesystem::remove_all(repo_, ec);
        for (const auto& extra : extraDirs_) {
            std::filesystem::remove_all(extra, ec);
        }
    }

    GitResult<ProcessResult> run(std::vector<std::string> args) {
        GitCommand command(repo_, std::move(args));
        command.timeout = std::chrono::seconds(120);
        return runner_->run(command, CancellationToken{});
    }

    /// Shared by the M2 tests below, which submit several operations per test.
    static OperationOutcome submitAndWait(OperationRunner& operations,
                                          std::unique_ptr<Operation> operation) {
        OperationOutcome outcome;
        operations.submit(std::move(operation),
                          [&outcome](OperationOutcome result) { outcome = std::move(result); });
        operations.drain();
        return outcome;
    }

    /// `name` is UTF-8, matching how the rest of the codebase treats a path in a
    /// std::string -- ProcessRunner widens argv with CP_UTF8, so this is the same
    /// name git will be given.
    /// Writes a file without staging or committing it, for the tests that
    /// need several kinds of change in one commit. Same char8_t construction
    /// as commitFile() below, and for the same reason.
    void writeFile(const std::string& name, const std::string& contents) {
        const std::u8string utf8(reinterpret_cast<const char8_t*>(name.data()), name.size());
        std::ofstream out(repo_ / std::filesystem::path(utf8), std::ios::binary | std::ios::trunc);
        out << contents;
    }

    void commitFile(const std::string& name,
                    const std::string& contents,
                    const std::string& message) {
        // Via char8_t, not the narrow string: constructing a path from a
        // std::string decodes it in the platform's narrow encoding, which on
        // Windows is the ANSI code page, so "café menu.txt" would land on disk as
        // "cafÃ© menu.txt" and the git add below would find nothing. A path built
        // from char8_t is UTF-8 by definition on every platform.
        const std::u8string utf8(reinterpret_cast<const char8_t*>(name.data()), name.size());
        std::ofstream out(repo_ / std::filesystem::path(utf8), std::ios::binary | std::ios::trunc);
        out << contents;
        out.close();
        ASSERT_TRUE(run({"add", name}));
        ASSERT_TRUE(run({"commit", "--quiet", "-m", message}));
    }

    /// Runs one git command with both commit dates pinned to `isoDate`.
    ///
    /// git takes these from the environment and nowhere else — `--date` sets the
    /// *author* date only, and the walk orders on the *committer* date — so a
    /// fixture that needs a specific row order has to go through here. The
    /// variables are unset again immediately, because the environment is
    /// process-wide and every other test in this binary shares it.
    GitResult<ProcessResult> runAtDate(const std::string& isoDate, std::vector<std::string> args) {
#ifdef _WIN32
        _putenv_s("GIT_AUTHOR_DATE", isoDate.c_str());
        _putenv_s("GIT_COMMITTER_DATE", isoDate.c_str());
#else
        setenv("GIT_AUTHOR_DATE", isoDate.c_str(), 1);
        setenv("GIT_COMMITTER_DATE", isoDate.c_str(), 1);
#endif
        auto result = run(std::move(args));
#ifdef _WIN32
        _putenv_s("GIT_AUTHOR_DATE", "");
        _putenv_s("GIT_COMMITTER_DATE", "");
#else
        unsetenv("GIT_AUTHOR_DATE");
        unsetenv("GIT_COMMITTER_DATE");
#endif
        return result;
    }

    /// An empty commit at a chosen time. Empty because these fixtures care only
    /// about the shape of the DAG and the timestamps on it, never the contents.
    void commitAt(const std::string& isoDate, const std::string& message) {
        ASSERT_TRUE(runAtDate(isoDate, {"commit", "--quiet", "--allow-empty", "-m", message}));
    }

    /// Row order straight from git, for the cross-check. Must name the same
    /// ordering flag HistoryQuery::toRevListArgs() emits, or the cross-check
    /// compares our walk against a walk we never asked for.
    std::vector<std::string> gitDateOrder() {
        auto result = run({"rev-list", "--date-order", "--all"});
        if (!result) {
            return {};
        }
        std::vector<std::string> oids;
        std::size_t start = 0;
        while (start < result->out.size()) {
            const std::size_t at = result->out.find('\n', start);
            const std::string line =
                result->out.substr(start, at == std::string::npos ? std::string::npos : at - start);
            if (!line.empty()) {
                oids.push_back(line);
            }
            if (at == std::string::npos) {
                break;
            }
            start = at + 1;
        }
        return oids;
    }

    /// A second, independent repository with one commit, for tests that add it
    /// as a submodule of `repo_`. A plain filesystem path is a valid submodule
    /// URL, so no server or `file://` scheme is needed.
    std::filesystem::path makeSourceRepo(const std::string& suffix) {
        const std::filesystem::path source = repo_.string() + suffix;
        std::filesystem::remove_all(source);
        std::filesystem::create_directories(source);

        GitCommand init(source, {"init", "--quiet", "--initial-branch=main"});
        init.timeout = std::chrono::seconds(30);
        EXPECT_TRUE(runner_->run(init, CancellationToken{}));
        GitCommand email(source, {"config", "user.email", "test@example.invalid"});
        EXPECT_TRUE(runner_->run(email, CancellationToken{}));
        GitCommand name(source, {"config", "user.name", "Test"});
        EXPECT_TRUE(runner_->run(name, CancellationToken{}));

        std::ofstream out(source / "readme.txt");
        out << "source\n";
        out.close();
        GitCommand add(source, {"add", "readme.txt"});
        EXPECT_TRUE(runner_->run(add, CancellationToken{}));
        GitCommand commit(source, {"commit", "--quiet", "-m", "initial"});
        EXPECT_TRUE(runner_->run(commit, CancellationToken{}));
        extraDirs_.push_back(source);
        return source;
    }

    static GitInstallation installation_;
    std::filesystem::path repo_;
    std::unique_ptr<IProcessRunner> runner_;
    RepoPaths paths_;
    std::vector<std::filesystem::path> extraDirs_;
};

GitInstallation RealRepoTest::installation_;

TEST_F(RealRepoTest, DetectsGitAndItsCapabilities) {
    EXPECT_TRUE(installation_.isUsable());
    EXPECT_GE(installation_.version.major, 2);
    // Capabilities must be derived consistently from the version, since the whole
    // backend degrades based on them.
    if (installation_.version >= GitVersion{2, 38, 0}) {
        EXPECT_TRUE(installation_.capabilities.mergeTreeWriteTree);
    }
}

TEST_F(RealRepoTest, RowOrderMatchesGitDateOrderExactly) {
    commitFile("a.txt", "one\n", "first");
    commitFile("a.txt", "two\n", "second");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("b.txt", "feature\n", "on feature");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("a.txt", "three\n", "third");
    ASSERT_TRUE(run({"merge", "--quiet", "--no-ff", "-m", "merge feature", "feature"}));

    HistoryProvider provider(*runner_, paths_);
    auto snapshot = provider.walk(HistoryQuery{}, nullptr, CancellationToken{});
    ASSERT_TRUE(snapshot) << snapshot.error().message;

    const auto expected = gitDateOrder();
    ASSERT_FALSE(expected.empty());
    ASSERT_EQ((*snapshot)->rowCount(), expected.size());

    for (std::size_t row = 0; row < expected.size(); ++row) {
        EXPECT_EQ((*snapshot)->oids[row].hex(), expected[row])
            << "row " << row << " diverges from git's own date order";
    }
}

TEST_F(RealRepoTest, RowsAreOrderedByCommitTime) {
    // The History list draws `row.commitTime` in its Date column, so the row
    // order has to agree with that column: reading down the list, time must
    // never go *up*. `--topo-order` does not promise that — it walks one
    // branch to its end before starting the next — and on this project's own
    // repository that produced 15 inversions over 835 rows, 7 of them on merge
    // rows, which is the reported symptom.
    //
    // **The interleaving below is the whole fixture.** Two branches whose
    // commits alternate in time with the trunk's is the only shape that tells
    // the two orderings apart: when a side branch's commits are contiguous in
    // time (the ordinary pull-request shape) topo and date order agree row for
    // row, and a fixture built that way passes before the fix as well as after
    // it — [TEST-fixture-cannot-disagree]'s first shape.
    commitAt("2026-01-01T00:01:00", "m1");
    commitAt("2026-01-01T00:02:00", "m2");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feat1"}));
    commitAt("2026-01-01T00:03:00", "f1-a");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitAt("2026-01-01T00:04:00", "m3");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feat2"}));
    commitAt("2026-01-01T00:05:00", "f2-a");
    ASSERT_TRUE(run({"switch", "--quiet", "feat1"}));
    commitAt("2026-01-01T00:06:00", "f1-b");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitAt("2026-01-01T00:07:00", "m4");
    ASSERT_TRUE(run({"switch", "--quiet", "feat2"}));
    commitAt("2026-01-01T00:08:00", "f2-b");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    ASSERT_TRUE(runAtDate("2026-01-01T00:09:00",
                          {"merge", "--quiet", "--no-ff", "-m", "merge feat1", "feat1"}));
    ASSERT_TRUE(runAtDate("2026-01-01T00:10:00",
                          {"merge", "--quiet", "--no-ff", "-m", "merge feat2", "feat2"}));

    HistoryProvider provider(*runner_, paths_);
    auto snapshot = provider.walk(HistoryQuery{}, nullptr, CancellationToken{});
    ASSERT_TRUE(snapshot) << snapshot.error().message;
    ASSERT_EQ((*snapshot)->rowCount(), 10u);

    for (std::size_t row = 1; row < (*snapshot)->rows.size(); ++row) {
        EXPECT_LE((*snapshot)->rows[row].commitTime, (*snapshot)->rows[row - 1].commitTime)
            << "row " << row << " is newer than the row above it, so the list disagrees "
            << "with the Date column it draws";
    }
}

TEST_F(RealRepoTest, ParentSetsMatchGit) {
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "side"}));
    commitFile("b.txt", "2\n", "c2");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("a.txt", "3\n", "c3");
    ASSERT_TRUE(run({"merge", "--quiet", "--no-ff", "-m", "m", "side"}));

    HistoryProvider provider(*runner_, paths_);
    auto snapshot = provider.walk(HistoryQuery{}, nullptr, CancellationToken{});
    ASSERT_TRUE(snapshot);

    // The merge is the newest commit and must have exactly two parents, both of
    // which resolve to rows further down.
    ASSERT_GT((*snapshot)->rowCount(), 0u);
    EXPECT_EQ((*snapshot)->parentCountOf(0), 2u);
    EXPECT_TRUE((*snapshot)->rows[0].isMerge());
    for (RowId parent : (*snapshot)->parentsOf(0)) {
        ASSERT_NE(parent, kRowBoundary);
        EXPECT_GT(parent, 0u);
    }

    // And the merge sits on trunk with the side branch to its right.
    EXPECT_EQ((*snapshot)->rows[0].lane, 0);
}

TEST_F(RealRepoTest, LinearWalkBridgesOverTheMergesItFiltersOut) {
    // The sidebar branch filter narrowing to one branch asks for a single
    // unbroken line with no merge rows -- and the line must still contain the
    // work that *arrived through* those merges. `--no-merges` gives exactly
    // those rows, but on its own it also breaks the line: a surviving commit's
    // recorded parent is often a merge git never emits, so GraphBuilder leaves
    // that edge pending and finish() turns it into a boundary stub -- a line
    // arriving from above and stopping halfway, once per removed merge.
    //
    // `--first-parent` is emphatically *not* the way to get one line: it drops
    // every commit that landed via a merge, which on a real repository is most
    // of them (measured on this project's own `main`: 3 rows with
    // `--first-parent --no-merges` against 442 with `--no-merges` alone).
    //
    // Two merges, so a fix that happens to bridge only the newest row still
    // fails, and each side branch carries a commit of its own -- those are
    // precisely the rows `--first-parent` would swallow, so they are asserted
    // by name rather than left to a row count.
    commitFile("a.txt", "1\n", "c1");

    for (const std::string& side : {std::string("side-one"), std::string("side-two")}) {
        ASSERT_TRUE(run({"checkout", "--quiet", "-b", side}));
        commitFile(side + ".txt", "x\n", "on " + side);
        ASSERT_TRUE(run({"checkout", "--quiet", "main"}));
        commitFile("a.txt", "before " + side + "\n", "main before " + side);
        ASSERT_TRUE(run({"merge", "--quiet", "--no-ff", "-m", "merge " + side, side}));
    }
    commitFile("a.txt", "tip\n", "tip");

    HistoryQuery query;
    query.includeRefs = {"refs/heads/main"};
    query.noMerges = true;
    ASSERT_TRUE(query.isLinearWalk());

    HistoryProvider provider(*runner_, paths_);
    auto snapshot = provider.walk(query, nullptr, CancellationToken{});
    ASSERT_TRUE(snapshot) << snapshot.error().message;

    // The rows themselves: exactly what git reports for the same filter, in
    // the same order. Asserted against git rather than against a count, so a
    // bridge that silently dropped or duplicated a row cannot pass.
    auto expected = run({"rev-list", "--date-order", "--no-merges", "refs/heads/main"});
    ASSERT_TRUE(expected);
    std::vector<std::string> expectedOids;
    {
        std::istringstream stream(expected->out);
        std::string line;
        while (std::getline(stream, line)) {
            if (!line.empty()) {
                expectedOids.push_back(line);
            }
        }
    }
    ASSERT_GE(expectedOids.size(), 4u) << "fixture must survive the filter with several rows";

    // The product requirement, stated as presence rather than as a count: a
    // count can go green for the wrong reason, and "the commits merged in are
    // still there" is the whole point of dropping --first-parent.
    for (const std::string& subject : {std::string("on side-one"), std::string("on side-two")}) {
        auto merged = run({"rev-list", "-1", "--format=%H", "--no-commit-header",
                           "refs/heads/main", "--grep=" + subject});
        ASSERT_TRUE(merged);
        std::string oid = merged->out;
        while (!oid.empty() && (oid.back() == '\n' || oid.back() == '\r')) {
            oid.pop_back();
        }
        ASSERT_FALSE(oid.empty()) << "fixture lost \"" << subject << "\"";
        EXPECT_NE(std::find(expectedOids.begin(), expectedOids.end(), oid), expectedOids.end())
            << "\"" << subject << "\" must survive the filter";
    }
    ASSERT_EQ((*snapshot)->rowCount(), expectedOids.size());
    for (std::size_t row = 0; row < expectedOids.size(); ++row) {
        EXPECT_EQ((*snapshot)->oids[row].hex(), expectedOids[row]) << "row " << row;
    }

    // And the line: every row but the last links to the next one, and nothing
    // in the middle is a boundary. The last row is the repository's root, so
    // it has no parent and is not a boundary either.
    const std::size_t rows = (*snapshot)->rowCount();
    for (std::size_t row = 0; row + 1 < rows; ++row) {
        EXPECT_FALSE((*snapshot)->rows[row].isBoundary())
            << "row " << row << " draws a stub instead of reaching its parent";
        ASSERT_EQ((*snapshot)->parentCountOf(static_cast<RowId>(row)), 1u) << "row " << row;
        EXPECT_EQ((*snapshot)->parentsOf(static_cast<RowId>(row))[0], row + 1)
            << "row " << row << " must link to the row directly below it";
        EXPECT_EQ((*snapshot)->rows[row].lane, 0) << "row " << row << " left lane 0";
    }
    EXPECT_FALSE((*snapshot)->rows[rows - 1].isBoundary())
        << "the oldest row is the root commit, not a filtered boundary";
    EXPECT_EQ((*snapshot)->laneCount, 1u) << "a linear walk must occupy exactly one lane";
}

TEST_F(RealRepoTest, AnUnfilteredWalkKeepsItsRealParentsAndItsMerges) {
    // The control for the bridge above: without isLinearWalk() the parents
    // must be exactly what git reports, merges included. A bridge that
    // forgot to check the mode would rewrite this walk's parents too and
    // flatten a genuine two-parent merge into one.
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"checkout", "--quiet", "-b", "side"}));
    commitFile("b.txt", "2\n", "on side");
    ASSERT_TRUE(run({"checkout", "--quiet", "main"}));
    commitFile("a.txt", "3\n", "on main");
    ASSERT_TRUE(run({"merge", "--quiet", "--no-ff", "-m", "merge side", "side"}));

    HistoryProvider provider(*runner_, paths_);
    auto snapshot = provider.walk(HistoryQuery{}, nullptr, CancellationToken{});
    ASSERT_TRUE(snapshot) << snapshot.error().message;

    ASSERT_GT((*snapshot)->rowCount(), 0u);
    EXPECT_TRUE((*snapshot)->rows[0].isMerge());
    EXPECT_EQ((*snapshot)->parentCountOf(0), 2u);
}

TEST_F(RealRepoTest, CatFileBatchReadsCommitsOverOneProcess) {
    commitFile("a.txt", "hello\n", "subject line\n\nbody paragraph\n");

    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);
    const ObjectId oid = ObjectId::fromHex(head->out);
    ASSERT_FALSE(oid.isNull());

    CatFileBatch batch(installation_.executable, paths_);
    ASSERT_TRUE(batch.start());
    ASSERT_TRUE(batch.isRunning());

    auto meta = batch.readCommit(oid);
    ASSERT_TRUE(meta) << meta.error().message;
    EXPECT_EQ(meta->subject, "subject line");
    EXPECT_EQ(meta->body, "body paragraph");
    EXPECT_EQ(meta->author.email, "test@example.invalid");

    // Reading many objects must reuse the same child process: that reuse is the
    // entire reason this class exists.
    for (int i = 0; i < 20; ++i) {
        EXPECT_TRUE(batch.readCommit(oid));
    }
    EXPECT_TRUE(batch.isRunning());

    // A missing object is an ordinary error and must not poison the co-process.
    auto missing = batch.read(std::string(40, 'e'));
    EXPECT_FALSE(missing);
    EXPECT_EQ(missing.error().code, GitError::Code::NotFound);
    EXPECT_TRUE(batch.readCommit(oid)) << "the co-process must survive a missing object";
}

TEST_F(RealRepoTest, CatFileBatchReadsBlobContent) {
    commitFile("data.txt", "line one\nline two\n", "add data");

    CatFileBatch batch(installation_.executable, paths_);
    ASSERT_TRUE(batch.start());

    auto blob = batch.read("HEAD:data.txt");
    ASSERT_TRUE(blob) << blob.error().message;
    EXPECT_EQ(blob->type, "blob");
    EXPECT_EQ(blob->content, "line one\nline two\n");
}

TEST_F(RealRepoTest, CommitMetaStoreBatchReadsCommitsOverOneProcess) {
    commitFile("a.txt", "one\n", "first");
    commitFile("a.txt", "two\n", "second");
    commitFile("a.txt", "three\n", "third");

    HistoryProvider provider(*runner_, paths_);
    auto snapshot = provider.walk(HistoryQuery{}, nullptr, CancellationToken{});
    ASSERT_TRUE(snapshot);
    ASSERT_EQ((*snapshot)->rowCount(), 3u);

    const std::vector<ObjectId> oids{
        (*snapshot)->oids[0], (*snapshot)->oids[1], (*snapshot)->oids[2]};

    CommitMetaStore store(installation_.executable, paths_);
    const CommitMetaReadResult result = store.read(oids, CancellationToken{});
    const std::vector<CommitMeta>& metas = result.found;

    // Order follows the requested oids, one result per oid -- none of them
    // are missing here, so a viewport request over real history round-trips
    // 1:1 through the shared cat-file process.
    ASSERT_EQ(metas.size(), oids.size());
    EXPECT_TRUE(result.notFound.empty());
    EXPECT_TRUE(result.failed.empty());
    EXPECT_EQ(metas[0].subject, "third");
    EXPECT_EQ(metas[1].subject, "second");
    EXPECT_EQ(metas[2].subject, "first");
    for (const auto& meta : metas) {
        EXPECT_EQ(meta.author.email, "test@example.invalid");
    }
}

TEST_F(RealRepoTest, CommitMetaStoreReportsMissingOidsWithoutAbortingTheRest) {
    commitFile("a.txt", "one\n", "first");
    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);
    const ObjectId real = ObjectId::fromHex(head->out);
    const ObjectId missing = ObjectId::fromHex(std::string(40, 'e'));

    CommitMetaStore store(installation_.executable, paths_);
    const CommitMetaReadResult result = store.read({missing, real}, CancellationToken{});

    // The missing oid is reported as not found -- not a failure, and not a
    // reason to lose `real` too.
    ASSERT_EQ(result.found.size(), 1u);
    EXPECT_EQ(result.found[0].oid, real);
    EXPECT_EQ(result.found[0].subject, "first");
    EXPECT_EQ(result.notFound, std::vector<ObjectId>{missing});
    EXPECT_TRUE(result.failed.empty());
}

TEST_F(RealRepoTest, CommitMetaStoreReportsAnUnreadableOidAsFailedWithItsError) {
    commitFile("a.txt", "one\n", "first");
    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);
    auto blob = run({"rev-parse", "HEAD:a.txt"});
    ASSERT_TRUE(blob);
    const ObjectId real = ObjectId::fromHex(head->out);
    const ObjectId notACommit = ObjectId::fromHex(blob->out);

    CommitMetaStore store(installation_.executable, paths_);
    const CommitMetaReadResult result = store.read({notACommit, real}, CancellationToken{});

    // An object git has but cannot answer for as a commit is a failure, with
    // the error that says why, and not a missing object.
    ASSERT_EQ(result.found.size(), 1u);
    EXPECT_EQ(result.found[0].oid, real);
    EXPECT_TRUE(result.notFound.empty());
    ASSERT_EQ(result.failed.size(), 1u);
    EXPECT_EQ(result.failed[0].oid, notACommit);
    EXPECT_EQ(result.failed[0].error.code, GitError::Code::InvalidArgument);
}

TEST_F(RealRepoTest, CommitMetaStoreStopsIssuingRequestsOnceCancelled) {
    commitFile("a.txt", "one\n", "first");
    commitFile("a.txt", "two\n", "second");

    HistoryProvider provider(*runner_, paths_);
    auto snapshot = provider.walk(HistoryQuery{}, nullptr, CancellationToken{});
    ASSERT_TRUE(snapshot);
    ASSERT_EQ((*snapshot)->rowCount(), 2u);
    const std::vector<ObjectId> oids{(*snapshot)->oids[0], (*snapshot)->oids[1]};

    CancellationSource source;
    source.cancel();

    CommitMetaStore store(installation_.executable, paths_);
    const CommitMetaReadResult result = store.read(oids, source.token());

    // Cancelled before the loop's first check (CatFileBatch::readCommits()
    // checks per-oid, not once up front), so no oid lands in any list.
    EXPECT_TRUE(result.found.empty());
    EXPECT_TRUE(result.notFound.empty());
    EXPECT_TRUE(result.failed.empty());
}

TEST_F(RealRepoTest, CommitMetaStoreRestartsAfterExplicitStop) {
    commitFile("a.txt", "one\n", "first");
    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);
    const ObjectId oid = ObjectId::fromHex(head->out);

    CommitMetaStore store(installation_.executable, paths_);
    ASSERT_EQ(store.read({oid}, CancellationToken{}).found.size(), 1u);

    store.stop();

    // read() lazily respawns the child, same as CatFileBatch::read() itself.
    const std::vector<CommitMeta> metas = store.read({oid}, CancellationToken{}).found;
    ASSERT_EQ(metas.size(), 1u);
    EXPECT_EQ(metas[0].subject, "first");
}

TEST_F(RealRepoTest, ReadsRefsAndHead) {
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"branch", "other"}));
    ASSERT_TRUE(run({"tag", "-a", "v1.0", "-m", "release"}));

    RefStore store(*runner_, paths_);
    auto snapshot = store.load(CancellationToken{});
    ASSERT_TRUE(snapshot) << snapshot.error().message;

    EXPECT_EQ((*snapshot)->head.kind, HeadInfo::Kind::Branch);
    EXPECT_EQ((*snapshot)->head.branchName, "main");

    EXPECT_EQ((*snapshot)->ofKind(RefKind::LocalBranch).size(), 2u);

    // An annotated tag must be peeled to the commit it points at, so the graph
    // can decorate the right row.
    const auto tags = (*snapshot)->ofKind(RefKind::Tag);
    ASSERT_EQ(tags.size(), 1u);
    EXPECT_FALSE(tags[0]->tagObject.isNull());
    EXPECT_EQ(tags[0]->target, (*snapshot)->head.target);
}

TEST_F(RealRepoTest, ProducesChangedFilesAndDiffs) {
    commitFile("a.txt", "one\n", "c1");
    commitFile("a.txt", "one\ntwo\n", "c2");

    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);
    const ObjectId oid = ObjectId::fromHex(head->out);

    DiffService diffs(*runner_, paths_);
    DiffOptions options;

    auto files = diffs.changedFiles(oid, options, CancellationToken{});
    ASSERT_TRUE(files) << files.error().message;
    ASSERT_EQ((*files)->size(), 1u);
    EXPECT_EQ((*files)->at(0).path, "a.txt");
    EXPECT_EQ((*files)->at(0).kind, FileChangeKind::Modified);

    auto diff = diffs.commitFileDiff(oid, "a.txt", "", options, CancellationToken{});
    ASSERT_TRUE(diff) << diff.error().message;
    ASSERT_EQ((*diff)->files.size(), 1u);
    EXPECT_EQ((*diff)->files[0].addedLines, 1u);

    // The second identical request must be served from cache, not re-run git.
    auto cached = diffs.commitFileDiff(oid, "a.txt", "", options, CancellationToken{});
    ASSERT_TRUE(cached);
    EXPECT_EQ(cached->get(), diff->get()) << "the diff cache should return the same object";
}

// A commit that renamed a file, asked for by its new name alone, is a whole-
// file add -- git never sees the deleted half. With the old name in the
// pathspec it is the rename the changed-files list already reported.
TEST_F(RealRepoTest, CommitFileDiffOfARenameWithItsOldPathIsARename) {
    commitFile("old-name.txt", "one\ntwo\nthree\nfour\nfive\nsix\n", "c1");
    ASSERT_TRUE(run({"mv", "old-name.txt", "new-name.txt"}));
    std::ofstream(repo_ / "new-name.txt") << "one\ntwo\nTHREE\nfour\nfive\nsix\n";
    ASSERT_TRUE(run({"add", "new-name.txt"}));
    ASSERT_TRUE(run({"commit", "--quiet", "-m", "c2"}));
    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);
    const ObjectId oid = ObjectId::fromHex(head->out);

    DiffService diffs(*runner_, paths_);
    auto diff = diffs.commitFileDiff(
        oid, "new-name.txt", "old-name.txt", DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(diff) << diff.error().message;
    ASSERT_EQ((*diff)->files.size(), 1u);
    EXPECT_EQ((*diff)->files[0].kind, FileChangeKind::Renamed);
    EXPECT_EQ((*diff)->files[0].oldPath, "old-name.txt");
    EXPECT_EQ((*diff)->files[0].addedLines, 1u);
    EXPECT_EQ((*diff)->files[0].removedLines, 1u);
}

// The cache must not answer a rename request with the add it stored for the
// same file asked for by its new name alone.
TEST_F(RealRepoTest, CommitFileDiffCacheKeepsARenameApartFromAnAdd) {
    commitFile("old-name.txt", "one\ntwo\nthree\n", "c1");
    ASSERT_TRUE(run({"mv", "old-name.txt", "new-name.txt"}));
    ASSERT_TRUE(run({"commit", "--quiet", "-m", "c2"}));
    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);
    const ObjectId oid = ObjectId::fromHex(head->out);

    DiffService diffs(*runner_, paths_);
    auto added = diffs.commitFileDiff(oid, "new-name.txt", "", DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(added) << added.error().message;
    ASSERT_EQ((*added)->files.size(), 1u);
    ASSERT_EQ((*added)->files[0].kind, FileChangeKind::Added);

    auto renamed = diffs.commitFileDiff(
        oid, "new-name.txt", "old-name.txt", DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(renamed) << renamed.error().message;
    ASSERT_EQ((*renamed)->files.size(), 1u);
    EXPECT_EQ((*renamed)->files[0].kind, FileChangeKind::Renamed);
}

TEST_F(RealRepoTest, HandlesAddedAndDeletedFilesInDiffs) {
    commitFile("keep.txt", "keep\n", "c1");
    commitFile("gone.txt", "temporary\n", "c2");
    ASSERT_TRUE(run({"rm", "--quiet", "gone.txt"}));
    ASSERT_TRUE(run({"commit", "--quiet", "-m", "remove gone"}));

    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);

    DiffService diffs(*runner_, paths_);
    auto files =
        diffs.changedFiles(ObjectId::fromHex(head->out), DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(files);
    ASSERT_EQ((*files)->size(), 1u);
    EXPECT_EQ((*files)->at(0).kind, FileChangeKind::Deleted);
    EXPECT_EQ((*files)->at(0).path, "gone.txt");
}

// ---------------------------------------------------------------------------
// Spec page 02 item 10: the Changed files panel draws a "+12" badge per row,
// so `changedFiles()` has to carry line counts. `diff-tree --raw` cannot --
// raw records hold modes, blobs and a status letter and nothing else -- so a
// second `--numstat` invocation is joined onto the list by path. These four
// tests pin the join rather than the arithmetic: each case is one where a
// dropped flag or a mis-stepped record still produces a plausible-looking
// file list, so only the counts can tell the difference.
// ---------------------------------------------------------------------------

TEST_F(RealRepoTest, ReportsAddedAndRemovedLineCountsPerChangedFile) {
    commitFile("mod.txt", "a\nb\nc\n", "c1");
    commitFile("gone.txt", "1\n2\n", "c2");

    // One commit touching all three change kinds at once, because each fills
    // the counts from a different direction and a join can be right about one
    // while wrong about another. The delete is the one worth spelling out:
    // numstat reports it as "0\t2\tgone.txt", so the row that carries the
    // *only* interesting number carries it on the removed side. A join that
    // silently dropped deletes would leave 0/0 there -- which reads exactly
    // like a file whose lines did not change, and draws no badge either way.
    writeFile("mod.txt", "a\nB\nc\n");
    writeFile("new.txt", "x\ny\n");
    ASSERT_TRUE(run({"rm", "--quiet", "gone.txt"}));
    ASSERT_TRUE(run({"add", "-A"}));
    ASSERT_TRUE(run({"commit", "--quiet", "-m", "touch all three kinds"}));

    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);

    DiffService diffs(*runner_, paths_);
    auto files =
        diffs.changedFiles(ObjectId::fromHex(head->out), DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(files) << files.error().message;
    ASSERT_EQ((*files)->size(), 3u);

    std::map<std::string, const ChangedFile*> byPath;
    for (const ChangedFile& file : **files) {
        byPath[file.path] = &file;
    }
    ASSERT_EQ(byPath.count("mod.txt"), 1u);
    ASSERT_EQ(byPath.count("new.txt"), 1u);
    ASSERT_EQ(byPath.count("gone.txt"), 1u);

    // A one-line edit is +1/-1, not +1/-0. Asserting both halves is what
    // separates a real join from a list whose counts all defaulted to zero
    // on one side.
    EXPECT_EQ(byPath["mod.txt"]->addedLines, 1u);
    EXPECT_EQ(byPath["mod.txt"]->removedLines, 1u);

    EXPECT_EQ(byPath["new.txt"]->addedLines, 2u);
    EXPECT_EQ(byPath["new.txt"]->removedLines, 0u);

    EXPECT_EQ(byPath["gone.txt"]->addedLines, 0u);
    EXPECT_EQ(byPath["gone.txt"]->removedLines, 2u);
}

TEST_F(RealRepoTest, ReportsLineCountsForARootCommit) {
    // --root, for the same reason changedFiles()' raw call passes it: without
    // the flag diff-tree prints nothing at all for a parentless commit, so
    // the counts would come back 0 beside a file list that is not empty --
    // the badge silently vanishing on exactly one commit per repository.
    commitFile("first.txt", "1\n2\n3\n", "root");

    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);

    DiffService diffs(*runner_, paths_);
    auto files =
        diffs.changedFiles(ObjectId::fromHex(head->out), DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(files) << files.error().message;
    ASSERT_EQ((*files)->size(), 1u);
    EXPECT_EQ((*files)->at(0).path, "first.txt");
    EXPECT_EQ((*files)->at(0).addedLines, 3u);
    EXPECT_EQ((*files)->at(0).removedLines, 0u);
}

TEST_F(RealRepoTest, JoinsLineCountsOntoARenamedFileByItsNewPath) {
    // The record shape that breaks a naive parser. Under -z, numstat prints a
    // rename as *three* NUL records -- "added\tremoved\t" with an empty path
    // field, then the old path, then the new path -- where every other kind
    // is one record. A loop that assumes one record per file reads the old
    // path as the next entry's counts, and everything after this point in the
    // output is wrong. Five lines with one edited leaves similarity at 80%,
    // comfortably inside --find-renames' default threshold.
    commitFile("old.txt", "l1\nl2\nl3\nl4\nl5\n", "c1");

    ASSERT_TRUE(run({"mv", "old.txt", "new.txt"}));
    writeFile("new.txt", "l1\nEDITED\nl3\nl4\nl5\n");
    ASSERT_TRUE(run({"add", "new.txt"}));
    ASSERT_TRUE(run({"commit", "--quiet", "-m", "rename and edit"}));

    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);

    DiffService diffs(*runner_, paths_);
    auto files =
        diffs.changedFiles(ObjectId::fromHex(head->out), DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(files) << files.error().message;
    ASSERT_EQ((*files)->size(), 1u);
    EXPECT_EQ((*files)->at(0).kind, FileChangeKind::Renamed);
    EXPECT_EQ((*files)->at(0).oldPath, "old.txt");
    EXPECT_EQ((*files)->at(0).path, "new.txt");
    EXPECT_EQ((*files)->at(0).addedLines, 1u);
    EXPECT_EQ((*files)->at(0).removedLines, 1u);
}

TEST_F(RealRepoTest, ReportsZeroLineCountsForABinaryFile) {
    // numstat writes "-\t-\t<path>" for a binary blob. std::from_chars leaves
    // its output untouched on a non-numeric field rather than erroring, so a
    // missing binary check produces 0/0 by accident and looks correct here;
    // what this pins is that the file is still *listed* while both counts
    // read 0. No badge is the honest rendering for a blob that has no lines.
    commitFile("bin.dat", std::string("\x00\x01\x02\x03", 4), "add binary");

    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);

    DiffService diffs(*runner_, paths_);
    auto files =
        diffs.changedFiles(ObjectId::fromHex(head->out), DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(files) << files.error().message;
    ASSERT_EQ((*files)->size(), 1u);
    EXPECT_EQ((*files)->at(0).path, "bin.dat");
    EXPECT_EQ((*files)->at(0).addedLines, 0u);
    EXPECT_EQ((*files)->at(0).removedLines, 0u);
}

TEST_F(RealRepoTest, ReportsAMergeCommitAgainstItsFirstParent) {
    // `diff-tree` prints nothing at all for a merge unless told which parent
    // to diff against, so before --diff-merges=first-parent this whole test
    // saw an empty list and an empty patch -- the Changed files panel showed
    // "0 files" for every merge in the repository.
    //
    // The fixture is built so that all three plausible implementations give
    // three different answers, and only the right one gives 1:
    //
    //   * no --diff-merges at all      -> 0 files (the shipped bug)
    //   * -m / --diff-merges=separate  -> 2 files (both parents concatenated)
    //   * --diff-merges=first-parent   -> 1 file, side.txt
    //
    // `-m --first-parent` lands in the second bucket: diff-tree accepts
    // --first-parent and silently ignores it. That trap is why the fixture
    // makes the two parents contribute *different* paths rather than the
    // same one -- with a shared path, "both parents" and "first parent only"
    // would agree and the test could not tell them apart.
    commitFile("base.txt", "base\n", "c1");

    ASSERT_TRUE(run({"checkout", "--quiet", "-b", "side"}));
    commitFile("side.txt", "from the side branch\n", "side commit");

    ASSERT_TRUE(run({"checkout", "--quiet", "main"}));
    commitFile("main.txt", "from main\n", "main commit");

    // --no-ff is belt and braces: main has its own commit, so this is already
    // a true merge, but a fast-forward would silently turn this into a
    // non-merge test that passes for the wrong reason.
    ASSERT_TRUE(run({"merge", "--quiet", "--no-ff", "-m", "merge side", "side"}));

    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);
    const ObjectId oid = ObjectId::fromHex(head->out);

    auto parents = run({"rev-list", "--parents", "-n", "1", "HEAD"});
    ASSERT_TRUE(parents);
    // "<merge> <parent1> <parent2>" -- three hashes means it really merged.
    EXPECT_EQ(std::count(parents->out.begin(), parents->out.end(), ' '), 2);

    DiffService diffs(*runner_, paths_);
    DiffOptions options;

    auto files = diffs.changedFiles(oid, options, CancellationToken{});
    ASSERT_TRUE(files) << files.error().message;
    ASSERT_EQ((*files)->size(), 1u) << "a merge must diff against its first parent only";
    EXPECT_EQ((*files)->at(0).path, "side.txt");
    EXPECT_EQ((*files)->at(0).kind, FileChangeKind::Added);

    // The line counts have to survive the same flag. `--numstat` is a second
    // diff-tree invocation, and it needs --diff-merges=first-parent just as
    // much as the raw one does -- without it numstat prints nothing for a
    // merge, so the panel would list side.txt with no badge beside it while
    // every non-merge commit showed one.
    EXPECT_EQ((*files)->at(0).addedLines, 1u);
    EXPECT_EQ((*files)->at(0).removedLines, 0u);

    // The other half. Listing the files while every one of them opens an
    // empty diff would be worse than honestly reporting nothing, so the list
    // and the patch are fixed together and asserted together.
    auto diff = diffs.commitFileDiff(oid, "side.txt", "", options, CancellationToken{});
    ASSERT_TRUE(diff) << diff.error().message;
    ASSERT_EQ((*diff)->files.size(), 1u);
    EXPECT_EQ((*diff)->files[0].addedLines, 1u);
}

TEST_F(RealRepoTest, BatchFileCountsAgreeWithThePerCommitList) {
    // The Changed files column reads the batch count; clicking the row opens
    // the panel, which reads changedFiles(). They run *different git
    // subcommands*, so the only thing standing between them and contradicting
    // each other on screen is this test.
    //
    // The rename commit is the case that matters most and the one the
    // original plan for this work would have got wrong. Its batch command was
    // specified with --no-renames "to match diff-tree's default", but
    // changedFiles() does not run at diff-tree's default -- it passes
    // --find-renames whenever DiffOptions::detectRenames, which is true. So
    // the column would have said 2 (add + delete) beside a panel listing 1
    // (a rename). Measured before the fix, not reasoned about.
    //
    // The reverse asymmetry is just as real and is why the flag is always
    // passed explicitly rather than omitted for the false case: `git log` is
    // porcelain and honours `diff.renames`, which has defaulted to *true*
    // since git 2.9, while `diff-tree` is plumbing and ignores it entirely.
    commitFile("base.txt", "l1\nl2\nl3\nl4\nl5\n", "c1");  // root

    ASSERT_TRUE(run({"checkout", "--quiet", "-b", "side"}));
    commitFile("side.txt", "side\n", "side commit");
    ASSERT_TRUE(run({"checkout", "--quiet", "main"}));
    commitFile("main.txt", "main\n", "main commit");
    ASSERT_TRUE(run({"merge", "--quiet", "--no-ff", "-m", "merge side", "side"}));

    ASSERT_TRUE(run({"mv", "base.txt", "moved.txt"}));
    ASSERT_TRUE(run({"commit", "--quiet", "-m", "rename base"}));

    // Oldest first: root, side, main, merge, rename.
    auto listed = run({"rev-list", "--reverse", "--all"});
    ASSERT_TRUE(listed);
    std::vector<ObjectId> commits;
    std::istringstream lines(listed->out);
    for (std::string line; std::getline(lines, line);) {
        if (!line.empty()) {
            commits.push_back(ObjectId::fromHex(line));
        }
    }
    ASSERT_EQ(commits.size(), 5u);

    DiffService diffs(*runner_, paths_);
    DiffOptions options;

    auto counts = diffs.commitFileCounts(commits, options, CancellationToken{});
    ASSERT_TRUE(counts) << counts.error().message;
    ASSERT_EQ(counts->size(), commits.size());

    // Keyed by oid, because `git log --no-walk` sorts by commit date rather
    // than honouring the order it was given -- indexing into the result as if
    // it mirrored the input would be a real bug that happened to pass here.
    std::map<std::string, std::uint32_t> byOid;
    for (const CommitFileCount& entry : *counts) {
        byOid[entry.commit.hex()] = entry.fileCount;
    }

    for (const ObjectId& commit : commits) {
        auto files = diffs.changedFiles(commit, options, CancellationToken{});
        ASSERT_TRUE(files) << files.error().message;
        ASSERT_TRUE(byOid.count(commit.hex())) << commit.hex() << " missing from the batch";
        EXPECT_EQ(byOid[commit.hex()], (*files)->size())
            << "batch and per-commit disagree for " << commit.hex();
    }

    // And the shapes are the ones the fixture set up, so a future change that
    // made *both* paths wrong in the same way would still be caught.
    const std::string rename = commits.back().hex();
    EXPECT_EQ(byOid[rename], 1u) << "a rename is one file, not an add plus a delete";
    EXPECT_EQ(byOid[commits.front().hex()], 1u) << "the root commit must not read as empty";
}

TEST_F(RealRepoTest, BatchFileCountsIgnoreTheRepositorysDiffRenamesSetting) {
    // Why rawRenameFlag() never returns "" and the flag is never omitted.
    //
    // Omitting it passes the test above, because that fixture leaves
    // `diff.renames` unset and git's porcelain default (true since 2.9)
    // happens to agree with what changedFiles() asks diff-tree for. A user
    // who has turned rename detection off in their own repository moves
    // `git log` and does not move `diff-tree` -- so the column would read 2
    // and the panel 1, for that user only, on their own machine. That is
    // exactly the class of bug a fixture has to be built to reproduce rather
    // than reasoned about, so this one sets the config.
    commitFile("original.txt", "l1\nl2\nl3\nl4\nl5\n", "c1");
    ASSERT_TRUE(run({"mv", "original.txt", "renamed.txt"}));
    ASSERT_TRUE(run({"commit", "--quiet", "-m", "rename it"}));
    ASSERT_TRUE(run({"config", "diff.renames", "false"}));

    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);
    const ObjectId oid = ObjectId::fromHex(head->out);

    DiffService diffs(*runner_, paths_);
    DiffOptions options;  // detectRenames defaults true -- the app's own setting wins.

    auto files = diffs.changedFiles(oid, options, CancellationToken{});
    ASSERT_TRUE(files) << files.error().message;
    auto counts = diffs.commitFileCounts({oid}, options, CancellationToken{});
    ASSERT_TRUE(counts) << counts.error().message;
    ASSERT_EQ(counts->size(), 1u);

    EXPECT_EQ((*files)->size(), 1u) << "diff-tree is plumbing and ignores diff.renames";
    EXPECT_EQ(counts->at(0).fileCount, (*files)->size())
        << "the batch must follow DiffOptions, not the repository's diff.renames";
}

TEST_F(RealRepoTest, BatchFileCountsOmitACommitGitCannotAnswerFor) {
    // Absent, not zero: the caller has to be able to tell "this commit
    // changed no files" from "this commit was never answered for", because
    // the second is what a cache should not remember.
    commitFile("a.txt", "one\n", "c1");
    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);

    DiffService diffs(*runner_, paths_);
    auto counts = diffs.commitFileCounts({}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(counts);
    EXPECT_TRUE(counts->empty()) << "an empty request must not run git at all";
}

TEST_F(RealRepoTest, DetectsAndReportsRenames) {
    commitFile("original.txt", "line1\nline2\nline3\nline4\nline5\n", "c1");
    ASSERT_TRUE(run({"mv", "original.txt", "renamed.txt"}));
    ASSERT_TRUE(run({"commit", "--quiet", "-m", "rename it"}));

    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);

    DiffService diffs(*runner_, paths_);
    auto files =
        diffs.changedFiles(ObjectId::fromHex(head->out), DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(files);
    ASSERT_EQ((*files)->size(), 1u);
    // A rename read as add+delete would lose the file's history in the UI.
    EXPECT_EQ((*files)->at(0).kind, FileChangeKind::Renamed);
    EXPECT_EQ((*files)->at(0).oldPath, "original.txt");
    EXPECT_EQ((*files)->at(0).path, "renamed.txt");
}

TEST_F(RealRepoTest, ReadsACleanRepoState) {
    commitFile("a.txt", "1\n", "c1");

    const RepoState state = RepoState::read(paths_);
    EXPECT_TRUE(state.isClean());
    EXPECT_FALSE(state.indexLocked);
    EXPECT_TRUE(state.describe().empty());
}

// preparedMessagePending: git has a message waiting for the Working Copy
// box. A merge (MERGE_HEAD) or a squash (SQUASH_MSG, which writes no
// MERGE_HEAD) counts; a cherry-pick conflict writes MERGE_MSG too, but it is
// finished by the conflict window's Continue, not by the box, so it does not
// (prepared-commit-message-spec.html section 01).
TEST_F(RealRepoTest, PreparedMessagePendingDuringAConflictedMerge) {
    commitFile("f.txt", "a\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "topic"}));
    commitFile("f.txt", "b\n", "topic change");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("f.txt", "c\n", "main change");
    EXPECT_FALSE(RepoState::read(paths_).preparedMessagePending);

    ASSERT_FALSE(run({"merge", "--no-ff", "-m", "Merge branch 'topic'", "topic"}));
    EXPECT_TRUE(RepoState::read(paths_).preparedMessagePending);
}

TEST_F(RealRepoTest, PreparedMessagePendingForAStagedSquashWithNoMergeHead) {
    commitFile("f.txt", "a\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "topic"}));
    commitFile("g.txt", "g\n", "topic adds g");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("h.txt", "h\n", "main adds h");
    ASSERT_TRUE(run({"merge", "--squash", "topic"}));

    const RepoState state = RepoState::read(paths_);
    ASSERT_EQ(state.flags & RepoState::Merge, 0u) << "a squash writes no MERGE_HEAD";
    EXPECT_TRUE(state.preparedMessagePending);
}

TEST_F(RealRepoTest, PreparedMessageNotPendingDuringACherryPickConflict) {
    commitFile("f.txt", "a\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "topic"}));
    commitFile("f.txt", "b\n", "topic change");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("f.txt", "c\n", "main change");
    ASSERT_FALSE(run({"cherry-pick", "topic"}));
    ASSERT_TRUE(std::filesystem::exists(repo_ / ".git" / "MERGE_MSG")) << "the case this pins";

    EXPECT_FALSE(RepoState::read(paths_).preparedMessagePending);
}

TEST_F(RealRepoTest, DetectsAConflictedMergeState) {
    // A real conflict, so the state detection is tested against what git actually
    // writes rather than against files we fabricated.
    commitFile("shared.txt", "base\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "left"}));
    commitFile("shared.txt", "left change\n", "left");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("shared.txt", "right change\n", "right");

    auto merge = run({"merge", "--no-commit", "left"});
    EXPECT_FALSE(merge) << "the merge was expected to conflict";
    if (!merge) {
        EXPECT_EQ(merge.error().code, GitError::Code::Conflict);
    }

    const RepoState state = RepoState::read(paths_);
    EXPECT_TRUE(state.inProgress());
    EXPECT_NE(state.flags & RepoState::Merge, 0u);
    EXPECT_NE(state.describe().find("Merge in progress"), std::string::npos);

    ASSERT_TRUE(run({"merge", "--abort"}));
    EXPECT_TRUE(RepoState::read(paths_).isClean());
}

TEST_F(RealRepoTest, DetectsAHeldIndexLockAndNeverRemovesIt) {
    commitFile("a.txt", "1\n", "c1");

    // Stand in for another git process (a terminal, an IDE, a hook).
    {
        std::ofstream lock(paths_.indexLockFile());
        lock << "held";
    }

    const RepoState state = RepoState::read(paths_);
    EXPECT_TRUE(state.indexLocked);

    OperationRunner operations(*runner_, paths_);
    CheckoutRequest request;
    request.target = "main";

    OperationOutcome outcome;
    operations.submit(makeCheckoutOperation(request),
                      [&outcome](OperationOutcome result) { outcome = std::move(result); });
    operations.drain();

    EXPECT_FALSE(outcome.succeeded);
    ASSERT_TRUE(outcome.error.has_value());
    EXPECT_EQ(outcome.error->code, GitError::Code::LockHeld);
    EXPECT_FALSE(outcome.choices.empty()) << "the user needs a way forward, e.g. Retry";
    // A fresh lock must never be offered for removal: deleting a live lock
    // corrupts the index.
    for (const OperationChoice& choice : outcome.choices) {
        EXPECT_NE(choice.kind, OperationChoice::Kind::RemoveLock)
            << "a lock this new must be assumed live";
    }
    // And it is still there: we refused, we did not clean up behind git's back.
    EXPECT_TRUE(std::filesystem::exists(paths_.indexLockFile()));

    std::filesystem::remove(paths_.indexLockFile());
}

TEST_F(RealRepoTest, RemoveStaleIndexLockDeletesALockOlderThanTheStaleThreshold) {
    commitFile("a.txt", "1\n", "c1");

    {
        std::ofstream lock(paths_.indexLockFile());
        lock << "held";
    }
    setMtimeOffset(paths_.indexLockFile(),
                   std::chrono::seconds(-(OperationRunner::kStaleLockSeconds + 1)));

    OperationRunner operations(*runner_, paths_);
    // Re-validated server-side, not trusted from the caller: the age check
    // above is done again inside removeStaleIndexLock() itself, against
    // whatever is on disk right now -- this test is what proves that
    // re-check actually runs and actually deletes when it agrees.
    EXPECT_TRUE(operations.removeStaleIndexLock());
    EXPECT_FALSE(std::filesystem::exists(paths_.indexLockFile()));
}

TEST_F(RealRepoTest, RemoveStaleIndexLockRefusesALockYoungerThanTheStaleThreshold) {
    commitFile("a.txt", "1\n", "c1");

    // Stand in for another git process still running -- no mtime backdating,
    // so this lock is as fresh as one created moments ago.
    {
        std::ofstream lock(paths_.indexLockFile());
        lock << "held";
    }

    OperationRunner operations(*runner_, paths_);
    EXPECT_FALSE(operations.removeStaleIndexLock())
        << "a lock this new must be assumed live, the same threshold preflight() uses";
    // Refused, not silently ignored: the lock is still exactly where it was.
    EXPECT_TRUE(std::filesystem::exists(paths_.indexLockFile()));

    std::filesystem::remove(paths_.indexLockFile());
}

TEST_F(RealRepoTest, RemoveStaleIndexLockSucceedsWhenThereIsNoLockToRemove) {
    commitFile("a.txt", "1\n", "c1");

    OperationRunner operations(*runner_, paths_);
    // Already gone by the time the user clicks the button (the other
    // process finished on its own) is success, not failure -- there is
    // nothing left to refuse.
    EXPECT_TRUE(operations.removeStaleIndexLock());
}

TEST_F(RealRepoTest, SwitchesBranches) {
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"branch", "target"}));

    OperationRunner operations(*runner_, paths_);
    CheckoutRequest request;
    request.target = "target";

    OperationOutcome outcome;
    operations.submit(makeCheckoutOperation(request),
                      [&outcome](OperationOutcome result) { outcome = std::move(result); });
    operations.drain();

    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    RefStore store(*runner_, paths_);
    auto head = store.readHead(CancellationToken{});
    ASSERT_TRUE(head);
    EXPECT_EQ(head->branchName, "target");
}

TEST_F(RealRepoTest, OffersRecoveryChoicesWhenSwitchingWouldLoseWork) {
    // The most common real-world checkout failure. The point of the test is that
    // the user is offered the two genuine recovery options (stash-and-retry,
    // force-discard) rather than raw git output. No Abort choice is pushed
    // for this case (CheckoutOp.cpp) -- CheckoutRecoveryDialogContent
    // (app_flutter) already draws a hardcoded Cancel action-bar button for
    // that, and filters an `abort` choice out of both its button row and
    // body list, so one would never be visible.
    commitFile("a.txt", "base\n", "c1");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "other"}));
    commitFile("a.txt", "other branch content\n", "c2");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));

    {
        std::ofstream out(repo_ / "a.txt");
        out << "uncommitted local edit\n";
    }

    OperationRunner operations(*runner_, paths_);
    CheckoutRequest request;
    request.target = "other";

    OperationOutcome outcome;
    operations.submit(makeCheckoutOperation(request),
                      [&outcome](OperationOutcome result) { outcome = std::move(result); });
    operations.drain();

    ASSERT_FALSE(outcome.succeeded);
    ASSERT_TRUE(outcome.error.has_value());
    EXPECT_EQ(outcome.error->code, GitError::Code::DirtyWorkTree);

    bool hasStash = false;
    bool hasForce = false;
    for (const OperationChoice& choice : outcome.choices) {
        hasStash = hasStash || choice.kind == OperationChoice::Kind::StashAndRetry;
        if (choice.kind == OperationChoice::Kind::ForceDiscard) {
            hasForce = true;
            EXPECT_TRUE(choice.destructive) << "discarding work must be labelled destructive";
        }
    }
    EXPECT_TRUE(hasStash);
    EXPECT_TRUE(hasForce);

    // Stash-and-retry must then actually work, and preserve the work in a stash.
    request.stashFirst = true;
    OperationOutcome retry;
    operations.submit(makeCheckoutOperation(request),
                      [&retry](OperationOutcome result) { retry = std::move(result); });
    operations.drain();

    ASSERT_TRUE(retry.succeeded) << (retry.error ? retry.error->detail : "");
    auto stashList = run({"stash", "list"});
    ASSERT_TRUE(stashList);
    EXPECT_FALSE(stashList->out.empty()) << "the user's work must be recoverable";
}

// M7: RefInfo::isGone is parsed from git's own `%(upstream:track)` `[gone]`
// marker (RefStore.cpp), but nothing had ever proven that marker actually
// reaches it against a real git binary -- every sidebar affordance built on
// top of isGone is decorative if this doesn't fire.
TEST_F(RealRepoTest, ReportsGoneWhenTheUpstreamBranchWasDeleted) {
    const std::filesystem::path remote = repo_.string() + "-bare-remote";
    std::filesystem::remove_all(remote);
    std::filesystem::create_directories(remote);
    GitCommand initBare(remote, {"init", "--quiet", "--bare"});
    initBare.timeout = std::chrono::seconds(30);
    ASSERT_TRUE(runner_->run(initBare, CancellationToken{}));
    extraDirs_.push_back(remote);

    ASSERT_TRUE(run({"remote", "add", "origin", remote.string()}));
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"push", "--quiet", "-u", "origin", "main"}));

    ASSERT_TRUE(run({"switch", "--quiet", "-c", "stale"}));
    // Deliberately not on main: a merged gone branch never exercises the
    // ForceDiscard retry path real users hit when git refuses `-d`.
    commitFile("b.txt", "unmerged\n", "only on stale");
    ASSERT_TRUE(run({"push", "--quiet", "-u", "origin", "stale"}));
    ASSERT_TRUE(run({"push", "--quiet", "origin", "--delete", "stale"}));
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    ASSERT_TRUE(run({"fetch", "--quiet", "--prune"}));

    RefStore store(*runner_, paths_);
    auto snapshot = store.load(CancellationToken{});
    ASSERT_TRUE(snapshot);

    const RefInfo* staleRef = nullptr;
    const RefInfo* mainRef = nullptr;
    for (const RefInfo& ref : (*snapshot)->refs) {
        if (ref.kind != RefKind::LocalBranch) {
            continue;
        }
        if (ref.shortName == "stale") {
            staleRef = &ref;
        } else if (ref.shortName == "main") {
            mainRef = &ref;
        }
    }
    ASSERT_NE(staleRef, nullptr);
    ASSERT_NE(mainRef, nullptr);

    EXPECT_TRUE(staleRef->isGone);
    // parseTrack() early-returns on "[gone]", so ahead/behind never populate --
    // a gone badge and an ahead/behind counter can never coexist on one row.
    EXPECT_EQ(staleRef->ahead, 0);
    EXPECT_EQ(staleRef->behind, 0);
    EXPECT_EQ(staleRef->upstream, "refs/remotes/origin/stale");

    EXPECT_FALSE(mainRef->isGone);
}

// M7: the mirror of the isGone test above, and it exists for the same reason
// that one does -- except this marker never reached RefInfo at all. Three Dart
// filters drop `refs/remotes/origin/HEAD` by RefInfo::isSymbolic (the sidebar's
// branch tree, the remote-counterpart index, and History's ref chips) and every
// one of them was dead code, because load()'s for-each-ref format never asked
// for %(symref) and nothing in src/ ever assigned the field. The visible result
// was a selectable, checkout-able sidebar row called `HEAD`.
//
// The Dart tests for those filters were green throughout: each hand-sets
// `isSymbolic: true` on its fixture -- a field production never set. Only a
// real git binary can tell the two apart, which is why this test is here and
// not one language layer up.
TEST_F(RealRepoTest, MarksTheRemotesHeadSymrefAsSymbolic) {
    const std::filesystem::path remote = repo_.string() + "-bare-remote";
    std::filesystem::remove_all(remote);
    std::filesystem::create_directories(remote);
    GitCommand initBare(remote, {"init", "--quiet", "--bare", "--initial-branch=main"});
    initBare.timeout = std::chrono::seconds(30);
    ASSERT_TRUE(runner_->run(initBare, CancellationToken{}));
    extraDirs_.push_back(remote);

    ASSERT_TRUE(run({"remote", "add", "origin", remote.string()}));
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"push", "--quiet", "-u", "origin", "main"}));

    // What `git clone` leaves behind, spelled explicitly: `--auto` would have to
    // agree with whatever default branch the bare repo happens to have, which is
    // a git-version-dependent detail this test has no stake in.
    ASSERT_TRUE(run({"remote", "set-head", "origin", "main"}));

    RefStore store(*runner_, paths_);
    auto snapshot = store.load(CancellationToken{});
    ASSERT_TRUE(snapshot);

    const RefInfo* remoteHead = nullptr;
    const RefInfo* remoteMain = nullptr;
    const RefInfo* localMain = nullptr;
    for (const RefInfo& ref : (*snapshot)->refs) {
        if (ref.kind == RefKind::RemoteBranch && ref.shortName == "origin/HEAD") {
            remoteHead = &ref;
        } else if (ref.kind == RefKind::RemoteBranch && ref.shortName == "origin/main") {
            remoteMain = &ref;
        } else if (ref.kind == RefKind::LocalBranch && ref.shortName == "main") {
            localMain = &ref;
        }
    }
    ASSERT_NE(remoteHead, nullptr) << "git still lists the symref; only its flag is at issue";
    ASSERT_NE(remoteMain, nullptr);
    ASSERT_NE(localMain, nullptr);

    EXPECT_TRUE(remoteHead->isSymbolic);

    // The other side of the assertion: an ordinary ref must not be swept up with
    // it, or the sidebar would lose the branches it is supposed to draw.
    EXPECT_FALSE(remoteMain->isSymbolic);
    EXPECT_FALSE(localMain->isSymbolic);

    // Both refs resolve to the same commit, which is exactly why the duplicate
    // row and the duplicate History chip looked plausible rather than broken.
    EXPECT_EQ(remoteHead->target.hex(), remoteMain->target.hex());
}

TEST_F(RealRepoTest, CreatesRenamesAndDeletesBranches) {
    commitFile("a.txt", "1\n", "c1");
    OperationRunner operations(*runner_, paths_);

    auto submitAndWait = [&operations](std::unique_ptr<Operation> operation) {
        OperationOutcome outcome;
        operations.submit(std::move(operation),
                          [&outcome](OperationOutcome result) { outcome = std::move(result); });
        operations.drain();
        return outcome;
    };

    CreateBranchRequest create;
    create.name = "feature/new-thing";
    auto created = submitAndWait(makeCreateBranchOperation(create));
    ASSERT_TRUE(created.succeeded) << (created.error ? created.error->detail : "");

    RenameBranchRequest rename;
    rename.from = "feature/new-thing";
    rename.to = "feature/renamed";
    auto renamed = submitAndWait(makeRenameBranchOperation(rename));
    ASSERT_TRUE(renamed.succeeded) << (renamed.error ? renamed.error->detail : "");

    DeleteBranchRequest remove;
    remove.entries = {DeleteBranchEntry::plain("feature/renamed")};
    auto deleted = submitAndWait(makeDeleteBranchOperation(remove));
    ASSERT_TRUE(deleted.succeeded) << (deleted.error ? deleted.error->detail : "");

    RefStore store(*runner_, paths_);
    auto snapshot = store.load(CancellationToken{});
    ASSERT_TRUE(snapshot);
    for (const RefInfo& ref : (*snapshot)->refs) {
        EXPECT_EQ(ref.shortName.find("feature/"), std::string::npos);
    }
}

// Sidebar multi-select delete (a QTreeView selection filtered down to real,
// non-HEAD local branches) hands every selected name to one DeleteBranchRequest
// rather than issuing one operation per branch -- this proves that request
// shape actually deletes all of them in a single `git branch -d a b c`.
TEST_F(RealRepoTest, DeletesMultipleBranchesInOneRequest) {
    commitFile("a.txt", "1\n", "c1");
    OperationRunner operations(*runner_, paths_);

    auto submitAndWait = [&operations](std::unique_ptr<Operation> operation) {
        OperationOutcome outcome;
        operations.submit(std::move(operation),
                          [&outcome](OperationOutcome result) { outcome = std::move(result); });
        operations.drain();
        return outcome;
    };

    for (const char* name : {"multi-a", "multi-b", "multi-c"}) {
        CreateBranchRequest create;
        create.name = name;
        auto created = submitAndWait(makeCreateBranchOperation(create));
        ASSERT_TRUE(created.succeeded) << (created.error ? created.error->detail : "");
    }

    DeleteBranchRequest remove;
    remove.entries = {DeleteBranchEntry::plain("multi-a"), DeleteBranchEntry::plain("multi-b"), DeleteBranchEntry::plain("multi-c")};
    auto deleted = submitAndWait(makeDeleteBranchOperation(remove));
    ASSERT_TRUE(deleted.succeeded) << (deleted.error ? deleted.error->detail : "");

    RefStore store(*runner_, paths_);
    auto snapshot = store.load(CancellationToken{});
    ASSERT_TRUE(snapshot);
    for (const RefInfo& ref : (*snapshot)->refs) {
        EXPECT_EQ(ref.shortName.find("multi-"), std::string::npos);
    }
}

TEST_F(RealRepoTest, RejectsAnInvalidBranchNameBeforeRunningGit) {
    commitFile("a.txt", "1\n", "c1");
    OperationRunner operations(*runner_, paths_);

    CreateBranchRequest create;
    create.name = "bad name with spaces";

    OperationOutcome outcome;
    operations.submit(makeCreateBranchOperation(create),
                      [&outcome](OperationOutcome result) { outcome = std::move(result); });
    operations.drain();

    EXPECT_FALSE(outcome.succeeded);
    ASSERT_TRUE(outcome.error.has_value());
    EXPECT_EQ(outcome.error->code, GitError::Code::InvalidArgument);
    // The message should name the branch, not echo git's internals.
    EXPECT_NE(outcome.error->message.find("bad name with spaces"), std::string::npos);
}

TEST_F(RealRepoTest, RefusesToDeleteAnUnmergedBranchWithoutConsent) {
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "unmerged"}));
    commitFile("b.txt", "only here\n", "unmerged work");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));

    OperationRunner operations(*runner_, paths_);
    DeleteBranchRequest remove;
    remove.entries = {DeleteBranchEntry::plain("unmerged")};

    OperationOutcome outcome;
    operations.submit(makeDeleteBranchOperation(remove),
                      [&outcome](OperationOutcome result) { outcome = std::move(result); });
    operations.drain();

    EXPECT_FALSE(outcome.succeeded);
    // The headline the user actually reads has to say what happened, not
    // fall back to classifyGitStderr's generic "Git reported an error" --
    // that string carries no information and sent a real user hunting
    // through a collapsed Details pane for git's own phrasing.
    EXPECT_NE(outcome.summary, "Git reported an error");
    // This fixture has no remote configured, so the remote-ref probe
    // (BranchOpsTest.cpp covers its branches directly against a fake runner)
    // finds nothing and the summary must say so honestly -- "fetch and try
    // again", not a claim that the branch was definitely never merged
    // anywhere, which is not something a local-only check can know.
    EXPECT_NE(outcome.summary.find("fetch"), std::string::npos);
    // The summary (drawn above the choice list in
    // DeleteBranchRecoveryDialogContent, via lastError.message) used to
    // promise the commits stay reachable through the reflog. `-D` drops the
    // branch's own reflog, so that was false; ruled 2026-10-21 (G1) to say
    // nothing about a way back rather than promise one.
    EXPECT_EQ(outcome.summary.find("reflog"), std::string::npos);
    bool offersForce = false;
    for (const OperationChoice& choice : outcome.choices) {
        if (choice.kind == OperationChoice::Kind::ForceDiscard) {
            offersForce = true;
            EXPECT_TRUE(choice.destructive);
        }
    }
    EXPECT_TRUE(offersForce);
}

// The scenario this whole check exists for: a PR merged on the remote (here,
// a second clone standing in for "someone else merged it on GitHub", which
// also deletes the source branch the way GitHub's "delete branch" button
// does) while this repository's own `main` never saw that merge directly,
// only through a later `fetch --prune`. `-d` cannot see past that -- it only
// checks reachability from local refs and from the branch's own upstream,
// and pruning is what removes that upstream from the local view, which is
// what actually makes `-d` fail here (verified against real git: as long as
// origin/feature still exists locally, unmoved, `-d` treats the branch as
// "merged into its own unchanged upstream" and succeeds even though HEAD
// never merged it -- pruning is required to reproduce the user-reported
// failure at all). The remote-ref probe can see past that failure, and must
// say so rather than defaulting to the destructive-sounding fallback.
TEST_F(RealRepoTest, ReportsSafeToDeleteWhenAnotherClonePushedTheMergeAndPrunedTheSource) {
    const std::filesystem::path remote = repo_.string() + "-bare-remote-safe";
    std::filesystem::remove_all(remote);
    std::filesystem::create_directories(remote);
    GitCommand initBare(remote, {"init", "--quiet", "--bare", "--initial-branch=main"});
    initBare.timeout = std::chrono::seconds(30);
    ASSERT_TRUE(runner_->run(initBare, CancellationToken{}));
    extraDirs_.push_back(remote);

    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"remote", "add", "origin", remote.string()}));
    ASSERT_TRUE(run({"push", "--quiet", "-u", "origin", "main"}));

    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("b.txt", "only on feature\n", "feature work");
    ASSERT_TRUE(run({"push", "--quiet", "-u", "origin", "feature"}));
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));

    // A second, independent clone merges, pushes, and deletes the source
    // branch on the remote -- repo_'s local `main` never sees that merge
    // except through a later `fetch`.
    const std::filesystem::path integrator = repo_.string() + "-integrator";
    std::filesystem::remove_all(integrator);
    extraDirs_.push_back(integrator);
    GitCommand clone(repo_.parent_path(),
                     {"clone", "--quiet", remote.string(), integrator.string()});
    clone.timeout = std::chrono::seconds(30);
    ASSERT_TRUE(runner_->run(clone, CancellationToken{}));

    auto runIntegrator = [&](std::vector<std::string> args) {
        GitCommand command(integrator, std::move(args));
        command.timeout = std::chrono::seconds(30);
        return runner_->run(command, CancellationToken{});
    };
    ASSERT_TRUE(runIntegrator({"config", "user.email", "test@example.invalid"}));
    ASSERT_TRUE(runIntegrator({"config", "user.name", "Test"}));
    ASSERT_TRUE(runIntegrator({"config", "commit.gpgsign", "false"}));
    ASSERT_TRUE(runIntegrator({"fetch", "--quiet", "origin", "feature"}));
    ASSERT_TRUE(
        runIntegrator({"merge", "--quiet", "--no-ff", "-m", "Merge feature", "origin/feature"}));
    ASSERT_TRUE(runIntegrator({"push", "--quiet", "origin", "main"}));
    ASSERT_TRUE(runIntegrator({"push", "--quiet", "origin", "--delete", "feature"}));

    // Bring repo_'s remote-tracking view up to date without touching its
    // local `main` -- exactly what "merged and its branch auto-deleted on
    // GitHub, haven't fetched yet" looks like. `--prune` is what removes the
    // local origin/feature ref this branch's `-d` check would otherwise be
    // satisfied by.
    ASSERT_TRUE(run({"fetch", "--quiet", "--prune", "origin"}));

    OperationRunner operations(*runner_, paths_);
    DeleteBranchRequest remove;
    remove.entries = {DeleteBranchEntry::plain("feature")};

    OperationOutcome outcome;
    operations.submit(makeDeleteBranchOperation(remove),
                      [&outcome](OperationOutcome result) { outcome = std::move(result); });
    operations.drain();

    EXPECT_FALSE(outcome.succeeded);
    EXPECT_NE(outcome.summary.find("origin/main"), std::string::npos);
    EXPECT_NE(outcome.summary.find("not lose"), std::string::npos);
}

// A6 (使用者裁示 2026-10-21): the delete dialogs warn *before* confirming,
// measured against the branch's own upstream -- the same base `git branch -d`
// uses when one is set (branch_merged()). No upstream, or a gone one, is
// `noReference`: no count, and the dialog goes straight to `-D` after a notice.
class BranchDeletionProbeTest : public RealRepoTest {
protected:
    void SetUp() override {
        RealRepoTest::SetUp();
        if (IsSkipped()) {
            return;
        }
        remote_ = repo_.string() + "-probe-remote";
        std::filesystem::remove_all(remote_);
        std::filesystem::create_directories(remote_);
        GitCommand initBare(remote_, {"init", "--quiet", "--bare", "--initial-branch=main"});
        initBare.timeout = std::chrono::seconds(30);
        ASSERT_TRUE(runner_->run(initBare, CancellationToken{}));
        extraDirs_.push_back(remote_);
        commitFile("a.txt", "1\n", "c1");
        ASSERT_TRUE(run({"remote", "add", "origin", remote_.string()}));
        ASSERT_TRUE(run({"push", "--quiet", "-u", "origin", "main"}));
    }

    std::string tipOf(const std::string& branch) {
        auto out = run({"rev-parse", "refs/heads/" + branch});
        EXPECT_TRUE(out);
        std::string oid = out ? out->out : std::string();
        while (!oid.empty() && (oid.back() == '\n' || oid.back() == '\r')) {
            oid.pop_back();
        }
        return oid;
    }

    BranchDeletionProbe probeOne(const RepoPaths& paths, const std::string& name) {
        BranchStore store(*runner_, paths);
        auto result = store.probeDeletion({name}, CancellationToken{});
        EXPECT_TRUE(result) << (result ? "" : result.error().message);
        if (!result || result->size() != 1) {
            ADD_FAILURE() << "expected exactly one probe";
            return BranchDeletionProbe::notFound(name);
        }
        return result->front();
    }

    bool deleteWithoutForce(const RepoPaths& paths, const std::string& name) {
        OperationRunner operations(*runner_, paths);
        DeleteBranchRequest remove;
        remove.entries = {DeleteBranchEntry::plain(name)};
        return submitAndWait(operations, makeDeleteBranchOperation(remove)).succeeded;
    }

    std::filesystem::path remote_;
};

TEST_F(BranchDeletionProbeTest, CountsCommitsNotOnTheUpstreamAgainstTheResolvedTip) {
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "ahead"}));
    commitFile("b.txt", "pushed\n", "pushed");
    ASSERT_TRUE(run({"push", "--quiet", "-u", "origin", "ahead"}));
    commitFile("c.txt", "local 1\n", "local 1");
    commitFile("d.txt", "local 2\n", "local 2");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));

    const BranchDeletionProbe probe = probeOne(paths_, "ahead");

    EXPECT_EQ(probe.state, BranchDeletionProbe::State::Counted);
    EXPECT_EQ(probe.unsyncedCount, 2);
    EXPECT_EQ(probe.tipOid, tipOf("ahead"));
    EXPECT_EQ(probe.upstream, "refs/remotes/origin/ahead");
}

TEST_F(BranchDeletionProbeTest, ASyncedBranchMergedIntoHeadCountsZeroAndDeletesWithoutForce) {
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "merged"}));
    ASSERT_TRUE(run({"push", "--quiet", "-u", "origin", "merged"}));
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));

    const BranchDeletionProbe probe = probeOne(paths_, "merged");

    EXPECT_EQ(probe.state, BranchDeletionProbe::State::Counted);
    EXPECT_EQ(probe.unsyncedCount, 0);
    EXPECT_TRUE(deleteWithoutForce(paths_, "merged"));
}

// git's branch_merged() compares against the upstream when one is set, not
// HEAD: a branch HEAD never merged still deletes with `-d` once its upstream
// holds every commit. That is why a zero count may be sent as `-d`.
TEST_F(BranchDeletionProbeTest, ASyncedBranchHeadNeverMergedCountsZeroAndDeletesWithoutForce) {
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "synced"}));
    commitFile("b.txt", "only on synced\n", "only on synced");
    ASSERT_TRUE(run({"push", "--quiet", "-u", "origin", "synced"}));
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));

    const BranchDeletionProbe probe = probeOne(paths_, "synced");

    EXPECT_EQ(probe.state, BranchDeletionProbe::State::Counted);
    EXPECT_EQ(probe.unsyncedCount, 0);
    EXPECT_TRUE(deleteWithoutForce(paths_, "synced"));
}

TEST_F(BranchDeletionProbeTest, AGoneUpstreamIsNoReference) {
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "stale"}));
    commitFile("b.txt", "only on stale\n", "only on stale");
    ASSERT_TRUE(run({"push", "--quiet", "-u", "origin", "stale"}));
    ASSERT_TRUE(run({"push", "--quiet", "origin", "--delete", "stale"}));
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    ASSERT_TRUE(run({"fetch", "--quiet", "--prune"}));

    const BranchDeletionProbe probe = probeOne(paths_, "stale");

    EXPECT_EQ(probe.state, BranchDeletionProbe::State::NoReference);
    EXPECT_EQ(probe.tipOid, tipOf("stale")) << "the -D that follows still needs a tip to check";
}

TEST_F(BranchDeletionProbeTest, NoUpstreamIsNoReference) {
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "local-only"}));
    commitFile("b.txt", "local\n", "local");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));

    const BranchDeletionProbe probe = probeOne(paths_, "local-only");

    EXPECT_EQ(probe.state, BranchDeletionProbe::State::NoReference);
    EXPECT_EQ(probe.tipOid, tipOf("local-only"));
}

TEST_F(BranchDeletionProbeTest, ABranchThatNoLongerExistsIsNotFound) {
    ASSERT_TRUE(run({"branch", "doomed"}));
    ASSERT_TRUE(run({"branch", "-D", "doomed"}));

    const BranchDeletionProbe probe = probeOne(paths_, "doomed");

    EXPECT_EQ(probe.state, BranchDeletionProbe::State::NotFound);
    EXPECT_TRUE(probe.tipOid.empty());
}

// The probe matches names exactly: `refs/heads/feat` must not also answer for
// `refs/heads/feat/x`, which for-each-ref's prefix matching would list.
TEST_F(BranchDeletionProbeTest, AnswersEachRequestedNameOnceAndInOrder) {
    ASSERT_TRUE(run({"branch", "feat/x"}));
    ASSERT_TRUE(run({"branch", "zeta"}));

    BranchStore store(*runner_, paths_);
    auto result = store.probeDeletion({"zeta", "feat", "feat/x"}, CancellationToken{});
    ASSERT_TRUE(result) << result.error().message;
    ASSERT_EQ(result->size(), 3u);
    EXPECT_EQ((*result)[0].name, "zeta");
    EXPECT_EQ((*result)[0].state, BranchDeletionProbe::State::NoReference);
    EXPECT_EQ((*result)[1].name, "feat");
    EXPECT_EQ((*result)[1].state, BranchDeletionProbe::State::NotFound);
    EXPECT_EQ((*result)[2].name, "feat/x");
    EXPECT_EQ((*result)[2].state, BranchDeletionProbe::State::NoReference);
}

TEST_F(BranchDeletionProbeTest, ALinkedWorktreeProbesAndDeletesTheSameWay) {
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "synced"}));
    commitFile("b.txt", "only on synced\n", "only on synced");
    ASSERT_TRUE(run({"push", "--quiet", "-u", "origin", "synced"}));
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    const std::filesystem::path linked = repo_.string() + "-probe-linked";
    std::filesystem::remove_all(linked);
    extraDirs_.push_back(linked);
    ASSERT_TRUE(run({"worktree", "add", "--quiet", "--detach", linked.string()}));
    const RepoPaths linkedPaths(linked, repo_ / ".git" / "worktrees" / linked.filename(),
                                repo_ / ".git");

    const BranchDeletionProbe probe = probeOne(linkedPaths, "synced");

    EXPECT_EQ(probe.state, BranchDeletionProbe::State::Counted);
    EXPECT_EQ(probe.unsyncedCount, 0);
    EXPECT_TRUE(deleteWithoutForce(linkedPaths, "synced"));
}

TEST_F(BranchDeletionProbeTest, AForcedDeleteWithTheProbedTipDeletesAlongsideAPlainOne) {
    ASSERT_TRUE(run({"branch", "merged"}));
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "unsynced"}));
    commitFile("b.txt", "local\n", "local");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    const BranchDeletionProbe probe = probeOne(paths_, "unsynced");
    ASSERT_EQ(probe.state, BranchDeletionProbe::State::NoReference);

    OperationRunner operations(*runner_, paths_);
    DeleteBranchRequest remove;
    remove.entries = {DeleteBranchEntry::plain("merged"), DeleteBranchEntry::forced("unsynced", probe.tipOid)};
    const OperationOutcome outcome = submitAndWait(operations, makeDeleteBranchOperation(remove));

    EXPECT_TRUE(outcome.succeeded) << outcome.summary;
    EXPECT_FALSE(run({"rev-parse", "--verify", "--quiet", "refs/heads/merged"}));
    EXPECT_FALSE(run({"rev-parse", "--verify", "--quiet", "refs/heads/unsynced"}));
}

TEST_F(BranchDeletionProbeTest, AForcedDeleteRefusesABranchThatMovedAfterTheProbe) {
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "unsynced"}));
    commitFile("b.txt", "local\n", "local");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    const BranchDeletionProbe probe = probeOne(paths_, "unsynced");

    // Someone commits to the branch after the user read the count.
    ASSERT_TRUE(run({"switch", "--quiet", "unsynced"}));
    commitFile("c.txt", "never counted\n", "never counted");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));

    OperationRunner operations(*runner_, paths_);
    DeleteBranchRequest remove;
    remove.entries = {DeleteBranchEntry::forced("unsynced", probe.tipOid)};
    const OperationOutcome outcome = submitAndWait(operations, makeDeleteBranchOperation(remove));

    EXPECT_FALSE(outcome.succeeded);
    ASSERT_TRUE(outcome.error.has_value());
    EXPECT_EQ(outcome.error->code, GitError::Code::StaleBranchTip);
    EXPECT_TRUE(run({"rev-parse", "--verify", "--quiet", "refs/heads/unsynced"}));
}

TEST_F(RealRepoTest, CancelsAReadOnlyWalkPromptly) {
    for (int i = 0; i < 40; ++i) {
        commitFile("a.txt", std::to_string(i) + "\n", "c" + std::to_string(i));
    }

    CancellationSource source;
    source.cancel();  // Cancelled before it starts.

    HistoryProvider provider(*runner_, paths_);
    auto result = provider.walk(HistoryQuery{}, nullptr, source.token());

    ASSERT_FALSE(result);
    EXPECT_EQ(result.error().code, GitError::Code::Cancelled);
}

TEST_F(RealRepoTest, HonoursAMaxCountLimit) {
    for (int i = 0; i < 10; ++i) {
        commitFile("a.txt", std::to_string(i) + "\n", "c" + std::to_string(i));
    }

    HistoryQuery query;
    query.maxCount = 4;

    HistoryProvider provider(*runner_, paths_);
    auto snapshot = provider.walk(query, nullptr, CancellationToken{});
    ASSERT_TRUE(snapshot);
    EXPECT_EQ((*snapshot)->rowCount(), 4u);
}

// readHead() reads HEAD's oid and its symbolic name out of a single
// `git rev-parse --revs-only HEAD --symbolic-full-name HEAD`, and tells the two
// apart by whether the second line is the literal string "HEAD". That is a
// detail of git's own output, so these two cases are asserted against a real
// git rather than only against FakeProcessRunner -- RefStoreHeadTest.cpp pins
// the parsing and the invocation count, but a fake cannot notice if a future
// git prints something else. The unborn third case is
// HandlesAnEmptyRepositoryWithoutError, below.
TEST_F(RealRepoTest, ReadsABranchHeadFromRealGit) {
    commitFile("a.txt", "one\n", "first");

    RefStore store(*runner_, paths_);
    auto head = store.readHead(CancellationToken{});
    ASSERT_TRUE(head) << head.error().message;
    EXPECT_EQ(head->kind, HeadInfo::Kind::Branch);
    EXPECT_EQ(head->fullRef, "refs/heads/main");
    EXPECT_EQ(head->branchName, "main");

    auto expected = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(expected);
    EXPECT_EQ(head->target.hex(), expected->out);
}

TEST_F(RealRepoTest, ReadsADetachedHeadFromRealGit) {
    commitFile("a.txt", "one\n", "first");
    ASSERT_TRUE(run({"checkout", "--quiet", "--detach"}));

    RefStore store(*runner_, paths_);
    auto head = store.readHead(CancellationToken{});
    ASSERT_TRUE(head) << head.error().message;
    EXPECT_EQ(head->kind, HeadInfo::Kind::Detached);
    EXPECT_TRUE(head->branchName.empty());
    EXPECT_TRUE(head->fullRef.empty());

    // The oid still has to be right: detaching must not cost the caller the
    // commit HEAD is sitting on.
    auto expected = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(expected);
    EXPECT_EQ(head->target.hex(), expected->out);
}

TEST_F(RealRepoTest, HandlesAnEmptyRepositoryWithoutError) {
    // No commits at all. A fresh `git init` must open cleanly rather than
    // reporting a failure the user cannot act on.
    RefStore store(*runner_, paths_);
    auto head = store.readHead(CancellationToken{});
    ASSERT_TRUE(head) << head.error().message;
    EXPECT_EQ(head->kind, HeadInfo::Kind::Unborn);

    HistoryProvider provider(*runner_, paths_);
    auto snapshot = provider.walk(HistoryQuery{}, nullptr, CancellationToken{});
    // rev-list on an unborn HEAD produces no rows; either an empty snapshot or a
    // clean error is acceptable, but it must not hang or crash.
    if (snapshot) {
        EXPECT_EQ((*snapshot)->rowCount(), 0u);
    }
}

TEST_F(RealRepoTest, ReadsUnicodeAndSpacedPathsCorrectly) {
    // core.quotepath=false plus -z output is what makes this work; without both,
    // these paths come back octal-escaped or split apart.
    commitFile("caf\xc3\xa9 menu.txt", "content\n", "add unicode path");

    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);

    DiffService diffs(*runner_, paths_);
    auto files =
        diffs.changedFiles(ObjectId::fromHex(head->out), DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(files);
    ASSERT_EQ((*files)->size(), 1u);
    EXPECT_EQ((*files)->at(0).path, "caf\xc3\xa9 menu.txt");
}

// --- M1: working-copy status, staging and commit ---------------------------

// The untracked list must be exactly what `--untracked-files=all` reports,
// whatever way the reader gets there: every file inside an untracked
// directory at any depth, nothing .gitignore'd, a directory holding only
// ignored files absent, an embedded repository as one `dir/` entry, and
// paths with spaces and non-ASCII intact. Measured on microsoft/vscode
// (20,951 files, none untracked): `=all` 450-710 ms, `=normal` 30 ms.
TEST_F(RealRepoTest, WorkingCopyUntrackedListMatchesUntrackedFilesAll) {
    commitFile(".gitignore", "*.log\n", "ignore");
    const auto write = [this](const std::filesystem::path& rel) {
        std::filesystem::create_directories((repo_ / rel).parent_path());
        std::ofstream(repo_ / rel) << "x\n";
    };
    write("top.txt");
    write("u/x");
    write("u/v/w/y");
    write("u/z.log");
    write(std::filesystem::path(u8"u2 空白/檔 案.txt"));
    write("onlyignored/a.log");
    write("g[1]/f");
    write("g1/decoy");
    std::filesystem::create_directories(repo_ / "u" / "nested");
    ASSERT_TRUE(run({"init", "--quiet", (repo_ / "u" / "nested").string()}));

    auto all = run({"status", "--porcelain=v2", "-z", "--untracked-files=all"});
    ASSERT_TRUE(all && all->succeeded());
    std::vector<std::string> expected;
    std::size_t start = 0;
    const std::string& out = all->out;
    while (start < out.size()) {
        const std::size_t end = std::min(out.find('\0', start), out.size());
        const std::string record = out.substr(start, end - start);
        if (record.rfind("? ", 0) == 0) {
            expected.push_back(record.substr(2));
        }
        start = end + 1;
    }
    ASSERT_EQ(expected.size(), 7u) << "fixture: top.txt, u/x, u/v/w/y, u/nested/, u2 空白/檔 案.txt, "
                                      "g[1]/f, g1/decoy";

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status) << status.error().message;
    std::vector<std::string> actual;
    for (const WorkingCopyEntry* entry : (*status)->untracked()) {
        actual.push_back(entry->path);
    }
    std::sort(expected.begin(), expected.end());
    std::sort(actual.begin(), actual.end());
    EXPECT_EQ(actual, expected);
}

TEST_F(RealRepoTest, WorkingCopyStatusReportsStagedUnstagedAndUntracked) {
    commitFile("a.txt", "one\n", "c1");

    // A staged modification with a further unstaged edit on top of it.
    {
        std::ofstream out(repo_ / "a.txt");
        out << "one\nstaged\n";
    }
    ASSERT_TRUE(run({"add", "a.txt"}));
    {
        std::ofstream out(repo_ / "a.txt", std::ios::app);
        out << "unstaged\n";
    }

    // An untracked file, never added.
    {
        std::ofstream out(repo_ / "new.txt");
        out << "new\n";
    }

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status) << status.error().message;

    ASSERT_EQ((*status)->entries.size(), 2u);

    const auto staged = (*status)->staged();
    ASSERT_EQ(staged.size(), 1u);
    EXPECT_EQ(staged[0]->path, "a.txt");
    EXPECT_TRUE(staged[0]->staged);
    EXPECT_TRUE(staged[0]->hasUnstagedChange);
    EXPECT_EQ(staged[0]->indexStatus, FileChangeKind::Modified);
    EXPECT_EQ(staged[0]->worktreeStatus, FileChangeKind::Modified);

    const auto untracked = (*status)->untracked();
    ASSERT_EQ(untracked.size(), 1u);
    EXPECT_EQ(untracked[0]->path, "new.txt");
    EXPECT_TRUE(untracked[0]->untracked);
}

/// Regression for #77: a background status read must not take git's
/// *optional* index lock.
///
/// Writes go through OperationRunner's single serial thread, so two writes
/// can never collide -- but Session::refreshWorkingCopy() posts to
/// sharedReadPool(), a different pool entirely, and
/// submitWorkingCopyOperation() emits its FINISHED event *before* kicking
/// that refresh off. So a caller that reacts to the event by starting the
/// next operation races the refresh, and a plain `git status` rewrites the
/// index (taking .git/index.lock) whenever stat info has gone stale. The
/// loser gets GitError::Code::LockHeld, "Another Git process appears to be
/// running in this repository".
///
/// Asserted on the index's *bytes* rather than its mtime: filesystem
/// timestamp granularity varies (HFS+ is 1s), so an mtime comparison can
/// pass on a fast machine for the wrong reason.
TEST_F(RealRepoTest, StatusReadDoesNotRewriteTheIndex) {
    // Enough files that git has real stat work to do, and a back-dated mtime
    // on each so the cached stat info is guaranteed stale -- without this git
    // has no reason to want to rewrite the index and the test would pass
    // vacuously, before *and* after the fix.
    for (int i = 0; i < 40; ++i) {
        const std::string name = "f" + std::to_string(i) + ".txt";
        std::ofstream(repo_ / name) << "content " << i << "\n";
    }
    ASSERT_TRUE(run({"add", "-A"}));
    ASSERT_TRUE(run({"commit", "--quiet", "-m", "many files"}));
    for (int i = 0; i < 40; ++i) {
        const std::string name = "f" + std::to_string(i) + ".txt";
        std::filesystem::last_write_time(
            repo_ / name,
            std::filesystem::file_time_type::clock::now() - std::chrono::hours(24 * 365));
    }

    const auto readIndexBytes = [this]() {
        std::ifstream in(repo_ / ".git" / "index", std::ios::binary);
        return std::string((std::istreambuf_iterator<char>(in)),
                           std::istreambuf_iterator<char>());
    };
    const std::string before = readIndexBytes();
    ASSERT_FALSE(before.empty());

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status) << status.error().message;

    EXPECT_EQ(readIndexBytes(), before)
        << "a status read rewrote .git/index, which means it took the index "
           "lock -- any concurrent write operation would have failed with "
           "LockHeld. See GitCommand::globalFlags()'s --no-optional-locks.";
}

/// `git diff` refreshes the index when it ends if it found a stat-dirty entry
/// whose content had not changed, and `--no-optional-locks` does not stop it.
/// `git apply --cached` leaves exactly that entry behind, which is how the
/// refresh after a hunk stage cost the next unstage its index.lock (#194).
TEST_F(RealRepoTest, WorkTreeDiffOfAStatDirtyFileDoesNotRewriteTheIndex) {
    commitFile("single.txt", "a\nb\nc\n", "c1");
    std::filesystem::last_write_time(
        repo_ / "single.txt",
        std::filesystem::file_time_type::clock::now() - std::chrono::hours(24 * 365));

    const auto readIndexBytes = [this]() {
        std::ifstream in(repo_ / ".git" / "index", std::ios::binary);
        return std::string((std::istreambuf_iterator<char>(in)),
                           std::istreambuf_iterator<char>());
    };
    const std::string before = readIndexBytes();
    ASSERT_FALSE(before.empty());

    DiffService diffs(*runner_, paths_);
    const auto diff =
        diffs.workingTreeDiff(/*staged=*/false, {"single.txt"}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(diff) << diff.error().message;
    EXPECT_TRUE((*diff)->files.empty());

    EXPECT_EQ(readIndexBytes(), before)
        << "a work-tree diff rewrote .git/index, which means it took the index "
           "lock. See GitCommand::globalFlags()'s diff.autoRefreshIndex.";
}

/// The same refresh through the status read's `--numstat` pass, which runs only
/// when status lists an unstaged file: hence the second, really modified file.
TEST_F(RealRepoTest, StatusReadWithAStatDirtyFileDoesNotRewriteTheIndex) {
    commitFile("single.txt", "a\nb\nc\n", "c1");
    commitFile("changed.txt", "one\n", "c2");
    std::filesystem::last_write_time(
        repo_ / "single.txt",
        std::filesystem::file_time_type::clock::now() - std::chrono::hours(24 * 365));
    std::ofstream(repo_ / "changed.txt") << "one\ntwo\n";

    const auto readIndexBytes = [this]() {
        std::ifstream in(repo_ / ".git" / "index", std::ios::binary);
        return std::string((std::istreambuf_iterator<char>(in)),
                           std::istreambuf_iterator<char>());
    };
    const std::string before = readIndexBytes();
    ASSERT_FALSE(before.empty());

    WorkingCopyStatusReader reader(*runner_, paths_);
    const auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status) << status.error().message;
    ASSERT_EQ((*status)->entries.size(), 1u);

    EXPECT_EQ(readIndexBytes(), before)
        << "a status read rewrote .git/index, which means it took the index "
           "lock. See GitCommand::globalFlags()'s diff.autoRefreshIndex.";
}

TEST_F(RealRepoTest, WorkingCopyStatusDetectsARenameStagedForCommit) {
    commitFile("original.txt", "line1\nline2\nline3\nline4\nline5\n", "c1");
    ASSERT_TRUE(run({"mv", "original.txt", "renamed.txt"}));
    ASSERT_TRUE(run({"add", "-A"}));

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status) << status.error().message;

    ASSERT_EQ((*status)->entries.size(), 1u);
    const WorkingCopyEntry& entry = (*status)->entries[0];
    EXPECT_TRUE(entry.staged);
    EXPECT_EQ(entry.indexStatus, FileChangeKind::Renamed);
    EXPECT_EQ(entry.oldPath, "original.txt");
    EXPECT_EQ(entry.path, "renamed.txt");
    EXPECT_GT(entry.similarity, 0);
}

// ---------------------------------------------------------------------------
// Per-file line counts (spec page 03's `+34 −12` badges).
//
// `git status --porcelain=v2` carries no line counts at all, so read() runs two
// extra `--numstat` passes and joins them onto the status entries by path. The
// tests below pin the four ways that join can silently produce a wrong number
// rather than an error: a file that is on both sides at once, a rename (whose
// `-z` output spends three records where every other kind spends one), a binary
// blob (numstat prints `-`, not a number), and an untracked file (which `git
// diff` cannot see at all, so its count comes from reading the file).
// ---------------------------------------------------------------------------

TEST_F(RealRepoTest, WorkingCopyStatusCountsUnstagedLines) {
    commitFile("a.txt", "l1\nl2\nl3\n", "base");
    {
        std::ofstream out(repo_ / "a.txt", std::ios::trunc);
        out << "l1\nl2 changed\nl3\nl4\n";
    }

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status) << status.error().message;
    ASSERT_EQ((*status)->entries.size(), 1u);

    const WorkingCopyEntry& e = (*status)->entries.front();
    EXPECT_EQ(e.unstagedAdded, 2u);    // "l2 changed" and "l4"
    EXPECT_EQ(e.unstagedRemoved, 1u);  // "l2"
    EXPECT_EQ(e.stagedAdded, 0u);
    EXPECT_EQ(e.stagedRemoved, 0u);
}

TEST_F(RealRepoTest, WorkingCopyStatusCountsStagedLines) {
    commitFile("a.txt", "l1\nl2\nl3\n", "base");
    {
        std::ofstream out(repo_ / "a.txt", std::ios::trunc);
        out << "l1\nl2\nl3\nl4\nl5\n";
    }
    ASSERT_TRUE(run({"add", "a.txt"}));

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status) << status.error().message;
    ASSERT_EQ((*status)->entries.size(), 1u);

    const WorkingCopyEntry& e = (*status)->entries.front();
    EXPECT_EQ(e.stagedAdded, 2u);
    EXPECT_EQ(e.stagedRemoved, 0u);
    EXPECT_EQ(e.unstagedAdded, 0u);
    EXPECT_EQ(e.unstagedRemoved, 0u);
}

/// The data source for the file list's "partly staged" signal: one path, one
/// status entry, but two independent pairs of counts. A single pair of fields
/// could not express this at all, which is why there are four.
TEST_F(RealRepoTest, WorkingCopyStatusCountsBothSidesOfAPartiallyStagedFile) {
    commitFile("a.txt", "l1\nl2\nl3\n", "base");
    {
        std::ofstream out(repo_ / "a.txt", std::ios::trunc);
        out << "l1\nl2\nl3\nstaged1\nstaged2\n";
    }
    ASSERT_TRUE(run({"add", "a.txt"}));
    {
        std::ofstream out(repo_ / "a.txt", std::ios::app);
        out << "unstaged1\n";
    }

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status) << status.error().message;
    ASSERT_EQ((*status)->entries.size(), 1u);

    const WorkingCopyEntry& e = (*status)->entries.front();
    EXPECT_TRUE(e.staged);
    EXPECT_TRUE(e.hasUnstagedChange);
    EXPECT_EQ(e.stagedAdded, 2u);
    EXPECT_EQ(e.stagedRemoved, 0u);
    EXPECT_EQ(e.unstagedAdded, 1u);
    EXPECT_EQ(e.unstagedRemoved, 0u);
}

/// The one that catches a one-record-per-entry loop. Under `-z`, numstat spends
/// **three** records on a rename (an empty path field, then the old path, then
/// the new one) where every other kind spends one. A loop that advances by a
/// single record reads the old path as the *next* entry's counts, so every
/// count after the first rename is wrong -- and wrong silently, as a plausible
/// number rather than an error.
///
/// `zzz.txt` exists purely to sort after the renamed path, so there is
/// something for a mis-advanced loop to corrupt.
TEST_F(RealRepoTest, WorkingCopyStatusCountsLinesAfterARenameInTheSameBatch) {
    commitFile("aaa.txt", "l1\nl2\nl3\nl4\nl5\n", "c1");
    commitFile("zzz.txt", "z1\nz2\nz3\n", "c2");

    ASSERT_TRUE(run({"mv", "aaa.txt", "bbb.txt"}));
    {
        std::ofstream out(repo_ / "bbb.txt", std::ios::app);
        out << "l6\nl7\n";
    }
    {
        std::ofstream out(repo_ / "zzz.txt", std::ios::app);
        out << "z4\nz5\nz6\n";
    }
    ASSERT_TRUE(run({"add", "-A"}));

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status) << status.error().message;

    const WorkingCopyEntry* renamed = nullptr;
    const WorkingCopyEntry* trailing = nullptr;
    for (const WorkingCopyEntry& e : (*status)->entries) {
        if (e.path == "bbb.txt") renamed = &e;
        if (e.path == "zzz.txt") trailing = &e;
    }
    ASSERT_NE(renamed, nullptr);
    ASSERT_NE(trailing, nullptr);

    EXPECT_EQ(renamed->oldPath, "aaa.txt");
    EXPECT_EQ(renamed->stagedAdded, 2u);
    EXPECT_EQ(renamed->stagedRemoved, 0u);

    // The assertion the mis-advanced loop fails.
    EXPECT_EQ(trailing->stagedAdded, 3u)
        << "the entry after a rename got the wrong count -- numstat's -z output "
           "spends three records on a rename, and the join loop consumed only one";
    EXPECT_EQ(trailing->stagedRemoved, 0u);
}

/// numstat prints `-` for both fields of a binary blob. Left at 0 rather than
/// parsed, and the UI draws no badge for 0 -- a `+0` would claim a measurement
/// that was never made.
TEST_F(RealRepoTest, WorkingCopyStatusLeavesBinaryFileCountsAtZero) {
    {
        std::ofstream out(repo_ / "blob.bin", std::ios::binary);
        const char bytes[] = {'\x00', '\x01', '\x02', '\x00', '\xff'};
        out.write(bytes, sizeof(bytes));
    }
    ASSERT_TRUE(run({"add", "blob.bin"}));

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status) << status.error().message;
    ASSERT_EQ((*status)->entries.size(), 1u);

    const WorkingCopyEntry& e = (*status)->entries.front();
    EXPECT_EQ(e.stagedAdded, 0u);
    EXPECT_EQ(e.stagedRemoved, 0u);
}

/// `git diff` cannot see an untracked file at all -- it is in neither the index
/// nor HEAD -- so numstat reports nothing for one and the count has to come
/// from reading the file. "Added lines" is its line count; nothing is removed.
TEST_F(RealRepoTest, WorkingCopyStatusCountsAnUntrackedTextFilesLines) {
    commitFile("a.txt", "l1\n", "base");
    {
        std::ofstream out(repo_ / "fresh.txt");
        out << "n1\nn2\nn3\nn4\n";
    }

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status) << status.error().message;

    const auto untracked = (*status)->untracked();
    ASSERT_EQ(untracked.size(), 1u);
    EXPECT_EQ(untracked[0]->path, "fresh.txt");
    EXPECT_EQ(untracked[0]->unstagedAdded, 4u);
    EXPECT_EQ(untracked[0]->unstagedRemoved, 0u);
}

/// Same rule as a tracked binary blob: no number rather than a wrong one.
/// Detected with detectTextTraits(), the same NUL-byte test the conflict
/// surfaces already use.
TEST_F(RealRepoTest, WorkingCopyStatusLeavesAnUntrackedBinaryFileAtZero) {
    commitFile("a.txt", "l1\n", "base");
    {
        std::ofstream out(repo_ / "fresh.bin", std::ios::binary);
        const char bytes[] = {'n', '1', '\n', '\x00', 'n', '2', '\n'};
        out.write(bytes, sizeof(bytes));
    }

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status) << status.error().message;

    const auto untracked = (*status)->untracked();
    ASSERT_EQ(untracked.size(), 1u);
    EXPECT_EQ(untracked[0]->unstagedAdded, 0u);
    EXPECT_EQ(untracked[0]->unstagedRemoved, 0u);
}

/// The size cap exists so that `--untracked-files=all` in a repository with an
/// unbuilt output directory cannot turn one status refresh into hundreds of
/// megabytes of reads. Over the cap the file gets no count, exactly like a
/// binary one.
TEST_F(RealRepoTest, WorkingCopyStatusLeavesAnOversizedUntrackedFileAtZero) {
    commitFile("a.txt", "l1\n", "base");
    {
        std::ofstream out(repo_ / "huge.txt");
        const std::string line(63, 'x');
        // kUntrackedLineCountByteCap is 1 MiB; 20k * 64B = 1.28 MiB.
        for (int i = 0; i < 20000; ++i) {
            out << line << "\n";
        }
    }

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status) << status.error().message;

    const auto untracked = (*status)->untracked();
    ASSERT_EQ(untracked.size(), 1u);
    EXPECT_EQ(untracked[0]->unstagedAdded, 0u)
        << "an untracked file over the byte cap must get no count at all, not a "
           "partial one -- a partial count is a wrong number, not a missing one";
}

/// The cache exists so a refresh that changes nothing about an untracked file
/// does not read that file again. Counted, not `any`-ed: a cache that read the
/// file twice and answered correctly both times is indistinguishable from a
/// working one by the line count alone.
///
/// The mtime is pushed into the past on purpose. Every filesystem this runs on
/// has sub-second timestamps, but `store()` refuses a file whose mtime is not
/// strictly older than the start of the pass, and a test that relies on three
/// git subprocesses taking longer than one timestamp tick is a test that fails
/// on whatever filesystem rounds to a second.
TEST_F(RealRepoTest, WorkingCopyStatusReusesAnUnchangedUntrackedFilesLineCount) {
    commitFile("a.txt", "l1\n", "base");
    const std::filesystem::path fresh = repo_ / "fresh.txt";
    {
        std::ofstream out(fresh);
        out << "n1\nn2\nn3\n";
    }
    setMtimeOffset(fresh, std::chrono::seconds(-10));

    WorkingCopyStatusReader reader(*runner_, paths_);

    auto first = reader.read(CancellationToken{});
    ASSERT_TRUE(first) << first.error().message;
    ASSERT_EQ((*first)->untracked().size(), 1u);
    EXPECT_EQ((*first)->untracked()[0]->unstagedAdded, 3u);
    EXPECT_EQ(reader.untrackedLineCounts().misses(), 1u);
    EXPECT_EQ(reader.untrackedLineCounts().hits(), 0u);

    auto second = reader.read(CancellationToken{});
    ASSERT_TRUE(second) << second.error().message;
    ASSERT_EQ((*second)->untracked().size(), 1u);
    EXPECT_EQ((*second)->untracked()[0]->unstagedAdded, 3u)
        << "a cache hit must produce the same number the read produced";
    EXPECT_EQ(reader.untrackedLineCounts().hits(), 1u)
        << "the second read of an unchanged file must come from the cache";
    EXPECT_EQ(reader.untrackedLineCounts().misses(), 1u) << "the file was not read again";
}

/// The other half, and the one that matters: a cache nothing invalidates is a
/// cache that reports last week's number forever. Editing the file has to
/// produce a miss *and* the new count.
TEST_F(RealRepoTest, WorkingCopyStatusRereadsAnUntrackedFileAfterItChanges) {
    commitFile("a.txt", "l1\n", "base");
    const std::filesystem::path fresh = repo_ / "fresh.txt";
    const auto backdate = [&fresh]() { setMtimeOffset(fresh, std::chrono::seconds(-10)); };
    {
        std::ofstream out(fresh);
        out << "n1\nn2\nn3\n";
    }
    backdate();

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto first = reader.read(CancellationToken{});
    ASSERT_TRUE(first) << first.error().message;
    ASSERT_EQ((*first)->untracked().size(), 1u);
    EXPECT_EQ((*first)->untracked()[0]->unstagedAdded, 3u);

    {
        std::ofstream out(fresh);
        out << "n1\nn2\nn3\nn4\nn5\n";
    }
    backdate();

    auto second = reader.read(CancellationToken{});
    ASSERT_TRUE(second) << second.error().message;
    ASSERT_EQ((*second)->untracked().size(), 1u);
    EXPECT_EQ((*second)->untracked()[0]->unstagedAdded, 5u)
        << "an edited file must be counted again, not answered from the cache";
    EXPECT_EQ(reader.untrackedLineCounts().misses(), 2u);
    EXPECT_EQ(reader.untrackedLineCounts().hits(), 0u);
}

/// A same-size edit is the case a size-only key would miss, which is why the
/// key carries the mtime as well. Three lines in, three lines out, different
/// text.
TEST_F(RealRepoTest, WorkingCopyStatusRereadsAnUntrackedFileEditedToTheSameSize) {
    commitFile("a.txt", "l1\n", "base");
    const std::filesystem::path fresh = repo_ / "fresh.txt";
    const auto backdate = [&fresh]() { setMtimeOffset(fresh, std::chrono::seconds(-10)); };
    {
        // 8 bytes, 2 lines.
        std::ofstream out(fresh);
        out << "aaa\nbbb\n";
    }
    backdate();

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto first = reader.read(CancellationToken{});
    ASSERT_TRUE(first) << first.error().message;
    ASSERT_EQ((*first)->untracked().size(), 1u);
    ASSERT_EQ((*first)->untracked()[0]->unstagedAdded, 2u);

    {
        // 8 bytes again, 3 lines. Counting the bytes here is the whole point:
        // a first draft of this test wrote 8 bytes and then 7, which a
        // size-only key catches -- so it passed with the mtime removed from
        // the key and proved nothing about the thing it is named for.
        std::ofstream out(fresh);
        out << "a\nb\nccc\n";
    }
    setMtimeOffset(fresh, std::chrono::seconds(-5));

    auto second = reader.read(CancellationToken{});
    ASSERT_TRUE(second) << second.error().message;
    ASSERT_EQ((*second)->untracked().size(), 1u);
    EXPECT_EQ((*second)->untracked()[0]->unstagedAdded, 3u)
        << "an edit that keeps the size must still be counted again";
    EXPECT_EQ(reader.untrackedLineCounts().misses(), 2u);
    EXPECT_EQ(reader.untrackedLineCounts().hits(), 0u);
}

/// unstagedAdded/unstagedRemoved for an untracked file are the file's own
/// line count, not a diff (see WorkingCopyEntry's own doc comment) -- so an
/// in-place edit that keeps the line count is invisible to them, the same
/// same-size-different-content shape the test above pins for the cache key.
/// untrackedMtimeTicks exists to be the signal that survives that case.
TEST_F(RealRepoTest, WorkingCopyStatusMtimeTicksChangeOnAnInPlaceEditThatKeepsTheLineCount) {
    commitFile("a.txt", "l1\n", "base");
    const std::filesystem::path fresh = repo_ / "fresh.txt";
    {
        std::ofstream out(fresh);
        out << "aaa\nbbb\n";
    }
    setMtimeOffset(fresh, std::chrono::seconds(-10));

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto first = reader.read(CancellationToken{});
    ASSERT_TRUE(first) << first.error().message;
    ASSERT_EQ((*first)->untracked().size(), 1u);
    const auto& firstEntry = *(*first)->untracked()[0];
    ASSERT_EQ(firstEntry.unstagedAdded, 2u);
    EXPECT_GT(firstEntry.untrackedSize, 0u);
    EXPECT_NE(firstEntry.untrackedMtimeTicks, 0);
    const std::int64_t firstTicks = firstEntry.untrackedMtimeTicks;

    {
        // Same 2 lines, different text -- unstagedAdded cannot see this edit.
        std::ofstream out(fresh);
        out << "ccc\nddd\n";
    }
    setMtimeOffset(fresh, std::chrono::seconds(-5));

    auto second = reader.read(CancellationToken{});
    ASSERT_TRUE(second) << second.error().message;
    ASSERT_EQ((*second)->untracked().size(), 1u);
    const auto& secondEntry = *(*second)->untracked()[0];
    EXPECT_EQ(secondEntry.unstagedAdded, 2u)
        << "same line count on both sides of the edit -- numstat-shaped "
           "fields cannot tell this apart from no edit at all";
    EXPECT_NE(secondEntry.untrackedMtimeTicks, firstTicks)
        << "content changed even though the line count did not -- this is "
           "the signal that tells the two apart";
}

/// git's "racily clean" rule, which is the whole reason [store] takes the
/// pass's start time. A file whose mtime is not strictly older than the pass
/// may have been written again after this pass read it, so it must not be
/// remembered -- otherwise the number it was read at would stick until the
/// next edit rather than clear on the next refresh.
TEST_F(RealRepoTest, WorkingCopyStatusDoesNotCacheAnUntrackedFileWrittenDuringThePass) {
    commitFile("a.txt", "l1\n", "base");
    const std::filesystem::path fresh = repo_ / "fresh.txt";
    {
        std::ofstream out(fresh);
        out << "n1\nn2\n";
    }
    // Strictly newer than any pass that starts from now on, which is the same
    // relation "written in this pass's tick" produces, without depending on a
    // race to reproduce it.
    setMtimeOffset(fresh, std::chrono::hours(1));

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto first = reader.read(CancellationToken{});
    ASSERT_TRUE(first) << first.error().message;
    ASSERT_EQ((*first)->untracked().size(), 1u);
    EXPECT_EQ((*first)->untracked()[0]->unstagedAdded, 2u)
        << "the count itself is still correct -- only remembering it is refused";
    EXPECT_EQ(reader.untrackedLineCounts().size(), 0u);

    auto second = reader.read(CancellationToken{});
    ASSERT_TRUE(second) << second.error().message;
    EXPECT_EQ(reader.untrackedLineCounts().hits(), 0u)
        << "a racily-written file must be read again every pass";
    EXPECT_EQ(reader.untrackedLineCounts().misses(), 2u);
}

/// The sweep is what bounds the map to the current untracked set rather than
/// to every file the session has ever seen. Staging the file is the commonest
/// way one stops being untracked.
TEST_F(RealRepoTest, WorkingCopyStatusForgetsAnUntrackedFileOnceItIsStaged) {
    commitFile("a.txt", "l1\n", "base");
    const std::filesystem::path fresh = repo_ / "fresh.txt";
    {
        std::ofstream out(fresh);
        out << "n1\nn2\n";
    }
    setMtimeOffset(fresh, std::chrono::seconds(-10));

    WorkingCopyStatusReader reader(*runner_, paths_);
    ASSERT_TRUE(reader.read(CancellationToken{}));
    EXPECT_EQ(reader.untrackedLineCounts().size(), 1u);

    ASSERT_TRUE(run({"add", "fresh.txt"}));

    ASSERT_TRUE(reader.read(CancellationToken{}));
    EXPECT_EQ(reader.untrackedLineCounts().size(), 0u)
        << "a file that stopped being untracked must not stay in the map";
}

TEST_F(RealRepoTest, WorkingCopyStatusReportsWhichSideOfAConflictEachFileIsOn) {
    commitFile("shared.txt", "base\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "left"}));
    commitFile("shared.txt", "left change\n", "left");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("shared.txt", "right change\n", "right");

    auto merge = run({"merge", "--no-commit", "left"});
    EXPECT_FALSE(merge) << "the merge was expected to conflict";

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status) << status.error().message;

    const auto conflicted = (*status)->conflicted();
    ASSERT_EQ(conflicted.size(), 1u);
    EXPECT_EQ(conflicted[0]->path, "shared.txt");
    EXPECT_EQ(conflicted[0]->conflict, ConflictKind::BothModified);
    EXPECT_TRUE((*status)->staged().empty())
        << "a conflicted entry must not also be reported as an ordinary staged change";

    ASSERT_TRUE(run({"merge", "--abort"}));
}

/// Counts the git invocations whose argv contains a given flag, by borrowing
/// the process-wide operation sink for the length of a scope.
///
/// Needed because two of the gates below are only observable as a command that
/// was *not* run: a directory row and an over-cap file both come back as an
/// empty diff whether they were gated away or whether `--no-index` ran and
/// failed harmlessly, so asserting on the result alone cannot tell the two
/// apart -- verified by relaxing `is_regular_file` to `exists` and watching
/// the test stay green.
class CommandSpy {
public:
    explicit CommandSpy(std::string flag) : flag_(std::move(flag)) {
        // Counts invocations, and a running record is the first half of one.
        Log::instance().setOperationSink([this](const OperationRecord& record) {
            if (!record.running &&
                std::find(record.argv.begin(), record.argv.end(), flag_) != record.argv.end()) {
                ++count_;
            }
        });
    }

    ~CommandSpy() { Log::instance().setOperationSink(nullptr); }

    CommandSpy(const CommandSpy&) = delete;
    CommandSpy& operator=(const CommandSpy&) = delete;

    int count() const { return count_; }

private:
    std::string flag_;
    int count_ = 0;
};

// --- Untracked files in the unstaged diff ------------------------------------
//
// `git diff` prints nothing at all for an untracked path, so every one of
// these went through DiffService's --no-index fallback rather than through the
// plain `git diff` above it. Nothing below the C++ tier can see any of it: the
// Dart fakes never run git.

TEST_F(RealRepoTest, WorkingTreeDiffShowsAnUntrackedFileAsWhollyAdded) {
    commitFile("seed.txt", "seed\n", "c1");
    writeFile("new.txt", "a\nb\nc\n");

    CommandSpy spy("--no-index");
    DiffService diffs(*runner_, paths_);
    auto parsed =
        diffs.workingTreeDiff(/*staged=*/false, {"new.txt"}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(parsed) << parsed.error().message;
    ASSERT_EQ((*parsed)->files.size(), 1u);
    // The positive control for CommandSpy. Without it the two "no --no-index
    // ran" assertions below could both be passing because the spy sees
    // nothing at all, which is the instrument failing rather than the gate
    // holding.
    EXPECT_EQ(spy.count(), 1);

    const DiffFile& file = (*parsed)->files.front();
    EXPECT_EQ(file.kind, FileChangeKind::Added);
    EXPECT_EQ(file.newPath, "new.txt");
    // `--- /dev/null` strips to nothing, but `diff --git a/new.txt b/new.txt`
    // has already filled oldPath in and the `---` handler declines to
    // overwrite it with an empty string -- so "added" is carried by `kind`
    // alone, never by an empty oldPath. appendPatchHeader depends on this.
    EXPECT_EQ(file.oldPath, "new.txt");
    ASSERT_EQ(file.hunks.size(), 1u);

    std::vector<std::string> added;
    for (const DiffLine& line : file.hunks.front().lines) {
        EXPECT_EQ(line.kind, DiffLineKind::Added);
        added.push_back(line.text);
    }
    EXPECT_EQ(added, (std::vector<std::string>{"a", "b", "c"}));
}

TEST_F(RealRepoTest, WorkingTreeDiffShowsAnUntrackedFileInASubdirectory) {
    commitFile("seed.txt", "seed\n", "c1");
    std::filesystem::create_directories(repo_ / "sub");
    writeFile("sub/deep.txt", "x\ny\n");

    DiffService diffs(*runner_, paths_);
    auto parsed = diffs.workingTreeDiff(
        /*staged=*/false, {"sub/deep.txt"}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(parsed) << parsed.error().message;
    ASSERT_EQ((*parsed)->files.size(), 1u);
    EXPECT_EQ((*parsed)->files.front().newPath, "sub/deep.txt");
}

TEST_F(RealRepoTest, WorkingTreeDiffMarksAnUntrackedBinaryFileBinary) {
    commitFile("seed.txt", "seed\n", "c1");
    writeFile("blob.bin",
              std::string("\x00\x01\x02"
                          "payload",
                          10));

    DiffService diffs(*runner_, paths_);
    auto parsed =
        diffs.workingTreeDiff(/*staged=*/false, {"blob.bin"}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(parsed) << parsed.error().message;
    ASSERT_EQ((*parsed)->files.size(), 1u);
    EXPECT_TRUE((*parsed)->files.front().binary);
    EXPECT_TRUE((*parsed)->files.front().hunks.empty());
}

TEST_F(RealRepoTest, WorkingTreeDiffKeepsAnUntrackedFilesMissingTrailingNewline) {
    commitFile("seed.txt", "seed\n", "c1");
    writeFile("tail.txt", "no trailing newline");

    DiffService diffs(*runner_, paths_);
    auto parsed =
        diffs.workingTreeDiff(/*staged=*/false, {"tail.txt"}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(parsed) << parsed.error().message;
    ASSERT_EQ((*parsed)->files.size(), 1u);
    ASSERT_EQ((*parsed)->files.front().hunks.size(), 1u);

    const std::vector<DiffLine>& lines = (*parsed)->files.front().hunks.front().lines;
    ASSERT_EQ(lines.size(), 2u);
    EXPECT_EQ(lines[0].kind, DiffLineKind::Added);
    EXPECT_EQ(lines[1].kind, DiffLineKind::NoNewlineMarker);
}

// The negative that makes the ls-files gate load-bearing. A tracked file with
// nothing to stage produces an empty `git diff` for exactly the same reason an
// untracked one does, and answering it with --no-index would render the whole
// file as newly added -- a wrong diff, which is worse than the missing one.
TEST_F(RealRepoTest, WorkingTreeDiffLeavesATrackedUnmodifiedFileEmpty) {
    commitFile("tracked.txt", "a\nb\nc\n", "c1");

    DiffService diffs(*runner_, paths_);
    auto parsed = diffs.workingTreeDiff(
        /*staged=*/false, {"tracked.txt"}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(parsed) << parsed.error().message;
    EXPECT_TRUE((*parsed)->files.empty());
    EXPECT_FALSE((*parsed)->truncated);
}

// `git status --untracked-files=all` reports an untracked *nested repository*
// as the directory `nested/`, and that string reaches the diff request like
// any other row. --no-index cannot diff it ("Could not access 'nested/null'"),
// so the file-kind gate has to keep it away from the command entirely.
//
// **The mutation that reddens this is removing both gates, not either one.**
// On this platform `std::filesystem::file_size` also rejects a directory, so
// relaxing `is_regular_file` to `exists` leaves the test green -- the second
// gate catches it. That is the platform being generous rather than the code
// being right, which is why both are there and why this comment names the
// mutation rather than leaving the next reader to find a green one.
TEST_F(RealRepoTest, WorkingTreeDiffLeavesAnUntrackedDirectoryEmpty) {
    commitFile("seed.txt", "seed\n", "c1");
    std::filesystem::create_directories(repo_ / "nested");
    writeFile("nested/inner.txt", "hi\n");

    CommandSpy spy("--no-index");
    DiffService diffs(*runner_, paths_);
    auto parsed =
        diffs.workingTreeDiff(/*staged=*/false, {"nested/"}, DiffOptions{}, CancellationToken{});
    // Not an error: requestWorkingCopyDiff emits no reply at all when the diff
    // fails, and the pane's spinner waits on a reply that would never come.
    ASSERT_TRUE(parsed) << parsed.error().message;
    EXPECT_TRUE((*parsed)->files.empty());
    // Not `truncated` either: a directory is not a diff that was too big, and
    // saying so would put "too large to display" in front of the user. This
    // separates "gated out on the file's kind" from "fell through to the size
    // refusal", which `std::filesystem::file_size` makes easy to confuse --
    // it returns `uintmax_t(-1)` when the stat fails.
    EXPECT_FALSE((*parsed)->truncated);
    EXPECT_EQ(spy.count(), 0) << "the directory must be gated out before git is asked";
}

TEST_F(RealRepoTest, WorkingTreeDiffRefusesAnOversizedUntrackedFile) {
    commitFile("seed.txt", "seed\n", "c1");
    std::string big;
    big.reserve(UnifiedDiffParser::Options{}.maxBytes + 1024);
    while (big.size() <= UnifiedDiffParser::Options{}.maxBytes) {
        big += "a line of perfectly ordinary text\n";
    }
    writeFile("huge.txt", big);

    CommandSpy spy("--no-index");
    DiffService diffs(*runner_, paths_);
    auto parsed =
        diffs.workingTreeDiff(/*staged=*/false, {"huge.txt"}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(parsed) << parsed.error().message;
    // Refused, not shown in part: `truncated` is what tells the UI to say so.
    EXPECT_TRUE((*parsed)->truncated);
    EXPECT_TRUE((*parsed)->files.empty());
    EXPECT_EQ((*parsed)->inputBytes, big.size());
    EXPECT_EQ(spy.count(), 0) << "an over-cap file is refused without reading it";
}

TEST_F(RealRepoTest, StagesSelectedLinesOfAnUntrackedFile) {
    commitFile("seed.txt", "seed\n", "c1");
    writeFile("new.txt", "a\nb\nc\n");

    OperationRunner operations(*runner_, paths_);
    PartialStageRequest request;
    request.path = "new.txt";
    request.staged = false;
    request.hunkIndex = 0;
    request.lineIndices = {0, 1};

    OperationOutcome outcome;
    operations.submit(makePartialStageOperation(request),
                      [&outcome](OperationOutcome result) { outcome = std::move(result); });
    operations.drain();
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    // The index now holds a two-line new file; the work tree still has three.
    DiffService diffs(*runner_, paths_);
    auto staged =
        diffs.workingTreeDiff(/*staged=*/true, {"new.txt"}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(staged) << staged.error().message;
    ASSERT_EQ((*staged)->files.size(), 1u);
    ASSERT_EQ((*staged)->files.front().hunks.size(), 1u);
    EXPECT_EQ((*staged)->files.front().hunks.front().lines.size(), 2u);

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status);
    ASSERT_EQ((*status)->entries.size(), 1u);
    EXPECT_TRUE((*status)->entries[0].staged);
    EXPECT_TRUE((*status)->entries[0].hasUnstagedChange);
    EXPECT_FALSE((*status)->entries[0].untracked);
}

// The three tests below pin one rule and both of its edges.
//
// Rule: unstaging *every* changed line of a file the index reports as Added
// has to leave the path untracked again -- `?` in porcelain v2 -- because
// there is no earlier version of it for the index to hold.
//
// A reverse `git apply --cached` cannot express that. Measured on git 2.55.0:
// it exits 0 and leaves the index entry in place holding the empty blob
// e69de29, so porcelain still reports `A`/`AM` and the file sits in the
// Staged column reading +0 while *also* appearing under Unstaged. `git rm
// --cached` was the obvious alternative and was measured to be refused
// (exit 1); `git restore --staged` works from both states and is already what
// the whole-file unstage path runs, so the two paths converge on one end state
// rather than each inventing their own ([CULT-single-source-of-truth]).
//
// The two edge tests below are not equally strong, and the difference was
// measured rather than assumed. Dropping the "every changed line" half of the
// gate reddens UnstagingOneLineOfAnUntrackedFileKeepsTheRestStaged and nothing
// else -- narrow, which is what a mutation check is asking. Dropping the
// `kind == Added` half leaves the entire suite **green**, including
// UnstagingEveryLineOfATrackedFileLeavesItModified: `restore --staged` and the
// reverse patch land a tracked file on `.M` either way, so that test cannot
// disagree with the gate it looks like it is pinning
// ([TEST-fixture-cannot-disagree]).
//
// It is kept anyway, under a name that already says what it does pin: a tracked file
// unstaged in full ends up modified-not-untracked. That claim is real and
// would redden if this rule ever started emptying tracked entries. What it is
// *not* is evidence for the `kind == Added` clause -- see
// selectionCoversWholeAddedFile's own comment for why that clause is a
// deliberate narrowing with no test behind it.
TEST_F(RealRepoTest, UnstagingEveryLineOfAnUntrackedFileReturnsItToUntracked) {
    commitFile("seed.txt", "seed\n", "c1");
    writeFile("new.txt", "a\nb\nc\n");

    OperationRunner operations(*runner_, paths_);
    auto submitAndWait = [&operations](std::unique_ptr<Operation> operation) {
        OperationOutcome outcome;
        operations.submit(std::move(operation),
                          [&outcome](OperationOutcome result) { outcome = std::move(result); });
        operations.drain();
        return outcome;
    };

    PartialStageRequest stage;
    stage.path = "new.txt";
    stage.staged = false;
    stage.hunkIndex = 0;
    stage.lineIndices = {0, 1, 2};
    auto staged = submitAndWait(makePartialStageOperation(stage));
    ASSERT_TRUE(staged.succeeded) << (staged.error ? staged.error->detail : "");

    PartialStageRequest unstage;
    unstage.path = "new.txt";
    unstage.staged = true;
    unstage.hunkIndex = 0;
    unstage.lineIndices = {0, 1, 2};
    auto unstaged = submitAndWait(makePartialStageOperation(unstage));
    ASSERT_TRUE(unstaged.succeeded) << (unstaged.error ? unstaged.error->detail : "");

    // Asserted on what the user sees -- porcelain's `?` -- and deliberately
    // not on "the index entry is gone", which is the implementation talking to
    // itself. The file must be back under Untracked with nothing staged.
    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status);
    ASSERT_EQ((*status)->entries.size(), 1u);
    EXPECT_TRUE((*status)->entries[0].untracked);
    EXPECT_FALSE((*status)->entries[0].staged);

    // And the work tree is untouched -- unstaging never edits the file.
    std::ifstream in(repo_ / "new.txt", std::ios::binary);
    std::string contents((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    contents.erase(std::remove(contents.begin(), contents.end(), '\r'), contents.end());
    EXPECT_EQ(contents, "a\nb\nc\n");
}

// First edge: a *partial* unstage of the same file must keep going through the
// reverse patch. Measured -- exit 0, `1 AM ... 48d0939`, index holding
// `alpha`+`charlie`. Using `restore --staged` here would throw away the part
// of the stage the user asked to keep, so the gate is "every changed line",
// never "any unstage of an added file".
TEST_F(RealRepoTest, UnstagingOneLineOfAnUntrackedFileKeepsTheRestStaged) {
    commitFile("seed.txt", "seed\n", "c1");
    writeFile("new.txt", "a\nb\nc\n");

    OperationRunner operations(*runner_, paths_);
    auto submitAndWait = [&operations](std::unique_ptr<Operation> operation) {
        OperationOutcome outcome;
        operations.submit(std::move(operation),
                          [&outcome](OperationOutcome result) { outcome = std::move(result); });
        operations.drain();
        return outcome;
    };

    PartialStageRequest stage;
    stage.path = "new.txt";
    stage.staged = false;
    stage.hunkIndex = 0;
    stage.lineIndices = {0, 1, 2};
    ASSERT_TRUE(submitAndWait(makePartialStageOperation(stage)).succeeded);

    PartialStageRequest unstage;
    unstage.path = "new.txt";
    unstage.staged = true;
    unstage.hunkIndex = 0;
    unstage.lineIndices = {1};
    auto unstaged = submitAndWait(makePartialStageOperation(unstage));
    ASSERT_TRUE(unstaged.succeeded) << (unstaged.error ? unstaged.error->detail : "");

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status);
    ASSERT_EQ((*status)->entries.size(), 1u);
    EXPECT_TRUE((*status)->entries[0].staged);
    EXPECT_FALSE((*status)->entries[0].untracked);

    DiffService diffs(*runner_, paths_);
    auto stagedDiff =
        diffs.workingTreeDiff(/*staged=*/true, {"new.txt"}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(stagedDiff) << stagedDiff.error().message;
    ASSERT_EQ((*stagedDiff)->files.size(), 1u);
    ASSERT_EQ((*stagedDiff)->files.front().hunks.size(), 1u);
    EXPECT_EQ((*stagedDiff)->files.front().hunks.front().lines.size(), 2u);
}

// Second edge: a *tracked* file unstaged in full must land on `.M`, not `?`.
// Its index entry is restored to the HEAD content rather than emptied, so
// nothing is orphaned and the reverse patch was already correct here. This is
// what makes the gate `kind == Added` rather than "every line".
TEST_F(RealRepoTest, UnstagingEveryLineOfATrackedFileLeavesItModified) {
    commitFile("tracked.txt", "a\nb\nc\n", "c1");
    writeFile("tracked.txt", "a\nCHANGED\nc\n");

    OperationRunner operations(*runner_, paths_);
    auto submitAndWait = [&operations](std::unique_ptr<Operation> operation) {
        OperationOutcome outcome;
        operations.submit(std::move(operation),
                          [&outcome](OperationOutcome result) { outcome = std::move(result); });
        operations.drain();
        return outcome;
    };

    StageFilesRequest stageAll;
    stageAll.paths = {"tracked.txt"};
    ASSERT_TRUE(submitAndWait(makeStageFilesOperation(stageAll)).succeeded);

    DiffService diffs(*runner_, paths_);
    auto stagedDiff =
        diffs.workingTreeDiff(/*staged=*/true, {"tracked.txt"}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(stagedDiff) << stagedDiff.error().message;
    ASSERT_EQ((*stagedDiff)->files.size(), 1u);
    ASSERT_EQ((*stagedDiff)->files.front().hunks.size(), 1u);
    const std::size_t lineCount = (*stagedDiff)->files.front().hunks.front().lines.size();

    PartialStageRequest unstage;
    unstage.path = "tracked.txt";
    unstage.staged = true;
    unstage.hunkIndex = 0;
    for (std::size_t i = 0; i < lineCount; ++i) {
        unstage.lineIndices.push_back(i);
    }
    auto unstaged = submitAndWait(makePartialStageOperation(unstage));
    ASSERT_TRUE(unstaged.succeeded) << (unstaged.error ? unstaged.error->detail : "");

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status);
    ASSERT_EQ((*status)->entries.size(), 1u);
    EXPECT_FALSE((*status)->entries[0].untracked);
    EXPECT_FALSE((*status)->entries[0].staged);
    EXPECT_TRUE((*status)->entries[0].hasUnstagedChange);
}

// `core.autocrlf=true` is set deliberately, and the assertion below is
// deliberately not byte-exact.
//
// DiscardLinesOperation applies with `git apply --reverse` and *no* --cached,
// so git rewrites the file in the work tree -- and a work-tree write goes
// through git's line-ending conversion. Git for Windows ships
// `core.autocrlf=true` in its system config, so on the Windows runner this
// came back "a\r\nc\r\n" against a byte-exact "a\nc\n" and reddened a job
// every other platform passed. That is git doing what it is configured to do,
// not a defect: a real Windows user's untracked file already has CRLF, and
// forcing LF in the operation would override their own git config.
//
// Setting the config here rather than leaving it to the platform is what makes
// the conversion reproducible everywhere -- without it the normalisation below
// is a no-op on Linux, so nothing outside the Windows CI job could ever show
// it was needed. Its mirror, StagesSelectedLinesOfAnUntrackedFile, needs none
// of this: `--cached` writes a blob, where autocrlf's clean filter normalises
// back to LF on the way into the index.
TEST_F(RealRepoTest, DiscardsSelectedLinesOfAnUntrackedFile) {
    commitFile("seed.txt", "seed\n", "c1");
    ASSERT_TRUE(run({"config", "core.autocrlf", "true"}));
    writeFile("new.txt", "a\nb\nc\n");

    OperationRunner operations(*runner_, paths_);
    DiscardLinesRequest request;
    request.path = "new.txt";
    request.hunkIndex = 0;
    request.lineIndices = {1};

    OperationOutcome outcome;
    operations.submit(makeDiscardLinesOperation(request),
                      [&outcome](OperationOutcome result) { outcome = std::move(result); });
    operations.drain();
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    std::ifstream in(repo_ / "new.txt", std::ios::binary);
    std::string contents((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    // Which line endings git chose is its config's business; that line `b` is
    // gone is this test's whole claim. Normalising keeps the assertion on the
    // claim -- it still pins that the file exists, has exactly two lines, and
    // that they are `a` and `c`.
    contents.erase(std::remove(contents.begin(), contents.end(), '\r'), contents.end());
    EXPECT_EQ(contents, "a\nc\n");
}

TEST_F(RealRepoTest, StagesAndUnstagesAWholeFile) {
    commitFile("a.txt", "one\n", "c1");
    {
        std::ofstream out(repo_ / "a.txt");
        out << "one\ntwo\n";
    }

    OperationRunner operations(*runner_, paths_);
    auto submitAndWait = [&operations](std::unique_ptr<Operation> operation) {
        OperationOutcome outcome;
        operations.submit(std::move(operation),
                          [&outcome](OperationOutcome result) { outcome = std::move(result); });
        operations.drain();
        return outcome;
    };

    StageFilesRequest stageRequest;
    stageRequest.paths = {"a.txt"};
    auto staged = submitAndWait(makeStageFilesOperation(stageRequest));
    ASSERT_TRUE(staged.succeeded) << (staged.error ? staged.error->detail : "");

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto afterStage = reader.read(CancellationToken{});
    ASSERT_TRUE(afterStage);
    ASSERT_EQ((*afterStage)->entries.size(), 1u);
    EXPECT_TRUE((*afterStage)->entries[0].staged);
    EXPECT_FALSE((*afterStage)->entries[0].hasUnstagedChange);

    UnstageFilesRequest unstageRequest;
    unstageRequest.paths = {"a.txt"};
    auto unstaged = submitAndWait(makeUnstageFilesOperation(unstageRequest));
    ASSERT_TRUE(unstaged.succeeded) << (unstaged.error ? unstaged.error->detail : "");

    auto afterUnstage = reader.read(CancellationToken{});
    ASSERT_TRUE(afterUnstage);
    ASSERT_EQ((*afterUnstage)->entries.size(), 1u);
    EXPECT_FALSE((*afterUnstage)->entries[0].staged);
    EXPECT_TRUE((*afterUnstage)->entries[0].hasUnstagedChange);
}

TEST_F(RealRepoTest, StagesAndUnstagesOneHunkWithoutTouchingItsNeighbour) {
    std::string original;
    for (int i = 1; i <= 20; ++i) {
        original += "l" + std::to_string(i) + "\n";
    }
    commitFile("a.txt", original, "c1");

    // Two edits far enough apart that they land in separate hunks under the
    // default 3-line context.
    std::string modified;
    for (int i = 1; i <= 20; ++i) {
        if (i == 2) {
            modified += "L2\n";
        } else if (i == 18) {
            modified += "L18\n";
        } else {
            modified += "l" + std::to_string(i) + "\n";
        }
    }
    {
        std::ofstream out(repo_ / "a.txt");
        out << modified;
    }

    DiffService diffs(*runner_, paths_);
    auto unstagedDiff = diffs.workingTreeDiff(false, {}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(unstagedDiff) << unstagedDiff.error().message;
    ASSERT_EQ((*unstagedDiff)->files.size(), 1u);
    ASSERT_EQ((*unstagedDiff)->files[0].hunks.size(), 2u)
        << "the two edits must land in separate hunks for this test to be meaningful";

    const std::string stagePatch = UnifiedDiffParser::buildHunkPatch(
        (*unstagedDiff)->files[0], (*unstagedDiff)->files[0].hunks[0]);

    OperationRunner operations(*runner_, paths_);
    auto submitAndWait = [&operations](std::unique_ptr<Operation> operation) {
        OperationOutcome outcome;
        operations.submit(std::move(operation),
                          [&outcome](OperationOutcome result) { outcome = std::move(result); });
        operations.drain();
        return outcome;
    };

    ApplyPatchRequest stageRequest;
    stageRequest.patch = stagePatch;
    auto staged = submitAndWait(makeApplyPatchOperation(stageRequest));
    ASSERT_TRUE(staged.succeeded) << (staged.error ? staged.error->detail : "");

    auto indexContent = run({"show", ":a.txt"});
    ASSERT_TRUE(indexContent);
    EXPECT_NE(indexContent->out.find("L2"), std::string::npos);
    EXPECT_EQ(indexContent->out.find("L18"), std::string::npos)
        << "only the staged hunk's change should have reached the index";

    auto remainingUnstaged = diffs.workingTreeDiff(false, {}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(remainingUnstaged);
    ASSERT_EQ((*remainingUnstaged)->files.size(), 1u);
    ASSERT_EQ((*remainingUnstaged)->files[0].hunks.size(), 1u)
        << "the unstaged hunk must still be sitting in the work tree";

    // Unstage it again, this time building the patch from the *staged* diff.
    auto stagedDiff = diffs.workingTreeDiff(true, {}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(stagedDiff);
    ASSERT_EQ((*stagedDiff)->files[0].hunks.size(), 1u);
    const std::string unstagePatch = UnifiedDiffParser::buildHunkPatch(
        (*stagedDiff)->files[0], (*stagedDiff)->files[0].hunks[0]);

    ApplyPatchRequest unstageRequest;
    unstageRequest.patch = unstagePatch;
    unstageRequest.reverse = true;
    auto unstaged = submitAndWait(makeApplyPatchOperation(unstageRequest));
    ASSERT_TRUE(unstaged.succeeded) << (unstaged.error ? unstaged.error->detail : "");

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto finalStatus = reader.read(CancellationToken{});
    ASSERT_TRUE(finalStatus);
    EXPECT_TRUE((*finalStatus)->staged().empty());
    EXPECT_FALSE((*finalStatus)->unstaged().empty());
}

TEST_F(RealRepoTest, StagesOnlySelectedLinesWithinAHunk) {
    commitFile("b.txt", "keep\n", "c1");
    {
        std::ofstream out(repo_ / "b.txt");
        out << "keep\nalpha\nbeta\n";
    }

    DiffService diffs(*runner_, paths_);
    auto diff = diffs.workingTreeDiff(false, {}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(diff) << diff.error().message;
    ASSERT_EQ((*diff)->files.size(), 1u);
    ASSERT_EQ((*diff)->files[0].hunks.size(), 1u);

    const DiffHunk& hunk = (*diff)->files[0].hunks[0];
    std::vector<bool> selected(hunk.lines.size(), false);
    for (std::size_t i = 0; i < hunk.lines.size(); ++i) {
        if (hunk.lines[i].kind == DiffLineKind::Added && hunk.lines[i].text == "alpha") {
            selected[i] = true;
        }
    }

    const std::string patch =
        UnifiedDiffParser::buildLineSelectionPatch((*diff)->files[0], hunk, selected);

    OperationRunner operations(*runner_, paths_);
    ApplyPatchRequest request;
    request.patch = patch;
    OperationOutcome outcome;
    operations.submit(makeApplyPatchOperation(request),
                      [&outcome](OperationOutcome result) { outcome = std::move(result); });
    operations.drain();
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto indexContent = run({"show", ":b.txt"});
    ASSERT_TRUE(indexContent);
    EXPECT_NE(indexContent->out.find("alpha"), std::string::npos);
    EXPECT_EQ(indexContent->out.find("beta"), std::string::npos)
        << "the unselected line must not have been staged";

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status);
    EXPECT_FALSE((*status)->staged().empty());
    EXPECT_FALSE((*status)->unstaged().empty())
        << "the unselected line must still be sitting unstaged";
}

// Regression test for the bug reported against the working-copy UI: selecting
// a subset of lines in a *staged* file's diff and choosing Unstage failed with
// "patch does not apply". buildLineSelectionPatch's unselected-line handling
// used to be the same in both directions; unstaging checks the patch's new
// side against the index (git apply --cached --reverse), which is the
// opposite of what staging checks, so the two need mirrored (not identical)
// handling of the lines that were not selected -- see unstaging= on that
// function.
TEST_F(RealRepoTest, UnstagesOnlySelectedLinesWithinAHunk) {
    commitFile("c.txt", "keep\n", "c1");
    {
        std::ofstream out(repo_ / "c.txt");
        out << "keep\nalpha\nbeta\n";
    }
    ASSERT_TRUE(run({"add", "c.txt"}));  // Both new lines start out staged.

    DiffService diffs(*runner_, paths_);
    auto stagedDiff = diffs.workingTreeDiff(true, {}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(stagedDiff) << stagedDiff.error().message;
    ASSERT_EQ((*stagedDiff)->files.size(), 1u);
    ASSERT_EQ((*stagedDiff)->files[0].hunks.size(), 1u);

    const DiffHunk& hunk = (*stagedDiff)->files[0].hunks[0];
    std::vector<bool> selected(hunk.lines.size(), false);
    for (std::size_t i = 0; i < hunk.lines.size(); ++i) {
        if (hunk.lines[i].kind == DiffLineKind::Added && hunk.lines[i].text == "alpha") {
            selected[i] = true;  // Only "alpha" gets unstaged; "beta" stays staged.
        }
    }

    const std::string patch = UnifiedDiffParser::buildLineSelectionPatch(
        (*stagedDiff)->files[0], hunk, selected, /*unstaging=*/true);

    OperationRunner operations(*runner_, paths_);
    ApplyPatchRequest request;
    request.patch = patch;
    request.reverse = true;
    OperationOutcome outcome;
    operations.submit(makeApplyPatchOperation(request),
                      [&outcome](OperationOutcome result) { outcome = std::move(result); });
    operations.drain();
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto indexContent = run({"show", ":c.txt"});
    ASSERT_TRUE(indexContent);
    EXPECT_EQ(indexContent->out.find("alpha"), std::string::npos)
        << "the selected line must have been unstaged";
    EXPECT_NE(indexContent->out.find("beta"), std::string::npos)
        << "the unselected line must remain staged";

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status);
    EXPECT_FALSE((*status)->staged().empty()) << "\"beta\" should still be staged";
    EXPECT_FALSE((*status)->unstaged().empty()) << "\"alpha\" should be back in the work tree";
}

// Selecting only unchanged lines used to reach `git apply` as a patch of
// context alone, which it rejects as "corrupt patch at <stdin>:N" -- the user
// saw a git parse error, reported as a failed process. All three directions
// (stage, unstage, discard) must answer with the plain "nothing selected"
// refusal and leave the index and the work tree as they were.
TEST_F(RealRepoTest, SelectingOnlyUnchangedLinesIsRefusedAsNothingSelected) {
    commitFile("f.txt", "one\ntwo\nthree\nfour\nfive\n", "c1");
    writeFile("f.txt", "one\ntwo\nTHREE\nfour\nfive\n");
    ASSERT_TRUE(run({"add", "f.txt"}));
    writeFile("f.txt", "one\ntwo\nTHREE\nfour\nFIVE\n");

    OperationRunner operations(*runner_, paths_);
    auto submitAndWait = [&operations](std::unique_ptr<Operation> operation) {
        OperationOutcome outcome;
        operations.submit(std::move(operation),
                          [&outcome](OperationOutcome result) { outcome = std::move(result); });
        operations.drain();
        return outcome;
    };
    auto snapshot = [this]() {
        auto index = run({"diff", "--cached"});
        auto tree = run({"diff"});
        return (index ? index->out : std::string("?")) + "\n--\n" + (tree ? tree->out : "?");
    };
    const std::string before = snapshot();

    // Index 0 is the first context line ("one") in both hunks.
    PartialStageRequest unstage;
    unstage.path = "f.txt";
    unstage.staged = true;
    unstage.lineIndices = {0, 1};
    auto unstaged = submitAndWait(makePartialStageOperation(unstage));
    EXPECT_FALSE(unstaged.succeeded);
    ASSERT_TRUE(unstaged.error.has_value());
    EXPECT_EQ(unstaged.error->code, GitError::Code::InvalidArgument) << unstaged.error->message;
    EXPECT_EQ(unstaged.error->message, "Nothing selected to apply");

    PartialStageRequest stage;
    stage.path = "f.txt";
    stage.staged = false;
    stage.lineIndices = {0, 1};
    auto staged = submitAndWait(makePartialStageOperation(stage));
    EXPECT_FALSE(staged.succeeded);
    ASSERT_TRUE(staged.error.has_value());
    EXPECT_EQ(staged.error->code, GitError::Code::InvalidArgument) << staged.error->message;
    EXPECT_EQ(staged.error->message, "Nothing selected to apply");

    DiscardLinesRequest discard;
    discard.path = "f.txt";
    discard.lineIndices = {0, 1};
    auto discarded = submitAndWait(makeDiscardLinesOperation(discard));
    EXPECT_FALSE(discarded.succeeded);
    ASSERT_TRUE(discarded.error.has_value());
    EXPECT_EQ(discarded.error->code, GitError::Code::InvalidArgument) << discarded.error->message;
    EXPECT_EQ(discarded.error->message, "Nothing selected to discard");

    EXPECT_EQ(snapshot(), before);
}

// Regression coverage for appendPatchHeader's rename branch. A staged
// rename-plus-edit is diffed, then a subset of the added lines is unstaged by
// line selection. The first version of this test asserted the reconstructed
// patch carried `rename from`/`rename to` headers, matching the staging-side
// behaviour -- and that turned out to be wrong for unstaging: `git apply
// --cached --reverse` reverses the whole patch record, so a rename header
// here undid the rename itself (leaving `old-name.txt` staged again) instead
// of only reverting "alpha". The fix drops the rename header for `unstaging`
// and points both sides at `new-name.txt`, since the rename is already staged
// by the time its content is being partially unstaged.
TEST_F(RealRepoTest, UnstagesSelectedLinesOfARenamedAndModifiedFile) {
    std::string original;
    for (int i = 1; i <= 10; ++i) {
        original += "line" + std::to_string(i) + "\n";
    }
    commitFile("old-name.txt", original, "c1");

    ASSERT_TRUE(run({"mv", "old-name.txt", "new-name.txt"}));
    {
        std::ofstream out(repo_ / "new-name.txt", std::ios::app);
        out << "alpha\nbeta\n";
    }
    ASSERT_TRUE(run({"add", "new-name.txt"}));  // Stage the appended lines too.

    DiffService diffs(*runner_, paths_);
    auto stagedDiff = diffs.workingTreeDiff(true, {}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(stagedDiff) << stagedDiff.error().message;
    ASSERT_EQ((*stagedDiff)->files.size(), 1u);
    const DiffFile& file = (*stagedDiff)->files[0];
    ASSERT_EQ(file.kind, FileChangeKind::Renamed)
        << "the rename must survive alongside the appended content for this test to be meaningful";
    ASSERT_EQ(file.oldPath, "old-name.txt");
    ASSERT_EQ(file.newPath, "new-name.txt");
    ASSERT_EQ(file.hunks.size(), 1u);

    const DiffHunk& hunk = file.hunks[0];
    std::vector<bool> selected(hunk.lines.size(), false);
    for (std::size_t i = 0; i < hunk.lines.size(); ++i) {
        if (hunk.lines[i].kind == DiffLineKind::Added && hunk.lines[i].text == "alpha") {
            selected[i] = true;  // Only "alpha" gets unstaged; "beta" stays staged.
        }
    }

    const std::string patch =
        UnifiedDiffParser::buildLineSelectionPatch(file, hunk, selected, /*unstaging=*/true);
    EXPECT_EQ(patch.find("rename from"), std::string::npos)
        << "unstaging must not re-describe the rename -- it is already staged";
    EXPECT_EQ(patch.find("old-name.txt"), std::string::npos)
        << "the reconstructed patch should target new-name.txt on both sides";

    OperationRunner operations(*runner_, paths_);
    ApplyPatchRequest request;
    request.patch = patch;
    request.reverse = true;
    OperationOutcome outcome;
    operations.submit(makeApplyPatchOperation(request),
                      [&outcome](OperationOutcome result) { outcome = std::move(result); });
    operations.drain();
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto indexContent = run({"show", ":new-name.txt"});
    ASSERT_TRUE(indexContent);
    EXPECT_EQ(indexContent->out.find("alpha"), std::string::npos)
        << "the selected line must have been unstaged";
    EXPECT_NE(indexContent->out.find("beta"), std::string::npos)
        << "the unselected line must remain staged";
    auto oldPathInIndex = run({"cat-file", "-e", ":old-name.txt"});
    EXPECT_FALSE(oldPathInIndex) << "the rename itself must still be staged under the new name";

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status);
    EXPECT_FALSE((*status)->staged().empty()) << "the rename plus \"beta\" should still be staged";
    EXPECT_FALSE((*status)->unstaged().empty()) << "\"alpha\" should be back in the work tree";
}

// The same rename as above, but end to end through PartialStageOperation:
// the operation rebuilds the staged diff itself, and it has to rebuild it with
// the same two-path pathspec the pane drew from, or the indices the user
// picked address the whole-file-add diff instead and the wrong lines go.
TEST_F(RealRepoTest, PartialUnstageOfAStagedRenameUsesTheRenamesOwnHunk) {
    commitFile("old-name.txt", "one\ntwo\nthree\nfour\nfive\nsix\n", "c1");
    ASSERT_TRUE(run({"mv", "old-name.txt", "new-name.txt"}));
    std::ofstream(repo_ / "new-name.txt") << "one\ntwo\nTHREE\nFOUR\nfive\nsix\n";
    ASSERT_TRUE(run({"add", "new-name.txt"}));

    DiffService diffs(*runner_, paths_);
    auto shown = diffs.workingTreeDiff(
        true, {"old-name.txt", "new-name.txt"}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(shown) << shown.error().message;
    ASSERT_EQ((*shown)->files.size(), 1u);
    const DiffHunk& hunk = (*shown)->files[0].hunks.at(0);
    ASSERT_EQ(hunk.lines.at(2).text, "three");
    ASSERT_EQ(hunk.lines.at(4).text, "THREE");

    PartialStageRequest unstage;
    unstage.path = "new-name.txt";
    unstage.oldPath = "old-name.txt";
    unstage.staged = true;
    unstage.hunkIndex = 0;
    unstage.lineIndices = {2, 4};
    OperationRunner operations(*runner_, paths_);
    auto outcome = submitAndWait(operations, makePartialStageOperation(unstage));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto index = run({"show", ":new-name.txt"});
    ASSERT_TRUE(index);
    EXPECT_EQ(index->out, "one\ntwo\nthree\nFOUR\nfive\nsix");
    EXPECT_FALSE(run({"cat-file", "-e", ":old-name.txt"}))
        << "the rename itself must still be staged under the new name";
}

// The request names a rename the index no longer holds: a new old-name.txt was
// staged after the pane was drawn, so the two-path rebuild answers with two
// files. The selection must not be applied to either.
TEST_F(RealRepoTest, PartialUnstageOfARenameThatMovedOnIsRefused) {
    commitFile("old-name.txt", "one\ntwo\nthree\n", "c1");
    ASSERT_TRUE(run({"mv", "old-name.txt", "new-name.txt"}));
    ASSERT_TRUE(run({"rm", "--cached", "--quiet", "new-name.txt"}));
    std::ofstream(repo_ / "new-name.txt") << "completely\ndifferent\n";
    ASSERT_TRUE(run({"add", "new-name.txt"}));
    std::ofstream(repo_ / "old-name.txt") << "one\ntwo\nthree\n";
    ASSERT_TRUE(run({"add", "old-name.txt"}));

    PartialStageRequest unstage;
    unstage.path = "new-name.txt";
    unstage.oldPath = "old-name.txt";
    unstage.staged = true;
    unstage.hunkIndex = 0;
    unstage.lineIndices = {0};
    OperationRunner operations(*runner_, paths_);
    auto outcome = submitAndWait(operations, makePartialStageOperation(unstage));
    EXPECT_FALSE(outcome.succeeded);

    auto index = run({"show", ":new-name.txt"});
    ASSERT_TRUE(index);
    EXPECT_EQ(index->out, "completely\ndifferent");
}

// Same hazard as above, but through buildHunkPatch/"Unstage Hunk" -- the path
// DiffView::contextMenuEvent and SideBySideDiffView::showLineContextMenu both
// use, unlike the line-selection path above. Whole-hunk unstage of a rename's
// content must also leave the rename staged.
TEST_F(RealRepoTest, UnstagesAWholeHunkOfARenamedAndModifiedFile) {
    std::string original;
    for (int i = 1; i <= 10; ++i) {
        original += "line" + std::to_string(i) + "\n";
    }
    commitFile("orig.txt", original, "c1");

    ASSERT_TRUE(run({"mv", "orig.txt", "renamed.txt"}));
    {
        std::ofstream out(repo_ / "renamed.txt", std::ios::app);
        out << "extra1\nextra2\n";
    }
    ASSERT_TRUE(run({"add", "renamed.txt"}));

    DiffService diffs(*runner_, paths_);
    auto stagedDiff = diffs.workingTreeDiff(true, {}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(stagedDiff) << stagedDiff.error().message;
    ASSERT_EQ((*stagedDiff)->files.size(), 1u);
    const DiffFile& file = (*stagedDiff)->files[0];
    ASSERT_EQ(file.kind, FileChangeKind::Renamed);
    ASSERT_EQ(file.hunks.size(), 1u);

    const std::string patch = UnifiedDiffParser::buildHunkPatch(
        file, file.hunks[0], /*reverse=*/false, /*unstaging=*/true);
    EXPECT_EQ(patch.find("rename from"), std::string::npos)
        << "unstaging the whole hunk must not re-describe the rename either";

    OperationRunner operations(*runner_, paths_);
    ApplyPatchRequest request;
    request.patch = patch;
    request.reverse = true;
    OperationOutcome outcome;
    operations.submit(makeApplyPatchOperation(request),
                      [&outcome](OperationOutcome result) { outcome = std::move(result); });
    operations.drain();
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto indexContent = run({"show", ":renamed.txt"});
    ASSERT_TRUE(indexContent) << "the rename must still be staged under the new name";
    EXPECT_EQ(indexContent->out.find("extra1"), std::string::npos)
        << "the whole hunk's content must have been unstaged";

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status);
    EXPECT_FALSE((*status)->staged().empty()) << "the rename should still be staged";
    EXPECT_FALSE((*status)->unstaged().empty()) << "the content should be back in the work tree";
}

TEST_F(RealRepoTest, CommitsStagedChanges) {
    commitFile("a.txt", "one\n", "c1");
    {
        std::ofstream out(repo_ / "a.txt");
        out << "one\ntwo\n";
    }
    ASSERT_TRUE(run({"add", "a.txt"}));

    OperationRunner operations(*runner_, paths_);
    CommitRequest request;
    request.message = "Add second line";
    OperationOutcome outcome;
    operations.submit(makeCommitOperation(request),
                      [&outcome](OperationOutcome result) { outcome = std::move(result); });
    operations.drain();
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto subject = run({"log", "-1", "--format=%s"});
    ASSERT_TRUE(subject);
    EXPECT_EQ(subject->out, "Add second line");

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status);
    EXPECT_TRUE((*status)->isClean());
}

TEST_F(RealRepoTest, AmendsTheLastCommitKeepingItsMessageByDefault) {
    commitFile("a.txt", "one\n", "original message");
    {
        std::ofstream out(repo_ / "a.txt");
        out << "one\ntwo\n";
    }
    ASSERT_TRUE(run({"add", "a.txt"}));

    OperationRunner operations(*runner_, paths_);
    CommitRequest request;
    request.amend = true;  // No message: keep the existing one (--no-edit).
    OperationOutcome outcome;
    operations.submit(makeCommitOperation(request),
                      [&outcome](OperationOutcome result) { outcome = std::move(result); });
    operations.drain();
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto count = run({"rev-list", "--count", "HEAD"});
    ASSERT_TRUE(count);
    EXPECT_EQ(count->out, "1") << "amend must not create a second commit";

    auto subject = run({"log", "-1", "--format=%s"});
    ASSERT_TRUE(subject);
    EXPECT_EQ(subject->out, "original message");
}

TEST_F(RealRepoTest, AmendsTheLastCommitWithANewMessage) {
    commitFile("a.txt", "one\n", "original message");

    OperationRunner operations(*runner_, paths_);
    CommitRequest request;
    request.amend = true;
    request.message = "corrected message";
    OperationOutcome outcome;
    operations.submit(makeCommitOperation(request),
                      [&outcome](OperationOutcome result) { outcome = std::move(result); });
    operations.drain();
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto count = run({"rev-list", "--count", "HEAD"});
    ASSERT_TRUE(count);
    EXPECT_EQ(count->out, "1");

    auto subject = run({"log", "-1", "--format=%s"});
    ASSERT_TRUE(subject);
    EXPECT_EQ(subject->out, "corrected message");
}

TEST_F(RealRepoTest, RejectsAnEmptyCommitMessageBeforeRunningGit) {
    commitFile("a.txt", "one\n", "c1");
    {
        std::ofstream out(repo_ / "a.txt");
        out << "one\ntwo\n";
    }
    ASSERT_TRUE(run({"add", "a.txt"}));

    OperationRunner operations(*runner_, paths_);
    CommitRequest request;
    request.message = "   ";
    OperationOutcome outcome;
    operations.submit(makeCommitOperation(request),
                      [&outcome](OperationOutcome result) { outcome = std::move(result); });
    operations.drain();

    EXPECT_FALSE(outcome.succeeded);
    ASSERT_TRUE(outcome.error.has_value());
    EXPECT_EQ(outcome.error->code, GitError::Code::InvalidArgument);

    // Nothing must have been committed.
    auto count = run({"rev-list", "--count", "HEAD"});
    ASSERT_TRUE(count);
    EXPECT_EQ(count->out, "1");
}

TEST_F(RealRepoTest, RefusesToCommitWhenNothingIsStaged) {
    commitFile("a.txt", "one\n", "c1");

    OperationRunner operations(*runner_, paths_);
    CommitRequest request;
    request.message = "should not be created";
    OperationOutcome outcome;
    operations.submit(makeCommitOperation(request),
                      [&outcome](OperationOutcome result) { outcome = std::move(result); });
    operations.drain();

    EXPECT_FALSE(outcome.succeeded);
    ASSERT_TRUE(outcome.error.has_value());
    EXPECT_EQ(outcome.error->code, GitError::Code::InvalidArgument);
}

// --- M2: merge, cherry-pick, conflict resolution ----------------------------

TEST_F(RealRepoTest, FastForwardMergeMovesHeadWithoutACommit) {
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("a.txt", "2\n", "c2 on feature");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));

    OperationRunner operations(*runner_, paths_);
    MergeRequest request;
    request.target = "feature";
    request.mode = MergeMode::FastForwardOnly;
    auto outcome = submitAndWait(operations, makeMergeOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto count = run({"rev-list", "--count", "HEAD"});
    ASSERT_TRUE(count);
    EXPECT_EQ(count->out, "2") << "a fast-forward must not add a merge commit";

    auto subject = run({"log", "-1", "--format=%s"});
    ASSERT_TRUE(subject);
    EXPECT_EQ(subject->out, "c2 on feature");
}

TEST_F(RealRepoTest, FastForwardOnlyRefusesWhenHistoryHasDiverged) {
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("a.txt", "2\n", "c2 on feature");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("b.txt", "diverge\n", "c3 on main");

    OperationRunner operations(*runner_, paths_);
    MergeRequest request;
    request.target = "feature";
    request.mode = MergeMode::FastForwardOnly;
    auto outcome = submitAndWait(operations, makeMergeOperation(request));

    EXPECT_FALSE(outcome.succeeded);
    ASSERT_TRUE(outcome.error.has_value());
    EXPECT_EQ(outcome.error->code, GitError::Code::NonFastForward);
}

TEST_F(RealRepoTest, NoFastForwardMergeAlwaysCreatesAMergeCommit) {
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("a.txt", "2\n", "c2 on feature");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));

    OperationRunner operations(*runner_, paths_);
    MergeRequest request;
    request.target = "feature";
    request.mode = MergeMode::NoFastForward;
    request.message = "Merge feature into main";
    auto outcome = submitAndWait(operations, makeMergeOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto parents = run({"log", "-1", "--format=%P"});
    ASSERT_TRUE(parents);
    EXPECT_NE(parents->out.find(' '), std::string::npos) << "must be a two-parent merge commit";

    auto subject = run({"log", "-1", "--format=%s"});
    ASSERT_TRUE(subject);
    EXPECT_EQ(subject->out, "Merge feature into main");
}

TEST_F(RealRepoTest, SquashMergeStagesChangesWithoutCommittingOrRecordingAParent) {
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("a.txt", "2\n", "c2 on feature");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));

    OperationRunner operations(*runner_, paths_);
    MergeRequest request;
    request.target = "feature";
    request.mode = MergeMode::Squash;
    auto outcome = submitAndWait(operations, makeMergeOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto count = run({"rev-list", "--count", "HEAD"});
    ASSERT_TRUE(count);
    EXPECT_EQ(count->out, "1") << "squash must not create a commit on its own";

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status);
    EXPECT_FALSE(status->get()->staged().empty()) << "the squashed diff must be staged";
}

// The Merge dialog's squash path end to end: SquashMessageStore's preview is
// the message, and a conflict-free squash is committed with it as one
// ordinary single-parent commit (使用者裁定 2026-10-08).
TEST_F(RealRepoTest, SquashMergeWithAMessageCommitsItAsOneOrdinaryCommit) {
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("a.txt", "2\n", "c2 on feature");
    commitFile("b.txt", "b\n", "c3 on feature");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));

    SquashMessageStore store(*runner_, paths_);
    auto preview = store.preview("feature", CancellationToken{});
    ASSERT_TRUE(preview);

    OperationRunner operations(*runner_, paths_);
    MergeRequest request;
    request.target = "feature";
    request.mode = MergeMode::Squash;
    request.message = preview->message;
    auto outcome = submitAndWait(operations, makeMergeOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : outcome.summary);

    auto count = run({"rev-list", "--count", "HEAD"});
    ASSERT_TRUE(count);
    EXPECT_EQ(count->out, "2") << "one commit on top of c1";
    auto parents = run({"rev-list", "--parents", "-1", "HEAD"});
    ASSERT_TRUE(parents);
    EXPECT_EQ(std::count(parents->out.begin(), parents->out.end(), ' '), 1)
        << "a squash records no second parent";
    auto subject = run({"log", "-1", "--format=%s"});
    ASSERT_TRUE(subject);
    EXPECT_EQ(subject->out, "Squashed commit of the following:");
    auto body = run({"log", "-1", "--format=%b"});
    ASSERT_TRUE(body);
    EXPECT_NE(body->out.find("c2 on feature"), std::string::npos) << body->out;
    EXPECT_NE(body->out.find("c3 on feature"), std::string::npos) << body->out;
}

TEST_F(RealRepoTest, AFullBranchRefMergesTheBranchNotASameNamedTag) {
    // git resolves a bare name tag-first ("refname 'topic' is ambiguous"), so
    // `git merge topic` merges the *tag*. The Merge and Rebase dialogs send
    // refs/heads/<name> for exactly this reason (verifier P4 #7).
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "topic"}));
    commitFile("t.txt", "old\n", "old topic");
    ASSERT_TRUE(run({"tag", "topic"}));
    commitFile("t.txt", "new\n", "new topic");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("m.txt", "m\n", "main moves");
    auto branchTip = run({"rev-parse", "refs/heads/topic"});
    auto tagTip = run({"rev-parse", "refs/tags/topic"});
    ASSERT_TRUE(branchTip && tagTip);
    ASSERT_NE(branchTip->out, tagTip->out);

    OperationRunner operations(*runner_, paths_);
    MergeRequest request;
    request.target = "refs/heads/topic";
    request.mode = MergeMode::NoFastForward;
    request.message = "Merge branch 'topic'";
    auto outcome = submitAndWait(operations, makeMergeOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : outcome.summary);

    auto second = run({"rev-parse", "HEAD^2"});
    ASSERT_TRUE(second);
    EXPECT_EQ(second->out, branchTip->out) << "the branch, not the tag";
}

TEST_F(RealRepoTest, ASquashWithNoNetChangeCommitsNothingAndLeavesNoSquashMsg) {
    // The source changed a file and changed it back: git squashes, writes a
    // SQUASH_MSG, and stages nothing. Nothing to commit -- and the leftover
    // SQUASH_MSG would otherwise reappear as the next manual commit's message.
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("a.txt", "2\n", "change a");
    commitFile("a.txt", "1\n", "change it back");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("m.txt", "m\n", "main moves");

    OperationRunner operations(*runner_, paths_);
    MergeRequest request;
    request.target = "feature";
    request.mode = MergeMode::Squash;
    request.message = "Squashed commit of the following:\n";
    auto outcome = submitAndWait(operations, makeMergeOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : outcome.summary);

    EXPECT_NE(outcome.summary.find("no net changes"), std::string::npos) << outcome.summary;
    EXPECT_FALSE(std::filesystem::exists(repo_ / ".git" / "SQUASH_MSG"));
    auto count = run({"rev-list", "--count", "HEAD"});
    ASSERT_TRUE(count);
    EXPECT_EQ(count->out, "2") << "HEAD did not move";
}

TEST_F(RealRepoTest, AnAlreadyMergedSquashSaysUpToDate) {
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"branch", "feature"}));
    commitFile("m.txt", "m\n", "main moves");

    OperationRunner operations(*runner_, paths_);
    MergeRequest request;
    request.target = "feature";
    request.mode = MergeMode::Squash;
    request.message = "Squashed commit of the following:\n";
    auto outcome = submitAndWait(operations, makeMergeOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : outcome.summary);
    EXPECT_NE(outcome.summary.find("up to date"), std::string::npos) << outcome.summary;
}

TEST_F(RealRepoTest, ASquashNeverCommitsWorkTheUserHadAlreadyStaged) {
    // A fast-forward squash keeps an unrelated staged change, so committing
    // after it would sweep that change into the squash commit (S3 verifier,
    // 2026-10-09). The squash still lands -- staged, not committed.
    commitFile("unrelated.txt", "u\n", "c1");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("a.txt", "a\n", "c2 on feature");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    writeFile("unrelated.txt", "u\nmine\n");
    ASSERT_TRUE(run({"add", "unrelated.txt"}));

    OperationRunner operations(*runner_, paths_);
    MergeRequest request;
    request.target = "feature";
    request.mode = MergeMode::Squash;
    request.message = "Squashed commit of the following:\n";
    auto outcome = submitAndWait(operations, makeMergeOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : outcome.summary);

    auto count = run({"rev-list", "--count", "HEAD"});
    ASSERT_TRUE(count);
    EXPECT_EQ(count->out, "1") << "HEAD did not move";
    auto staged = run({"diff", "--cached", "--name-only"});
    ASSERT_TRUE(staged);
    EXPECT_EQ(staged->out, "a.txt\nunrelated.txt") << "both still staged, for the user to commit";
}

TEST_F(RealRepoTest, AConflictingMergeStopsAndCanBeAborted) {
    commitFile("shared.txt", "base\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "left"}));
    commitFile("shared.txt", "left change\n", "left");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("shared.txt", "right change\n", "right");

    OperationRunner operations(*runner_, paths_);
    MergeRequest request;
    request.target = "left";
    request.mode = MergeMode::NoFastForward;
    auto outcome = submitAndWait(operations, makeMergeOperation(request));

    EXPECT_FALSE(outcome.succeeded);
    ASSERT_TRUE(outcome.error.has_value());
    EXPECT_EQ(outcome.error->code, GitError::Code::Conflict);
    EXPECT_TRUE(RepoState::read(paths_).inProgress());

    auto abort = submitAndWait(operations, makeMergeAbortOperation());
    ASSERT_TRUE(abort.succeeded) << (abort.error ? abort.error->detail : "");
    EXPECT_TRUE(RepoState::read(paths_).isClean());
}

TEST_F(RealRepoTest, AConflictingMergeCanBeResolvedByTakingEitherSide) {
    commitFile("shared.txt", "base\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "left"}));
    commitFile("shared.txt", "left change\n", "left");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("shared.txt", "right change\n", "right");

    OperationRunner operations(*runner_, paths_);
    MergeRequest request;
    request.target = "left";
    request.mode = MergeMode::NoFastForward;
    auto merged = submitAndWait(operations, makeMergeOperation(request));
    ASSERT_FALSE(merged.succeeded);

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status);
    const auto conflicted = status->get()->conflicted();
    ASSERT_EQ(conflicted.size(), 1u);
    EXPECT_FALSE(conflicted[0]->oursBlob.empty());
    EXPECT_FALSE(conflicted[0]->theirsBlob.empty());
    EXPECT_FALSE(conflicted[0]->ancestorBlob.empty())
        << "shared.txt has a real common ancestor (the base commit), so stage 1 must be present";

    ResolveConflictRequest resolve;
    resolve.path = "shared.txt";
    resolve.resolution = ConflictResolution::TakeTheirs;
    auto resolved = submitAndWait(operations, makeResolveConflictOperation(resolve));
    ASSERT_TRUE(resolved.succeeded) << (resolved.error ? resolved.error->detail : "");

    auto afterResolve = reader.read(CancellationToken{});
    ASSERT_TRUE(afterResolve);
    EXPECT_TRUE(afterResolve->get()->conflicted().empty());

    auto content = run({"show", ":shared.txt"});
    ASSERT_TRUE(content);
    EXPECT_EQ(content->out, "left change") << "theirs, from the merge's point of view, is `left`";

    CommitRequest commit;
    commit.message = "Merge left into main";
    auto committed = submitAndWait(operations, makeCommitOperation(commit));
    ASSERT_TRUE(committed.succeeded) << (committed.error ? committed.error->detail : "");
    EXPECT_TRUE(RepoState::read(paths_).isClean());
}

TEST_F(RealRepoTest, WriteResolvedWritesTheEditedContentAndStagesIt) {
    commitFile("shared.txt", "base\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "left"}));
    commitFile("shared.txt", "left change\n", "left");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("shared.txt", "right change\n", "right");

    OperationRunner operations(*runner_, paths_);
    MergeRequest request;
    request.target = "left";
    request.mode = MergeMode::NoFastForward;
    auto merged = submitAndWait(operations, makeMergeOperation(request));
    ASSERT_FALSE(merged.succeeded);

    ResolveConflictRequest resolve;
    resolve.path = "shared.txt";
    resolve.resolution = ConflictResolution::WriteResolved;
    resolve.resolvedContent = "hand-merged result\n";
    auto resolved = submitAndWait(operations, makeResolveConflictOperation(resolve));
    ASSERT_TRUE(resolved.succeeded) << (resolved.error ? resolved.error->detail : "");

    std::ifstream in(repo_ / "shared.txt", std::ios::binary);
    const std::string onDisk((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    EXPECT_EQ(onDisk, "hand-merged result\n");

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto afterResolve = reader.read(CancellationToken{});
    ASSERT_TRUE(afterResolve);
    EXPECT_TRUE(afterResolve->get()->conflicted().empty());

    auto staged = run({"show", ":shared.txt"});
    ASSERT_TRUE(staged);
    EXPECT_EQ(staged->out, "hand-merged result")
        << "the edited content must be what gets staged, not either original side";
}

TEST_F(RealRepoTest, WriteResolvedWithEmptyContentFailsInsteadOfTruncatingTheFile) {
    commitFile("shared.txt", "base\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "left"}));
    commitFile("shared.txt", "left change\n", "left");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("shared.txt", "right change\n", "right");

    OperationRunner operations(*runner_, paths_);
    MergeRequest request;
    request.target = "left";
    request.mode = MergeMode::NoFastForward;
    auto merged = submitAndWait(operations, makeMergeOperation(request));
    ASSERT_FALSE(merged.succeeded);

    ResolveConflictRequest resolve;
    resolve.path = "shared.txt";
    resolve.resolution = ConflictResolution::WriteResolved;
    resolve.resolvedContent = "";
    auto resolved = submitAndWait(operations, makeResolveConflictOperation(resolve));

    EXPECT_FALSE(resolved.succeeded);
    ASSERT_TRUE(resolved.error.has_value());
    EXPECT_EQ(resolved.error->code, GitError::Code::InvalidArgument);

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto stillConflicted = reader.read(CancellationToken{});
    ASSERT_TRUE(stillConflicted);
    EXPECT_EQ(stillConflicted->get()->conflicted().size(), 1u)
        << "a rejected WriteResolved must not touch the working tree or the index";
}

TEST_F(RealRepoTest, MergeReportsDirtyWorkTreeWithNoChoicesAndTheStashFirstRetryStillWorks) {
    commitFile("a.txt", "base\n", "c1");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("a.txt", "feature change\n", "c2 on feature");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    {
        std::ofstream out(repo_ / "a.txt");
        out << "uncommitted local edit\n";
    }

    OperationRunner operations(*runner_, paths_);
    MergeRequest request;
    request.target = "feature";
    request.mode = MergeMode::NoFastForward;
    auto outcome = submitAndWait(operations, makeMergeOperation(request));

    ASSERT_FALSE(outcome.succeeded);
    ASSERT_TRUE(outcome.error.has_value());
    EXPECT_EQ(outcome.error->code, GitError::Code::DirtyWorkTree);
    // No StashAndRetry/Abort choices pushed here anymore -- nothing under
    // app_flutter/lib ever read them for a "merge"-kind outcome
    // ([CULT-orphan-wiring]; see MergeOps.cpp's comment at the same site).
    // Asserted explicitly, not just left unasserted, so a future round
    // cannot mistake the gap for an oversight and re-add them.
    EXPECT_TRUE(outcome.choices.empty());

    // MergeRequest::stashFirst itself is untouched by this round -- it is
    // core-only behaviour with no Dart-side offer surfacing it at all (no
    // merge recovery dialog exists), and it must keep working regardless of
    // whether any choice ever advertised it.
    request.stashFirst = true;
    auto retried = submitAndWait(operations, makeMergeOperation(request));
    ASSERT_TRUE(retried.succeeded) << (retried.error ? retried.error->detail : "");

    auto stashList = run({"stash", "list"});
    ASSERT_TRUE(stashList);
    EXPECT_FALSE(stashList->out.empty()) << "the user's work must be recoverable";
}

TEST_F(RealRepoTest, CherryPicksASingleCommitOntoAnotherBranch) {
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("b.txt", "feature content\n", "feature commit");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));

    auto pick = run({"rev-parse", "feature"});
    ASSERT_TRUE(pick);
    const ObjectId oid = ObjectId::fromHex(pick->out);

    OperationRunner operations(*runner_, paths_);
    CherryPickRequest request;
    request.commits = {oid};
    auto outcome = submitAndWait(operations, makeCherryPickOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    EXPECT_TRUE(std::filesystem::exists(repo_ / "b.txt"));
    auto subject = run({"log", "-1", "--format=%s"});
    ASSERT_TRUE(subject);
    EXPECT_EQ(subject->out, "feature commit");
}

// Spec page 07's MSGS table, Cherry-pick row: the trailing
// "(cherry picked from commit …)" line, which Preferences can turn off.
TEST_F(RealRepoTest, CherryPickRecordOriginAppendsTheSourceLineOnlyWhenAsked) {
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("b.txt", "b\n", "feature b");
    commitFile("c.txt", "c\n", "feature c");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    auto b = run({"rev-parse", "feature~1"});
    auto c = run({"rev-parse", "feature"});
    ASSERT_TRUE(b);
    ASSERT_TRUE(c);

    OperationRunner operations(*runner_, paths_);
    CherryPickRequest with;
    with.commits = {ObjectId::fromHex(b->out)};
    with.recordOrigin = true;
    auto first = submitAndWait(operations, makeCherryPickOperation(with));
    ASSERT_TRUE(first.succeeded) << (first.error ? first.error->detail : "");
    auto body = run({"log", "-1", "--format=%B"});
    ASSERT_TRUE(body);
    EXPECT_NE(body->out.find("(cherry picked from commit " + b->out + ")"), std::string::npos)
        << body->out;

    CherryPickRequest without;
    without.commits = {ObjectId::fromHex(c->out)};
    auto second = submitAndWait(operations, makeCherryPickOperation(without));
    ASSERT_TRUE(second.succeeded) << (second.error ? second.error->detail : "");
    body = run({"log", "-1", "--format=%B"});
    ASSERT_TRUE(body);
    EXPECT_EQ(body->out.find("cherry picked from"), std::string::npos) << body->out;
}

TEST_F(RealRepoTest, CherryPicksARangeInOldestFirstOrder) {
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("f1.txt", "1\n", "feature c1");
    commitFile("f2.txt", "2\n", "feature c2");
    commitFile("f3.txt", "3\n", "feature c3");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));

    RefStore refs(*runner_, paths_);
    auto range = refs.resolveRange("main..feature", CancellationToken{});
    ASSERT_TRUE(range) << range.error().message;
    ASSERT_EQ(range->size(), 3u);

    OperationRunner operations(*runner_, paths_);
    CherryPickRequest request;
    request.commits = *range;
    auto outcome = submitAndWait(operations, makeCherryPickOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto count = run({"rev-list", "--count", "HEAD"});
    ASSERT_TRUE(count);
    EXPECT_EQ(count->out, "4");

    // Applied oldest first, so the resulting history reads the same way round.
    auto subjects = run({"log", "--format=%s", "-3", "--reverse"});
    ASSERT_TRUE(subjects);
    EXPECT_EQ(subjects->out, "feature c1\nfeature c2\nfeature c3");
}

TEST_F(RealRepoTest, CherryPickConflictContinuesToTheNextQueuedPickAfterResolution) {
    commitFile("shared.txt", "base\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("shared.txt", "feature change\n", "feature commit");
    commitFile("other.txt", "unrelated\n", "unrelated commit");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("shared.txt", "main change\n", "main commit");

    RefStore refs(*runner_, paths_);
    auto range = refs.resolveRange("main..feature", CancellationToken{});
    ASSERT_TRUE(range);
    ASSERT_EQ(range->size(), 2u);

    OperationRunner operations(*runner_, paths_);
    CherryPickRequest request;
    request.commits = *range;
    auto outcome = submitAndWait(operations, makeCherryPickOperation(request));

    EXPECT_FALSE(outcome.succeeded);
    ASSERT_TRUE(outcome.error.has_value());
    EXPECT_EQ(outcome.error->code, GitError::Code::Conflict);
    EXPECT_TRUE(RepoState::read(paths_).inProgress());

    ResolveConflictRequest resolve;
    resolve.path = "shared.txt";
    resolve.resolution = ConflictResolution::TakeTheirs;
    auto resolved = submitAndWait(operations, makeResolveConflictOperation(resolve));
    ASSERT_TRUE(resolved.succeeded) << (resolved.error ? resolved.error->detail : "");

    auto continued = submitAndWait(operations, makeCherryPickContinueOperation());
    ASSERT_TRUE(continued.succeeded) << (continued.error ? continued.error->detail : "");

    EXPECT_TRUE(std::filesystem::exists(repo_ / "other.txt"))
        << "the second queued pick must have been applied by --continue";
    EXPECT_TRUE(RepoState::read(paths_).isClean());
}

TEST_F(RealRepoTest, CherryPickSkipDropsTheConflictingCommitAndMovesOn) {
    commitFile("shared.txt", "base\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("shared.txt", "feature change\n", "feature commit");
    commitFile("other.txt", "unrelated\n", "unrelated commit");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("shared.txt", "main change\n", "main commit");

    RefStore refs(*runner_, paths_);
    auto range = refs.resolveRange("main..feature", CancellationToken{});
    ASSERT_TRUE(range);
    ASSERT_EQ(range->size(), 2u);

    OperationRunner operations(*runner_, paths_);
    CherryPickRequest request;
    request.commits = *range;
    auto outcome = submitAndWait(operations, makeCherryPickOperation(request));
    ASSERT_FALSE(outcome.succeeded);
    EXPECT_TRUE(RepoState::read(paths_).inProgress());

    auto skipped = submitAndWait(operations, makeCherryPickSkipOperation());
    ASSERT_TRUE(skipped.succeeded) << (skipped.error ? skipped.error->detail : "");

    EXPECT_TRUE(std::filesystem::exists(repo_ / "other.txt"))
        << "the second queued pick must still have been applied after skipping the first";
    EXPECT_TRUE(RepoState::read(paths_).isClean());

    auto content = run({"cat-file", "-p", "HEAD:shared.txt"});
    ASSERT_TRUE(content);
    EXPECT_EQ(content->out, "main change")
        << "the skipped commit's change to shared.txt is dropped";
}

TEST_F(RealRepoTest, CherryPickAbortUnwindsCleanly) {
    commitFile("shared.txt", "base\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("shared.txt", "feature change\n", "feature commit");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("shared.txt", "main change\n", "main commit");

    auto pick = run({"rev-parse", "feature"});
    ASSERT_TRUE(pick);

    OperationRunner operations(*runner_, paths_);
    CherryPickRequest request;
    request.commits = {ObjectId::fromHex(pick->out)};
    auto outcome = submitAndWait(operations, makeCherryPickOperation(request));
    ASSERT_FALSE(outcome.succeeded);
    EXPECT_TRUE(RepoState::read(paths_).inProgress());

    auto aborted = submitAndWait(operations, makeCherryPickAbortOperation());
    ASSERT_TRUE(aborted.succeeded) << (aborted.error ? aborted.error->detail : "");
    EXPECT_TRUE(RepoState::read(paths_).isClean());

    auto content = run({"cat-file", "-p", "HEAD:shared.txt"});
    ASSERT_TRUE(content);
    EXPECT_EQ(content->out, "main change")
        << "abort must leave the tree exactly as before the pick";
}

TEST_F(RealRepoTest, TakingOursOnAConflictWhereWeDeletedRemovesThePath) {
    commitFile("shared.txt", "base\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "left"}));
    ASSERT_TRUE(run({"rm", "--quiet", "shared.txt"}));
    ASSERT_TRUE(run({"commit", "--quiet", "-m", "delete on left"}));
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("shared.txt", "changed on main\n", "change on main");

    auto merge = run({"merge", "--no-commit", "left"});
    EXPECT_FALSE(merge) << "delete-vs-modify was expected to conflict";

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status);
    const auto conflicted = status->get()->conflicted();
    ASSERT_EQ(conflicted.size(), 1u);
    EXPECT_TRUE(conflicted[0]->theirsBlob.empty()) << "left deleted it, so stage 3 does not exist";

    OperationRunner operations(*runner_, paths_);
    ResolveConflictRequest resolve;
    resolve.path = "shared.txt";
    resolve.resolution = ConflictResolution::TakeTheirs;
    resolve.theirsBlobMissing = true;
    auto resolved = submitAndWait(operations, makeResolveConflictOperation(resolve));
    ASSERT_TRUE(resolved.succeeded) << (resolved.error ? resolved.error->detail : "");

    EXPECT_FALSE(std::filesystem::exists(repo_ / "shared.txt"));
    auto afterResolve = reader.read(CancellationToken{});
    ASSERT_TRUE(afterResolve);
    EXPECT_TRUE(afterResolve->get()->conflicted().empty());
    EXPECT_FALSE(afterResolve->get()->staged().empty());

    ASSERT_TRUE(run({"commit", "--quiet", "-m", "merge left"}));
}

// --- M3: worktrees, stash, tags, fetch/pull/push ----------------------------

TEST_F(RealRepoTest, StashSavesListsAppliesAndDrops) {
    commitFile("a.txt", "one\n", "c1");
    {
        std::ofstream out(repo_ / "a.txt");
        out << "one\nlocal edit\n";
    }

    StashStore store(*runner_, paths_);
    OperationRunner operations(*runner_, paths_);

    StashSaveRequest save;
    save.message = "wip";
    auto saved = submitAndWait(operations, makeStashSaveOperation(save));
    ASSERT_TRUE(saved.succeeded) << (saved.error ? saved.error->detail : "");

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto clean = reader.read(CancellationToken{});
    ASSERT_TRUE(clean);
    EXPECT_TRUE((*clean)->isClean()) << "the edit must have moved into the stash";

    auto listed = store.list(CancellationToken{});
    ASSERT_TRUE(listed) << listed.error().message;
    ASSERT_EQ(listed->size(), 1u);
    EXPECT_NE((*listed)[0].message.find("wip"), std::string::npos);
    EXPECT_FALSE((*listed)[0].oid.empty());

    StashApplyRequest apply;
    apply.index = 0;
    apply.pop = false;
    auto applied = submitAndWait(operations, makeStashApplyOperation(apply));
    ASSERT_TRUE(applied.succeeded) << (applied.error ? applied.error->detail : "");

    auto afterApply = reader.read(CancellationToken{});
    ASSERT_TRUE(afterApply);
    EXPECT_FALSE((*afterApply)->isClean());

    // Apply does not drop the entry -- it is still there afterwards.
    auto stillListed = store.list(CancellationToken{});
    ASSERT_TRUE(stillListed);
    EXPECT_EQ(stillListed->size(), 1u);

    StashDropRequest drop;
    drop.index = 0;
    auto dropped = submitAndWait(operations, makeStashDropOperation(drop));
    ASSERT_TRUE(dropped.succeeded) << (dropped.error ? dropped.error->detail : "");

    auto afterDrop = store.list(CancellationToken{});
    ASSERT_TRUE(afterDrop);
    EXPECT_TRUE(afterDrop->empty());
}

TEST_F(RealRepoTest, StashPopAppliesAndRemovesTheEntry) {
    commitFile("a.txt", "one\n", "c1");
    {
        std::ofstream out(repo_ / "a.txt");
        out << "one\nlocal edit\n";
    }

    OperationRunner operations(*runner_, paths_);
    StashSaveRequest save;
    auto saved = submitAndWait(operations, makeStashSaveOperation(save));
    ASSERT_TRUE(saved.succeeded);

    StashApplyRequest pop;
    pop.index = 0;
    pop.pop = true;
    auto popped = submitAndWait(operations, makeStashApplyOperation(pop));
    ASSERT_TRUE(popped.succeeded) << (popped.error ? popped.error->detail : "");

    StashStore store(*runner_, paths_);
    auto listed = store.list(CancellationToken{});
    ASSERT_TRUE(listed);
    EXPECT_TRUE(listed->empty()) << "pop must drop the entry on success";

    WorkingCopyStatusReader reader(*runner_, paths_);
    auto status = reader.read(CancellationToken{});
    ASSERT_TRUE(status);
    EXPECT_FALSE((*status)->isClean());
}

TEST_F(RealRepoTest, StashSaveRefusesWhenThereIsNothingToStash) {
    commitFile("a.txt", "one\n", "c1");

    OperationRunner operations(*runner_, paths_);
    StashSaveRequest save;
    auto outcome = submitAndWait(operations, makeStashSaveOperation(save));

    EXPECT_FALSE(outcome.succeeded);
    ASSERT_TRUE(outcome.error.has_value());
    EXPECT_EQ(outcome.error->code, GitError::Code::InvalidArgument);
}

TEST_F(RealRepoTest, StashBranchCreatesABranchFromAStashedChange) {
    commitFile("a.txt", "one\n", "c1");
    {
        std::ofstream out(repo_ / "a.txt");
        out << "one\nfrom stash\n";
    }

    OperationRunner operations(*runner_, paths_);
    StashSaveRequest save;
    auto saved = submitAndWait(operations, makeStashSaveOperation(save));
    ASSERT_TRUE(saved.succeeded);

    StashBranchRequest branch;
    branch.index = 0;
    branch.branchName = "from-stash";
    auto outcome = submitAndWait(operations, makeStashBranchOperation(branch));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    RefStore refs(*runner_, paths_);
    auto head = refs.readHead(CancellationToken{});
    ASSERT_TRUE(head);
    EXPECT_EQ(head->branchName, "from-stash");

    // The edit was never staged before it was stashed, so `stash branch`
    // restores it the same way: present in the working tree, not the index.
    auto content = fsutil::readSmallFile(repo_ / "a.txt");
    ASSERT_TRUE(content.has_value());
    EXPECT_NE(content->find("from stash"), std::string::npos);
}

TEST_F(RealRepoTest, CreatesAnnotatedAndLightweightTagsAndDeletesThem) {
    commitFile("a.txt", "1\n", "c1");

    OperationRunner operations(*runner_, paths_);

    CreateTagRequest lightweight;
    lightweight.name = "v1.0-lw";
    auto created1 = submitAndWait(operations, makeCreateTagOperation(lightweight));
    ASSERT_TRUE(created1.succeeded) << (created1.error ? created1.error->detail : "");

    CreateTagRequest annotated;
    annotated.name = "v1.0";
    annotated.message = "First release";
    auto created2 = submitAndWait(operations, makeCreateTagOperation(annotated));
    ASSERT_TRUE(created2.succeeded) << (created2.error ? created2.error->detail : "");

    RefStore refs(*runner_, paths_);
    auto snapshot = refs.load(CancellationToken{});
    ASSERT_TRUE(snapshot);
    EXPECT_EQ((*snapshot)->ofKind(RefKind::Tag).size(), 2u);

    auto typeCheck = run({"cat-file", "-t", "v1.0"});
    ASSERT_TRUE(typeCheck);
    EXPECT_EQ(typeCheck->out, "tag") << "the annotated tag must be a real tag object";

    DeleteTagRequest deleteRequest;
    deleteRequest.name = "v1.0-lw";
    auto deleted = submitAndWait(operations, makeDeleteTagOperation(deleteRequest));
    ASSERT_TRUE(deleted.succeeded) << (deleted.error ? deleted.error->detail : "");

    auto afterDelete = refs.load(CancellationToken{});
    ASSERT_TRUE(afterDelete);
    EXPECT_EQ((*afterDelete)->ofKind(RefKind::Tag).size(), 1u);
}

TEST_F(RealRepoTest, RejectsAnInvalidTagNameBeforeRunningGit) {
    commitFile("a.txt", "1\n", "c1");

    OperationRunner operations(*runner_, paths_);
    CreateTagRequest request;
    request.name = "bad tag name";
    auto outcome = submitAndWait(operations, makeCreateTagOperation(request));

    EXPECT_FALSE(outcome.succeeded);
    ASSERT_TRUE(outcome.error.has_value());
    EXPECT_EQ(outcome.error->code, GitError::Code::InvalidArgument);
}

TEST_F(RealRepoTest, ListsAddsLocksAndRemovesWorktrees) {
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"branch", "feature"}));

    WorktreeStore store(*runner_, paths_);
    auto initial = store.list(CancellationToken{});
    ASSERT_TRUE(initial) << initial.error().message;
    ASSERT_EQ(initial->size(), 1u);
    EXPECT_TRUE((*initial)[0].isMain);

    const std::filesystem::path linkedPath =
        repo_.parent_path() / (repo_.filename().string() + "-wt");
    std::filesystem::remove_all(linkedPath);

    OperationRunner operations(*runner_, paths_);
    AddWorktreeRequest add;
    add.path = linkedPath;
    add.branch = "feature";
    auto added = submitAndWait(operations, makeAddWorktreeOperation(add));
    ASSERT_TRUE(added.succeeded) << (added.error ? added.error->detail : "");
    EXPECT_TRUE(std::filesystem::exists(linkedPath / "a.txt"));

    auto afterAdd = store.list(CancellationToken{});
    ASSERT_TRUE(afterAdd);
    ASSERT_EQ(afterAdd->size(), 2u);

    LockWorktreeRequest lock;
    lock.path = linkedPath;
    lock.reason = "in use";
    auto locked = submitAndWait(operations, makeLockWorktreeOperation(lock));
    ASSERT_TRUE(locked.succeeded) << (locked.error ? locked.error->detail : "");

    auto afterLock = store.list(CancellationToken{});
    ASSERT_TRUE(afterLock);
    // std::filesystem::equivalent, not ==: git reports each worktree's
    // realpath, which on macOS differs textually from linkedPath (built
    // through /var, a symlink to /private/var) even though it names the same
    // directory.
    auto lockedEntry =
        std::find_if(afterLock->begin(), afterLock->end(), [&](const WorktreeInfo& wt) {
            return std::filesystem::equivalent(wt.path, linkedPath);
        });
    ASSERT_NE(lockedEntry, afterLock->end());
    EXPECT_TRUE(lockedEntry->isLocked);
    EXPECT_EQ(lockedEntry->lockReason, "in use");

    // Removing a locked worktree without force must fail.
    RemoveWorktreeRequest remove;
    remove.path = linkedPath;
    auto blocked = submitAndWait(operations, makeRemoveWorktreeOperation(remove));
    EXPECT_FALSE(blocked.succeeded);

    // ...and it must offer no recovery choice. `--force` cannot get past a
    // lock -- measured, `remove` and `remove --force` fail identically and
    // only `remove -f -f` succeeds -- and RemoveWorktreeRequest::force is a
    // bool, so the second one cannot be sent at all. A "Remove anyway"
    // choice here is a control that promises what the capi cannot do, which
    // is the shape the deleted autoFetchPrune switch is recorded under.
    //
    // The dirty case does not need one either: the Remove worktree dialog
    // asks for --force up front, so by the time an outcome comes back the
    // decision has already been made.
    EXPECT_TRUE(blocked.choices.empty()) << "a failed worktree removal must offer no force path";

    UnlockWorktreeRequest unlock;
    unlock.path = linkedPath;
    auto unlocked = submitAndWait(operations, makeUnlockWorktreeOperation(unlock));
    ASSERT_TRUE(unlocked.succeeded) << (unlocked.error ? unlocked.error->detail : "");

    auto removed = submitAndWait(operations, makeRemoveWorktreeOperation(remove));
    ASSERT_TRUE(removed.succeeded) << (removed.error ? removed.error->detail : "");
    EXPECT_FALSE(std::filesystem::exists(linkedPath));

    auto finalList = store.list(CancellationToken{});
    ASSERT_TRUE(finalList);
    EXPECT_EQ(finalList->size(), 1u);
}

TEST_F(RealRepoTest, PrunesAWorktreeWhoseDirectoryWasDeletedManually) {
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"branch", "feature"}));

    const std::filesystem::path linkedPath =
        repo_.parent_path() / (repo_.filename().string() + "-prune-wt");
    std::filesystem::remove_all(linkedPath);
    ASSERT_TRUE(run({"worktree", "add", linkedPath.string(), "feature"}));

    // Simulate the user deleting the worktree directory from a file manager
    // instead of using `git worktree remove`.
    std::filesystem::remove_all(linkedPath);

    OperationRunner operations(*runner_, paths_);
    auto pruned = submitAndWait(operations, makePruneWorktreesOperation(PruneWorktreesRequest{}));
    ASSERT_TRUE(pruned.succeeded) << (pruned.error ? pruned.error->detail : "");

    WorktreeStore store(*runner_, paths_);
    auto afterPrune = store.list(CancellationToken{});
    ASSERT_TRUE(afterPrune);
    EXPECT_EQ(afterPrune->size(), 1u) << "the stale worktree entry must be gone";
}

/// Fixture for the fetch/pull/push tests: a bare "remote" repository plus a
/// local clone-equivalent (an ordinary repo with `origin` pointed at the bare
/// one), all on local disk so the tests need no network.
class RemoteRepoTest : public RealRepoTest {
protected:
    void SetUp() override {
        RealRepoTest::SetUp();
        if (installation_.executable.empty()) {
            return;
        }
        remote_ = repo_.parent_path() / (repo_.filename().string() + "-remote.git");
        std::filesystem::remove_all(remote_);
        GitCommand initBare(
            remote_.parent_path(),
            {"init", "--quiet", "--bare", "--initial-branch=main", remote_.string()});
        initBare.timeout = std::chrono::seconds(30);
        ASSERT_TRUE(runner_->run(initBare, CancellationToken{}));

        ASSERT_TRUE(run({"remote", "add", "origin", remote_.string()}));
    }

    void TearDown() override {
        std::error_code ec;
        std::filesystem::remove_all(remote_, ec);
        RealRepoTest::TearDown();
    }

    std::filesystem::path remote_;
};

TEST_F(RemoteRepoTest, PushesSeveralBranchesInOneOperation) {
    // Spec page 13's multi-select push. One `git push origin a b c`, not N
    // operations: git updates each ref in turn and reports per-ref status,
    // which is the "依序執行，失敗不中斷其餘" behaviour the batch needs, and
    // one command means one background task (spec page 10) rather than N
    // OPERATION_FINISHED events.
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"branch", "feature-one"}));
    ASSERT_TRUE(run({"branch", "feature-two"}));

    OperationRunner operations(*runner_, paths_);
    PushRequest push;
    push.remoteName = "origin";
    push.branches = {"main", "feature-one", "feature-two"};
    auto pushed = submitAndWait(operations, makePushOperation(push));
    ASSERT_TRUE(pushed.succeeded) << (pushed.error ? pushed.error->detail : "");

    for (const char* branch : {"main", "feature-one", "feature-two"}) {
        auto listed = run({"ls-remote", remote_.string(), std::string("refs/heads/") + branch});
        ASSERT_TRUE(listed);
        EXPECT_FALSE(listed->out.empty()) << branch << " was not pushed";
    }
}

TEST_F(RemoteRepoTest, PushWithNoBranchesStillPushesTheCurrentOne) {
    // branchCount 0 keeps the pre-existing "let git decide" behaviour: no
    // refspec is passed at all, so git pushes the current branch through its
    // configured upstream. It is *not* equivalent to passing the current
    // branch's name -- without an upstream git refuses outright, which is why
    // the first push here has to name the branch and set one up.
    commitFile("a.txt", "1\n", "c1");

    OperationRunner operations(*runner_, paths_);
    PushRequest first;
    first.remoteName = "origin";
    first.branches = {"main"};
    first.setUpstream = true;
    auto initial = submitAndWait(operations, makePushOperation(first));
    ASSERT_TRUE(initial.succeeded) << (initial.error ? initial.error->detail : "");

    commitFile("a.txt", "2\n", "c2");
    auto local = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(local);

    PushRequest followUp;
    followUp.remoteName = "origin";
    auto pushed = submitAndWait(operations, makePushOperation(followUp));
    ASSERT_TRUE(pushed.succeeded) << (pushed.error ? pushed.error->detail : "");

    auto remoteHead = run({"ls-remote", remote_.string(), "refs/heads/main"});
    ASSERT_TRUE(remoteHead);
    EXPECT_NE(remoteHead->out.find(local->out), std::string::npos);
}

TEST_F(RemoteRepoTest, PushesFetchesAndPulls) {
    commitFile("a.txt", "1\n", "c1");

    OperationRunner operations(*runner_, paths_);
    PushRequest push;
    push.remoteName = "origin";
    push.branches = {"main"};
    push.setUpstream = true;
    auto pushed = submitAndWait(operations, makePushOperation(push));
    ASSERT_TRUE(pushed.succeeded) << (pushed.error ? pushed.error->detail : "");

    auto remoteHead = run({"ls-remote", remote_.string(), "refs/heads/main"});
    ASSERT_TRUE(remoteHead);
    EXPECT_FALSE(remoteHead->out.empty());

    RemoteStore remotes(*runner_, paths_);
    auto listed = remotes.list(CancellationToken{});
    ASSERT_TRUE(listed) << listed.error().message;
    ASSERT_EQ(listed->size(), 1u);
    EXPECT_EQ((*listed)[0].name, "origin");
    EXPECT_EQ((*listed)[0].fetchUrl, remote_.string());

    // A second local commit lands directly in the bare remote by pushing from a
    // throwaway path, standing in for a teammate's push.
    const std::filesystem::path other =
        repo_.parent_path() / (repo_.filename().string() + "-other");
    std::filesystem::remove_all(other);
    GitCommand clone(other.parent_path(), {"clone", "--quiet", remote_.string(), other.string()});
    clone.timeout = std::chrono::seconds(60);
    ASSERT_TRUE(runner_->run(clone, CancellationToken{}));
    GitCommand configEmail(other, {"config", "user.email", "teammate@example.invalid"});
    ASSERT_TRUE(runner_->run(configEmail, CancellationToken{}));
    GitCommand configName(other, {"config", "user.name", "Teammate"});
    ASSERT_TRUE(runner_->run(configName, CancellationToken{}));
    {
        std::ofstream out(other / "teammate.txt");
        out << "teammate work\n";
    }
    GitCommand add(other, {"add", "teammate.txt"});
    ASSERT_TRUE(runner_->run(add, CancellationToken{}));
    GitCommand commit(other, {"commit", "--quiet", "-m", "teammate commit"});
    ASSERT_TRUE(runner_->run(commit, CancellationToken{}));
    GitCommand push2(other, {"push", "--quiet", "origin", "main"});
    push2.timeout = std::chrono::seconds(60);
    ASSERT_TRUE(runner_->run(push2, CancellationToken{}));
    std::filesystem::remove_all(other);

    FetchRequest fetch;
    fetch.remoteName = "origin";
    auto fetched = submitAndWait(operations, makeFetchOperation(fetch));
    ASSERT_TRUE(fetched.succeeded) << (fetched.error ? fetched.error->detail : "");
    EXPECT_FALSE(std::filesystem::exists(repo_ / "teammate.txt"))
        << "fetch must not touch the working tree";

    PullRequest pull;
    pull.remoteName = "origin";
    pull.branch = "main";
    auto pulled = submitAndWait(operations, makePullOperation(pull));
    ASSERT_TRUE(pulled.succeeded) << (pulled.error ? pulled.error->detail : "");
    EXPECT_TRUE(std::filesystem::exists(repo_ / "teammate.txt"));
}

TEST_F(RemoteRepoTest, ForceWithLeaseRefusesAStalePushAndSucceedsAfterRefetching) {
    commitFile("a.txt", "1\n", "c1");

    OperationRunner operations(*runner_, paths_);
    PushRequest push;
    push.remoteName = "origin";
    push.branches = {"main"};
    push.setUpstream = true;
    auto pushed = submitAndWait(operations, makePushOperation(push));
    ASSERT_TRUE(pushed.succeeded);

    // A teammate pushes a commit we have not fetched.
    const std::filesystem::path other =
        repo_.parent_path() / (repo_.filename().string() + "-lease-other");
    std::filesystem::remove_all(other);
    GitCommand clone(other.parent_path(), {"clone", "--quiet", remote_.string(), other.string()});
    clone.timeout = std::chrono::seconds(60);
    ASSERT_TRUE(runner_->run(clone, CancellationToken{}));
    GitCommand configEmail(other, {"config", "user.email", "teammate@example.invalid"});
    ASSERT_TRUE(runner_->run(configEmail, CancellationToken{}));
    GitCommand configName(other, {"config", "user.name", "Teammate"});
    ASSERT_TRUE(runner_->run(configName, CancellationToken{}));
    {
        std::ofstream out(other / "teammate.txt");
        out << "teammate work\n";
    }
    GitCommand add(other, {"add", "teammate.txt"});
    ASSERT_TRUE(runner_->run(add, CancellationToken{}));
    GitCommand commit(other, {"commit", "--quiet", "-m", "teammate commit"});
    ASSERT_TRUE(runner_->run(commit, CancellationToken{}));
    GitCommand push2(other, {"push", "--quiet", "origin", "main"});
    push2.timeout = std::chrono::seconds(60);
    ASSERT_TRUE(runner_->run(push2, CancellationToken{}));
    std::filesystem::remove_all(other);

    // We amend our own commit (rewriting history) without having fetched the
    // teammate's push, then try to force-push over it.
    commitFile("a.txt", "2\n", "c2");

    PushRequest forcePush;
    forcePush.remoteName = "origin";
    forcePush.branches = {"main"};
    forcePush.force = PushForceMode::ForceWithLease;
    auto rejected = submitAndWait(operations, makePushOperation(forcePush));
    EXPECT_FALSE(rejected.succeeded)
        << "force-with-lease must refuse when the remote moved since our last fetch";
    ASSERT_TRUE(rejected.error.has_value());
    EXPECT_EQ(rejected.error->code, GitError::Code::NonFastForward);

    // After fetching, the lease is up to date and the same push must succeed.
    FetchRequest fetch;
    fetch.remoteName = "origin";
    auto fetched = submitAndWait(operations, makeFetchOperation(fetch));
    ASSERT_TRUE(fetched.succeeded);

    auto retried = submitAndWait(operations, makePushOperation(forcePush));
    ASSERT_TRUE(retried.succeeded) << (retried.error ? retried.error->detail : "");
}

// --- M4: reset / restore / clean --------------------------------------------

TEST_F(RealRepoTest, SoftResetMovesHeadButKeepsTheIndexAndWorkTree) {
    commitFile("a.txt", "1\n", "c1");
    commitFile("a.txt", "2\n", "c2");
    auto first = run({"rev-parse", "HEAD~1"});
    ASSERT_TRUE(first);

    OperationRunner operations(*runner_, paths_);
    ResetRequest request;
    request.target = first->out;
    request.mode = ResetMode::Soft;
    auto outcome = submitAndWait(operations, makeResetOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);
    EXPECT_EQ(head->out, first->out);
    // The change from c2 must still be staged.
    auto staged = run({"diff", "--cached", "--name-only"});
    ASSERT_TRUE(staged);
    EXPECT_EQ(staged->out, "a.txt");
}

TEST_F(RealRepoTest, MixedResetMovesHeadAndUnstagesButKeepsTheWorkTree) {
    commitFile("a.txt", "1\n", "c1");
    commitFile("a.txt", "2\n", "c2");
    auto first = run({"rev-parse", "HEAD~1"});
    ASSERT_TRUE(first);

    OperationRunner operations(*runner_, paths_);
    ResetRequest request;
    request.target = first->out;
    request.mode = ResetMode::Mixed;
    auto outcome = submitAndWait(operations, makeResetOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto staged = run({"diff", "--cached", "--name-only"});
    ASSERT_TRUE(staged);
    EXPECT_TRUE(staged->out.empty());
    std::ifstream in(repo_ / "a.txt");
    std::string content((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    EXPECT_EQ(content, "2\n") << "the work tree must be untouched by a mixed reset";
}

TEST_F(RealRepoTest, HardResetDiscardsTheIndexAndWorkTree) {
    commitFile("a.txt", "1\n", "c1");
    commitFile("a.txt", "2\n", "c2");
    auto first = run({"rev-parse", "HEAD~1"});
    ASSERT_TRUE(first);

    OperationRunner operations(*runner_, paths_);
    ResetRequest request;
    request.target = first->out;
    request.mode = ResetMode::Hard;
    auto outcome = submitAndWait(operations, makeResetOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    std::ifstream in(repo_ / "a.txt");
    std::string content((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    EXPECT_EQ(content, "1\n");
}

TEST_F(RealRepoTest, RestoreStagedUnstagesWithoutTouchingTheWorkTree) {
    commitFile("a.txt", "1\n", "c1");
    {
        std::ofstream out(repo_ / "a.txt", std::ios::trunc);
        out << "2\n";
    }
    ASSERT_TRUE(run({"add", "a.txt"}));

    OperationRunner operations(*runner_, paths_);
    RestoreRequest request;
    request.paths = {"a.txt"};
    request.staged = true;
    auto outcome = submitAndWait(operations, makeRestoreOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto staged = run({"diff", "--cached", "--name-only"});
    ASSERT_TRUE(staged);
    EXPECT_TRUE(staged->out.empty());
    std::ifstream in(repo_ / "a.txt");
    std::string content((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    EXPECT_EQ(content, "2\n") << "unstaging must not touch the work tree";
}

TEST_F(RealRepoTest, RestoreWorkTreeDiscardsUnstagedChanges) {
    commitFile("a.txt", "1\n", "c1");
    {
        std::ofstream out(repo_ / "a.txt", std::ios::trunc);
        out << "scratch\n";
    }

    OperationRunner operations(*runner_, paths_);
    RestoreRequest request;
    request.paths = {"a.txt"};
    request.staged = false;
    auto outcome = submitAndWait(operations, makeRestoreOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    std::ifstream in(repo_ / "a.txt");
    std::string content((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    EXPECT_EQ(content, "1\n");
}

TEST_F(RealRepoTest, CleanPreviewListsUntrackedFilesWithoutRemovingThem) {
    commitFile("a.txt", "1\n", "c1");
    {
        std::ofstream out(repo_ / "scratch.txt");
        out << "junk\n";
    }

    CleanPreviewer previewer(*runner_, paths_);
    auto preview = previewer.preview(false, CancellationToken{});
    ASSERT_TRUE(preview) << preview.error().message;
    ASSERT_EQ(preview->size(), 1u);
    EXPECT_EQ((*preview)[0].path, "scratch.txt");
    EXPECT_TRUE(std::filesystem::exists(repo_ / "scratch.txt"))
        << "a preview must never touch the filesystem";
}

TEST_F(RealRepoTest, CleanRemovesUntrackedFiles) {
    commitFile("a.txt", "1\n", "c1");
    {
        std::ofstream out(repo_ / "scratch.txt");
        out << "junk\n";
    }

    OperationRunner operations(*runner_, paths_);
    CleanRequest request;
    auto outcome = submitAndWait(operations, makeCleanOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");
    EXPECT_FALSE(std::filesystem::exists(repo_ / "scratch.txt"));
    EXPECT_TRUE(std::filesystem::exists(repo_ / "a.txt")) << "tracked files must be untouched";
}

// --- M4: interactive and plain rebase ---------------------------------------

TEST_F(RealRepoTest, RebasePlanListsCommitsOldestFirst) {
    commitFile("base.txt", "base\n", "base");
    auto base = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(base);
    commitFile("a.txt", "1\n", "c1");
    commitFile("b.txt", "2\n", "c2");

    RebasePlanner planner(*runner_, paths_);
    auto plan = planner.plan(base->out, CancellationToken{});
    ASSERT_TRUE(plan) << plan.error().message;
    ASSERT_EQ(plan->size(), 2u);
    EXPECT_EQ((*plan)[0].subject, "c1");
    EXPECT_EQ((*plan)[1].subject, "c2");
    EXPECT_EQ((*plan)[0].action, RebaseTodoEntry::Action::Pick);
}

TEST_F(RealRepoTest, InteractiveRebaseAppliesReorderingAndDrops) {
    commitFile("base.txt", "base\n", "base");
    auto base = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(base);
    commitFile("a.txt", "1\n", "c1");
    commitFile("b.txt", "2\n", "c2");
    commitFile("c.txt", "3\n", "c3");

    RebasePlanner planner(*runner_, paths_);
    auto plan = planner.plan(base->out, CancellationToken{});
    ASSERT_TRUE(plan);
    ASSERT_EQ(plan->size(), 3u);

    // Reorder c2 before c1, and drop c3 entirely.
    RebaseInteractiveRequest request;
    request.upstream = base->out;
    request.todo = {(*plan)[1], (*plan)[0]};
    request.todo[1].action = RebaseTodoEntry::Action::Pick;

    OperationRunner operations(*runner_, paths_);
    auto outcome = submitAndWait(operations, makeRebaseInteractiveOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");
    EXPECT_TRUE(RepoState::read(paths_).isClean());

    auto subjects = run({"log", "--format=%s", "--reverse"});
    ASSERT_TRUE(subjects);
    EXPECT_EQ(subjects->out, "base\nc2\nc1") << "c2 must now come before c1, and c3 must be gone";
    EXPECT_FALSE(std::filesystem::exists(repo_ / "c.txt"));
}

TEST_F(RealRepoTest, InteractiveRebaseSquashesCommitsTogether) {
    commitFile("base.txt", "base\n", "base");
    auto base = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(base);
    commitFile("a.txt", "1\n", "c1");
    commitFile("a.txt", "2\n", "c2 to squash");

    RebasePlanner planner(*runner_, paths_);
    auto plan = planner.plan(base->out, CancellationToken{});
    ASSERT_TRUE(plan);
    ASSERT_EQ(plan->size(), 2u);

    RebaseInteractiveRequest request;
    request.upstream = base->out;
    request.todo = *plan;
    request.todo[1].action = RebaseTodoEntry::Action::Squash;

    OperationRunner operations(*runner_, paths_);
    auto outcome = submitAndWait(operations, makeRebaseInteractiveOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto count = run({"rev-list", "--count", "HEAD"});
    ASSERT_TRUE(count);
    EXPECT_EQ(count->out, "2") << "base + one squashed commit";
    std::ifstream in(repo_ / "a.txt");
    std::string content((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    EXPECT_EQ(content, "2\n");
}

TEST_F(RealRepoTest, RebaseConflictContinuesAfterResolution) {
    commitFile("shared.txt", "base\n", "base");
    auto base = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(base);
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("shared.txt", "feature change\n", "feature commit");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("shared.txt", "main change\n", "main commit");
    ASSERT_TRUE(run({"switch", "--quiet", "feature"}));

    RebasePlanner planner(*runner_, paths_);
    auto plan = planner.plan("main", CancellationToken{});
    ASSERT_TRUE(plan);
    ASSERT_EQ(plan->size(), 1u);

    RebaseInteractiveRequest request;
    request.upstream = "main";
    request.todo = *plan;

    OperationRunner operations(*runner_, paths_);
    auto outcome = submitAndWait(operations, makeRebaseInteractiveOperation(request));
    EXPECT_FALSE(outcome.succeeded);
    ASSERT_TRUE(outcome.error.has_value());
    EXPECT_EQ(outcome.error->code, GitError::Code::Conflict);
    EXPECT_TRUE(RepoState::read(paths_).inProgress());

    ResolveConflictRequest resolve;
    resolve.path = "shared.txt";
    resolve.resolution = ConflictResolution::TakeTheirs;
    auto resolved = submitAndWait(operations, makeResolveConflictOperation(resolve));
    ASSERT_TRUE(resolved.succeeded) << (resolved.error ? resolved.error->detail : "");

    auto continued = submitAndWait(operations, makeRebaseContinueOperation());
    ASSERT_TRUE(continued.succeeded) << (continued.error ? continued.error->detail : "");
    EXPECT_TRUE(RepoState::read(paths_).isClean());

    auto content = run({"cat-file", "-p", "HEAD:shared.txt"});
    ASSERT_TRUE(content);
    EXPECT_EQ(content->out, "feature change");
}

TEST_F(RealRepoTest, RebaseSkipDropsTheConflictingCommitAndMovesOn) {
    commitFile("shared.txt", "base\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("shared.txt", "feature change\n", "feature commit");
    commitFile("other.txt", "unrelated\n", "unrelated commit");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("shared.txt", "main change\n", "main commit");
    ASSERT_TRUE(run({"switch", "--quiet", "feature"}));

    OperationRunner operations(*runner_, paths_);
    RebaseRequest request;
    request.upstream = "main";
    auto outcome = submitAndWait(operations, makeRebaseOperation(request));
    ASSERT_FALSE(outcome.succeeded);
    EXPECT_TRUE(RepoState::read(paths_).inProgress());

    auto skipped = submitAndWait(operations, makeRebaseSkipOperation());
    ASSERT_TRUE(skipped.succeeded) << (skipped.error ? skipped.error->detail : "");
    EXPECT_TRUE(RepoState::read(paths_).isClean());
    EXPECT_TRUE(std::filesystem::exists(repo_ / "other.txt"))
        << "the commit queued after the skipped one must still land";
}

TEST_F(RealRepoTest, RebaseAbortUnwindsCleanly) {
    commitFile("shared.txt", "base\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("shared.txt", "feature change\n", "feature commit");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("shared.txt", "main change\n", "main commit");
    ASSERT_TRUE(run({"switch", "--quiet", "feature"}));
    auto beforeRebase = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(beforeRebase);

    OperationRunner operations(*runner_, paths_);
    RebaseRequest request;
    request.upstream = "main";
    auto outcome = submitAndWait(operations, makeRebaseOperation(request));
    ASSERT_FALSE(outcome.succeeded);
    EXPECT_TRUE(RepoState::read(paths_).inProgress());

    auto aborted = submitAndWait(operations, makeRebaseAbortOperation());
    ASSERT_TRUE(aborted.succeeded) << (aborted.error ? aborted.error->detail : "");
    EXPECT_TRUE(RepoState::read(paths_).isClean());

    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);
    EXPECT_EQ(head->out, beforeRebase->out);
}

TEST_F(RealRepoTest, PlainRebaseReplaysCommitsOntoANewBaseUnchanged) {
    commitFile("base.txt", "base\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("a.txt", "1\n", "feature c1");
    commitFile("b.txt", "2\n", "feature c2");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("other.txt", "unrelated\n", "main commit");

    OperationRunner operations(*runner_, paths_);
    ASSERT_TRUE(run({"switch", "--quiet", "feature"}));
    RebaseRequest request;
    request.upstream = "main";
    auto outcome = submitAndWait(operations, makeRebaseOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto subjects = run({"log", "--format=%s", "-2"});
    ASSERT_TRUE(subjects);
    EXPECT_EQ(subjects->out, "feature c2\nfeature c1")
        << "messages must be preserved exactly by a non-interactive rebase";
    EXPECT_TRUE(std::filesystem::exists(repo_ / "other.txt"));
}

// The Rebase onto mock delta (G1d): DLGS's Rebase onto mock offers
// 「保留 merge commit（--rebase-merges）」 and 「自動 squash 標記過的 fixup
// commit」 -- both require RebaseRequest to carry the flag through to a plain,
// non-interactive `git rebase`. Measured first (scratch repo, git 2.55.0)
// rather than assumed: `git rebase --autosquash <upstream>` with no `-i` at
// all folds a `fixup!` commit and exits 0, and git's own docs
// (https://git-scm.com/docs/git-rebase) confirm --autosquash "uses the
// --interactive machinery internally, but it can be run without an explicit
// --interactive" -- true since at least the 2.22.0 docs snapshot.
TEST_F(RealRepoTest, RebaseAutosquashFoldsFixupCommitsWhenEnabled) {
    commitFile("base.txt", "base\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("a.txt", "1\n", "feature c1");
    commitFile("b.txt", "2\n", "feature c2");
    commitFile("a.txt", "1 fixed\n", "fixup! feature c1");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("other.txt", "unrelated\n", "main commit");
    ASSERT_TRUE(run({"switch", "--quiet", "feature"}));

    OperationRunner operations(*runner_, paths_);
    RebaseRequest request;
    request.upstream = "main";
    request.autosquash = true;
    auto outcome = submitAndWait(operations, makeRebaseOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto subjects = run({"log", "--format=%s"});
    ASSERT_TRUE(subjects);
    EXPECT_EQ(subjects->out, "feature c2\nfeature c1\nmain commit\nbase")
        << "the fixup! commit must be folded into feature c1, not replayed on its own";
}

TEST_F(RealRepoTest, RebaseWithoutAutosquashReplaysFixupCommitsUnfolded) {
    commitFile("base.txt", "base\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("a.txt", "1\n", "feature c1");
    commitFile("a.txt", "1 fixed\n", "fixup! feature c1");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("other.txt", "unrelated\n", "main commit");
    ASSERT_TRUE(run({"switch", "--quiet", "feature"}));

    OperationRunner operations(*runner_, paths_);
    RebaseRequest request;
    request.upstream = "main";
    auto outcome = submitAndWait(operations, makeRebaseOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto subjects = run({"log", "--format=%s"});
    ASSERT_TRUE(subjects);
    EXPECT_EQ(subjects->out, "fixup! feature c1\nfeature c1\nmain commit\nbase")
        << "the default request.autosquash = false must leave the fixup! commit unfolded";
}

// Measured (scratch repo, git 2.55.0): a merge commit rebased with the
// default apply backend is flattened -- 0 merge commits survive. With
// --rebase-merges the same rebase preserves it -- 1 merge commit survives.
TEST_F(RealRepoTest, RebaseMergesPreservesAMergeCommitWhenEnabled) {
    commitFile("base.txt", "base\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("c1.txt", "1\n", "feature c1");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "side"}));
    commitFile("c2.txt", "2\n", "side c2");
    ASSERT_TRUE(run({"switch", "--quiet", "feature"}));
    ASSERT_TRUE(run({"merge", "--quiet", "--no-ff", "side", "-m", "merge side into feature"}));
    commitFile("c3.txt", "3\n", "feature c3");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("other.txt", "unrelated\n", "main commit");
    ASSERT_TRUE(run({"switch", "--quiet", "feature"}));

    auto beforeMerges = run({"rev-list", "--count", "--merges", "HEAD"});
    ASSERT_TRUE(beforeMerges);
    ASSERT_EQ(beforeMerges->out, "1");

    OperationRunner operations(*runner_, paths_);
    RebaseRequest request;
    request.upstream = "main";
    request.rebaseMerges = true;
    auto outcome = submitAndWait(operations, makeRebaseOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto afterMerges = run({"rev-list", "--count", "--merges", "HEAD"});
    ASSERT_TRUE(afterMerges);
    EXPECT_EQ(afterMerges->out, "1")
        << "--rebase-merges must preserve the merge commit rather than flattening it";
}

TEST_F(RealRepoTest, RebaseWithoutRebaseMergesFlattensAMergeCommit) {
    commitFile("base.txt", "base\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("c1.txt", "1\n", "feature c1");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "side"}));
    commitFile("c2.txt", "2\n", "side c2");
    ASSERT_TRUE(run({"switch", "--quiet", "feature"}));
    ASSERT_TRUE(run({"merge", "--quiet", "--no-ff", "side", "-m", "merge side into feature"}));
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("other.txt", "unrelated\n", "main commit");
    ASSERT_TRUE(run({"switch", "--quiet", "feature"}));

    OperationRunner operations(*runner_, paths_);
    RebaseRequest request;
    request.upstream = "main";
    auto outcome = submitAndWait(operations, makeRebaseOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto afterMerges = run({"rev-list", "--count", "--merges", "HEAD"});
    ASSERT_TRUE(afterMerges);
    EXPECT_EQ(afterMerges->out, "0")
        << "the default request.rebaseMerges = false must flatten the merge commit, as before";
}

// --- M4: blame ---------------------------------------------------------------

TEST_F(RealRepoTest, BlameAttributesEachLineToTheCommitThatIntroducedIt) {
    {
        std::ofstream out(repo_ / "a.txt");
        out << "line one\nline two\n";
    }
    ASSERT_TRUE(run({"add", "a.txt"}));
    ASSERT_TRUE(run({"commit", "--quiet", "-m", "first two lines"}));
    auto first = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(first);

    {
        std::ofstream out(repo_ / "a.txt", std::ios::app);
        out << "line three\n";
    }
    ASSERT_TRUE(run({"add", "a.txt"}));
    ASSERT_TRUE(run({"commit", "--quiet", "-m", "add a third line"}));
    auto second = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(second);

    BlameStore blame(*runner_, paths_);
    auto result = blame.blame("a.txt", "", 0, 0, CancellationToken{});
    ASSERT_TRUE(result) << result.error().message;
    ASSERT_EQ((*result)->lines.size(), 3u);
    EXPECT_EQ((*result)->lines[0].commitOid.hex(), first->out);
    EXPECT_EQ((*result)->lines[1].commitOid.hex(), first->out);
    EXPECT_EQ((*result)->lines[2].commitOid.hex(), second->out);
    EXPECT_EQ((*result)->lines[2].content, "line three");
    EXPECT_EQ((*result)->lines[2].summary, "add a third line");
}

TEST_F(RealRepoTest, BlameRespectsAnExplicitLineRange) {
    {
        std::ofstream out(repo_ / "a.txt");
        out << "one\ntwo\nthree\nfour\n";
    }
    ASSERT_TRUE(run({"add", "a.txt"}));
    ASSERT_TRUE(run({"commit", "--quiet", "-m", "four lines"}));

    BlameStore blame(*runner_, paths_);
    auto result = blame.blame("a.txt", "", 2, 3, CancellationToken{});
    ASSERT_TRUE(result) << result.error().message;
    ASSERT_EQ((*result)->lines.size(), 2u);
    EXPECT_EQ((*result)->lines[0].content, "two");
    EXPECT_EQ((*result)->lines[1].content, "three");
}

// --- M4: file and line history ------------------------------------------------

TEST_F(RealRepoTest, FileHistoryFollowsARenameAcrossHistory) {
    commitFile("old.txt", "content\n", "add old.txt");
    ASSERT_TRUE(run({"mv", "old.txt", "new.txt"}));
    ASSERT_TRUE(run({"commit", "--quiet", "-m", "rename to new.txt"}));
    commitFile("new.txt", "content\nmore\n", "edit new.txt");

    FileHistoryStore history(*runner_, paths_);
    auto entries = history.fileHistory("new.txt", "", CancellationToken{});
    ASSERT_TRUE(entries) << entries.error().message;
    ASSERT_EQ(entries->size(), 3u);
    EXPECT_EQ((*entries)[0].subject, "edit new.txt");
    EXPECT_EQ((*entries)[1].subject, "rename to new.txt");
    EXPECT_EQ((*entries)[1].renamedFrom, "old.txt");
    EXPECT_EQ((*entries)[2].subject, "add old.txt");
}

// `--follow` keeps walking under the old name, so a commit older than the
// rename touched old.txt, not new.txt; asking that commit for new.txt finds
// nothing. Each entry carries the path the file had in its own commit.
TEST_F(RealRepoTest, FileHistoryEntriesCarryThePathAsOfTheirOwnCommit) {
    commitFile("old.txt", "content\n", "add old.txt");
    commitFile("old.txt", "content\nedit\n", "edit old.txt");
    ASSERT_TRUE(run({"mv", "old.txt", "new.txt"}));
    ASSERT_TRUE(run({"commit", "--quiet", "-m", "rename to new.txt"}));
    commitFile("new.txt", "content\nedit\nmore\n", "edit new.txt");

    FileHistoryStore history(*runner_, paths_);
    auto entries = history.fileHistory("new.txt", "", CancellationToken{});
    ASSERT_TRUE(entries) << entries.error().message;
    ASSERT_EQ(entries->size(), 4u);
    EXPECT_EQ((*entries)[0].path, "new.txt");
    EXPECT_EQ((*entries)[1].path, "new.txt");
    EXPECT_EQ((*entries)[1].renamedFrom, "old.txt");
    EXPECT_EQ((*entries)[2].path, "old.txt");
    EXPECT_EQ((*entries)[3].path, "old.txt");
}

TEST_F(RealRepoTest, LineHistoryReturnsAChunkPerCommitTouchingTheRange) {
    {
        std::ofstream out(repo_ / "a.txt");
        out << "one\ntwo\nthree\n";
    }
    ASSERT_TRUE(run({"add", "a.txt"}));
    ASSERT_TRUE(run({"commit", "--quiet", "-m", "initial"}));
    {
        std::ofstream out(repo_ / "a.txt", std::ios::trunc);
        out << "one\nTWO CHANGED\nthree\n";
    }
    ASSERT_TRUE(run({"add", "a.txt"}));
    ASSERT_TRUE(run({"commit", "--quiet", "-m", "change line two"}));

    FileHistoryStore history(*runner_, paths_);
    auto chunks = history.lineHistory("a.txt", 2, 2, "", CancellationToken{});
    ASSERT_TRUE(chunks) << chunks.error().message;
    ASSERT_GE(chunks->size(), 1u);
    EXPECT_EQ((*chunks)[0].subject, "change line two");
    EXPECT_NE((*chunks)[0].diffText.find("TWO CHANGED"), std::string::npos);
}

// --- M4: reflog and undo -----------------------------------------------------

TEST_F(RealRepoTest, ReflogListsRecentHeadMovementsNewestFirst) {
    commitFile("a.txt", "1\n", "c1");
    commitFile("a.txt", "2\n", "c2");

    ReflogStore reflog(*runner_, paths_);
    auto entries = reflog.list("", CancellationToken{});
    ASSERT_TRUE(entries) << entries.error().message;
    ASSERT_GE(entries->size(), 2u);
    EXPECT_EQ((*entries)[0].index, 0);
    EXPECT_NE((*entries)[0].message.find("c2"), std::string::npos);
    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);
    EXPECT_EQ((*entries)[0].oid.hex(), head->out);
}

TEST_F(RealRepoTest, UndoResetsBackToWhereHeadStoodBeforeTheOperation) {
    commitFile("a.txt", "1\n", "c1");
    auto beforeSecondCommit = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(beforeSecondCommit);

    OperationRunner operations(*runner_, paths_);
    CommitRequest commitRequest;
    commitRequest.message = "c2";
    {
        std::ofstream out(repo_ / "a.txt", std::ios::trunc);
        out << "2\n";
    }
    ASSERT_TRUE(run({"add", "a.txt"}));
    auto committed = submitAndWait(operations, makeCommitOperation(commitRequest));
    ASSERT_TRUE(committed.succeeded) << (committed.error ? committed.error->detail : "");

    ASSERT_EQ(operations.undoJournal().size(), 1u);
    const auto& entry = operations.undoJournal().back();
    EXPECT_EQ(entry.headBefore.hex(), beforeSecondCommit->out);

    UndoRequest undo;
    undo.headBefore = entry.headBefore;
    undo.branchBefore = entry.branchBefore;
    auto undone = submitAndWait(operations, makeUndoOperation(undo));
    ASSERT_TRUE(undone.succeeded) << (undone.error ? undone.error->detail : "");

    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);
    EXPECT_EQ(head->out, beforeSecondCommit->out);
}

TEST_F(RealRepoTest, UndoRefusesAfterSwitchingToADifferentBranch) {
    commitFile("a.txt", "1\n", "c1");

    OperationRunner operations(*runner_, paths_);
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "other"}));
    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);

    UndoRequest undo;
    undo.headBefore = ObjectId::fromHex(head->out);
    undo.branchBefore = "main";
    auto outcome = submitAndWait(operations, makeUndoOperation(undo));
    EXPECT_FALSE(outcome.succeeded);
    ASSERT_TRUE(outcome.error.has_value());
    EXPECT_EQ(outcome.error->code, GitError::Code::InvalidArgument);
}

// --- M5: submodules ------------------------------------------------------

TEST_F(RealRepoTest, AddingASubmoduleClonesItAndListsItUpToDate) {
    commitFile("a.txt", "1\n", "c1");
    const std::filesystem::path source = makeSourceRepo("-sub-add");

    OperationRunner operations(*runner_, paths_);
    AddSubmoduleRequest request;
    request.url = source.string();
    request.path = "vendor/sub";
    auto outcome = submitAndWait(operations, makeAddSubmoduleOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    EXPECT_TRUE(std::filesystem::exists(repo_ / "vendor" / "sub" / "readme.txt"));
    EXPECT_TRUE(std::filesystem::exists(repo_ / ".gitmodules"));

    SubmoduleStore store(*runner_, paths_);
    auto list = store.list(CancellationToken{});
    ASSERT_TRUE(list) << list.error().message;
    ASSERT_EQ(list->size(), 1u);
    EXPECT_EQ((*list)[0].path, "vendor/sub");
    EXPECT_EQ((*list)[0].url, source.string());
    EXPECT_EQ((*list)[0].state, SubmoduleInfo::State::UpToDate);
    EXPECT_FALSE((*list)[0].headOid.empty());
}

TEST_F(RealRepoTest, DeinitLeavesTheSubmoduleNotInitialized) {
    commitFile("a.txt", "1\n", "c1");
    const std::filesystem::path source = makeSourceRepo("-sub-deinit");

    OperationRunner operations(*runner_, paths_);
    AddSubmoduleRequest add;
    add.url = source.string();
    add.path = "sub";
    ASSERT_TRUE(submitAndWait(operations, makeAddSubmoduleOperation(add)).succeeded);

    DeinitSubmodulesRequest deinit;
    deinit.paths = {"sub"};
    deinit.force = true;
    auto outcome = submitAndWait(operations, makeDeinitSubmodulesOperation(deinit));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    EXPECT_FALSE(std::filesystem::exists(repo_ / "sub" / "readme.txt"))
        << "deinit must empty the submodule's work tree";

    SubmoduleStore store(*runner_, paths_);
    auto list = store.list(CancellationToken{});
    ASSERT_TRUE(list) << list.error().message;
    ASSERT_EQ(list->size(), 1u);
    EXPECT_EQ((*list)[0].state, SubmoduleInfo::State::NotInitialized);
}

TEST_F(RealRepoTest, InitAndUpdateBringABackADeinitializedSubmodule) {
    commitFile("a.txt", "1\n", "c1");
    const std::filesystem::path source = makeSourceRepo("-sub-reinit");

    OperationRunner operations(*runner_, paths_);
    AddSubmoduleRequest add;
    add.url = source.string();
    add.path = "sub";
    ASSERT_TRUE(submitAndWait(operations, makeAddSubmoduleOperation(add)).succeeded);

    DeinitSubmodulesRequest deinit;
    deinit.paths = {"sub"};
    deinit.force = true;
    ASSERT_TRUE(submitAndWait(operations, makeDeinitSubmodulesOperation(deinit)).succeeded);

    SubmodulePathsRequest init;
    init.paths = {"sub"};
    ASSERT_TRUE(submitAndWait(operations, makeInitSubmodulesOperation(init)).succeeded);

    UpdateSubmodulesRequest update;
    update.paths = {"sub"};
    auto outcome = submitAndWait(operations, makeUpdateSubmodulesOperation(update));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    EXPECT_TRUE(std::filesystem::exists(repo_ / "sub" / "readme.txt"));

    SubmoduleStore store(*runner_, paths_);
    auto list = store.list(CancellationToken{});
    ASSERT_TRUE(list) << list.error().message;
    ASSERT_EQ(list->size(), 1u);
    EXPECT_EQ((*list)[0].state, SubmoduleInfo::State::UpToDate);
}

TEST_F(RealRepoTest, SyncSubmodulesRewritesTheLocalUrlFromGitmodules) {
    commitFile("a.txt", "1\n", "c1");
    const std::filesystem::path source = makeSourceRepo("-sub-sync");

    OperationRunner operations(*runner_, paths_);
    AddSubmoduleRequest add;
    add.url = source.string();
    add.path = "sub";
    ASSERT_TRUE(submitAndWait(operations, makeAddSubmoduleOperation(add)).succeeded);

    const std::string newUrl = source.string() + "-renamed";
    ASSERT_TRUE(run({"config", "--file", ".gitmodules", "submodule.sub.url", newUrl}));

    SubmodulePathsRequest sync;
    sync.paths = {"sub"};
    auto outcome = submitAndWait(operations, makeSyncSubmodulesOperation(sync));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    auto configured = run({"config", "submodule.sub.url"});
    ASSERT_TRUE(configured);
    EXPECT_EQ(configured->out, newUrl);
}

// --- M5: bisect ------------------------------------------------------------

TEST_F(RealRepoTest, BisectFindsTheFirstBadCommitByGoodBadStepping) {
    commitFile("a.txt", "1\n", "c1");  // good
    commitFile("a.txt", "2\n", "c2");  // good
    commitFile("a.txt", "3\n", "c3");  // first bad
    commitFile("a.txt", "4\n", "c4");  // also bad
    auto badHead = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(badHead);
    auto goodBase = run({"rev-parse", "HEAD~3"});
    ASSERT_TRUE(goodBase);
    auto expectedFirstBad = run({"rev-parse", "HEAD~1"});
    ASSERT_TRUE(expectedFirstBad);

    OperationRunner operations(*runner_, paths_);
    BisectStartRequest start;
    start.badRef = badHead->out;
    start.goodRefs = {goodBase->out};
    auto startOutcome = submitAndWait(operations, makeBisectStartOperation(start));
    ASSERT_TRUE(startOutcome.succeeded) << (startOutcome.error ? startOutcome.error->detail : "");

    BisectStore store(*runner_, paths_);
    {
        auto initial = store.status(CancellationToken{});
        ASSERT_TRUE(initial) << initial.error().message;
        EXPECT_TRUE(initial->active);
        EXPECT_EQ(initial->badOid, badHead->out);
        ASSERT_EQ(initial->goodOids.size(), 1u);
        EXPECT_EQ(initial->goodOids[0], goodBase->out);
    }

    // Neither the stdout message nor the log marker for "found it" turned out
    // to be a fixed string: older git prints "is the first bad commit" and
    // logs "# first bad commit: [", but git 2.55 quotes the (customizable)
    // term -- "is the first 'bad' commit" / "# first 'bad' commit: [" --
    // confirmed by capturing the raw log from a CI failure on git 2.55, which
    // otherwise looked like it never converged. `# first ` followed somewhere
    // on the same line by ` commit: [` holds across both.
    auto bisectConcluded = [](std::string_view log) {
        std::size_t lineStart = 0;
        while (lineStart <= log.size()) {
            const std::size_t at = log.find('\n', lineStart);
            const std::string_view line(
                log.data() + lineStart,
                (at == std::string_view::npos ? log.size() : at) - lineStart);
            if (line.starts_with("# first ") && line.find(" commit: [") != std::string_view::npos) {
                return true;
            }
            if (at == std::string_view::npos) {
                break;
            }
            lineStart = at + 1;
        }
        return false;
    };

    bool concluded = false;
    for (int i = 0; i < 10 && !concluded; ++i) {
        auto current = store.status(CancellationToken{});
        ASSERT_TRUE(current) << current.error().message;
        ASSERT_TRUE(current->active);
        auto subject = run({"log", "-1", "--format=%s", current->currentOid});
        ASSERT_TRUE(subject);
        const int commitNumber = std::stoi(subject->out.substr(1));

        BisectMarkRequest mark;
        mark.good = commitNumber < 3;
        auto markOutcome = submitAndWait(operations, makeBisectMarkOperation(mark));
        ASSERT_TRUE(markOutcome.succeeded) << (markOutcome.error ? markOutcome.error->detail : "");

        auto afterMark = store.status(CancellationToken{});
        ASSERT_TRUE(afterMark) << afterMark.error().message;
        concluded = bisectConcluded(afterMark->logText);
    }
    ASSERT_TRUE(concluded) << "bisect did not conclude within 10 steps";

    auto finalStatus = store.status(CancellationToken{});
    ASSERT_TRUE(finalStatus) << finalStatus.error().message;
    EXPECT_EQ(finalStatus->badOid, expectedFirstBad->out);

    BisectResetRequest reset;
    auto resetOutcome = submitAndWait(operations, makeBisectResetOperation(reset));
    ASSERT_TRUE(resetOutcome.succeeded) << (resetOutcome.error ? resetOutcome.error->detail : "");

    auto afterReset = store.status(CancellationToken{});
    ASSERT_TRUE(afterReset) << afterReset.error().message;
    EXPECT_FALSE(afterReset->active);

    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);
    EXPECT_EQ(head->out, badHead->out) << "reset must return to the branch bisect started from";
}

TEST_F(RealRepoTest, BisectSkipMovesPastAnUntestableCommit) {
    // Four commits leave two real candidates (c2, c3) between good and bad, so
    // skipping the first still leaves a next one to test rather than
    // exhausting the search outright (which exits non-zero -- a different,
    // legitimate outcome covered by BisectFindsTheFirstBadCommitByGoodBadStepping's
    // "only skip'ped commits left" case is deliberately not this test).
    commitFile("a.txt", "1\n", "c1");
    commitFile("a.txt", "2\n", "c2");
    commitFile("a.txt", "3\n", "c3");
    commitFile("a.txt", "4\n", "c4");
    auto badHead = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(badHead);
    auto goodBase = run({"rev-parse", "HEAD~3"});
    ASSERT_TRUE(goodBase);
    auto middle = run({"rev-parse", "HEAD~1"});
    ASSERT_TRUE(middle);

    OperationRunner operations(*runner_, paths_);
    BisectStartRequest start;
    start.badRef = badHead->out;
    start.goodRefs = {goodBase->out};
    ASSERT_TRUE(submitAndWait(operations, makeBisectStartOperation(start)).succeeded);

    BisectStore store(*runner_, paths_);
    auto beforeSkip = store.status(CancellationToken{});
    ASSERT_TRUE(beforeSkip) << beforeSkip.error().message;
    EXPECT_EQ(beforeSkip->currentOid, middle->out);

    BisectSkipRequest skip;
    auto skipOutcome = submitAndWait(operations, makeBisectSkipOperation(skip));
    ASSERT_TRUE(skipOutcome.succeeded) << (skipOutcome.error ? skipOutcome.error->detail : "");

    auto afterSkip = store.status(CancellationToken{});
    ASSERT_TRUE(afterSkip) << afterSkip.error().message;
    ASSERT_EQ(afterSkip->skippedOids.size(), 1u);
    EXPECT_EQ(afterSkip->skippedOids[0], middle->out);

    BisectResetRequest reset;
    ASSERT_TRUE(submitAndWait(operations, makeBisectResetOperation(reset)).succeeded);
}

// --- M5: LFS -----------------------------------------------------------------

TEST_F(RealRepoTest, DetectsWhetherGitLfsIsInstalled) {
    auto detected = detectLfs(*runner_, paths_, CancellationToken{});
    ASSERT_TRUE(detected) << detected.error().message;
    // Whichever way it goes, detection itself must not fail -- see LfsOps.h.
    SUCCEED();
}

TEST_F(RealRepoTest, TrackingAPatternRecordsItInGitattributesAndIsListed) {
    auto detected = detectLfs(*runner_, paths_, CancellationToken{});
    ASSERT_TRUE(detected) << detected.error().message;
    if (!detected->available) {
        GTEST_SKIP() << "git-lfs is not installed";
    }
    commitFile("a.txt", "1\n", "c1");

    OperationRunner operations(*runner_, paths_);
    ASSERT_TRUE(submitAndWait(operations, makeLfsInstallOperation()).succeeded);

    LfsTrackRequest track;
    track.pattern = "*.bin";
    ASSERT_TRUE(submitAndWait(operations, makeLfsTrackOperation(track)).succeeded);

    std::ifstream attrs(repo_ / ".gitattributes");
    std::string content((std::istreambuf_iterator<char>(attrs)), std::istreambuf_iterator<char>());
    EXPECT_NE(content.find("*.bin"), std::string::npos);
    EXPECT_NE(content.find("filter=lfs"), std::string::npos);

    LfsStore store(*runner_, paths_);
    auto patterns = store.trackedPatterns(CancellationToken{});
    ASSERT_TRUE(patterns) << patterns.error().message;
    EXPECT_NE(std::find(patterns->begin(), patterns->end(), "*.bin"), patterns->end());

    LfsUntrackRequest untrack;
    untrack.pattern = "*.bin";
    ASSERT_TRUE(submitAndWait(operations, makeLfsUntrackOperation(untrack)).succeeded);

    auto afterUntrack = store.trackedPatterns(CancellationToken{});
    ASSERT_TRUE(afterUntrack) << afterUntrack.error().message;
    EXPECT_EQ(std::find(afterUntrack->begin(), afterUntrack->end(), "*.bin"), afterUntrack->end());
}

TEST_F(RealRepoTest, AddingATrackedFileStoresAPointerAndListsItDownloaded) {
    auto detected = detectLfs(*runner_, paths_, CancellationToken{});
    ASSERT_TRUE(detected) << detected.error().message;
    if (!detected->available) {
        GTEST_SKIP() << "git-lfs is not installed";
    }
    commitFile("a.txt", "1\n", "c1");

    OperationRunner operations(*runner_, paths_);
    ASSERT_TRUE(submitAndWait(operations, makeLfsInstallOperation()).succeeded);
    LfsTrackRequest track;
    track.pattern = "*.bin";
    ASSERT_TRUE(submitAndWait(operations, makeLfsTrackOperation(track)).succeeded);
    ASSERT_TRUE(run({"add", ".gitattributes"}));
    ASSERT_TRUE(run({"commit", "--quiet", "-m", "track *.bin"}));

    {
        std::ofstream out(repo_ / "asset.bin", std::ios::binary | std::ios::trunc);
        out << "not really binary, just needs to go through the clean filter";
    }
    ASSERT_TRUE(run({"add", "asset.bin"}));
    ASSERT_TRUE(run({"commit", "--quiet", "-m", "add asset.bin"}));

    // The clean filter must have replaced the working-tree content with an LFS
    // pointer in the object git actually stored, proving LFS -- not a plain
    // blob -- captured the file.
    auto stored = run({"show", "HEAD:asset.bin"});
    ASSERT_TRUE(stored);
    EXPECT_NE(stored->out.find("https://git-lfs.github.com/spec/v1"), std::string::npos);

    LfsStore store(*runner_, paths_);
    auto files = store.listFiles(CancellationToken{});
    ASSERT_TRUE(files) << files.error().message;
    ASSERT_EQ(files->size(), 1u);
    EXPECT_EQ((*files)[0].path, "asset.bin");
    EXPECT_TRUE((*files)[0].downloadedLocally);
    EXPECT_FALSE((*files)[0].oid.empty());
}

// --- M5: patch import/export -------------------------------------------------

TEST_F(RealRepoTest, ExportsPatchesForSelectedCommitsInOrder) {
    commitFile("a.txt", "1\n", "c1");
    commitFile("a.txt", "2\n", "c2");
    commitFile("a.txt", "3\n", "c3");
    auto c2 = run({"rev-parse", "HEAD~1"});
    ASSERT_TRUE(c2);
    auto c3 = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(c3);

    const std::filesystem::path outputDir = repo_ / "patches";
    OperationRunner operations(*runner_, paths_);
    ExportPatchesRequest request;
    request.commits = {ObjectId::fromHex(c2->out), ObjectId::fromHex(c3->out)};
    request.outputDir = outputDir;
    auto outcome = submitAndWait(operations, makeExportPatchesOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    std::vector<std::string> names;
    for (const auto& entry : std::filesystem::directory_iterator(outputDir)) {
        names.push_back(entry.path().filename().string());
    }
    std::sort(names.begin(), names.end());
    ASSERT_EQ(names.size(), 2u);
    EXPECT_TRUE(names[0].starts_with("0001-"));
    EXPECT_NE(names[0].find("c2"), std::string::npos);
    EXPECT_TRUE(names[1].starts_with("0002-"));
    EXPECT_NE(names[1].find("c3"), std::string::npos);
}

TEST_F(RealRepoTest, AppliesAPlainDiffWithoutCommittingOrStaging) {
    commitFile("a.txt", "1\n", "c1");
    commitFile("a.txt", "2\n", "c2");
    auto diff = run({"diff", "HEAD~1", "HEAD"});
    ASSERT_TRUE(diff);
    const std::filesystem::path patchFile = repo_.string() + "-plain.patch";
    {
        std::ofstream out(patchFile, std::ios::binary | std::ios::trunc);
        out << diff->out << "\n";
    }
    ASSERT_TRUE(run({"reset", "--quiet", "--hard", "HEAD~1"}));

    OperationRunner operations(*runner_, paths_);
    ApplyPatchFilesRequest request;
    request.patchFiles = {patchFile};
    auto outcome = submitAndWait(operations, makeApplyPatchFilesOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    std::ifstream in(repo_ / "a.txt");
    std::string content((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    EXPECT_EQ(content, "2\n");
    auto staged = run({"diff", "--cached", "--name-only"});
    ASSERT_TRUE(staged);
    EXPECT_TRUE(staged->out.empty()) << "a plain apply must not touch the index";

    std::filesystem::remove(patchFile);
}

TEST_F(RealRepoTest, ImportsAPatchAsACommitPreservingItsMessage) {
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("b.txt", "x\n", "feature commit");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));

    const std::filesystem::path patchDir = repo_ / "am-patches";
    ASSERT_TRUE(run({"format-patch", "-1", "feature", "-o", patchDir.string()}));
    std::filesystem::path patchFile;
    for (const auto& entry : std::filesystem::directory_iterator(patchDir)) {
        patchFile = entry.path();
    }
    ASSERT_FALSE(patchFile.empty());

    OperationRunner operations(*runner_, paths_);
    ImportPatchesRequest request;
    request.patchFiles = {patchFile};
    auto outcome = submitAndWait(operations, makeImportPatchesOperation(request));
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    EXPECT_TRUE(std::filesystem::exists(repo_ / "b.txt"));
    auto subject = run({"log", "-1", "--format=%s"});
    ASSERT_TRUE(subject);
    EXPECT_EQ(subject->out, "feature commit");
    auto count = run({"rev-list", "--count", "HEAD"});
    ASSERT_TRUE(count);
    EXPECT_EQ(count->out, "2");
}

TEST_F(RealRepoTest, ImportConflictContinuesAfterResolution) {
    commitFile("shared.txt", "base\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("shared.txt", "feature change\n", "feature commit");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("shared.txt", "main change\n", "main commit");

    const std::filesystem::path patchDir = repo_ / "am-conflict-patches";
    ASSERT_TRUE(run({"format-patch", "-1", "feature", "-o", patchDir.string()}));
    std::filesystem::path patchFile;
    for (const auto& entry : std::filesystem::directory_iterator(patchDir)) {
        patchFile = entry.path();
    }
    ASSERT_FALSE(patchFile.empty());

    OperationRunner operations(*runner_, paths_);
    ImportPatchesRequest request;
    request.patchFiles = {patchFile};
    request.threeWay = true;
    auto outcome = submitAndWait(operations, makeImportPatchesOperation(request));
    EXPECT_FALSE(outcome.succeeded);
    ASSERT_TRUE(outcome.error.has_value());
    EXPECT_EQ(outcome.error->code, GitError::Code::Conflict);
    EXPECT_TRUE(RepoState::read(paths_).inProgress());

    // Resolve by taking the incoming (feature) side, matching how the working
    // copy's conflict resolution already handles "theirs".
    ASSERT_TRUE(run({"checkout", "--theirs", "shared.txt"}));
    ASSERT_TRUE(run({"add", "shared.txt"}));

    auto continued = submitAndWait(operations, makeAmContinueOperation());
    ASSERT_TRUE(continued.succeeded) << (continued.error ? continued.error->detail : "");
    EXPECT_FALSE(RepoState::read(paths_).inProgress());

    auto subject = run({"log", "-1", "--format=%s"});
    ASSERT_TRUE(subject);
    EXPECT_EQ(subject->out, "feature commit");
    std::ifstream in(repo_ / "shared.txt");
    std::string fileContent((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    EXPECT_EQ(fileContent, "feature change\n");
}

TEST_F(RealRepoTest, ImportAbortUnwindsCleanly) {
    commitFile("shared.txt", "base\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "feature"}));
    commitFile("shared.txt", "feature change\n", "feature commit");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("shared.txt", "main change\n", "main commit");
    auto beforeImport = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(beforeImport);

    const std::filesystem::path patchDir = repo_ / "am-abort-patches";
    ASSERT_TRUE(run({"format-patch", "-1", "feature", "-o", patchDir.string()}));
    std::filesystem::path patchFile;
    for (const auto& entry : std::filesystem::directory_iterator(patchDir)) {
        patchFile = entry.path();
    }
    ASSERT_FALSE(patchFile.empty());

    OperationRunner operations(*runner_, paths_);
    ImportPatchesRequest request;
    request.patchFiles = {patchFile};
    request.threeWay = true;
    auto outcome = submitAndWait(operations, makeImportPatchesOperation(request));
    EXPECT_FALSE(outcome.succeeded);
    ASSERT_TRUE(RepoState::read(paths_).inProgress());

    auto aborted = submitAndWait(operations, makeAmAbortOperation());
    ASSERT_TRUE(aborted.succeeded) << (aborted.error ? aborted.error->detail : "");
    EXPECT_FALSE(RepoState::read(paths_).inProgress());

    auto head = run({"rev-parse", "HEAD"});
    ASSERT_TRUE(head);
    EXPECT_EQ(head->out, beforeImport->out);
}

// --- Benign exit codes in the operation log ----------------------------------
//
// A git invocation whose non-zero exit is a *normal answer* rather than a
// refusal. The caller declares which codes those are on the GitCommand, and
// ProcessRunner::recordOperation() carries the verdict into the OperationRecord
// so the operation-log panel can render it as INFO -- see the field's own doc
// comment in core/base/Logging.h.
//
// Every case below arranges the condition out of *real* git state rather than
// probing an invented key: the claim being tested is what git does for an unset
// key, so a synthetic key that nobody would ever set would keep passing if git
// ever changed that. Each case therefore asserts the exit code it arranged for
// before asserting anything about benignExit -- otherwise a later edit to
// SetUp(), which does configure user.name, would leave these green and vacuous.

/// Captures whole OperationRecords, unlike CommandSpy above which counts the
/// invocations carrying one flag. A sibling rather than a widening: CommandSpy
/// has three users that all assert on count(), and there is no reason to
/// disturb a working instrument.
class RecordSpy {
public:
    RecordSpy() {
        Log::instance().setOperationSink([this](const OperationRecord& record) {
            std::lock_guard<std::mutex> lock(mutex_);
            records_.push_back(record);
        });
    }

    ~RecordSpy() { Log::instance().setOperationSink(nullptr); }

    RecordSpy(const RecordSpy&) = delete;
    RecordSpy& operator=(const RecordSpy&) = delete;

    /// The last finished record whose argv ends with `tail`, or nullopt. Matching on the
    /// tail rather than the whole argv keeps the fixture out of the assertion:
    /// globalFlags() and `-C <tempdir>` sit in front of every invocation.
    std::optional<OperationRecord> lastEndingWith(const std::vector<std::string>& tail) const {
        std::lock_guard<std::mutex> lock(mutex_);
        for (auto it = records_.rbegin(); it != records_.rend(); ++it) {
            if (it->running || it->argv.size() < tail.size()) continue;
            if (std::equal(tail.rbegin(), tail.rend(), it->argv.rbegin())) return *it;
        }
        return std::nullopt;
    }

    /// Every record whose argv ends with `tail`, running ones included, in the
    /// order they were recorded.
    std::vector<OperationRecord> allEndingWith(const std::vector<std::string>& tail) const {
        std::lock_guard<std::mutex> lock(mutex_);
        std::vector<OperationRecord> out;
        for (const auto& record : records_) {
            if (record.argv.size() < tail.size()) continue;
            if (std::equal(tail.rbegin(), tail.rend(), record.argv.rbegin())) out.push_back(record);
        }
        return out;
    }

private:
    mutable std::mutex mutex_;
    std::vector<OperationRecord> records_;
};

// A user's Cancel reaches the capi with the id of the queued operation a log
// row belongs to (OperationRunner::cancel). The id is stamped on the worker
// thread while the operation runs, so every git invocation it makes -- both
// halves of each -- carries it, and an invocation outside any queued
// operation carries 0.
class RunsRevParse final : public Operation {
public:
    std::string describe() const override { return "rev-parse for a test"; }
    OperationOutcome run(IProcessRunner& runner,
                         const RepoPaths& paths,
                         CancellationToken token) override {
        GitCommand command(paths.commandDir(), {"rev-parse", "--is-inside-work-tree"});
        OperationOutcome outcome;
        outcome.succeeded = static_cast<bool>(runner.run(command, token));
        return outcome;
    }
};

TEST_F(RealRepoTest, RecordsTakenInsideAQueuedOperationCarryItsId) {
    RecordSpy spy;
    OperationRunner operations(*runner_, paths_);
    // onDone runs on the same worker thread, but after the operation: what it
    // runs is not the operation's work, and must not claim its id.
    const auto handle =
        operations.submit(std::make_unique<RunsRevParse>(), [this](OperationOutcome) {
            EXPECT_TRUE(run({"rev-parse", "--is-bare-repository"}));
        });
    operations.drain();

    const auto records = spy.allEndingWith({"rev-parse", "--is-inside-work-tree"});
    ASSERT_EQ(records.size(), 2U) << "one running, one finished";
    for (const auto& record : records) {
        EXPECT_EQ(record.queuedOperationId, handle.id) << "running=" << record.running;
    }

    ASSERT_TRUE(run({"rev-parse", "--is-inside-git-dir"}));
    const auto outside = spy.lastEndingWith({"rev-parse", "--is-inside-git-dir"});
    ASSERT_TRUE(outside.has_value());
    EXPECT_EQ(outside->queuedOperationId, 0U) << "not run by any queued operation";

    const auto afterwards = spy.lastEndingWith({"rev-parse", "--is-bare-repository"});
    ASSERT_TRUE(afterwards.has_value());
    EXPECT_EQ(afterwards->queuedOperationId, 0U) << "run by onDone, after the operation ended";
}

TEST_F(RealRepoTest, DeclaredBenignExitCodeIsRecordedAsBenign) {
    // SetUp() configures user.name into --local scope, so the reported
    // condition -- the key genuinely unset -- has to be arranged first.
    ASSERT_TRUE(run({"config", "--local", "--unset", "user.name"}));

    RecordSpy spy;
    GitCommand command(repo_, {"config", "--local", "--get", "user.name"});
    command.benignExitCodes = {1};
    runner_->run(command, CancellationToken{});

    const auto record = spy.lastEndingWith({"--get", "user.name"});
    ASSERT_TRUE(record.has_value());
    ASSERT_EQ(record->exitCode, 1) << "the arrangement no longer produces the unset-key exit";
    EXPECT_TRUE(record->benignExit);
}

TEST_F(RealRepoTest, AnUndeclaredExitCodeIsNotRecordedAsBenign) {
    // The control for the case above: without it, that one passes with
    // benignExit hardwired true.
    ASSERT_TRUE(run({"config", "--local", "--unset", "user.name"}));

    RecordSpy spy;
    GitCommand command(repo_, {"config", "--local", "--get", "user.name"});
    runner_->run(command, CancellationToken{});

    const auto record = spy.lastEndingWith({"--get", "user.name"});
    ASSERT_TRUE(record.has_value());
    ASSERT_EQ(record->exitCode, 1);
    EXPECT_FALSE(record->benignExit);
}

TEST_F(RealRepoTest, BenignExitCodesAreMatchedPerCodeNotAsABoolean) {
    // `git config --local --unset` on a key that was never set exits 5, so a
    // caller may legitimately declare {5} while this command exits 1. Without
    // this case an implementation reading `!benignExitCodes.empty()` passes
    // everything above, and "a set of codes, not a flag" is an untested claim.
    ASSERT_TRUE(run({"config", "--local", "--unset", "user.name"}));

    RecordSpy spy;
    GitCommand command(repo_, {"config", "--local", "--get", "user.name"});
    command.benignExitCodes = {5};
    runner_->run(command, CancellationToken{});

    const auto record = spy.lastEndingWith({"--get", "user.name"});
    ASSERT_TRUE(record.has_value());
    ASSERT_EQ(record->exitCode, 1);
    EXPECT_FALSE(record->benignExit);
}

TEST_F(RealRepoTest, ACleanExitIsNeverRecordedAsBenign) {
    // user.email is deliberately left as SetUp() wrote it, which does two
    // things at once: it pins that a successful command is not "benign" (the
    // flag means "this non-zero code was an answer", not "this went fine"),
    // and it shows the arrangement above really did unset one key rather than
    // damaging the config file the other three cases read.
    ASSERT_TRUE(run({"config", "--local", "--unset", "user.name"}));

    RecordSpy spy;
    GitCommand command(repo_, {"config", "--local", "--get", "user.email"});
    command.benignExitCodes = {1};
    runner_->run(command, CancellationToken{});

    const auto record = spy.lastEndingWith({"--get", "user.email"});
    ASSERT_TRUE(record.has_value());
    ASSERT_EQ(record->exitCode, 0);
    EXPECT_FALSE(record->benignExit);
}

// The other three call sites that already read a specific non-zero exit as
// data. Each arranges its condition out of real git state; the exit code is
// asserted alongside the verdict so a changed git, or a changed arrangement,
// reddens instead of passing vacuously.

TEST_F(RealRepoTest, ClearingAnIdentityThatWasNeverSetIsRecordedAsBenign) {
    // `git config --unset` on a key that was never set exits 5, not 1 -- which
    // is the whole reason GitCommand carries a set of codes rather than a
    // "tolerate failure" flag. Running the operation twice is what produces
    // the never-set case honestly: the first run clears what SetUp() wrote.
    OperationRunner operations(*runner_, paths_);
    ASSERT_TRUE(submitAndWait(operations, makeClearLocalIdentityOperation()).succeeded);

    RecordSpy spy;
    EXPECT_TRUE(submitAndWait(operations, makeClearLocalIdentityOperation()).succeeded);

    const auto record = spy.lastEndingWith({"--unset", "user.name"});
    ASSERT_TRUE(record.has_value());
    ASSERT_EQ(record->exitCode, 5) << "git no longer answers a never-set --unset with 5";
    EXPECT_TRUE(record->benignExit);
}

TEST_F(RealRepoTest, TheUntrackedFileDiffsOwnExitOneIsRecordedAsBenign) {
    // `--no-index` implies `--exit-code`, so it exits 1 whenever it finds the
    // differences it was asked to find -- i.e. on every untracked file the
    // Working Copy shows (`DiffService::workingTreeDiff`'s `--no-index` fallback).
    commitFile("seed.txt", "seed\n", "c1");
    writeFile("new.txt", "a\nb\nc\n");

    RecordSpy spy;
    DiffService diffs(*runner_, paths_);
    auto parsed =
        diffs.workingTreeDiff(/*staged=*/false, {"new.txt"}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(parsed) << parsed.error().message;
    ASSERT_EQ((*parsed)->files.size(), 1u) << "the --no-index fallback did not run";

    const auto record = spy.lastEndingWith({"/dev/null", "new.txt"});
    ASSERT_TRUE(record.has_value());
    ASSERT_EQ(record->exitCode, 1);
    EXPECT_TRUE(record->benignExit);
}

TEST_F(RealRepoTest, MergeBaseOfUnrelatedHistoriesIsRecordedAsBenign) {
    // `git merge-base` exits 1 when there is no common ancestor, which an
    // orphan branch produces for real -- 128 would mean a bad ref, and stays
    // an error.
    commitFile("a.txt", "a\n", "c1");
    ASSERT_TRUE(run({"checkout", "--quiet", "--orphan", "unrelated"}));
    ASSERT_TRUE(run({"rm", "--quiet", "--cached", "a.txt"}));
    std::filesystem::remove(repo_ / "a.txt");
    commitFile("b.txt", "b\n", "c2");

    RecordSpy spy;
    CompareStore compare(*runner_, paths_);
    CompareRequest request;
    request.leftRef = "main";
    request.rightRef = "unrelated";
    compare.compare(request, CancellationToken{});

    const auto record = spy.lastEndingWith({"merge-base", "main", "unrelated"});
    ASSERT_TRUE(record.has_value());
    ASSERT_EQ(record->exitCode, 1) << "the two histories are not actually unrelated";
    EXPECT_TRUE(record->benignExit);
}

// The second producer of a non-zero exit that is not a failure, and the only
// one the runner knows about by itself: a LineSink returning false kills the
// child, so execute() returns *success* while recordOperation() has already
// written whatever code the kill left behind. Its live producer is
// HistoryProvider's row cap, which fires only on a repository big enough to
// reach it -- which is why this went unnoticed.
//
// sinkStopped shares benignExit with the caller-declared codes because it
// shares the meaning: both say "this invocation did what was needed". It reads
// like `cancelled` and means the opposite -- cancelled is work that was
// abandoned, this is work that finished early on purpose.

TEST_F(RealRepoTest, ASinkThatStopsEarlyIsRecordedAsBenign) {
    // The output has to exceed the pipe buffer, or the child writes everything
    // and exits 0 before the sink's first refusal can kill it -- and then this
    // test would be asserting the ordinary success path under a misleading
    // name. ~50k lines is comfortably past it on every platform.
    std::string big;
    for (int i = 0; i < 50000; ++i) {
        big += "line " + std::to_string(i) + "\n";
    }
    commitFile("big.txt", big, "big");

    RecordSpy spy;
    GitCommand command(repo_, {"show", "HEAD:big.txt"});
    command.timeout = std::chrono::seconds(120);
    int lines = 0;
    auto result = runner_->stream(
        command, [&lines](std::string_view) { ++lines; return false; }, nullptr,
        CancellationToken{});

    EXPECT_TRUE(result) << "a sink stopping early is success, not failure";
    EXPECT_EQ(lines, 1);

    const auto record = spy.lastEndingWith({"show", "HEAD:big.txt"});
    ASSERT_TRUE(record.has_value());
    ASSERT_NE(record->exitCode, 0) << "the child finished before the sink could stop it";
    EXPECT_FALSE(record->cancelled) << "nobody cancelled this; it finished early on purpose";
    EXPECT_TRUE(record->benignExit);
}

TEST_F(RealRepoTest, ASinkThatReadsEverythingIsNotRecordedAsBenign) {
    // The control. Without it the case above passes for a runner that marks
    // every stream benign.
    commitFile("small.txt", "a\nb\nc\n", "small");

    RecordSpy spy;
    GitCommand command(repo_, {"show", "HEAD:small.txt"});
    command.timeout = std::chrono::seconds(120);
    auto result = runner_->stream(
        command, [](std::string_view) { return true; }, nullptr, CancellationToken{});

    EXPECT_TRUE(result);

    const auto record = spy.lastEndingWith({"show", "HEAD:small.txt"});
    ASSERT_TRUE(record.has_value());
    ASSERT_EQ(record->exitCode, 0);
    EXPECT_FALSE(record->benignExit);
}

// A read that has not ended used to leave nothing in the operation log, so a
// slow machine showed an empty log for minutes and a hang looked like nothing
// at all. The running record must exist while the process is still producing
// output -- recording it just before the outcome would pass an order-only check.
TEST_F(RealRepoTest, ACommandIsRecordedAsRunningBeforeItsFirstOutputLine) {
    commitFile("a.txt", "a\n", "a");
    RecordSpy spy;
    GitCommand command(repo_, {"rev-parse", "HEAD"});
    bool runningSeenFirst = false;
    auto result = runner_->stream(
        command,
        [&](std::string_view) {
            const auto records = spy.allEndingWith({"rev-parse", "HEAD"});
            runningSeenFirst = records.size() == 1 && records.front().running;
            return true;
        },
        nullptr,
        CancellationToken{});
    ASSERT_TRUE(result);
    EXPECT_TRUE(runningSeenFirst);
}

TEST_F(RealRepoTest, TheRunningAndTheFinalRecordShareOneId) {
    commitFile("a.txt", "a\n", "a");
    RecordSpy spy;
    ASSERT_TRUE(runner_->run(GitCommand(repo_, {"rev-parse", "HEAD"}), CancellationToken{}));

    const auto records = spy.allEndingWith({"rev-parse", "HEAD"});
    ASSERT_EQ(records.size(), 2u);
    EXPECT_TRUE(records[0].running);
    EXPECT_FALSE(records[1].running);
    EXPECT_NE(records[0].id, 0u);
    EXPECT_EQ(records[0].id, records[1].id);
}

TEST_F(RealRepoTest, TwoInvocationsAreRecordedUnderTwoIds) {
    commitFile("a.txt", "a\n", "a");
    RecordSpy spy;
    ASSERT_TRUE(runner_->run(GitCommand(repo_, {"rev-parse", "HEAD"}), CancellationToken{}));
    ASSERT_TRUE(runner_->run(GitCommand(repo_, {"rev-parse", "HEAD"}), CancellationToken{}));

    const auto records = spy.allEndingWith({"rev-parse", "HEAD"});
    ASSERT_EQ(records.size(), 4u);
    EXPECT_NE(records[1].id, records[3].id);
}

// `GitCommand::timeout` had no test at all before this one, on either platform:
// every `.timeout` in the suite is a 30-120 second value chosen to *not* fire.
// That is why the Windows half of it could be broken for as long as it has been.
//
// The subject is a child that writes nothing and never exits (see
// `fixtures/hang_forever.cpp`). Windows reads stdout with a synchronous
// `ReadFile` on this very thread and tests the deadline only *between* two
// reads, so with the pipe permanently empty the deadline is never reached and
// the call never returns. POSIX polls all three fds with a bounded wait, so it
// has never had this defect.
//
// [TEST-fixture-cannot-disagree]: this test is therefore **always green on
// macOS and Linux**, and only Windows CI can refute what it claims -- the same
// asymmetry [CPP-windows-terminate-hangs-join] already records. Its red is a
// hang rather than a failed assertion, which is what the ctest deadline from
// [CI-no-ctest-timeout] turns into a named `***Timeout` instead of a job that
// runs until somebody notices.
#ifndef _WIN32
// The worktree-add hang: `git worktree add` starts `git fsmonitor--daemon`,
// which redirects its own 0/1/2 but keeps every other fd it inherited. A pipe
// created without close-on-exec reaches the child under its original number
// as well as on 1/2, so the daemon held the write end, poll() never saw EOF,
// and the operation stayed "running" with its refresh never fired.
TEST(ProcessRunnerPipes, AGrandchildDoesNotKeepTheRunOpen) {
    auto runner = makeProcessRunner(std::filesystem::path(GBM_HANG_FOREVER_EXE));

    GitCommand command({}, {"--detach-grandchild"});
    command.timeout = std::chrono::milliseconds(3000);

    const auto started = std::chrono::steady_clock::now();
    auto result = runner->run(command, CancellationToken{});
    const auto elapsed = std::chrono::steady_clock::now() - started;

    ASSERT_TRUE(result) << "the child exited 0; only a leaked pipe can fail this run";
    EXPECT_LT(elapsed, std::chrono::milliseconds(1500))
        << "the run waited on a grandchild that holds a leaked pipe end";
}
#endif

#ifdef _WIN32
// The Windows form of the same leak: `bInheritHandles = TRUE` alone gives the
// child every inheritable handle in the process, including another spawn's
// pipe write end. The race itself cannot be timed from a test, so this asserts
// the mechanism: an inheritable handle nobody listed must not reach the child.
//
// A marked mapping and not an event: the child gets only the handle's number,
// and an event of its own under that number read as a leak on Windows CI.
static HANDLE makeMarkedInheritableMapping() {
    static constexpr char kProbeMark[] = "gbm-probe-handle";  // hang_forever.cpp reads these.
    SECURITY_ATTRIBUTES sa{};
    sa.nLength = sizeof(sa);
    sa.bInheritHandle = TRUE;
    const HANDLE mapping = ::CreateFileMappingW(
        INVALID_HANDLE_VALUE, &sa, PAGE_READWRITE, 0, sizeof(kProbeMark), nullptr);
    if (mapping == nullptr) {
        return nullptr;
    }
    void* view = ::MapViewOfFile(mapping, FILE_MAP_WRITE, 0, 0, sizeof(kProbeMark));
    if (view == nullptr) {
        ::CloseHandle(mapping);
        return nullptr;
    }
    std::memcpy(view, kProbeMark, sizeof(kProbeMark));
    ::UnmapViewOfFile(view);
    return mapping;
}

// The control: without it, a probe that can never answer `inherited` passes below.
TEST(ProcessRunnerPipes, TheProbeSeesAHandleThatWasReallyInherited) {
    const HANDLE bystander = makeMarkedInheritableMapping();
    ASSERT_NE(bystander, nullptr);

    STARTUPINFOW startup{};
    startup.cb = sizeof(startup);
    PROCESS_INFORMATION process{};
    std::wstring commandLine = L"\"" + std::filesystem::path(GBM_HANG_FOREVER_EXE).wstring() +
                               L"\" --probe-handle " +
                               std::to_wstring(reinterpret_cast<std::uintptr_t>(bystander));
    const BOOL started = ::CreateProcessW(nullptr,
                                          commandLine.data(),
                                          nullptr,
                                          nullptr,
                                          TRUE,
                                          0,
                                          nullptr,
                                          nullptr,
                                          &startup,
                                          &process);
    ::CloseHandle(bystander);
    ASSERT_NE(started, FALSE) << ::GetLastError();

    EXPECT_EQ(::WaitForSingleObject(process.hProcess, 10000), WAIT_OBJECT_0);
    DWORD exitCode = 0;
    EXPECT_NE(::GetExitCodeProcess(process.hProcess, &exitCode), FALSE);
    ::CloseHandle(process.hThread);
    ::CloseHandle(process.hProcess);
    EXPECT_EQ(exitCode, 3u) << "inheriting everything must read as inherited";
}

TEST(ProcessRunnerPipes, AChildInheritsOnlyItsOwnHandles) {
    const HANDLE bystander = makeMarkedInheritableMapping();
    ASSERT_NE(bystander, nullptr);

    auto runner = makeProcessRunner(std::filesystem::path(GBM_HANG_FOREVER_EXE));
    GitCommand command(
        {}, {"--probe-handle", std::to_string(reinterpret_cast<std::uintptr_t>(bystander))});
    command.timeout = std::chrono::milliseconds(10000);
    auto result = runner->run(command, CancellationToken{});
    ::CloseHandle(bystander);

    ASSERT_TRUE(result) << "exit 3: the child was handed an inheritable handle it was never given";
    // find(), not ==: the CRT's text-mode stdout may write "\r\n".
    EXPECT_NE(result.value().out.find("absent"), std::string::npos) << result.value().out;
    EXPECT_EQ(result.value().out.find("inherited"), std::string::npos)
        << "the child was handed an inheritable handle it was never given";
}
#endif

TEST(ProcessRunnerTimeout, AChildThatNeverWritesIsStillTimedOut) {
    auto runner = makeProcessRunner(std::filesystem::path(GBM_HANG_FOREVER_EXE));

    RecordSpy spy;
    GitCommand command({}, {"--gbm-hang-forever"});
    command.timeout = std::chrono::milliseconds(500);

    // Returning at all is most of the claim: the child cannot exit on its own,
    // so the only way out of this call is the deadline firing.
    auto result = runner->run(command, CancellationToken{});

    ASSERT_FALSE(result) << "a timeout is a failure, not a silent empty result";
    EXPECT_EQ(result.error().code, GitError::Code::Timeout);

    const auto record = spy.lastEndingWith({"--gbm-hang-forever"});
    ASSERT_TRUE(record.has_value());
    EXPECT_TRUE(record->timedOut);
    // The control on the assertion above: `cancelled` is the other way a record
    // can be non-benign and non-zero, and nobody cancelled anything here.
    EXPECT_FALSE(record->cancelled);
}

// The idle deadline: "nothing has arrived for N" rather than "this has run for
// N". Same subject as the test above, but reached through `idleTimeout` with
// `timeout` left at 0 -- which is the shape the 28 network and sequencer
// commands use, and the shape that had no deadline of any kind before this.
TEST(ProcessRunnerTimeout, ASilentChildHitsTheIdleDeadline) {
    auto runner = makeProcessRunner(std::filesystem::path(GBM_HANG_FOREVER_EXE));

    RecordSpy spy;
    GitCommand command({}, {"--gbm-hang-forever"});
    command.timeout = std::chrono::milliseconds(0);  // no total deadline at all
    command.idleTimeout = std::chrono::milliseconds(500);

    auto result = runner->run(command, CancellationToken{});

    ASSERT_FALSE(result) << "a child that never speaks must not run forever";
    EXPECT_EQ(result.error().code, GitError::Code::Timeout);

    const auto record = spy.lastEndingWith({"--gbm-hang-forever"});
    ASSERT_TRUE(record.has_value());
    EXPECT_TRUE(record->timedOut);
    EXPECT_FALSE(record->cancelled);
}

// A credential prompt is a human typing, and git writes nothing while it
// waits for the answer: a 60 s no-output deadline would kill the clone or
// fetch under the user's fingers (security review P3-J2). While the askpass
// request is outstanding the idle deadline does not run; the total one, if
// any, still does.
TEST(ProcessRunnerTimeout, APendingCredentialPromptSuspendsTheIdleDeadline) {
    const auto dir = askpass::makeRequestDir();
    ASSERT_FALSE(dir.empty());
    ASSERT_TRUE(askpass::writeHandshakeFile(dir, askpass::kRequestFile, "Password: "));
    auto runner = makeProcessRunner(std::filesystem::path(GBM_HANG_FOREVER_EXE));

    GitCommand command({}, {"--gbm-hang-forever"});
    command.timeout = std::chrono::milliseconds(2000);
    command.idleTimeout = std::chrono::milliseconds(300);
    command.envOverrides.emplace_back("GBM_ASKPASS_DIR", fsutil::utf8FromPath(dir));

    const auto started = std::chrono::steady_clock::now();
    auto result = runner->run(command, CancellationToken{});
    const auto elapsed = std::chrono::steady_clock::now() - started;
    std::filesystem::remove_all(dir);

    ASSERT_FALSE(result);
    EXPECT_EQ(result.error().code, GitError::Code::Timeout) << "the total deadline still holds";
    EXPECT_GE(elapsed, std::chrono::milliseconds(1500))
        << "the idle deadline fired while a credential prompt was waiting";
}

TEST(ProcessRunnerTimeout, AnAnsweredPromptNoLongerSuspendsTheIdleDeadline) {
    const auto dir = askpass::makeRequestDir();
    ASSERT_FALSE(dir.empty());
    ASSERT_TRUE(askpass::writeHandshakeFile(dir, askpass::kRequestFile, "Password: "));
    ASSERT_TRUE(askpass::writeHandshakeFile(dir, askpass::kResponseFile, "s3cret"));
    auto runner = makeProcessRunner(std::filesystem::path(GBM_HANG_FOREVER_EXE));

    GitCommand command({}, {"--gbm-hang-forever"});
    command.timeout = std::chrono::milliseconds(2000);
    command.idleTimeout = std::chrono::milliseconds(300);
    command.envOverrides.emplace_back("GBM_ASKPASS_DIR", fsutil::utf8FromPath(dir));

    const auto started = std::chrono::steady_clock::now();
    auto result = runner->run(command, CancellationToken{});
    const auto elapsed = std::chrono::steady_clock::now() - started;
    std::filesystem::remove_all(dir);

    ASSERT_FALSE(result);
    EXPECT_LT(elapsed, std::chrono::milliseconds(1500))
        << "an askpass directory alone must not suspend the idle deadline";
}

// **The discriminating one.** Everything above is satisfied by implementing the
// idle deadline as an ordinary total-duration deadline; this is not.
//
// The child drips a line every 200ms for kDripLines lines, then falls silent.
// With a 500ms idle deadline and no total deadline, it must survive the whole
// dripping phase -- a total-duration deadline of any value small enough to be
// useful would cut it off partway -- and only then time out.
//
// Asserting the elapsed *floor* is what pins that: it is the half that a
// total-duration implementation cannot satisfy.
TEST(ProcessRunnerTimeout, AChildStillDrippingOutputOutlivesTheIdleDeadline) {
    constexpr int kDripLines = 6;
    constexpr auto kDripInterval = std::chrono::milliseconds(200);
    constexpr auto kIdle = std::chrono::milliseconds(500);

    auto runner = makeProcessRunner(std::filesystem::path(GBM_HANG_FOREVER_EXE));

    GitCommand command({}, {"--gbm-hang-forever", "--drip", std::to_string(kDripLines)});
    command.timeout = std::chrono::milliseconds(0);
    command.idleTimeout = kIdle;

    int lines = 0;
    const auto started = std::chrono::steady_clock::now();
    auto result = runner->stream(
        command, [&lines](std::string_view) { ++lines; return true; }, nullptr,
        CancellationToken{});
    const auto elapsed = std::chrono::steady_clock::now() - started;

    ASSERT_FALSE(result) << "it still goes silent in the end, so it still times out";
    EXPECT_EQ(result.error().code, GitError::Code::Timeout);

    // The claim a total-duration deadline fails: it was NOT killed while it was
    // still producing. Every drip is 200ms apart and every gap is under the
    // 500ms idle deadline, so all of them must arrive.
    EXPECT_EQ(lines, kDripLines) << "the idle deadline cut off a child that was still talking";
    EXPECT_GE(elapsed, kDripInterval * kDripLines)
        << "returned too early to have waited out the whole dripping phase";
}

// End to end through the real runner and a real git: a fetch asks for
// progress, the progress reaches the pipe, and the log keeps only each line's
// final state.
TEST_F(RemoteRepoTest, AFetchReportsProgressThroughThePipe) {
    // The remote must hold objects this repository lacks, or the fetch has
    // nothing to transfer and git, rightly, prints no progress.
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"push", "origin", "main"}));
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "elsewhere"}));
    commitFile("b.txt", "2\n", "c2");
    ASSERT_TRUE(run({"push", "origin", "elsewhere"}));
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    ASSERT_TRUE(run({"branch", "-D", "elsewhere"}));
    ASSERT_TRUE(run({"update-ref", "-d", "refs/remotes/origin/elsewhere"}));
    ASSERT_TRUE(run({"reflog", "expire", "--expire=now", "--all"}));
    ASSERT_TRUE(run({"gc", "--quiet", "--prune=now"}));

    RecordSpy spy;
    std::string progress;
    GitCommand fetch(repo_, {"fetch", "origin"});
    auto result = runner_->stream(
        fetch, [](std::string_view) { return true; },
        [&progress](std::string_view chunk) { progress.append(chunk); }, CancellationToken{});
    ASSERT_TRUE(result) << (result ? "" : result.error().detail);

    const auto record = spy.lastEndingWith({"fetch", "--progress", "origin"});
    ASSERT_TRUE(record.has_value()) << "fetch ran without --progress";
    EXPECT_FALSE(progress.empty()) << "git wrote no progress to the pipe";
    EXPECT_EQ(record->stderrText.find('\r'), std::string::npos) << record->stderrText;
}

// The network rule rests on this: a fetch with `--progress` writes only to
// stderr, so stderr reads have to count as progress or a healthy transfer is
// killed at the idle limit. Windows reads stderr on a thread of its own
// (ProcessRunner.cpp's stderrThread), which is why this runs on Windows CI too.
TEST(ProcessRunnerTimeout, ProgressOnStderrAloneKeepsAChildAlive) {
    constexpr int kDripLines = 6;
    constexpr auto kDripInterval = std::chrono::milliseconds(200);

    auto runner = makeProcessRunner(std::filesystem::path(GBM_HANG_FOREVER_EXE));
    GitCommand command({}, {"--gbm-hang-forever", "--drip-stderr", std::to_string(kDripLines)});
    command.idleTimeout = std::chrono::milliseconds(500);

    std::string progress;
    const auto started = std::chrono::steady_clock::now();
    auto result = runner->stream(
        command, [](std::string_view) { return true; },
        [&progress](std::string_view chunk) { progress.append(chunk); }, CancellationToken{});
    const auto elapsed = std::chrono::steady_clock::now() - started;

    ASSERT_FALSE(result);
    EXPECT_EQ(result.error().code, GitError::Code::Timeout);
    EXPECT_GE(elapsed, kDripInterval * kDripLines)
        << "killed while stderr was still reporting progress";
    EXPECT_NE(progress.find("100%"), std::string::npos) << progress;
}

// A progress sink is the caller's code (a session emits each chunk), so it can
// throw. The run then ends at once with that exception on both platforms, and
// the child does not outlive it: Windows reads stderr on a thread of its own,
// where a throw used to end only that thread and leave the run waiting on its
// idle deadline; POSIX threw straight out and left the child running.
TEST(ProcessRunnerTimeout, AProgressSinkThatThrowsEndsTheRunWithItsException) {
    auto runner = makeProcessRunner(std::filesystem::path(GBM_HANG_FOREVER_EXE));
    // Drips once and then hangs, so only a kill ends it before the idle limit.
    GitCommand command({}, {"--gbm-hang-forever", "--drip-stderr", "1"});
    command.idleTimeout = std::chrono::seconds(10);

    RecordSpy spy;
    const auto started = std::chrono::steady_clock::now();
    bool threw = false;
    try {
        (void)runner->stream(
            command, [](std::string_view) { return true; },
            [](std::string_view) { throw std::runtime_error("progress sink failed"); },
            CancellationToken{});
    } catch (const std::runtime_error& error) {
        threw = std::string(error.what()) == "progress sink failed";
    }
    const auto elapsed = std::chrono::steady_clock::now() - started;

    EXPECT_TRUE(threw) << "the run did not end with the sink's exception";
    EXPECT_LT(elapsed, std::chrono::seconds(5)) << "the run waited for its idle deadline";
    // lastEndingWith() skips running rows: none finished means the Log row stays RUNNING.
    EXPECT_TRUE(spy.lastEndingWith({"--drip-stderr", "1"}).has_value())
        << "the Log row was left RUNNING";
}

#ifdef _WIN32
// Windows only: POSIX pumps in one poll() loop with no helper threads
// ([CPP-windows-terminate-hangs-join]). A helper thread that dies must end the run with
// its exception at once. The backstop cancel turns the unfixed hang into a red
// assertion instead of a ctest timeout.
std::pair<bool, std::chrono::steady_clock::duration> runWithDeadHelper(
    const char* threadName,
    GitCommand command) {
    auto runner = makeProcessRunner(std::filesystem::path(GBM_HANG_FOREVER_EXE));
    CancellationSource backstop;
    std::thread canceller([&backstop] {
        std::this_thread::sleep_for(std::chrono::seconds(8));
        backstop.cancel();
    });
    failNextThreadForTest(threadName);
    const auto started = std::chrono::steady_clock::now();
    bool threw = false;
    try {
        (void)runner->run(command, backstop.token());
    } catch (const std::runtime_error& error) {
        threw = std::string(error.what()) == "injected thread failure";
    }
    const auto elapsed = std::chrono::steady_clock::now() - started;
    failNextThreadForTest("");
    canceller.join();
    return {threw, elapsed};
}

TEST(ProcessRunnerTimeout, ADeadDeadlineThreadEndsTheRunWithItsException) {
    GitCommand command({}, {"--gbm-hang-forever", "--dead-deadline"});
    command.idleTimeout = std::chrono::seconds(30);

    RecordSpy spy;
    const auto [threw, elapsed] = runWithDeadHelper("ProcessRunner deadline", command);

    EXPECT_TRUE(threw) << "the run did not end with the watchdog's exception";
    EXPECT_LT(elapsed, std::chrono::seconds(5)) << "nothing ended the stdout read";
    EXPECT_TRUE(spy.lastEndingWith({"--dead-deadline"}).has_value())
        << "the Log row was left RUNNING";
}

TEST(ProcessRunnerTimeout, ADeadStdinPumpEndsTheRunWithItsException) {
    GitCommand command({}, {"--gbm-hang-forever", "--dead-stdin"});
    command.idleTimeout = std::chrono::seconds(30);
    command.stdinData = std::string("input the child never gets\n");

    RecordSpy spy;
    const auto [threw, elapsed] = runWithDeadHelper("ProcessRunner stdin pump", command);

    EXPECT_TRUE(threw) << "the run did not end with the stdin pump's exception";
    EXPECT_LT(elapsed, std::chrono::seconds(5)) << "the run waited for a deadline";
    EXPECT_TRUE(spy.lastEndingWith({"--dead-stdin"}).has_value())
        << "the Log row was left RUNNING";
}
#endif

/// Puts the process-wide multiplier back to 1 whatever the test did, so no
/// later test in this binary inherits a stretched deadline.
struct TimeoutMultiplierReset {
    TimeoutMultiplierReset() = default;
    TimeoutMultiplierReset(const TimeoutMultiplierReset&) = delete;
    TimeoutMultiplierReset& operator=(const TimeoutMultiplierReset&) = delete;

    ~TimeoutMultiplierReset() { resetTimeoutMultiplier(); }
};

// The user-set multiplier (Preferences, gbm_set_timeout_multiplier) stretches
// every finite total deadline. Read at each execution and process-wide, so a
// runner that already exists picks up a change -- the session's runners are
// built long before the user opens Preferences.
//
// The subject is the elapsed *floor*: with 250ms and a multiplier of 4, a
// runner that ignores the multiplier times out at ~250ms, well under 1000.
TEST(ProcessRunnerTimeout, TheMultiplierStretchesAFiniteDeadline) {
    auto runner = makeProcessRunner(std::filesystem::path(GBM_HANG_FOREVER_EXE));
    const TimeoutMultiplierReset reset;
    setTimeoutMultiplier(4);

    GitCommand command({}, {"--gbm-hang-forever"});
    command.timeout = std::chrono::milliseconds(250);

    const auto started = std::chrono::steady_clock::now();
    auto result = runner->run(command, CancellationToken{});
    const auto elapsed = std::chrono::steady_clock::now() - started;

    ASSERT_FALSE(result);
    EXPECT_EQ(result.error().code, GitError::Code::Timeout);
    EXPECT_GE(elapsed, std::chrono::milliseconds(1000));
}

// A multiplier below 1 would *shorten* deadlines the code chose on purpose,
// and 0 would turn every finite deadline into "no deadline". Neither is
// something the preference can mean, so both are refused.
TEST(ProcessRunnerTimeout, AMultiplierBelowOneIsRefused) {
    const TimeoutMultiplierReset reset;
    setTimeoutMultiplier(3);
    setTimeoutMultiplier(0);
    EXPECT_EQ(timeoutMultiplier(), 3);
    setTimeoutMultiplier(-2);
    EXPECT_EQ(timeoutMultiplier(), 3);
}

// 「以後沒有沒時限的東西」: a local command that declares no deadline gets the
// five-minute ceiling, and one that declares more is cut to it.
TEST(EffectiveDeadlines, ALocalCommandWithNoDeadlineGetsTheCeiling) {
    const TimeoutMultiplierReset reset;
    setTimeoutMultiplier(2);
    GitCommand command({}, {"rebase", "main"});
    EXPECT_EQ(effectiveDeadlines(command).total, std::chrono::minutes(10));
}

TEST(EffectiveDeadlines, ALocalDeadlineAboveTheCeilingIsCut) {
    GitCommand command({}, {"stash", "push"});
    command.timeout = std::chrono::seconds(600);
    EXPECT_EQ(effectiveDeadlines(command).total, std::chrono::minutes(5));
}

// A transfer is judged by whether data still moves, not by how long it takes:
// a large clone on a slow link is slow, not stuck.
TEST(EffectiveDeadlines, ANetworkCommandHasNoTotalButAnIdleLimit) {
    for (const std::vector<std::string>& args :
         std::vector<std::vector<std::string>>{{"fetch", "origin"},
                                               {"pull", "--rebase"},
                                               {"push", "origin", "main"},
                                               {"clone", "https://example.invalid/r.git", "d"},
                                               {"submodule", "update", "--init"},
                                               {"submodule", "add", "u", "p"},
                                               {"lfs", "fetch"},
                                               {"lfs", "pull"}}) {
        GitCommand command({}, args);
        const EffectiveDeadlines deadlines = effectiveDeadlines(command);
        EXPECT_EQ(deadlines.total, std::chrono::milliseconds(0)) << args[0] << " " << args[1];
        EXPECT_GT(deadlines.idle, std::chrono::milliseconds(0)) << args[0] << " " << args[1];
    }
}

TEST(EffectiveDeadlines, ANetworkCommandStopsAfterAMinuteWithoutData) {
    const TimeoutMultiplierReset reset;
    setTimeoutMultiplier(2);
    GitCommand command({}, {"fetch", "origin"});
    EXPECT_EQ(effectiveDeadlines(command).idle, std::chrono::minutes(2));
}

// git prints transfer progress only to a terminal unless asked; ours is a
// pipe, so without the flag a fetch is silent until it ends and the idle limit
// would kill every transfer longer than a minute.
TEST(TransferProgress, ANetworkCommandAsksForProgress) {
    EXPECT_EQ(withTransferProgress(GitCommand({}, {"fetch", "origin"})).args,
              (std::vector<std::string>{"fetch", "--progress", "origin"}));
    EXPECT_EQ(withTransferProgress(GitCommand({}, {"submodule", "update", "--init"})).args,
              (std::vector<std::string>{"submodule", "update", "--progress", "--init"}));
}

TEST(TransferProgress, LfsIsAskedThroughItsEnvironment) {
    const GitCommand command = withTransferProgress(GitCommand({}, {"lfs", "fetch"}));
    EXPECT_EQ(command.args, (std::vector<std::string>{"lfs", "fetch"}));
    const auto& env = command.envOverrides;
    EXPECT_NE(std::find(env.begin(), env.end(),
                        std::pair<std::string, std::string>{"GIT_LFS_FORCE_PROGRESS", "1"}),
              env.end());
}

TEST(TransferProgress, ALocalCommandIsLeftAlone) {
    EXPECT_EQ(withTransferProgress(GitCommand({}, {"status", "-z"})).args,
              (std::vector<std::string>{"status", "-z"}));
}

TEST(EffectiveDeadlines, ALocalSubcommandOfANetworkFamilyIsLocal) {
    GitCommand command({}, {"submodule", "status"});
    EXPECT_EQ(effectiveDeadlines(command).total, std::chrono::minutes(5));
}

TEST(EffectiveDeadlines, TheTotalIsScaledAndTheIdleIsCarried) {
    const TimeoutMultiplierReset reset;
    setTimeoutMultiplier(3);
    GitCommand command({}, {"status"});
    command.timeout = std::chrono::milliseconds(1000);
    command.idleTimeout = std::chrono::milliseconds(700);

    const EffectiveDeadlines deadlines = effectiveDeadlines(command);
    EXPECT_EQ(deadlines.total, std::chrono::milliseconds(3000));
    EXPECT_EQ(deadlines.idle, std::chrono::milliseconds(700));
}

// The ceiling is what the runner arms, not only what the function says.
TEST_F(RealRepoTest, ALocalCommandWithNoDeclaredDeadlineRunsUnderTheCeiling) {
    commitFile("a.txt", "a\n", "a");
    RecordSpy spy;
    ASSERT_TRUE(runner_->run(GitCommand(repo_, {"rev-parse", "HEAD"}), CancellationToken{}));
    const auto record = spy.lastEndingWith({"rev-parse", "HEAD"});
    ASSERT_TRUE(record.has_value());
    EXPECT_EQ(record->timeoutMs, 300000);
}

// Both halves of an invocation carry the limits it ran under, so the log can
// show a still-running command's deadline as well as a finished one's.
TEST_F(RealRepoTest, TheRecordCarriesTheDeadlinesTheCommandRanUnder) {
    commitFile("a.txt", "a\n", "a");
    const TimeoutMultiplierReset reset;
    setTimeoutMultiplier(2);
    RecordSpy spy;
    GitCommand command(repo_, {"rev-parse", "HEAD"});
    command.timeout = std::chrono::seconds(30);
    ASSERT_TRUE(runner_->run(command, CancellationToken{}));

    const auto records = spy.allEndingWith({"rev-parse", "HEAD"});
    ASSERT_EQ(records.size(), 2u);
    for (const auto& record : records) {
        EXPECT_EQ(record.timeoutMs, 60000) << (record.running ? "running" : "final");
    }
}

// CatFileBatch's requests had no deadline at all: a `cat-file --batch` child
// that stops answering left the reading thread blocked in a pipe read for as
// long as the child lived (「以後沒有沒時限的東西」). The subject is the same
// silent child as the runner's timeout tests, standing in for git: it takes
// the request on stdin and never says a word back.
//
// Returning at all is most of the claim -- the child cannot exit on its own,
// so the only way out of read() is the deadline killing it.
TEST(CatFileBatchDeadline, AChildThatNeverAnswersIsStoppedAndLogged) {
    RecordSpy spy;
    CatFileBatch batch(std::filesystem::path(GBM_HANG_FOREVER_EXE),
                       RepoPaths(std::filesystem::temp_directory_path(), {}, {}),
                       std::chrono::milliseconds(300));

    auto first = batch.read("HEAD");

    ASSERT_FALSE(first);
    EXPECT_EQ(first.error().code, GitError::Code::Timeout);
    EXPECT_FALSE(batch.isRunning()) << "a child that missed its deadline is not reused";

    const auto record = spy.lastEndingWith({"cat-file", "--batch"});
    ASSERT_TRUE(record.has_value()) << "a TIMEOUT that leaves no Log row is the bug this round fixes";
    EXPECT_TRUE(record->timedOut);
    EXPECT_FALSE(record->cancelled);
    EXPECT_EQ(record->timeoutMs, 300);
    EXPECT_NE(record->id, 0u);

    // The next request starts a fresh child rather than failing on the dead
    // one -- and that child is held to the same deadline, under its own id.
    auto second = batch.read("HEAD");
    ASSERT_FALSE(second);
    EXPECT_EQ(second.error().code, GitError::Code::Timeout);
    const auto records = spy.allEndingWith({"cat-file", "--batch"});
    ASSERT_EQ(records.size(), 2u);
    EXPECT_NE(records[0].id, records[1].id);
}

// A dead watchdog enforces no deadline, so a read on a silent child would block
// for as long as the child lives. Read on a thread so the unfixed hang is a red
// assertion: on a timeout the thread and the batch it holds are left behind on
// purpose, since destroying the batch under a blocked read would be a use-after-free.
std::optional<GitResult<CatFileBatch::Object>> readWithin(std::shared_ptr<CatFileBatch> batch,
                                                          std::chrono::milliseconds limit) {
    auto done = std::make_shared<std::promise<GitResult<CatFileBatch::Object>>>();
    auto future = done->get_future();
    std::thread([batch, done] { done->set_value(batch->read("HEAD")); }).detach();
    if (future.wait_for(limit) != std::future_status::ready) {
        return std::nullopt;
    }
    return future.get();
}

std::shared_ptr<CatFileBatch> silentBatch() {
    return std::make_shared<CatFileBatch>(std::filesystem::path(GBM_HANG_FOREVER_EXE),
                                          RepoPaths(std::filesystem::temp_directory_path(), {}, {}),
                                          std::chrono::milliseconds(1000));
}

// The child is killed while idle, before any request is written, so the request's
// write meets a closed pipe: on POSIX that is SIGPIPE, which must not end the process.
TEST(CatFileBatchDeadline, ADeadWatchdogKillsTheChildAndTheNextChildIsHealthy) {
    auto batch = silentBatch();
    failNextThreadForTest("CatFileBatch watchdog");
    ASSERT_TRUE(batch->start());
    std::this_thread::sleep_for(std::chrono::milliseconds(500));

    const auto first = readWithin(batch, std::chrono::seconds(3));
    ASSERT_TRUE(first.has_value()) << "the read waited on a child nothing will stop";
    ASSERT_FALSE(*first);
    EXPECT_EQ(first->error().code, GitError::Code::Io);

    const auto started = std::chrono::steady_clock::now();
    const auto second = readWithin(batch, std::chrono::seconds(5));
    ASSERT_TRUE(second.has_value());
    ASSERT_FALSE(*second);
    EXPECT_EQ(second->error().code, GitError::Code::Timeout) << "a new watchdog enforces the deadline";
    EXPECT_GE(std::chrono::steady_clock::now() - started, std::chrono::milliseconds(900));
}

TEST(CatFileBatchDeadline, AWatchdogThatDiesDuringARequestEndsItPromptly) {
    auto batch = silentBatch();
    failNextThreadForTest("CatFileBatch watchdog");

    const auto started = std::chrono::steady_clock::now();
    const auto first = readWithin(batch, std::chrono::seconds(3));
    ASSERT_TRUE(first.has_value()) << "the read waited on a child nothing will stop";
    EXPECT_FALSE(*first);
    EXPECT_LT(std::chrono::steady_clock::now() - started, std::chrono::milliseconds(900))
        << "ended by the deadline, not by the kill";
}

// The per-request deadline is a declared value like any other, so the user's
// multiplier stretches it. The elapsed floor is the half an unscaled deadline
// cannot satisfy: 200ms × 3 cannot return before ~600ms.
TEST(CatFileBatchDeadline, TheMultiplierStretchesTheRequestDeadline) {
    const TimeoutMultiplierReset reset;
    setTimeoutMultiplier(3);
    RecordSpy spy;
    CatFileBatch batch(std::filesystem::path(GBM_HANG_FOREVER_EXE),
                       RepoPaths(std::filesystem::temp_directory_path(), {}, {}),
                       std::chrono::milliseconds(200));

    const auto started = std::chrono::steady_clock::now();
    auto result = batch.read("HEAD");
    const auto elapsed = std::chrono::steady_clock::now() - started;

    ASSERT_FALSE(result);
    EXPECT_EQ(result.error().code, GitError::Code::Timeout);
    EXPECT_GE(elapsed, std::chrono::milliseconds(550));
    const auto record = spy.lastEndingWith({"cat-file", "--batch"});
    ASSERT_TRUE(record.has_value());
    EXPECT_EQ(record->timeoutMs, 600);
}

// A command given no stdinData must read an empty, already-closed stdin --
// /dev/null on POSIX, NUL on Windows -- never the app's own. Windows used to
// hand git the parent's stdin, which git took for a terminal: `git revert`
// opened VS Code (使用者回報 2026-10-08). hash-object --stdin reads stdin to
// EOF, so an inherited, still-open stdin shows up here as a timeout instead
// of the empty blob's id.
TEST_F(RealRepoTest, ACommandWithNoStdinDataReadsAnEmptyClosedStdin) {
    GitCommand command(repo_, {"hash-object", "--stdin"});
    command.timeout = std::chrono::seconds(10);

    auto result = runner_->run(command, CancellationToken{});

    ASSERT_TRUE(result) << result.error().message;
    EXPECT_FALSE(result->timedOut);
    EXPECT_EQ(result->out, "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391");
}

// Ruling ⑨: the Merge dialog's squash message is git's own SQUASH_MSG, shown
// before the squash runs. `git log` reads config the squash walk ignores, so
// this repo turns on log.abbrevCommit and a .mailmap remapping the author --
// dropping either guard flag turns this red -- and puts a merge commit in the
// range. The note is there too, but measured harmless: an explicit --pretty
// already hides notes, so --no-notes is a guard this test cannot redden. Comparison rule:
// byte-exact. preview() restores the final newline run() drops
// ([CPP-run-not-byte-exact]), so a tolerance here would hide that restore.
// PreparedMessageStore against a real git: the message the Working Copy box
// is prefilled with must be what git's own `git commit` would have committed
// -- comment lines gone, git's comment character honoured, and a conflicted
// squash composed SQUASH_MSG-then-MERGE_MSG (prepared-commit-message-spec.html
// M1-M5).
TEST_F(RealRepoTest, PreparedMessageOfAConflictedMergeHasNoCommentLines) {
    commitFile("f.txt", "a\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "topic"}));
    commitFile("f.txt", "b\n", "topic change");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("f.txt", "c\n", "main change");
    ASSERT_FALSE(run({"merge", "--no-ff", "-m", "Merge branch 'topic'", "topic"}));

    PreparedMessageStore store(*runner_, paths_);
    auto message = store.read(CancellationToken{});

    ASSERT_TRUE(message) << message.error().message;
    EXPECT_EQ(*message, "Merge branch 'topic'");
}

TEST_F(RealRepoTest, PreparedMessageHonoursTheConfiguredCommentChar) {
    commitFile("f.txt", "a\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "topic"}));
    commitFile("f.txt", "b\n", "topic change");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("f.txt", "c\n", "main change");
    ASSERT_TRUE(run({"config", "core.commentChar", ";"}));
    ASSERT_FALSE(run({"merge", "--no-ff", "-m", "Merge branch 'topic'\n\n#123 stays", "topic"}));

    PreparedMessageStore store(*runner_, paths_);
    auto message = store.read(CancellationToken{});

    ASSERT_TRUE(message) << message.error().message;
    // ';' lines (git's own Conflicts listing) gone; a '#' line is the user's.
    EXPECT_EQ(*message, "Merge branch 'topic'\n\n#123 stays");
}

TEST_F(RealRepoTest, PreparedMessageOfAConflictedSquashIsTheSquashLog) {
    commitFile("f.txt", "a\n", "base");
    ASSERT_TRUE(run({"switch", "--quiet", "-c", "topic"}));
    commitFile("f.txt", "b\n", "topic change");
    ASSERT_TRUE(run({"switch", "--quiet", "main"}));
    commitFile("f.txt", "c\n", "main change");
    ASSERT_FALSE(run({"merge", "--squash", "topic"}));

    PreparedMessageStore store(*runner_, paths_);
    auto message = store.read(CancellationToken{});

    ASSERT_TRUE(message) << message.error().message;
    EXPECT_EQ(message->rfind("Squashed commit of the following:", 0), 0u) << *message;
    EXPECT_NE(message->find("    topic change"), std::string::npos) << *message;
    EXPECT_EQ(message->find("Conflicts"), std::string::npos) << *message;
}

TEST_F(RealRepoTest, SquashPreviewMatchesTheSquashMsgGitWrites) {
    commitFile("base.txt", "base\n", "base");
    ASSERT_TRUE(run({"checkout", "--quiet", "-b", "feature"}));
    writeFile("a.txt", "a\n");
    ASSERT_TRUE(run({"add", "a.txt"}));
    ASSERT_TRUE(run({"commit",
                     "--quiet",
                     "-m",
                     "Add a",
                     "-m",
                     "Body line one.\n\nBody line two.\n\tA tab git log would expand."}));
    ASSERT_TRUE(run({"notes", "add", "-m", "a note git log would print", "HEAD"}));
    ASSERT_TRUE(run({"checkout", "--quiet", "-b", "side"}));
    commitFile("b.txt", "b\n", "Add b on a side branch");
    ASSERT_TRUE(run({"checkout", "--quiet", "feature"}));
    ASSERT_TRUE(run({"merge", "--quiet", "--no-ff", "--no-edit", "side"}));
    ASSERT_TRUE(run({"checkout", "--quiet", "main"}));
    commitFile("m.txt", "m\n", "Main moves on");

    ASSERT_TRUE(run({"config", "log.abbrevCommit", "true"}));
    // Untracked on purpose: git log reads the work tree's .mailmap either way,
    // and a tracked one would itself be part of the squash.
    writeFile(".mailmap", "Mapped Name <mapped@example.invalid> <test@example.invalid>\n");

    SquashMessageStore store(*runner_, paths_);
    auto preview = store.preview("feature", CancellationToken{});
    ASSERT_TRUE(preview) << preview.error().message;

    ASSERT_TRUE(run({"merge", "--squash", "feature"}));
    std::ifstream in(repo_ / ".git" / "SQUASH_MSG", std::ios::binary);
    ASSERT_TRUE(in.good());
    std::string onDisk((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());

    EXPECT_EQ(preview->message, onDisk);
    EXPECT_NE(preview->message.find("Merge: "), std::string::npos)
        << "the merge commit in the range is part of the fixture";
}

// --- Inherited diagnostic environment (security review F10) ---------------
//
// A GIT_TRACE*/GIT_CURL_VERBOSE the app inherited from whoever launched it
// makes git print argv, packet lines and HTTP headers to stderr -- and stderr
// is what the operation log keeps. So the child never sees them unless the
// app itself asks through envOverrides.

void setTestEnv(const char* key, const char* value) {
#ifdef _WIN32
    _putenv_s(key, value);
#else
    setenv(key, value, 1);
#endif
}

void unsetTestEnv(const char* key) {
#ifdef _WIN32
    _putenv_s(key, "");
#else
    unsetenv(key);
#endif
}

TEST_F(RealRepoTest, InheritedGitTraceVariablesNeverReachTheChild) {
    const std::filesystem::path trace2File = repo_.parent_path() / "gbm-trace2-event.json";
    std::filesystem::remove(trace2File);
    const std::string trace2Path = fsutil::utf8FromPath(trace2File);
    setTestEnv("GIT_TRACE", "1");
    setTestEnv("GIT_TRACE_SETUP", "1");
    setTestEnv("GIT_CURL_VERBOSE", "1");
    setTestEnv("GIT_TRACE2_EVENT", trace2Path.c_str());

    auto result = run({"status", "--porcelain"});

    unsetTestEnv("GIT_TRACE");
    unsetTestEnv("GIT_TRACE_SETUP");
    unsetTestEnv("GIT_CURL_VERBOSE");
    unsetTestEnv("GIT_TRACE2_EVENT");
    ASSERT_TRUE(result) << result.error().message;
    EXPECT_EQ(result->err.find("trace:"), std::string::npos) << result->err;
    EXPECT_FALSE(std::filesystem::exists(trace2File)) << "GIT_TRACE2_EVENT reached git";
    std::filesystem::remove(trace2File);
}

TEST_F(RealRepoTest, ATraceVariableTheAppAsksForStillReachesTheChild) {
    GitCommand command(repo_, {"status", "--porcelain"});
    command.timeout = std::chrono::seconds(120);
    command.envOverrides.emplace_back("GIT_TRACE", "1");

    auto result = runner_->run(command, CancellationToken{});

    ASSERT_TRUE(result) << result.error().message;
    EXPECT_NE(result->err.find("trace:"), std::string::npos)
        << "envOverrides are applied after the strip: " << result->err;
}

TEST_F(RealRepoTest, StrippingTraceVariablesLeavesOtherGitVariablesAlone) {
    // GIT_ALLOW_PROTOCOL is set by SetUp(); a strip that took every GIT_*
    // would silently break the submodule tests' file:// transport.
    GitCommand command(repo_, {"var", "GIT_EDITOR"});
    command.timeout = std::chrono::seconds(120);
    setTestEnv("GIT_EDITOR", "gbm-test-editor");

    auto result = runner_->run(command, CancellationToken{});

    unsetTestEnv("GIT_EDITOR");
    ASSERT_TRUE(result) << result.error().message;
    EXPECT_NE(result->out.find("gbm-test-editor"), std::string::npos) << result->out;
}

#ifdef _WIN32
TEST_F(RealRepoTest, ALowerCaseTraceVariableIsStrippedOnWindows) {
    // Windows environment names are case-insensitive, and git reads them
    // through getenv, so `git_trace` is GIT_TRACE there.
    setTestEnv("git_trace", "1");

    auto result = run({"status", "--porcelain"});

    unsetTestEnv("git_trace");
    ASSERT_TRUE(result) << result.error().message;
    EXPECT_EQ(result->err.find("trace:"), std::string::npos) << result->err;
}
#endif

// --- Full-file working-copy diff (feat/wc-full-file-view) -------------------
//
// The full-file view fills the rows between the -U3 cards from a second diff
// of the same path with unlimited context. That second diff must come back as
// one hunk holding every line of the file, however far apart its changes are.

namespace {

std::string numberedLines(int from, int to) {
    std::string text;
    for (int i = from; i <= to; ++i) {
        text += std::to_string(i) + "\n";
    }
    return text;
}

/// Lines 1..50 with lines 5 and 45 rewritten: 40 unchanged lines apart, so
/// -U3 gives two hunks and only an unlimited context joins them.
std::string twoDistantEdits() {
    std::string text;
    for (int i = 1; i <= 50; ++i) {
        text +=
            (i == 5 || i == 45) ? "edited " + std::to_string(i) + "\n" : std::to_string(i) + "\n";
    }
    return text;
}

void expectOneHunkOfTheWholeFile(const DiffService::ParsedDiffPtr& parsed) {
    ASSERT_EQ(parsed->files.size(), 1u);
    ASSERT_EQ(parsed->files.front().hunks.size(), 1u);
    const DiffHunk& hunk = parsed->files.front().hunks.front();
    EXPECT_EQ(hunk.oldStart, 1u);
    EXPECT_EQ(hunk.oldCount, 50u);
    EXPECT_EQ(hunk.newCount, 50u);
    int context = 0, added = 0, removed = 0;
    for (const DiffLine& line : hunk.lines) {
        if (line.kind == DiffLineKind::Context) ++context;
        if (line.kind == DiffLineKind::Added) ++added;
        if (line.kind == DiffLineKind::Removed) ++removed;
    }
    EXPECT_EQ(context, 48);
    EXPECT_EQ(added, 2);
    EXPECT_EQ(removed, 2);
}

}  // namespace

TEST_F(RealRepoTest, AFullFileWorkTreeDiffIsOneHunkHoldingEveryLine) {
    commitFile("f.txt", numberedLines(1, 50), "c1");
    writeFile("f.txt", twoDistantEdits());

    DiffService diffs(*runner_, paths_);
    auto excerpt =
        diffs.workingTreeDiff(/*staged=*/false, {"f.txt"}, DiffOptions{}, CancellationToken{});
    ASSERT_TRUE(excerpt) << excerpt.error().message;
    // The control: at the default -U3 these really are two hunks.
    ASSERT_EQ((*excerpt)->files.front().hunks.size(), 2u);

    auto full = diffs.workingTreeDiff(
        /*staged=*/false, {"f.txt"}, DiffOptions::fullFile(), CancellationToken{});
    ASSERT_TRUE(full) << full.error().message;
    expectOneHunkOfTheWholeFile(*full);
}

TEST_F(RealRepoTest, AFullFileIndexDiffIsOneHunkHoldingEveryLine) {
    commitFile("f.txt", numberedLines(1, 50), "c1");
    writeFile("f.txt", twoDistantEdits());
    ASSERT_TRUE(run({"add", "f.txt"}));

    DiffService diffs(*runner_, paths_);
    auto full = diffs.workingTreeDiff(
        /*staged=*/true, {"f.txt"}, DiffOptions::fullFile(), CancellationToken{});
    ASSERT_TRUE(full) << full.error().message;
    expectOneHunkOfTheWholeFile(*full);
}

// 「如果有執行期超時門檻記得套用倍率」: the full-file diff declares no deadline
// of its own. It runs under workingTreeDiff's, through effectiveDeadlines(),
// so the user's multiplier stretches it like every other read. Read off the
// operation record, which carries the deadline the runner actually armed.
TEST_F(RealRepoTest, AFullFileDiffRunsUnderTheMultipliedDeadline) {
    commitFile("f.txt", numberedLines(1, 50), "c1");
    writeFile("f.txt", twoDistantEdits());

    const TimeoutMultiplierReset reset;
    setTimeoutMultiplier(3);
    std::vector<std::int64_t> armed;
    const std::string flag = "-U" + std::to_string(DiffOptions::fullFile().contextLines);
    Log::instance().setOperationSink([&armed, &flag](const OperationRecord& record) {
        if (!record.running &&
            std::find(record.argv.begin(), record.argv.end(), flag) != record.argv.end()) {
            armed.push_back(record.timeoutMs);
        }
    });
    DiffService diffs(*runner_, paths_);
    auto full = diffs.workingTreeDiff(
        /*staged=*/false, {"f.txt"}, DiffOptions::fullFile(), CancellationToken{});
    Log::instance().setOperationSink(nullptr);

    ASSERT_TRUE(full) << full.error().message;
    ASSERT_EQ(armed.size(), 1u) << "exactly one git diff carried " << flag;
    EXPECT_EQ(armed.front(), 3 * 180 * 1000);
}

TEST_F(RemoteRepoTest, ANewBranchFromARemoteStartPointHasNoUpstream) {
    // New branch's only upstream route is its「同時 push 並設為 upstream」
    // checkbox. Without an explicit --no-track, `git branch <n> origin/main`
    // sets one anyway under branch.autoSetupMerge's default.
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"push", "origin", "main"}));

    OperationRunner operations(*runner_, paths_);
    CreateBranchRequest create;
    create.name = "feature";
    create.startPoint = "origin/main";
    auto created = submitAndWait(operations, makeCreateBranchOperation(create));
    ASSERT_TRUE(created.succeeded) << (created.error ? created.error->detail : "");

    auto upstream = run({"for-each-ref", "--format=%(upstream)", "refs/heads/feature"});
    ASSERT_TRUE(upstream);
    EXPECT_EQ(upstream->out, "");
}

/// For tests whose subject is whether a branch git creates gets an upstream,
/// which depends on branch.autoSetupMerge. A test that sets the config also
/// proves the setting takes effect in this environment, so it cannot pass
/// against a git that ignores it.
class BranchTrackingTest : public RemoteRepoTest {
protected:
    std::string upstreamOf(const std::string& branch) {
        auto upstream = run({"for-each-ref", "--format=%(upstream:short)", "refs/heads/" + branch});
        EXPECT_TRUE(upstream);
        return upstream ? upstream->out : "<failed>";
    }

    /// Sets branch.autoSetupMerge to `value`, reads it back, and shows a
    /// plain `git branch <control> <controlStart>` -- no tracking flag --
    /// does come out tracking `controlUpstream` under it.
    void useAutoSetupMerge(const std::string& value,
                           const std::string& controlStart,
                           const std::string& controlUpstream) {
        ASSERT_TRUE(run({"config", "branch.autoSetupMerge", value}));
        auto readBack = run({"config", "--get", "branch.autoSetupMerge"});
        ASSERT_TRUE(readBack);
        ASSERT_EQ(readBack->out, value);

        ASSERT_TRUE(run({"branch", "env-control", controlStart}));
        ASSERT_EQ(upstreamOf("env-control"), controlUpstream)
            << "branch.autoSetupMerge=" << value << " does not act in this environment";
        ASSERT_TRUE(run({"branch", "-D", "env-control"}));
    }
};

TEST_F(BranchTrackingTest, ANewBranchHasNoUpstreamEvenWhenConfigSaysAlways) {
    // `always` tracks even a local start point (remote "."), so New branch
    // from `main` is the case only an explicit --no-track survives.
    commitFile("a.txt", "1\n", "c1");
    ASSERT_NO_FATAL_FAILURE(useAutoSetupMerge("always", "main", "main"));

    OperationRunner operations(*runner_, paths_);
    CreateBranchRequest create;
    create.name = "fresh";
    create.startPoint = "main";
    auto created = submitAndWait(operations, makeCreateBranchOperation(create));
    ASSERT_TRUE(created.succeeded) << (created.error ? created.error->detail : "");

    EXPECT_EQ(upstreamOf("fresh"), "");
}

/// Checking a remote branch out as a local one (Checkout dialog, the
/// sidebar's remote row) must leave that local tracking the remote one --
/// whatever branch.autoSetupMerge says, `false` included.
OperationOutcome checkOutAsLocal(OperationRunner& operations,
                                 const std::string& target,
                                 const std::string& local) {
    CheckoutRequest request;
    request.target = target;
    request.createBranch = true;
    request.newBranchName = local;
    OperationOutcome outcome;
    operations.submit(makeCheckoutOperation(request),
                      [&outcome](OperationOutcome result) { outcome = std::move(result); });
    operations.drain();
    return outcome;
}

TEST_F(BranchTrackingTest, CheckingOutARemoteBranchAsLocalTracksIt) {
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"push", "origin", "main:topic"}));

    OperationRunner operations(*runner_, paths_);
    auto outcome = checkOutAsLocal(operations, "origin/topic", "topic");
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    EXPECT_EQ(upstreamOf("topic"), "origin/topic");
}

TEST_F(BranchTrackingTest, CheckingOutARemoteBranchAsLocalTracksItEvenWhenConfigSaysFalse) {
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"push", "origin", "main:topic"}));
    ASSERT_NO_FATAL_FAILURE(useAutoSetupMerge("false", "origin/topic", ""));

    OperationRunner operations(*runner_, paths_);
    auto outcome = checkOutAsLocal(operations, "origin/topic", "topic");
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    EXPECT_EQ(upstreamOf("topic"), "origin/topic");
}

TEST_F(BranchTrackingTest, CheckingOutARemoteRefByFullNameTracksItEvenWhenConfigSaysFalse) {
    // The sidebar's remote row passes `refs/remotes/<remote>/<branch>`, the
    // Checkout dialog the short `<remote>/<branch>`.
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"push", "origin", "main:topic"}));
    ASSERT_NO_FATAL_FAILURE(useAutoSetupMerge("false", "origin/topic", ""));

    OperationRunner operations(*runner_, paths_);
    auto outcome = checkOutAsLocal(operations, "refs/remotes/origin/topic", "topic");
    ASSERT_TRUE(outcome.succeeded) << (outcome.error ? outcome.error->detail : "");

    EXPECT_EQ(upstreamOf("topic"), "origin/topic");
}

class WorktreeTrackingTest : public BranchTrackingTest {
protected:
    /// Adds a linked worktree holding a new branch `name` started at `start`
    /// and returns that branch's upstream, empty when it has none.
    std::string addAndReadUpstream(const std::string& name, const std::string& start, bool track) {
        const std::filesystem::path linked =
            repo_.parent_path() / (repo_.filename().string() + "-" + name);
        std::filesystem::remove_all(linked);
        extraDirs_.push_back(linked);

        OperationRunner operations(*runner_, paths_);
        AddWorktreeRequest add;
        add.path = linked;
        add.branch = start;
        add.createBranch = true;
        add.newBranchName = name;
        add.track = track;
        auto added = submitAndWait(operations, makeAddWorktreeOperation(add));
        EXPECT_TRUE(added.succeeded) << (added.error ? added.error->detail : "");
        return upstreamOf(name);
    }
};

TEST_F(WorktreeTrackingTest, ANewBranchFromARemoteStartPointHasNoUpstream) {
    // The reported defect: 建立新分支 from origin/develop came out tracking
    // origin/develop, because git's default autoSetupMerge decided it.
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"push", "origin", "main"}));

    EXPECT_EQ(addAndReadUpstream("fresh", "origin/main", /*track=*/false), "");
}

TEST_F(WorktreeTrackingTest, ANewBranchHasNoUpstreamEvenWhenConfigSaysInherit) {
    // autoSetupMerge=inherit hands a *local* start point's upstream on, so a
    // fix that only reacted to remote start points would still leak one.
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"push", "--set-upstream", "origin", "main"}));
    ASSERT_NO_FATAL_FAILURE(useAutoSetupMerge("inherit", "main", "origin/main"));

    EXPECT_EQ(addAndReadUpstream("fresh", "main", /*track=*/false), "");
}

TEST_F(WorktreeTrackingTest, ANewBranchHasNoUpstreamEvenWhenConfigSaysAlways) {
    commitFile("a.txt", "1\n", "c1");
    ASSERT_NO_FATAL_FAILURE(useAutoSetupMerge("always", "main", "main"));

    EXPECT_EQ(addAndReadUpstream("fresh", "main", /*track=*/false), "");
}

TEST_F(WorktreeTrackingTest, CheckingOutARemoteOnlyBranchStillTracksIt) {
    // Add worktree's checkout-existing arm for `origin/topic` with no local
    // `topic`: that local is meant to track the remote one.
    commitFile("a.txt", "1\n", "c1");
    ASSERT_TRUE(run({"push", "origin", "main:topic"}));

    EXPECT_EQ(addAndReadUpstream("topic", "origin/topic", /*track=*/true), "origin/topic");
}

}  // namespace
}  // namespace gbm
