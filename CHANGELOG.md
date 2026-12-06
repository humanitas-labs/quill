# Changelog

## Unreleased

- Added macOS auto-record: quill starts recording when a call window appears
  (Zoom, Teams, Meet, Webex, Slack huddles, Discord, FaceTime) and stops when
  it goes away, gated behind `auto_record` in the config. Manual recordings are
  never auto-stopped.
- Made call detection enumerate every window instead of only visible ones.
  Minimized windows, windows on another Space, and windows behind a fullscreen
  app all belong to a live call; visible-only enumeration reported "meeting
  apps idle" mid-meeting and truncated recordings whenever the user switched
  away from the call.
- Made quill request the Screen Recording grant at startup. Window titles are
  gated behind it, so without the grant detection failed silently with no
  prompt to click.
- Added `quill list` for a quick index of past sessions and their transcript
  state.
- Added `scripts/sign-macos` and documented signing: TCC matches grants against
  the code signature's designated requirement, so an ad-hoc signature makes
  every rebuild a new app and drops permissions. Sign with a stable identity
  and grants survive rebuilds.

## 0.1.3 - 2026-08-04

- Fixed macOS route changes silently truncating capture: both tracks now have
  callback-progress health monitoring, route-change observation, and automated
  recovery that restarts a stalled track on the current audio route into a new
  numbered segment without touching audio already written.
- Introduced session metadata schema v2 (`tracks[].segments[]` with monotonic
  session-clock offsets, interruption records, and a
  complete/recovered/incomplete status); v1 sessions remain transcribable.
- Made the menu bar and notifications surface recovering, degraded, and
  incomplete capture instead of always showing a healthy recording, and
  carried the capture status into the readable transcript header.
- Added a deterministic macOS test suite covering the health state machine,
  recovery orchestration, stop races, schema compatibility, and
  offset-preserving transcript merges.
- Organized Quill as a multiplatform repository with native macOS, Windows,
  and Linux platform roots, stable macOS build scripts, and an explicit shared
  architecture boundary.

## 0.1.2 - 2026-08-02

- Made Windows WAV checkpoints durably order PCM and header updates so an
  interrupted recording remains decodable without declaring unwritten audio.
- Added subprocess crash tests that abort at every checkpoint boundary and
  verify the resulting files with an independent WAV decoder.

## 0.1.1 - 2026-08-02

- Fixed Windows capture startup so recording is reported only after the WAV
  file and WASAPI stream are ready.
- Resolved audio renderer processes to their user-facing application roots
  without broadening capture into shell, terminal, or service processes.
- Made process-loopback recording stop with a diagnostic when its target exits
  instead of silently continuing against an obsolete PID.
