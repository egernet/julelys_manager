#!/usr/bin/python3
"""Read the HAT board's status report from the Pi's UART.

Firmware built without WiFi writes one line every 5 seconds on UART0:
    JLST {"version":..., "fps":..., "heap":..., ...}
The latest is kept in /run/julelys-board/status.json (with the Pi's time of
arrival). Anything else on the UART is the ROM's boot text, so the board has
restarted: that goes to the journal straight away, as do restarts, SPI
errors and a board that goes quiet. The full status is logged once a minute.
"""
import json
import os
import sys
import termios
import time

PORT = os.environ.get("JULELYS_BOARD_PORT", "/dev/serial0")
OUT = os.environ.get("JULELYS_BOARD_STATUS", "/run/julelys-board/status.json")
QUIET_AFTER = 15     # seconds without a report before the board counts as silent
LOG_EVERY = 60


def log(msg):
    print(msg, flush=True)


def open_port():
    fd = os.open(PORT, os.O_RDONLY | os.O_NOCTTY)
    attrs = termios.tcgetattr(fd)
    attrs[0] = 0                                   # iflag: raw
    attrs[1] = 0                                   # oflag
    attrs[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
    attrs[3] = 0                                   # lflag: no echo, no canonical
    attrs[4] = attrs[5] = termios.B115200
    attrs[6][termios.VMIN] = 0
    attrs[6][termios.VTIME] = 10                   # read returns after 1 s at most
    termios.tcsetattr(fd, termios.TCSANOW, attrs)
    termios.tcflush(fd, termios.TCIFLUSH)
    return fd


def write_status(status):
    tmp = OUT + ".tmp"
    with open(tmp, "w") as f:
        json.dump(status, f)
    os.chmod(tmp, 0o644)
    os.replace(tmp, OUT)


def main():
    fd = open_port()
    buf = b""
    last = None
    last_seen = time.time()
    last_log = 0.0
    silent = False
    boot_text = []
    log(f"Reading board status on {PORT}")
    while True:
        chunk = os.read(fd, 512)
        now = time.time()
        if chunk:
            buf += chunk
        while b"\n" in buf:
            raw, buf = buf.split(b"\n", 1)
            line = raw.decode("utf-8", "replace").strip("\r\x00 ")
            if not line:
                continue
            if not line.startswith("JLST "):
                boot_text.append(line[:160])
                continue
            try:
                status = json.loads(line[5:])
            except ValueError:
                continue
            if boot_text:
                log("Board output outside the status report (boot): " + " | ".join(boot_text[-6:]))
                boot_text = []
            if last is not None:
                if status.get("uptime", 0) < last.get("uptime", 0):
                    log(f"Board restarted (reason: {status.get('reset')})")
                if status.get("errors", 0) > last.get("errors", 0) or status.get("ignored", 0) > last.get("ignored", 0):
                    log(f"SPI trouble: {status.get('errors')} errors, {status.get('ignored')} ignored transfers")
            elif status.get("uptime", 0) < 60:
                log(f"Board started (reason: {status.get('reset')})")
            if silent:
                log("Board status is back")
                silent = False
            status["receivedAt"] = int(now)
            write_status(status)
            if now - last_log >= LOG_EVERY:
                log("Board: " + json.dumps(status))
                last_log = now
            last = status
            last_seen = now
        if len(buf) > 4096:
            buf = buf[-1024:]
        if not silent and now - last_seen > QUIET_AFTER:
            log(f"No status from the board for {QUIET_AFTER} s")
            silent = True


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(0)
