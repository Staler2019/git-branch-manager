// Integration tests for the M6 Compare slice of the extern "C" surface
// (gbm_capi.h): gbm_request_compare_refs()/gbm_request_compare_file_diff()
// against a real local repository. Same EventLog harness as RemoteApiTest.cpp
// -- these are read-only queries, so no bare remote/filesystem transport is
// needed, just two branches in one repo.
#include "capi/gbm_capi.h"
#include "core/git/GitExecutable.h"
#include "support/GitCli.h"

#include <chrono>
#include <condition_variable>
#include <filesystem>
#include <fstream>
#include <functional>
#include <gtest/gtest.h>
#include <mutex>
#include <string>
#include <vector>

namespace gbm::capi {
namespace {

using ::gbm::testing::GitCli;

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

    std::string lastPayloadOfType(int32_t type) {
        std::lock_guard<std::mutex> lock(mutex);
        std::string last;
        for (const auto& [eventType, payload] : events) {
            if (eventType == type) last = payload;
        }
        return last;
    }
};

bool anyEventOfType(const std::vector<std::pair<int32_t, std::string>>& events, int32_t type) {
    for (const auto& [eventType, payload] : events) {
        if (eventType == type) return true;
    }
    return false;
}

void logCallback(GbmSessionHandle, int32_t eventType, const uint8_t* payload, int32_t payloadLen, void* userData) {
    auto* log = static_cast<EventLog*>(userData);
    std::string body;
    if (payload != nullptr) {
        body.assign(reinterpret_cast<const char*>(payload), static_cast<std::size_t>(payloadLen));
        gbm_free_event_payload(payload);
    }
    log->add(eventType, std::move(body));
}

class CompareApiTest : public ::testing::Test {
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
        repo_ = std::filesystem::temp_directory_path() / ("gbm-capi-compare-" + std::string(info->name()));
        std::filesystem::remove_all(repo_);
        std::filesystem::create_directories(repo_);

        ASSERT_EQ(runGit({"init", "--quiet", "--initial-branch=main"}), 0);
        ASSERT_EQ(runGit({"config", "user.email", "test@example.invalid"}), 0);
        ASSERT_EQ(runGit({"config", "user.name", "Test"}), 0);
        ASSERT_EQ(runGit({"config", "commit.gpgsign", "false"}), 0);

        std::ofstream(repo_ / "shared.txt") << "base\n";
        ASSERT_EQ(runGit({"add", "shared.txt"}), 0);
        ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Base commit"}), 0);

        ASSERT_EQ(runGit({"branch", "feature"}), 0);
        ASSERT_EQ(runGit({"checkout", "--quiet", "feature"}), 0);
        std::ofstream(repo_ / "shared.txt") << "feature change\n";
        ASSERT_EQ(runGit({"commit", "--quiet", "-a", "-m", "Feature commit"}), 0);

        ASSERT_EQ(runGit({"checkout", "--quiet", "main"}), 0);
        std::ofstream(repo_ / "main-only.txt") << "main change\n";
        ASSERT_EQ(runGit({"add", "main-only.txt"}), 0);
        ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Main commit"}), 0);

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

    std::string oidOf(const std::string& revision) {
        return GitCli::capture(repo_, {"rev-parse", revision}).firstLine();
    }

