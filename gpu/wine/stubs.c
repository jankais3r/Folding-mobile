/* Parts of Madeira's app that a console program never uses: windows, OpenGL, Direct3D, controllers, video. */
#include <stdint.h>
typedef int32_t NTSTATUS;
static NTSTATUS none(void *args) { (void)args; return (NTSTATUS)0xc00000bb; /* STATUS_NOT_SUPPORTED */ }
#define N8 none, none, none, none, none, none, none, none
#define N64 N8, N8, N8, N8, N8, N8, N8, N8
#define TABLE(lib) \
  const void *lib##_unix_call_funcs[] = {N64, N64, N64, N64}; \
  const void *lib##_unix_call_wow64_funcs[] = {N64, N64, N64, N64};
TABLE(bcrypt)
TABLE(secur32)
TABLE(crypt32)
TABLE(dxmt_winemetal)
TABLE(dxmt_d3d9)
TABLE(winegstreamer)
#define ZERO(name) intptr_t name(void) { return 0; }
ZERO(madeira_gl_context_create) ZERO(madeira_gl_context_release) ZERO(madeira_gl_make_current) ZERO(madeira_gl_present)
ZERO(madeira_gl_present_release) ZERO(madeira_gl_wait_active) ZERO(madeira_vulkan_layer_acquire) ZERO(madeira_vulkan_layer_release)
ZERO(madeira_zink_target_bind) ZERO(madeira_zink_target_present) ZERO(madeira_zink_target_release)
ZERO(winios_gamepad_get_battery) ZERO(winios_gamepad_get_state) ZERO(winios_gamepad_rumble_caps) ZERO(winios_gamepad_set_vibration)
ZERO(winios_hidpad_get_state) ZERO(winios_hidpad_set_output)
