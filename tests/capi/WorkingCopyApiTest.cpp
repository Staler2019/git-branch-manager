// Integration tests for the M2 working-copy/diff/commit slice of the
// extern "C" surface (gbm_capi.h), against a real repository with
// uncommitted changes -- the working-copy analog of SessionApiTest.cpp.
#include "capi/Session.h"
#include "capi/gbm_capi.h"
#include "core/git/GitExecutable.h"
#include "core/workers/ThreadPool.h"
#include "support/GitCli.h"
#include "support/PoolBlockade.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <functional>
#include <gtest/gtest.h>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

GBM_API void gbm_test_fail_submit(const char* where);

namespace gbm::capi {
namespace {

using ::gbm::testing::GitCli;
using ::gbm::testing::GitCliResult;
using ::gbm::testing::PoolBlockade;

struct EventLog {
    std::mutex mutex;
    std::condition_variable cv;
    std::vector<std::pair<int32_t, std::string>> events;

    void add(int32_t eventType, std::string payload) {
        std::lock_guard<std::mutex> lock(mutex);
        events.emplace_back(eventType, std::move(payload));
        cv.notify_all();
    }

    bool waitFor(const std::function<bool(const std::vector<std::pair<int32_t, std::string>>&)>& pred,
                std::chrono::milliseconds timeout = std::chrono::seconds(10)) {
        std::unique_lock<std::mutex> lock(mutex);
        return cv.wait_for(lock, timeout, [&] { return pred(events); });
    }

    /// Every payload seen for `type`, in arrival order.
    std::vector<std::string> payloadsOfType(int32_t type) {
        std::lock_guard<std::mutex> lock(mutex);
        std::vector<std::string> out;
        for (const auto& [eventType, payload] : events) {
            if (eventType == type) out.push_back(payload);
        }
        return out;
    }
};

void logCallback(GbmSessionHandle, int32_t eventType, const uint8_t* payload, int32_t payloadLen, void* userData) {
    auto* log = static_cast<EventLog*>(userData);
    std::string body;
    if (payload != nullptr) {
        body.assign(reinterpret_cast<const char*>(payload), static_cast<std::size_t>(payloadLen));
        gbm_free_event_payload(payload);
    }
    log->add(eventType, std::move(body));
}

class WorkingCopyApiTest : public ::testing::Test {
protected:
    static void SetUpTestSuite() {
        // GitCli detects git once per test binary and caches it; this used to
        // be a GitExecutable::detect() per suite, i.e. one `git --version`
        // process each -- 29 of them across this binary.
        if (GitCli::executable().empty()) {
            GTEST_SKIP() << "no usable git found";
        }
    }

    void SetUp() override {
        const auto* info = ::testing::UnitTest::GetInstance()->current_test_info();
        repo_ = std::filesystem::temp_directory_path() / ("gbm-capi-wc-" + std::string(info->name()));
        std::filesystem::remove_all(repo_);
        std::filesystem::create_directories(repo_);

        ASSERT_EQ(runGit({"init", "--quiet", "--initial-branch=main"}), 0);
        ASSERT_EQ(runGit({"config", "user.email", "test@example.invalid"}), 0);
        ASSERT_EQ(runGit({"config", "user.name", "Test"}), 0);
        ASSERT_EQ(runGit({"config", "commit.gpgsign", "false"}), 0);

        std::ofstream(repo_ / "committed.txt") << "line1\n";
        ASSERT_EQ(runGit({"add", "committed.txt"}), 0);
        ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Initial commit"}), 0);

        // Uncommitted state the tests exercise: a modified tracked file plus
        // a new untracked one, so status() has both a staged-candidate and
        // an untracked entry from the very first refresh.
        std::ofstream(repo_ / "committed.txt") << "line1\nline2\n";
        std::ofstream(repo_ / "untracked.txt") << "new file\n";

        session_ = gbm_session_open(repo_.string().c_str(), (repo_ / ".git").string().c_str(), "");
        ASSERT_NE(session_, nullptr);
        gbm_register_callback(session_, &logCallback, &log_);
    }

    void TearDown() override {
        if (session_ != nullptr) {
            gbm_session_close(session_);
        }
        std::error_code ec;
        std::filesystem::remove_all(repo_, ec);
    }

    /// Fixture git, without a shell in the middle -- see tests/support/GitCli.h
    /// for why that matters (one process instead of two, and no per-platform
    /// quoting hazard).
    int runGit(std::vector<std::string> args) {
        return GitCli::run(repo_, std::move(args));
    }

    std::string statusJson() {
        [[maybe_unused]] const int32_t rc = gbm_working_copy_status_json(session_);
        std::string json(static_cast<std::size_t>(gbm_last_result_json_len()), '\0');
        gbm_last_result_json_copy(reinterpret_cast<uint8_t*>(json.data()), static_cast<int32_t>(json.size()));
        return json;
    }

    /// Triggers gbm_working_copy_diff() and returns the JSON payload of the
    /// next GBM_EVENT_WORKING_COPY_DIFF_READY, cleared from the log first so
    /// a later call in the same test can't see a stale earlier reply.
    std::string requestDiffJson(const std::string& path,
                                bool staged,
                                const std::string& oldPath = "") {
        {
            std::lock_guard<std::mutex> lock(log_.mutex);
            log_.events.clear();
        }
        gbm_working_copy_diff(session_, path.c_str(), oldPath.c_str(), staged ? 1 : 0);
        const bool arrived = log_.waitFor([](const auto& events) {
            for (const auto& [type, payload] : events) {
                if (type == GBM_EVENT_WORKING_COPY_DIFF_READY) return true;
            }
            return false;
        });
        if (!arrived) return "";
        return log_.payloadsOfType(GBM_EVENT_WORKING_COPY_DIFF_READY).back();
    }

    /// Proves that `fire()` reaches the front of the shared read pool's
    /// queue ahead of already-queued sweep-shaped work, per
    /// fix/refresh-ui-first-tiering C3. Fills every worker, queues a marker
    /// behind them, calls `fire()` (which must call postFront(), not
    /// post()), then frees exactly one worker at a time -- freeing all of
    /// them at once would let the freed workers race concurrently and the
    /// ordering claim would no longer be checkable. `eventArrived` reports
    /// whether `log_` already holds the reply `fire()` is expected to
    /// produce. See CoreBasicsTest.cpp's
    /// ThreadPool.PostFrontRunsBeforeAlreadyQueuedWork for the primitive
    /// this relies on, decisively and without any of this machinery.
    using EventList = const std::vector<std::pair<int32_t, std::string>>&;