    std::filesystem::path repo_;
    GbmSessionHandle session_ = nullptr;
    EventLog log_;
};

TEST_F(CompareApiTest, CompareRefsReportsMergeBaseRightOnlyCommitsAndFiles) {
    gbm_request_compare_refs(session_, "main", "feature", /*threeDot=*/1);
    ASSERT_TRUE(log_.waitFor([](const auto& events) { return anyEventOfType(events, GBM_EVENT_COMPARE_READY); }));

    const std::string payload = log_.lastPayloadOfType(GBM_EVENT_COMPARE_READY);
    EXPECT_NE(payload.find("\"left\":\"main\""), std::string::npos) << payload;
    EXPECT_NE(payload.find("\"right\":\"feature\""), std::string::npos) << payload;
    EXPECT_NE(payload.find("\"threeDot\":true"), std::string::npos) << payload;
    // A real merge base was found (both branches share the base commit).
    EXPECT_EQ(payload.find("\"mergeBase\":\"\""), std::string::npos) << payload;
    // Both sides have a commit unique to them, but the list is `main..feature`
    // only: "Feature commit" is what the right side would bring, "Main commit"
    // is the left's own and stays out (user ruling, 「不會包含我這邊多出來的
    // commit」). The wire carries oids; rows read their text from the shared
    // commit-meta cache.
    EXPECT_NE(payload.find("\"commits\":[\"" + oidOf("feature") + "\"]"), std::string::npos)
        << payload;
    EXPECT_EQ(payload.find(oidOf("main")), std::string::npos) << payload;
    // The files list, unlike commits, is one-directional by design: `git
    // diff main...feature` (three-dot) diffs the merge-base against
    // feature's tip only, the same semantics GitHub's PR-diff view uses --
    // it shows what feature changed, not what main changed after the
    // branch point. So "shared.txt" (changed on feature) appears here, but
    // "main-only.txt" (added only by "Main commit", which is main's own
    // history, not feature's) correctly does not.
    EXPECT_NE(payload.find("\"newPath\":\"shared.txt\""), std::string::npos) << payload;
    EXPECT_EQ(payload.find("main-only.txt"), std::string::npos) << payload;
}

TEST_F(CompareApiTest, CompareFileDiffReportsTheDiffForOneFile) {
    gbm_request_compare_file_diff(
        session_, "main", "feature", /*threeDot=*/1, "shared.txt", /*oldPath=*/nullptr);
    ASSERT_TRUE(log_.waitFor(
        [](const auto& events) { return anyEventOfType(events, GBM_EVENT_COMPARE_FILE_DIFF_READY); }));

    const std::string payload = log_.lastPayloadOfType(GBM_EVENT_COMPARE_FILE_DIFF_READY);
    EXPECT_NE(payload.find("\"path\":\"shared.txt\""), std::string::npos) << payload;
    EXPECT_NE(payload.find("feature change"), std::string::npos) << payload;
}

// With `diff.renames` off -- a user's own config -- the file list still pairs
// the rename (it passes -M), so the file diff has to as well, or the list says
// R and the pane draws a whole-file add.
TEST_F(CompareApiTest, CompareFileDiffOfARenameIsARenameEvenWithDiffRenamesOff) {
    ASSERT_EQ(runGit({"config", "diff.renames", "false"}), 0);
    ASSERT_EQ(runGit({"checkout", "--quiet", "-b", "mover", "main"}), 0);
    ASSERT_EQ(runGit({"mv", "shared.txt", "moved.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Move shared.txt"}), 0);
    ASSERT_EQ(runGit({"checkout", "--quiet", "main"}), 0);

    gbm_request_compare_file_diff(
        session_, "main", "mover", /*threeDot=*/1, "moved.txt", "shared.txt");
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        return anyEventOfType(events, GBM_EVENT_COMPARE_FILE_DIFF_READY);
    }));

    const std::string payload = log_.lastPayloadOfType(GBM_EVENT_COMPARE_FILE_DIFF_READY);
    EXPECT_NE(payload.find("\"oldPath\":\"shared.txt\",\"newPath\":\"moved.txt\",\"kind\":3"),
              std::string::npos)
        << payload;
    EXPECT_NE(payload.find("\"hunks\":[]"), std::string::npos) << payload;
}

// The full-file view's read (gbm_request_compare_file_full_diff) over the
// default three-dot range: one hunk that is the whole file, on its own event.
// Plan S3-dv's unverified fact -- -U2147483647 on `A...B` -- is this test.
TEST_F(CompareApiTest, CompareFileFullDiffIsOneHunkOfTheWholeFileOnItsOwnEvent) {
    ASSERT_EQ(runGit({"checkout", "--quiet", "-b", "long-base", "main"}), 0);
    {
        std::ofstream out(repo_ / "long.txt");
        for (int i = 1; i <= 50; ++i) out << i << "\n";
    }
    ASSERT_EQ(runGit({"add", "long.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "long"}), 0);
    ASSERT_EQ(runGit({"checkout", "--quiet", "-b", "long-edit"}), 0);
    {
        std::ofstream out(repo_ / "long.txt");
        for (int i = 1; i <= 50; ++i) {
            if (i == 5 || i == 45)
                out << "edited " << i << "\n";
            else
                out << i << "\n";
        }
    }
    ASSERT_EQ(runGit({"commit", "--quiet", "-am", "edit"}), 0);
    ASSERT_EQ(runGit({"checkout", "--quiet", "main"}), 0);

    gbm_request_compare_file_full_diff(
        session_, "long-base", "long-edit", /*threeDot=*/1, "long.txt", /*oldPath=*/nullptr);
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        return anyEventOfType(events, GBM_EVENT_COMPARE_FILE_FULL_DIFF_READY);
    }));

    const std::string json = log_.lastPayloadOfType(GBM_EVENT_COMPARE_FILE_FULL_DIFF_READY);
    EXPECT_NE(json.find("\"left\":\"long-base\""), std::string::npos) << json;
    EXPECT_NE(json.find("\"threeDot\":true"), std::string::npos) << json;
    EXPECT_NE(json.find("\"path\":\"long.txt\""), std::string::npos) << json;
    EXPECT_NE(json.find("\"oldStart\":1,\"oldCount\":50"), std::string::npos) << json;
    EXPECT_EQ(json.find("\"oldCount\":", json.find("\"oldCount\":") + 1), std::string::npos)
        << "exactly one hunk: " << json;
    EXPECT_TRUE(log_.lastPayloadOfType(GBM_EVENT_COMPARE_FILE_DIFF_READY).empty())
        << "the full diff answers on its own event, never the -U3 one";
}

