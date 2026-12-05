# Releases

What was actually shipped, and how to recognize it.

The binaries themselves aren't in git — see the note in `.gitignore`. They live
in `dist/` locally and on the release page. This file is the record that ties a
version to the exact bytes Apple notarized, which matters because a release can
never be rebuilt: signing stamps a fresh timestamp and notarization issues a
ticket for that binary alone, so a rebuild of identical source produces a
different artifact that these hashes will not match.

To check a DMG is one of ours:

```
shasum -a 256 Mezzanine-1.0.dmg
spctl -a -vvv -t open --context context:primary-signature Mezzanine-1.0.dmg
xcrun stapler validate Mezzanine-1.0.dmg
```

The last two should report `accepted / Notarized Developer ID` and a working
staple. They're the checks that matter — a matching hash only says the file is
unaltered, while those say Apple vouched for it.

---

## 1.1.3 (4 December 2026)

Right-clicking an icon in the strip works. It used to do nothing; now a
right-click or Control-click, or VoiceOver's Show Menu, is passed on to the
hidden icon itself, so an app whose right-click does something different from
its left behaves as it does on the menu bar (Amphetamine starts or ends a
session). Left clicks still open the mirrored menu under the strip.

Developer ID signed, notarized and stapled. Verified from a quarantined copy.

| | |
|---|---|
| Marketing version | 1.1.3 |
| Build | 6 |
| Minimum macOS | 26.0 |
| File | `Mezzanine-1.1.3.dmg` (1.7 MB) |

**Hashes**

```
DMG  sha256  366d291321b1a97d053a21c5d16a235ea699aabaeede62caac77b62e9b29cb9c
DMG  cdhash  db455820f369c54ffd75a9cc64dbc4f5bf99f9ab
app  cdhash  4d35af908d4eda6e7a6ce2ac3c4ec262ab1c9616
```

**Notarization:** two submissions, because the app and the disk image are
separate artifacts:

```
8bec0af6-66fa-461d-95a2-756f915516f4   Mezzanine.zip   Accepted   app
d1452412-2216-4c10-8d4a-11c6e0987e3a   Mezzanine-1.1.3.dmg   Accepted   shipped
```

Signature timestamps: app `2026-12-04 20:31:45`, DMG `2026-12-04 20:32:08`.

## 1.1.2 (30 November 2026)

Hidden icons are found that 1.1.1 missed: macOS 26 can leave an icon undrawn
in a slot that fits beside the notch (Amphetamine, with an empty gap where its
icon belongs), so Mezzanine now also asks the window server which icons it is
drawing. A Live Activity that overflowed is no longer listed twice. Mirrored
menus show custom views and headers as grayed-out labels instead of dead
entries, keep unreadable submenus as submenus, and hide Option alternates until
Option is held. Clicking the chevron closes an open strip, the keyboard
selection survives items leaving the strip, and Quit is reachable from
VoiceOver. Plus fixes from a full review of the scanner and release script.

Developer ID signed, notarized and stapled. Verified from a quarantined copy.

| | |
|---|---|
| Marketing version | 1.1.2 |
| Build | 5 |
| Minimum macOS | 26.0 |
| File | `Mezzanine-1.1.2.dmg` (1.7 MB) |

**Hashes**

```
DMG  sha256  fb9a1f76a7fef491db4e153c0559dd738eb170c7abe54f0341c33375eb18b17e
DMG  cdhash  384286782b19c89a75d1de1df4ebf0495d3a4cb9
app  cdhash  7c183ea94504f7881b7f4ffbd1415b2109354b55
```

**Notarization:** two submissions, because the app and the disk image are
separate artifacts:

```
3e3e74d2-e86b-4e98-8d01-c77edd61e82f   Mezzanine.zip   Accepted   app
a5a2c039-81f7-4167-b187-7b00ec267bb2   Mezzanine-1.1.2.dmg   Accepted   shipped
```

Signature timestamps: app `2026-11-30 12:49:03`, DMG `2026-11-30 12:49:31`.

## 1.1.1 (29 November 2026)

Two follow-ups found while testing 1.1 on a real menu bar. VoiceOver now knows
which icon in the strip is selected: the selected cell carries the "selected"
trait and VoiceOver's cursor follows it as the arrow keys move. Locking the
screen closes the strip and pauses scanning, as display sleep already did.

Developer ID signed, notarized and stapled. Verified from a quarantined copy.

| | |
|---|---|
| Marketing version | 1.1.1 |
| Build | 4 |
| Minimum macOS | 26.0 |
| File | `Mezzanine-1.1.1.dmg` (1.7 MB) |

