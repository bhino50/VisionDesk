# Using VisionDesk with your Mac

These controls describe VisionDesk 0.7 on Apple Vision Pro with the matching Mac companion.
For installation and first pairing, start with [Install & connect](INSTALL.md).

## Start with one screen

1. Leave **VisionDesk Mac** open (it also stays in the menu bar as **VisionDesk**). Check that the Mac is sharing the display you want. For control, the Mac must allow the paired Vision Pro to control it.
2. Open VisionDesk on Vision Pro. Choose the saved Mac and **Connect**. On first use choose the nearby Mac or **Connect by Address**, then enter its pairing key privately in the app.
3. Open a display tile. Overview tiles update at 4 Hz to leave bandwidth for the windows you use. At **Automatic** or **Sharper Text** quality on a local network, one full-size display targets up to 90 Hz or 120 Hz depending on the Mac **Max refresh rate** setting (**Auto (90 Hz)**, **60 Hz**, **90 Hz**, or **120 Hz**), and multiple local displays target 60 Hz (up to 90 Hz for two displays when set to **120 Hz**). Private VPN sessions target up to 30 Hz.
4. Select **Point & Click** in the display toolbar. Look at the target inside the picture. A local ring marks your aim when contact starts. Pinch and release to click.

## Choose a gesture

| To do this | Use Point & Click |
| --- | --- |
| Click | Pinch and release while looking at the item. A little movement at release keeps the initial aim. |
| Double-click | Make two quick pinches in the same place. The first click goes through immediately. |
| Scroll | Pinch and move immediately. Keep moving to continue the scroll. |
| Drag | Hold for about a quarter of a second, then move. Release to drop. |
| Right-click | Hold still for about 0.7 seconds, then release. |

If timing feels awkward, choose **Drag** or **Scroll** to make every stroke use that action. For small targets, choose **Trackpad**, select **Mouse → Center pointer** (**Mouse** is an icon-only button in the display toolbar), then move the pointer with relative strokes. A tap in Trackpad mode clicks the current pointer position. The **Mouse** menu also offers left, right and double clicks. You can use a hardware pointer separately.

For text, select the Mac field first. Choose **Keyboard** (an icon-only button in the display header; disabled in test mode) for text or shortcuts, or **Settings → Type on Mac** from the overview. **Stop** in a display window toolbar (labeled **Stop Control** in the overview) pauses input on all displays. The Mac owner can stop input independently with **Stop Input**. Choose **Request Control** on the headset or **Enable Mac Control** on the Mac if you want control back.

## Workspaces & Locations

**Open All** opens separate windows arranged to match your Mac (it changes to **Show All** while at least one screen is open). Open the **Workspaces** menu in the overview toolbar (and choose **Save / Manage Workspaces…**), **Settings → Workspaces & Locations…** in the overview, **Save Screens Here…** in the overview toolbar once a screen is open, or **More screen options → Workspaces & Locations…** (the icon-only ellipsis menu) in a display header to manage saved layouts.

* Save up to **12 named workspaces per Mac**, each storing which screens to reopen, their order, saved window sizes, and per-screen view options (interaction mode, **Focus view**, **Minimal controls**, and **Dim surroundings**).
* Choose an arrangement when saving: **Match Mac**, **Row** (side by side), **Around Overview**, **Stacked**, or **Focus Single**. You can also choose whether restoring closes other open screens.
* Star a workspace as the default and enable **Auto-restore default workspace on connect** to reopen it automatically when connecting to that Mac.
* visionOS manages exact 3D room coordinates. Use each window’s bottom bar to move it, drag a lower corner to resize it, and use the system **Lock in Place** option (pinch and hold the window’s close button) to anchor it in your room.

## Remote access, extra desktops, and Dock

