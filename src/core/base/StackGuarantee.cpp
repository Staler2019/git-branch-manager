#include "core/base/StackGuarantee.h"

#if defined(_WIN32)
#include <windows.h>
#endif

namespace gbm {

void reserveCrashStack() noexcept {
#if defined(_WIN32)
    // "If the specified size is less than the current size, the function succeeds but ignores
    // this request" (SetThreadStackGuarantee, Microsoft Learn), so a second call, or a thread
    // given more by someone else, keeps what it has.
    ULONG size = static_cast<ULONG>(kCrashStackReserveBytes);
    ::SetThreadStackGuarantee(&size);
#endif
}

}  // namespace gbm