    /// With `shouldJump` false it asserts the opposite: a request that goes
    /// through post() is answered only after the marker queued before it.
    void expectRequestJumpsAheadOfQueuedWork(const std::function<void()>& fire,
                                             const std::function<bool(EventList)>& eventArrived,
                                             bool shouldJump = true) {
        ThreadPool& pool = sharedReadPool();
        PoolBlockade blockade(pool.threadCount());
        blockade.fill(pool);

        std::atomic_bool markerRan{false};
        std::atomic_bool requestAlreadyAnsweredWhenMarkerRan{false};
        pool.post([this, &markerRan, &requestAlreadyAnsweredWhenMarkerRan, &eventArrived] {
            {
                std::lock_guard<std::mutex> lock(log_.mutex);
                requestAlreadyAnsweredWhenMarkerRan.store(eventArrived(log_.events));
            }
            markerRan.store(true);
        });

        fire();
        blockade.releaseOne();

        while (!markerRan.load()) {
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        blockade.releaseRest();
        pool.drain();

        ASSERT_TRUE(log_.waitFor(eventArrived)) << "the request must still get its reply";
        if (shouldJump) {
            EXPECT_TRUE(requestAlreadyAnsweredWhenMarkerRan.load())
                << "postFront() must let this request jump ahead of the marker "
                   "that was already queued behind a full pool";
        } else {
            EXPECT_FALSE(requestAlreadyAnsweredWhenMarkerRan.load())
                << "post() must leave this request behind the marker that was "
                   "already queued -- it must not take an interactive read's place";
        }
    }

    bool waitForWorkingCopyOperationFinished() {
        return log_.waitFor([](const auto& events) {
            for (const auto& [type, payload] : events) {
                if (type == GBM_EVENT_WORKING_COPY_OPERATION_FINISHED) return true;
            }
            return false;
        });
    }

    /// Waits for GBM_EVENT_WORKING_COPY_OPERATION_FINISHED and returns whether
    /// it reported success, printing the outcome JSON (including any git
    /// error) on failure. Callers that expect the operation to succeed should
    /// use this instead of waitForWorkingCopyOperationFinished() alone -- that
    /// one only proves the event arrived, not that the underlying git command
    /// did what was asked, so a real failure would otherwise only surface as
    /// a confusing mismatch several lines later in an unrelated diff assertion.
    bool waitForWorkingCopyOperationSucceeded() {
        if (!waitForWorkingCopyOperationFinished()) return false;
        const std::vector<std::string> outcomes =
            log_.payloadsOfType(GBM_EVENT_WORKING_COPY_OPERATION_FINISHED);
        if (outcomes.empty()) return false;
        const bool succeeded = outcomes.back().find("\"succeeded\":true") != std::string::npos;
        if (!succeeded) {
            ADD_FAILURE() << "working copy operation did not succeed: " << outcomes.back();
        }
        return succeeded;
    }

    /// A tracked file whose content is unchanged but whose stat no longer matches
    /// the index -- what a tool rewriting identical bytes leaves behind.
    void makeStatDirty(const std::string& file, std::chrono::hours age) {
        std::filesystem::last_write_time(repo_ / file,
                                         std::filesystem::file_time_type::clock::now() - age);
    }

    /// `diff-files` compares stat only and never writes the index, so it can tell
    /// whether the entry has been refreshed without refreshing it.
    bool isStatDirty(const std::string& file) {
        return GitCli::capture(repo_, {"diff-files", "--name-only", "--", file}).out == file;
    }

    /// How many of the session's `diff-files` stale checks have finished. Takes the
    /// events EventLog::waitFor() hands its predicate, under the log's own lock.
    static std::size_t finishedStaleChecks(
        const std::vector<std::pair<int32_t, std::string>>& events) {
        return static_cast<std::size_t>(
            std::count_if(events.begin(), events.end(), [](const auto& event) {
                return event.first == GBM_EVENT_OPERATION_LOG_RECORD &&
                       event.second.find("\"running\":false") != std::string::npos &&
                       event.second.find("\"diff-files\"") != std::string::npos;
            }));
    }

    bool refreshUntilStatClean(const std::string& file) {
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(10);
        while (std::chrono::steady_clock::now() < deadline) {
            if (!isStatDirty(file)) {
                return true;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(20));
        }
        return false;
    }

    std::filesystem::path repo_;
    GbmSessionHandle session_ = nullptr;
    EventLog log_;
};

TEST_F(WorkingCopyApiTest, RefreshReportsModifiedAndUntrackedFiles) {
    gbm_working_copy_refresh(session_);
    ASSERT_TRUE(log_.waitFor(
        [](const auto& events) { return !events.empty() && events.back().first == GBM_EVENT_WORKING_COPY_STATUS_UPDATED; }));

    const std::string json = statusJson();
    EXPECT_NE(json.find("\"path\":\"committed.txt\""), std::string::npos) << json;
    EXPECT_NE(json.find("\"path\":\"untracked.txt\""), std::string::npos) << json;
    EXPECT_NE(json.find("\"untracked\":true"), std::string::npos) << json;
}

TEST_F(WorkingCopyApiTest, StatusJsonCarriesPerFileLineCounts) {
    gbm_working_copy_refresh(session_);
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        return !events.empty() && events.back().first == GBM_EVENT_WORKING_COPY_STATUS_UPDATED;
    }));

    const std::string json = statusJson();

    // committed.txt gained "line2" in the work tree and nothing is staged.
    const std::size_t committed = json.find("\"path\":\"committed.txt\"");
    ASSERT_NE(committed, std::string::npos) << json;
    const std::size_t committedEnd = json.find("}", committed);
    const std::string committedEntry = json.substr(committed, committedEnd - committed);
    EXPECT_NE(committedEntry.find("\"unstagedAdded\":1"), std::string::npos) << committedEntry;
    EXPECT_NE(committedEntry.find("\"unstagedRemoved\":0"), std::string::npos) << committedEntry;
    EXPECT_NE(committedEntry.find("\"stagedAdded\":0"), std::string::npos) << committedEntry;
    EXPECT_NE(committedEntry.find("\"stagedRemoved\":0"), std::string::npos) << committedEntry;

    // untracked.txt is one line, counted by reading the file.
    const std::size_t untracked = json.find("\"path\":\"untracked.txt\"");
    ASSERT_NE(untracked, std::string::npos) << json;
    const std::size_t untrackedEnd = json.find("}", untracked);
    const std::string untrackedEntry = json.substr(untracked, untrackedEnd - untracked);
    EXPECT_NE(untrackedEntry.find("\"unstagedAdded\":1"), std::string::npos) << untrackedEntry;
    EXPECT_NE(untrackedEntry.find("\"unstagedRemoved\":0"), std::string::npos) << untrackedEntry;
}

