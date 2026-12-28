# Checking that a core calculates correctly

Folding@home's scientists rely on the results. The cores were tested on Macs and PCs, not on an iPhone behind a shim, or on
top of Wine, a translator and another OpenCL. So no core may send results until it has shown on this device that it
calculates correctly.

## The rule

The first completed unit of each core stays on the device until a Windows PC has calculated the same unit again and the
results match. This applies to each combination of core, version and device model. A new version of a core has to be checked
again, and so does the same core on another device model.

1. The page of the unit offers "Export ZIP for a Windows PC". The ZIP holds the unit, its results, and the scripts of
   `verify/`, but neither a core nor your passkey.
2. On the PC, `verify.bat` downloads Python, and the Windows version of the same core from Folding@home. It calculates the whole
   unit, which takes hours, and can be interrupted. Nothing is sent to Folding@home.
3. `verify.py` automatically compares the results and says MATCH or NO MATCH. `report.txt` has all numbers.
4. After MATCH, tap "The PC says MATCH" in the app. From then on this core's results can be submitted.

While a unit waits for its check, the app doesn't request another one of that kind by itself.

## What is compared

Two correct calculations of a unit don't have the same digits at the end. Processors round differently, for example because
they add in another order, and in molecular dynamics each difference grows until the atoms are somewhere else entirely. What
has to agree is

- **exactly:** the number of steps, frames and records, their times, and the atoms;
- **nearly:** everything that both calculate from the same state. For CPU units these are the energies of the first step
  ([details](#the-first-step-of-a-cpu-unit)). For GPU units they are the forces and the energy of the last state, compared with a calculation in double precision, and the
  lengths of the bonds that are held fixed;
- **on average:** energies, temperature, pressure or volume, and the structure of the water, over the whole run. The allowed
  difference comes from how much these values vary by chance.

### The first step of a CPU unit

GROMACS adds up the energies in single precision. The large ones are sums of millions of numbers, and their rounding depends
on how many numbers the processor adds at a time and on how many threads share the work. For the first step of the tested Work unit, the short-range Coulomb energy was -441,749 kJ/mol in double precision. The same core for Windows gives

| Threads | 4 numbers at a time (SSE4.1) | 8 numbers at a time (AVX2) |
| --- | --- | --- |
| 1 | -442,924 | -442,346 |
| 4 | -441,875 | -441,807 |
| 6 | -441,811 | -441,750 |

and an iPhone with 6 threads, which adds 4 numbers at a time, -441,808. The forces, and with them the motion of the atoms,
don't depend on these sums. So `verify.py` calculates the first step with Folding@home's core for older processors, and with
as many threads as the device has used. That leaves differences of about 0.001%, and 0.005% are allowed. The averages may
differ by as much as this rounding does between the two calculations.

### Duplicate frames

If a CPU core is cut off, for example because iOS ends the app, it resumes from its last checkpoint. What it has written
since then stays in its files, and it writes that again. This is so on every system: GROMACS doesn't shorten its files when
it is built for Folding@home (`prepareForAppending` in `handlerestart.cpp`), and the core for Windows does the same. Our
check only counts the frames written last. The app leaves the files as they are, because the core keeps
checksums of them.

## What it can't check

- Small errors that have no effect on the forces of the last state and are lost in the statistical variation. In a test with
  altered GPU results, the check noticed when the molecule's atoms were off by 0.002 nm at random in each frame.
- Errors that appear later, or only with other projects. The check covers only the first work unit for each core.
- Whether the user has really verified the results when they said they did.

GPU units have a second safeguard on the device itself. Before each unit, the GPU's double precision is
[compared with the processor's](gpu-cores.md#double-precision).
