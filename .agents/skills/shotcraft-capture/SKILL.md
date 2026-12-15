---
name: shotcraft-capture
description: Verify ShotCraft clipboard capture, held Caps Lock, OCR and AI shortcuts on macOS and report the evidence to Hermes.
---

Run from the ShotCraft checkout in a logged-in macOS desktop session. Warn the user that a red and blue overlay will flash. Keep the general clipboard, system keyboard mappings and system volume untouched. Never attach screenshots, clipboard contents or raw logs.

1. Run `TEST_RUNNER_SHOTCRAFT_GUI=1 scripts/run-tests.sh ShotCraftCaptureTests HotkeyManagerTests CaptureSoundTests`. Require zero failures and zero skips. The AppKit test draws a synthetic fixture and sends mouse events to the overlay window. It checks a fresh PNG and TIFF on a unique pasteboard, a 160 × 96 crop, red and blue samples, dismissal, annotation tools and AI selection state.
2. For an authorized install, check local signing settings, build with `scripts/build-local.sh --release`, and verify the signature before running `scripts/build-local.sh --release --install --launch`. Verify with `codesign --verify --deep --strict /Applications/ShotCraft.app` and `pgrep -x ShotCraft`.
3. Read only the launch diagnostics with `/usr/bin/log show --last 2m --style compact --predicate 'process == "ShotCraft" AND eventMessage BEGINSWITH "ShotCraft "'`. Check the current PID for OCR, area, AI, screen and input equal to 1, sound equal to 0 and HID open equal to 0. Report missing Input Monitoring immediately. The user must grant it to ShotCraft and relaunch.
4. Ask for physical verification on a neutral document when the user can replace the clipboard. Check ⌘⇧1 for OCR, ⌘⇧2 for immediate image paste, and ⌃⇧2 for the AI panel. Cancel without sending. Hold Caps Lock with ⌘ and press 2, then draw an arrow. Release Caps Lock and confirm ⌘2 alone works normally even with the Caps LED on. Listen for shutter audio.

Return the request ID, commit, installed signature and process status, test counts, pixel checks, permissions, sound setting and remaining manual checks to Hermes through the authorized task channel. Distinguish synthetic events from physical input and the sound setting from an acoustic test.