// The end-to-end half of fix/refresh-ui-first-tiering's C2a: proves the real
// WorkingCopyStatusReader -> JsonCodec pipeline actually fills and sends
// these two fields for a real untracked file, not just that JsonCodec echoes
// a hand-set struct (JsonCodecTest.WorkingCopyEntryEncodesUntrackedSizeAndMtime
// covers that half, and cannot see a bug in the production assignment --
// [TEST-fixture-cannot-disagree]'s "hand-sets a field production never sets"
// shape).
TEST_F(WorkingCopyApiTest, StatusJsonCarriesUntrackedSizeAndMtimeForARealFile) {
    gbm_working_copy_refresh(session_);
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        return !events.empty() && events.back().first == GBM_EVENT_WORKING_COPY_STATUS_UPDATED;
    }));

    const std::string json = statusJson();

    const std::size_t untracked = json.find("\"path\":\"untracked.txt\"");
    ASSERT_NE(untracked, std::string::npos) << json;
    const std::size_t untrackedEnd = json.find("}", untracked);
    const std::string untrackedEntry = json.substr(untracked, untrackedEnd - untracked);
    // No legitimate non-zero value's digits ever start with '0', so this
    // substring can only match the literal "not measured" zero -- there is
    // no false positive to guard against from a value like 10 or 209.
    EXPECT_NE(untrackedEntry.find("\"untrackedSize\":"), std::string::npos)
        << "the key must be present: " << untrackedEntry;
    EXPECT_EQ(untrackedEntry.find("\"untrackedSize\":0"), std::string::npos)
        << "'new file\\n' is 9 bytes -- must not be the unmeasured 0: " << untrackedEntry;
    EXPECT_EQ(untrackedEntry.find("\"untrackedMtimeTicks\":0"), std::string::npos)
        << "must not be the unmeasured 0: " << untrackedEntry;

    // committed.txt is tracked -- both fields stay at the "not measured"
    // default even though it too has unstaged changes.
    const std::size_t committed = json.find("\"path\":\"committed.txt\"");
    ASSERT_NE(committed, std::string::npos) << json;
    const std::size_t committedEnd = json.find("}", committed);
    const std::string committedEntry = json.substr(committed, committedEnd - committed);
    EXPECT_NE(committedEntry.find("\"untrackedSize\":0"), std::string::npos) << committedEntry;
    EXPECT_NE(committedEntry.find("\"untrackedMtimeTicks\":0"), std::string::npos)
        << committedEntry;
}

TEST_F(WorkingCopyApiTest, WorkingCopyDiffReportsAddedLine) {
    gbm_working_copy_diff(session_, "committed.txt", /*oldPath=*/nullptr, /*staged=*/0);

    // Waits specifically for GBM_EVENT_WORKING_COPY_DIFF_READY, not just "any
    // event": the session now also emits GBM_EVENT_OPERATION_LOG_RECORD for
    // the underlying `git diff` subprocess (see Session::
    // dispatchOperationLogRecord()), which arrives first and would otherwise
    // satisfy a looser "events non-empty" predicate before the diff itself
    // has actually arrived.
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        for (const auto& [type, payload] : events) {
            if (type == GBM_EVENT_WORKING_COPY_DIFF_READY) return true;
        }
        return false;
    }));
    const std::vector<std::string> diffs = log_.payloadsOfType(GBM_EVENT_WORKING_COPY_DIFF_READY);
    ASSERT_EQ(diffs.size(), 1u);
    EXPECT_NE(diffs[0].find("\"path\":\"committed.txt\""), std::string::npos) << diffs[0];
    EXPECT_NE(diffs[0].find("\"staged\":false"), std::string::npos) << diffs[0];
    EXPECT_NE(diffs[0].find("\"text\":\"line2\""), std::string::npos) << diffs[0];
}

TEST_F(WorkingCopyApiTest, WorkingCopyDiffReportsAnUntrackedFileAsWhollyAdded) {
    // The fixture's untracked.txt has sat here unused by any diff test since
    // this file was written, which is how the gap survived: `git diff` prints
    // nothing for a path in neither the index nor HEAD, so the reply arrived
    // as an ordinary empty diff and the Working Copy pane drew "Nothing
    // unstaged" over a file whose own row badge said +1.
    //
    // This is the FFI tier rather than the DiffService tier because the two
    // can disagree: the fields have to survive JsonCodec and the event
    // payload, not just exist in the C++ struct.
    const std::string json = requestDiffJson("untracked.txt", /*staged=*/false);
    ASSERT_FALSE(json.empty());

    EXPECT_NE(json.find("\"path\":\"untracked.txt\""), std::string::npos) << json;
    EXPECT_NE(json.find("\"staged\":false"), std::string::npos) << json;
    EXPECT_NE(json.find("\"truncated\":false"), std::string::npos) << json;
    // kind 1 == FileChangeKind::Added.
    EXPECT_NE(json.find("\"kind\":1"), std::string::npos) << json;
    EXPECT_NE(json.find("\"displayPath\":\"untracked.txt\""), std::string::npos) << json;
    EXPECT_NE(json.find("\"text\":\"new file\""), std::string::npos) << json;
}

TEST_F(WorkingCopyApiTest, WorkingCopyDiffOfAnUnchangedTrackedFileStaysEmpty) {
    ASSERT_EQ(runGit({"checkout", "--", "committed.txt"}), 0);

    // The negative half of the test above, at the same tier: a tracked file
    // with nothing to stage also produces an empty `git diff`, and answering
    // that one with --no-index would draw the whole file as newly added.
    const std::string json = requestDiffJson("committed.txt", /*staged=*/false);
    ASSERT_FALSE(json.empty());
    EXPECT_NE(json.find("\"files\":[]"), std::string::npos) << json;
    EXPECT_NE(json.find("\"truncated\":false"), std::string::npos) << json;
}

TEST_F(WorkingCopyApiTest, StageFilesMovesFileIntoStagedState) {
    const char* paths[] = {"committed.txt"};
    gbm_stage_files(session_, paths, 1);

    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        for (const auto& [type, payload] : events) {
            if (type == GBM_EVENT_WORKING_COPY_OPERATION_FINISHED) return true;
        }
        return false;
    }));
    // stageFiles() chains a refresh on success -- wait for that too before
    // reading status.
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        for (const auto& [type, payload] : events) {
            if (type == GBM_EVENT_WORKING_COPY_STATUS_UPDATED) return true;
        }
        return false;
    }));

    const std::string json = statusJson();
    EXPECT_NE(json.find("\"path\":\"committed.txt\""), std::string::npos) << json;
    EXPECT_NE(json.find("\"staged\":true"), std::string::npos) << json;
}