// [GIT-rename-pathspec-needs-both-paths], for the full read as for the -U3 one.
TEST_F(CompareApiTest, CompareFileFullDiffOfARenameIsARename) {
    ASSERT_EQ(runGit({"checkout", "--quiet", "-b", "mover", "main"}), 0);
    ASSERT_EQ(runGit({"mv", "shared.txt", "moved.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Move shared.txt"}), 0);
    ASSERT_EQ(runGit({"checkout", "--quiet", "main"}), 0);

    gbm_request_compare_file_full_diff(
        session_, "main", "mover", /*threeDot=*/1, "moved.txt", "shared.txt");
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        return anyEventOfType(events, GBM_EVENT_COMPARE_FILE_FULL_DIFF_READY);
    }));

    const std::string payload = log_.lastPayloadOfType(GBM_EVENT_COMPARE_FILE_FULL_DIFF_READY);
    EXPECT_NE(payload.find("\"oldPath\":\"shared.txt\",\"newPath\":\"moved.txt\",\"kind\":3"),
              std::string::npos)
        << payload;
}

// The range both moved shared.txt and added a new shared.txt: two files
// answer the two-path pathspec, and the reply holds only the requested one.
TEST_F(CompareApiTest, CompareFileDiffRepliesWithOnlyTheRequestedPath) {
    ASSERT_EQ(runGit({"checkout", "--quiet", "-b", "mover", "main"}), 0);
    ASSERT_EQ(runGit({"mv", "shared.txt", "moved.txt"}), 0);
    std::ofstream(repo_ / "shared.txt") << "unrelated\n";
    ASSERT_EQ(runGit({"add", "shared.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "Move and replace"}), 0);
    ASSERT_EQ(runGit({"checkout", "--quiet", "main"}), 0);

    gbm_request_compare_file_diff(
        session_, "main", "mover", /*threeDot=*/1, "moved.txt", "shared.txt");
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        return anyEventOfType(events, GBM_EVENT_COMPARE_FILE_DIFF_READY);
    }));

    const std::string payload = log_.lastPayloadOfType(GBM_EVENT_COMPARE_FILE_DIFF_READY);
    EXPECT_NE(payload.find("\"newPath\":\"moved.txt\""), std::string::npos) << payload;
    EXPECT_EQ(payload.find("\"unrelated\""), std::string::npos) << payload;
}

// Compare-with-Working-Copy's per-file full read
// (gbm_request_compare_with_working_copy_file_full_diff, plan S3-dv commit 3):
// one file against the live work tree, one hunk, on its own event.
TEST_F(CompareApiTest, CompareWithWorkingCopyFileFullDiffIsOneHunkOfTheWholeFile) {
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
    // A second changed file the whole-tree diff would also report.
    std::ofstream(repo_ / "main-only.txt") << "uncommitted\n";

    gbm_request_compare_with_working_copy_file_full_diff(
        session_, "main", "long.txt", /*oldPath=*/nullptr);
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        return anyEventOfType(events, GBM_EVENT_COMPARE_WORKING_COPY_FILE_FULL_DIFF_READY);
    }));

    const std::string json =
        log_.lastPayloadOfType(GBM_EVENT_COMPARE_WORKING_COPY_FILE_FULL_DIFF_READY);
    EXPECT_NE(json.find("\"ref\":\"main\""), std::string::npos) << json;
    EXPECT_NE(json.find("\"path\":\"long.txt\""), std::string::npos) << json;
    EXPECT_NE(json.find("\"oldStart\":1,\"oldCount\":50"), std::string::npos) << json;
    EXPECT_EQ(json.find("\"oldCount\":", json.find("\"oldCount\":") + 1), std::string::npos)
        << "exactly one hunk: " << json;
    EXPECT_EQ(json.find("main-only.txt"), std::string::npos) << "only the asked file: " << json;
    EXPECT_TRUE(log_.lastPayloadOfType(GBM_EVENT_COMPARE_WITH_WORKING_COPY_READY).empty())
        << "the full diff answers on its own event";
}