* **Remote access (private VPN):** On the Mac, open **Settings & Troubleshooting → Remote Workstation · Private VPN**. Connect both devices to the same private VPN (such as Tailscale or WireGuard), enter this Mac’s private VPN IPv4 address or bracketed IPv6 address, and choose **Enable Remote Access**. Pair from Vision Pro with **Connect by Address**. Remote sessions target up to 30 Hz (30 fps), and locking the Mac pauses sharing until it is unlocked.
* **Extra desktops:** While sharing is stopped, choose a resolution preset (`1080p` / `1080p HD`, `1440p` / `1440p QHD`, `Ultrawide`, `Portrait 1440p`, or `4K HiDPI` / `4K Retina`) and refresh rate (`60/90 Hz`), then select **Extra desktops → Add Desktop** on the Mac to create up to three virtual screens without extra monitors. Pick up to four screens total under **Displays**. Extra desktops close when **VisionDesk Mac** quits.
* **Dock launcher:** When available, choose **Dock** in the overview (or the icon-only **Dock** button in a display header) to open Mac apps on your displays. App launches are suppressed while test mode is enabled.

## Display window, Mac, and session options

* **Clipboard (opt-in):** Off by default. Enable **Allow clipboard copy & paste with Vision Pro** on the Mac, then use **More screen options → Clipboard** in a display window to run **Paste Vision Pro → Mac** or **Copy Mac → Vision Pro** on demand (text only, requires Mac control).
* **Mac shortcuts:** Open **More screen options → Mac shortcuts** to send common shortcuts (such as Spotlight, Switch App, Mission Control, Spaces, and browser tab or zoom shortcuts) while Mac control is enabled.
* **Dim surroundings:** Toggle **Dim surroundings** in **More screen options** (or the display header button) to dim your surroundings around the screen window.
* **Minimal controls:** Toggle **Minimal controls** in **More screen options** to simplify the display window toolbar (choose **Full controls** to restore it).
* **Size presets:** Choose **Small**, **Medium**, **Large**, or **Cinema** under **More screen options → Size** to resize a window while keeping its aspect ratio.
* **Performance HUD:** Toggle **Performance HUD** in **More screen options** (or **Show live performance HUD** in **Connection details**) to view live decoded fps, decode time, and resolution.
* **Refresh screen:** Choose **More screen options → Refresh screen** to request a fresh keyframe for that display.
* **Dynamic world scaling:** Toggle **Dynamic world scaling** in overview **Settings** to use dynamic scaling for display windows instead of automatic scaling.
* **Auto-connect saved Mac:** Toggle **Auto-connect saved Mac** in overview **Settings** to connect automatically to your saved Mac when opening VisionDesk.
* **Live quality and refresh-rate switching:** Change **Picture quality** (**Automatic**, **Sharper Text**, **Efficient**) or **Max refresh rate** directly on the Mac while sharing; the stream briefly reconnects to apply the change. The refresh rate has no effect with **Efficient** quality or over a private VPN, which use lower fixed limits; the picker says so and is turned off.

## If a pinch seems to do nothing

* Check whether a normal visionOS button, such as **Settings**, responds. The app gets [system spatial events](https://developer.apple.com/documentation/swiftui/spatialeventgesture) inside its windows. It has no access to missed pinches or raw gaze and camera data.
* Make sure the Mac says **Mac control enabled**. If you only have viewing access or see **Recovering screen**, control is paused. Pinch inside the live picture, away from empty borders. Finish one stroke before using the other hand.
* On the Mac, open **Settings & Troubleshooting → Diagnostics**. The input count includes pointer movement. If **Test gestures without moving the Mac pointer** is enabled, the Mac counts input and suppresses actual control. Leave it off for normal use.
* **Video round trip through headset decode** measures the interval from the Mac sending an encoded frame until it gets a decode confirmation. It excludes capture, encoding, final presentation and physical hand tracking. If video is uneven, compare one full-size window with several under the same conditions.

The underlying [visionOS gesture conventions](https://developer.apple.com/design/human-interface-guidelines/gestures/) and [window controls](https://developer.apple.com/documentation/visionos/positioning-and-sizing-windows) also apply.
