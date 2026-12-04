#pragma once

#include <cstddef>

namespace gbm {

/// Stack held back on each of our threads for what runs after it overflows: the exception
/// dispatch, the crash filter (CrashFilter.h) and whatever filter it hands on to. Without
/// it they ran on whatever the overflow happened to leave, and a rare run faulted a second
/// time (0xC0000005) and logged nothing (#214). Measured (x64 under emulation, 250 overflows):
/// that path peaks at ~10.7 KB, and with no reserve the overflow left 12.2-20.4 KB, a margin
/// as thin as 1.5 KB; 64 KB is about six times the peak. Ledger:
/// fix/214-stack-overflow-second-fault.
inline constexpr std::size_t kCrashStackReserveBytes = 64 * 1024;

/// Windows: reserves kCrashStackReserveBytes on the calling thread (SetThreadStackGuarantee
/// covers only the thread that calls it). Called by installCrashFilter() for the thread that
/// loads the library and by guardedThread() for every thread this tree starts. Allocates
/// nothing, so it is safe under the loader lock. Elsewhere it does nothing.
void reserveCrashStack() noexcept;

}  // namespace gbm
