# Shade

macOS 27 ignores `defaults write com.apple.dock showhidden -bool true`, so apps hidden with ⌘H look the same
in the Dock as every other app. Shade brings the dimming back.

It runs in the background with no menu bar icon and no Dock icon. Open it again (double-click, Spotlight) and its
settings window appears: an on/off switch, dimming strength, Open at Login, and Quit.

## How it works

The Dock reports each icon's position, size, and badge through the Accessibility API. Shade finds the icons of
hidden apps and puts a click-through, Dock-colored veil over the artwork, its notification badge, and the running
dot.

- Resizing and magnification: it re-reads icon frames twice a second, and every display frame while the pointer is
  over the Dock, so veils follow the Dock while it resizes or magnifies.
- Apps launching, quitting, hiding, and unhiding: the Dock slides the other icons over for about 0.7 s (hiding an
  app also takes its minimized windows out of the Dock). Shade listens for the Dock's own "tile added/removed"
  events (which also cover windows minimized into the Dock) and for launches, quits, hides, and unhides, and follows
  the icons frame by frame until they settle. If the twice-a-second check finds an icon has moved without any of
  those, it follows from there.
- Two copies of one app: each copy has its own Dock icon and gets its own veil. The Dock doesn't say which icon
  belongs to which copy, so Shade pairs them in launch order.
- Auto-hide: veils follow the icons' reported positions while the Dock slides in and out, and the pointer watch
  covers the whole screen edge so it notices the Dock appearing. The Dock does report off-screen positions when it
  hides (checked with the screen locked), but a real auto-hiding Dock hasn't been tested yet.
- Color: the veil takes the color of the Dock's glass, worked out from the wallpaper image (no screen-recording
  permission), so a dimmed icon looks translucent and the veil's edges disappear into the glass. Wallpapers with
  light and dark versions are handled. Windows dragged behind the Dock aren't accounted for. Some wallpapers can't be
  read, such as pictures set from Photos, which macOS keeps private to Photos. For those, the settings window lets you
  say whether your Dock looks light or dark.
- Idle cost: when no app is hidden it does nothing until an app hides. While one is, it watches plain pointer
  movement only if that can move the Dock (magnification, auto-hide, a second display, or the Control-Shift
  shortcut). No network access, no logs.

Based on [DimHidden](https://github.com/Jalohann/DimHidden) (MIT). Parts of its code are adapted here; its license is
in [NOTICE](NOTICE).

Geometry was measured on macOS 27.2 and 27.3 with 32 to 70pt icons and the Dock at the bottom. If a future macOS moves things,
the numbers are in the `Calibration` enum in `Sources/VeilGeometry.swift`.

## Build

```sh
./build.sh
```

This makes `build/Shade.app` and signs it with the first Apple Development certificate in your keychain (set
`SIGN_IDENTITY` to use another). A real certificate matters: macOS ties the Accessibility permission to the app's
signature, so with an ad-hoc signature you'd have to allow Shade again after every rebuild.

```sh
./build.sh --install
```

Does the same, then replaces `~/Applications/Shade.app` and restarts it. The bundle ID is `local.Shade`.

The icon, an eclipse, is `Icon/Shade.icon`, an Icon Composer document (open it in Icon Composer, which ships
with Xcode, to edit it). The build compiles it with `actool`, so macOS draws it with Liquid Glass and its dark,
clear, and tinted variants.

## First run

1. Move `Shade.app` somewhere permanent (for example `~/Applications`) and open it.
2. Allow it in System Settings > Privacy & Security > Accessibility. From macOS 27.3 that list is called System & App
   Protection Override: turn on Shade there and click Override System Protections. Shade only reads the Dock, but
   macOS doesn't accept the Dock under Choose Apps, so the narrower choice doesn't work. Shade picks up the change on its own within a second; no relaunch needed.
3. It adds itself to Login Items the first time it runs. Turn that off in its settings window if you want.

To quit, open Shade again and click Quit Shade.

## License

[MIT](LICENSE). The parts adapted from DimHidden are MIT too, under its own notice in [NOTICE](NOTICE).
