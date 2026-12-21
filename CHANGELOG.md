# Changelog

All notable changes to Errand are listed here. The project follows [Semantic Versioning](https://semver.org).

## 0.1.0

The first release.

### Added

- **Work:** `WorkRequest` (one-time and periodic) with `Codable` input, constraints, backoff, tags and initial delay.
- **Workers:** the `Worker` protocol with `WorkResult` (`success`, `retry`, `failure`), `WorkContext` checkpoints,
  `WorkerRegistry` factories, and an `ErrorClassifier` for permanent errors.
- **Durability:** a SQLite store (WAL, `synchronous=FULL`) with crash recovery, pruning and schema versioning.
- **Retries:** linear or exponential backoff with jitter, `maxAttempts` and `maxAge`. Expiry and crashes don't count as attempts.
- **Chains:** `WorkChain` with fan-out and fan-in, outputs passed on as inputs, and `ChainFailurePolicy`.
- **Unique work:** `enqueueUnique` with `keep`, `replace` and `append`.
- **Constraints:** network (connected or unmetered), charging, battery not low and storage not low, checked
  before every run. `SystemConditionsMonitor` uses `NWPathMonitor`, `UIDevice` and the volume's free space.
- **Background execution:** `BGTaskSchedulerBackend` multiplexes all work onto one refresh and one processing task,
  and resubmits requests on launch.
- **Foreground execution:** due work runs while the app is active and finishes on borrowed time when the app
  leaves the foreground.
- **Transfers:** `UploadWork` and `DownloadWork` on a background `URLSession`, reattaching after relaunch.
- **Observation:** `updates(for:)`, `updates(taggedWith:)`, `updates(uniqueName:)`, `WorkMonitor` (`@Observable`)
  and `WorkMonitorObject`.
- **Debugging:** `history(for:)`, `runNow(_:)`, `simulateBackgroundLaunch(_:duration:)`, and the `ErrandUI`
  product with `ErrandInspector`.
- **Testing:** the `ErrandTesting` product with `SimulatedScheduler`, `ManualClock`, `SimulatedConditions` and
  `SimulatedLifecycle`.
- DocC documentation, and the `PhotoBackup` and `ErrandDeviceCheck` example apps.

### Verified

- On an iPhone (iOS 27.2.1) against the real `BGTaskScheduler`: background launches, chains, expiry and resume,
  kill and relaunch recovery, and resubmission of dropped requests (`Examples/ErrandDeviceCheck`).
- Launch recovery of 1,000 interrupted jobs: 10.5 ms on device.

### Known limitations

- No macOS background backend yet; on macOS, work only runs while the app does.
- `BGContinuedProcessingTask` isn't supported yet.
