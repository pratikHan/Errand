# ``ErrandTesting``

Test doubles for everything Errand gets from the system, so background work can be tested in fast,
deterministic unit tests.

## Overview

Link `ErrandTesting` from your test target only. Pass its doubles to `Errand`'s initializer:
time only moves when you advance the ``ManualClock``; background windows start when you call
``SimulatedScheduler/runBackgroundTask(_:ignoringEarliestBeginDate:)``; and you can expire windows,
crash or force-quit the app, change the network, and move the app between foreground and background.

## Topics

### Scheduling

- ``SimulatedScheduler``
- ``SimulatedSchedulerError``

### Time

- ``ManualClock``

### The device and the app

- ``SimulatedConditions``
- ``SimulatedLifecycle``

### Version

- ``ErrandTestingInfo``
