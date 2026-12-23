# Notes (2026-12-23)

## Decisions
- Process tap, not an AudioServerPlugIn driver (owner's choice).
- Band filter width = 0.55 × spacing-matched Q × sin(w)/w. Measured; change only with the accuracy tests.

- Compression: fixed presets, no extra delay. A sudden bang gets through for a few ms before the gain
  drops; the limiter stops it clipping. Look-ahead would fix that at the cost of more delay.

## Verified on this Mac (macOS 14.8.5, Mac mini)
- `eqtests`; thread sanitizer run on the engine.
- Live, 2026-12-23: `--selftest` (+6 dB measured +5.98, strong compression +2.20) and `--systemtest`
  (no feedback) on a Bluetooth speaker with a microphone (INTEX ROAR 301, 44.1 kHz).
- Live: start, switch Mac mini Speakers <-> LG ULTRAWIDE, quit.
- Permission unanswered: no capture devices created, quit in 0.5 s.
- About 18% of one core with the window open and a tone playing.

## Not yet verified
- Processor load with the window closed.
- Compression by ear, and with protected streaming video (Netflix, Apple TV) captured at all.
- By ear; dragging sliders, import dialog and menu bar by hand.
- AirPods, sample-rate change, sleep/wake, other Macs, macOS 15+.

## Gotchas
- Without the recording permission, Core Audio calls block for 60 s, then "succeed" with silent audio.

## App icon
- `scripts/make_icon.sh` rebuilds `Resources/AppIcon.icns` from `Resources/icon-art.png` (`A` = sliders beside
  the symbol, default `B` = symbol behind them). Sizes of 64 px and under show the symbol only.
- The art was supplied by the owner, who asked for it to be published. Its original source isn't recorded.
