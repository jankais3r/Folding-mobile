// Reads GROMACS' .xtc files, for the 3D viewer. The decompression follows xdrfile.c of the xdrfile library:
//
// Copyright (c) 2009-2014, Erik Lindahl & David van der Spoel
// All rights reserved.
//
// Redistribution and use in source and binary forms, with or without modification, are permitted provided that the
// following conditions are met:
//
// 1. Redistributions of source code must retain the above copyright notice, this list of conditions and the following
// disclaimer.
//
// 2. Redistributions in binary form must reproduce the above copyright notice, this list of conditions and the following
// disclaimer in the documentation and/or other materials provided with the distribution.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES,
// INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
// DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
// SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY,
// WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
#include "xtc.h"
#include <stdlib.h>
#include <string.h>
#include <math.h>

static const int magicints[] = {
  0, 0, 0, 0, 0, 0, 0, 0, 0, 8, 10, 12, 16, 20, 25, 32, 40, 50, 64, 80, 101, 128, 161, 203,
  256, 322, 406, 512, 645, 812, 1024, 1290, 1625, 2048, 2580, 3250, 4096, 5060, 6501, 8192,
  10321, 13003, 16384, 20642, 26007, 32768, 41285, 52015, 65536, 82570, 104031, 131072,
  165140, 208063, 262144, 330280, 416127, 524287, 660561, 832255, 1048576, 1321122,
  1664510, 2097152, 2642245, 3329021, 4194304, 5284491, 6658042, 8388607, 10568983,
  13316085, 16777216};
#define FIRSTIDX 9
#define LASTIDX ((int)(sizeof(magicints) / sizeof(*magicints)))

typedef struct { const unsigned char *p; size_t n, pos; } rd;

static int get_i(rd *r, int *v) {
  if (r->pos + 4 > r->n) return 0;
  const unsigned char *b = r->p + r->pos; r->pos += 4;
  *v = (int)((unsigned)b[0] << 24 | (unsigned)b[1] << 16 | (unsigned)b[2] << 8 | b[3]);
  return 1;
}
static int get_f(rd *r, float *f) { int i; if (!get_i(r, &i)) return 0; memcpy(f, &i, 4); return 1; }

typedef struct { const unsigned char *b; size_t n; size_t cnt; unsigned lastbits, lastbyte; int err; } bits;

static int receivebits(bits *s, int nbits) {
  int num = 0, mask = nbits >= 32 ? -1 : (1 << nbits) - 1;
  while (nbits >= 8) {
    if (s->cnt >= s->n) { s->err = 1; return 0; }
    s->lastbyte = (s->lastbyte << 8) | s->b[s->cnt++];
    num |= (int)((s->lastbyte >> s->lastbits) << (nbits - 8));
    nbits -= 8;
  }
  if (nbits > 0) {
    if ((int)s->lastbits < nbits) {
      if (s->cnt >= s->n) { s->err = 1; return 0; }
      s->lastbits += 8;
      s->lastbyte = (s->lastbyte << 8) | s->b[s->cnt++];
    }
    s->lastbits -= nbits;
    num |= (int)((s->lastbyte >> s->lastbits) & ((1u << nbits) - 1));
  }
  return num & mask;
}

static int sizeofint(int size) {
  unsigned num = 1; int bits = 0;
  while (size >= (int)num && bits < 32) { bits++; num <<= 1; }
  return bits;
}

static int sizeofints(int n, const unsigned sizes[]) {
  unsigned bytes[32], num, tmp; int nbytes = 1, nbits = 0, i, bc;
  bytes[0] = 1;
  for (i = 0; i < n; i++) {
    tmp = 0;
    for (bc = 0; bc < nbytes; bc++) {
      tmp = bytes[bc] * sizes[i] + tmp;
      bytes[bc] = tmp & 0xff;
      tmp >>= 8;
    }
    while (tmp) { bytes[bc++] = tmp & 0xff; tmp >>= 8; }
    nbytes = bc;
  }
  num = 1; nbytes--;
  while (bytes[nbytes] >= num) { nbits++; num *= 2; }
  return nbits + nbytes * 8;
}

static void receiveints(bits *s, int n, int nbits, const unsigned sizes[], int nums[]) {
  int bytes[32], nb = 0, i, j, p, num;
  bytes[0] = bytes[1] = bytes[2] = bytes[3] = 0;
  while (nbits > 8) { bytes[nb++] = receivebits(s, 8); nbits -= 8; }
  if (nbits > 0) bytes[nb++] = receivebits(s, nbits);
  for (i = n - 1; i > 0; i--) {
    num = 0;
    for (j = nb - 1; j >= 0; j--) {
      num = (num << 8) | bytes[j];
      p = (int)((unsigned)num / sizes[i]);
      bytes[j] = p;
      num = num - p * (int)sizes[i];
    }
    nums[i] = num;
  }
  nums[0] = bytes[0] | (bytes[1] << 8) | (bytes[2] << 16) | (bytes[3] << 24);
}

