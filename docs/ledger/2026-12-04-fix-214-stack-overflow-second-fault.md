# fix/214-stack-overflow-second-fault — stack overflow 時替 crash filter 預留 64 KB stack，並在 CI 收 dump

## Situation

#214：`CrashFilterApiTest.AStackOverflowIsLoggedWithNoBox` 在 Windows capi job 偶發失敗。第二次發生（PR #228，run 47113299087）時第一次拿到 exit code：`0xC0000005`，marker 不存在，`.left` 不存在。也就是處理 `0xC00000FD` 的過程中又 fault 了一次，兩層 filter 都沒有寫出東西。

[留言](https://github.com/Staler2019/git-branch-manager/issues/214#issuecomment-7412276141) 列出兩種還分不出來的可能：

- (a) exception dispatch 本身就把剩下的 stack 用完，`crashFilter` 根本沒被呼叫；
- (b) `crashFilter` 進去了，在寫出 log 之前 fault。

留言建議先抓 dump 分辨 (a)/(b)，修法方向待裁定。

## Task

使用者裁定（2026-12-04）：「DUMP + DIRECTION 3」，也就是：

- 方向 3：用 `SetThreadStackGuarantee` 保留固定大小的 stack 給 filter，(a) 和 (b) 都能涵蓋；
- CI 收 dump：capi Windows job 打開 WER LocalDumps，失敗時上傳。

本機這台是 Windows on ARM 的 VMware 虛擬機，x64 binary 以模擬方式執行。之前跑了 1423 次，0 次失敗，所以本機抓不到失敗那一次的 dump。分辨 (a)/(b) 的工作交給 CI 的 dump 收集。

## Action

```
reserveCrashStack()  (base/StackGuarantee.{h,cpp}, 64 KB)
  ├─ installCrashFilter()  → 載入 gbm_capi 的 thread（也就是發 FFI 呼叫的 thread，Handle.cpp）
  └─ guardedThread()       → 這個 tree 起的每一條 thread（check-native-exception-guards.py 不准用裸 std::thread）
```

- `SetThreadStackGuarantee` 只對呼叫它的那條 thread 有效，所以要在這兩處呼叫。Dart 的 thread 正是載入 library 的那條，會因此少 64 KB 可用的 stack。這是方向 3 原本就寫明的代價。
- 測試（TDD，先紅後綠）：
  - `ReserveCrashStack.ReservesTheCallingThreadsGuarantee`、`EveryGuardedThreadHasItWithoutAsking`：用 `SetThreadStackGuarantee(&0)` 查詢目前的值。紅燈時是 0 vs 65536。
  - `CrashFilterApiTest.AStackOverflowLeavesTheFiltersTheReservedStack`：sentinel 在 library 的 filter 之後才執行，它剩下的 stack 要 ≥ 32 KB。紅燈時是 11824 vs 32768。
- Mutation（各一次 build）：

  | mutation | 跑了 | 變紅 |
  |---|---|---|
  | M0：`reserveCrashStack()` 改成空 body | 1 | 3（上面三個） |
  | M1：拿掉 `guardedThread` 裡的呼叫 | 1 | 1（`EveryGuardedThreadHasItWithoutAsking`） |
  | M2：拿掉 `installCrashFilter` 裡的呼叫 | 1 | 1（`AStackOverflowLeavesTheFiltersTheReservedStack`） |

  M2 那一輪一開始還多紅了一個 core 測試。原因是 `Copy-Item` 從備份還原 M1 時保留了舊的 mtime，ninja 沒有重 build，跑到的是舊 binary。touch 之後重 build 就消失了。之後還原檔案時要記得 touch。
- CI（`ci.yml` 的 capi job，只在 Windows 執行）：
  - build 之前在 `HKLM\...\LocalDumps\gbm_crash_now.exe` 設定 full dump，數量上限 20；
  - 每次都列出 dump 資料夾（綠燈的 run 也看得到 WER 有沒有真的寫出 dump）；
  - 失敗時上傳 dump，連同 `gbm_crash_now.exe/.pdb` 和 `gbm_capi.dll/.pdb`，保留 14 天。

## Result

**量測**（本機，x64 模擬，RelWithDebInfo，直接執行 `gbm_crash_now --stack-overflow <frame>`，frame 256..8192，每 64 bytes 一組，每組 2 次）：

| | 次數 | 遺失 | exit code | sentinel 剩餘 stack |
|---|---|---|---|---|
| 修正前（#214 留言，CI 原生 x64） | 456 | 0 | 全部 `0xC00000FD` | 10,384 – 17,808 |
| 修正前（#214 留言，本機） | 723 | 0 | 全部 `0xC00000FD` | 最少 10,672 |
| 修正後（本機） | 250 | 0 | 全部 `0xC00000FD` | **68,016 – 75,696** |

~~剩餘 stack 的下限從約 10 KB 提高到約 66 KB，而且是保證的，不再取決於 overflow 剛好停在 guard page 的哪個位置。~~ **更正（2026-12-04）**：剩餘 stack 的下限在這 250 次裡從約 10 KB 提高到約 66 KB。「保證」說得太滿：`SetThreadStackGuarantee` 文件寫的是「the application can safely use the specified number of bytes during exception handling」，但這只是 x64 模擬環境 250 次的量測，沒有在原生 x64 上驗證過。已驗證的是「預留確實生效」，沒有驗證的是「修法有效」。

**還沒證實的事**：

- 修正前的失敗率大約只有數百分之一，所以這組數字證明的是「預留量確實生效」，不能證明 `0xC0000005` 已經不會再出現。要等 CI 長期都綠，或是 dump 才能確認。
- WER 在 `SEM_NOGPFAULTERRORBOX` 底下、以及第二次 fault 時，會不會寫出 dump，本機無法驗證（shell 沒有提權，不能寫 HKLM）。要看 CI 的「List crash dumps」step 有沒有列出 dump。
- (a) 還是 (b) 仍然沒有分出來；方向 3 對兩者都有效，所以不影響這次的修法。

**規則**：沒有新增或修改 `.claude/rules/`。「每條 thread 都有預留 stack」這件事已經由兩處強制：`EveryGuardedThreadHasItWithoutAsking`，以及 `check-native-exception-guards.py`（它不准用裸 `std::thread`）。依 CLAUDE.md 的 filing 規則，這屬於 ENCODE，不是 PIN。

**完整測試（本機，`ctest -j 4`，1237 個）**：2 個紅。

- `SubmoduleApiTest.DeinitSubmoduleEmptiesTheWorkTree`：單獨重跑 3 次都綠。只在 `-j 4` 負載下才紅。
- `commit_graph_speedup_ratio`（perf，門檻 2.0x）：分別量了有預留和沒有預留的情況。

  | 條件 | total_speedup |
  |---|---|
  | 有預留，第 1 次 | 1.70 |
  | 有預留，第 2 次 | 1.74 |
  | 把 `SetThreadStackGuarantee` 換成 no-op | 1.67 |

  沒有預留時一樣過不了門檻，所以這是這台 x64 模擬 VM 本來就有的狀況，跟這次修改無關。CI 用的是原生 x64，以 CI 的結果為準。

**64 KB 的依據（事後補量）**：第一版的 64 KB 沒有量測、也沒有可以引用的來源，是憑印象挑的。使用者問到之後才補量。

做法：在 fixture 的 sentinel 加一段暫時的 probe（量完已從備份還原，沒有 commit）。

- fault 時剩餘 stack：`ContextRecord->Rsp` 減去最低一個已 commit、非 guard 的位址。
- handler 最深用量：`ContextRecord->Rsp` 減去最低一個非零的位置。這是 dispatch、crashFilter、sentinel 和 probe 本身合計的 high-water mark。

條件：frame 256..8192，每 64 bytes 一組，每組 2 次，x64 模擬。

| | 次數 | guarantee | fault 時剩餘 stack | handler 最深用量 | 餘裕 |
|---|---|---|---|---|---|
| 沒有預留 | 250 | 0 | 12,240 – 20,440 | 10,704 – 10,760 | **1,536** – 9,728 |
| 預留 64 KB | 250 | 65,536 | 69,600 – 77,608 | 10,712 – 10,760 | 58,880 – 66,880 |

- handler 路徑大約用掉 10.7 KB，而且很穩定。沒有預留時，最差只剩 1.5 KB 的餘裕。這支持 #214 的推論：原生 x64 的 dispatch 或 filter 只要多用約 1.5 KB 就會第二次 fault。不過這是模擬環境的數字，沒有在原生 x64 上量過。
- 64 KB 大約是量到的最深用量的 6 倍。保留這個值的理由：原生 x64、`describeModule` 失敗走 `snprintf("unknown")` 的分支、askpass 的分支，這些路徑的用量都還沒量過。代價是載入 library 的 Dart thread 可用的 stack 少 64 KB。
- 量測過程中的意外：probe 第一版在 stack 上放了 `wchar_t path[32768 + 8]`（64 KB）。結果有預留時 250 次裡 200 次、沒有預留時 250 次全部，都以 `0xC0000005` 結束，沒有 log 也沒有 marker，跟 CI 的症狀一樣。改成 static buffer 後才是上面那組數字。這組作廢的數據只能當旁證，說明「handler 用掉的 stack 超過剩下的量」會產生跟 CI 一樣的症狀。

**測試的更正**：`StackGuarantee.cpp` 的註解原本寫「比現有值小會被拒絕」(refused)，但我沒有查文件。文件原文是「the function succeeds but ignores this request」，註解已改成引用原文。另外補了兩個檢查值的測試：`NeverLowersALargerGuarantee` 和 `ASecondCallLeavesTheSameGuarantee`。這兩個測試描述的是 OS 的行為，一開始就是綠的，沒有紅燈階段。
