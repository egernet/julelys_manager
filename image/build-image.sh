#!/usr/bin/env bash
# build-image.sh - bake a flash-and-go Julelys image for a Raspberry Pi 4.
#
# Takes a stock Armbian Raspberry Pi 4 image (Debian trixie, minimal) and turns
# it into a single-purpose Julelys box: the manager driving the HAT over SPI and
# the web page on :8080, both as systemd services, with SPI/UART on, WiFi
# preseeded and an admin SSH key. Flash the result to an SD card and power on.
#
# Image injection: no OS rebuild. The image
# is loop-mounted and changed in an arm64 chroot (qemu-user binfmt).
#
# The manager is compiled in a separate arm64 "builder" image (the same base
# plus Swift and the -dev packages), so the target image gets only the binary,
# with the Swift runtime linked statically. The builder and its .build folder
# are kept in $CACHE, so later builds only recompile what changed.
#
# Runs as root on an x86_64 or arm64 Debian/Ubuntu host (see README.md).
# The julelys_manager checkout this script sits in is what gets built.
#
#   sudo ./build-image.sh [base-armbian-image.img[.xz] | URL]
#
# With no overrides it takes the admin key from ~/julelys-admin.pub and the
# WiFi from ~/julelys-wifi.env (WIFI_SSID=... / WIFI_PSK=..., mode 600) in the
# invoking user's home. Keep the WiFi password out of the sudo command line:
# sudo logs that line to /var/log/auth.log.
#
# Env overrides:
#   OUTPUT=path          output (default dist/julelys-rpi4-<version>.img[.xz])
#   CACHE=dir            builder image + downloads (default /var/cache/julelys-image)
#   IMG_HOSTNAME=julelys
#   IMG_TZ=Europe/Copenhagen
#   IMG_SSH_PUBKEY=path|string   admin key for root (key-only SSH). Required.
#   WIFI_SSID= WIFI_PSK=         preseed WiFi (netplan, wlan0)
#   LOG=path                     log file (default ~/julelys-image-build.log)
#   WIFI_ENV=path                file with WIFI_SSID/WIFI_PSK (default ~/julelys-wifi.env)
#   WIFI_COUNTRY=DK              WiFi regulatory domain
#   IMG_CMDLINE_EXTRA="a=b"      extra kernel args (default: JMicron UAS quirk)
#   JULELYS_ARGS="..."           manager arguments baked into /etc/default/julelys
#   SWIFT_VERSION=6.4.2  NODE_VERSION=v24.22.3
#   COMPRESS=xz|none
#   SWIFT_JOBS=n                 parallel compile jobs (default: one per GiB of RAM, max nproc)
set -euo pipefail

# Leave the user's slice: on Ubuntu, systemd-oomd watches user@.service and
# SIGKILLs the whole session scope (tmux, ssh) when swift-build under qemu
# pushes memory pressure up. A scope in system.slice is not watched.
if [ -z "${JULELYS_SCOPED:-}" ] && [ -d /run/systemd/system ] && command -v systemd-run >/dev/null; then
  export JULELYS_SCOPED=1
  exec systemd-run --quiet --scope --slice=system.slice --unit="julelys-image-$$" -- "$0" "$@"
fi

USER_HOME="$(getent passwd "${SUDO_USER:-$(id -un)}" | cut -d: -f6)"
WIFI_ENV="${WIFI_ENV:-$USER_HOME/julelys-wifi.env}"
# Log to a file as well, so a detached or dropped session can be followed.
LOG="${LOG:-$USER_HOME/julelys-image-build.log}"
exec > >(tee "$LOG") 2>&1
[ -z "${SUDO_USER:-}" ] || chown "$SUDO_USER" "$LOG"

if [ -z "${WIFI_SSID:-}" ] && [ -f "$WIFI_ENV" ]; then
  # shellcheck disable=SC1090
  . "$WIFI_ENV"
fi
if [ -z "${IMG_SSH_PUBKEY:-}" ] && [ -f "$USER_HOME/julelys-admin.pub" ]; then
  IMG_SSH_PUBKEY="$USER_HOME/julelys-admin.pub"
fi