// The commit box waits on its own commit's outcome (prepared-commit-message
// Slice D): only an outcome stamped "commit" may clear the box, so a stage or
// any other working-copy operation finishing must stay unattributed.
TEST_F(WorkingCopyApiTest, CommitOutcomeIsStampedCommitAndStageOutcomeIsNot) {
    const char* paths[] = {"committed.txt"};
    gbm_stage_files(session_, paths, 1);
    gbm_commit_changes(session_, "Second commit", /*amend=*/0, /*signOff=*/0);
    gbm_commit_changes(session_, "   ", /*amend=*/0, /*signOff=*/0);

    std::vector<std::string> outcomes;
    ASSERT_TRUE(log_.waitFor(
        [&outcomes](const auto& events) {
            outcomes.clear();
            for (const auto& [type, payload] : events) {
                if (type == GBM_EVENT_WORKING_COPY_OPERATION_FINISHED) outcomes.push_back(payload);
            }
            return outcomes.size() >= 3;  // stage + commit + refused commit
        },
        std::chrono::seconds(10)));

    EXPECT_EQ(outcomes[0].find("\"kind\""), std::string::npos) << outcomes[0];
    EXPECT_NE(outcomes[1].find("\"succeeded\":true"), std::string::npos) << outcomes[1];
    EXPECT_NE(outcomes[1].find("\"kind\":\"commit\""), std::string::npos) << outcomes[1];
    // A refused commit is still this commit's outcome: the box must stop
    // waiting on it rather than on some later HEAD move.
    EXPECT_NE(outcomes[2].find("\"succeeded\":false"), std::string::npos) << outcomes[2];
    EXPECT_NE(outcomes[2].find("\"kind\":\"commit\""), std::string::npos) << outcomes[2];
}

TEST_F(WorkingCopyApiTest, CommitChangesCreatesCommitAndRefreshesGraph) {
    const char* paths[] = {"committed.txt"};
    gbm_stage_files(session_, paths, 1);
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        for (const auto& [type, payload] : events) {
            if (type == GBM_EVENT_WORKING_COPY_OPERATION_FINISHED) return true;
        }
        return false;
    }));

    gbm_commit_changes(session_, "Second commit", /*amend=*/0, /*signOff=*/0);

    ASSERT_TRUE(log_.waitFor(
        [](const auto& events) {
            int32_t operationFinishedCount = 0;
            for (const auto& [type, payload] : events) {
                if (type == GBM_EVENT_WORKING_COPY_OPERATION_FINISHED) ++operationFinishedCount;
            }
            return operationFinishedCount >= 2;  // stage + commit
        },
        std::chrono::seconds(10)));

    // commitChanges() chains both a working-copy refresh and a history
    // refresh on success -- the new commit should show up in the graph.
    ASSERT_TRUE(log_.waitFor(
        [](const auto& events) {
            for (const auto& [type, payload] : events) {
                if (type == GBM_EVENT_GRAPH_UPDATED && payload.find("\"complete\":true") != std::string::npos) {
                    return true;
                }
            }
            return false;
        },
        std::chrono::seconds(10)));

    int32_t rowCount = -1;
    int32_t rowStride = -1;
    const uint8_t* rows = gbm_graph_snapshot_rows(session_, &rowCount, &rowStride);
    EXPECT_NE(rows, nullptr);
    EXPECT_EQ(rowCount, 2);  // initial commit + the new one
    gbm_graph_snapshot_release(session_);
}

TEST_F(WorkingCopyApiTest, StageHunkStagesOnlyThatHunkLeavingTheOtherUnstaged) {
    std::string original;
    for (int i = 1; i <= 30; ++i) original += "L" + std::to_string(i) + "\n";
    std::ofstream(repo_ / "multi.txt") << original;
    ASSERT_EQ(runGit({"add", "multi.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Add multi.txt"}), 0);

    // Two edits far enough apart (well past the default 3-line context on
    // each side) to land in separate hunks: a top hunk and a bottom hunk.
    std::string modified;
    for (int i = 1; i <= 30; ++i) {
        if (i == 2) {
            modified += "L2-changed\n";
        } else if (i == 29) {
            modified += "L29-changed\n";
        } else {
            modified += "L" + std::to_string(i) + "\n";
        }
    }
    std::ofstream(repo_ / "multi.txt") << modified;

    const std::string beforeDiff = requestDiffJson("multi.txt", /*staged=*/false);
    ASSERT_NE(beforeDiff.find("\"L2-changed\""), std::string::npos) << beforeDiff;
    ASSERT_NE(beforeDiff.find("\"L29-changed\""), std::string::npos) << beforeDiff;

    gbm_stage_hunk(session_, "multi.txt", /*hunkIndex=*/0);
    ASSERT_TRUE(waitForWorkingCopyOperationSucceeded());

    const std::string stagedDiff = requestDiffJson("multi.txt", /*staged=*/true);
    EXPECT_NE(stagedDiff.find("\"L2-changed\""), std::string::npos) << stagedDiff;
    EXPECT_EQ(stagedDiff.find("\"L29-changed\""), std::string::npos) << stagedDiff;

    const std::string unstagedDiff = requestDiffJson("multi.txt", /*staged=*/false);
    EXPECT_EQ(unstagedDiff.find("\"L2-changed\""), std::string::npos) << unstagedDiff;
    EXPECT_NE(unstagedDiff.find("\"L29-changed\""), std::string::npos) << unstagedDiff;
}

// A staged `git mv` diffed with only its new path is a whole-file add: git
// never sees the deleted half, so it cannot pair them. The old path joins the
// pathspec to make the rename visible.
TEST_F(WorkingCopyApiTest, StagedDiffOfAPureRenameIsARenameWithNoHunks) {
    std::ofstream(repo_ / "before.txt") << "one\ntwo\nthree\n";
    ASSERT_EQ(runGit({"add", "before.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Add before.txt"}), 0);
    ASSERT_EQ(runGit({"mv", "before.txt", "after.txt"}), 0);

    const std::string json = requestDiffJson("after.txt", /*staged=*/true, "before.txt");
    EXPECT_NE(json.find("\"oldPath\":\"before.txt\",\"newPath\":\"after.txt\",\"kind\":3"),
              std::string::npos)
        << json;
    EXPECT_NE(json.find("\"hunks\":[]"), std::string::npos) << json;
}

TEST_F(WorkingCopyApiTest, StagedDiffOfAnEditedRenameHoldsOnlyTheEdit) {
    std::ofstream(repo_ / "before.txt") << "one\ntwo\nthree\nfour\nfive\nsix\n";
    ASSERT_EQ(runGit({"add", "before.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Add before.txt"}), 0);
    ASSERT_EQ(runGit({"mv", "before.txt", "after.txt"}), 0);
    std::ofstream(repo_ / "after.txt") << "one\ntwo\nTHREE\nfour\nfive\nsix\n";
    ASSERT_EQ(runGit({"add", "after.txt"}), 0);

    const std::string json = requestDiffJson("after.txt", /*staged=*/true, "before.txt");
    EXPECT_NE(json.find("\"kind\":3"), std::string::npos) << json;
    EXPECT_NE(json.find("\"addedLines\":1,\"removedLines\":1"), std::string::npos) << json;
}

