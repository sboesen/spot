# Spot

A fast, minimal launcher for macOS. Apps come first, then System Settings, then files. No web results, sports scores or contacts.

## Build and run

    ./build.sh                 # → build/Spot.app (signed with your Apple Development identity)
    open build/Spot.app        # press ⌥Space (or ⌘Space once Spotlight's shortcut is off)

## Keys

| Key | Action |
|---|---|
| ↩ | Open |
| ⌘↩ | Reveal in Finder |
| ⌥↩ or ⌘C | Copy path |
| ⌘1–9 | Open the nth result |
| Tab | Browse into the folder (`~/Documents/`) |
| ↑↓, ⌃N/⌃P | Move |
| Esc | Clear, then close |
| ⌘, | Edit config |

Type `quit spot` to quit, or `rebuild` to re-index from scratch.

## Query forms

- `cale` → Calendar. Apps get a large bonus; a fuzzy match only counts if its letter runs start on word boundaries.
- `vsc` → Visual Studio Code (word initials).
- `pref` → System Settings. `wifi`, `battery`, `true tone`, `dark mode` → the matching Settings pane or section, read from the panes' own search index. These always rank below a matching app.
- Typos are forgiven: `calnedar` → Calendar, `safri` → Safari, `screenshto` → Screenshot. One mistake is allowed for 4–7 letters and two for 8+, and a typo match always ranks below a correctly spelled one.
- `tmp spot` → the earlier words must name a parent folder or appear in the file name.
- `~/Doc/` or `/etc/` → browse a folder.
- `'some text` → search file contents with ripgrep.
- `2+3*4` → calculator; ↩ copies the result.
- What you pick is learned: typing the same query, or the start of it, ranks that pick first.

## How it stays fast

- The whole index (~1.5M entries here) lives in memory as flat arrays. Each query scans it in parallel on every core, with a 32-bit letter mask that rejects most names before any byte comparison. While you keep typing, each keystroke filters only the previous matches. A query takes 1–6 ms.
- The index is built with `getattrlistbulk`: names, types and modification times come back in one syscall per batch instead of one `stat` per file, and iCloud placeholders are listed without being downloaded. A full build of the home folder takes about 5 s, against more than 160 s for `fd` on `~/Documents` alone.
- The index is saved to `~/Library/Caches/me.boesen.spot/index.bin` and loads in about 60 ms. At launch, FSEvents replays every change made since that save, so no full rescan is needed. While running, changed folders are re-listed and patched in place within about a second.
- Junk is never indexed: `node_modules`, `.git`, build output, `vendor`, `~/Library`, hidden files, and the insides of bundles like `.app` or `.xcodeproj`. All of this is set in `~/.config/spot/config.json`.

## Testing

    .build/release/Spot --bench          # per-keystroke timings + top result for sample queries
    .build/release/Spot --query "tmp spot"
    .build/release/Spot --watch-test     # create/rename/delete files and check live updates
    .build/release/Spot --rebuild

## License

MIT — see [LICENSE](LICENSE).