BASE="${1:-https://dl.armbian.com/rpi4b/Trixie_current_minimal}"
CACHE="${CACHE:-/var/cache/julelys-image}"
IMG_HOSTNAME="${IMG_HOSTNAME:-julelys}"
IMG_TZ="${IMG_TZ:-Europe/Copenhagen}"
IMG_SSH_PUBKEY="${IMG_SSH_PUBKEY:-}"
WIFI_SSID="${WIFI_SSID:-}"
WIFI_PSK="${WIFI_PSK:-}"
WIFI_COUNTRY="${WIFI_COUNTRY:-DK}"
IMG_CMDLINE_EXTRA="${IMG_CMDLINE_EXTRA-usb-storage.quirks=152d:1576:u}"
JULELYS_ARGS="${JULELYS_ARGS:-}"
SWIFT_VERSION="${SWIFT_VERSION:-6.4.2}"
NODE_VERSION="${NODE_VERSION:-v24.22.3}"
COMPRESS="${COMPRESS:-xz}"
mem_gib=$(( $(awk '/MemTotal/ {print $2}' /proc/meminfo) / 1048576 ))
SWIFT_JOBS="${SWIFT_JOBS:-$(( mem_gib < 1 ? 1 : (mem_gib < $(nproc) ? mem_gib : $(nproc)) ))}"
GROW_TARGET_MB="${GROW_TARGET_MB:-1536}"
GROW_BUILDER_MB="${GROW_BUILDER_MB:-6144}"

SWIFT_URL="https://download.swift.org/swift-${SWIFT_VERSION}-release/debian13-aarch64/swift-${SWIFT_VERSION}-RELEASE/swift-${SWIFT_VERSION}-RELEASE-debian13-aarch64.tar.gz"
NODE_URL="https://nodejs.org/dist/${NODE_VERSION}/node-${NODE_VERSION}-linux-arm64.tar.xz"

log()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarn:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "run as root (loop mounts + chroot need it)."
[ -n "$IMG_SSH_PUBKEY" ] || die "IMG_SSH_PUBKEY is not set: the image would have no admin access. Put the key in ~/julelys-admin.pub or use sudo env IMG_SSH_PUBKEY=..."

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$(cd "$HERE/.." && pwd)"                 # the julelys_manager checkout
[ -f "$SRC/Package.swift" ] || die "expected julelys_manager at $SRC"
VERSION="$(git -C "$SRC" describe --always --dirty 2>/dev/null || date +%Y%m%d)"
OUTPUT="${OUTPUT:-$HERE/dist/julelys-rpi4-$VERSION.img}"

missing=
for t in losetup growpart e2fsck resize2fs tune2fs findmnt wget xz chroot rsync fstrim file; do
  command -v "$t" >/dev/null 2>&1 || missing="$missing $t"
done
[ -z "$missing" ] || die "missing tools:$missing (see README.md)"
if [ "$(uname -m)" != aarch64 ]; then
  [ -f /proc/sys/fs/binfmt_misc/qemu-aarch64 ] || die "qemu-aarch64 binfmt not registered (apt install qemu-user-binfmt)."
fi

mkdir -p "$CACHE"
WORK="$(mktemp -d /var/tmp/julelys-img.XXXXXX)"
MOUNTS=()        # mount points to undo, innermost last
LOOPS=()

