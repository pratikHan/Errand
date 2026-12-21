# ErrandDeviceCheck

A small app that checks Errand against the real `BGTaskScheduler` on a device.

## Run it

1. Open `ErrandDeviceCheck.xcodeproj`, choose your team under *Signing & Capabilities*, and select a device.
   (Or build from the command line with `DEVELOPMENT_TEAM=<your team ID> -allowProvisioningUpdates`.)
2. Run the scripted self-test in two launches:
   ```sh
   xcrun devicectl device process launch --device <UDID> --terminate-existing \
       dev.errand.DeviceCheck.<TEAM> -- -resetStore -selfTest launch
   # The app checks enqueue → background launch → chain → expiry → resume, then kills itself mid-run.
   xcrun devicectl device process launch --device <UDID> dev.errand.DeviceCheck.<TEAM> -- -selfTest relaunch
   # It checks recovery, resubmission of the dropped requests, and resuming from the checkpoint.
   ```
   Optionally, time launch recovery of 1,000 interrupted jobs (NFR-5, target under 50 ms):
   ```sh
   xcrun devicectl device process launch --device <UDID> dev.errand.DeviceCheck.<TEAM> -- -selfTest benchmark
   ```
   Put `--` before the app's arguments so `devicectl` doesn't read them as its own options.
3. Read the results, one `PASS`/`FAIL` line per check:
   ```sh
   xcrun devicectl device copy from --device <UDID> --domain-type appDataContainer \
       --domain-identifier dev.errand.DeviceCheck.<TEAM> --source Documents/errand-check.log --destination .
   ```
   The log also shows in the app's *Log* section.

The app triggers launches and expiry with `BGTaskScheduler`'s private debugging methods (the same ones the LLDB commands call).
That's fine for a test app but must never ship in a real one.

For a real-world check, tap *Quick job due in 15 min*, send the app to the background, and look again later: iOS decides when the window comes.

## Last results

iPhone, iOS 27.2.1 (2026-12-21): launch phase 12/12 PASS, relaunch phase 5/5 PASS, benchmark 10.5 ms (Debug build).

With a free Apple developer account, the device must trust the developer profile
(*Settings › General › VPN & Device Management*), and holds at most 3 such apps.
