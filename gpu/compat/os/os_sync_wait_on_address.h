// For iPhoneOS SDKs before 17.4, which lack this header: what MetalCL and Wine's stand-ins use of it. The linker finds the
// functions in ../os_sync.tbd.
#pragma once
#include <os/clock.h>
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
enum { OS_SYNC_WAIT_ON_ADDRESS_NONE = 0, OS_SYNC_WAIT_ON_ADDRESS_SHARED = 1 };
enum { OS_SYNC_WAKE_BY_ADDRESS_NONE = 0, OS_SYNC_WAKE_BY_ADDRESS_SHARED = 1 };
int os_sync_wait_on_address(void *addr, uint64_t value, size_t size, uint32_t flags);
int os_sync_wait_on_address_with_timeout(void *addr, uint64_t value, size_t size, uint32_t flags, os_clockid_t clock, uint64_t timeout_ns);
int os_sync_wake_by_address_any(void *addr, size_t size, uint32_t flags);
int os_sync_wake_by_address_all(void *addr, size_t size, uint32_t flags);
#ifdef __cplusplus
}
#endif
