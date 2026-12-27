/* What Madeira's Wine takes from newer iPhoneOS SDKs, or from macOS's, for the ones that lack it. */
#pragma once
#ifndef __ASSEMBLER__
#include <sys/mman.h>
#include <dispatch/dispatch.h>
#include <sys/socket.h>
#ifndef MADV_ZERO
#define MADV_ZERO 11
#endif
#ifndef VLNK
#define VLNK 5 /* getattrlist's object type */
#endif
#ifndef D_TAPE
#define D_TAPE 1
#define D_DISK 2
#define D_TTY 3
#endif
#endif
