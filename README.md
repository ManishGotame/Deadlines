# Deadlines

A tiny macOS menu bar app that lists your upcoming deadlines from Apple Calendar and Reminders.

**Website:** [deadlines.manishgotame.com.np](https://deadlines.manishgotame.com.np)

<img src="docs/demo.gif" alt="Animation: a reminder spoken to Siri on an iPhone appears in the Deadlines popup on a Mac" width="840">

The menu bar shows a calendar icon and a countdown to the next deadline (`14h`, `2d`, `⚠︎1 · 2d` when something is overdue). Click it for the full list, grouped into Overdue / Today / Tomorrow / Next 7 days / Later.

<img src="docs/screenshot.png" alt="Deadlines menu bar popup" width="400">

## Add deadlines from your iPhone

Say "Hey Siri, remind me to submit the database project tomorrow at 1". Siri saves it to Reminders, iCloud syncs it to your Mac, and Deadlines updates by itself. There is no phone app. All it needs is the same iCloud account on both devices.

## Features

- Reads events from any calendar in the Calendar app (iCloud, Google, Exchange…) and reminders with a due date.
- Pick which calendars and Reminders lists to watch in Settings.
- Click a row to open it in Calendar or Reminders. Hover and click ✓ to hide it from the list.
- Choose how far ahead to look (7–180 days) and whether to show overdue items.
- Optional launch at login.

## Choose what to watch

Tick calendars and Reminders lists in Settings, and everything lands in one list. This illustration shows Settings next to the list it produces:

<img src="docs/settings.png" alt="Settings with the University and Work calendars ticked, next to the combined list of deadlines" width="840">

## Build and run

Needs macOS 13 (Ventura) or later and Xcode or the Command Line Tools (`xcode-select --install`).

```bash
./build.sh
open Deadlines.app
```

Allow Calendar and Reminders access when macOS asks.

To keep it around, move it to Applications and turn on **Launch at login** in the app's Settings:

```bash
mv Deadlines.app /Applications/
open /Applications/Deadlines.app
```

After rebuilding, replace the copy in Applications. macOS may ask for permissions again, and you may need to re-tick Launch at login.

## Tip

Make a calendar named **Deadlines** in the Calendar app. On first launch the app watches only that calendar, so meetings stay out of the list.

## License

[MIT](LICENSE)
