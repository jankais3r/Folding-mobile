FOLDING@MOBILE: CHECK A WORK UNIT ON A WINDOWS PC

Your iPhone or iPad has completed its first work unit with one of the
Folding@home cores. This PC calculates the same unit again and compares the
results. If they match, the app may send the results of this core to
Folding@home.

You need
  - Windows 10 or 11 (64-bit) and an internet connection
  - for a GPU unit: a graphics card from NVIDIA or AMD, with its driver
  - for a CPU unit: a processor with AVX2 (most since 2015)
  - about 2 GB of free disk space

What to do
  1. Unpack the whole ZIP (right-click it, "Extract All").
  2. Double-click verify.bat. If Windows warns you, choose "More info" and
     "Run anyway".
  3. Wait. The whole unit is calculated, which takes hours, depending on the
     PC. You can stop with Ctrl+C or restart the PC. Start verify.bat again
     and it goes on from the last checkpoint.
  4. At the end it says MATCH or NO MATCH.
       MATCH:    on the iPhone or iPad, open Work Units, tap this unit, then
                 "The PC says MATCH".
       NO MATCH: don't confirm it. The file report.txt shows what differs.

The PC downloads Python and the core from their official servers into this
folder. Nothing is installed, and nothing is sent to Folding@home. When you
are done, delete the folder.
