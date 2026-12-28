---
paths:
  - "src/**"
  - "tests/**"
  - "CMakeLists.txt"
---

# C++ core

Pin prefix `CPP-`. Format: [README.md](../../docs/rules/README.md).
Process, deadline, pipe and crash-filter pins: [fn-cpp-process.md](fn-cpp-process.md).

## [CPP-run-not-byte-exact] `IProcessRunner::run()` is not byte-exact

- **Rule**: it reassembles stdout from the line splitter, dropping the final separator and stripping `\r` before every `\n`; a text blob comes back one byte short, a binary blob is corrupted.
- **Do**: for verbatim bytes use `CatFileBatch`, which reads exactly the count `cat-file --batch`'s header declares.

## [CPP-read-pool-tasks-need-live-token] A `sharedReadPool()` read posted from `Session` carries `readCancel_.token()`, never `CancellationToken{}`

- **Rule**: a default token has a null `state_`, so `onCancel()` is a no-op and that read can never be cancelled; `~Session()`'s `cancelQueuedAndDrain()` then waits out whatever a worker is running.
- **Do**: pass `readCancel_.token()` (`Session.h`, doc on `readCancel_`); a read posted by another owner needs its own source.
- **Note**: known residual — the pool is shared by every open session and `closeAll()` closes them one at a time, so A's drain can still wait on B's un-cancelled read; a two-phase shutdown would close it, not built.
- **Evidence**: [ledger: 關閉 app 時的 SIGSEGV](../../docs/ledger/2026-09-20-fix-quit-crash-session-shutdown.md)

## [CPP-interactive-reads-go-to-the-front] A read the user is waiting on takes `postFront()`; a sweep member takes `post()`

- **Rule**: `ThreadPool` is a FIFO deque; `refreshWorkingCopy()`/`dispatchRefresh()` stay on `post()` on purpose, or "interactive" stops meaning anything.
- **Do**: `postFront()` cannot preempt running work, so `refreshRepoStatus()`'s tier 2 is also deferred (`Timer(Duration.zero)`, `repo_session_repository.dart`); neither technique substitutes for the other. Never assert the relative order of two `postFront()`'d replies; each merges under its own key.
- **Evidence**: [ledger: fix/refresh-ui-first-tiering](../../docs/ledger/2026-09-17-fix-refresh-ui-first-tiering.md)

## [CPP-exception-text-reaches-the-screen] A thrown exception's `what()` reaches every open repository's Log

- **Rule**: `reportCurrentException` sends the summary to the Log of the window and of every open repository, and the full description to a file a bug report attaches. A filesystem error is reduced to type and code on screen; every other `what()` is shown as it is, behind only `redactUrlCredentials`, whose known gaps are in the ledger.
- **Consequence**: safe today because `src/` has no data-bearing `throw` (only the standard library throws, and the one in `NativeError.cpp` is test-only). The first `throw` carrying a path, URL or file content makes that text visible across repositories.
- **Do**: put no user data in a `what()` or in `where`; `where` is a function name or a type name, never `describe()`. A sink runs under a lock, so it must not report.
- **Evidence**: [ledger: feat/native-error-channel](../../docs/ledger/2026-11-05-feat-native-error-channel.md)

## [CPP-read-throw-still-replies] A read reaches `sharedReadPool()` only through `postRead`, and its `onFailure` sends what its ordinary failure sends

- **Rule**: the pool's own catch only logs, so a read that throws never answers and Dart waits on it for good; `postRead` (`Session.cpp`) logs as before and then calls `onFailure`. `scripts/check-read-pool-posts.py` (`cq.yml`) rejects any other use of the pool but a drain.
- **Do**: `onFailure` emits exactly what the read's non-throwing failure path emits — `errorReply()` for `ERROR_OCCURRED`, or the read's own reply built by the same payload function (requestId, destPath, source, path). A Dart reader that matches on `argv` needs it set by hand (`requestRemotePrunePreview`); a guard the body needs on every path goes in `onAlways`, since an injected throw fires before the body.
- **Do**: test with `gbm_test_fail_read("Session::<method>")`, which fails only the next read posted under that name, so a session's own reads cannot use it up.
- **Evidence**: [ledger: feat/stuck-waits](../../docs/ledger/2026-11-09-feat-stuck-waits.md)
