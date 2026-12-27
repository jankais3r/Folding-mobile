/* Madeira and Wine call some functions of iOS that Apple doesn't document for apps. Linked into their library, these stand
 * in for them there, and need only what is in the headers of the iPhoneOS SDK. */
#include <errno.h>
#include <mach/mach.h>
#include <os/os_sync_wait_on_address.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>

/* Memory: the same calls under their documented names. On a 64-bit device the types are the same too. */
_Static_assert(sizeof(vm_address_t) == sizeof(mach_vm_address_t) && sizeof(vm_size_t) == sizeof(mach_vm_size_t), "64 bits");
#define A(p) ((vm_address_t *)(p))
#define S(p) ((vm_size_t *)(p))
kern_return_t mach_vm_allocate(vm_map_t t, mach_vm_address_t *a, mach_vm_size_t n, int flags) { return vm_allocate(t, A(a), n, flags); }
kern_return_t mach_vm_deallocate(vm_map_t t, mach_vm_address_t a, mach_vm_size_t n) { return vm_deallocate(t, a, n); }
kern_return_t mach_vm_protect(vm_map_t t, mach_vm_address_t a, mach_vm_size_t n, boolean_t most, vm_prot_t p) { return vm_protect(t, a, n, most, p); }
kern_return_t mach_vm_map(vm_map_t t, mach_vm_address_t *a, mach_vm_size_t n, mach_vm_offset_t mask, int flags, mem_entry_name_port_t object,
                          memory_object_offset_t from, boolean_t copy, vm_prot_t now, vm_prot_t most, vm_inherit_t inherit) {
  return vm_map(t, A(a), n, mask, flags, object, from, copy, now, most, inherit);
}
kern_return_t mach_vm_remap(vm_map_t t, mach_vm_address_t *a, mach_vm_size_t n, mach_vm_offset_t mask, int flags, vm_map_t source,
                            mach_vm_address_t from, boolean_t copy, vm_prot_t *now, vm_prot_t *most, vm_inherit_t inherit) {
  return vm_remap(t, A(a), n, mask, flags, source, from, copy, now, most, inherit);
}
kern_return_t mach_vm_read_overwrite(vm_map_t t, mach_vm_address_t a, mach_vm_size_t n, mach_vm_address_t to, mach_vm_size_t *got) {
  return vm_read_overwrite(t, a, n, to, S(got));
}
kern_return_t mach_vm_write(vm_map_t t, mach_vm_address_t a, vm_offset_t from, mach_msg_type_number_t n) { return vm_write(t, a, from, n); }
kern_return_t mach_vm_region(vm_map_t t, mach_vm_address_t *a, mach_vm_size_t *n, vm_region_flavor_t kind, vm_region_info_t info,
                             mach_msg_type_number_t *count, mach_port_t *object) {
  return vm_region_64(t, A(a), S(n), kind, info, count, object);
}
kern_return_t mach_vm_region_recurse(vm_map_t t, mach_vm_address_t *a, mach_vm_size_t *n, natural_t *depth, vm_region_recurse_info_t info,
                                     mach_msg_type_number_t *count) {
  return vm_region_recurse_64(t, A(a), S(n), depth, info, count);
}
kern_return_t mach_vm_purgable_control(vm_map_t t, mach_vm_address_t a, vm_purgable_t what, int *state) { return vm_purgable_control(t, a, what, state); }

/* Waiting for a change of memory: documented under another name since iOS 17.4. The kind of wait: 1, or 3 for memory that
 * processes share; 0x100 wakes all. The time is in microseconds, 0 for ever. */
int __ulock_wait(uint32_t kind, void *address, uint64_t value, uint32_t time) {
  uint32_t shared = (kind & 0xff) == 3 ? OS_SYNC_WAIT_ON_ADDRESS_SHARED : OS_SYNC_WAIT_ON_ADDRESS_NONE;
  if (!time) return os_sync_wait_on_address(address, value, 4, shared);
  return os_sync_wait_on_address_with_timeout(address, value, 4, shared, OS_CLOCK_MACH_ABSOLUTE_TIME, time * 1000ull);
}
int __ulock_wake(uint32_t kind, void *address, uint64_t value) {
  uint32_t shared = (kind & 0xff) == 3 ? OS_SYNC_WAKE_BY_ADDRESS_SHARED : OS_SYNC_WAKE_BY_ADDRESS_NONE;
  (void)value;
  return kind & 0x100 ? os_sync_wake_by_address_all(address, 4, shared) : os_sync_wake_by_address_any(address, 4, shared);
}

int __pthread_kill(mach_port_t thread, int signal) {
  pthread_t t = pthread_from_mach_thread_np(thread);
  int e = t ? pthread_kill(t, signal) : ESRCH;
  return e ? (errno = e, -1) : 0;
}

/* Only for messages and profilers, and for the battery level that a Windows program may ask for: no answer. */
int memorystatus_control(uint32_t command, int32_t pid, uint32_t flags, void *buffer, size_t size) { return errno = ENOTSUP, -1; }
int proc_pid_rusage(int pid, int kind, void *buffer) { return errno = ENOTSUP, -1; }
int proc_pidinfo(int pid, int kind, uint64_t argument, void *buffer, int size) { return errno = ENOTSUP, 0; }
const void *IOPSCopyPowerSourcesInfo(void) { return NULL; }
const void *IOPSCopyPowerSourcesList(const void *info) { return NULL; }
const void *IOPSGetPowerSourceDescription(const void *info, const void *source) { return NULL; }
