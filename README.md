# zen-downloader

A CLI tool to download course videos from ZEN University (nnn.ed.nico).

## Requirements

- Ruby 3.x
- Chrome/Chromium (for headless browser)
- ffmpeg

## Setup

```bash
bundle install
```

Create config file at `~/.zen-downloader.yml`:

```yaml
username: your_email@example.com
password: "your_password"
download_dir: ~/Videos/ZEN
```

## Usage

```bash
# Download videos, reference materials and confirmation exercises from a course
./dl https://www.nnn.ed.nico/courses/COURSE_ID

# ... or just from a single chapter
./dl https://www.nnn.ed.nico/courses/COURSE_ID/chapters/CHAPTER_ID

# With options
./dl -p 4 https://...  # 4 videos at a time (default: 6)
./dl -o /path/to/dir https://...  # Custom output directory

# Reference materials (handouts/slides) as PDF
./dl --no-references https://...    # Videos only (skip reference PDFs)
./dl --references-only https://...  # Reference PDFs only (skip videos)

# Confirmation exercises / reports as JSON
./dl --no-exercises https://...     # Skip the exercise/report JSON dump

# Live lesson archives
./dl --no-trim-lessons https://...  # Keep the lead-in, the break and the trailing silence
```

Videos are saved as `NN_<title>.mp4`. The video segments (HLS) are
fetched in parallel, at most 12 at a time across all videos of the run,
into a temporary directory (`$TMPDIR`, default `/tmp`), and ffmpeg then
only joins them into the mp4. `-p` sets how many videos are processed at
once; it does not raise the 12-connection limit. A video needs about
twice its final size in temporary space while it is joined. Playlists
this does not support (encrypted, byte-range or unfinished ones) are
downloaded by ffmpeg directly, which is much slower; a line says so.
If a segment still fails after retries the video is not saved and the
next run tries it again.

Live lessons (ライブ授業) are downloaded from their archive once it is
published; a lesson that has no archive yet is skipped with a message and picked up by a later run.

Lesson archives are recorded with dead air around the lecture: about 10
minutes of silence before it and a few minutes after it, plus a 5-minute
break ("review time") in the middle with quiet background music and no
voice. By default all three are cut while downloading, without
re-encoding (cuts fall on the 3-second segment boundaries, and only
segments entirely inside a cut are dropped). The lead-in ends at the
archive's start offset from the lesson API, where the official player
starts, and is not downloaded at all. The rest is found by measuring the
loudness (RMS) of each second of the audio with ffmpeg: speech is around
-21 dB, the break music around -40 dB, so a second below -28 dB counts as
quiet. A quiet stretch of at least 10 seconds that runs to the end of the
recording is cut, keeping 2 seconds after it starts; any other quiet
stretch of at least 60 seconds is cut, keeping 2 seconds at each side.
This means any long quiet stretch is cut, not only the break: for
example a silent exercise, or a broadcast outage. If the measurement
fails, or the cuts would remove more than half of the video, only the
lead-in is cut and a warning is printed. After the downloads a line per
lesson says what was cut. `--no-trim-lessons` (for both `download` and
`sync`) keeps the whole recording; on-demand videos are never trimmed,
and neither are lessons that fall back to the direct ffmpeg download.
Videos already on disk are not changed.

Reference materials (handouts/slides) are downloaded as PDF by default,
alongside the videos. Slide-deck references become one slide per page;
HTML document references are captured via the browser's print-to-PDF.
Within a chapter, materials shared by multiple sections are downloaded
only once, also when a chapter is downloaded again (a re-run opens the
already saved materials once to recognise them).

Confirmation exercises (確認テスト) and reports (確認レポート) are saved as
`NN_<title>_確認テスト.json` / `NN_<title>_確認レポート.json` next to the
videos. The suffix comes from the section type, not from its title, and a
title that only names the kind (e.g. `【確認テスト】`) is left out:
`NN_確認テスト.json`. Each file captures the question
statement, choices, the user's submitted answer, correctness and any
explanation that ZEN renders for review.

## Output layout

Each chapter goes to `<download_dir>/<course>/NN._<title>/`. `NN` is the
chapter's position in the course, and `<title>` is the chapter title
without ZEN's own number (`09. `, `第1回 `), so `09. 課題資料読解８` and
`第1回 導入、2進法` become `09._課題資料読解８` and `01._導入、2進法`. The video
pipeline relies on this layout, whatever ZEN calls a chapter; a title with
a number in another form is kept whole (`01._Lecture_1_…`).

## Sync finished chapters

```bash
bin/zen-downloader sync              # Download every finished chapter not yet synced
bin/zen-downloader sync --dry-run    # Only list what would be downloaded
bin/zen-downloader sync -o /path/to/dir -p 4
bin/zen-downloader sync --no-trim-lessons    # Keep the whole lesson recordings
```

`sync` walks all enrolled courses and picks the chapters that ZEN reports as
finished (chapter progress status `passed`: videos watched, tests and report
done). Chapters still in progress are left alone. For each finished chapter
it downloads videos, reference PDFs and exercises (always all three), then
verifies that the download reported no problems and that every video
(`NN_<title>.mp4`) and exercise (`NN_<title>_確認テスト.json` etc.) file exists and is not
empty. Only then does it write `.zen-complete.json` into the chapter
directory, recording the course/chapter IDs and titles, the chapter's
number and title as used for the directory (`chapter_number`,
`chapter_display_title`), the completion time
the number of videos and of exercise files saved, and (`unavailable_sections`)
the titles of exercises/reports skipped because ZEN no longer serves them.
Chapters that already have this
marker are skipped, so a chapter downloaded earlier without `sync` only gets
verified and marked. An exercise or report whose API entry says
`content_available: false` is closed by ZEN (its page only shows a
permission message) and will not come back, so when no earlier run saved
it, it is skipped with a line saying so and is not required for the
marker. Videos have no such exemption. Do not rename or move the marker: other tools rely on
it to know a chapter is complete.

The run ends with a summary:

```
Sync summary
  completed: <course>/<chapter>
  failed: <course>/<chapter> (<issue kinds, or error class and message>)
  totals: completed=1 failed=1 already_complete=12 not_passed=3 unavailable=1
```

`unavailable` counts the exercises/reports skipped as no longer served in
this run (with `--dry-run` it comes after `would_download` and is 0).

Exit status is 0 when every finished chapter was completed (or there was
nothing to do) and 1 when any chapter failed or the run could not start
(config, login, course listing). A failed chapter gets no marker and is
retried by the next run.

## Other Commands

```bash
bin/zen-downloader list URL    # List chapters in a course or videos in a chapter
bin/zen-downloader login       # Test login
bin/zen-downloader version     # Show version
```

## License

GPL-3.0