**Hashes**

```
DMG  sha256  1b5e0983185a4714cd95ee4c0de9e0257dfd80f23b4d5eaf098eae185b5f2560
DMG  cdhash  593b1c5016a6faa535be4962b236298bf264231f
app  cdhash  88df64468486529f48c6fa376ce19959ae30fa5e
```

**Notarization:** two submissions, because the app and the disk image are
separate artifacts:

```
949713cd-d78d-4f2e-98ef-6383e1ae82bd   Mezzanine.zip   Accepted   app
2cebca41-1472-452f-b01a-8dc2304bf0c6   Mezzanine-1.1.1.dmg   Accepted   shipped
```

Signature timestamps: app `2026-11-29 10:48:06`, DMG `2026-11-29 10:48:29`.

## 1.1 (29 November 2026)

Fixes from a full review of 1.0. Hidden icons are detected more reliably:
icons covered by the frontmost app's menus now count, every item is measured
against the display that holds the menu bar, and a slow app no longer makes
icons blink in and out. The strip updates while open, sizes glyphs at their
natural size, closes on Escape, an app switch or a Space change, matches the
menu bar's light or dark tone, and works from the keyboard and VoiceOver.
Mirrored menus show image-only and custom-view entries, mixed states and
shortcuts on keys like Delete and the arrows, and choosing an entry from a menu
the app has since rebuilt still works. Scanning pauses while the displays
sleep. The app icon's shadows now fall below the artwork.

Developer ID signed, notarized and stapled. Verified from a quarantined copy.
Never published: testing on a real menu bar turned up the two follow-ups in
1.1.1, which superseded it the same day. The artifact is kept locally under
`dist/superseded/1.1/`, since it can't be reproduced.

| | |
|---|---|
| Marketing version | 1.1 |
| Build | 3 |
| Minimum macOS | 26.0 |
| File | `Mezzanine-1.1.dmg` (1.7 MB) |

**Hashes**

```
DMG  sha256  2fca6e96b748e88f60903ad98573f6dbf8fbe5de20fa6573e3534e8bc4c3430e
DMG  cdhash  4c1ff32742fac6eea39817f3eec0ed1efe8aa798
app  cdhash  908fc206265149b5d3c3da63be935ca2d3ab8afb
```

**Notarization:** two submissions, because the app and the disk image are
separate artifacts:

```
8ba25292-ab99-475f-b987-e9df2f9b3658   Mezzanine.zip   Accepted   app
749c21e8-b3bc-48ea-acce-be258760e521   Mezzanine-1.1.dmg   Accepted   shipped
```

Signature timestamps: app `2026-11-29 03:18:52`, DMG `2026-11-29 03:19:15`.

**Notes.** Produced by `scripts/release.sh` end to end from clean, run from the
agent-ui daemon with the App Store Connect API key passed directly
(`NOTARY_KEY_ID` / `NOTARY_ISSUER`), because that process can't read the
keychain profile.

## 1.0 — 29 July 2026

First public release. Developer ID signed, notarized and stapled. Verified from
a quarantined copy, which is the only state in which Gatekeeper actually
engages.

| | |
|---|---|
| Marketing version | 1.0 |
| Build | 2 |
| Minimum macOS | 26.0 |
| File | `Mezzanine-1.0.dmg` (1.7 MB) |

**Hashes**

```
DMG  sha256  cd0af4dd1703577732e05d4b95f72b7e7a5de642f15aa5d31455560c87c7aecd
DMG  cdhash  34ab20cf78020cd0e76bb54843b18974643f8e2d
app  cdhash  3bae828fe0dcd728edcc8396b9e0e94dfc0fd84d
```

**Notarization** — two submissions, because the app and the disk image are
separate artifacts:

```
7c2d0ebf-68bc-4947-9b86-91504fb1e520   Mezzanine.zip   Accepted   app
d54ca32b-dce4-4cc5-aaa7-9af41151384d   Mezzanine-1.0.dmg   Accepted   shipped
```

Signature timestamps: app `2026-07-29 18:39:57`, DMG `2026-07-29 18:40:25`.

**Notes.** Produced by `scripts/release.sh` end to end from clean — the first
release to go through the corrected DMG path without manual steps.

An earlier build 1 of 1.0 was notarized on 28 July and never published. It was
superseded before release by a change of bundle identifier — which makes it a
different app as far as macOS is concerned — and by a lower minimum macOS.
Build 2 is the first 1.0 anyone can have. The earlier artifact is kept locally
under `dist/superseded/`, since it can't be reproduced; the build number is what
distinguishes the two.