// Two pathspecs can answer with two files -- here a new `before.txt` was
// staged behind the rename's back -- and the reply must still describe the
// one path it was asked about, not whichever sorts first.
TEST_F(WorkingCopyApiTest, StagedRenameDiffRepliesWithOnlyTheRequestedPath) {
    std::ofstream(repo_ / "before.txt") << "one\ntwo\nthree\n";
    ASSERT_EQ(runGit({"add", "before.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Add before.txt"}), 0);
    ASSERT_EQ(runGit({"mv", "before.txt", "after.txt"}), 0);
    std::ofstream(repo_ / "before.txt") << "unrelated\n";
    ASSERT_EQ(runGit({"add", "before.txt"}), 0);

    const std::string json = requestDiffJson("after.txt", /*staged=*/true, "before.txt");
    EXPECT_NE(json.find("\"newPath\":\"after.txt\""), std::string::npos) << json;
    EXPECT_EQ(json.find("\"unrelated\""), std::string::npos) << json;
    EXPECT_EQ(json.find("\"newPath\":\"before.txt\""), std::string::npos) << json;
}

TEST_F(WorkingCopyApiTest, UnstageHunkReversesAFullyStagedSingleHunkFile) {
    std::ofstream(repo_ / "single.txt") << "a\nb\nc\n";
    ASSERT_EQ(runGit({"add", "single.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Add single.txt"}), 0);
    std::ofstream(repo_ / "single.txt") << "a\nb\nc\nd\n";

    gbm_stage_hunk(session_, "single.txt", /*hunkIndex=*/0);
    ASSERT_TRUE(waitForWorkingCopyOperationSucceeded());
    const std::string stagedDiff = requestDiffJson("single.txt", /*staged=*/true);
    ASSERT_NE(stagedDiff.find("\"d\""), std::string::npos) << stagedDiff;

    gbm_unstage_hunk(session_, "single.txt", /*oldPath=*/nullptr, /*hunkIndex=*/0);
    ASSERT_TRUE(waitForWorkingCopyOperationSucceeded());

    const std::string stagedAfter = requestDiffJson("single.txt", /*staged=*/true);
    EXPECT_EQ(stagedAfter.find("\"files\":[{"), std::string::npos) << stagedAfter;
    const std::string unstagedAfter = requestDiffJson("single.txt", /*staged=*/false);
    EXPECT_NE(unstagedAfter.find("\"d\""), std::string::npos) << unstagedAfter;
}

TEST_F(WorkingCopyApiTest, UnstageLinesOfAStagedRenameRevertsOnlyTheSelectedLines) {
    std::ofstream(repo_ / "before.txt") << "one\ntwo\nthree\nfour\nfive\nsix\n";
    ASSERT_EQ(runGit({"add", "before.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Add before.txt"}), 0);
    ASSERT_EQ(runGit({"mv", "before.txt", "after.txt"}), 0);
    std::ofstream(repo_ / "after.txt") << "one\ntwo\nTHREE\nFOUR\nfive\nsix\n";
    ASSERT_EQ(runGit({"add", "after.txt"}), 0);

    // Hunk 0: context one,two (0-1), -three,-four (2-3), +THREE,+FOUR (4-5),
    // context five,six (6-7). These are the indices the pane draws.
    const std::string before = requestDiffJson("after.txt", /*staged=*/true, "before.txt");
    ASSERT_NE(before.find("\"kind\":3"), std::string::npos) << before;
    ASSERT_NE(before.find("\"kind\":2,\"oldLine\":3,\"newLine\":0,\"text\":\"three\""),
              std::string::npos)
        << before;

    const int32_t lineIndices[] = {2, 4};  // three -> THREE only
    gbm_unstage_lines(session_, "after.txt", "before.txt", /*hunkIndex=*/0, lineIndices, 2);
    ASSERT_TRUE(waitForWorkingCopyOperationSucceeded());

    const GitCliResult staged = GitCli::capture(repo_, {"show", ":after.txt"});
    EXPECT_EQ(staged.out, "one\ntwo\nthree\nFOUR\nfive\nsix") << staged.out;
    const GitCliResult names = GitCli::capture(repo_, {"diff", "--cached", "-M", "--name-status"});
    EXPECT_EQ(names.out.rfind("R", 0), 0u) << names.out;
}

TEST_F(WorkingCopyApiTest, UnstageHunkOfAStagedRenameKeepsTheRenameStaged) {
    std::ofstream(repo_ / "before.txt") << "one\ntwo\nthree\nfour\nfive\nsix\n";
    ASSERT_EQ(runGit({"add", "before.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Add before.txt"}), 0);
    ASSERT_EQ(runGit({"mv", "before.txt", "after.txt"}), 0);
    std::ofstream(repo_ / "after.txt") << "one\ntwo\nTHREE\nFOUR\nfive\nsix\n";
    ASSERT_EQ(runGit({"add", "after.txt"}), 0);

    gbm_unstage_hunk(session_, "after.txt", "before.txt", /*hunkIndex=*/0);
    ASSERT_TRUE(waitForWorkingCopyOperationSucceeded());

    // The content edit leaves the index; the move does not.
    const GitCliResult staged = GitCli::capture(repo_, {"show", ":after.txt"});
    EXPECT_EQ(staged.out, "one\ntwo\nthree\nfour\nfive\nsix") << staged.out;
    const GitCliResult names = GitCli::capture(repo_, {"diff", "--cached", "-M", "--name-status"});
    EXPECT_EQ(names.out, "R100\tbefore.txt\tafter.txt") << names.out;
}

// The status said `a-old.txt -> z-new.txt`, but a new `a-old.txt` has been
// staged since, so the two-path rebuild answers with two files sorted by path
// -- the stale one first, which is the order these names were picked for. The
// unstage must not land on that file, and its index entry must survive.
TEST_F(WorkingCopyApiTest, UnstageOfAStaleRenameLeavesTheOtherPathAlone) {
    std::ofstream(repo_ / "a-old.txt") << "one\ntwo\nthree\nfour\nfive\nsix\n";
    ASSERT_EQ(runGit({"add", "a-old.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Add a-old.txt"}), 0);
    ASSERT_EQ(runGit({"mv", "a-old.txt", "z-new.txt"}), 0);
    std::ofstream(repo_ / "z-new.txt") << "one\ntwo\nTHREE\nFOUR\nfive\nsix\n";
    ASSERT_EQ(runGit({"add", "z-new.txt"}), 0);
    std::ofstream(repo_ / "a-old.txt") << "alpha\nbeta\n";
    ASSERT_EQ(runGit({"add", "a-old.txt"}), 0);

    // The whole hunk, not a line: reversing all of a-old.txt's hunk would
    // apply cleanly, so landing on the wrong file cannot hide behind a patch
    // that happens not to fit.
    gbm_unstage_hunk(session_, "z-new.txt", "a-old.txt", /*hunkIndex=*/0);
    ASSERT_TRUE(waitForWorkingCopyOperationFinished());

    const GitCliResult other = GitCli::capture(repo_, {"show", ":a-old.txt"});
    EXPECT_EQ(other.out, "alpha\nbeta") << other.out;
}