// Decode one frame starting at r->pos. Returns 1 on success.
static int read_frame(rd *r, xtc_frame *f, float *xyz, int maxatoms) {
  int magic, natoms, step, lsize; float t;
  if (!get_i(r, &magic) || magic != 1995) return 0;
  if (!get_i(r, &natoms) || !get_i(r, &step) || !get_f(r, &t)) return 0;
  for (int i = 0; i < 9; i++) if (!get_f(r, &f->box[i])) return 0;
  if (!get_i(r, &lsize) || lsize != natoms || natoms > maxatoms || natoms <= 0) return 0;
  f->natoms = natoms; f->step = step; f->time = t;
  if (natoms <= 9) {
    for (int i = 0; i < natoms * 3; i++) if (!get_f(r, &xyz[i])) return 0;
    return 1;
  }
  float precision; int minint[3], maxint[3], smallidx, nbytes;
  if (!get_f(r, &precision)) return 0;
  for (int i = 0; i < 3; i++) if (!get_i(r, &minint[i])) return 0;
  for (int i = 0; i < 3; i++) if (!get_i(r, &maxint[i])) return 0;
  if (!get_i(r, &smallidx) || !get_i(r, &nbytes) || nbytes < 0) return 0;
  if (r->pos + (size_t)nbytes > r->n) return 0;
  if (smallidx < FIRSTIDX || smallidx >= LASTIDX) return 0;
  bits s = {r->p + r->pos, (size_t)nbytes, 0, 0, 0, 0};
  r->pos += ((size_t)nbytes + 3) & ~(size_t)3;

  unsigned sizeint[3], sizesmall[3], bitsizeint[3] = {0, 0, 0};
  int bitsize = 0;
  for (int i = 0; i < 3; i++) sizeint[i] = (unsigned)(maxint[i] - minint[i] + 1);
  if ((sizeint[0] | sizeint[1] | sizeint[2]) > 0xffffff) {
    for (int i = 0; i < 3; i++) bitsizeint[i] = (unsigned)sizeofint((int)sizeint[i]);
  } else bitsize = sizeofints(3, sizeint);
  int smaller = magicints[smallidx - 1 > FIRSTIDX ? smallidx - 1 : FIRSTIDX] / 2;
  int smallnum = magicints[smallidx] / 2;
  sizesmall[0] = sizesmall[1] = sizesmall[2] = (unsigned)magicints[smallidx];
  float inv = 1.0f / precision;
  int i = 0, run = 0, out = 0;
  int thiscoord[3], prevcoord[3];
  while (i < natoms) {
    if (bitsize == 0) for (int k = 0; k < 3; k++) thiscoord[k] = receivebits(&s, (int)bitsizeint[k]);
    else receiveints(&s, 3, bitsize, sizeint, thiscoord);
    i++;
    for (int k = 0; k < 3; k++) { thiscoord[k] += minint[k]; prevcoord[k] = thiscoord[k]; }
    int flag = receivebits(&s, 1), is_smaller = 0;
    if (flag == 1) {
      run = receivebits(&s, 5);
      is_smaller = run % 3;
      run -= is_smaller;
      is_smaller--;
    }
    if (run > 0) {
      for (int k = 0; k < run; k += 3) {
        int c[3];
        receiveints(&s, 3, smallidx, sizesmall, c);
        i++;
        for (int m = 0; m < 3; m++) c[m] += prevcoord[m] - smallnum;
        if (k == 0) {
          for (int m = 0; m < 3; m++) { int tmp = c[m]; c[m] = prevcoord[m]; prevcoord[m] = tmp; }
          if (out >= natoms) return 0;
          for (int m = 0; m < 3; m++) xyz[out * 3 + m] = prevcoord[m] * inv;
          out++;
        } else for (int m = 0; m < 3; m++) prevcoord[m] = c[m];
        if (out >= natoms) return 0;
        for (int m = 0; m < 3; m++) xyz[out * 3 + m] = c[m] * inv;
        out++;
      }
    } else {
      if (out >= natoms) return 0;
      for (int m = 0; m < 3; m++) xyz[out * 3 + m] = thiscoord[m] * inv;
      out++;
    }
    smallidx += is_smaller;
    if (smallidx < FIRSTIDX || smallidx >= LASTIDX) return 0;
    if (is_smaller < 0) {
      smallnum = smaller;
      smaller = smallidx > FIRSTIDX ? magicints[smallidx - 1] / 2 : 0;
    } else if (is_smaller > 0) {
      smaller = smallnum;
      smallnum = magicints[smallidx] / 2;
    }
    sizesmall[0] = sizesmall[1] = sizesmall[2] = (unsigned)magicints[smallidx];
    if (s.err) return 0;
  }
  return out == natoms;
}

int xtc_read_last(const unsigned char *data, size_t len, xtc_frame *frame, float *xyz, int maxatoms, int *nframes) {
  rd r = {data, len, 0};
  int ok = 0, n = 0;
  float *tmp = malloc(sizeof(float) * 3 * (size_t)maxatoms);
  if (!tmp) return 0;
  xtc_frame f;
  while (r.pos < len) {
    if (!read_frame(&r, &f, tmp, maxatoms)) break;
    *frame = f; memcpy(xyz, tmp, sizeof(float) * 3 * (size_t)f.natoms);
    ok = 1; n++;
  }
  free(tmp);
  if (nframes) *nframes = n;
  return ok;
}

int xtc_read_frames(const unsigned char *data, size_t len, int natoms, int stride, int maxout,
                    float *xyz, float *times, float *boxes) {
  rd r = {data, len, 0};
  float *tmp = malloc(sizeof(float) * 3 * (size_t)natoms);
  if (!tmp) return 0;
  int n = 0, out = 0;
  xtc_frame f;
  if (stride < 1) stride = 1;
  while (r.pos < len && out < maxout) {
    if (!read_frame(&r, &f, tmp, natoms) || f.natoms != natoms) break;
    if (n % stride == 0) {
      memcpy(xyz + (size_t)out * 3 * natoms, tmp, sizeof(float) * 3 * (size_t)natoms);
      times[out] = f.time;
      memcpy(boxes + (size_t)out * 9, f.box, sizeof(float) * 9);
      out++;
    }
    n++;
  }
  free(tmp);
  return out;
}
