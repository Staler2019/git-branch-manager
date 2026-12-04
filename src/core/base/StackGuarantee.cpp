#include "core/base/StackGuarantee.h"

#if defined(_WIN32)
#include <windows.h>
#endif

namespace gbm {

void reserveCrashStack() noexcept {
#if defined(_WIN32)
    // A smaller value than the thread already has is refused and leaves it unchanged, so a
    // second call, or a thread given more by someone else, is harmless.
    ULONG size = static_cast<ULONG>(kCrashStackReserveBytes);
    ::SetThreadStackGuarantee(&size);
#endif
}

}  // namespace gbm
