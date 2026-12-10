# Changelog

Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), versions: [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [1.6] – 2026-12-10

Update the iMac.

Fixed:

- **Caps Lock no longer quits DuoDisplay.** Pressing Caps Lock while the iMac showed the MacBook (and sent its keyboard there) crashed the app. To recognize the volume and brightness keys, DuoDisplay turned every system-defined key event into an `NSEvent` on its event tap thread. For Caps Lock that conversion runs macOS's Caps Lock handling (the press-and-hold delay, switching to ABC), which may only run on the main thread, so macOS stopped the app. DuoDisplay now reads those keys straight from the event, without `NSEvent`.

## [1.5] – 2026-12-02

Update the iMac.

Fixed:

- **iMac Microphone: no more echo in calls.** People in a call on the MacBook heard themselves when the MacBook's sound played on the iMac. The call app can't cancel that echo, because the sound crosses the network twice and two clocks, so its delay keeps shifting. The iMac now removes it itself with Apple's voice processing (as in FaceTime), before the microphone signal leaves the iMac. It doesn't turn down the MacBook's sound and adds about 10 ms of delay. If voice processing can't start, the microphone runs as before, without it.

## [1.4] – 2026-12-01

Update both Macs, then install the microphone driver again on the MacBook (*Update…* next to *iMac Microphone*).

Latency:

- **Pointer (Second Display):** the iMac's own pointer now moves the moment the mouse moves and wears the MacBook's pointer image, instead of waiting for the MacBook's position. When the mouse rests, the MacBook's position corrects it (clamping, or the MacBook's own trackpad). `defaults write <bundle id> receiver.layerPointer -bool YES` on the iMac restores the old drawn pointer.
- **Video (Second Display):** nothing is drawn above the video any more, so macOS can show the stream window directly instead of compositing it.

Fixed:

- **iMac Microphone:** the iMac's microphone only switches on while an app on the MacBook really records from it. Before, an app that merely opened the device without recording (Chrome does this) kept it on, and the iMac's menu bar icon showed a microphone.
  An app that does record is now recognized reliably: the old check also missed recording apps, because macOS hands every running client to the driver as if it played into the device.

## [1.3] – 2026-11-30

Update both Macs, then install the microphone driver again (*Update…* next to *iMac Microphone*).

Security:

- **Allow the iMac to take control** (MacBook, on by default): turned off, the iMac can no longer switch the MacBook to Second Display mode or control it in Normal Use; only the MacBook starts the Second Display mode. The iMac's window says when it is off.
- **Menu bar:** the MacBook's icon shows when the iMac is controlling it, the iMac's icon when its camera or microphone run for the MacBook.
- **iMac Microphone:** only DuoDisplay can play into it. Before, any app on the MacBook could put sound into what call apps record. Install the driver again (*Update…*).
- **iMac Camera:** only DuoDisplay can feed it. Before, any app with camera access could push its own pictures into it.
- **Microphone driver install:** checked against the running app's signature (from a copy only root can change) before it goes to `/Library/Audio/Plug-Ins/HAL`.
- **Own builds** (`build.sh`) use the hardened runtime too, so no other program can load code into DuoDisplay and use its permissions.
- **iMac:** accepts only a small PNG as pointer image (no other image formats), and at most 8 connections waiting to authenticate.

## [1.2] – 2026-11-30

- **⌃⌥⌘D and ⌃⌥⌘P work even when another app or a system shortcut already uses them**: with the Accessibility permission, DuoDisplay now also reads the keys itself. Before, the shortcut could silently do nothing on one Mac. If it cannot work, the window says so.
- **Second Display:** the brightness keys change the iMac's screen while the pointer is on the extra display (before, they always changed the MacBook's), like macOS does for the display under the pointer.

## [1.1] – 2026-11-30

- **Check for Updates** in the window (section *Updates*): finds a newer release on GitHub, downloads it, checks its Developer ID signature and restarts into the new version. Own builds get a link to the download instead.

## [1.0] – 2026-11-26

First release:

- one Mac as a second display of another over Thunderbolt, switched with ⌃⌥⌘D
- move the pointer across the screen edge to control the other Mac
- picture-in-picture of the MacBook screen on the iMac (⌃⌥⌘P)
- MacBook sound on the iMac speakers, iMac camera and microphone as devices on the MacBook
- pairing with a code, encrypted control channel and media streams
- menu bar app in the current macOS design (Liquid Glass)
- universal app (Apple silicon and Intel), signed with a Developer ID and notarized; install with Homebrew: `brew install --cask lb26121/duodisplay/duodisplay`
- open source under the MIT license, with contribution guide, security policy and CI
