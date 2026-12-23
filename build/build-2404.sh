#!/bin/bash
# Builds a complete Ubuntu Touch 24.04 flash kit for the Xiaomi Poco X3 Pro (vayu).
# Downloads everything that is needed, builds ubuntu.img without root (fakeroot + mke2fs -d).
#
#   ./build-2404.sh           -> ./vayu-ubuntu-touch-24.04-flashkit/
#   ./build-2404.sh --pack    -> additionally vayu-ubuntu-touch-24.04-flashkit.tar.zst
#
# Needs: curl wget python3 unzip fakeroot e2fsprogs(>=1.43) xz-utils [zstd for --pack]
# Disk:  ~16 GB free during the build (downloads are cached in ./dl)
set -e
umask 022
cd "$(dirname "$(readlink -f "$0")")"
HERE=$PWD
PACK=0; [ "$1" = "--pack" ] && PACK=1

CH=24.04-2.x/arm64/android9plus/stable
REF=surya          # any android9plus device in the channel; only its rootfs is used
SI=https://system-image.ubports.com
API=https://gitlab.com/api/v4/projects/36168575     # ubports .../xiaomi-poco-x3-pro/xiaomi-vayu
HAL=https://ci.ubports.com/job/UBportsCommunityPortsJenkinsCI/job/ubports%252Fporting%252Fcommunity-ports%252Fjenkins-ci%252Fgeneric_arm64/job/halium-11.0/lastSuccessfulBuild/artifact/halium_halium_arm64.tar.xz
DROID_REL=https://github.com/droidian-vayu/droidian-images/releases/download/snapshots
DROID_ZIP=droidian-UNOFFICIAL-phosh-phone-xiaomi_vayu-api30-arm64_20241118.zip
OFOX_URL=https://dl.orangefox.download/67f28343724ba9ed7374ce35   # OrangeFox R11.3 stable vayu
OFOX_SHA=5de5d482b02ced8a9416068314ac45aab94ea01c8a2e50589b2bc11b24dd72be  # its recovery.img
KIT=vayu-ubuntu-touch-24.04-flashkit
WIFI_COUNTRY=${WIFI_COUNTRY:-DE}   # WLAN regulatory domain (driver default is CN)
OUT=out-2404

for t in curl wget python3 unzip fakeroot mke2fs xz sha256sum; do
  command -v $t >/dev/null || { echo "missing tool: $t"; exit 1; }
done
[ $PACK = 1 ] && { command -v zstd >/dev/null || { echo "missing tool: zstd"; exit 1; }; }

step() { echo; echo "==> $*"; }
rm -rf stage $OUT $KIT; mkdir -p $OUT dl out

