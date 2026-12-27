#ifndef FAH_XTC_H
#define FAH_XTC_H
#include <stddef.h>
typedef struct { int natoms; int step; float time; float box[9]; } xtc_frame;
/// Decodes all frames and returns the last one (coordinates in nm, x/y/z interleaved).
int xtc_read_last(const unsigned char *data, size_t len, xtc_frame *frame, float *xyz, int maxatoms, int *nframes);
/// Decodes every stride-th frame (all with natoms atoms) into xyz (maxout*natoms*3 floats),
/// times (maxout) and boxes (maxout*9). Returns the number of frames stored.
int xtc_read_frames(const unsigned char *data, size_t len, int natoms, int stride, int maxout,
                    float *xyz, float *times, float *boxes);
#endif
