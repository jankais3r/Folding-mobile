// Whether the GPU's doubles are right. Apple's GPUs have none, MetalCL makes them of integers
// (its kernellib/softfloat.cl); this device's processor has them in hardware. Both work on the
// same operands here, and every result has to be the same to the last bit.
#include "doubles.h"
#define CL_USE_DEPRECATED_OPENCL_1_2_APIS
#include <CL/cl.h>
#include <chrono>
#include <cmath>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>
#pragma STDC FP_CONTRACT OFF

namespace {

const char *source = R"(
#pragma OPENCL EXTENSION cl_khr_fp64 : enable
kernel void work(global const double *in, global double *out) {
  size_t i = get_global_id(0);
  double a = in[3 * i], b = in[3 * i + 1], c = in[3 * i + 2];
  global double *r = out + 8 * i;
  r[0] = a + b;
  r[1] = a - b;
  r[2] = a * b;
  r[3] = a / b;
  r[4] = sqrt(a);
  r[5] = fma(a, b, c);
  r[6] = (double)(float)a;
  r[7] = (double)convert_long_rtz(b);
}
)";
const char *const names[8] = {"a + b", "a - b", "a * b", "a / b", "sqrt(a)", "a * b + c", "float(a)", "long(b)"};

typedef uint64_t Bits;
double value(Bits x) { double d; memcpy(&d, &x, 8); return d; }
Bits bits(double d) { Bits x; memcpy(&x, &d, 8); return x; }

// Operands of any size, and those that go wrong first: long runs of ones or zeros, sums that nearly
// cancel, results half way between two doubles, the largest, the smallest, infinities and NaNs.
struct Operands {
  Bits s;
  static constexpr Bits sign = 1ull << 63, fraction = (1ull << 52) - 1;
  Bits next() { s ^= s << 13, s ^= s >> 7, s ^= s << 17; return s * 0x2545F4914F6CDD1Dull; }
  Bits significand() {
    Bits r = next(), m = next() & fraction, k = r >> 8 & 63, l = r >> 16 & 63;
    switch (r & 7) {
    case 0: return 0;
    case 1: return m & -(1ull << k) & fraction;
    case 2: return (m | ((1ull << k) - 1)) & fraction;
    case 3: return ((1ull << k) ^ (1ull << l)) & fraction;
    case 4: return ((1ull << k) - (1ull << l)) & fraction;
    default: return m;
    }
  }
  Bits number(int exponent) {
    static const Bits odd[] = {0, 1, fraction, fraction + 1, 0x7fefffffffffffffull, 0x7ff0000000000000ull, 0x7ff8000000000000ull, 0x3ff0000000000000ull};
    Bits r = next();
    if (r % 101 == 0) return odd[r >> 32 & 7] ^ (r & sign);
    int e = exponent < 0 ? (int)(next() % 2047) : exponent + (int)(next() % 65) - 32;
    return (r & sign) | (Bits)(e < 0 ? 0 : e > 2046 ? 2046 : e) << 52 | significand();
  }
  void fill(Bits *p) {
    Bits r = next();
    int near = r & 1 ? 1023 : r & 2 ? 64 + (int)(next() % 1900) : -1;
    Bits a = number(near), b = number(near), c = number(near);
    switch (r >> 8 & 7) {
    case 0: b = (a ^ (r & sign)) + (next() % 9) - 4; break;                                              // a - b cancels
    case 1: c = (bits(value(a) * value(b)) ^ (r & sign)) + (next() % 5) - 2; break;                       // a * b + c does
    case 2: a = bits(value(b) * value(c)) + (next() % 5) - 2; break;                                      // a / b is nearly exact
    case 3: a = bits(value(c) * value(c)) + (next() % 3) - 1; break;                                      // sqrt(a) is
    case 4: b = (a & ~fraction) - ((Bits)(50 + next() % 6) << 52) | (r & 4096 ? 0 : 1ull << next() % 52); break; // a + b is near a half
    case 5: { Bits q = bits(value(a) * value(b)); c = (q & ~fraction) + ((Bits)(next() % 121) - 60 << 52) | (r & 4096 ? 0 : significand()); break; }
    case 6: b = bits((double)(int64_t)next() * (r & 4096 ? 1 : 0x1p-40)); break;
    }
    p[0] = a, p[1] = b, p[2] = c;
  }
};

void expected(const Bits *p, double *r) {
  const double a = value(p[0]), b = value(p[1]), c = value(p[2]);
  r[0] = a + b, r[1] = a - b, r[2] = a * b, r[3] = a / b, r[4] = std::sqrt(a), r[5] = std::fma(a, b, c), r[6] = (double)(float)a;
  r[7] = std::fabs(b) < 0x1p63 ? (double)(int64_t)b : NAN; // other results are the processor's own choice
}

struct Failed : std::runtime_error { using std::runtime_error::runtime_error; };
void check(cl_int e, const char *what) { if (e != CL_SUCCESS) throw Failed(std::string(what) + " failed with " + std::to_string(e)); }

} // namespace

