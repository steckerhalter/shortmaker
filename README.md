# Shortmaker

Shortmaker turns one long video into a series of short clips that fit
the length limits of social platforms such as YouTube Shorts, Reels or
TikTok: it cuts the recording into parts of customizable length
(default is 2:59, because most platforms have a 3min limit) and puts a
clean title card with title, part number and author in front of each
one, so the result can be uploaded as a series straight away.

The app is a small PySide6 (Qt 6) front-end for the included
command-line script `split-video.sh`, which can also be used directly
from the shell. The options are given on the command line.

With the app, pick a video, type the author, press **Start**. The
title is filled in from the filename and can be edited before
starting; the author is required because it appears on every card.

![Screenshot](screenshot.png)

## Requirements (Debian 13 / KDE)

```bash
sudo apt install python3-pyside6.qtwidgets ffmpeg
```

PySide6 is already available in Debian 13 (`python3-pyside6.qtwidgets`), so no
pip installs are needed.

## Run without installing

```bash
cd shortmaker
python3 shortmaker.py
```

You can also pass a video on the command line: `python3 shortmaker.py video.mp4`.

## Install for the current user

```bash
./install.sh
```

This copies the app and the script to `~/.local/bin/shortmaker/`, installs the
icon and a `.desktop` launcher, so **Shortmaker** appears in the KDE
application menu (and videos can be opened with it).

## What the app does

- Probes the video with ffprobe and shows duration, resolution and frame rate.
- Title defaults to the filename and can be edited before starting (used on the card and in the filenames).
- Requires an author before it starts.
- Runs `split-video.sh` in the background, shows its log and a per-part progress
  bar; **Cancel** stops the script and its ffmpeg children.
- Options mirror the script: skip start, max part length, card length, CRF,
  preset, plain black card, overwrite existing parts, output folder.
- Remembers the last used author, folder and options (QSettings).

## Files

| File | Purpose |
| --- | --- |
| `shortmaker.py` | the GUI |
| `split-video.sh` | copy of the splitter script used by the app |
| `shortmaker.svg` | application icon |
| `shortmaker.desktop` | launcher entry (for local runs) |
| `install.sh` | per-user install into `~/.local` |

If you change `split-video.sh` in the parent folder, copy it here (or re-run
`install.sh`) so the app uses the new version.