// A staged `git mv` plus an edit, asked with its old path: git pairs the two
// halves against the work tree (probed on git 2.56.1 before this was written).
TEST_F(CompareApiTest, CompareWithWorkingCopyFileFullDiffOfAStagedRenameIsARename) {
    {
        std::ofstream out(repo_ / "long.txt");
        for (int i = 1; i <= 50; ++i) out << i << "\n";
    }
    ASSERT_EQ(runGit({"add", "long.txt"}), 0);
    ASSERT_EQ(runGit({"commit", "--quiet", "-m", "long"}), 0);
    ASSERT_EQ(runGit({"mv", "long.txt", "moved.txt"}), 0);
    {
        std::ofstream out(repo_ / "moved.txt");
        for (int i = 1; i <= 50; ++i) out << (i == 25 ? "edited" : std::to_string(i)) << "\n";
    }

    gbm_request_compare_with_working_copy_file_full_diff(session_, "main", "moved.txt", "long.txt");
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        return anyEventOfType(events, GBM_EVENT_COMPARE_WORKING_COPY_FILE_FULL_DIFF_READY);
    }));

    const std::string json =
        log_.lastPayloadOfType(GBM_EVENT_COMPARE_WORKING_COPY_FILE_FULL_DIFF_READY);
    EXPECT_NE(json.find("\"oldPath\":\"long.txt\",\"newPath\":\"moved.txt\",\"kind\":3"),
              std::string::npos)
        << json;
    EXPECT_NE(json.find("\"oldStart\":1,\"oldCount\":50"), std::string::npos) << json;
}

// A compare git refuses is answered on COMPARE_READY under its own refs, never on the
// session-wide ERROR_OCCURRED, which matches no Compare tab and left it spinning
// (read-failure-states-spec.html, C1).
TEST_F(CompareApiTest, AFailedCompareRepliesUnderItsRefsAndNotOnTheErrorEvent) {
    EXPECT_EQ(gbm_request_compare_refs(session_, "main", "", /*threeDot=*/1), 1);
    ASSERT_TRUE(log_.waitFor([](const auto& events) { return anyEventOfType(events, GBM_EVENT_COMPARE_READY); }));

    const std::string payload = log_.lastPayloadOfType(GBM_EVENT_COMPARE_READY);
    EXPECT_NE(payload.find("\"left\":\"main\",\"right\":\"\",\"threeDot\":true"), std::string::npos)
        << payload;
    EXPECT_NE(payload.find("\"error\":{"), std::string::npos) << payload;
    EXPECT_EQ(payload.find("\"commits\""), std::string::npos) << payload;
    EXPECT_EQ(log_.lastPayloadOfType(GBM_EVENT_ERROR_OCCURRED), "");
}

TEST_F(CompareApiTest, ASuccessfulCompareCarriesANullError) {
    gbm_request_compare_refs(session_, "main", "feature", /*threeDot=*/1);
    ASSERT_TRUE(log_.waitFor([](const auto& events) { return anyEventOfType(events, GBM_EVENT_COMPARE_READY); }));

    const std::string payload = log_.lastPayloadOfType(GBM_EVENT_COMPARE_READY);
    EXPECT_NE(payload.find("\"error\":null"), std::string::npos) << payload;
    EXPECT_NE(payload.find("\"commits\":[\"" + oidOf("feature") + "\"]"), std::string::npos)
        << payload;
}

