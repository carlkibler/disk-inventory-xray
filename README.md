# Disk Inventory X-Ray

An updated version of Tjark Derlien's Disk Inventory X for modern Macs running Apple Silicon. It visualizes disk space usage with treemaps, and this fork rewrites the app in SwiftUI with background scanning, safer deletion, and a layout focused on folder navigation.

- Original Disk Inventory X: <https://derlien.com/>
- Project status and clarification: <https://diskinv.github.io/>
- Repository this fork is based on: <https://github.com/diskinv/diskinv>

The original Objective-C application remains under `src/` for reference.

## Scanning

The file list shows folder names and measured sizes while the scan is still running.
Open a folder with its disclosure arrow or double-click it to focus the scan on its
largest children. This works for build directories and dependency caches too.
After a scan, the app keeps the breakdowns of the 2,048 largest folders, so opening
one of them does not read the disk again. A smaller folder is read when it is opened.
Click a column header to sort by name, kind, modification date, or size.

Use Command-Delete or choose Move to Trash while scanning, even inside a folder
that is still being measured. The app subtracts the bytes measured so far from
each enclosing folder and keeps scanning the rest. Free Space reflects what
macOS reports. Moving files to Trash usually frees space only once you empty it.

The scanner reads each directory's entries and metadata together with
`getattrlistbulk`, in bounded chunks, and can read separate directories in parallel.
That avoids a system call and a kernel vnode per file. It uses up to two readers on Macs with 8 GiB of RAM or
less or six active CPU cores or fewer, and up to four on larger Macs. With two
active cores or fewer it uses one reader. Each path contributes once to its parent.
The file list retains the largest 500 entries in each folder and rolls
the rest into an Other items row. A folder macOS did not allow the app to read shows a
lock, and the status bar counts the unreadable items and links to Full Disk Access.
For the main disk, space the scan cannot attribute is listed as two rows: the macOS
swap, boot, and update volumes, and Not Scanned, which covers protected folders and
local snapshots. Allocated size is attributed to each path, so hard links
can appear under multiple names and shared filesystem blocks can make the reclaimable
space differ from the displayed size.

Scans stay on the selected supported local volume. Choose an external disk
separately to scan it. iCloud and cloud storage folders are scanned for what is stored on this Mac and
listed under a plain name beside their path. Cloud placeholders are left offline, and
an online-only folder is marked skipped instead of being downloaded. A cloud file's logical size
can include data stored remotely.

Enable scan diagnostics in Settings before starting a scan to get a copyable local
report. It includes time to first results, the worker limit and largest batch,
the slowest directory chunk, and counts of visited and skipped entries, including
cloud locations left offline. The report omits paths and filenames.

## Scanner verification

Run `./run-tests.sh -parallel-testing-enabled NO -jobs 4` on Apple silicon.
The scan fixtures cover early results, hard links, symlinks, the largest items in a
wide folder, scope exclusions, cancellation, and opening a folder after its breakdown
has been evicted. Compare time to first rows, time to a measured folder, and total scan
time on the same local folders using the diagnostics report.

## Install

Grab the latest release from [this fork](https://github.com/carlkibler/disk-inventory-xray/releases). Unzip it and drag Disk Inventory X-Ray to `/Applications`.

Requirements: macOS 14 or later.

## Build from source

```sh
cd DiskInventoryX
./BuildRelease.sh
```

The release app is written to `DiskInventoryX/build/Build/Products/Release/Disk Inventory X-Ray.app`.

## Layout

- `DiskInventoryX/` — the SwiftUI application and release build script
- `src/` — the Objective-C app (NSDocument-based, AppKit)
- `treemap/` — the embedded `TreeMapView.framework`
- `NOTARIZATION.md` — the legacy Objective-C release recipe

Architectural notes live in [`CLAUDE.md`](CLAUDE.md).

## Credits

- **Tjark Derlien** — original author of Disk Inventory X (2003–2022)
- **Mahmoud Lababidi** — Apple Silicon port, Xcode 26 warning cleanup, Hardened Runtime fix, notarized release pipeline (2026)
- **Carl Kibler** — Swift rewrite improvements, resource-bounded scanning, and safer file management (2026)

## License

GNU GPL v3. See [`LICENSE`](LICENSE) and [`NOTICE.md`](NOTICE.md).
