# Stream a Raspberry Pi desktop to UniFi Protect

A Raspberry Pi can send its own desktop to UniFi Protect as a third-party ONVIF camera. `wf-recorder` captures the active Wayland display, FFmpeg publishes H.264 over RTSP, and go2rtc advertises the streams over ONVIF. An HDMI capture device is unnecessary.

We tested this with a Raspberry Pi 4 Model B, 64-bit Raspberry Pi OS with the labwc Wayland desktop, go2rtc 1.11.0, UniFi Protect 7.4.118, and a Protect Viewport running 1.4.34. This configuration provides a 720p main stream and a 360p low-quality stream for multiview. We verified live view, recording playback, and a seven-tile Viewport layout.

## Before you start

You’ll need the 64-bit Raspberry Pi OS desktop with a monitor or another active display output. Wayland is the system the desktop uses to draw windows and show them on the screen. This setup captures that screen while you’re signed in.

Open Terminal on the Pi’s desktop and check which display system it’s using.

```bash
echo "$XDG_SESSION_TYPE"
```

If it prints `wayland`, continue with the installer. If it prints `x11`, switch the Pi to its Wayland desktop before using the capture installer.

## Guided installer

Download [`install-pi-screen-protect.sh`](install-pi-screen-protect.sh) and open a terminal in the Pi’s Wayland desktop. Run it as the desktop user.

```bash
bash install-pi-screen-protect.sh
```

The installer requests sudo for packages, verifies a pinned go2rtc download, and prompts you to generate or enter a password. It starts and checks the 720p and 360p streams, then prints the Protect adoption steps. Save a generated password in your password manager. The script stores it in the owner-only go2rtc configuration.

Keep both stream ports on a trusted network. Run the installer on a fresh setup. If the script detects existing setup files or a port conflict, it stops so you can review your current services. If a new installation fails after starting the services, it removes the new service and configuration files. Installed OS packages remain available. Protect adoption and recording settings are set in the Protect web interface.

The steps below describe the same setup for readers who want to install it manually or troubleshoot a specific stage.

## Optional desktop kiosk

Use [`setup-pi-screen-kiosk.py`](setup-pi-screen-kiosk.py) if the Pi should show one or more web pages full screen. Run it from a terminal in the Pi’s graphical desktop as your regular user. The script finds Chrome or Chromium. Install Raspberry Pi OS’s Chromium package first if neither is available.

```bash
python3 setup-pi-screen-kiosk.py
```

Enter each webpage URL, then press Enter on an empty line. For multiple pages, choose how many seconds to show each page. The script opens the pages in browser tabs and cycles through them without reloading them. You can launch the kiosk immediately and choose whether it opens automatically when the same user signs in. For unattended startup after reboot, the Pi also needs to log in to its graphical desktop.

On the Pi 4, we verified full-screen single-page display and two-page rotation on an isolated X11 display.