TEST_F(WorkingCopyApiTest, StageLinesStagesOnlyTheSelectedAddedLines) {
    std::string original;
    for (int i = 1; i <= 7; ++i) original += "l" + std::to_string(i) + "\n";
    std::ofstream(repo_ / "lines.txt") << original;
    ASSERT_EQ(runGit({"add", "lines.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Add lines.txt"}), 0);

    // Insert two new lines between l4 and l5. With the default 3-line
    // context, the resulting hunk is exactly: context l2,l3,l4 (indices
    // 0-2), added NEW1,NEW2 (indices 3-4), context l5,l6,l7 (indices 5-7).
    std::ofstream(repo_ / "lines.txt") << "l1\nl2\nl3\nl4\nNEW1\nNEW2\nl5\nl6\nl7\n";

    const int32_t lineIndices[] = {3};  // NEW1 only
    gbm_stage_lines(session_, "lines.txt", /*hunkIndex=*/0, lineIndices, 1);
    ASSERT_TRUE(waitForWorkingCopyOperationSucceeded());

    const std::string stagedDiff = requestDiffJson("lines.txt", /*staged=*/true);
    EXPECT_NE(stagedDiff.find("\"NEW1\""), std::string::npos) << stagedDiff;
    EXPECT_EQ(stagedDiff.find("\"NEW2\""), std::string::npos) << stagedDiff;

    // NEW1 is now part of the index, so the remaining unstaged diff (work
    // tree vs index) shows it as unchanged context rather than omitting it
    // entirely -- it still appears in the text, just not as an added line.
    // Only NEW2 remains a real addition, so the file-level added-line count
    // drops from 2 to 1.
    const std::string unstagedDiff = requestDiffJson("lines.txt", /*staged=*/false);
    EXPECT_NE(unstagedDiff.find("\"addedLines\":1"), std::string::npos) << unstagedDiff;
    EXPECT_NE(unstagedDiff.find("\"kind\":1,\"oldLine\":0,\"newLine\":6,\"text\":\"NEW2\""), std::string::npos) << unstagedDiff;
}

