<p align="center"><img src="docs/icon.png" width="128" alt="RateMatch icon"></p>

<h1 align="center">RateMatch</h1>

<p align="center">Your DAC follows Apple Music's sample rate, switched at the track boundary.</p>

A menu-bar app for macOS 14 or later that sets your DAC's sample rate to the rate of the track Apple Music is
playing. It changes the rate at the track boundary, so it doesn't cut into songs.

## Key features

- **Switches between songs, not inside them:** Restart, Resume or Immediate. Gapless albums stay gapless.
- **The right track's format:** a preloaded next track or a streaming dip never switches the current song.
- **Sample rate and bit depth,** matched to the track or fixed per device.
- **Picks up mid-song** at launch or on reload, without restarting the song.
- **Click the song to copy its Apple Music link.**
- **Native Swift, light and dark mode.** One network request (the link lookup); nothing cached.

<p align="center"><img src="docs/screenshot.png" alt="The RateMatch panel in light and dark mode: the playing track's format, the next track's, the output's, the rate and bit-depth choices, the switch mode and recent events; the dark panel shows the Link copied badge after a click on the song"></p>

<p align="center"><sub>The panel, opened from the menu bar (demo data); on the right, just after a click on the song copied its
link. Right-click the menu-bar item for a short menu with the same rate and bit-depth choices and Quit.</sub></p>

When the next track needs a different rate, RateMatch does one of three things (you choose in the panel):

| Mode | What happens |
| --- | --- |
| **Restart** (default) | Pause Music, switch, then play the song from 0:00. You hear a short silence and miss nothing. |
| **Resume** | Pause Music, switch, then continue where it paused. |
| **Immediate** | Switch without pausing. The DAC's short mute lands in the song's first second. |

## How it works

- **Track changes:** Music sends a `com.apple.Music.playerInfo` notification on every track change, play and pause.
  Its log also says when a track played to its end (`HandleItemDone`), when you seek or restart
  (`set positionInMS`), and when it queued the next track.
- **Track formats:** RateMatch reads Music's own log lines as they are written (`log stream`). Two kinds of
  lines carry a format:
  - **Stream player (Apple Music streams):** Music's stream player logs the version of each item it loads
    (such as `audio-alac-stereo-96000-24`) and the format of each item that starts playing. Each line names
    its player item, so RateMatch can tell which track it belongs to. This is the main source for streamed
    tracks, and it works when Music plays to AirPlay too.
  - **Decoder lines (library files, and as a fallback):** Music logs a track's format when it loads it, and it
    loads the next track early for gapless playback. So a format logged while a song plays belongs to the next
    song. RateMatch keeps it as advance notice instead of switching mid-song, which is LosslessSwitcher's
    issue #131.
- **Matching formats to tracks:** the log doesn't name the track, so RateMatch decides from the player items
  and from timing (`TrackFormatResolver`):
  - Music queues each item as *current* or *next* just before the stream player logs it. The *next* item
    becomes the current track when it starts playing; after a pick, the item that starts is the new track's.
    A stream-player format wins over the decoder lines.
  - Music streams adaptively: when the bandwidth drops, it moves a playing track to a lower version (192 kHz
    down to 48 kHz) and back up seconds later. RateMatch keeps the output at the track's rate, and macOS
    converts the lower version while it plays, so the song isn't interrupted. Only a better version within the
    track's first 10 s switches (a stream that started low).
  - At a natural track change, it uses the format Music preloaded, at once. Music's "played to its end" line
    marks the change as natural even after you scrubbed to the last seconds.
  - After a skip or a pick, a line logged up to 0.5 s before the notification, or after it until Music queues
    the following track (at most 3 s, the *fresh window*), belongs to the new track. Lines after Music queued
    the following track belong to that one.
  - When you restart a track (the back button, or dragging to 0:00), RateMatch reads its format again from
    the decoder line Music logs, and switches if the output is wrong. After any other seek it checks the same
    line, and corrects the rate only if it differs, keeping your place.
  - Library files can also be read through AppleScript. For streamed tracks its rate is library metadata and
    can be wrong (it has said 44.1 kHz for a 96 kHz track), so RateMatch asks it only when no log line gave
    the track's format.
- **Switching:** RateMatch sets the rate and the bit depth together, as one format change. It then waits until
  CoreAudio confirms the change, plus a per-device *settle time*. The bit depth follows the **Bit depth**
  setting:
  - *Highest* (default): the most bits the output offers at that rate. It carries 16- and 24-bit tracks
    unchanged, so only a rate change switches.
  - *Match the track*: the fewest bits the output offers that hold the track's (or the most, if none does). A
    change of depth alone then switches too, at the track boundary like a rate change.
  - A fixed depth: always that one, where the output offers it at that rate.

  Many USB DACs offer only 16- and 32-bit integer formats. A 24-bit track then plays in 32 bits, unchanged.
