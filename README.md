# Desktop Cam

A small native macOS app that keeps a Nanit baby monitor on screen while you work. Nanit has phone apps but no desktop app; this fills that gap with a floating window that stays above your other windows.

This is an unofficial personal project. It is not affiliated with, endorsed by, or supported by Nanit. It talks to the same cloud service the phone apps use, through endpoints that are not documented and can change without notice.

## Screenshots

These show the real interface running in its demo mode: the picture is a drawn illustration and the readings and timeline are sample data. Nothing here comes from a real camera.

| Live view | History |
| --- | --- |
| ![Live view with metrics and controls](docs/live.png) | ![History timeline under the video](docs/history.png) |

<img src="docs/signin.png" alt="Sign-in screen" width="300">

## What it does

- **Live view** in a compact window that floats above other windows and follows you across desktops. The window snaps to the video's shape and can be resized or dragged from anywhere.
- **Live tag** in the top-left corner. It says "Live" only while frames are arriving and the picture is current; otherwise "Lagging", "Reconnecting", "Recorded" or "Standby". If the picture slips more than a few seconds behind, the stream restarts itself to catch up.
- **Sound** with a volume slider. It starts muted.
- **Menu bar item** showing the sleep state and how long, with room readings in its menu.
- **Metrics strip** on the video: sleep state with a running duration, room temperature (°C or °F) and humidity. Light level, night vision and recent activity are in the menu.
- **History**: a timeline slides out under the video. Drag to any moment to play the recording from there. Sleep periods are shaded and events (fell asleep, woke up, visits, sound, motion) are marked. A Live button returns to the live view.
- **Camera controls**: night light, status light and standby.
- **Rotate or mirror** the picture to match how the camera is mounted.
- **Light on resources**: sound is not received while muted, and the stream pauses when the window is hidden and muted.
- **Reconnects on its own** when the stream drops or the Mac wakes from sleep, and clears the picture while disconnected so a frozen frame is never mistaken for live video.

History depends on what your Nanit plan records. Continuous scrubbing needs continuous recording on the account.

## Privacy

- You sign in with your Nanit account. Your email, password and verification code go directly to Nanit and nowhere else.
- The password is never stored. Only the session tokens are kept, in the macOS Keychain.
- Video, recordings and metrics are fetched straight from Nanit to your Mac. The app has no server of its own and collects nothing.

## Requirements

- macOS 14 or later
- Xcode 16 or later
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- A Nanit account with a camera

## Build and run

```bash
xcodegen generate
xcodebuild -project DesktopCam.xcodeproj -scheme DesktopCam -configuration Release -derivedDataPath build build
open "build/Build/Products/Release/Desktop Cam.app"
```

The app is signed for local use only. After a rebuild macOS may ask again for permission to read the saved session from the Keychain.

## Using it

Hover over the video to show the controls:

| Control | What it does |
| --- | --- |
| Speaker and slider | Mute, and set the volume |
| Lightbulb | Night light on or off |
| Clock | Show or hide the history timeline |
| Pin | Float above other windows, or behave like a normal window |
| ••• | Camera switches, rotate and mirror, temperature unit, metrics toggle, recent activity, close window, sign out, quit |

The window has no title bar buttons. Close it from the ••• menu and reopen it from the menu bar item.

## How it works

| Part | Source |
| --- | --- |
| Sign-in | Nanit's REST API, with the emailed or texted verification code |
| Live video | RTMPS stream from Nanit's media servers, played with [HaishinKit](https://github.com/HaishinKit/HaishinKit.swift) |
| Temperature, humidity, light, camera switches | A websocket to the camera through Nanit's cloud, speaking a small subset of its protobuf protocol |
| Sleep state | Nanit's daily sleep-tracking record |
| Timeline events | Nanit's activity feed |
| Recordings | Nanit's continuous recording, served as short files and played back to back |

Sleep state comes from Nanit's cloud analysis, which trails real time by roughly a quarter of an hour. The strip says how old the reading is when it falls further behind than that.

### Source layout

| File | Purpose |
| --- | --- |
| `Sources/NanitAPI.swift` | REST calls: sign-in, cameras, events, sleep tracking, recordings |
| `Sources/AppModel.swift` | Session state and token refresh |
| `Sources/StreamPlayer.swift` | Live playback, lag and stall detection, reconnect |
| `Sources/DesktopCamApp.swift` | App entry point and menu bar item |
| `Sources/Metrics.swift` | Camera websocket, sensors, sleep state, camera controls |
| `Sources/History.swift` | Timeline and recording playback |
| `Sources/Views.swift` | Player window, controls and metrics strip |
| `Sources/AuthViews.swift` | Sign-in and verification screens |
| `Sources/Keychain.swift` | Token storage |

### App icon

The icon source is `Assets/AppIcon.svg`. After editing it, regenerate the icon set:

```bash
swift Scripts/make-icon.swift
```

### Development hooks

Environment variables for working on the app without touching a real session:

| Variable | Effect |
| --- | --- |
| `NANIT_STREAM_URL` | Play any RTMP URL instead of signing in, with sample timeline data |
| `NANIT_PREVIEW_AUTH` | Show the sign-in screen without reading the saved session |
| `NANIT_SHOW_HISTORY` | Open with the history timeline showing |
| `NANIT_HISTORY_SEEK` | Minutes back to start playing from once history loads |
| `NANIT_SHOW_CONTROLS` | Keep the hover controls visible, for screenshots |

A local test stream can be served with ffmpeg. The screenshots above use `docs/sample-nursery.svg` rendered to a PNG and looped the same way (`-loop 1 -i nursery.png` in place of the test pattern):

```bash
ffmpeg -re -f lavfi -i testsrc=size=1280x720:rate=15 -f lavfi -i sine=frequency=440 \
  -c:v libx264 -preset ultrafast -tune zerolatency -g 30 -pix_fmt yuv420p -c:a aac \
  -f flv -listen 1 rtmp://127.0.0.1:1935/live/test
```

## Limitations

- Everything depends on undocumented endpoints. A change on Nanit's side can break sign-in, video or metrics.
- Video goes through Nanit's cloud, so expect a second or two of delay. Direct streaming over the local network is not implemented.
- The status light switch is the least proven of the camera controls.
- Using unofficial clients may be against Nanit's terms of service. Use it with your own account, at your own risk.

## Credits

The API details build on community reverse-engineering work, in particular [indiefan/home_assistant_nanit](https://github.com/indiefan/home_assistant_nanit).

## Licence

MIT. See [LICENSE](LICENSE).
