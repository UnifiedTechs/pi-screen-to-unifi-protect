#!/usr/bin/env bash
set -euo pipefail
set +x
umask 077

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

force_720p() {
    printf '%s\n' \
        "This sets $1 to 1280x720 at 60 Hz on the next boot, even with HDMI unplugged." \
        'The current display and stream keep running. A reboot applies the setting.'
    local answer
    read -r -p 'Save the boot setting? [y/N] ' answer
    [[ "$answer" == [yY] ]] || return 0

    sudo flock -x /run/lock/pi-screen-feed-boot.lock /usr/bin/python3 - "$1" <<'PYTHON'
import os
import re
import shutil
import sys
import tempfile
from pathlib import Path

connector = sys.argv[1]
if connector not in {"HDMI-A-1", "HDMI-A-2"}:
    sys.exit("Choose HDMI-A-1 or HDMI-A-2.")
boot = Path("/boot/firmware/cmdline.txt")
if boot.is_symlink() or not boot.is_file():
    sys.exit(f"Expected a regular Raspberry Pi OS boot file at {boot}.")

original = boot.read_bytes()
line = original.rstrip(b"\r\n")
ending = original[len(line):]
if not line.strip() or b"\r" in line or b"\n" in line or ending not in {b"", b"\n", b"\r\n"}:
    sys.exit("The boot command line must contain exactly one nonempty line. No change made.")

prefix = f"video={connector}:".encode()
mode = prefix + b"1280x720@60D"
option = re.compile(rb"(?<!\S)" + re.escape(prefix) + rb"\S*")
found = list(option.finditer(line))
if len(found) > 1:
    sys.exit(f"More than one video option is set for {connector}. No change made.")
new = option.sub(lambda match: mode, line, count=1) if found else line.rstrip() + b" " + mode
if new == line:
    print("The requested 720p setting is already saved.")
    sys.exit(0)

def stage(contents, label):
    with tempfile.NamedTemporaryFile(
        dir=boot.parent, prefix=f"{boot.name}.{label}.", delete=False
    ) as handle:
        path = Path(handle.name)
        try:
            handle.write(contents)
            handle.flush()
            shutil.copymode(boot, path)
            os.fsync(handle.fileno())
            return path
        except BaseException:
            handle.close()
            path.unlink(missing_ok=True)
            raise

backup = stage(original, "before-720p")
candidate = stage(new + (ending or b"\n"), "new")
try:
    os.replace(candidate, boot)
finally:
    candidate.unlink(missing_ok=True)
print(f"Saved {mode.decode()} for the next boot.")
print(f"Backup: {backup}")
PYTHON
}

if [[ ${1:-} == --help ]]; then
    printf '%s\n' \
        'Usage: bash install-pi-screen-protect.sh' \
        '       bash install-pi-screen-protect.sh --force-720p HDMI-A-1|HDMI-A-2' \
        'The optional --force-720p mode saves a headless 720p setting for the next reboot.' \
        'Run as the signed-in Raspberry Pi OS desktop user, with one active Wayland output.' \
        'Installs a 720p main stream and a 360p low-quality stream, then prints Protect adoption steps.'
    exit 0
fi
((EUID != 0)) || fail 'Run as the desktop user without sudo. The installer will request sudo for packages.'
[[ $(uname -s) == Linux && $(dpkg --print-architecture) == arm64 ]] ||
    fail 'This installer targets 64-bit Debian-based Raspberry Pi OS (arm64).'