cleanup() {
  set +e
  # Ignore further signals: a second SIGHUP (sudo's pty closing) must not
  # kill us halfway through unmounting.
  trap '' INT TERM HUP
  trap - EXIT
  # Stop whatever still runs inside a chroot (swift-build, apt, npm), or the
  # mounts stay busy.
  for p in /proc/[0-9]*; do
    case "$(readlink "$p/root" 2>/dev/null)" in "$WORK"/*) kill -9 "${p#/proc/}" 2>/dev/null;; esac
  done
  sleep 1
  for ((i=${#MOUNTS[@]}-1; i>=0; i--)); do umount "${MOUNTS[$i]}" 2>/dev/null || umount -l "${MOUNTS[$i]}" 2>/dev/null; done
  for l in "${LOOPS[@]}"; do losetup -d "$l" 2>/dev/null; done
  # Never rm -rf while anything is still mounted under $WORK (it binds /dev).
  if grep -q " $WORK/" /proc/mounts; then
    echo "cleanup: mounts left under $WORK, not removing it" >&2
  else
    rm -rf "$WORK"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

# mount_image <img> <mountpoint>: loop-mount rootfs + boot and bind the API fs
mount_image() {
  local img="$1" mnt="$2" loop
  loop="$(losetup -Pf --show "$img")"; LOOPS+=("$loop")
  [ -e "${loop}p2" ] || die "expected 2 partitions in $img"
  mkdir -p "$mnt"
  mount "${loop}p2" "$mnt"; MOUNTS+=("$mnt")
  mkdir -p "$mnt/boot/firmware"
  mount "${loop}p1" "$mnt/boot/firmware"; MOUNTS+=("$mnt/boot/firmware")
  for d in dev dev/pts proc sys run; do
    mount --bind "/$d" "$mnt/$d"; MOUNTS+=("$mnt/$d")
  done
  printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$mnt/etc/resolv.conf"
}

umount_all() {
  sync
  for ((i=${#MOUNTS[@]}-1; i>=0; i--)); do umount "${MOUNTS[$i]}" 2>/dev/null || umount -l "${MOUNTS[$i]}"; done
  MOUNTS=()
  for l in "${LOOPS[@]}"; do losetup -d "$l"; done
  LOOPS=()
}

# grow_image <img> <MiB>: add space and expand the rootfs partition
grow_image() {
  local img="$1" mb="$2" loop
  truncate -s "+${mb}M" "$img"
  loop="$(losetup -Pf --show "$img")"
  growpart "$loop" 2 || true
  e2fsck -pf "${loop}p2" || true
  resize2fs "${loop}p2"
  losetup -d "$loop"
}

in_chroot() { local mnt="$1"; shift; chroot "$mnt" /usr/bin/env DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8 "$@"; }

# ---- 1. base image ----------------------------------------------------------
log "Base image: $BASE"
case "$BASE" in
  http://*|https://*)
    BASE_FILE="$CACHE/base-$(printf '%s' "$BASE" | md5sum | cut -c1-8).img.xz"
    if [ ! -s "$BASE_FILE" ]; then
      wget -q --show-progress -O "$BASE_FILE.part" "$BASE" && mv "$BASE_FILE.part" "$BASE_FILE"
    fi ;;
  *) [ -f "$BASE" ] || die "base image not found: $BASE"; BASE_FILE="$BASE" ;;
esac
unpack() {   # unpack <src> <dst>
  if file "$1" | grep -qi 'XZ compressed'; then xz -dc "$1" > "$2"
  elif file "$1" | grep -qi 'Zstandard'; then zstd -dc "$1" > "$2"
  else cp --reflink=auto "$1" "$2"; fi
}

# ---- 2. builder: compile the manager ---------------------------------------
BUILDER="$CACHE/builder.img"
if [ ! -s "$BUILDER" ]; then
  log "Creating the builder image (Swift $SWIFT_VERSION, once)"
  unpack "$BASE_FILE" "$BUILDER.part"
  grow_image "$BUILDER.part" "$GROW_BUILDER_MB"
  mount_image "$BUILDER.part" "$WORK/builder"
  in_chroot "$WORK/builder" bash -euo pipefail -c '
    apt-get update -y
    apt-get install -y --no-install-recommends \
      ca-certificates git pkg-config binutils gcc libc6-dev libstdc++-14-dev \
      libcurl4-openssl-dev libxml2-dev libedit2 libsqlite3-0 libncurses6 \
      libpython3.13 libz3-dev zlib1g-dev tzdata unzip libjavascriptcoregtk-4.1-dev
    # SwiftJS links javascriptcoregtk-4.0; trixie only has 4.1 (same API)
    L=/usr/lib/aarch64-linux-gnu
    [ -e /usr/include/webkitgtk-4.0 ] || ln -s webkitgtk-4.1 /usr/include/webkitgtk-4.0
    [ -e $L/libjavascriptcoregtk-4.0.so ] || ln -s libjavascriptcoregtk-4.1.so $L/libjavascriptcoregtk-4.0.so
    apt-get clean'
  wget -q --show-progress -O "$WORK/swift.tar.gz" "$SWIFT_URL"
  mkdir -p "$WORK/builder/opt/swift"
  tar -xzf "$WORK/swift.tar.gz" -C "$WORK/builder/opt/swift" --strip-components=1
  rm -f "$WORK/swift.tar.gz"
  umount_all
  mv "$BUILDER.part" "$BUILDER"
fi

log "Compiling JulelysManager in the arm64 builder (slow under qemu)"
mount_image "$BUILDER" "$WORK/builder"
mkdir -p "$WORK/builder/src/julelys_manager"
rsync -a --delete --exclude .build --exclude .swiftpm --exclude web/node_modules \
  --exclude 'image/dist' "$SRC/" "$WORK/builder/src/julelys_manager/"
# keep .build between runs (outside the rsync --delete)
mkdir -p "$WORK/builder/src/build-cache"
log "swift build -j $SWIFT_JOBS"
in_chroot "$WORK/builder" env SWIFT_JOBS="$SWIFT_JOBS" bash -euo pipefail -c '
  export PATH=/opt/swift/usr/bin:$PATH
  cd /src/julelys_manager
  swift build -c release --product JulelysManager --static-swift-stdlib \
    --build-system native --scratch-path /src/build-cache -j "$SWIFT_JOBS"'
mkdir -p "$WORK/out"
cp "$WORK/builder/src/build-cache/release/JulelysManager" "$WORK/out/"
cp -r "$WORK/builder/src/build-cache/release/JulelysManager_JulelysManager.resources" "$WORK/out/"
umount_all

# ---- 3. target image --------------------------------------------------------
IMG="$WORK/julelys.img"
log "Preparing the target image"
unpack "$BASE_FILE" "$IMG"
grow_image "$IMG" "$GROW_TARGET_MB"
MNT="$WORK/mnt"
mount_image "$IMG" "$MNT"

log "Installing runtime packages"
in_chroot "$MNT" bash -euo pipefail -c '
  apt-get update -y
  apt-get install -y --no-install-recommends ca-certificates libjavascriptcoregtk-4.1-0 earlyoom avahi-daemon esptool
  apt-get clean
  rm -rf /var/lib/apt/lists/*
  getent group spi  >/dev/null || groupadd -r spi
  getent group gpio >/dev/null || groupadd -r gpio
  id julelys >/dev/null 2>&1 || useradd -m -s /bin/bash -G spi,gpio,dialout julelys
  # The web page runs as its own system user, kept apart from the manager.
  id julelys-web >/dev/null 2>&1 || useradd -r -M -d /var/lib/julelys-web -s /usr/sbin/nologin julelys-web
  # Must exist before julelys-web starts: it is bind mounted into the web page.
  # 777 like the manager makes it (it runs with umask 0).
  install -d -o julelys -g julelys -m 777 /home/julelys/Julelys'

log "Installing the manager"
mkdir -p "$MNT/opt/julelys"
cp -r "$WORK/out/." "$MNT/opt/julelys/"
in_chroot "$MNT" ldd /opt/julelys/JulelysManager | grep 'not found' && die "manager has unresolved libraries"

log "Installing Node $NODE_VERSION and the web page"
NODE_TAR="$CACHE/node-$NODE_VERSION-linux-arm64.tar.xz"
[ -s "$NODE_TAR" ] || wget -q --show-progress -O "$NODE_TAR" "$NODE_URL"
mkdir -p "$MNT/opt/node"
tar -xJf "$NODE_TAR" -C "$MNT/opt/node" --strip-components=1 \
  --exclude include --exclude share/doc --exclude share/man
rsync -a --exclude node_modules "$SRC/web/" "$MNT/opt/julelys/web/"
in_chroot "$MNT" bash -euo pipefail -c '
  export PATH=/opt/node/bin:$PATH
  cd /opt/julelys/web
  npm ci --omit=dev --no-audit --no-fund
  npm cache clean --force
  chown -R root:root /opt/julelys
  # The services run as julelys: everything must be world readable, whatever
  # umask the build ran with (it came out 600 and no sequence loaded).
  chmod -R a+rX /opt/julelys /opt/node'

log "Baking services and config"
cp -r "$HERE/rootfs/." "$MNT/"
[ -n "$JULELYS_ARGS" ] && sed -i "s#^JULELYS_ARGS=.*#JULELYS_ARGS=\"$JULELYS_ARGS\"#" "$MNT/etc/default/julelys"
chown 0:0 "$MNT/etc/julelys/web.env"
in_chroot "$MNT" bash -euo pipefail -c '
  chown root:julelys-web /etc/julelys/web.env; chmod 640 /etc/julelys/web.env
  chmod 755 /usr/local/sbin/julelys-admin-code /usr/local/sbin/julelys-login-code /usr/local/sbin/julelys-flash-board \
    /usr/local/bin/julelys-board-status /usr/local/lib/julelys/board-monitor.py
  systemctl enable julelys.service julelys-web.service julelys-board-monitor.service earlyoom.service'

# SPI (the HAT) and the UART (flashing the ESP32 from the Pi); the serial
# console must leave the UART alone.
CFG="$MNT/boot/firmware/config.txt"
if grep -q '^#\?dtparam=spi=' "$CFG"; then sed -i 's/^#\?dtparam=spi=.*/dtparam=spi=on/' "$CFG"; else echo 'dtparam=spi=on' >> "$CFG"; fi
grep -q '^enable_uart=1' "$CFG" || echo 'enable_uart=1' >> "$CFG"
CMD="$MNT/boot/firmware/cmdline.txt"
sed -i -E 's/(^| )console=(serial0|ttyS0|ttyAMA0)[^ ]*//g' "$CMD"
for tok in $IMG_CMDLINE_EXTRA "cfg80211.ieee80211_regdom=$WIFI_COUNTRY"; do
  key="${tok%%=*}"
  sed -i -E "s/(^| )${key//./\\.}=[^ ]*//g" "$CMD"
  sed -i "1s/\$/ $tok/" "$CMD"
done
sed -i -E 's/  +/ /g; s/^ //' "$CMD"

# The box loses power without a shutdown. Armbian mounts the rootfs with
# data=writeback and commit=120 (and holds dirty data 120 s, see
# rootfs/etc/sysctl.d/99-zzz-julelys-writeback.conf), so a new sequence came
# back after a power cut with its name and size but full of zeros. Use ordered
# data and the default 5 s commit instead.
tune2fs -o journal_data_ordered "$(findmnt -no SOURCE "$MNT")" >/dev/null
sed -i -E 's/,commit=[0-9]+//' "$MNT/etc/fstab"

# Headless: skip Armbian's first-login wizard (it still grows the rootfs).
rm -f "$MNT/root/.not_logged_in_yet"
# Armbian logs root in on the console (tty1, serial) without a password. The
# Pi sits outdoors, so drop that: root comes in over SSH with the key only.
rm -f "$MNT/etc/systemd/system/getty@.service.d/override.conf" \
      "$MNT/etc/systemd/system/serial-getty@.service.d/override.conf"
rmdir "$MNT/etc/systemd/system/getty@.service.d" \
      "$MNT/etc/systemd/system/serial-getty@.service.d" 2>/dev/null || true
echo "$IMG_HOSTNAME" > "$MNT/etc/hostname"
if grep -q '^127.0.1.1' "$MNT/etc/hosts"; then
  sed -i "s/^127.0.1.1.*/127.0.1.1\t$IMG_HOSTNAME/" "$MNT/etc/hosts"
else
  echo "127.0.1.1 $IMG_HOSTNAME" >> "$MNT/etc/hosts"
fi
if [ -e "$MNT/usr/share/zoneinfo/$IMG_TZ" ]; then
  ln -sf "/usr/share/zoneinfo/$IMG_TZ" "$MNT/etc/localtime"
  echo "$IMG_TZ" > "$MNT/etc/timezone"
fi

log "Admin SSH key for root (key only, root password locked)"
mkdir -p "$MNT/root/.ssh"; chmod 700 "$MNT/root/.ssh"
if [ -f "$IMG_SSH_PUBKEY" ]; then cat "$IMG_SSH_PUBKEY"; else printf '%s\n' "$IMG_SSH_PUBKEY"; fi \
  > "$MNT/root/.ssh/authorized_keys"
chmod 600 "$MNT/root/.ssh/authorized_keys"
mkdir -p "$MNT/etc/ssh/sshd_config.d"
printf 'PermitRootLogin prohibit-password\nPasswordAuthentication no\n' > "$MNT/etc/ssh/sshd_config.d/10-julelys.conf"
in_chroot "$MNT" passwd -l root >/dev/null

if [ -n "$WIFI_SSID" ]; then
  log "Preseeding WiFi"
  # Armbian minimal has no NetworkManager: netplan renders to systemd-networkd
  # and wpa_supplicant, so the WiFi goes in a netplan file next to Armbian's
  # wired one. YAML single quotes: a ' inside is written ''.
  yq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"; }
  NETPLAN="$MNT/etc/netplan/20-julelys-wifi.yaml"
  mkdir -p "$MNT/etc/netplan"
  umask 077
  cat > "$NETPLAN" <<NP
network:
  version: 2
  renderer: networkd
  wifis:
    wlan0:
      dhcp4: true
      dhcp6: true
      regulatory-domain: $(yq "$WIFI_COUNTRY")
      access-points:
        $(yq "$WIFI_SSID"):
          password: $(yq "$WIFI_PSK")
NP
  umask 022
  chmod 600 "$NETPLAN"
else
  warn "no WIFI_SSID: the image only comes up on wired LAN."
fi

# A record of what went in, for later debugging
cat > "$MNT/etc/julelys/image-release" <<REL
JULELYS_IMAGE=$VERSION
BUILT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
BASE=$BASE
SWIFT=$SWIFT_VERSION
NODE=$NODE_VERSION
REL

log "Trimming free space"
fstrim "$MNT" || true
umount_all

mkdir -p "$(dirname "$OUTPUT")"
mv "$IMG" "$OUTPUT"
if [ "$COMPRESS" = xz ]; then
  log "Compressing (xz -T0)"
  xz -T0 -6 -f "$OUTPUT"
  OUTPUT="$OUTPUT.xz"
  ( cd "$(dirname "$OUTPUT")" && sha256sum "$(basename "$OUTPUT")" > "$(basename "$OUTPUT").sha256" )
fi
rm -rf "$WORK"
trap - EXIT INT TERM HUP
log "Done: $OUTPUT"
