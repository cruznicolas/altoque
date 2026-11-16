# Altoque

Instant file-name search for macOS, in the manner of
[Everything](https://www.voidtools.com) on Windows.

Press Cmd+Option+C, type, and every file in your home folder, `/Applications`
and every mounted drive is filtered as you type. External drives are indexed
too, including ExFAT and other non-APFS volumes that Spotlight handles poorly,
and the index follows changes live.

*Al toque* is Peruvian and Chilean Spanish for "right away".

- One Swift file, no dependencies, about 65 MB of memory for 650,000 files.
- Its own index: no Spotlight, no `mdfind`, no background database service.
- A full scan of a USB drive with 561,000 entries takes 12 seconds; the home
  folder takes under 2 seconds.
- Changes appear within about 2 seconds, through FSEvents.
- A drive's entries appear the moment it is plugged in and leave the moment it
  is unplugged.

## Install

Requires the Xcode Command Line Tools (`xcode-select --install`). Tested on
macOS 26.

```bash
git clone https://github.com/cruznicolas/altoque.git
cd altoque
./install.sh
```

The script builds the binary, copies it to `~/.local/bin/altoque` and registers
a launch agent (`local.altoque`) that starts it at login.

macOS asks for access to Documents, Desktop, Downloads and removable volumes
the first time. Full Disk Access for `~/.local/bin/altoque` covers all of them
in one grant. A rebuild changes the binary's signature, so after each rebuild
remove the Full Disk Access entry, add it again, and run
`launchctl kickstart -k gui/$(id -u)/local.altoque`.

## Use

| Key | Action |
|---|---|
| Cmd+Option+C | Show the window, or hide it |
| Up, Down, Page Up, Page Down | Move in the list while typing |
| Return | Open (the first row when nothing is selected) |
| Cmd+Return | Open Path: show in Finder with the item selected |
| Cmd+Y, or Space when the list has the focus | Quick Look; arrows move through the list, Space or Cmd+Y closes it |
| Shift+Up, Shift+Down, Shift+Page Up, Shift+Page Down | Add rows to the selection |
| Cmd+A (list focused) | Select all rows |
| Cmd+C | Copy the names of the selected rows, one per line |
| Cmd+Shift+C | Copy Full Name: the full paths of the selected rows |
| Cmd+Backspace (list focused) | Move to Trash |
| Escape, Cmd+W | Hide |

A click on a column header sorts the whole result list, not a slice of it.
Every time the window opens, the sort is Date Modified, newest first; a header
click lasts until the window hides. Rows drag out as files. Shift+click and
Cmd+click select more rows; the status line shows how many. When the search
field has selected text, Cmd+C copies that text.

### Right-click menu

Modelled on Everything's:

| Item | Does |
|---|---|
| Open | Opens with the default app |
| Open With | The default app first, then every app that can open the file, then Other… to pick any app |
| Open Path | Shows the item in Finder |
| Quick Look | Preview without opening |
| Copy Name | `report.pdf` |
| Copy Full Name | `/Users/you/Downloads/report.pdf` |
| Copy Path | `/Users/you/Downloads` (the folder, once per folder) |
| Copy File | The file itself, to paste in Finder or a mail |
| Move to Trash | Recoverable from the Trash |

### Status line

Left: the number of results and the selection. Right:

```
✓ Ready  ·  Mac 102k, live  ·  ⏏︎ USB 561k, live  ·  91 MB
```

- **✓ Ready** (green): every location has a full scan; changes are followed
  live. **⟳ Indexing** (orange): a full scan runs and results can be
  incomplete; the location shows `scanning 230k…`, counting up every second.
- **Mac** is the home folder and `/Applications` together; each external
  drive has its own item with ⏏︎, or `no external drive`.
- **live**: FSEvents keep the index current, so it is never more than about
  2 seconds old.
- Hovering shows each root with exact counts, when its last full scan ended
  and how long it took, and the time of the next 6-hour rescan.

### Query

| Query | Finds |
|---|---|
| `invoice 2026` | Names with both words, in any order |
| `*.pdf` | A word with `*` or `?` is a pattern for the whole name |
| `usb/ *.jpg` | A word with a slash looks at the full path |
| `photos/originals/ dsc` | Folders can be chained |
| `"price list"` | Quotes keep the space |

Case and accents are ignored: `peru` finds `Perú`.

## How it stays current

- **While a drive is mounted:** FSEvents reports each changed folder and that
  folder is read again within 2 seconds. This works on ExFAT drives too.
- **Drive plugged in:** its saved index shows at once and a full scan replaces
  it.
- **Drive unplugged:** its entries leave the list immediately.
- **Every 6 hours:** a full scan of everything, in case an event was lost.

The scan uses `getattrlistbulk`, which returns name, type, size and date for a
whole folder in one call, so no file is opened or stat-ed.

## What is indexed

- `~` without `~/Library`
- `/Applications`
- Every writable local volume under `/Volumes` (disk images and network
  shares are left out)

`node_modules`, `.git` and bundles (`.app`, `.photoslibrary`, ...) appear as
one entry; their contents do not. System litter (`.DS_Store`, `._*`,
`$RECYCLE.BIN`, `.Spotlight-V100`, ...) is left out. The lists are at the top
of `altoque.swift`.

## Memory

About 65 MB with 656,000 entries (footprint, steady). It rises to about 230 MB
for a few seconds during a full scan of a large drive, while the old and the
new index exist together.

The saved indexes are in `~/Library/Caches/altoque/`.

## Checks

```bash
./altoque --test "*.pdf" usb/
```

scans everything, prints the matches with timings and exits.

```bash
./altoque --snapshot /tmp/altoque.png "photos/ *.jpg"
```

draws the window into a PNG without taking the focus.

## Remove

```bash
launchctl bootout gui/$(id -u)/local.altoque
rm ~/Library/LaunchAgents/local.altoque.plist ~/.local/bin/altoque
rm -r ~/Library/Caches/altoque
```

## License

MIT