if [[ ${1:-} == --force-720p ]]; then
    [[ $# == 2 && $2 =~ ^HDMI-A-[12]$ ]] ||
        fail 'Usage: bash install-pi-screen-protect.sh --force-720p HDMI-A-1|HDMI-A-2'
    [[ -t 0 && -t 1 ]] || fail 'Run this command in an interactive terminal.'
    force_720p "$2"
    exit
fi
(($# == 0)) || fail 'Use --help for usage.'
[[ -t 0 && -t 1 ]] || fail 'Run this script in an interactive terminal.'

runtime_dir=${XDG_RUNTIME_DIR:-/run/user/$UID}
[[ -d "$runtime_dir" ]] || fail 'Sign in to the Pi desktop and run the installer from its terminal.'
export XDG_RUNTIME_DIR=$runtime_dir
systemctl --user show-environment >/dev/null ||
    fail 'Could not reach the desktop user’s systemd session.'
mapfile -t sockets < <(find "$runtime_dir" -maxdepth 1 -type s -name 'wayland-*' -printf '%f\n')
((${#sockets[@]} == 1)) || fail 'Start a single Wayland desktop session with an active display.'

config_dir="$HOME/.config/pi-screen-feed"
program_dir="$HOME/.local/share/pi-screen-feed"
unit_dir="$HOME/.config/systemd/user"
config="$config_dir/go2rtc.yaml"
relay_unit="$unit_dir/pi-screen-relay.service"
capture_unit="$unit_dir/pi-screen-capture.service"
recorder="$program_dir/capture.sh"
binary="$program_dir/go2rtc"

exec 9>"$runtime_dir/pi-screen-feed-install.lock"
flock -n 9 || fail 'Another Pi screen-feed installation is already running.'
for path in "$config" "$relay_unit" "$capture_unit" "$recorder" "$binary"; do
    if [[ -e "$path" || -L "$path" ]]; then
        fail "An installation file already exists at $path. It has been left in place. Use the guide to review the existing setup."
    fi
done
if [[ -n $(ss -H -ltn '( sport = :1984 or sport = :8554 )') ]]; then
    fail 'A service is already listening on TCP 1984 or 8554. Resolve the port conflict before installing.'
fi

printf '%s\n' \
    'This will install packages and start a desktop feed on TCP 1984 and 8554.' \
    'Continue only on a trusted network. The Pi will stream everything displayed on its screen.'
read -r -p 'Install the Pi screen feed? [y/N] ' answer
[[ "$answer" == [yY] ]] || exit 0

printf '\n[1/4] Install dependencies and verify go2rtc\n'
sudo apt-get update
sudo apt-get install -y --no-install-recommends wf-recorder ffmpeg curl ca-certificates openssl
stage=$(mktemp -d "$runtime_dir/pi-screen-setup.XXXXXX")
files_written=()
services_touched=0
complete=0
cleanup() {
    local status=$?
    if (( ! complete )); then
        if (( services_touched )); then
            journalctl --user -u pi-screen-capture.service -u pi-screen-relay.service \
                -n 30 --no-pager >&2 || true
            systemctl --user disable --now pi-screen-capture.service >/dev/null 2>&1 || true
            systemctl --user stop pi-screen-relay.service >/dev/null 2>&1 || true
        fi
        if ((${#files_written[@]})); then
            rm -f -- "${files_written[@]}"
            systemctl --user daemon-reload >/dev/null 2>&1 || true
        fi
    fi
    rm -f -- "$stage/go2rtc" "$stage/go2rtc.yaml" "$stage/capture.sh" \
        "$stage/pi-screen-relay.service" "$stage/pi-screen-capture.service"
    rmdir -- "$stage"
    return "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

go2rtc_version=v1.11.0
go2rtc_sha256=876cb62cd9140e8bb21db02b4539d44aed5b565bc24996cb94f8b9e87ea035f0
curl --fail --silent --show-error --location --proto '=https' --max-time 90 \
    --output "$stage/go2rtc" \
    "https://github.com/AlexxIT/go2rtc/releases/download/$go2rtc_version/go2rtc_linux_arm64"
printf '%s  %s\n' "$go2rtc_sha256" "$stage/go2rtc" | sha256sum -c -

printf '\n[2/4] Create the ONVIF and RTSP password\n'
read -r -p 'Generate a password? [Y/n] ' password_choice
generated=0
case "$password_choice" in
    ''|[yY])
        password=$(openssl rand -hex 16)
        generated=1
        ;;
    [nN])
        read -r -s -p 'Enter a password (16+ characters using letters, numbers, _ or -): ' password
        printf '\n'
        read -r -s -p 'Enter it again: ' confirmation
        printf '\n'
        [[ "$password" == "$confirmation" ]] || fail 'The passwords did not match. Run the installer again.'
        [[ "$password" =~ ^[A-Za-z0-9_-]{16,}$ ]] ||
            fail 'Use at least 16 letters, numbers, underscores or hyphens.'
        unset confirmation
        ;;
    *) fail 'Run the installer again and answer y or n.' ;;
esac

cat > "$stage/go2rtc.yaml" <<YAML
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
  password: "$password"
  allow_paths: ["/onvif/"]
rtsp:
  listen: "0.0.0.0:8554"
  username: "protect"
  password: "$password"
webrtc:
  listen: ""
YAML

cat > "$stage/capture.sh" <<'CAPTURE'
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
CAPTURE

cat > "$stage/pi-screen-relay.service" <<'UNIT'
[Unit]
Description=Pi desktop ONVIF and RTSP relay

[Service]
ExecStart=%h/.local/share/pi-screen-feed/go2rtc -config %h/.config/pi-screen-feed/go2rtc.yaml
Restart=on-failure
RestartSec=3
NoNewPrivileges=yes
UNIT

cat > "$stage/pi-screen-capture.service" <<'UNIT'
[Unit]
Description=Capture and stream the Pi Wayland desktop
Wants=pi-screen-relay.service
After=pi-screen-relay.service

[Service]
ExecStart=%h/.local/share/pi-screen-feed/capture.sh
Restart=always
RestartSec=3
TimeoutStopSec=15s
NoNewPrivileges=yes

[Install]
WantedBy=default.target
UNIT

printf '\n[3/4] Install and start the user services\n'
install -d -m 700 "$config_dir" "$program_dir"
mkdir -p -- "$unit_dir"
install_file() {
    files_written+=("$3")
    install -m "$1" -- "$2" "$3"
}
install_file 600 "$stage/go2rtc.yaml" "$config"
install_file 700 "$stage/go2rtc" "$binary"
install_file 700 "$stage/capture.sh" "$recorder"
install_file 644 "$stage/pi-screen-relay.service" "$relay_unit"
install_file 644 "$stage/pi-screen-capture.service" "$capture_unit"

services_touched=1
systemctl --user daemon-reload
systemctl --user enable --now pi-screen-capture.service

printf '\n[4/4] Verify the ONVIF endpoint and both RTSP streams\n'
verify_stream() {
    local stream=$1 expected=$2 output
    for ((attempt = 0; attempt < 5; attempt++)); do
        if output=$(timeout 10s ffprobe -v error -rtsp_transport tcp -select_streams v:0 \
            -show_entries stream=codec_name,profile,width,height,r_frame_rate -of compact=p=0 \
            "rtsp://127.0.0.1:8554/$stream" 2>/dev/null) &&
            [[ "$output" == *"codec_name=h264|profile=Main|$expected"* ]]; then
            printf '%s: %s\n' "$stream" "$output"
            return 0
        fi
        sleep 2
    done
    fail "Could not verify $stream. Check that the Pi desktop is visible on an active display. The installer will remove the services and files it added."
}
verify_stream screen_main 'width=1280|height=720|r_frame_rate=30/1'
verify_stream screen_low 'width=640|height=360|r_frame_rate=15/1'

onvif_response=$(curl --fail --silent --show-error --max-time 5 \
    --header 'Content-Type: application/soap+xml' --data-binary @- \
    http://127.0.0.1:1984/onvif/device_service <<'SOAP'
<s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope">
  <s:Body><tds:GetCapabilities xmlns:tds="http://www.onvif.org/ver10/device/wsdl"/></s:Body>
</s:Envelope>
SOAP
) || fail 'Could not reach the go2rtc ONVIF endpoint.'
[[ "$onvif_response" == *GetCapabilitiesResponse* ]] || fail 'The ONVIF endpoint returned an unexpected response.'

complete=1
printf '\nThe Pi feed is ready. Local IPv4 addresses:\n'
ip -brief -4 address show scope global || true
printf '%s\n' 'ONVIF username: protect'
if (( generated )); then
    printf 'ONVIF password (save it in your password manager): %s\n' "$password"
else
    printf '%s\n' 'ONVIF password: use the password you just entered.'
fi
unset password
cat <<'STEPS'

1. Open UniFi Protect and enable Discover Third-Party Cameras under Settings > System.
2. In Devices, use the ? menu > Advanced Adoption. Enter the Pi address as <PI-IP>:1984
   and the username and password above.
3. In Devices > Recording Manager, select the new device. Under Recording Quality,
   keep screen_main as High Quality Stream and select screen_low as Low Quality Stream.
   Click Apply Changes and test live view and any physical Viewport.
4. In Recording Options, set When to Record to Never for live-only use. If you want
   playback, set a camera-specific retention period under Recording Retention.
STEPS
