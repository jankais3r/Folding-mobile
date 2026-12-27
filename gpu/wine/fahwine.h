/* Runs a Windows x86-64 console program inside the app: Wine and FEX from Madeira, without Madeira's app.
 * One program per launch of the app: Wine lives in this process and cannot be taken down again. */
#pragma once
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Executable memory, from the debugger that StikDebug attached (Madeira's madeira-jit.js answers), which then
 * lets go. 0, or -1 with an error in words. */
int fw_debugger_attached(void);
int fw_make_pool(size_t megabytes, char *error, size_t error_size);
unsigned fw_address_space(void); /* in GB: 63 as signed by default, 512 with extended-virtual-addressing */

typedef struct fw_program {
  const char *runtime;          /* folder with arm64ec-windows/ and prefix-template.tar.gz */
  const char *nls;              /* folder with the code pages */
  const char *prefix;           /* Wine's folder, made if missing */
  const char *exe;              /* Windows path: C:\folder\program.exe */
  const char *const *arguments; /* NULL-terminated, or NULL */
  const char *log;              /* what Wine says, and the program's output */
} fw_program;
/* Starts it and waits for its end. Returns its exit code, or -1 with an error in words. */
int fw_run(const fw_program *program, char *error, size_t error_size);
#ifdef __cplusplus
}
#endif