// One file's diff (and its full-file twin) that git refuses answers on its own event under the
// refs and path it was asked for, with `"diff":null` -- C2 draws the failure in the diff pane and
// keeps the commits and files (read-failure-states-spec.html §2b).
TEST_F(CompareApiTest, AFailedFileDiffRepliesUnderItsKeyAndNotOnTheErrorEvent) {
    EXPECT_EQ(gbm_request_compare_file_diff(session_, "nope", "feature", 1, "shared.txt", ""), 1);
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        return anyEventOfType(events, GBM_EVENT_COMPARE_FILE_DIFF_READY);
    }));

    const std::string payload = log_.lastPayloadOfType(GBM_EVENT_COMPARE_FILE_DIFF_READY);
    EXPECT_NE(payload.find("\"left\":\"nope\",\"right\":\"feature\",\"threeDot\":true,\"path\":\"shared.txt\""),
              std::string::npos)
        << payload;
    EXPECT_NE(payload.find("\"diff\":null"), std::string::npos) << payload;
    EXPECT_NE(payload.find("\"error\":{"), std::string::npos) << payload;
    EXPECT_EQ(log_.lastPayloadOfType(GBM_EVENT_ERROR_OCCURRED), "");
}

TEST_F(CompareApiTest, AFailedFullFileDiffRepliesUnderItsKeyAndNotOnTheErrorEvent) {
    EXPECT_EQ(gbm_request_compare_file_full_diff(session_, "nope", "feature", 1, "shared.txt", ""), 1);
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        return anyEventOfType(events, GBM_EVENT_COMPARE_FILE_FULL_DIFF_READY);
    }));

    const std::string payload = log_.lastPayloadOfType(GBM_EVENT_COMPARE_FILE_FULL_DIFF_READY);
    EXPECT_NE(payload.find("\"path\":\"shared.txt\""), std::string::npos) << payload;
    EXPECT_NE(payload.find("\"diff\":null"), std::string::npos) << payload;
    EXPECT_NE(payload.find("\"error\":{"), std::string::npos) << payload;
    EXPECT_EQ(log_.lastPayloadOfType(GBM_EVENT_ERROR_OCCURRED), "");
}

TEST_F(CompareApiTest, ASuccessfulFileDiffCarriesANullError) {
    gbm_request_compare_file_diff(session_, "main", "feature", 1, "shared.txt", "");
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        return anyEventOfType(events, GBM_EVENT_COMPARE_FILE_DIFF_READY);
    }));

    const std::string payload = log_.lastPayloadOfType(GBM_EVENT_COMPARE_FILE_DIFF_READY);
    EXPECT_NE(payload.find("\"diff\":{"), std::string::npos) << payload;
    EXPECT_NE(payload.find("\"error\":null"), std::string::npos) << payload;
}

// The full-file read against Working Copy answers its failure under the ref and path it was asked
// for, with `"diff":null`, so the pane keeps its -U3 excerpt under a C2 banner.
TEST_F(CompareApiTest, AFailedWorkingCopyFullFileDiffRepliesUnderItsKeyAndNotOnTheErrorEvent) {
    EXPECT_EQ(gbm_request_compare_with_working_copy_file_full_diff(
                  session_, "does-not-exist-anywhere", "shared.txt", ""),
              1);
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        return anyEventOfType(events, GBM_EVENT_COMPARE_WORKING_COPY_FILE_FULL_DIFF_READY);
    }));

    const std::string payload =
        log_.lastPayloadOfType(GBM_EVENT_COMPARE_WORKING_COPY_FILE_FULL_DIFF_READY);
    EXPECT_NE(payload.find("\"ref\":\"does-not-exist-anywhere\",\"path\":\"shared.txt\""),
              std::string::npos)
        << payload;
    EXPECT_NE(payload.find("\"diff\":null"), std::string::npos) << payload;
    EXPECT_NE(payload.find("\"error\":{"), std::string::npos) << payload;
    EXPECT_EQ(log_.lastPayloadOfType(GBM_EVENT_ERROR_OCCURRED), "");
}

TEST_F(CompareApiTest, ASuccessfulWorkingCopyFullFileDiffCarriesANullError) {
    gbm_request_compare_with_working_copy_file_full_diff(session_, "main", "shared.txt", "");
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        return anyEventOfType(events, GBM_EVENT_COMPARE_WORKING_COPY_FILE_FULL_DIFF_READY);
    }));

    const std::string payload =
        log_.lastPayloadOfType(GBM_EVENT_COMPARE_WORKING_COPY_FILE_FULL_DIFF_READY);
    EXPECT_NE(payload.find("\"diff\":{"), std::string::npos) << payload;
    EXPECT_NE(payload.find("\"error\":null"), std::string::npos) << payload;
}