TEST_F(WorkingCopyApiTest, DiscardLinesRemovesOnlyTheSelectedLinesFromTheWorkTree) {
    std::string original;
    for (int i = 1; i <= 7; ++i) original += "l" + std::to_string(i) + "\n";
    std::ofstream(repo_ / "discard.txt") << original;
    ASSERT_EQ(runGit({"add", "discard.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Add discard.txt"}), 0);

    // Same hunk shape as StageLinesStagesOnlyTheSelectedAddedLines: context
    // l2,l3,l4 (indices 0-2), added NEW1,NEW2 (indices 3-4), context
    // l5,l6,l7 (indices 5-7).
    std::ofstream(repo_ / "discard.txt") << "l1\nl2\nl3\nl4\nNEW1\nNEW2\nl5\nl6\nl7\n";

    const int32_t lineIndices[] = {3};  // NEW1 only
    gbm_discard_lines(session_, "discard.txt", /*hunkIndex=*/0, lineIndices, 1);
    ASSERT_TRUE(waitForWorkingCopyOperationSucceeded());

    // Unlike gbm_unstage_lines, this touches the file on disk: NEW1 is gone
    // from the work tree entirely, NEW2 is untouched.
    std::ifstream in(repo_ / "discard.txt");
    const std::string onDisk((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    EXPECT_EQ(onDisk, "l1\nl2\nl3\nl4\nNEW2\nl5\nl6\nl7\n");

    // The index was never touched, so the remaining unstaged diff still has
    // NEW2 as its one and only added line.
    const std::string unstagedDiff = requestDiffJson("discard.txt", /*staged=*/false);
    EXPECT_NE(unstagedDiff.find("\"addedLines\":1"), std::string::npos) << unstagedDiff;
    EXPECT_NE(unstagedDiff.find("\"NEW2\""), std::string::npos) << unstagedDiff;
    EXPECT_EQ(unstagedDiff.find("\"NEW1\""), std::string::npos) << unstagedDiff;
}

TEST_F(WorkingCopyApiTest, DiscardLinesWithNoSelectionDiscardsTheWholeHunk) {
    std::ofstream(repo_ / "wholehunk.txt") << "a\nb\nc\n";
    ASSERT_EQ(runGit({"add", "wholehunk.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Add wholehunk.txt"}), 0);
    std::ofstream(repo_ / "wholehunk.txt") << "a\nb\nc\nd\n";

    gbm_discard_lines(session_, "wholehunk.txt", /*hunkIndex=*/0, nullptr, 0);
    ASSERT_TRUE(waitForWorkingCopyOperationSucceeded());

    std::ifstream in(repo_ / "wholehunk.txt");
    const std::string onDisk((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    EXPECT_EQ(onDisk, "a\nb\nc\n");
}

TEST_F(WorkingCopyApiTest, DiscardLinesFailsCleanlyWhenTheHunkIndexNoLongerExists) {
    std::ofstream(repo_ / "stale.txt") << "a\nb\nc\n";
    ASSERT_EQ(runGit({"add", "stale.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Add stale.txt"}), 0);
    std::ofstream(repo_ / "stale.txt") << "a\nb\nc\nd\n";

    const int32_t lineIndices[] = {0};
    gbm_discard_lines(session_, "stale.txt", /*hunkIndex=*/5, lineIndices, 1);
    ASSERT_TRUE(waitForWorkingCopyOperationFinished());

    const std::vector<std::string> outcomes = log_.payloadsOfType(GBM_EVENT_WORKING_COPY_OPERATION_FINISHED);
    ASSERT_FALSE(outcomes.empty());
    EXPECT_NE(outcomes.back().find("\"succeeded\":false"), std::string::npos) << outcomes.back();

    // The work tree must be exactly as it was -- a failed discard that had
    // already half-applied would be unrecoverable.
    std::ifstream in(repo_ / "stale.txt");
    const std::string onDisk((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    EXPECT_EQ(onDisk, "a\nb\nc\nd\n");
}

TEST_F(WorkingCopyApiTest, StageHunkFailsCleanlyWhenTheHunkIndexNoLongerExists) {
    std::ofstream(repo_ / "onehunk.txt") << "a\nb\nc\n";
    ASSERT_EQ(runGit({"add", "onehunk.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Add onehunk.txt"}), 0);
    std::ofstream(repo_ / "onehunk.txt") << "a\nb\nc\nd\n";

    gbm_stage_hunk(session_, "onehunk.txt", /*hunkIndex=*/5);
    ASSERT_TRUE(waitForWorkingCopyOperationFinished());

    const std::vector<std::string> outcomes = log_.payloadsOfType(GBM_EVENT_WORKING_COPY_OPERATION_FINISHED);
    ASSERT_FALSE(outcomes.empty());
    EXPECT_NE(outcomes.back().find("\"succeeded\":false"), std::string::npos) << outcomes.back();
}

// --- fix/refresh-ui-first-tiering C3: interactive reads jump the queue -----

TEST_F(WorkingCopyApiTest, DiffRequestJumpsAheadOfAlreadyQueuedReadWork) {
    expectRequestJumpsAheadOfQueuedWork(
        [this] {
            gbm_working_copy_diff(session_, "committed.txt", /*oldPath=*/nullptr, /*staged=*/0);
        },
        [](const auto& events) {
            for (const auto& [type, payload] : events) {
                if (type == GBM_EVENT_WORKING_COPY_DIFF_READY) return true;
            }
            return false;
        });
}

TEST_F(WorkingCopyApiTest, WorkingTreeContentRequestJumpsAheadOfAlreadyQueuedReadWork) {
    expectRequestJumpsAheadOfQueuedWork(
        [this] { gbm_request_working_tree_content(session_, "committed.txt"); },
        [](const auto& events) {
            for (const auto& [type, payload] : events) {
                if (type == GBM_EVENT_WORKING_TREE_CONTENT_READY) return true;
            }
            return false;
        });
}

// --- Full-file diff (feat/wc-full-file-view) --------------------------------

namespace {

bool hasFullDiffReply(const std::vector<std::pair<int32_t, std::string>>& events) {
    for (const auto& [type, payload] : events) {
        if (type == GBM_EVENT_WORKING_COPY_FULL_DIFF_READY) return true;
    }
    return false;
}

}  // namespace

// The reply echoes path and staged like GBM_EVENT_WORKING_COPY_DIFF_READY, and
// its diff is one hunk of the whole file: lines 1..50 edited at 5 and 45 are
// two hunks at -U3 and one `-1,50 +1,50` hunk here.
TEST_F(WorkingCopyApiTest, FullDiffIsOneHunkOfTheWholeFile) {
    {
        std::ofstream out(repo_ / "long.txt");
        for (int i = 1; i <= 50; ++i) out << i << "\n";
    }
    ASSERT_EQ(runGit({"add", "long.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "long"}), 0);
    {
        std::ofstream out(repo_ / "long.txt");
        for (int i = 1; i <= 50; ++i) {
            if (i == 5 || i == 45)
                out << "edited " << i << "\n";
            else
                out << i << "\n";
        }
    }
    ASSERT_EQ(runGit({"add", "long.txt"}), 0);

    gbm_working_copy_full_diff(session_, "long.txt", /*oldPath=*/nullptr, /*staged=*/1);
    ASSERT_TRUE(log_.waitFor(hasFullDiffReply));
    const std::vector<std::string> replies =
        log_.payloadsOfType(GBM_EVENT_WORKING_COPY_FULL_DIFF_READY);
    ASSERT_EQ(replies.size(), 1u);
    const std::string& json = replies[0];
    EXPECT_NE(json.find("\"path\":\"long.txt\""), std::string::npos) << json;
    EXPECT_NE(json.find("\"staged\":true"), std::string::npos) << json;
    EXPECT_NE(json.find("\"oldStart\":1,\"oldCount\":50"), std::string::npos) << json;
    EXPECT_EQ(json.find("\"oldCount\":", json.find("\"oldCount\":") + 1), std::string::npos)
        << "exactly one hunk: " << json;
    EXPECT_TRUE(log_.payloadsOfType(GBM_EVENT_WORKING_COPY_DIFF_READY).empty())
        << "the full diff answers on its own event, never the -U3 one";
}

// [CPP-interactive-reads-go-to-the-front]: the -U3 diff is the read the user is
// waiting on and takes postFront(); the full diff only fills rows around it and
// must not jump ahead of already-queued work.
TEST_F(WorkingCopyApiTest, FullDiffRequestWaitsBehindAlreadyQueuedReadWork) {
    expectRequestJumpsAheadOfQueuedWork(
        [this] {
            gbm_working_copy_full_diff(
                session_, "committed.txt", /*oldPath=*/nullptr, /*staged=*/0);
        },
        hasFullDiffReply,
        /*shouldJump=*/false);
}

TEST_F(WorkingCopyApiTest, RefreshingTheWorkingCopyAlsoRefreshesTheIndexStatCache) {
    std::ofstream(repo_ / "same.txt") << "same\n";
    ASSERT_EQ(runGit({"add", "same.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Add same"}), 0);
    makeStatDirty("same.txt", std::chrono::hours(1));
    ASSERT_TRUE(isStatDirty("same.txt"));

    gbm_working_copy_refresh(session_);

    EXPECT_TRUE(refreshUntilStatClean("same.txt"));
}

// A refresh whose index refresh could not be handed to the runner did not refresh
// anything, so it must not start the interval: the next refresh refreshes.
TEST_F(WorkingCopyApiTest, AnIndexRefreshThatCannotBeQueuedDoesNotStartTheInterval) {
    std::ofstream(repo_ / "same.txt") << "same\n";
    ASSERT_EQ(runGit({"add", "same.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Add same"}), 0);
    // Stale first: the refresh is handed off only when a read finds a stale path.
    makeStatDirty("same.txt", std::chrono::hours(1));
    gbm_test_fail_submit("Session::maybeRefreshIndex");
    gbm_working_copy_refresh(session_);
    // Lets the failed hand-off happen before the second read is posted, so the
    // second read cannot be the one the armed failure lands on.
    std::this_thread::sleep_for(std::chrono::milliseconds(500));
    ASSERT_TRUE(isStatDirty("same.txt")) << "the failed hand-off refreshed anyway";

    gbm_working_copy_refresh(session_);

    EXPECT_TRUE(refreshUntilStatClean("same.txt")) << "the failed hand-off started the interval";
}

TEST_F(WorkingCopyApiTest, TheIndexStatCacheIsRefreshedAtMostOnceInTheInterval) {
    std::ofstream(repo_ / "same.txt") << "same\n";
    ASSERT_EQ(runGit({"add", "same.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Add same"}), 0);
    // Dirty first, then refresh: refreshUntilStatClean only polls, so a refresh queued
    // before the file was aged could run first and leave nothing to clean it (#231).
    makeStatDirty("same.txt", std::chrono::hours(1));
    gbm_working_copy_refresh(session_);
    ASSERT_TRUE(refreshUntilStatClean("same.txt"));

    makeStatDirty("same.txt", std::chrono::hours(2));
    gbm_working_copy_refresh(session_);
    std::this_thread::sleep_for(std::chrono::milliseconds(500));

    EXPECT_TRUE(isStatDirty("same.txt")) << "the second refresh is inside the interval";
}

// What another git client does: VS Code or an IDE touches a file without changing
// it, after this session's last refresh. The next read finds it and refreshes once
// the short interval is over, instead of leaving every read to compare it by
// content until a fixed 30 s interval has passed.
TEST_F(WorkingCopyApiTest, AStatTouchedAfterTheLastRefreshIsCleanedByTheNextRead) {
    std::ofstream(repo_ / "same.txt") << "same\n";
    ASSERT_EQ(runGit({"add", "same.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Add same"}), 0);
    makeStatDirty("same.txt", std::chrono::hours(1));
    gbm_working_copy_refresh(session_);
    ASSERT_TRUE(refreshUntilStatClean("same.txt"));
    // A fixed wait, not kIndexRefreshMinInterval: what is pinned is that a few
    // seconds are enough, and a wait read off the constant would pass at any value.
    std::this_thread::sleep_for(std::chrono::milliseconds(2200));

    makeStatDirty("same.txt", std::chrono::hours(2));
    gbm_working_copy_refresh(session_);

    EXPECT_TRUE(refreshUntilStatClean("same.txt"));
}

// The refresh takes index.lock, which another git client may want at that moment;
// with nothing stale it has nothing to clean, so it must not run at all.
// A user write cancels a refresh still queued behind another operation. Nothing was
// refreshed, so the interval must not have started: the next read refreshes at
// once instead of finding the path stale and being turned away.
TEST_F(WorkingCopyApiTest, ACancelledIndexRefreshDoesNotStartTheInterval) {
    std::ofstream(repo_ / "same.txt") << "same\n";
    ASSERT_EQ(runGit({"add", "same.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Add same"}), 0);

    // A live lock holds the first stage in preflight's wait, so the refresh queues
    // behind it, and the second stage, a user write, cancels it there.
    const std::filesystem::path lock = repo_ / ".git" / "index.lock";
    std::ofstream(lock) << "";
    const char* paths[] = {"committed.txt"};
    gbm_stage_files(session_, paths, 1);
    makeStatDirty("same.txt", std::chrono::hours(1));
    std::size_t checksBefore = 0;
    log_.waitFor([&](const auto& events) {
        checksBefore = finishedStaleChecks(events);
        return true;
    });
    gbm_working_copy_refresh(session_);
    // The read is on the shared pool and may run late; a sleep cannot order it
    // before the second stage. Its stale check finishing is what the refresh's
    // hand-off follows, on the same thread.
    ASSERT_TRUE(log_.waitFor(
        [&](const auto& events) { return finishedStaleChecks(events) > checksBefore; }));
    std::this_thread::sleep_for(std::chrono::milliseconds(100));
    gbm_stage_files(session_, paths, 1);
    std::filesystem::remove(lock);
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        return std::count_if(events.begin(), events.end(), [](const auto& event) {
                   return event.first == GBM_EVENT_WORKING_COPY_OPERATION_FINISHED;
               }) >= 2;
    }));
    // No assertion that it is still stale here: each stage's own refresh may find it
    // first. What is pinned is that some read within the interval refreshes it.

    gbm_working_copy_refresh(session_);

    EXPECT_TRUE(refreshUntilStatClean("same.txt")) << "the cancelled refresh started the interval";
}

TEST_F(WorkingCopyApiTest, NothingStaleMeansNoIndexRefresh) {
    gbm_working_copy_refresh(session_);
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        return std::any_of(events.begin(), events.end(), [](const auto& event) {
            return event.first == GBM_EVENT_WORKING_COPY_STATUS_UPDATED;
        });
    }));
    // The stale check runs after the status is published; give it, and a refresh
    // it might wrongly queue, time to show up in the log.
    std::this_thread::sleep_for(std::chrono::milliseconds(1000));

    for (const std::string& payload : log_.payloadsOfType(GBM_EVENT_OPERATION_LOG_RECORD)) {
        EXPECT_EQ(payload.find("update-index"), std::string::npos) << payload;
    }
}

TEST_F(WorkingCopyApiTest, TheIndexRefreshOnAnUnmergedIndexIsNotLoggedAsAnError) {
    // A stash pop conflict: unmerged entries with no MERGE_HEAD, so no sequencer
    // state stops the refresh, and update-index answers 1.
    ASSERT_EQ(runGit({"stash", "push", "--quiet"}), 0);
    std::ofstream(repo_ / "committed.txt") << "other\n";
    std::ofstream(repo_ / "same.txt") << "same\n";
    ASSERT_EQ(runGit({"add", "same.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-am", "Conflicting change"}), 0);
    ASSERT_NE(runGit({"stash", "pop", "--quiet"}), 0);
    // The conflicted path alone is no reason to refresh (statOnlyStalePaths), so
    // the refresh needs a stale path beside it.
    makeStatDirty("same.txt", std::chrono::hours(1));

    gbm_working_copy_refresh(session_);

    const auto isRefreshResult = [](const std::string& payload) {
        return payload.find("update-index") != std::string::npos &&
               payload.find("\"exitCode\":1") != std::string::npos;
    };
    ASSERT_TRUE(log_.waitFor([&](const auto& events) {
        return std::any_of(events.begin(), events.end(), [&](const auto& event) {
            return event.first == GBM_EVENT_OPERATION_LOG_RECORD && isRefreshResult(event.second);
        });
    }));
    for (const std::string& payload : log_.payloadsOfType(GBM_EVENT_OPERATION_LOG_RECORD)) {
        if (isRefreshResult(payload)) {
            EXPECT_NE(payload.find("\"benignExit\":true"), std::string::npos) << payload;
        }
    }
}

TEST_F(WorkingCopyApiTest, ClosingDoesNotWaitOutALiveLockForEachQueuedOperation) {
    std::ofstream(repo_ / ".git" / "index.lock") << "";
    const char* paths[] = {"committed.txt"};
    gbm_stage_files(session_, paths, 1);
    gbm_stage_files(session_, paths, 1);
    gbm_stage_files(session_, paths, 1);

    const auto start = std::chrono::steady_clock::now();
    gbm_session_close(session_);
    session_ = nullptr;

    EXPECT_LT(std::chrono::steady_clock::now() - start, std::chrono::seconds(3))
        << "each queued operation would otherwise wait the whole 2 s limit";
}

}  // namespace
}  // namespace gbm::capi
