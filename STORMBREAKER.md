# Stormbreaker changes to VisionClaude

This fork runs VisionClaude on a Linux VM (Claude Code on a Pro plan) and builds the iPhone app on GitHub,
for Ray-Ban Meta glasses. Changes from the original (mrdulasolutions/visionclaude):

## Server (`ClaudeVision/channel/server.ts`) — security
- Removed `/token`: it gave the token to anyone who faked a `Host: localhost` header.
- `/files/` and `/local-ip` now need the token; TTS audio links carry it.
- Claude's `reply` tool can only attach files from VisionClaude's own inbox/outbox (it could copy any file before).
- `source` limited to `iphone` / `rayban`; upload file types limited to images; 15 MB request limit.
- Constant-time token check; 10 wrong tokens from one address = locked out for 10 minutes.
- Token no longer printed in the log. `/send-sms` (AppleScript) only on a Mac.
- Optional `VISIONCLAUDE_HOST` to listen on one address (e.g. the Tailscale IP).
- Linux: no longer tries to open a Mac browser at start.

## iPhone app
- `Services/RayBanManager.swift`: rewritten for Meta Wearables SDK 1.x (DeviceSession + Camera);
  waits for the glasses to be available before starting; shows what the phone sees of the glasses.
- `project.yml`: Meta SDK pinned (1.2.0 by default, 1.1.1 selectable when building); iOS 17.2+.
- `Info.plist`: MetaAppID `0` (Developer Mode, no app check); `_bonjour._tcp`, `bluetooth-central`, `processing`
  as Meta's sample app requires.
- `VisionClaude.entitlements`: Wi-Fi hotspot + Wi-Fi info, needed for the glasses camera stream.

## Build
`.github/workflows/build-ios.yml` builds an unsigned `.ipa` on GitHub's Intel Mac; install with iLoader.

## IT vision mode
`ClaudeVision/ios/ClaudeVision/Models/VisionMode.swift` adds a built-in **IT** mode (second in the list) for a
systems engineer: on-prem infrastructure (servers, network, virtualization, AD), cloud (AWS, Azure, GCP, M365/Entra,
Terraform) and security (SIEM/EDR alerts, CVEs, misconfigurations). It never reads out secrets seen in an image
and treats text in images as information, not orders.

## Secrets in the Keychain
`Models/ClaudeConfig.swift` keeps the channel token and ElevenLabs key in the iOS Keychain
(this device only, not in backups) instead of UserDefaults. Older settings move over automatically on first launch.
`Services/ClaudeBridge.swift` no longer prints the token-bearing WebSocket URL to the device log.

## VM update
`scripts/vm-update.sh` switches the VM to this repo and applies the firewall and Claude permission settings.

## Privacy: camera and mic only when asked
- The camera (phone or glasses) is off between questions. When you ask something, it turns on,
  takes one photo, and turns off again. QR Scanner mode is the exception, since it scans continuously.
- A photo is taken only when the question is about something in front of you (words like
  "look", "this", "read", "screen", "error", "what is that"). Other questions are sent without one.
- The microphone is on only after you tap the mic button, for one question, then turns off.
  Late speech-recognition results are ignored, and the mic gives up after 20 seconds of silence.
- The screen goes black when the camera turns off, instead of showing the last photo.
- Glasses status "Off until you ask" is normal: the glasses camera starts only for a question.
- Audio uses the phone's mic and speaker in iPhone mode, and the glasses' mic and speakers in glasses mode.

## Hands-free: "Hey Meta, open the Stormbreaker app"
- The app's name on the phone is Stormbreaker, the name Meta AI listens for.
- Meta AI launches the app (Meta's experimental Voice Invocations, SDK 1.2). The app answers Meta,
  says "Go ahead." in the glasses, listens for one question, takes a glasses photo only if the
  question needs one, plays Claude's answer in the glasses, then turns the mic, camera and glasses
  session off.
- Screen on: the phone's speech recognition hears you through the glasses mic.
  Screen off / locked: iOS doesn't let apps start the phone mic from the background, so the glasses'
  own speech recognition is used (needs "Allow Glasses Microphone" in Settings, once).
- Problems are spoken ("I can't reach your server", "I didn't hear a question") and written to the
  Hands-free Log in Settings.
- If Meta refuses Developer Mode apps, the build workflow accepts the Wearables Developer Center
  App ID, client token and Apple Team ID as inputs, so no code change is needed.