// SetUp() leaves the work tree checked out on "main", with shared.txt
// containing "base\n" and no uncommitted changes yet -- these two tests each
// dirty it themselves so the two-side diff has something to report.

TEST_F(CompareApiTest, CompareWithWorkingCopyReportsTheDiffAgainstTheLiveWorkTree) {
    std::ofstream(repo_ / "shared.txt") << "uncommitted change\n";

    gbm_request_compare_with_working_copy(session_, "main");
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        return anyEventOfType(events, GBM_EVENT_COMPARE_WITH_WORKING_COPY_READY);
    }));

    const std::string payload = log_.lastPayloadOfType(GBM_EVENT_COMPARE_WITH_WORKING_COPY_READY);
    EXPECT_NE(payload.find("\"ref\":\"main\""), std::string::npos) << payload;
    EXPECT_NE(payload.find("uncommitted change"), std::string::npos) << payload;
}

TEST_F(CompareApiTest, CompareWithWorkingCopyCarriesTheCommitsHeadHasSinceTheRef) {
    // HEAD is main. `feature..HEAD` is "Main commit" alone; the reverse range
    // would be "Feature commit".
    gbm_request_compare_with_working_copy(session_, "feature");
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        return anyEventOfType(events, GBM_EVENT_COMPARE_WITH_WORKING_COPY_READY);
    }));

    const std::string payload = log_.lastPayloadOfType(GBM_EVENT_COMPARE_WITH_WORKING_COPY_READY);
    EXPECT_NE(payload.find("\"commits\":[\"" + oidOf("main") + "\"]"), std::string::npos)
        << payload;
}

TEST_F(CompareApiTest, CompareWithWorkingCopyOnAnUnbornHeadHasNoCommits) {
    // An orphan checkout leaves HEAD unborn while `main` still resolves, so
    // the read gets past resolving the ref and meets the missing HEAD.
    ASSERT_EQ(runGit({"checkout", "--quiet", "--orphan", "fresh"}), 0);

    gbm_request_compare_with_working_copy(session_, "main");
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        return anyEventOfType(events, GBM_EVENT_COMPARE_WITH_WORKING_COPY_READY) ||
               anyEventOfType(events, GBM_EVENT_ERROR_OCCURRED);
    }));

    const std::string payload = log_.lastPayloadOfType(GBM_EVENT_COMPARE_WITH_WORKING_COPY_READY);
    EXPECT_NE(payload.find("\"commits\":[]"), std::string::npos) << payload;
}

// Same as AFailedCompareRepliesUnderItsRefsAndNotOnTheErrorEvent, against Working Copy: the
// reply names its ref so the tab that asked can tell it is its own failure.
TEST_F(CompareApiTest, AFailedCompareWithWorkingCopyRepliesUnderItsRefAndNotOnTheErrorEvent) {
    EXPECT_EQ(gbm_request_compare_with_working_copy(session_, "does-not-exist-anywhere"), 1);
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        return anyEventOfType(events, GBM_EVENT_COMPARE_WITH_WORKING_COPY_READY);
    }));

    const std::string payload = log_.lastPayloadOfType(GBM_EVENT_COMPARE_WITH_WORKING_COPY_READY);
    EXPECT_NE(payload.find("\"ref\":\"does-not-exist-anywhere\""), std::string::npos) << payload;
    EXPECT_NE(payload.find("\"error\":{"), std::string::npos) << payload;
    EXPECT_EQ(payload.find("\"diff\""), std::string::npos) << payload;
    EXPECT_EQ(log_.lastPayloadOfType(GBM_EVENT_ERROR_OCCURRED), "");
}

TEST_F(CompareApiTest, ASuccessfulCompareWithWorkingCopyCarriesANullError) {
    gbm_request_compare_with_working_copy(session_, "main");
    ASSERT_TRUE(log_.waitFor([](const auto& events) {
        return anyEventOfType(events, GBM_EVENT_COMPARE_WITH_WORKING_COPY_READY);
    }));

    const std::string payload = log_.lastPayloadOfType(GBM_EVENT_COMPARE_WITH_WORKING_COPY_READY);
    EXPECT_NE(payload.find("\"error\":null"), std::string::npos) << payload;
    EXPECT_NE(payload.find("\"diff\":{"), std::string::npos) << payload;
}

}  // namespace
}  // namespace gbm::capi
