# MX Gesture

<img src="Assets/AppIcon.png" width="112" alt="MX Gesture app icon">

A small native macOS background app for the Logitech MX Master 3 and 3S. It uses HID++ for the dedicated thumb gesture button and the main scroll wheel, with no separate helper, polling loop, or network access.

## Gesture button

| Input | Action |
| --- | --- |
| Tap | Mission Control |
| Hold and move down | Mission Control |
| Hold and move up | App Exposé |
| Hold and move left | Control–Option–Command–C |
| Hold and move right | Control–Option–Command–M |

A tap or swipe fires as soon as it's recognized. While holding the thumb button, you can swipe in a different direction immediately or pause briefly before swiping in the same direction again. The two letter shortcuts are sent to macOS for your existing keyboard shortcut bindings to handle.

Open the MX Gesture app icon in Applications for its settings window. Use **Reverse Vertical Scrolling** to flip the main wheel on compatible connected MX mice. The app writes the wheel direction through HID++, so trackpad settings and the horizontal thumb wheel keep their own direction. The selection is applied when a mouse reconnects.

## Build and run

Requires macOS 13 or later and the Xcode Command Line Tools.

```sh
make test app
open "build/MX Gesture.app"
```

For everyday use, move the app to Applications before granting permissions. Quit Logitech Options+ and its background agent so MX Gesture can configure the button. Grant MX Gesture **Input Monitoring** to access HID reports and **Accessibility** to send keyboard shortcuts. Relaunch the app after changing Input Monitoring. Use **Open at Login** in settings to start it automatically in the background. Closing the settings window leaves remapping active.

The app looks for the MX Master 3 and 3S over Bluetooth and through compatible receivers. The standard MX Master 3 uses Unifying, and the MX Master 3S uses Bolt. A pre-paired mouse shows as connected after it acknowledges remapping. If it shows as offline, select the receiver's Easy-Switch channel on the underside of the mouse. New receiver pairings can be made with Logitech's pairing utility.

**Rescan Devices** reopens the app's HID connections, rediscovers receivers, and reapplies the settings to connected mice. It leaves existing pairings in place. If the app has been force-quit while the button was remapped, power-cycle the mouse to restore its native behavior.

## Protocol references

[Solaar](https://github.com/pwr-Solaar/Solaar) documents Logitech's receiver registers and HID++ features. [Upright](https://github.com/dpdev69/upright) documents macOS HID transport and gesture controls. [OpenLogi](https://github.com/AprilNEA/OpenLogi) documents the HiResWheel feature. MX Gesture is an independent project.

MIT licensed.
