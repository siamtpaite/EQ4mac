# EQ4mac

A system-wide equalizer for macOS 14.2 and later: 12, 24 or 36 bands, applied to everything your Mac plays.
No driver, no admin password, nothing added to your list of sound outputs. Free and open source.

![The EQ4mac window with 36 bands](docs/screenshot.png)

*The sound graph in this picture uses sample data.*

> **Early release.** It has been run on one Mac only (Mac mini, macOS 14.8.5). Start with your volume
> low. If anything sounds wrong, quit from the menu bar icon and your sound goes back to normal.

## Why I built this

I couldn't find a really usable equalizer for macOS that was totally free, so I built one myself. Here it
is, open source, so the whole community can help with "giving" it to the public.

Contributions are welcome: [report a bug or suggest an idea](https://github.com/siamtpaite/EQ4mac/issues),
or send a pull request. Testing on a Mac other than a Mac mini is a great place to start.

## Install

1. Download the `.dmg` from the [latest release](https://github.com/siamtpaite/EQ4mac/releases/latest).
2. Open it and drag **EQ4mac** onto **Applications**.
3. Open EQ4mac. macOS blocks it the first time, because it isn't notarized (checked by Apple).
   If you trust it: **System Settings → Privacy & Security → Open Anyway**.
4. Press **Turn EQ on** and click **Allow** when macOS asks to record system audio. That is how the
   app gets your Mac's sound to equalize. Nothing is saved or sent anywhere.

If you clicked "Don't Allow": System Settings → Privacy & Security → Screen & System Audio Recording.

Needs macOS 14.2 or later on an Apple silicon Mac (M1 or newer). There is no iPhone or iPad version.

## Build it yourself

```bash
scripts/build_app.sh        # makes build/EQ4mac.app
open build/EQ4mac.app
scripts/make_dmg.sh         # makes build/EQ4mac-<version>.dmg
```

Needs Apple's Command Line Tools (`xcode-select --install`). Full Xcode isn't needed.

The app is only signed for local use, so **every rebuild makes macOS ask for permission again**.

## What's in it

- 12 / 24 / 36 bands, evenly spaced from 20 Hz to 20 kHz. (Not "ISO" bands; ISO third-octave has 31.)
- Sliders are corrected so overlapping filters add up to what you set (within about 0.2 dB when all match).
- Stereo, Left/Right and Mid/Side (centre vs. sides). Choosing a mode only splits the sliders: the sound
  changes when you move them. Press **Hear only …**, just under **Editing**, to listen to the side you're editing on its own.
- **Compression** for films (Off / Light / Medium / Strong): lifts quiet sound, softens loud sound.
  Also in the menu bar. See below.
- **Presets** you name ("Film", "Music"), with settings remembered for each output. See below.
- **Voice boost** and **Low-volume mode** for films and late nights. See below.
- **Open at login**, starting quietly in the menu bar.
- Pre-amp ±24 dB, a peak limiter that's always on, and optional auto-gain that evens out loudness.
- Live spectrum, before and after.
- Import AutoEQ (`ParametricEQ`, `FixedBandEQ`, `GraphicEQ`) and REW filter-settings text files,
  either onto the sliders or as the file's exact filters.
- Menu bar icon; closing the window leaves the EQ running. Follows you when you change outputs.

## Compression

| Level | A whisper | Dialogue | An explosion | Good for |
|---|---|---|---|---|
| Off | unchanged | unchanged | unchanged | Music, full cinema range |
| Light | a bit louder | unchanged | a bit softer | Daytime films |
| Medium | clearly louder | unchanged | clearly softer | Most TV and films |
| Strong | much louder | unchanged | much softer | Late at night |

"Dialogue" means the usual level of film speech. Louder material, such as many YouTube videos,
gets turned down somewhat.

- Keep the video player's own volume slider high and set loudness with your speaker or monitor volume.
  A low player volume makes everything look "quiet" to the compressor.
- Silence and very faint hiss are not lifted.
- It runs after the EQ and before the limiter. **Bypass** switches it off along with the EQ.

## Presets and outputs

- **Save as…** stores the sliders, channel mode, pre-amp, compression and the two switches under a name.
- With **Remember settings for each output** on (the default), speakers, monitor and headphones each
  get their own settings back. An output EQ4mac hasn't seen before starts flat, so a bass boost meant
  for small speakers doesn't land on your headphones.

## Voice boost and low-volume mode

- **Voice boost** lifts speech by about 5 dB, only in the centre of the sound (what left and right
  share). Centred music is lifted too.
- **Low-volume mode** adds bass and a little treble as you turn down, because ears lose them at low
  levels. Set your usual volume first, then switch it on: that level counts as normal and nothing is
  added there. **This is my normal volume** resets it. At most +9 dB of bass and +3 dB of treble; the
  overall level drops a little more at the same time so the added bass doesn't distort.
  The amounts are approximate and not tuned to your speakers.
- Low-volume mode needs an output that tells macOS its volume. Many HDMI and DisplayPort monitors don't.
- Turn **Open at login** on only after dragging EQ4mac into Applications.

## How it works

Core Audio "process tap" (captures all other apps, muting their direct output only while EQ4mac reads it)
+ a private aggregate device (capture and real output on one clock) → C audio callback → your speakers.

| Folder | What |
|---|---|
| `Sources/EQCore` | Real-time audio: filters, crossfade, compressor, limiter. C, no allocation or locks. |
| `Sources/EQKit` | Filter design, slider correction, importer, capture set-up, app state. |
| `Sources/EQ4mac` | Window, menu bar, self-tests. |
| `Sources/eqtests` | Tests (no sound, no permission needed). |

## Testing

```bash
scripts/swiftpm.sh run -c release eqtests
# live checks on the real audio path (need the permission):
open -W -n build/EQ4mac.app --args --selftest "$PWD/build/selftest.txt"      # silent
open -W -n build/EQ4mac.app --args --systemtest "$PWD/build/systemtest.txt"  # quiet beep
open -W -n build/EQ4mac.app --args --channeltest "$PWD/build/channeltest.txt"  # silent, left/right and mid/side
```

Quit EQ4mac before running the live checks. Use `scripts/swiftpm.sh` instead of `swift`: it works around
leftover files in an older Command Line Tools install.

## Limits

- Surround sound is mixed down to stereo.
- Can't use a combined (aggregate or multi-output) device as the output.
- Adds a little delay (about 13 ms on the built-in speakers).
- Permission checking uses a private macOS function, so this isn't suitable for the App Store as is,
  and a future macOS update could change how it behaves.

## What has and hasn't been checked

Checked on a Mac mini, macOS 14.8.5: the automated tests; live capture and playback; switching between
built-in speakers, an LG monitor and a Bluetooth headset; reading volume changes on the built-in speakers
and the headset; **Hear only**, by ear, on the headset; adding and removing the login item. Processor use was about 24% of one core with the
window open and sound playing.

Not checked: other Macs, macOS 15 or newer, AirPods, sleep/wake, sample-rate changes, copy-protected
video (Netflix, Apple TV), an actual restart with Open at login on, and how compression, voice boost and
low-volume mode sound.

[Bug reports](https://github.com/siamtpaite/EQ4mac/issues) are welcome. Please include your Mac model,
macOS version and output device.

## License

[MIT](LICENSE). EQ4mac is an independent project, not affiliated with eqMac, AutoEQ, REW or Apple.
