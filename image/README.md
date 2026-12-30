# Julelys Raspberry Pi image

`build-image.sh` bakes a flash-and-go image for a **Raspberry Pi 4** with
the Julelys HAT. It produces an image that you write to an SD card and power on,
and the Pi then starts:

- `julelys.service`: the manager, `--mode real` over SPI (`/dev/spidev0.0`),
  8 x 55. The arguments are in `/etc/default/julelys`.
- `julelys-web.service`: the web page on **http://julelys.local:8080**. The
  Claude chat needs a token; the rest of the page works without it.

The manager runs as `julelys`, the web page as its own user `julelys-web`,
sandboxed by systemd (read-only system, no devices, no other homes, no new
privileges). Neither user can use sudo. Both restart on any exit, including when
`earlyoom` stops the manager under memory pressure. Data (custom sequences,
active list, playlists) is in `/home/julelys/Julelys/`.

### Login

The whole page needs a family code; until one is set the page stays locked.
Set it over SSH (a new code logs every device out):

```bash
ssh -t root@julelys.local julelys-login-code
```

A login lasts 30 days per device (HttpOnly, SameSite=Strict cookie; only a
hash of the session id is stored). Five wrong codes from one address lock that
address for 15 minutes, twenty in all lock the form. For local development
without a code, run the server with `JULELYS_WEB_NO_LOGIN=1`.

### Claude token

The token is set on the web page (key button) and guarded by an admin code.
Set the admin code once over SSH:

```bash
ssh root@julelys.local julelys-admin-code    # use ssh -t for the prompt
```

Then make a token on any machine with `claude setup-token` and paste it, with
the admin code, into the form. The token is write-only: it is stored in
`/var/lib/julelys-web/claude-token` (mode 600, user `julelys-web`) and no page
or API returns it. Five wrong codes lock the form for 15 minutes; the admin
code itself can only be changed over SSH.

### Updating the board

On a HAT the board's firmware is built without WiFi (`sdkconfig.defaults.v4-hat`
in `julelys_esp32`), so nothing on the network can reach it. The Pi flashes it
over the header instead: pin 29 resets it, pin 31 holds it in the ROM
bootloader, and esptool writes over the UART.

```bash
ssh root@julelys.local julelys-flash-board chip-id          # read only
ssh root@julelys.local julelys-flash-board backup /root/board.bin
scp -r build_v4_hat/{flash_args,julelys.bin,ota_data_initial.bin,bootloader,partition_table} \
    root@julelys.local:/root/fw/
ssh root@julelys.local julelys-flash-board flash /root/fw
```

Only the regions in `flash_args` are written, so the nvs and storage partitions
stay. The manager is stopped while the board is in the bootloader. Set
`JULELYS_BOARD_BAUD=460800` to go faster than the default 115200. If a flash
goes wrong, the board can still be flashed over its own USB-C.

### Board status

Without WiFi the board reports over the UART instead: every 5 seconds one
`JLST {...}` line with version, SPI fps and frame count, ignored transfers,
errors, whether the idle animation runs, heap, uptime and the last reset
reason. `julelys-board-monitor` (a systemd service with no network and a
dynamic user) reads it into `/run/julelys-board/status.json` and logs
restarts, SPI trouble and a silent board to the journal.

```bash
ssh root@julelys.local julelys-board-status       # latest report
ssh root@julelys.local julelys-board-status -f    # follow the log
```

`julelys-flash-board` stops the monitor while it uses the UART.

The image also has:

- SPI and the UART enabled, so the Pi can drive and flash the ESP32. The serial
  console is moved off the UART.
- WiFi preseeded (`WIFI_SSID`/`WIFI_PSK`) with power save off, plus wired DHCP.
- Root SSH with the admin key only. There is no password login, and the
  console does not log root in on its own (Armbian's autologin is removed).
- Hostname `julelys` and the Europe/Copenhagen time zone.
- The Swift runtime linked statically into the manager, and Node in `/opt/node`.
  There are no compilers or `-dev` packages on the image.

## How it is built

The script uses image injection: no OS rebuild. It starts from a stock Armbian image
(`rpi4b/Trixie_current_minimal`), loop-mounts it, and changes it in an arm64
chroot through qemu-user binfmt.

1. **Builder.** A second copy of the base image with Swift and the `-dev`
   packages is created once in `$CACHE` (`/var/cache/julelys-image`). The
   manager is compiled in there with `--static-swift-stdlib`. Its `.build`
   folder is kept, so later builds only recompile what changed. The first build
   under qemu is slow.
2. **Target.** A fresh copy of the base image gets the runtime libraries
   (`libjavascriptcoregtk-4.1-0`, `earlyoom`), the binary, Node and the web
   page (`npm ci --omit=dev`), and then the files from `rootfs/`.

The julelys_manager checkout the script sits in is what gets built.

## Build server

The build runs on a build server (`<user>@<build-server>`): x86
Ubuntu with `qemu-user-binfmt`. Ping is blocked there; use SSH.

```bash
# from the Mac: send the source (rsynced, so uncommitted changes get built too)
rsync -az --delete --exclude .build --exclude .swiftpm --exclude web/node_modules \
  --exclude image/dist julelys_manager/ <user>@<build-server>:julelys_manager/

# on the build server, once: the WiFi, kept out of the sudo command line
# (sudo logs that line to /var/log/auth.log). The admin key is ~/julelys-admin.pub.
printf "WIFI_SSID='%s'\nWIFI_PSK='%s'\n" 'net-name' 'password' > ~/julelys-wifi.env
chmod 600 ~/julelys-wifi.env

# build in tmux (or screen) so it survives a dropped SSH session
tmux new -s julelys
cd ~/julelys_manager/image && sudo ./build-image.sh
# Ctrl-b d to detach; the log is ~/julelys-image-build.log
```

The result is `dist/julelys-rpi4-<git describe>.img.xz` with a `.sha256` file.

If the build server's clock has drifted, `apt` in the chroot rejects every
signature. Set the clock first.

## Flashing

```bash
diskutil unmountDisk /dev/diskN
sudo caffeinate -dimsu sh -c 'xz -dc julelys-rpi4-*.img.xz | dd of=/dev/rdiskN bs=4m'
```

On first boot Armbian grows the root filesystem to fill the card. Find the Pi as
`julelys.local`, or look up its address in the router.

## After flashing

```bash
ssh root@julelys.local
systemctl status julelys julelys-web
journalctl -u julelys -f
nano /etc/default/julelys && systemctl restart julelys   # other matrix size / stream mode
```
