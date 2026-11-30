# CatLive Display

CatLive Display turns an iPad into a second screen for a Mac. It supports an
extended desktop, screen mirroring, USB, Wi-Fi on a local network, and Apple's
peer-to-peer Wi-Fi when no router is available. The Mac sender creates a
virtual display, captures and encodes its frames, and streams them to the iPad;
touch and scrolling are sent back to the Mac.

This is an early, locally maintained CatLive product. Its first target is the
Mac sender and iPad receiver. The separate Mac receiver target is retained for
development, but is not part of the first user release. The iPad target
requires iPadOS 15 or later; the sender requires macOS 14 or later.

## Build on macOS

Install Xcode and XcodeGen, then run:

```sh
xcodegen generate
xcodebuild -project CatLiveDisplay.xcodeproj -scheme OpenSidecarMac \
  -configuration Debug -derivedDataPath build build
xcodebuild -project CatLiveDisplay.xcodeproj -scheme OpenSidecariOS \
  -configuration Debug -destination 'generic/platform=iOS' \
  -derivedDataPath build build
```

The Mac app needs Screen Recording permission to capture the display and
Accessibility permission to inject touch and scroll input. Wi-Fi mode also
needs Local Network permission on both devices. USB mode uses Apple's built-in
device forwarding service.

## Upstream and license

This app is based on [OpenDisplay by peetzweg](https://github.com/peetzweg/opendisplay).
The upstream implementation and this derivative are licensed under GPL-3.0;
see [LICENSE](LICENSE). The CatLive Display source lives in the CatLiveDisplay directory of the Hook Center repository.
