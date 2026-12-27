# Sift

A small Mac app for getting photos off an iPhone and cameras, picking the ones that matter, and storing them without wasting space. It's a prototype.

![Reviewing a group of four similar photos, with the likely best one starred](docs/review.png)

## Install

Needs an Apple silicon Mac (M1 or later) with macOS 15 or later.

1. Download the `.dmg` from the [latest release](https://github.com/samyou/sift/releases/latest).
2. Open it and drag Sift into Applications.
3. Open Sift and choose where your photos should live.

When there's a new version, an update button appears in the sidebar. You can also choose Sift → Check for Updates. Sift asks GitHub for the latest version once a day, which you can turn off in the same menu.

This is an early version. Keep your own backups, and don't erase a phone or memory card based on Sift alone.

## Build from source

Needs Xcode.

```bash
./build.sh
```

```bash
open Sift.app
```

The first time it opens, choose where your photos should live, such as a folder on an external drive.

## How it works

1. **Import.** Plug in an iPhone, camera or memory card, or choose a folder. Only new files are copied, into `Photos/year/day/camera`. The source is never changed.
2. **Review.** Similar shots taken close together are grouped, and the likely best one is starred.
3. **Finish.**
   - **Keep:** a full-quality copy goes into `For Google Photos`, ready to upload.
   - **Maybe:** JPEGs are shrunk to HEIC. The original is held for 30 days.
   - **Skip:** moved to `Held for 30 days`.

<img src="docs/finish.png" width="478" alt="The Finish step, showing what happens to keepers, maybes and skipped photos">

Nothing is deleted on its own. After 30 days, the app offers a button that moves held files to the Trash. Changing a choice before then and pressing Finish again brings the original back.

Everything stays sorted by day and camera:

![All photos, grouped by day and camera, with keepers and maybes marked](docs/library.png)

| Key | Does |
|---|---|
| `K` `M` `X` | Keep, maybe, skip |
| `Return` | Keep the best of the group, skip the rest |
| `←` `→` | Previous or next photo |
| `↑` `↓` | Previous or next group |
| `Space` | Play or pause a video |
| `Z` or click | Zoom |
| `⌘Z` | Undo |

## Make a release

Set the version in `VERSION`, then run:

```bash
./release.sh
```

This signs the app, has Apple notarize it and writes `dist/Sift-<version>.dmg`. The top of the script lists what it needs.

## Not done yet

- Importing over USB has been tried with an iPhone, but not with Live Photos or a camera. Memory cards and folders have been tested with generated samples.
- Uploading to Google Photos. For now, keepers are placed in a folder.
- A colour-corrected copy of S-Log video. Clips are labelled and kept as they are.
- A mirror to a second drive. Maybes exist only on the library drive.

## Code

- `Sources/SiftCore`: import, grouping, storing and shrinking. No interface code.
- `Sources/Sift`: the app.
- `Sources/sift-tool`: runs the engine from the command line, for tuning.
- `Tests`: run with `swift test`.

The library's catalog is `.sift/catalog.json` inside the library folder. Photo analysis uses Apple's Vision framework and runs on the Mac.

## License

[MIT](LICENSE)
