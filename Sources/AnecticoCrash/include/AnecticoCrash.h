#ifndef ANECTICO_CRASH_H
#define ANECTICO_CRASH_H

#include <stdbool.h>
#include <stdint.h>
#include <time.h>

#ifdef __cplusplus
extern "C" {
#endif

#define ANECTICO_CRASH_MAGIC 0x414E4343u
#define ANECTICO_CRASH_VERSION 2u
#define ANECTICO_CRASH_MAX_FRAMES 128
#define ANECTICO_CRASH_SIGNAL_COUNT 6

bool anectico_crash_install(const char *path);

bool anectico_crash_prepare_current_thread(void);
bool anectico_crash_restore_current_thread(void);

void anectico_crash_uninstall(void);

void anectico_crash_note_exception_handled(void);

#ifdef __cplusplus
}
#endif

#endif