int fah_check_doubles(int millions, fah_event event) {
  auto say = [&](int wrong, const char *format, ...) {
    char s[4096];
    va_list a;
    va_start(a, format);
    vsnprintf(s, sizeof s, format, a);
    va_end(a);
    event(s, wrong);
  };
  try {
    const auto start = std::chrono::steady_clock::now();
    cl_platform_id p; cl_device_id d; cl_int e; cl_uint n = 0;
    check(clGetPlatformIDs(1, &p, &n), "clGetPlatformIDs");
    check(clGetDeviceIDs(p, CL_DEVICE_TYPE_ALL, 1, &d, &n), "clGetDeviceIDs");
    cl_context c = clCreateContext(nullptr, 1, &d, nullptr, nullptr, &e); check(e, "clCreateContext");
    cl_command_queue q = clCreateCommandQueue(c, d, 0, &e); check(e, "clCreateCommandQueue");
    cl_program g = clCreateProgramWithSource(c, 1, &source, nullptr, &e); check(e, "clCreateProgramWithSource");
    if (clBuildProgram(g, 1, &d, "", nullptr, nullptr) != CL_SUCCESS) {
      char text[2048] = "";
      clGetProgramBuildInfo(g, d, CL_PROGRAM_BUILD_LOG, sizeof text - 1, text, nullptr);
      throw Failed(std::string("the program does not build: ") + text);
    }
    cl_kernel k = clCreateKernel(g, "work", &e); check(e, "clCreateKernel");
    const size_t count = 1 << 19, threads = std::max(2u, std::thread::hardware_concurrency()) - 1;
    cl_mem in = clCreateBuffer(c, CL_MEM_READ_ONLY, count * 24, nullptr, &e); check(e, "clCreateBuffer");
    cl_mem out = clCreateBuffer(c, CL_MEM_WRITE_ONLY, count * 64, nullptr, &e); check(e, "clCreateBuffer");
    clSetKernelArg(k, 0, sizeof in, &in), clSetKernelArg(k, 1, sizeof out, &out);
    // Two batches in turn: the processor makes one and checks the last while the GPU has the other.
    struct Batch { std::vector<Bits> in, out; };
    Batch batch[2];
    for (Batch &b : batch) b.in.resize(count * 3), b.out.resize(count * 8);
    std::vector<Operands> make(threads);
    for (size_t t = 0; t < threads; t++) make[t].s = (std::chrono::system_clock::now().time_since_epoch().count() + t * 7919 + 1) * 0x9E3779B97F4A7C15ull | 1;
    std::vector<unsigned long> wrong(threads * 8);
    std::vector<std::string> first(threads);
    auto each = [&](const Batch *check, Batch *fill) {
      std::vector<std::thread> pool;
      for (size_t t = 0; t < threads; t++)
        pool.emplace_back([&, t] {
          for (size_t i = count * t / threads, end = count * (t + 1) / threads; i < end; i++) {
            if (check) {
              double r[8];
              const Bits *a = &check->in[3 * i], *got = &check->out[8 * i];
              expected(a, r);
              for (int o = 0; o < 8; o++) {
                if (got[o] == bits(r[o]) || (std::isnan(r[o]) && (o == 7 || std::isnan(value(got[o]))))) continue;
                if (!wrong[t * 8 + o]++ && first[t].size() < 400) {
                  char s[200];
                  snprintf(s, sizeof s, "%s for %016llx %016llx %016llx: %016llx, not %016llx\n", names[o], (unsigned long long)a[0], (unsigned long long)a[1],
                           (unsigned long long)a[2], (unsigned long long)got[o], (unsigned long long)bits(r[o]));
                  first[t] += s;
                }
              }
            }
            if (fill) make[t].fill(&fill->in[3 * i]);
          }
        });
      for (auto &t : pool) t.join();
    };
    each(nullptr, &batch[0]);
    const int rounds = std::max(1, (int)((millions * 1000000ull + count * 8 - 1) / (count * 8)));
    for (int i = 0; i < rounds; i++) {
      Batch &b = batch[i & 1], &other = batch[~i & 1];
      check(clEnqueueWriteBuffer(q, in, CL_FALSE, 0, count * 24, b.in.data(), 0, nullptr, nullptr), "clEnqueueWriteBuffer");
      check(clEnqueueNDRangeKernel(q, k, 1, nullptr, &count, nullptr, 0, nullptr, nullptr), "clEnqueueNDRangeKernel");
      cl_event done;
      check(clEnqueueReadBuffer(q, out, CL_FALSE, 0, count * 64, b.out.data(), 0, nullptr, &done), "clEnqueueReadBuffer");
      clFlush(q);
      std::vector<Bits> next(count * 3);
      Batch following; following.in.swap(next);
      each(i ? &other : nullptr, i + 1 < rounds ? &following : nullptr);
      check(clWaitForEvents(1, &done), "the GPU");
      clReleaseEvent(done);
      other.in.swap(following.in);
      if (i + 1 == rounds) each(&b, nullptr);
    }
    clReleaseMemObject(in), clReleaseMemObject(out), clReleaseKernel(k), clReleaseProgram(g), clReleaseCommandQueue(q), clReleaseContext(c);
    unsigned long bad = 0;
    std::string which;
    for (int o = 0; o < 8; o++) {
      unsigned long w = 0;
      for (size_t t = 0; t < threads; t++) w += wrong[t * 8 + o];
      if (w) which += std::string(which.empty() ? "" : ", ") + names[o] + ": " + std::to_string(w);
      bad += w;
    }
    const double took = std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count(), results = rounds * (double)count * 8 / 1e6;
    if (!bad) return say(0, "doubles: %.0f million results of the GPU are the processor's to the last bit (%.1f s)", results, took), 0;
    say(1, "doubles: %lu of %.0f million results of the GPU are wrong (%s)", bad, results, which.c_str());
    for (auto &f : first) if (!f.empty()) { say(1, "%s", f.c_str()); break; }
    return 1;
  } catch (const std::exception &x) {
    return say(1, "doubles: %s", x.what()), -1;
  }
}
