#include "core/base/ExceptionDiagnostic.h"
#include "core/base/StackGuarantee.h"

#include <gtest/gtest.h>

#if defined(_WIN32)
#include <windows.h>
#endif

namespace gbm {
namespace {

#if defined(_WIN32)

/// The calling thread's guarantee; a size of 0 asks without changing it.
ULONG currentGuarantee() {
    ULONG size = 0;
    ::SetThreadStackGuarantee(&size);
    return size;
}

TEST(ReserveCrashStack, ReservesTheCallingThreadsGuarantee) {
    ULONG size = 0;
    guardedThread("reserve test", [&size] {
        reserveCrashStack();
        size = currentGuarantee();
    }).join();
    EXPECT_GE(size, kCrashStackReserveBytes);
}

// Every thread this tree starts goes through guardedThread, so the reserve is made there
// once rather than at each start site.
TEST(ReserveCrashStack, EveryGuardedThreadHasItWithoutAsking) {
    ULONG size = 0;
    guardedThread("guarantee test", [&size] { size = currentGuarantee(); }).join();
    EXPECT_GE(size, kCrashStackReserveBytes);
}

// SetThreadStackGuarantee: "If the specified size is less than the current size, the function
// succeeds but ignores this request." A thread already given more keeps it.
TEST(ReserveCrashStack, NeverLowersALargerGuarantee) {
    ULONG size = 0;
    guardedThread("larger", [&size] {
        ULONG larger = static_cast<ULONG>(kCrashStackReserveBytes * 2);
        ::SetThreadStackGuarantee(&larger);
        reserveCrashStack();
        size = currentGuarantee();
    }).join();
    EXPECT_EQ(size, kCrashStackReserveBytes * 2);
}

TEST(ReserveCrashStack, ASecondCallLeavesTheSameGuarantee) {
    ULONG size = 0;
    guardedThread("twice", [&size] {
        reserveCrashStack();
        reserveCrashStack();
        size = currentGuarantee();
    }).join();
    EXPECT_EQ(size, kCrashStackReserveBytes);
}

#endif

TEST(ReserveCrashStack, IsSafeToCallTwice) {
    guardedThread("twice", [] {
        reserveCrashStack();
        reserveCrashStack();
    }).join();
}

}  // namespace
}  // namespace gbm
