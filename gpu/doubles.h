// Whether the GPU's doubles are right (doubles.cpp). The app asks before each GPU unit.
#ifndef DOUBLES_H
#define DOUBLES_H
#ifdef __cplusplus
extern "C" {
#endif

// Something to log, on the calling thread. `wrong` is 1 if it says what is wrong.
typedef void (*fah_event)(const char *text, int wrong);

// Compares about so many million results of the GPU's doubles with the processor's, bit for bit.
// Returns 0 if all are the same, 1 if any is not, -1 if it could not be done.
int fah_check_doubles(int millions, fah_event event);

#ifdef __cplusplus
}
#endif
#endif
