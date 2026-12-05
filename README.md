# Spot

A fast, minimal launcher for macOS. Apps come first, then System Settings, then files. No web results, sports scores or contacts.

![Spot finding apps, settings, misspelled names, files by folder, and doing arithmetic](docs/demo.gif)

## Why

Spotlight mixes many kinds of results, so the app you want can sit below settings toggles, contacts or sports scores. Spot keeps a strict order: a matching app comes first, then System Settings, then your files.

![The query “cale” in Spotlight and in Spot. Spotlight lists a Privacy & Security setting first, then Calendar, then a football player. Spot lists the Calendar app first, then calendar files and folders.](docs/spotlight-vs-spot.png)

## Setup and preferences

On first launch Spot opens a short welcome screen. From there you can:

- grant access to Desktop, Documents, Downloads and iCloud Drive (macOS asks once per folder);
- take over ⌘Space (this turns off Spotlight's shortcut);
- start Spot at login.

Preferences (⌘, in the launcher, or type `spot preferences`) cover:

- the shortcut, and giving ⌘Space back to Spotlight;
- start at login;
- Liquid Glass or solid window style;
- which folders are indexed, and whether hidden files are included;
- the content-search prefix;
- rebuilding the index and forgetting learned picks.

Everything is also in `~/.config/spot/config.json`.

## Build and run

    ./build.sh                 # → build/Spot.app (signed with your Apple Development identity)
    open build/Spot.app        # press ⌥Space (or ⌘Space once Spotlight's shortcut is off)

## Keys

| Key | Action |
|---|---|
| ↩ or ⌘O | Open |
| ⌘1–9 | Open the nth result |
| ⌘↩, ⇧↩ or ⌘R | Reveal in Finder |
| ⌘Y | Quick Look (arrows keep moving through results) |
| ⌥↩, ⌥⌘C, or ⌘C with no text selected | Copy path |
| Tab | Browse into the folder (`~/Documents/`) |
| ↑↓, ⌃N/⌃P, ⌃J/⌃K | Move |
| ⌘↑ / ⌘↓ | First / last result |
| Esc | Clear, then close |
| ⌘W, ⌘Q, ⌘H | Close (Spot keeps running) |
| ⌘, | Preferences |

The search field has the usual text keys: ⌘A, ⌘C, ⌘X, ⌘V, ⌘Z, ⇧⌘Z, ⌥⌫, ⌘⌫, ⌘←/→, ⌥←/→, ⌃A/⌃E. `Spot --keytest` checks every key in this list by posting real key events into the app.

Type `quit spot` to quit, or `rebuild` to re-index from scratch.

## Query forms

- `cale` → Calendar. Apps get a large bonus; a fuzzy match only counts if its letter runs start on word boundaries.
- `vsc` → Visual Studio Code (word initials).
- `pref` → System Settings. `wifi`, `battery`, `true tone`, `dark mode` → the matching Settings pane or section, read from the panes' own search index. These always rank below a matching app.
- Typos are forgiven: `calnedar` → Calendar, `safri` → Safari, `screenshto` → Screenshot. One mistake is allowed for 5–7 letters and two for 8+, and a typo match always ranks below a correctly spelled one.
- `tmp spot` → the earlier words must name a parent folder or appear in the file name.
- `~/Doc/` or `/etc/` → browse a folder.
- `'some text` → search file contents with ripgrep.
- `2+3*4` → calculator; ↩ copies the result.
- What you pick is learned: typing the same query, or the start of it, ranks that pick first.

## How it stays fast

- The whole index (~1.5M entries here) is a set of flat columns in memory-mapped files, so it costs the process almost no memory (about 16 MB idle, 32 MB while typing nonstop, 35 MB during a full rebuild; macOS does not count mapped file pages, and Spot unmaps them again a few seconds after the launcher closes). Each query scans the columns in parallel on every core, with a 32-bit letter mask that rejects most names before any byte comparison. While you keep typing, each keystroke filters only the previous matches, remembered as one bit per entry. A query takes 1–6 ms.
- The index is built with `getattrlistbulk`: names, types and modification times come back in one syscall per batch instead of one `stat` per file, and iCloud placeholders are listed without being downloaded. A full build of the home folder takes about 5 s, against more than 160 s for `fd` on `~/Documents` alone.
- The index lives in `~/Library/Caches/me.boesen.spot/index.v4/` (one file per column) and opens in about 2 ms, since nothing is read or copied. At launch, FSEvents replays every change made since the last save, so no full rescan is needed. While running, changed folders are re-listed and patched in place within about a second. A rebuild writes straight into a new folder, so it never holds the index in memory either. One process owns the index at a time; a second one (for example `Spot --query` in a terminal while the app runs) gets a read-only view.
- Junk is never indexed: `node_modules`, `.git`, build output, `vendor`, `~/Library`, hidden files, and the insides of bundles like `.app` or `.xcodeproj`. All of this is set in `~/.config/spot/config.json`.

## Testing

    .build/release/Spot --bench          # per-keystroke timings + top result for sample queries
    .build/release/Spot --query "tmp spot"
    .build/release/Spot --watch-test     # create/rename/delete files and check live updates
    .build/release/Spot --rebuild
    build/Spot.app/Contents/MacOS/Spot --keytest   # every keyboard shortcut, via real key events

The demo GIF is recorded from a folder of placeholder files, so no real files appear in it:

    SPOT_DEMO_DIR=/path/to/demo-folder build/Spot.app/Contents/MacOS/Spot --record-demo docs

## License

MIT — see [LICENSE](LICENSE).
