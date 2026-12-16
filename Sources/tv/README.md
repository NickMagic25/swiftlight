# tvOS adapter

This folder holds the Apple TV destination's native files for the single
multiplatform `Swiftlight` app target. Common features belong in `Sources/shared`.
Guard every file here with `#if os(tvOS)`. The target compiles this folder for
every SDK, and this README is excluded from its membership.

## Current scope: compile foundation

The Apple TV destination builds for the tvOS Simulator and for generic tvOS devices.
It links the same shared app module and libraries as the Mac, iPhone and iPad
builds. `TVContentView` is a placeholder that says streaming is unavailable. It does
not discover, pair, stream, navigate with focus or map Siri Remote/controller input.
Those belong to a later, separately designed phase. The proposed Phase 2 design is
[docs/dev/tvos-phase2-design.md](../../docs/dev/tvos-phase2-design.md); it is not implemented.

A successful build is not tested Apple TV support. No live stream, physical
decode/HDR/frame-rate behavior, audio route, controller route or install on a real
Apple TV has been checked. The deployment target is tvOS 17.0, the same floor as the
iPhone/iPad build, the packages and the native libraries. It is a compile setting:
only the installed tvOS 27.3 Simulator runtime has run anything, so tvOS 17 through
26 remain untested.

## Unavailable on tvOS

- Steam Controller native sources. The macOS HID reader and the iOS Bluetooth LE
  central are not built for tvOS, so `ControllerHub.platformNativeSource` returns
  `nil` and the C facade reports `MCL_UNSUPPORTED_PLATFORM`. Controllers reach the
  app only through GameController.
- Pointer hover highlighting in the app library grid (`onHover`) and the bitrate
  slider in stream settings. tvOS has neither API; the numeric bitrate field remains.
  Focus presentation for the grid is later design work.
- Menu-bar stream commands and their keyboard shortcuts.
- App icon and Top Shelf assets. The tvOS build sets no app icon, so it is not
  ready for distribution.

The dependency layout and build commands are in
[the development guide](../../docs/dev/README.md#apple-tv-compile-foundation).