The kiosk gets its own browser profile. Leave the keyring enabled if you save passwords. The optional skip-keyring setting uses Chromium’s basic password store for the kiosk profile and leaves your regular browser profile alone. Close the kiosk with Alt+F4 before rerunning setup to change pages or timing. [Chromium password storage](https://chromium.googlesource.com/chromium/src/+/HEAD/docs/linux/password_storage.md) · [Chrome profile isolation](https://developer.chrome.com/blog/remote-debugging-port)

## 1. Prepare the Pi

Run these commands as the user who is signed in to the Pi’s graphical desktop. Leave the Wayland session running with an active display. Systems with multiple active outputs can select one with the `wf-recorder -o` option.

```bash
sudo apt update
sudo apt install wf-recorder ffmpeg
install -d -m 700 ~/.local/share/pi-screen-feed ~/.config/pi-screen-feed
install -d ~/.config/systemd/user
```

Download the `go2rtc_linux_arm64` release asset for the tested version, verify its SHA-256 against the release asset checksum, then install it as shown below. Keep the Pi and Protect on a trusted network. The NVR needs to reach TCP ports 1984 and 8554 on the Pi. Keep both ports off the public internet. Use the same strong, unique password for the ONVIF and RTSP settings in this example. The API path restriction keeps the web management interface unavailable over this listener. [go2rtc 1.11.0 release](https://github.com/AlexxIT/go2rtc/releases/tag/v1.11.0) · [wf-recorder documentation](https://github.com/ammen99/wf-recorder)

```bash
install -m 755 ./go2rtc_linux_arm64 ~/.local/share/pi-screen-feed/go2rtc
```

## 2. Configure go2rtc

In `~/.config/pi-screen-feed/go2rtc.yaml`, replace both password placeholders with the same generated password. Restrict the file to the desktop user with `chmod 600 ~/.config/pi-screen-feed/go2rtc.yaml`. The blank `screen_main` entry is the stream FFmpeg will publish. The `screen_low` command starts when a client requests the low-quality stream.

```yaml
streams:
  screen_main:
  screen_low: >-
    exec:ffmpeg -hide_banner -loglevel warning
    -rtsp_transport tcp -i rtsp://127.0.0.1:8554/screen_main
    -an -vf scale=640:360,fps=15
    -c:v libx264 -profile:v main -pix_fmt yuv420p
    -preset ultrafast -tune zerolatency -coder:v 1
    -x264-params sliced-threads=0:slices=1 -g 15 -bf 0
    -b:v 400k -maxrate 500k -bufsize 500k
    -rtsp_transport tcp -f rtsp {output}
api:
  listen: "0.0.0.0:1984"
  username: "protect"
  password: "REPLACE_WITH_A_STRONG_PASSWORD"
  allow_paths: ["/onvif/"]
rtsp:
  listen: "0.0.0.0:8554"
  username: "protect"
  password: "REPLACE_WITH_A_STRONG_PASSWORD"
webrtc:
  listen: ""
```

## 3. Capture the Wayland desktop

Save the following as `~/.local/share/pi-screen-feed/capture.sh`. The main stream is H.264 Main, 1280×720 at 30 fps, with one keyframe per second and no audio.

```bash
#!/usr/bin/env bash
set -euo pipefail

export XDG_RUNTIME_DIR="/run/user/$(id -u)"
for ((attempt = 0; attempt < 60; attempt++)); do
    mapfile -t sockets < <(
        find "$XDG_RUNTIME_DIR" -maxdepth 1 -type s -name 'wayland-*' -printf '%f\n'
    )
    if ((${#sockets[@]} == 1)); then
        break
    fi
    sleep 1
done
if ((${#sockets[@]} != 1)); then
    echo 'Start a single Wayland desktop session for this user.' >&2
    exit 1
fi
export WAYLAND_DISPLAY="${sockets[0]}"

work=$(mktemp -d "$XDG_RUNTIME_DIR/pi-screen-feed.XXXXXX")
recorder=
cleanup() {
    if [[ -n "$recorder" ]]; then
        kill "$recorder" 2>/dev/null || true
        wait "$recorder" 2>/dev/null || true
    fi
    rm -f -- "$work/screen.ts"
    rmdir -- "$work"
}
trap cleanup EXIT
trap 'exit 0' TERM INT
mkfifo -- "$work/screen.ts"

wf-recorder --no-dmabuf --no-damage --framerate 30 \
    --filter 'scale=1280:720' --codec libx264 --bframes 0 --pixel-format yuv420p \
    -p profile=main -p preset=ultrafast -p tune=zerolatency \
    -p x264-params=sliced-threads=0:slices=1 -p g=30 -p coder=1 -p b=2500000 \
    --muxer mpegts --overwrite --file "$work/screen.ts" &
recorder=$!

ffmpeg -nostdin -hide_banner -loglevel warning -f mpegts -i "$work/screen.ts" \
    -map 0:v:0 -c:v copy -f rtsp -rtsp_transport tcp rtsp://127.0.0.1:8554/screen_main
```

Save `~/.config/systemd/user/pi-screen-relay.service` with these contents.

```ini
[Unit]
Description=Pi desktop ONVIF and RTSP relay

[Service]
ExecStart=%h/.local/share/pi-screen-feed/go2rtc -config %h/.config/pi-screen-feed/go2rtc.yaml
Restart=on-failure
RestartSec=3
NoNewPrivileges=yes
```

Save `~/.config/systemd/user/pi-screen-capture.service` with these contents.

```ini
[Unit]
Description=Capture and stream the Pi Wayland desktop
Wants=pi-screen-relay.service
After=pi-screen-relay.service

[Service]
ExecStart=%h/.local/share/pi-screen-feed/capture.sh
Restart=always
RestartSec=3
NoNewPrivileges=yes

[Install]
WantedBy=default.target
```

Start the capture. It pulls in the relay and starts again when the user service manager starts. A live feed still requires the graphical session and active output.

```bash
chmod 700 ~/.local/share/pi-screen-feed/capture.sh
systemctl --user daemon-reload
systemctl --user enable --now pi-screen-capture.service
```

## 4. Verify both streams on the Pi

```bash
for stream in screen_main screen_low; do
    printf '%s\n' "$stream"
    timeout 15s ffprobe -v error -rtsp_transport tcp -select_streams v:0 \
        -show_entries stream=codec_name,profile,width,height,r_frame_rate \
        -of compact=p=0 "rtsp://127.0.0.1:8554/$stream"
done
```

Expect H.264 Main on both streams, with 1280×720 at `30/1` for `screen_main` and 640×360 at `15/1` for `screen_low`. Protect can display a generic 1920×1080 value from go2rtc’s ONVIF metadata. `ffprobe` reads the actual video. If either stream fails, run `journalctl --user -u pi-screen-capture.service -u pi-screen-relay.service -n 80`. [go2rtc ONVIF implementation](https://github.com/AlexxIT/go2rtc/blob/v1.11.0/pkg/onvif/server.go)

## 5. Adopt the Pi in UniFi Protect

1. In Protect, open **Settings → System** and enable **Discover Third-Party Cameras**.
2. Open **Devices** and adopt the Pi. If it doesn’t appear automatically, open the **?** next to the search box, choose **Advanced Adoption**, and enter `<PI-IP>:1984` and the credentials from the YAML file.
3. In **Devices → Recording Manager**, select the Pi and open **Recording Quality**. Leave **High Quality Stream** on `screen_main`. Set **Low Quality Stream** to `screen_low` and click **Apply Changes**. The LQ selector can initially show **Disabled** even when the second profile is available.
4. Open the live feed in Protect, then verify the tile on the physical Viewport in its multiview layout.


[Ubiquiti’s guide to third-party cameras](https://help.ui.com/hc/en-us/articles/26301104828439-Third-Party-Cameras-in-UniFi-Protect)
