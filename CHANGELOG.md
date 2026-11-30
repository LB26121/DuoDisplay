# Changelog

Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), versions: [Semantic Versioning](https://semver.org/).

## [Unreleased]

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
