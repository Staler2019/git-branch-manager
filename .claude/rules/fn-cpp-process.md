---
paths:
  - "src/core/git/ProcessRunner.*"
  - "src/core/git/GitCommand.*"
  - "src/core/base/PosixPipe.*"
  - "src/core/base/WinHandleList.*"
  - "src/core/base/CrashFilter.*"
  - "tests/support/ProcessTempDir.*"
  - "tests/capi/CrashFilterApiTest.cpp"
  - "tests/fixtures/hang_forever.cpp"
---

# C++ core: process, deadlines and the crash filter

Pin prefix `CPP-`. Format: [README.md](../../docs/rules/README.md). The other C++ pins: [fn-cpp-core.md](fn-cpp-core.md).

## [CPP-windows-terminate-hangs-join] Windows 的 pump／terminate 只有 Windows CI 測得到，POSIX 那半邊不要為了對稱去改

- **Rule**: POSIX 是單一 `poll()` 迴圈、沒有執行緒要 join，`terminate()` 已是 SIGTERM→SIGKILL；改它只會製造沒有任何一層測得紅的分支。
- **Rule**: `ProcessRunnerTimeout.AChildThatNeverWritesIsStillTimedOut` 在 macOS/Linux 永遠是綠的，只有 Windows CI 能反駁（它的紅是 hang，由 ctest deadline 轉成 `***Timeout`）。
- **Evidence**: `ProcessRunner.cpp` 的 `WindowsChild`；[ledger: 追加，Windows CI 卡 81 分鐘](../../docs/ledger/2026-09-05-fix-benign-exit-not-logged-as-error.md)；量測與方法：`docs/reports/windows-process-cost.md`

## [CPP-every-command-has-a-deadline] No git invocation runs without a finite deadline

- **Rule**: `effectiveDeadlines()` (`GitCommand.cpp`) is the one place that decides. A local command gets `min(declared timeout or kLocalCeiling, kLocalCeiling) × multiplier` (ceiling 300 s); a network command (`isNetworkCommand`, `GitCommand.cpp`; **not** `ls-remote`) gets no total limit and `kNetworkIdle` (60 s) × multiplier without data. `timeout = 0` no longer means "none".
- **Consequence**: the classification is central, so a *new* network-shaped command that is missing from `isNetworkCommand` silently becomes a 300 s local command — wrong for a large transfer. `ls-remote` stays out because it rejects `--progress`, which `withTransferProgress()` adds to every network command.
- **Do**: add a new network command to `isNetworkCommand` and its test in `EffectiveDeadlines`; never add an "unlimited" escape hatch. `CatFileBatch` is bounded the same way (`kRequestDeadline`, 30 s × multiplier — a proposed figure, not a measured one).
- **Evidence**: [ledger: slow-machine-log-and-timeouts](../../docs/ledger/2026-10-07-fix-slow-machine-log-and-timeouts.md)

## [CPP-progress-is-the-network-liveness-signal] A pipe carries git's progress only if asked

- **Rule**: git prints no transfer progress to a pipe by default (`clone --quiet` wrote 0 bytes for its whole run), so a no-data deadline cannot tell a live transfer from a hung one without `--progress`. stderr `\r` redraws are collapsed to each line's last state (`collapseCarriageReturns`) before they reach a record or an error; `\r\n` is a line end, not a redraw.
- **Consequence**: the Windows pump reads stderr on its own thread and updates the progress clock per chunk; nothing but Windows CI tests that (`ProgressOnStderrAloneKeepsAChildAlive`, `AFetchReportsProgressThroughThePipe`). `GIT_LFS_FORCE_PROGRESS=1` for lfs is unmeasured — git-lfs was not installed when it was written.
- **Do**: do not claim Windows progress capture works from a macOS run; read the Windows job.
- **Evidence**: [ledger: slow-machine-log-and-timeouts](../../docs/ledger/2026-10-07-fix-slow-machine-log-and-timeouts.md)

## [CPP-child-gets-only-its-own-pipes] A spawned git must inherit only its own pipe ends

- **Rule**: POSIX pipes come from `posix::makeCloexecPipe` and every `posix_spawnp` takes `posix::initSpawnAttr` (`base/PosixPipe.h`); every `CreateProcessW` takes a `win::InheritList` (`base/WinHandleList.h`) and refuses to spawn without one.
- **Consequence**: a write end that leaks into a long-lived process — `fsmonitor--daemon` started by `git worktree add`, or a sibling `cat-file --batch` — keeps the pipe open after git exits; the read loop never sees EOF, the operation shows RUNNING until its deadline, and its onSuccess refresh never runs.
- **Do**: a new spawn site uses both helpers; test with `hang_forever --detach-grandchild` (POSIX) or `--probe-handle` (Windows, CI only).
- **Evidence**: [ledger: feature-worktree-checkout](../../docs/ledger/2026-10-08-feature-worktree-checkout.md)

## [CPP-crash-filter-allocates-nothing] The Windows crash filter touches only static buffers, and any process that may crash under test sets `GBM_CRASH_NO_DIALOG`

- **Rule**: `CrashFilter.cpp`'s filter runs on the faulting thread, possibly on an overflowed stack or holding the heap lock: no allocation in our code (`CreateFileW`/`CreateDirectoryW` still allocate inside the OS when they convert the path), no `std::string`, no `std::filesystem`, nothing that pumps messages.
- **Consequence**: without `GBM_CRASH_NO_DIALOG=1` a crash with no visible window blocks on a box nobody clicks until the job timeout. `ProcessTempDir.cpp` and `ci.yml`'s "Real library reports across FFI" step set it for the C++ and Dart tests.
- **Do**: a new CI step or test binary that loads the real `gbm_capi.dll` sets it too. The dialog is tested from `CrashFilterApiTest`, which unsets it for one child at a time; none of it runs on macOS, so read the Windows job.
- **Evidence**: [ledger: feat/crash-and-dart-error-log](../../docs/ledger/2026-11-07-feat-crash-and-dart-error-log.md)
