#pragma once

#include <cstddef>

namespace gbm {

/// Stack held back on each of our threads for what runs after it overflows: the exception
/// dispatch, the crash filter (CrashFilter.h) and whatever filter it hands on to. Without
/// it they ran on whatever the overflow happened to leave, and a rare run faulted a second
/// time (0xC0000005) and logged nothing (#214).
inline constexpr std::size_t kCrashStackReserveBytes = 64 * 1024;

/// Windows: reserves kCrashStackReserveBytes on the calling thread (SetThreadStackGuarantee
/// covers only the thread that calls it). Called by installCrashFilter() for the thread that
/// loads the library and by guardedThread() for every thread this tree starts. Allocates
/// nothing, so it is safe under the loader lock. Elsewhere it does nothing.
void reserveCrashStack() noexcept;

}  // namespace gbm
