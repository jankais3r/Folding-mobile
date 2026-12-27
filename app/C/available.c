// What `if #available` in the SDK's own Swift code calls. On a Mac it comes with the compiler (compiler-rt); Swift for Linux has none for iOS.
#include <stdbool.h>
#include <stdint.h>

struct version { uint32_t platform, version; };
extern bool _availability_version_check(uint32_t count, struct version versions[]);   // libSystem

int32_t __isPlatformVersionAtLeast(uint32_t platform, uint32_t major, uint32_t minor, uint32_t patch) {
  struct version v = {platform, major << 16 | (minor & 0xff) << 8 | (patch & 0xff)};
  return _availability_version_check(1, &v);
}
