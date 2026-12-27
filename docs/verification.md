# Checking that a core calculates correctly

Folding@home's scientists rely on the results. The cores were tested on Macs and PCs, not on an iPhone behind a shim, or on
top of Wine, a translator and another OpenCL. So no core may send results until it has shown on this device that it
calculates correctly.

## The rule

The first completed unit of each core stays on the device until a Windows PC has calculated the same unit again and the
results match. This applies to each combination of core, version and device model. A new version of a core has to be checked
again, and so does the same core on another model.

1. The page of the unit offers "Export ZIP for a Windows PC". The ZIP holds the unit, its results, and the scripts of
   `verify/`, but neither a core nor your passkey.
2. On the PC, `verify.bat` downloads Python, and the Windows version of the same core from Folding@home. It calculates the whole
   unit, which takes hours, and can be interrupted. Nothing is sent to Folding@home.
3. `verify.py` compares the results and says MATCH or NO MATCH. `report.txt` has all numbers.
4. After MATCH, tap "The PC says MATCH" in the app. From then on this core's results can be submitted.

While a unit waits for its check, the app doesn't request another one of that kind by itself.

## What is compared

Two correct calculations of a unit don't have the same digits at the end. Processors round differently, for example because
they add in another order, and in molecular dynamics each difference grows until the atoms are somewhere else entirely. What
has to agree is

- **exactly:** the number of steps, frames and records, their times, and the atoms;
- **nearly:** everything that both calculate from the same state. For CPU units these are the energies of the first step. For
  GPU units they are the forces and the energy of the last state, compared with a calculation in double precision, and the
  lengths of the bonds that are held fixed;
- **on average:** energies, temperature, pressure or volume, and the structure of the water, over the whole run. The allowed
  difference comes from how much these values vary by chance.

## What it can't show

- Small errors that have no effect on the forces of the last state and are lost in the statistical variation. In a test with
  altered GPU results, the check noticed when the molecule's atoms were off by 0.002 nm at random in each frame. It didn't
  notice when the whole molecule was 0.3% too large.
- Errors that appear later, or only with other projects. The check covers one unit.
- Whether the user has really done it: the app believes the tap.

GPU units have a second safeguard on the device itself. Before each unit, the GPU's double precision is
[compared with the processor's](gpu-cores.md#double-precision).