# ---------------------------------------------------------------- downloads
# Kernel 4.14.221-perf+ (default, tested on the device 2026-12-23): run kernel/build-kernel.sh first,
# it puts its device tarball into out/. Without out/ the original port CI build (kernel
# 4.14.190-halium) is downloaded from GitLab.
if [ ! -f out/device_vayu_usrmerge.tar.xz ]; then
  step "vayu port: latest CI build (kernel 4.14.190-halium, boot.img, dtbo.img, device overlay)"
  echo "note: for kernel 4.14.221-perf+ run kernel/build-kernel.sh before this script"
  # (the /jobs API needs a login, /pipelines does not)
  JOB=$(curl -s "$API/pipelines?ref=master&status=success&per_page=20" | python3 -c "
import json,sys,urllib.request
for p in json.load(sys.stdin):
    jobs=json.load(urllib.request.urlopen('$API/pipelines/%d/jobs' % p['id']))
    for j in jobs:
        if j['name']=='build' and j['status']=='success' and any(a['file_type']=='archive' for a in j.get('artifacts',[])):
            print(j['id']); sys.exit()
sys.exit('no vayu CI build with artifacts found (expired?) - put out/device_vayu_usrmerge.tar.xz next to this script')")
  echo "CI build job: $JOB"
  curl -fsSL -o dl/build-artifact.zip "$API/jobs/$JOB/artifacts"
  unzip -o -q dl/build-artifact.zip 'out/*'
fi

KREL=$(xzcat out/device_vayu_usrmerge.tar.xz | tar -tf - | sed -n 's|^system/usr/lib/modules/\([^/]*\)/$|\1|p' | head -1)
echo "kernel in device overlay: ${KREL:-unknown}"

step "Ubuntu Touch rootfs ($CH)"
ROOTFS=$(curl -fs $SI/$CH/$REF/index.json | python3 -c "
import json,sys; d=json.load(sys.stdin); f=[i for i in d['images'] if i['type']=='full'][-1]
print([x['path'] for x in f['files'] if '/rootfs-' in x['path']][0])")
echo "$ROOTFS"
[ -f dl/$(basename $ROOTFS) ] || wget -q --show-progress $SI$ROOTFS -O dl/$(basename $ROOTFS)

step "Halium 11 generic arm64"
[ -f dl/halium_halium_arm64.tar.xz ] || wget -q --show-progress $HAL -O dl/halium_halium_arm64.tar.xz

step "Droidian vayu image (for vendor.img + vbmeta.img, ~2 GB)"
[ -f dl/$DROID_ZIP ] || wget -q --show-progress $DROID_REL/$DROID_ZIP -O dl/$DROID_ZIP
wget -q $DROID_REL/SHA256SUMS -O dl/droidian.SHA256SUMS
(cd dl && tr -d '\r' < droidian.SHA256SUMS | grep -F "20241118.zip" | head -1 | sed 's/ .*//' | sed "s|\$|  $DROID_ZIP|" | sha256sum -c -)
[ -f dl/droidian/vendor.img ] && [ -f dl/droidian/vbmeta.img ] || unzip -o -q -j dl/$DROID_ZIP data/vendor.img data/vbmeta.img -d dl/droidian

step "OrangeFox recovery R11.3 (vayu)"
[ -f dl/OrangeFox-R11.3-Stable-vayu.zip ] || curl -fL -o dl/OrangeFox-R11.3-Stable-vayu.zip $OFOX_URL
[ -f dl/orangefox/recovery.img ] || unzip -o -q -j dl/OrangeFox-R11.3-Stable-vayu.zip recovery.img -d dl/orangefox
echo "$OFOX_SHA  dl/orangefox/recovery.img" | sha256sum -c -

# ---------------------------------------------------------------- build ubuntu.img
step "Building ubuntu.img"
# OS build info (Settings -> About -> OS build "24.04-2.x"): take the version tarball of the
# reference device from the same channel (build_number + version_detail with tag=24.04-2.x)
# and switch it to vayu. Without it the system only shows "Ubuntu Touch 24.04".
VERSION_TAR=$(curl -fs $SI/$CH/$REF/index.json | python3 -c "
import json,sys; d=json.load(sys.stdin); f=[i for i in d['images'] if i['type']=='full'][-1]
print([x['path'] for x in f['files'] if '/version-' in x['path']][0])")
rm -rf ver; mkdir -p ver
curl -fsSL $SI$VERSION_TAR | xzcat | tar -xf - -C ver
DEVICE_BUILD=$(cat out/device_vayu_usrmerge.tar.build 2>/dev/null | tr -d '[:space:]')
python3 - ver/system/etc/system-image/channel.ini vayu "${DEVICE_BUILD:-vayu}" <<'PYEOF'
import re, sys
p, dev, devbuild = sys.argv[1:]
s = open(p).read()
s = re.sub(r"(?m)^device: .*$", "device: " + dev, s)
s = re.sub(r"device=[^,\n]*", "device=" + devbuild, s)
open(p, "w").write(s)
PYEOF
grep -E "^(channel|device|build_number|version_detail):" ver/system/etc/system-image/channel.ini
grep -q "tag=" ver/system/etc/system-image/channel.ini
tar cJf dl/version.tar.xz -C ver --owner=root --group=root system; rm -rf ver
# Telephony fix: use ofono-binder-plugin + QTI IMS extension instead of ofono-ril-plugin.
# With the ril plugin, SMS that the network delivers over IMS never reach ofono
# (they only arrive in a burst after flight mode / reboot).
cat > dl/vayu-binder.conf <<'BINDER_CONF_EOF'
# ofono-binder-plugin configuration for Xiaomi Poco X3 Pro (vayu)
# The QTI extension (qtibinderpluginext) talks to vendor.qti.hardware.radio.ims::IImsRadio
# (imsradio0/imsradio1) so that SMS delivered over IMS are received.

[Settings]
ExpectSlots = slot1,slot2
SetRadioCapability = off

# slot defaults (apply to slot1 and slot2)
radioInterface = 1.4
extPlugin = qti
emptyPinQuery = false

[slot1]
path = /ril_0
slot = 0

[slot2]
path = /ril_1
slot = 1
BINDER_CONF_EOF
# WLAN fixes (2026-11): the qcacld driver drops the link in bursts and NetworkManager then
# asks for the WiFi password - which nobody can answer while the phone is locked, so WiFi
# stays off until the user reconnects by hand.
#  - power save off (default-wifi-powersave-on.conf sets 3; zz- sorts after it and wins)
#  - wifi-watchdog: every minute, re-activate a saved WiFi when NM gave up, and keep the
#    regulatory domain at $WIFI_COUNTRY (the driver falls back to CN)
#  - WoWLAN (2026-12): without a WoWLAN config the kernel (cfg80211) disconnects WiFi on
#    every suspend, i.e. roughly every 5 minutes while locked. The watchdog enables
#    WoWLAN (disconnect, magic packet, GTK rekey failure - not "any", to save battery).
mkdir -p dl/fixes
printf '[connection]\nwifi.powersave = 2\n' > dl/fixes/zz-wifi-powersave-off.conf
cat > dl/fixes/wifi-watchdog <<'WATCHDOG_EOF'
#!/bin/sh
# wifi-watchdog: re-activate a saved WiFi when NetworkManager has given up
# (e.g. "no secrets" while the phone is locked), keep the WiFi country code and
# keep WoWLAN enabled so the link survives suspend.
IF=wlan0
COUNTRY=__WIFI_COUNTRY__
if [ -n "$COUNTRY" ] && ! iw reg get 2>/dev/null | grep -q "country $COUNTRY:"; then
  iw reg set "$COUNTRY" 2>/dev/null || true
fi
for P in /sys/class/ieee80211/*; do                       # WoWLAN: stay connected in suspend
  [ -e "$P" ] || continue; P=${P##*/}
  if iw phy "$P" wowlan show 2>/dev/null | grep -q 'WoWLAN is disabled'; then
    iw phy "$P" wowlan enable disconnect magic-packet gtk-rekey-failure 2>/dev/null &&
      logger -t wifi-watchdog "enabled WoWLAN on $P"
  fi
done
[ "$(nmcli -t radio wifi)" = enabled ] || exit 0          # WiFi off / flight mode
STATE=$(nmcli -t -f DEVICE,STATE device | awk -F: -v i="$IF" '$1==i{print $2}')
[ "$STATE" = disconnected ] || exit 0                      # connected or busy -> leave it
VISIBLE=$(nmcli -t -f SSID device wifi list ifname "$IF" --rescan auto 2>/dev/null)
nmcli -t -f NAME,TYPE,AUTOCONNECT connection show | while IFS=: read -r NAME TYPE AC; do
  [ "$TYPE" = 802-11-wireless ] && [ "$AC" = yes ] || continue
  [ "$(nmcli -g 802-11-wireless.mode connection show "$NAME")" = ap ] && continue
  SSID=$(nmcli -g 802-11-wireless.ssid connection show "$NAME")
  printf '%s\n' "$VISIBLE" | grep -qxF "$SSID" || continue
  logger -t wifi-watchdog "$IF disconnected, re-activating '$NAME'"
  nmcli --wait 45 connection up "$NAME" ifname "$IF" >/dev/null 2>&1 && exit 0
done
WATCHDOG_EOF
sed -i "s/__WIFI_COUNTRY__/$WIFI_COUNTRY/" dl/fixes/wifi-watchdog
cat > dl/fixes/wifi-watchdog.service <<'UNIT_EOF'
[Unit]
Description=Reconnect a saved WiFi when NetworkManager gave up
After=NetworkManager.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/wifi-watchdog
UNIT_EOF
cat > dl/fixes/wifi-watchdog.timer <<'UNIT_EOF'
[Unit]
Description=Check WiFi every minute

[Timer]
OnBootSec=1min
OnUnitActiveSec=1min
AccuracySec=10s

[Install]
WantedBy=timers.target
UNIT_EOF
# Bluetooth contact sync to cars (utCarSync, github.com/dd6ds/utCarSync, UBports MR
# lomiri-obex-call-data!3): bluez-obexd with the Lomiri PBAP phonebook backend plus the
# lomiri-obex-call-data D-Bus service, so car head units can load contacts and call history.
UTCARSYNC_DEBS=$(ls "$HERE"/extras/utcarsync/*.deb 2>/dev/null | tr '\n' ' ')
[ -n "$UTCARSYNC_DEBS" ] || echo "note: no extras/utcarsync/*.deb next to the script - building without Bluetooth contact sync"
#  - camera-provider-kick: the camera provider started at boot crashes on the first
#    camera open (no picture until the app is reopened); replace it once after boot.
cat > dl/fixes/camera-provider-kick <<'CAMKICK_EOF'
#!/bin/sh
# Xiaomi Poco X3 Pro (vayu) / Ubuntu Touch:
# The vendor camera provider started during boot aborts in CamX
# SensorNode::AcquireDevice (CSLAcquireDeviceHW) on the first camera open ->
# the first app start shows no picture; the provider instance Android starts
# after that crash works. So replace the boot instance once, after boot.
# Note: "setprop ctl.restart" does not work here - init cannot create the
# process cgroup (read-only fs), so its SIGKILL to the process group misses.
# Kill the process directly instead; Android init restarts it.
SVC=vendor.camera-provider-2-4
PAT='/vendor/bin/hw/android.hardware.camera.provider@2.4-service'
i=0
while [ "$(getprop sys.boot_completed)" != "1" ] && [ $i -lt 120 ]; do
  sleep 2; i=$((i+1))
done
sleep 10
OLD=$(pgrep -f "$PAT" | tr '\n' ' ')
if [ -z "$OLD" ]; then
  logger -t camera-provider-kick "camera provider not running, nothing to do"
  exit 0
fi
pkill -9 -f "$PAT"
i=0
while [ $i -lt 15 ]; do
  sleep 1; i=$((i+1))
  NEW=$(pgrep -f "$PAT" | tr '\n' ' ')
  [ -n "$NEW" ] && [ "$NEW" != "$OLD" ] && break
done
logger -t camera-provider-kick "restarted camera provider (old pid: $OLD new pid: ${NEW:-none}, init state: $(getprop init.svc.$SVC))"
CAMKICK_EOF
cat > dl/fixes/camera-provider-kick.service <<'UNIT_EOF'
[Unit]
Description=Restart the Android camera provider once after boot (vayu first-open fix)
After=lxc-android-config.service
Requires=lxc-android-config.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/camera-provider-kick
RemainAfterExit=yes

[Install]
WantedBy=graphical.target
UNIT_EOF
cat > dl/fixes/70-vayu-headset-jack.rules <<'RULES_EOF'
# Xiaomi Poco X3 Pro (vayu): wired headset detection.
# PulseAudio (pulseaudio-modules-droid, droid-extcon) uses only ONE input device with
# switch events for jack detection and picked "USB_3_5 Jack" (USB-C adapter), which never
# reports the built-in 3.5 mm jack -> headset "not available", sound stays on the speaker.
# Hide that device from PulseAudio so it uses "Headset Jack" instead.
ACTION=="add", SUBSYSTEM=="input", KERNEL=="event[0-9]*", ATTRS{name}=="*USB_3_5 Jack", GROUP="root", MODE="0600"
RULES_EOF
cat > dl/fixes/deb-register.py <<'PYEOF'
# register .deb packages that were unpacked into the rootfs in its dpkg database
import os, re, subprocess, sys
root = sys.argv[1]
status_p = os.path.join(root, "var/lib/dpkg/status")
blocks = open(status_p).read().strip("\n").split("\n\n")
for deb in sys.argv[2:]:
    ctrl = subprocess.run(["dpkg-deb", "-f", deb], capture_output=True, text=True, check=True).stdout.rstrip("\n")
    pkg = re.search(r"(?m)^Package: (\S+)", ctrl).group(1)
    arch = re.search(r"(?m)^Architecture: (\S+)", ctrl).group(1)
    lines = ctrl.split("\n")
    lines.insert(1, "Status: install ok installed")
    blocks = [b for b in blocks if not re.search(r"(?m)^Package: %s$" % re.escape(pkg), b)
              or not re.search(r"(?m)^Architecture: (%s|all)$" % re.escape(arch), b)]
    blocks.append("\n".join(lines))
    info = os.path.join(root, "var/lib/dpkg/info")
    names = subprocess.run(["dpkg-deb", "-c", deb], capture_output=True, text=True, check=True).stdout
    paths = []
    for l in names.splitlines():
        f = l.split(None, 5)[5].split(" -> ")[0]
        f = "/" + f.lstrip("./").rstrip("/")
        if f != "/": paths.append(f)
    base = pkg + (":" + arch if os.path.exists(os.path.join(info, pkg + ":" + arch + ".list")) else "")
    open(os.path.join(info, base + ".list"), "w").write("/.\n" + "\n".join(paths) + "\n")
    tmp = os.path.join(root, "tmp", "deb-ctrl-" + pkg)
    os.makedirs(tmp, exist_ok=True)
    subprocess.run(["dpkg-deb", "-e", deb, tmp], check=True)
    for f in os.listdir(tmp):
        if f in ("control", "conffiles"): continue
        os.replace(os.path.join(tmp, f), os.path.join(info, base + "." + f))
    os.system("rm -rf '%s'" % tmp)
    print("registered", pkg)
blocks.sort(key=lambda b: re.search(r"(?m)^Package: (\S+)", b).group(1))
open(status_p, "w").write("\n\n".join(blocks) + "\n")
PYEOF
LIST="dl/$(basename $ROOTFS) dl/halium_halium_arm64.tar.xz out/device_vayu_usrmerge.tar.xz dl/version.tar.xz"
fakeroot -- bash -ec '
umask 022
mkdir -p stage; cd stage
first=1
for f in '"$LIST"'; do
  echo "extract $f"
  if [ $first = 1 ]; then
    xzcat ../$f | tar --numeric-owner -xf -; first=0
  else
    # overlays: keep existing dir modes and symlinks, strip group/other write from what they add
    xzcat ../$f | tar --numeric-owner --no-overwrite-dir --keep-directory-symlink -xf -
    xzcat ../$f | tar -tf - | grep "^system/." | sed "s|/$||" | while read p; do
      [ -L "$p" ] || [ -k "$p" ] || chmod go-w "$p" 2>/dev/null || true
    done
  fi
done
# telephony fix: ofono-binder-plugin (selected via device-info OfonoPlugin) + QTI IMS extension
install -m 644 ../dl/vayu-binder.conf system/etc/ofono/binder.conf
grep -q "^  OfonoPlugin:" system/etc/deviceinfo/devices/vayu.yaml || \
  sed -i "/^vayu:/a\\  OfonoPlugin: binder" system/etc/deviceinfo/devices/vayu.yaml
grep -q "^  OfonoPlugin: binder" system/etc/deviceinfo/devices/vayu.yaml
# display cutouts (same as the 26.04 kit, tested there 2026-12-12): keep the collapsed top
# panel clear of the rounded corners (radius 106 px) and the punch-hole camera
# (x 504..576, 91 px high) so the clock on the right is fully visible; Lomiri then
# uses its WithCutouts panel. Panel pixels "x y w h".
grep -q "DisplayCutoutsCollapsed" system/etc/deviceinfo/devices/vayu.yaml || \
  printf "  DisplayCutoutsCollapsed: \"0 0 50 60,496 0 88 91,1030 0 50 60\"\n" >> system/etc/deviceinfo/devices/vayu.yaml
# WLAN fixes
install -m 644 ../dl/fixes/zz-wifi-powersave-off.conf system/etc/NetworkManager/conf.d/
mkdir -p system/usr/local/bin system/etc/systemd/system/timers.target.wants
install -m 755 ../dl/fixes/wifi-watchdog system/usr/local/bin/wifi-watchdog
install -m 644 ../dl/fixes/wifi-watchdog.service ../dl/fixes/wifi-watchdog.timer system/etc/systemd/system/
ln -sf /etc/systemd/system/wifi-watchdog.timer system/etc/systemd/system/timers.target.wants/wifi-watchdog.timer
install -m 755 ../dl/fixes/camera-provider-kick system/usr/local/bin/camera-provider-kick
install -m 644 ../dl/fixes/camera-provider-kick.service system/etc/systemd/system/
mkdir -p system/etc/systemd/system/graphical.target.wants
ln -sf /etc/systemd/system/camera-provider-kick.service system/etc/systemd/system/graphical.target.wants/camera-provider-kick.service
mkdir -p system/etc/udev/rules.d
install -m 644 ../dl/fixes/70-vayu-headset-jack.rules system/etc/udev/rules.d/
# Bluetooth contact sync (utCarSync)
for deb in '"$UTCARSYNC_DEBS"'; do
  echo "unpack $(basename $deb)"; dpkg-deb -x "$deb" system/
done
[ -z "'"$UTCARSYNC_DEBS"'" ] || python3 ../dl/fixes/deb-register.py system '"$UTCARSYNC_DEBS"'
chmod 0755 system
if [ -e system/var/lib/lxc/android/system.img ]; then mv system/var/lib/lxc/android/system.img system/var/lib/lxc/android/android-rootfs.img; fi
cp partitions/* ../'"$OUT"'/ 2>/dev/null || true
SZ=$(du -sm system | cut -f1); SZ=$((SZ+700))
echo "rootfs ${SZ}M"
truncate -s ${SZ}M ../'"$OUT"'/ubuntu.img
mkfs.ext4 -F -q -d system ../'"$OUT"'/ubuntu.img
'
rm -rf stage
e2fsck -fn $OUT/ubuntu.img >/dev/null

# ---------------------------------------------------------------- assemble kit
step "Assembling $KIT/"
mkdir -p $KIT/images $KIT/build/out
mv $OUT/ubuntu.img $OUT/boot.img $OUT/dtbo.img $KIT/images/
cp -l dl/droidian/vendor.img dl/droidian/vbmeta.img $KIT/images/ 2>/dev/null || cp dl/droidian/vendor.img dl/droidian/vbmeta.img $KIT/images/
cp dl/orangefox/recovery.img $KIT/images/orangefox-R11.3-vayu-recovery.img
cp "$HERE/$(basename "$0")" $KIT/build/
cp out/device_vayu_usrmerge.tar.xz $KIT/build/out/
[ -f out/device_vayu_usrmerge.tar.build ] && cp out/device_vayu_usrmerge.tar.build $KIT/build/out/
if [ -d "$HERE/extras" ]; then cp -r "$HERE/extras" $KIT/build/; fi
if [ -d "$HERE/kernel" ]; then
  mkdir -p $KIT/build/kernel
  cp "$HERE"/kernel/build-kernel.sh "$HERE"/kernel/*.patch.xz $KIT/build/kernel/
fi
# screenshots referenced by the READMEs (taken on the device, not downloadable)
for d in "$HERE/screenshots" "$HERE/../screenshots"; do
  [ -d "$d" ] && { mkdir -p $KIT/screenshots; cp "$d"/*.png $KIT/screenshots/; break; }
done
[ -d $KIT/screenshots ] || echo "note: no screenshots/ folder found next to the script - README images will be missing"
cat > $KIT/README.md <<'README_EN_EOF'
# Ubuntu Touch 24.04 for Xiaomi Poco X3 Pro (vayu) – Flash Kit

*Deutsche Version: [README.de.md](README.de.md)*

Unofficial Ubuntu Touch image for the Poco X3 Pro (codename **vayu**), built from:

| Part | Source |
|---|---|
| Rootfs | UBports **24.04-2.3 stable** (Ubuntu 24.04.5 LTS, 2026-12-08), from system-image.ubports.com |
| Kernel / boot.img | **4.14.221-perf+**: kernel of the community port (4.14.190-halium) + linux-stable 4.14.191 … 4.14.221 (31 stable updates with security fixes), built with `build/kernel/build-kernel.sh` |
| dtbo.img / device overlay | Community port `ubports/porting/community-ports/android11/xiaomi-poco-x3-pro/xiaomi-vayu` (CI build 2026-10-19) |
| Halium | Halium 11 generic arm64 (UBports Jenkins) |
| vendor.img / vbmeta.img | Droidian vayu snapshot 2024-11-18 (MIUI vendor with Linux fixes) |
| Recovery | OrangeFox R11.3 stable for vayu (only booted temporarily, never installed) |
| Telephony | `ofono-binder-plugin` + QTI IMS extension instead of the port's default `ofono-ril-plugin` (needed to receive SMS, see [Troubleshooting](#troubleshooting)) |
| Extra fixes | WiFi standby, camera first start, clock position, wired headset, car phone book (see [Fixes](#fixes-on-top-of-the-community-port)) |

### Fixes on top of the community port

| Problem | Fix in this kit |
|---|---|
| SMS can be sent but are not received | `ofono-binder-plugin` + QTI IMS extension (`/etc/ofono/binder.conf`, `OfonoPlugin: binder`) |
| WiFi drops while the phone is locked (about every 5 minutes) | the kernel disconnects on every suspend when no WoWLAN is configured – `wifi-watchdog` enables WoWLAN (wake on disconnect / magic packet / GTK rekey failure) |
| WiFi stays off after a drop ("no secrets" while locked) | `wifi-watchdog` timer (every minute) re-activates the saved WiFi, power save off (`zz-wifi-powersave-off.conf`), WiFi country `DE` (driver default is CN; `WIFI_COUNTRY=xx ./build-2404.sh` for another country) |
| Camera shows no picture on the first start after boot (works after reopening the app) | the camera provider started during boot crashes on the first open (CamX `SensorNode::AcquireDevice`) – `camera-provider-kick.service` replaces it once after boot |
| Wired 3.5 mm headset not detected, sound stays on the speaker | PulseAudio uses only one jack input device and picked `USB_3_5 Jack` (USB-C adapter) instead of `Headset Jack` – `/etc/udev/rules.d/70-vayu-headset-jack.rules` hides it from PulseAudio |
| Clock in the top panel cut off by the rounded corner | `DisplayCutoutsCollapsed: "0 0 50 60,496 0 88 91,1030 0 50 60"` keeps the corners and the punch-hole camera free (same as the 26.04 kit) |
| Car infotainment cannot read the phone book / show caller names | utCarSync: `bluez-obexd` with Lomiri PBAP backend + `lomiri-obex-call-data` (`build/extras/utcarsync/`, registered in dpkg) |

> ⚠️ This is **not** an official UBports release and the device is **not** in the UBports installer.
> A new install wipes **all data** on the phone (`./flash.sh --update` keeps it). Use at your own risk.

## Hardware support

Tested on 2026-10-28 with this kit (UT 24.04-2.2 stable) on a Poco X3 Pro (MIUI 12.5.5 EEA firmware base).
Re-tested 2026-12-18/21 with 24.04-2.3 (`./flash.sh --update`): OS build, SMS receive, camera on first start,
WiFi staying connected while locked, clock position, wired 3.5 mm headset (2026-12-23). Car phone book sync is not re-tested with this image yet.
Kernel 4.14.221-perf+ tested 2026-12-23: boot, WiFi + WoWLAN, SMS, calls, camera, sound + headset, Bluetooth, charging.
A merge up to the last 4.14 release (4.14.336) builds but does not boot yet – work in progress, not part of this kit.

| Function | Status |
|---|---|
| Wi-Fi | ✅ WORKS |
| Bluetooth | ✅ WORKS |
| Camera | ✅ WORKS |
| Sound | ✅ WORKS |
| Battery charging | ✅ WORKS |
| Airplane mode | ✅ WORKS |
| Hotspot | ✅ WORKS |
| GPS | ✅ WORKS |
| Mobile network / phone calls | ✅ WORKS |
| SMS send / receive | ✅ WORKS |
| Torchlight | ✅ WORKS |
| Switching between cameras | ✅ WORKS |
| Video | ✅ WORKS |
| Data connection | ✅ WORKS |
| PIN unlock | ✅ WORKS |
| Volume control in calls | ✅ WORKS |
| Battery percentage | ✅ WORKS |
| Offline charging | ✅ WORKS |
| SD card storage | ✅ WORKS |
| Shutdown / Reboot | ✅ WORKS |

### Screenshots

<table>
<tr><td align="center"><img src="screenshots/sysinfo.png" width="220" alt="System info"><br><sub>System info</sub></td><td align="center"><img src="screenshots/wifi-mobile.png" width="220" alt="Wi-Fi + mobile network"><br><sub>Wi-Fi + mobile network</sub></td><td align="center"><img src="screenshots/bluetooth.png" width="220" alt="Bluetooth (MeshCore node found)"><br><sub>Bluetooth (MeshCore node found)</sub></td></tr>
<tr><td align="center"><img src="screenshots/battery.png" width="220" alt="Battery / charging"><br><sub>Battery / charging</sub></td><td align="center"><img src="screenshots/camera.png" width="220" alt="Camera"><br><sub>Camera</sub></td><td align="center"><img src="screenshots/hotspot.png" width="220" alt="Hotspot"><br><sub>Hotspot</sub></td></tr>
<tr><td align="center"><img src="screenshots/hotspot-setup.png" width="220" alt="Hotspot setup"><br><sub>Hotspot setup</sub></td><td align="center"><img src="screenshots/location.png" width="220" alt="Location"><br><sub>Location</sub></td><td align="center"><img src="screenshots/location-settings.png" width="220" alt="Location settings (GPS)"><br><sub>Location settings (GPS)</sub></td></tr>
</table>

<details><summary>Full feature matrix (layout of devices.ubuntu-touch.io)</summary>

✅ = works · ❔ = not tested yet

| Category | Feature | Status |
|---|---|---|
| Actors | Manual brightness | ❔ |
|  | Notification LED | ❔ |
|  | Torchlight | ✅ |
|  | Vibration | ❔ |
| Camera | Flashlight | ❔ |
|  | Photo | ✅ |
|  | Switching between cameras | ✅ |
|  | Video | ✅ |
| Cellular | Change audio routings | ❔ |
|  | Incoming, outgoing calls | ✅ |
|  | Carrier info, signal strength | ✅ |
|  | Data connection | ✅ |
|  | Dual SIM functionality | ❔ |
|  | MMS in, out | ❔ |
|  | PIN unlock | ✅ |
|  | SMS in, out | ✅ |
|  | Voice in calls | ✅ |
|  | LTE calling (VoLTE) | ❔ |
|  | Volume control in calls | ✅ |
| Endurance | 24+ hours battery lifetime | ❔ |
|  | 7+ days stability | ❔ |
| GPU | Boot into UI | ✅ |
|  | Hardware video playback | ❔ |
| Misc | AppArmor patches | ❔ |
|  | Battery percentage | ✅ |
|  | Reset to factory defaults | ❔ |
|  | Offline charging | ✅ |
|  | Online charging | ✅ |
|  | Recovery image | ❔ |
|  | RTC time | ❔ |
|  | SD card storage | ✅ |
|  | Shutdown / Reboot | ✅ |
|  | Waydroid | ❔ |
|  | Wireless External monitor | ❔ |
| Network | Bluetooth | ✅ |
|  | Flight mode | ✅ |
|  | Hotspot | ✅ |
|  | NFC | ❔ |
|  | WiFi | ✅ |
| Sensors | Automatic brightness | ❔ |
|  | Double touch to wake | ❔ |
|  | Fingerprint reader | ❔ |
|  | GPS | ✅ |
|  | Proximity | ❔ |
|  | Rotation | ❔ |
|  | Touchscreen | ✅ |
| Sound | Earphones | ❔ |
|  | Loudspeaker | ✅ |
|  | Microphone | ✅ |
|  | Volume control | ✅ |
| USB | ADB access | ❔ |
|  | MTP access | ❔ |

</details>

## Contents

```
flash.sh                  automated flashing script (Linux)
SHA256SUMS                checksums of the images
images/
  boot.img                UT kernel + halium initramfs
  dtbo.img                device tree overlay (matches the kernel)
  vbmeta.img              flashed with verification disabled
  vendor.img              Droidian vayu vendor
  orangefox-R11.3-vayu-recovery.img
  ubuntu.img              Ubuntu Touch 24.04 rootfs (copied to /data)
screenshots/              screenshots taken on the device
build/
  build-2404.sh           downloads + builds the complete kit, no root needed
  extras/utcarsync/       utCarSync debs (car phone book), baked into ubuntu.img
  kernel/                 kernel 4.14.221-perf+ = port kernel + linux-stable 4.14.191..221 (patch + build-kernel.sh)
  out/device_vayu_usrmerge.tar.xz
```

## Requirements & installation notes

Go through this list before you start – most failed installs come from a missing item here.

### Phone

- **Poco X3 Pro, codename `vayu`** (global/EEA model M2102J20SG). `flash.sh` aborts unless `fastboot getvar product` reports `vayu`.
- **Firmware base MIUI 12.5.x / Android 11** (check under *Settings → About phone*). Tested on MIUI 12.5.5 EEA.
  The kit only replaces boot, dtbo, vbmeta and vendor – the phone's own firmware partitions (modem, DSP, …) stay
  and have to match Halium 11. If the phone already runs MIUI 13/14 (Android 12/13), first flash a MIUI 12.5
  fastboot ROM for vayu with Xiaomi's `flash_all.sh`. Check `fastboot getvar anti` beforehand and never flash a ROM
  with a lower anti-rollback index than the phone reports.
- **Unlocked bootloader** (step 1) – plan for Xiaomi's waiting time of **168 hours (7 days)**.
- **Xiaomi account with a phone number** and a **SIM card with mobile data** to bind the account (step 1.1).
- **Battery at least 50 %** – the phone switches between bootloader, fastbootd and recovery and must not run out.
- **Back up everything**: unlocking and flashing wipe the internal storage completely.
  A microSD card is not touched, but remove it to be safe.

### Linux PC

- Linux with bash (developed on Linux Mint 22). `flash.sh` does not run on Windows; macOS is untested.
- Packages:

  | Distribution | Command |
  |---|---|
  | Debian / Ubuntu / Linux Mint | `sudo apt install adb fastboot android-sdk-platform-tools-common python3 python3-venv zstd` |
  | Fedora | `sudo dnf install android-tools python3 zstd` |
  | Arch / Manjaro | `sudo pacman -S android-tools android-udev python zstd` |

  `zstd` is only needed to unpack the `.tar.zst` release archive.
- **`fastboot` version 31 or newer** (`fastboot --version`) – older versions cannot switch to fastbootd
  (`fastboot reboot fastboot`), which is needed for `vendor.img`. If your distribution ships an older one, download
  Google's *SDK Platform-Tools* for Linux, unpack them and put them first in `PATH`:
  `export PATH="$HOME/platform-tools:$PATH"`.
- **USB permissions**: without a udev rule `fastboot devices` shows `no permissions`. The packages above
  (`android-sdk-platform-tools-common` / `android-udev`) install suitable rules. Otherwise create
  `/etc/udev/rules.d/51-android.rules`:

  ```
  SUBSYSTEM=="usb", ATTR{idVendor}=="2717", MODE="0660", TAG+="uaccess"
  SUBSYSTEM=="usb", ATTR{idVendor}=="18d1", MODE="0660", TAG+="uaccess"
  ```

  then `sudo udevadm control --reload-rules && sudo udevadm trigger` and re-plug the phone.
- **USB cable / port**: a data cable, connected directly to the PC (no hub). If fastboot hangs or reports
  `FAILED (Status read failed)`, try a USB 2.0 port – the Xiaomi bootloader is picky with some USB 3 controllers.
- **Disk space**: about 6 GB for the unpacked kit, about 16 GB for a rebuild (see below).

### Pre-flight check

```bash
cd vayu-ubuntu-touch-24.04-flashkit
fastboot --version                       # 31 or newer
(cd images && sha256sum -c ../SHA256SUMS) # every line: OK
# phone in fastboot mode (power off, hold Vol- + Power), connected via USB:
fastboot devices                         # <serial>  fastboot
fastboot getvar product                  # product: vayu
fastboot getvar unlocked                 # unlocked: yes  (after step 1)
fastboot getvar anti                     # note the anti-rollback index
```

Time needed: unlocking up to 7 days (waiting time), flashing about 10 minutes, first boot 1–3 minutes.

---

## Step 1 – Unlock the bootloader (with miunlock in a Python venv)

Xiaomi's official Mi Unlock tool is Windows-only; **miunlock** is a Python reimplementation that works on Linux.

### 1.1 Prepare the Xiaomi account and the phone

1. The Xiaomi account **must have a phone number** attached, otherwise miunlock fails with
   `code 20041: your MI ID is not associated with a phone number`.
   Accounts that were created via *Sign in with Google* often have no phone number/password –
   in that case create a new Xiaomi account **registered with a phone number**.
2. On the phone: **Settings → About phone → All specs → tap "MIUI version" 7×** to enable developer mode
   (not "Kernel version" – that opens the CIT test menu).
3. **Settings → Additional settings → Developer options**:
   - enable **OEM unlocking** and **USB debugging**
   - sign in with the Xiaomi account (Settings → Mi Account)
4. Insert a **SIM card**, switch **Wi-Fi off** and **mobile data on**, then
   **Developer options → Mi Unlock status → Add account and device**. Wait for "Added successfully".
   The SIM can be removed afterwards.

### 1.2 Install miunlock in a venv

```bash
python3 -m venv ~/poco_X3_pro
source ~/poco_X3_pro/bin/activate
pip install miunlock          # no --user inside a venv!
```

### 1.3 Unlock

```bash
source ~/poco_X3_pro/bin/activate
adb reboot bootloader         # or: power off, hold Vol- + Power
fastboot devices              # must show the device
miunlock                      # log in with the SAME Xiaomi account
```

- First run usually returns `code 20036: Please unlock 168 hours later`.
  **Wait the full time (7 days) and do NOT add the account in Mi Unlock status again** – that restarts the timer.
- If miunlock prints a `notificationUrl`, open it in a browser, confirm your identity (SMS), then run miunlock again.
- After the waiting time run `miunlock` again; it fetches the signed token and unlocks the bootloader
  (if asked, run `fastboot oem unlock`). **The phone is wiped.**
- Check: `fastboot getvar unlocked` → `unlocked: yes`.

Useful checks: `fastboot getvar product` → `vayu`, `fastboot getvar anti` (anti-rollback index – never flash firmware older than it allows).

---

## Step 2 – Flash Ubuntu Touch

### 2a. Automatic

```bash
cd vayu-ubuntu-touch-24.04-flashkit
# phone in FASTBOOT mode (power off, hold Vol- + Power), connected via USB
./flash.sh
```

The script verifies checksums and the device, flashes everything, temporarily boots OrangeFox,
formats `/data` as ext4, copies `ubuntu.img` and reboots.
`./flash.sh --rootfs-only` only re-formats `/data` and copies a new `ubuntu.img` (e.g. after a rebuild).
`./flash.sh --update` updates an existing installation: flashes `boot`/`dtbo` and replaces only `/data/ubuntu.img` –
apps, settings, contacts, messages and WiFi passwords in `/data/user-data` are **kept** (backup first anyway).

### 2b. Manual

```bash
cd images
# bootloader fastboot
fastboot flash boot boot.img
fastboot flash dtbo dtbo.img
fastboot --disable-verity --disable-verification flash vbmeta vbmeta.img

# vendor lives in the dynamic "super" partition -> needs fastbootd
fastboot reboot fastboot
fastboot getvar is-userspace          # must say: yes
fastboot flash vendor vendor.img

# boot OrangeFox temporarily
fastboot reboot bootloader
fastboot boot orangefox-R11.3-vayu-recovery.img

# in OrangeFox (adb shows "recovery"):
adb shell 'umount /data; umount /sdcard; mke2fs -F -t ext4 /dev/block/by-name/userdata'
adb shell 'mount -t ext4 /dev/block/by-name/userdata /data'
adb push ubuntu.img /data/ubuntu.img
adb shell 'sync; umount /data'
adb reboot
```

Notes:
- `fastboot flash vendor` in the normal bootloader fails with `Partition not found` – use fastbootd.
- `/data` is formatted as **ext4** (OrangeFox's "Format data" creates f2fs).
- MIUI 12.5.9 is **not** required; any MIUI 12.5 (Android 11) firmware works.

## Step 3 – First boot

The first boot takes 1–3 minutes, then the Ubuntu Touch welcome wizard appears.
See [Hardware support](#hardware-support) for what has been tested.

## Rebuilding the whole kit

A single script downloads and builds **everything** – it also works on its own, outside the kit:

```bash
./build/build-2404.sh          # -> ./build/vayu-ubuntu-touch-24.04-flashkit/
./build/build-2404.sh --pack   # additionally creates the .tar.zst + .sha256
```

Needs `curl wget python3 unzip fakeroot e2fsprogs (mke2fs >= 1.43) xz-utils` (`zstd` for `--pack`)
and about **16 GB** free disk space. **No root/sudo needed** (fakeroot + `mke2fs -d`).
Downloads are cached in `dl/` next to the script, so a second run is much faster.

What it does:
1. latest successful CI build of the vayu port (kernel, `boot.img`, `dtbo.img`, device overlay) –
   skipped if `out/device_vayu_usrmerge.tar.xz` already exists next to the script
   (GitLab deletes CI artifacts after ~30 days, so keep that file!)
2. current UBports **24.04-2.x stable** rootfs from system-image.ubports.com
3. Halium 11 generic arm64
4. Droidian vayu image (~2 GB, checksum verified) → `vendor.img`, `vbmeta.img`
5. OrangeFox R11.3 for vayu (checksum verified) → recovery image
6. adds the [fixes](#fixes-on-top-of-the-community-port), builds `ubuntu.img`, writes `flash.sh`, `SHA256SUMS` and these READMEs

Then flash with `./flash.sh` (new install), `./flash.sh --update` (keep data) or `./flash.sh --rootfs-only` (only a new `ubuntu.img`, wipes data).

## Troubleshooting

| Problem | Fix |
|---|---|
| `adb: no devices` | enable USB debugging, accept the prompt, try another cable; udev rule for vendor `2717`/`18d1` |
| `no permissions` in `fastboot devices` | udev rule missing (see [Requirements](#requirements--installation-notes)), re-plug the phone |
| `fastboot reboot fastboot` fails / stays in bootloader | `fastboot` too old – use Google's current platform-tools (version 31+) |
| fastboot hangs / `FAILED (Status read failed)` | USB 2.0 port, no hub, different cable |
| miunlock `20041` | no phone number on the Xiaomi account (see 1.1) |
| miunlock `20036` | waiting time – do not re-add the account |
| `Partition not found` (vendor) | flash vendor from fastbootd (`fastboot reboot fastboot`) |
| boot loop / back to fastboot | re-check boot.img + dtbo.img, re-run `./flash.sh` |
| Back to Android | flash a MIUI fastboot ROM for vayu with Xiaomi's `flash_all.sh` (not `flash_all_lock`!) |
| SMS can be sent but not received; they only arrive in a burst after flight mode / reboot | the network delivers SMS over IMS, which `ofono-ril-plugin` does not receive – this kit already uses `ofono-binder-plugin`; for older installs see below |

### SMS fix for an existing installation

Images built before 2026-10-31 still use `ofono-ril-plugin`. On the 1&1 network (and probably with other carriers that
deliver SMS over IMS) incoming SMS then stay in the network until the next re-registration. Switch to
`ofono-binder-plugin` + QTI IMS extension – the packages are already part of the rootfs:

```bash
# on the PC: save the BINDER_CONF_EOF block from build/build-2404.sh as binder.conf, then
adb push binder.conf /home/phablet/binder.conf
adb shell                       # phone unlocked and connected
# on the phone:
sudo mount -o remount,rw /
sudo install -m 644 ~/binder.conf /etc/ofono/binder.conf
sudo sed -i '/^vayu:/a\  OfonoPlugin: binder' /etc/deviceinfo/devices/vayu.yaml
device-info get OfonoPlugin     # must print: binder
sudo reboot
```

To undo: delete `/etc/ofono/binder.conf` and the `OfonoPlugin` line in `/etc/deviceinfo/devices/vayu.yaml`, then reboot.

## Credits

UBports, the vayu community porters (Verevka et al.), Droidian vayu team (`droidian-vayu` on GitHub),
OrangeFox Recovery, offici5l/MiUnlockTool (`miunlock`).
README_EN_EOF
cat > $KIT/README.de.md <<'README_DE_EOF'
# Ubuntu Touch 24.04 für Xiaomi Poco X3 Pro (vayu) – Flash-Kit

*English version: [README.md](README.md)*

Inoffizielles Ubuntu-Touch-Image für das Poco X3 Pro (Codename **vayu**), gebaut aus:

| Teil | Quelle |
|---|---|
| Rootfs | UBports **24.04-2.3 stable** (Ubuntu 24.04.5 LTS, 08.12.2026), von system-image.ubports.com |
| Kernel / boot.img | **4.14.221-perf+**: Kernel des Community-Ports (4.14.190-halium) + linux-stable 4.14.191 … 4.14.221 (31 Stable-Updates mit Sicherheitsfixes), gebaut mit `build/kernel/build-kernel.sh` |
| dtbo.img / Device-Overlay | Community-Port `ubports/porting/community-ports/android11/xiaomi-poco-x3-pro/xiaomi-vayu` (CI-Build 19.10.2026) |
| Halium | Halium 11 generic arm64 (UBports Jenkins) |
| vendor.img / vbmeta.img | Droidian vayu Snapshot 18.11.2024 (MIUI-Vendor mit Linux-Fixes) |
| Recovery | OrangeFox R11.3 stable für vayu (wird nur temporär gestartet, nie installiert) |
| Telefonie | `ofono-binder-plugin` + QTI-IMS-Erweiterung statt des Port-Standards `ofono-ril-plugin` (nötig für SMS-Empfang, siehe [Fehlerbehebung](#fehlerbehebung)) |
| Zusätzliche Fixes | WLAN im Standby, Kamera beim ersten Start, Position der Uhrzeit, Kabel-Headset, Telefonbuch im Auto (siehe [Fixes](#fixes-zusätzlich-zum-community-port)) |

### Fixes zusätzlich zum Community-Port

| Problem | Fix in diesem Kit |
|---|---|
| SMS senden geht, Empfang nicht | `ofono-binder-plugin` + QTI-IMS-Erweiterung (`/etc/ofono/binder.conf`, `OfonoPlugin: binder`) |
| WLAN bricht im gesperrten Zustand ab (etwa alle 5 Minuten) | der Kernel trennt bei jedem Einschlafen, wenn kein WoWLAN eingerichtet ist – `wifi-watchdog` schaltet WoWLAN ein (Aufwachen bei Trennung / Magic Packet / GTK-Rekey-Fehler) |
| WLAN bleibt nach einem Abbruch aus („no secrets“ bei gesperrtem Telefon) | `wifi-watchdog`-Timer (jede Minute) verbindet das gespeicherte WLAN neu, Energiesparen aus (`zz-wifi-powersave-off.conf`), WLAN-Ländercode `DE` (Treiber-Standard ist CN; anderes Land: `WIFI_COUNTRY=xx ./build-2404.sh`) |
| Kamera zeigt beim ersten Start nach dem Booten kein Bild (nach erneutem Öffnen schon) | der beim Booten gestartete Kamera-Dienst stürzt beim ersten Öffnen ab (CamX `SensorNode::AcquireDevice`) – `camera-provider-kick.service` ersetzt ihn einmal nach dem Booten |
| Kabel-Headset (3,5 mm) wird nicht erkannt, Ton bleibt am Lautsprecher | PulseAudio nutzt nur ein Klinken-Eingabegerät und hat `USB_3_5 Jack` (USB-C-Adapter) statt `Headset Jack` erwischt – `/etc/udev/rules.d/70-vayu-headset-jack.rules` blendet es für PulseAudio aus |
| Uhrzeit in der oberen Leiste von der Displayrundung abgeschnitten | `DisplayCutoutsCollapsed: "0 0 50 60,496 0 88 91,1030 0 50 60"` hält Ecken und Kamera-Loch frei (wie im 26.04-Kit) |
| Auto-Infotainment kann das Telefonbuch nicht lesen / keine Anrufernamen | utCarSync: `bluez-obexd` mit Lomiri-PBAP-Backend + `lomiri-obex-call-data` (`build/extras/utcarsync/`, in dpkg eingetragen) |

> ⚠️ Das ist **kein** offizielles UBports-Release, das Gerät ist **nicht** im UBports-Installer.
> Eine Neuinstallation löscht **alle Daten** auf dem Telefon (`./flash.sh --update` behält sie). Nutzung auf eigene Gefahr.

## Hardware-Unterstützung

Getestet am 28.10.2026 mit diesem Kit (UT 24.04-2.2 stable) auf einem Poco X3 Pro (Firmware-Basis MIUI 12.5.5 EEA).
Erneut getestet am 18./21.12.2026 mit 24.04-2.3 (`./flash.sh --update`): OS-Build, SMS-Empfang, Kamera beim ersten Start,
WLAN bleibt im gesperrten Zustand verbunden, Position der Uhrzeit, Kabel-Headset 3,5 mm (23.12.2026). Der Telefonbuch-Sync im Auto ist mit diesem Image noch nicht erneut getestet.
Kernel 4.14.221-perf+ getestet am 23.12.2026: Boot, WLAN + WoWLAN, SMS, Anrufe, Kamera, Ton + Headset, Bluetooth, Laden.
Ein Merge bis zur letzten 4.14-Version (4.14.336) baut, bootet aber noch nicht – in Arbeit, nicht Teil dieses Kits.

| Funktion | Status |
|---|---|
| WLAN | ✅ FUNKTIONIERT |
| Bluetooth | ✅ FUNKTIONIERT |
| Kamera | ✅ FUNKTIONIERT |
| Ton / Lautsprecher | ✅ FUNKTIONIERT |
| Akku laden | ✅ FUNKTIONIERT |
| Flugmodus | ✅ FUNKTIONIERT |
| Hotspot | ✅ FUNKTIONIERT |
| GPS | ✅ FUNKTIONIERT |
| Mobilfunk / Telefonieren | ✅ FUNKTIONIERT |
| SMS senden / empfangen | ✅ FUNKTIONIERT |
| Taschenlampe | ✅ FUNKTIONIERT |
| Kamerawechsel (vorne/hinten) | ✅ FUNKTIONIERT |
| Video | ✅ FUNKTIONIERT |
| Mobile Daten | ✅ FUNKTIONIERT |
| SIM-PIN entsperren | ✅ FUNKTIONIERT |
| Lautstärke im Gespräch | ✅ FUNKTIONIERT |
| Akkustand in Prozent | ✅ FUNKTIONIERT |
| Laden im ausgeschalteten Zustand | ✅ FUNKTIONIERT |
| SD-Karte | ✅ FUNKTIONIERT |
| Ausschalten / Neustart | ✅ FUNKTIONIERT |

### Screenshots

<table>
<tr><td align="center"><img src="screenshots/sysinfo.png" width="220" alt="Systeminformationen"><br><sub>Systeminformationen</sub></td><td align="center"><img src="screenshots/wifi-mobile.png" width="220" alt="WLAN + Mobilfunk"><br><sub>WLAN + Mobilfunk</sub></td><td align="center"><img src="screenshots/bluetooth.png" width="220" alt="Bluetooth (MeshCore-Node gefunden)"><br><sub>Bluetooth (MeshCore-Node gefunden)</sub></td></tr>
<tr><td align="center"><img src="screenshots/battery.png" width="220" alt="Akku / Laden"><br><sub>Akku / Laden</sub></td><td align="center"><img src="screenshots/camera.png" width="220" alt="Kamera"><br><sub>Kamera</sub></td><td align="center"><img src="screenshots/hotspot.png" width="220" alt="Hotspot"><br><sub>Hotspot</sub></td></tr>
<tr><td align="center"><img src="screenshots/hotspot-setup.png" width="220" alt="Hotspot einrichten"><br><sub>Hotspot einrichten</sub></td><td align="center"><img src="screenshots/location.png" width="220" alt="Standort"><br><sub>Standort</sub></td><td align="center"><img src="screenshots/location-settings.png" width="220" alt="Standorteinstellungen (GPS)"><br><sub>Standorteinstellungen (GPS)</sub></td></tr>
</table>

<details><summary>Vollständige Feature-Matrix (Aufbau wie auf devices.ubuntu-touch.io)</summary>

✅ = funktioniert · ❔ = noch nicht getestet

| Kategorie | Funktion | Status |
|---|---|---|
| Actors | Manual brightness | ❔ |
|  | Notification LED | ❔ |
|  | Torchlight | ✅ |
|  | Vibration | ❔ |
| Camera | Flashlight | ❔ |
|  | Photo | ✅ |
|  | Switching between cameras | ✅ |
|  | Video | ✅ |
| Cellular | Change audio routings | ❔ |
|  | Incoming, outgoing calls | ✅ |
|  | Carrier info, signal strength | ✅ |
|  | Data connection | ✅ |
|  | Dual SIM functionality | ❔ |
|  | MMS in, out | ❔ |
|  | PIN unlock | ✅ |
|  | SMS in, out | ✅ |
|  | Voice in calls | ✅ |
|  | LTE calling (VoLTE) | ❔ |
|  | Volume control in calls | ✅ |
| Endurance | 24+ hours battery lifetime | ❔ |
|  | 7+ days stability | ❔ |
| GPU | Boot into UI | ✅ |
|  | Hardware video playback | ❔ |
| Misc | AppArmor patches | ❔ |
|  | Battery percentage | ✅ |
|  | Reset to factory defaults | ❔ |
|  | Offline charging | ✅ |
|  | Online charging | ✅ |
|  | Recovery image | ❔ |
|  | RTC time | ❔ |
|  | SD card storage | ✅ |
|  | Shutdown / Reboot | ✅ |
|  | Waydroid | ❔ |
|  | Wireless External monitor | ❔ |
| Network | Bluetooth | ✅ |
|  | Flight mode | ✅ |
|  | Hotspot | ✅ |
|  | NFC | ❔ |
|  | WiFi | ✅ |
| Sensors | Automatic brightness | ❔ |
|  | Double touch to wake | ❔ |
|  | Fingerprint reader | ❔ |
|  | GPS | ✅ |
|  | Proximity | ❔ |
|  | Rotation | ❔ |
|  | Touchscreen | ✅ |
| Sound | Earphones | ❔ |
|  | Loudspeaker | ✅ |
|  | Microphone | ✅ |
|  | Volume control | ✅ |
| USB | ADB access | ❔ |
|  | MTP access | ❔ |

</details>

## Inhalt

```
flash.sh                  automatisches Flash-Skript (Linux)
SHA256SUMS                Prüfsummen der Images
images/
  boot.img                UT-Kernel + Halium-Initramfs
  dtbo.img                Device-Tree-Overlay (passend zum Kernel)
  vbmeta.img              wird mit deaktivierter Verifizierung geflasht
  vendor.img              Droidian-vayu-Vendor
  orangefox-R11.3-vayu-recovery.img
  ubuntu.img              Ubuntu-Touch-24.04-Rootfs (kommt nach /data)
screenshots/              Screenshots vom Gerät
build/
  build-2404.sh           lädt + baut das komplette Kit, ohne root
  extras/utcarsync/       utCarSync-Pakete (Telefonbuch im Auto), fest im ubuntu.img
  kernel/                 Kernel 4.14.221-perf+ = Port-Kernel + linux-stable 4.14.191..221 (Patch + build-kernel.sh)
  out/device_vayu_usrmerge.tar.xz
```

## Voraussetzungen & Installationshinweise

Diese Liste vor dem Start durchgehen – die meisten fehlgeschlagenen Installationen scheitern an einem Punkt hier.

### Telefon

- **Poco X3 Pro, Codename `vayu`** (Global-/EEA-Modell M2102J20SG). `flash.sh` bricht ab, wenn `fastboot getvar product` nicht `vayu` meldet.
- **Firmware-Basis MIUI 12.5.x / Android 11** (prüfen unter *Einstellungen → Über das Telefon*). Getestet mit MIUI 12.5.5 EEA.
  Das Kit ersetzt nur boot, dtbo, vbmeta und vendor – die Firmware-Partitionen des Telefons (Modem, DSP, …) bleiben
  und müssen zu Halium 11 passen. Läuft bereits MIUI 13/14 (Android 12/13), vorher ein MIUI-12.5-Fastboot-ROM für
  vayu mit Xiaomis `flash_all.sh` flashen. Vorher `fastboot getvar anti` prüfen und nie ein ROM mit niedrigerem
  Anti-Rollback-Index flashen, als das Telefon meldet.
- **Entsperrter Bootloader** (Schritt 1) – Xiaomis Wartezeit von **168 Stunden (7 Tage)** einplanen.
- **Xiaomi-Konto mit Telefonnummer** und eine **SIM-Karte mit mobilen Daten** zum Verknüpfen des Kontos (Schritt 1.1).
- **Akku mindestens 50 %** – das Telefon wechselt zwischen Bootloader, fastbootd und Recovery und darf nicht ausgehen.
- **Alles sichern**: Entsperren und Flashen löschen den internen Speicher vollständig.
  Eine microSD-Karte wird nicht angefasst, sicherheitshalber trotzdem entnehmen.

### Linux-PC

- Linux mit bash (entwickelt unter Linux Mint 22). `flash.sh` läuft nicht unter Windows; macOS ist ungetestet.
- Pakete:

  | Distribution | Befehl |
  |---|---|
  | Debian / Ubuntu / Linux Mint | `sudo apt install adb fastboot android-sdk-platform-tools-common python3 python3-venv zstd` |
  | Fedora | `sudo dnf install android-tools python3 zstd` |
  | Arch / Manjaro | `sudo pacman -S android-tools android-udev python zstd` |

  `zstd` wird nur zum Entpacken des `.tar.zst`-Release-Archivs gebraucht.
- **`fastboot` ab Version 31** (`fastboot --version`) – ältere Versionen können nicht nach fastbootd wechseln
  (`fastboot reboot fastboot`), das für `vendor.img` nötig ist. Liefert die Distribution eine ältere Version,
  Googles *SDK Platform-Tools* für Linux herunterladen, entpacken und vorne in den `PATH` setzen:
  `export PATH="$HOME/platform-tools:$PATH"`.
- **USB-Rechte**: Ohne udev-Regel zeigt `fastboot devices` nur `no permissions`. Die Pakete oben
  (`android-sdk-platform-tools-common` / `android-udev`) bringen passende Regeln mit. Sonst
  `/etc/udev/rules.d/51-android.rules` anlegen:

  ```
  SUBSYSTEM=="usb", ATTR{idVendor}=="2717", MODE="0660", TAG+="uaccess"
  SUBSYSTEM=="usb", ATTR{idVendor}=="18d1", MODE="0660", TAG+="uaccess"
  ```

  danach `sudo udevadm control --reload-rules && sudo udevadm trigger` und das Telefon neu anstecken.
- **USB-Kabel / -Port**: ein Datenkabel, direkt am PC (kein Hub). Hängt fastboot oder meldet
  `FAILED (Status read failed)`, einen USB-2.0-Port probieren – der Xiaomi-Bootloader ist mit manchen USB-3-Controllern heikel.
- **Speicherplatz**: ca. 6 GB für das entpackte Kit, ca. 16 GB für einen Neubau (siehe unten).

### Check vor dem Flashen

```bash
cd vayu-ubuntu-touch-24.04-flashkit
fastboot --version                       # 31 oder neuer
(cd images && sha256sum -c ../SHA256SUMS) # jede Zeile: OK
# Telefon im Fastboot-Modus (ausschalten, Leiser + Power halten), per USB verbunden:
fastboot devices                         # <Seriennummer>  fastboot
fastboot getvar product                  # product: vayu
fastboot getvar unlocked                 # unlocked: yes  (nach Schritt 1)
fastboot getvar anti                     # Anti-Rollback-Index notieren
```

Zeitbedarf: Entsperren bis zu 7 Tage (Wartezeit), Flashen ca. 10 Minuten, erster Start 1–3 Minuten.

---

## Schritt 1 – Bootloader entsperren (mit miunlock im Python-venv)

Xiaomis offizielles Mi-Unlock-Tool gibt es nur für Windows. **miunlock** ist eine Python-Nachbildung, die unter Linux läuft.

### 1.1 Xiaomi-Konto und Telefon vorbereiten

1. Am Xiaomi-Konto **muss eine Telefonnummer hinterlegt** sein, sonst meldet miunlock
   `code 20041: your MI ID is not associated with a phone number`.
   Konten, die per *Mit Google anmelden* erstellt wurden, haben oft keine Telefonnummer und kein Passwort –
   dann ein neues Xiaomi-Konto **mit Telefonnummer registrieren**.
2. Am Telefon: **Einstellungen → Über das Telefon → Alle Spezifikationen → 7× auf „MIUI-Version" tippen**
   (nicht auf „Kernel-Version" – das öffnet das CIT-Testmenü).
3. **Einstellungen → Weitere Einstellungen → Entwickleroptionen**:
   - **OEM-Entsperrung** und **USB-Debugging** einschalten
   - mit dem Xiaomi-Konto anmelden (Einstellungen → Mi-Konto)
4. **SIM-Karte** einlegen, **WLAN aus**, **mobile Daten an**, dann
   **Entwickleroptionen → Mi Unlock status → Konto und Gerät hinzufügen**. Auf „Erfolgreich hinzugefügt" warten.
   Die SIM kann danach wieder raus.

### 1.2 miunlock im venv installieren

```bash
python3 -m venv ~/poco_X3_pro
source ~/poco_X3_pro/bin/activate
pip install miunlock          # im venv KEIN --user!
```

### 1.3 Entsperren

```bash
source ~/poco_X3_pro/bin/activate
adb reboot bootloader         # oder: ausschalten, Leiser + Power halten
fastboot devices              # Gerät muss erscheinen
miunlock                      # mit DEMSELBEN Xiaomi-Konto anmelden
```

- Beim ersten Mal kommt meist `code 20036: Please unlock 168 hours later`.
  **Die volle Zeit (7 Tage) abwarten und das Konto NICHT erneut unter Mi Unlock status hinzufügen** – sonst startet die Wartezeit neu.
- Gibt miunlock eine `notificationUrl` aus: im Browser öffnen, Identität bestätigen (SMS), dann miunlock erneut starten.
- Nach der Wartezeit `miunlock` erneut ausführen; es holt das signierte Token und entsperrt den Bootloader
  (falls gefragt: `fastboot oem unlock`). **Das Telefon wird dabei gelöscht.**
- Prüfen: `fastboot getvar unlocked` → `unlocked: yes`.

Nützlich: `fastboot getvar product` → `vayu`, `fastboot getvar anti` (Anti-Rollback-Index – nie ältere Firmware flashen, als er erlaubt).

---

## Schritt 2 – Ubuntu Touch flashen

### 2a. Automatisch

```bash
cd vayu-ubuntu-touch-24.04-flashkit
# Telefon im FASTBOOT-Modus (ausschalten, Leiser + Power halten), per USB verbunden
./flash.sh
```

Das Skript prüft Prüfsummen und Gerät, flasht alles, startet OrangeFox temporär,
formatiert `/data` als ext4, kopiert `ubuntu.img` und startet neu.
`./flash.sh --rootfs-only` formatiert nur `/data` neu und kopiert ein neues `ubuntu.img` (z. B. nach einem Neubau).
`./flash.sh --update` aktualisiert eine bestehende Installation: flasht `boot`/`dtbo` und ersetzt nur `/data/ubuntu.img` –
Apps, Einstellungen, Kontakte, Nachrichten und WLAN-Passwörter in `/data/user-data` **bleiben erhalten** (Backup trotzdem vorher).

### 2b. Manuell

```bash
cd images
# Bootloader-Fastboot
fastboot flash boot boot.img
fastboot flash dtbo dtbo.img
fastboot --disable-verity --disable-verification flash vbmeta vbmeta.img

# vendor liegt in der dynamischen „super"-Partition -> fastbootd nötig
fastboot reboot fastboot
fastboot getvar is-userspace          # muss "yes" sein
fastboot flash vendor vendor.img

# OrangeFox temporär starten
fastboot reboot bootloader
fastboot boot orangefox-R11.3-vayu-recovery.img

# in OrangeFox (adb zeigt "recovery"):
adb shell 'umount /data; umount /sdcard; mke2fs -F -t ext4 /dev/block/by-name/userdata'
adb shell 'mount -t ext4 /dev/block/by-name/userdata /data'
adb push ubuntu.img /data/ubuntu.img
adb shell 'sync; umount /data'
adb reboot
```

Hinweise:
- `fastboot flash vendor` im normalen Bootloader scheitert mit `Partition not found` – fastbootd verwenden.
- `/data` wird als **ext4** formatiert (OrangeFox' „Format data" erzeugt f2fs).
- MIUI 12.5.9 ist **nicht** nötig; jede MIUI-12.5-Firmware (Android 11) funktioniert.

## Schritt 3 – Erster Start

Der erste Start dauert 1–3 Minuten, dann erscheint der Ubuntu-Touch-Willkommensassistent.
Was bereits getestet wurde, steht unter [Hardware-Unterstützung](#hardware-unterstützung).

## Komplettes Kit neu bauen

Ein einziges Skript lädt und baut **alles** – es funktioniert auch allein, außerhalb des Kits:

```bash
./build/build-2404.sh          # -> ./build/vayu-ubuntu-touch-24.04-flashkit/
./build/build-2404.sh --pack   # zusätzlich .tar.zst + .sha256
```

Braucht `curl wget python3 unzip fakeroot e2fsprogs (mke2fs >= 1.43) xz-utils` (`zstd` für `--pack`)
und ca. **16 GB** freien Platz. **Kein root/sudo nötig** (fakeroot + `mke2fs -d`).
Downloads werden in `dl/` neben dem Skript zwischengespeichert, ein zweiter Lauf geht daher deutlich schneller.

Ablauf:
1. neuester erfolgreicher CI-Build des vayu-Ports (Kernel, `boot.img`, `dtbo.img`, Device-Overlay) –
   wird übersprungen, wenn `out/device_vayu_usrmerge.tar.xz` schon neben dem Skript liegt
   (GitLab löscht CI-Artefakte nach ca. 30 Tagen, diese Datei also aufheben!)
2. aktuelles UBports-**24.04-2.x-stable**-Rootfs von system-image.ubports.com
3. Halium 11 generic arm64
4. Droidian-vayu-Image (~2 GB, Prüfsumme geprüft) → `vendor.img`, `vbmeta.img`
5. OrangeFox R11.3 für vayu (Prüfsumme geprüft) → Recovery-Image
6. baut die [Fixes](#fixes-zusätzlich-zum-community-port) ein, baut `ubuntu.img`, schreibt `flash.sh`, `SHA256SUMS` und diese READMEs

Danach mit `./flash.sh` (Neuinstallation), `./flash.sh --update` (Daten bleiben) oder `./flash.sh --rootfs-only` (nur neues `ubuntu.img`, löscht Daten) flashen.

## Fehlerbehebung

| Problem | Lösung |
|---|---|
| `adb: no devices` | USB-Debugging an, Abfrage bestätigen, anderes Kabel; udev-Regel für Vendor `2717`/`18d1` |
| `no permissions` bei `fastboot devices` | udev-Regel fehlt (siehe [Voraussetzungen](#voraussetzungen--installationshinweise)), Telefon neu anstecken |
| `fastboot reboot fastboot` schlägt fehl / bleibt im Bootloader | `fastboot` zu alt – aktuelle Platform-Tools von Google verwenden (ab Version 31) |
| fastboot hängt / `FAILED (Status read failed)` | USB-2.0-Port, kein Hub, anderes Kabel |
| miunlock `20041` | keine Telefonnummer am Xiaomi-Konto (siehe 1.1) |
| miunlock `20036` | Wartezeit – Konto nicht erneut hinzufügen |
| `Partition not found` (vendor) | vendor aus fastbootd flashen (`fastboot reboot fastboot`) |
| Bootschleife / zurück in Fastboot | boot.img + dtbo.img prüfen, `./flash.sh` erneut ausführen |
| Zurück zu Android | MIUI-Fastboot-ROM für vayu mit Xiaomis `flash_all.sh` flashen (nicht `flash_all_lock`!) |
| SMS senden geht, Empfang nicht; SMS kommen erst gesammelt nach Flugmodus / Neustart | das Netz stellt SMS über IMS zu, das `ofono-ril-plugin` nicht empfängt – dieses Kit nutzt bereits `ofono-binder-plugin`; für ältere Installationen siehe unten |

### SMS-Fix für eine bestehende Installation

Images, die vor dem 31.10.2026 gebaut wurden, nutzen noch `ofono-ril-plugin`. Im 1&1-Netz (und vermutlich bei anderen
Anbietern, die SMS über IMS zustellen) bleiben eingehende SMS dann bis zur nächsten Neuanmeldung im Netz hängen.
Umstellen auf `ofono-binder-plugin` + QTI-IMS-Erweiterung – die Pakete sind bereits im Rootfs enthalten:

```bash
# am PC: den Block BINDER_CONF_EOF aus build/build-2404.sh als binder.conf speichern, dann
adb push binder.conf /home/phablet/binder.conf
adb shell                       # Telefon entsperrt und verbunden
# auf dem Telefon:
sudo mount -o remount,rw /
sudo install -m 644 ~/binder.conf /etc/ofono/binder.conf
sudo sed -i '/^vayu:/a\  OfonoPlugin: binder' /etc/deviceinfo/devices/vayu.yaml
device-info get OfonoPlugin     # muss ausgeben: binder
sudo reboot
```

Rückgängig: `/etc/ofono/binder.conf` löschen und die Zeile `OfonoPlugin` in `/etc/deviceinfo/devices/vayu.yaml` entfernen, dann neu starten.

## Danksagung

UBports, die vayu-Community-Porter (Verevka u. a.), das Droidian-vayu-Team (`droidian-vayu` auf GitHub),
OrangeFox Recovery, offici5l/MiUnlockTool (`miunlock`).
README_DE_EOF
(cd $KIT/images && sha256sum *.img > ../SHA256SUMS)

cat > $KIT/flash.sh <<'FLASH'
#!/bin/bash
# Flash Ubuntu Touch 24.04 to a Xiaomi Poco X3 Pro (vayu).
# Start with the phone in FASTBOOT mode (power off, then hold Vol- + Power).
#   ./flash.sh               full install (boot, dtbo, vbmeta, vendor, userdata)
#   ./flash.sh --rootfs-only only re-format /data and copy ubuntu.img
#   ./flash.sh --update      update an existing install: flash boot/dtbo and replace
#                            ubuntu.img, KEEPING apps, settings and personal data
# WARNING: full install and --rootfs-only wipe all data on the phone.
set -e
cd "$(dirname "$0")/images"
MODE=${1:-full}

step() { echo; echo "==> $*"; }
wait_fastboot() { for i in $(seq 1 90); do fastboot devices | grep -q . && return 0; sleep 1; done; echo "no fastboot device"; exit 1; }
wait_recovery() { for i in $(seq 1 90); do adb devices | grep -q "recovery$" && return 0; sleep 1; done; echo "no adb recovery device"; exit 1; }

command -v fastboot >/dev/null && command -v adb >/dev/null || { echo "install android-tools (adb/fastboot) first"; exit 1; }
sha256sum -c ../SHA256SUMS --quiet

step "Waiting for phone in fastboot mode"
wait_fastboot
[ "$(fastboot getvar product 2>&1 | awk '/product:/{print $2}')" = vayu ] || { echo "not a vayu device"; exit 1; }
[ "$(fastboot getvar unlocked 2>&1 | awk '/unlocked:/{print $2}')" = yes ] || { echo "bootloader is locked"; exit 1; }

if [ "$MODE" = "--update" ]; then
  step "Flashing boot, dtbo (bootloader fastboot)"
  fastboot flash boot boot.img
  fastboot flash dtbo dtbo.img
elif [ "$MODE" != "--rootfs-only" ]; then
  step "Flashing boot, dtbo, vbmeta (bootloader fastboot)"
  fastboot flash boot boot.img
  fastboot flash dtbo dtbo.img
  fastboot --disable-verity --disable-verification flash vbmeta vbmeta.img

  step "Rebooting to fastbootd to flash vendor (dynamic partition)"
  fastboot reboot fastboot
  sleep 5; wait_fastboot
  [ "$(fastboot getvar is-userspace 2>&1 | awk '/is-userspace:/{print $2}')" = yes ] || { echo "not in fastbootd"; exit 1; }
  fastboot flash vendor vendor.img

  step "Back to bootloader"
  fastboot reboot bootloader
  sleep 5; wait_fastboot
fi

step "Temporarily booting OrangeFox recovery (not installed)"
fastboot boot orangefox-R11.3-vayu-recovery.img
wait_recovery; sleep 5

adb shell 'umount /data 2>/dev/null; umount /sdcard 2>/dev/null; true'
if [ "$MODE" = "--update" ]; then
  step "Keeping /data, replacing ubuntu.img only"
  adb shell 'mount -t ext4 /dev/block/by-name/userdata /data && test -f /data/ubuntu.img && rm -f /data/ubuntu.img && df -h /data' \
    || { echo "no existing Ubuntu Touch install on /data - use ./flash.sh for a full install"; exit 1; }
else
  step "Formatting /data as ext4"
  adb shell 'mke2fs -F -t ext4 /dev/block/by-name/userdata >/dev/null 2>&1 && echo ok'
  adb shell 'mount -t ext4 /dev/block/by-name/userdata /data && df -h /data'
fi

step "Copying ubuntu.img to /data (about 1 minute)"
adb push ubuntu.img /data/ubuntu.img
adb shell 'sync; umount /data'

step "Rebooting into Ubuntu Touch (first boot can take a few minutes)"
adb reboot
echo "Done."
FLASH
chmod +x $KIT/flash.sh $KIT/build/$(basename "$0")
rm -rf $OUT

if [ $PACK = 1 ]; then
  step "Packing $KIT.tar.zst"
  tar -cf - $KIT | zstd -T0 -12 --long=27 -q -f -o $KIT.tar.zst
  sha256sum $KIT.tar.zst > $KIT.tar.zst.sha256
fi

step "Done"
ls -lh $KIT $KIT/images
[ $PACK = 1 ] && ls -lh $KIT.tar.zst*
echo "Flash: cd $KIT && ./flash.sh   (phone in fastboot mode)"
