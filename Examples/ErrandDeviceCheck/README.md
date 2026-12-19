# ErrandDeviceCheck

A small app that checks Errand against the real `BGTaskScheduler` on a device.

## Run it

1. Open `ErrandDeviceCheck.xcodeproj`, choose your team under *Signing & Capabilities*, and select a device.
   (Or build from the command line with `DEVELOPMENT_TEAM=<your team ID> -allowProvisioningUpdates`.)
2. Run the scripted self-test in two launches:
   ```sh
   xcrun devicectl device process launch --device <UDID> --terminate-existing \
       dev.errand.DeviceCheck.<TEAM> -resetStore -selfTest launch
   # The app checks enqueue → background launch → chain → expiry → resume, then kills itself mid-run.
   xcrun devicectl device process launch --device <UDID> dev.errand.DeviceCheck.<TEAM> -selfTest relaunch
   # It checks recovery, resubmission of the dropped requests, and resuming from the checkpoint.
   ```
3. Read the results, one `PASS`/`FAIL` line per check:
   ```sh
   xcrun devicectl device copy from --device <UDID> --domain-type appDataContainer \
       --domain-identifier dev.errand.DeviceCheck.<TEAM> --source Documents/errand-check.log --destination .
   ```
   The log also shows in the app's *Log* section.

The app triggers launches and expiry with `BGTaskScheduler`'s private debugging methods (the same ones the LLDB commands call).
That's fine for a test app but must never ship in a real one.

For a real-world check, tap *Quick job due in 15 min*, send the app to the background, and look again later: iOS decides when the window comes.
