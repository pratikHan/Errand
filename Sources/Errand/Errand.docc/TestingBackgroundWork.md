# Testing background work

Test workers and flows in unit tests with `ErrandTesting`, then check the real thing on a device.

## Unit tests with ErrandTesting

The `ErrandTesting` product replaces everything Errand gets from the system:

| Real | Test double |
|------|-------------|
| `BGTaskScheduler` (``BGTaskSchedulerBackend``) | `SimulatedScheduler`: grant windows, expire them, crash or force-quit the app |
| The wall clock (``SystemWorkClock``) | `ManualClock`: time only moves when you say |
| Network, power, storage (``SystemConditionsMonitor``) | `SimulatedConditions` |
| Foreground and background (``SystemAppLifecycle``) | `SimulatedLifecycle` |

```swift
@Test func resumesAfterExpiry() async throws {
    let clock = ManualClock()
    let scheduler = SimulatedScheduler(clock: clock)
    let errand = try Errand(storeURL: temporaryURL, workers: workers, backend: scheduler, clock: clock,
                            conditions: scheduler.conditions, lifecycle: SimulatedLifecycle(), transfers: nil)
    errand.registerBackgroundTasks()
    let id = try await errand.enqueue(WorkRequest(ImportFeed.self))

    let report = try await scheduler.runBackgroundTask(.refresh)    // a 30-second window
    #expect(report.wasExpired)
    #expect(try await errand.info(for: id)?.state == .enqueued)

    await scheduler.forceQuit(errand)                              // relaunch with a new Errand on the same store
}
```

## Simulating launches on a device

`BGTaskScheduler` doesn't run tasks in the Simulator. On a device, enqueue some work, pause in the debugger,
and run:

```
e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateLaunchForTaskWithIdentifier:@"<bundle ID>.errand.processing"]
e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateExpirationForTaskWithIdentifier:@"<bundle ID>.errand.processing"]
```

Use `.errand.refresh` for a refresh window. Inside the app, ``Errand/Errand/simulateBackgroundLaunch(_:duration:)``
runs Errand's own window handling without involving the system.

## Device checklist

Before shipping, check on a real device:

1. Info.plist lists both identifiers, and `registerBackgroundTasks()` is called in `didFinishLaunching`
   (a missing identifier triggers an assertion in debug builds).
2. Enqueue work, simulate a processing launch: the work runs and the window completes.
3. Simulate a launch, then an expiration mid-run: the work goes back to `enqueued` with its checkpoint,
   and the next launch resumes it.
4. Kill the app mid-run from Xcode, relaunch: the work is recovered and finishes.
5. Force-quit from the app switcher, reopen: background requests are submitted again.
6. Enqueue an upload, background the app, and turn on Airplane Mode and back off: the transfer completes,
   and the work succeeds on the next run without uploading twice.
7. Enqueue work with `.network(.unmetered)`, switch to cellular: it waits; back on Wi-Fi it runs.
8. Leave work with a delay overnight with the device charging: it runs without opening the app.

`Examples/ErrandDeviceCheck` in the repository automates checks 2 to 5.
