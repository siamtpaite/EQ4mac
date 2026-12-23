# Notes (2026-12-23)

## Decisions
- Process tap, not an AudioServerPlugIn driver (owner's choice).
- Band filter width = 0.55 × spacing-matched Q × sin(w)/w. Measured; change only with the accuracy tests.

- Compression: fixed presets, no extra delay. A sudden bang gets through for a few ms before the gain
  drops; the limiter stops it clipping. Look-ahead would fix that at the cost of more delay.

- Per-output settings: a never-seen output starts flat (safety over convenience). Bypass is global.
- Voice boost is its own centre-only stage in the engine, so it works in every channel mode.
- Low-volume mode: "normal" is the volume when first switched on, per output. Bass 0.3 dB per dB down
  (max 9), treble 0.1 (max 3), overall trim of half the bass lift to keep the limiter idle.

- "Hear only …" solos the curve being edited. Added because the owner expected choosing Left/Right or
  Mid/Side to change the sound. Never saved; ends on mode change, preset, reset, output change, EQ off
  and window close. Auto-gain holds still while it's on.

## Verified on this Mac (macOS 14.8.5, Mac mini)
- `eqtests`; thread sanitizer run on the engine.
- Live, 2026-12-23: `--selftest` (+6 dB measured +5.98, strong compression +2.20) and `--systemtest`
  (no feedback) on a Bluetooth headset with a microphone (INTEX ROAR 301, 44.1 kHz).
- Live: start, switch Mac mini Speakers <-> LG ULTRAWIDE, quit.
- Permission unanswered: no capture devices created, quit in 0.5 s.
- About 18% of one core with the window open and a tone playing.
- 0.2.0: `--selftest`, `--systemtest`, `--logintest`; output switching restored per-output settings;
  volume changes picked up on Mac mini Speakers and INTEX ROAR 301. About 24% of one core.

- 2026-12-23: `--channeltest` on INTEX ROAR 301: left/right and mid/side stay apart through live capture.
- 2026-12-23: `--channeltest` also passes for hear-only Left, Right, Mid and Side.
- 2026-12-23: the owner confirmed by ear that hear-only works on the INTEX headset.

## Not yet verified
- Left/right placement on physical speakers, by ear.
- Processor load with the window closed.
- Compression by ear, and with protected streaming video (Netflix, Apple TV) captured at all.
- Open at login across a real restart (does the window stay closed?).
- Voice boost and low-volume mode by ear.
- By ear; dragging sliders, import dialog and menu bar by hand.
- AirPods, sample-rate change, sleep/wake, other Macs, macOS 15+.

## Gotchas
- INTEX ROAR 301 (Bluetooth) reports 0 dB in `VolumeDecibels` at any volume. Read the slider position
  and convert it with `VolumeScalarToDecibels`.
- LG ULTRAWIDE reports no volume at all.
- Without the recording permission, Core Audio calls block for 60 s, then "succeed" with silent audio.

## App icon
- `scripts/make_icon.sh` rebuilds `Resources/AppIcon.icns` from `Resources/icon-art.png` (`A` = sliders beside
  the symbol, default `B` = symbol behind them). Sizes of 64 px and under show the symbol only.
- The art was supplied by the owner, who asked for it to be published. Its original source isn't recorded.
