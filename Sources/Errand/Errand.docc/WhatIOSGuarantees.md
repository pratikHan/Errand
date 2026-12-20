# What iOS guarantees, and what it doesn't

Errand can only be as reliable as the time iOS gives it. Here's exactly what you can and can't count on.

## What Errand guarantees

- **Nothing you enqueue is lost.** ``Errand/Errand/enqueue(_:)-(WorkRequest)`` returns only after the work is on
  disk (SQLite in WAL mode, `synchronous=FULL`). Crashes, kills, reboots and power loss don't lose it.
- **Interrupted work is picked up again.** Work that was running when the app died is put back in the queue
  on the next launch, and resumes from its last checkpoint.
- **Background time running out isn't a failure.** Expired work goes back in the queue without using up a
  retry. Only ``WorkResult/retry`` and thrown errors count against ``BackoffPolicy``.
- **Constraints are checked before every run**, and running work stops if they stop being met.
- **The same work never runs twice at the same time** in one app process.

## What iOS doesn't guarantee

- **When background time comes.** `earliestBeginDate` is a lower bound only. iOS decides when (and whether)
  to grant refresh and processing windows, based on battery, usage patterns and how often the app is opened.
  Work can wait hours. There's no way to run work at an exact time.
- **How long a window lasts.** Refresh windows are about 30 seconds; processing windows usually several minutes.
  Either can be cut short at any moment.
- **Anything after a force-quit.** When the user swipes the app away, iOS drops its pending background
  requests and cancels its background transfers until the app is opened again. Errand submits them again on
  the next launch, but nothing runs in between.
- **Low Power Mode and Background App Refresh.** If the user turns Background App Refresh off for the app,
  or Low Power Mode is on, iOS may grant no windows at all. Work then runs when the app is next in the foreground.

## What this means for your workers

- **Work is delivered at least once, not exactly once.** The app can die after a worker has done its job but
  before the result is saved; the work then runs again. Make workers idempotent: checkpoint progress, upsert
  instead of insert, and send idempotency keys to your server.
- **Keep each step short and checkpoint often**, so a run cut off after 30 seconds still makes progress.
- **Don't rely on timing.** If something must happen at a precise time, use a notification or your server.