- **Changing the output mid-song** (in System Settings, Control Center or **Play through**): RateMatch switches
  the new device to the playing track's rate at once, without pausing. The device change has already
  interrupted the sound, so the DAC's short mute falls in that gap instead of later in the song. It leaves the
  device alone when matching is off, when Music has no track, or when **Switch rates on** names another device.

macOS has no exclusive mode that another app can give to Music: hog mode can only be claimed by the app that
plays. Bit-perfect playback comes from the settings below.

## Install

Download `RateMatch-<version>.zip` from [Releases](https://github.com/markmarkchen/RateMatch/releases), unzip
it, and move RateMatch.app to Applications. It runs on Apple silicon and Intel Macs with macOS 14 or later. Use
it from an admin account: RateMatch reads Music's log with `log stream`, which macOS allows only to admins.

The app is ad-hoc signed, not notarized, so macOS blocks its first launch. Open it once and click **Done**, then
click **Open Anyway** in System Settings → Privacy & Security. Or run
`xattr -dr com.apple.quarantine /Applications/RateMatch.app` before opening it.

1. Quit LosslessSwitcher and remove it from Login Items. Otherwise both apps change the rate.
2. On the first rate change, macOS asks whether RateMatch may control Music. Allow it.
3. In the panel, turn on **Open at login** if you want it there. From a shell (over SSH, too):
   `/Applications/RateMatch.app/Contents/MacOS/RateMatch --open-at-login on` (or `off`, `status`).

**Build from source** with the Command Line Tools (Xcode isn't needed):

```sh
scripts/build-app.sh       # builds build/RateMatch.app and build/ratematch-probe
swift test                 # 75 tests: log parsing, track/format matching, log replay, link lookup, rate choice, switch planning
cp -R build/RateMatch.app /Applications/
open /Applications/RateMatch.app
scripts/package-release.sh # a universal app (Apple silicon and Intel), zipped for a release
```

**Using it:**
- **Left-click** the menu-bar icon to open the panel. It shows the track and output formats and recent events,
  and has every setting.
  - Click the song to copy its Apple Music link. Music's change notification carries it. When RateMatch starts
    (or reloads) in the middle of a song, it looks the song up at once in Apple's iTunes Search API (sending
    its title and artist), so the link is ready before you click. It takes a result with the same title and
    artist, or else one of the same length to 0.05 s: a store names songs in its country's language (Music's
    "Wandering" is 流浪記 in the Taiwan store). If none matches, the click copies the title, artist and album
    instead. Links are kept only for the playing song: nothing is stored, and the lookup uses no disk cache.
  - When RateMatch starts while Music plays, it reads the song's format from Music's log: the log, read back to
    the track's start, goes through the same matching as live lines. If the output is at the wrong rate, it
    switches it and keeps your place. Reading the log takes about half a second per minute of it.
  - The **reload** button (↻, top right) does the same at any time.
  - Drag across the recent events to select several lines; Command-C copies them as plain text.
- The output's numbers are coloured by value, from cool to warm: cyan for 44.1 and 48 kHz (and 16-bit), green
  for 88.2 and 96 kHz (24-bit), amber for 176.4 and 192 kHz (32-bit), coral for 352.8 kHz and up.
- **Right-click** (or Control-click) it for a menu: Match the Track's Sample Rate, Match the Track's Bit Depth,
  the three modes, Play Through (the system output Music plays to), Sample Rate, Bit Depth, Menu Bar Icon
  (eight symbols or the short rate such as "96k"), Show Panel, Open at Login and Quit.
- **Play through** in the panel sets the system output, like Control Center → Sound.
- **Switch rates on** limits switching to one device; the default is any output that can switch.
- **Sample rate:** the *Match the track* checkbox turns matching on or off; turning it on switches to the
  current track's rate at once. The drop-down beside it shows the output's rate. Choosing a rate there sets it
  now and unchecks *Match the track*, so the rate stays.
- **Bit depth** works the same way. Its *Match the track* checkbox follows each track's bits; unchecking it goes
  back to *Highest*, the default. The drop-down beside it shows the output's depth. Choosing a depth there sets
  it now and for every later switch, where the output offers it at that rate, and unchecks *Match the track*.
  The bit-depth choice is kept per output device.

The build is ad-hoc signed, so after a rebuild macOS may refuse the Music permission. To reset it, run
`tccutil reset AppleEvents local.ratematch.RateMatch`, then allow it again.

## Measure first: the probe session

The timing rules are first guesses. A recorded session with your DAC sets them. Make the DAC the system output,
then find its name with `devices`:

