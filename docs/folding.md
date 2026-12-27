# When and how much the app folds

## Charger and start

Folding needs the charger, unless "Only fold while charging" is off or you tap Start yourself. When the device is unplugged,
the CPU core writes a checkpoint and stops, and a GPU unit is paused. With "Start automatically when charging", folding
begins as soon as the charger is connected and the app is open. For GPU units that works only if StikDebug has started the
app.

## Processor cores

The CPU core gets one thread for each physical processor core. A CPU unit advances in steps, and all threads wait for the
slowest one in each. So every thread has to run at the same time as the others, and threads that iOS leaves waiting cost more
than they bring.

Next to a GPU unit, the CPU core gets two threads fewer. The thread that feeds the GPU needs a free processor about 3000
times a second, and the GPU stands still until it gets one. The CPU core's threads also get a fixed priority then, because
iOS would keep them on the efficiency cores otherwise ([details](cpu-cores.md#next-to-a-gpu-unit)).

The number of threads can't change while a core runs. When a GPU unit starts or ends, the CPU core therefore writes a
checkpoint and starts again with the other number. That is the only time the app does this by itself.

If one of the two units would miss its deadline when both fold, the Fold page says so after two minutes and offers to fold on
only one.

## Utilization and heat

"CPU folding utilization" and "GPU folding utilization" set the share of the time that each may work. The CPU core is
suspended for the rest of every 200 ms ([how](cpu-cores.md#stopping-pausing-slowing-down)), and MetalCL holds back the GPU's
work ([how](gpu-cores.md#pausing-and-slowing-down)).

iOS tells apps one of four thermal states: nominal, fair, serious, critical. With "Slow down when hot":

1. At "serious" (or "critical", as set), everything pauses in place.
2. When the device has been back at "fair" for 20 seconds, folding goes on with 5% less, but not below 30%.
3. The lower limits last until you change a setting or start the app again.

## The screen

Locking the device suspends the app, so the app keeps the screen on while it folds. After the time you set, it covers
everything with black (`Dimmer.swift`). On an OLED screen, black pixels are off. The live metrics numbers that stay on, when enabled, move around, so
that they don't burn in.

## In the background

iOS suspends an app shortly after it has left the screen.

**Without** "Continue folding while backgrounded", the CPU core writes its checkpoint in the time that iOS leaves it, and the
GPU unit is paused. The app also asks iOS for a background task on external power (`BGProcessingTask`). If iOS grants one, a CPU
unit folds until iOS ends it.

**With** "Continue folding while backgrounded", the app opens a picture-in-picture window that shows the metrics, which keeps the app running
(`Background.swift`). Two limitations remain:

- **CPU:** iOS ends an app whose threads are too busy in the background. So the CPU limit is at most 35% there. If iOS ended
  the app within five minutes regardless, the limit becomes much lower from then on.
- **GPU:** Apple doesn't promise GPU work in the background. The app pauses the unit, sends small pieces of work that nothing
  depends on, and resumes the unit once these have gone through for a while. If that went without a failure, the unit isn't
  paused the next times. If iOS refuses, it stays paused until the app is back on the screen.
  On devices that offer background GPU work officially, the app asks for that task (`BGContinuedProcessingTask`), which needs
  the entitlement `com.apple.developer.background-tasks.continued-processing.gpu`.

Closing the window stops folding.
