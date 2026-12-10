# xtool-box

Build iOS apps on an iPhone or iPad with [xtool](https://github.com/xtool-org/xtool), the same way you would in WSL on a PC, with no PC and no Mac.

The app carries only the Linux engine of [Madeira](https://github.com/User-8753102/madeira-linux) (LKD, a Linux kernel library, plus FEX, which translates x86-64 code to ARM). It has no Wine, no game parts and no Direct3D. That engine runs a normal Debian x86-64 system with Swift and xtool in it, and the app gives you a terminal for it.

Status: early work in progress.

## How it works

| Step | Where | What |
|---|---|---|
| 1. Linux distro | GitHub Actions (Linux runner), once per release | Debian 13 x86-64 + Swift + xtool, published as a release download (`distro/`). |
| 2. App | Sideloaded IPA | Downloads the distro and runs it on the engine. Needs JIT (StikDebug). |
| 3. `xtool setup` | On the phone, once | You download Xcode.xip from Apple yourself; xtool makes the iOS SDK from it. The SDK is Apple's and is never redistributed. |
| 4. Build | On the phone | `xtool dev build --ipa`, then sideload the IPA. |

## Licence

GPL-3.0 (see `LICENSE`). Madeira's Obelisk engine glue is GPL-3.0-only, voile-lkd is GPL-3.0, FEX is MIT, Swift is Apache-2.0 with the Runtime Library Exception, xtool is MIT, and Debian packages keep their own licences.