```sh
build/ratematch-probe devices
build/ratematch-probe switch --device "<DAC name>" --rates 44100,96000,192000 --repeat 5
build/ratematch-probe timeline --raw ~/Desktop/ratematch.ndjson | tee ~/Desktop/ratematch.txt
build/ratematch-probe replay --since "2026-12-05 21:00:00"
build/ratematch-probe reload-check --since "2026-12-05 21:00:00" --after 20
```

- **`switch`** times each rate change until CoreAudio confirms it. It then restores the original format.
  Listen to how long the DAC stays muted after each change: that sets the settle time. Use rates the
  DAC offers (`devices` lists them); without `--device` it uses the system output.
- **`timeline`** prints one timeline of four things: Music's notifications, Music's format log lines, the
  output's rate and running state, and what RateMatch's resolver would decide. It runs until Ctrl-C. Terminal
  will ask to control Music, because the probe also reads `sample rate of current track`.

  While it runs:
  1. Let an album play through a few track changes.
  2. Skip to the next track.
  3. Click a track on an album at another rate.
  4. Use **Play Next** on a track at another rate.
  5. Play a downloaded or library file.
  6. Skip quickly through several tracks.

- **`replay`** feeds a past listening session through the current resolver: Music's log, read again with
  `log show`, and the track changes in RateMatch's trace file. It prints its decisions next to what the app
  decided then, so a change to the timing rules can be checked against real sessions.
- **`reload-check`** tests the panel's reload button on a past session: for every track, a reload `--after`
  seconds into it (the log read back from 30 s before the track's start) against a replay of the whole session
  up to that moment.

Send `~/Desktop/ratematch.txt` and `~/Desktop/ratematch.ndjson`. They answer three questions:
- Does the next track's format line come before the track change, and how early?
- How soon does a format line follow a picked track?
- Does Music log again after a rewind?

The test fixtures in `Tests/RateMatchCoreTests/ParserTests.swift` and `ResolverTests.swift` are lines and
sequences captured from Music on macOS 15.6.1.

RateMatch also writes every notification, Music log line and decision with millisecond times to
`~/Library/Logs/RateMatch.log` (rolled over at 5 MB), to check the timing from real listening.

The timing values can be changed without a rebuild (then restart the app):

```sh
defaults write local.ratematch.RateMatch freshWindow -float 3.0   # seconds; default 3.0
defaults write local.ratematch.RateMatch raceWindow -float 0.5    # seconds; default 0.5
defaults write local.ratematch.RateMatch lateWindow -float 0      # 0 turns late corrections off; default 0
```

## Settings for bit-perfect playback

- **Music:** volume at maximum; EQ, Sound Check, Sound Enhancer and Crossfade off; Dolby Atmos off or Automatic;
  Lossless on.
- **System Settings → Sound:** set *Play sound effects through* to *MacBook Pro Speakers*, so alerts don't reach
  the DAC.

Crossfade (and AutoMix) must be off. Otherwise the pause cuts into the overlap between songs.

## Layout

```
Sources/RateMatchCore/     pure logic, tested: FormatLogParser, TrackFormatResolver, PlayClock,
                           RateChooser, SwitchPlanner
Sources/RateMatchSystem/   CoreAudio devices and switching, the log stream, Music notifications and AppleScript
Sources/RateMatchApp/      menu-bar app: AppModel, SwitchCoordinator, StatusController (menu-bar item), PanelView
Sources/RateMatchProbe/    ratematch-probe
```

`RateMatch --snapshot panel.png [--dark] [--long-names]` renders the panel with demo data, to check the
layout. `RateMatch --showcase docs/screenshot.png` makes the picture at the top of this page. Neither touches
your settings.

The app icon is drawn by `scripts/make-icon.swift` (one sine wave, sampled sparsely before the track boundary
and densely after it). To change it: `swift scripts/make-icon.swift Resources/AppIcon.iconset`, then
`iconutil -c icns Resources/AppIcon.iconset -o Resources/AppIcon.icns`, and copy
`Resources/AppIcon.iconset/icon_128x128@2x.png` to `docs/icon.png`.

## Limits

- Music's log text is undocumented, and an update to Music can change it. The parser is one file, and the
  probe shows whether the text has changed.
- In Restart and Resume modes, up to a fraction of a second of the new song plays at the old rate before the
  pause.
- Lossy (AAC) tracks are ignored, so the current rate stays.
- Only Music is watched. Other apps (a browser playing YouTube, Spotify) play at whatever rate the output is
  at, and macOS resamples them. A rate change made for Music causes a short dropout in them.
- RateMatch acts on the system output, because Music always plays there. **Switch rates on → Only …** limits it
  to one device.

## License

MIT. See [LICENSE](LICENSE).
