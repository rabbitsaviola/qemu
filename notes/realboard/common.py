#!/usr/bin/env python3
"""Shared pieces: gdbstub / monitor clients, EPIC register table, machine driver.

The three scenarios (rotation, co-engine scaling, memory-layer scaling) verify
**real-board firmware plus the registers the HAL computes itself**, which qtest
cannot replace: qtest only writes human-chosen register values, while these run
the jobs the firmware really issues. The methodology has not changed across
three generations of scripts and is kept as-is when moving into the repository:

  * **Registers are the only truth.** Expected sample points are always derived
    from the EPIC VL registers at the frozen moment, never from HAL
    intermediates and never from hard-coded constants.
  * **Full resolution, no sampling.** Comparison walks every pixel, with no
    stride.
  * **A negative control is mandatory.** Score the same frame against "the
    mapping derived from the registers", then against "pasted 1:1" (the
    transform unit's old behaviour); if the negative control is not clearly
    lower than the positive score, the test is fake.

Paths always come from environment variables plus defaults; when something is
missing the caller prints [SKIP] and skips, not counted as a failure. Standard
library only.

Environment variables (aligned with notes/qtest-sifli.sh and
notes/verify-sifli.sh):

  SIFLI_QEMU_BUILD    build directory (default ~/build-sifli)
  SIFLI_SDK           SDK root (default /mnt/e/code2/SiFli-SDK)
  SIFLI_ARM_NM        arm-none-eabi-nm (reads symbol addresses and sizes)
  SIFLI_EZIP_TOOL     host ezip decoder (default <SDK>/tools/png2ezip/ezip_linux)
  SIFLI_REALBOARD_FW  firmware ELF (default single_mode's a128r16 build)
"""
import math
import os
import re
import socket
import struct
import subprocess
import sys
import time

# ------------------------------------------------------------------ environment
def env_path(name, default):
    """Read an environment variable; treat empty as unset and expand ~ like a shell."""
    return os.path.expanduser(os.environ.get(name) or default)


BUILD = env_path("SIFLI_QEMU_BUILD", "~/build-sifli")
QEMU = os.path.join(BUILD, "qemu-system-arm")
SDK = env_path("SIFLI_SDK", "/mnt/e/code2/SiFli-SDK")
ARM_NM = os.environ.get("SIFLI_ARM_NM") or "arm-none-eabi-nm"
EZIP_TOOL = env_path(
    "SIFLI_EZIP_TOOL", os.path.join(SDK, "tools", "png2ezip", "ezip_linux"))
FW = env_path(
    "SIFLI_REALBOARD_FW",
    os.path.join(SDK, "example", "rt_device", "gpu", "single_mode", "project",
                 "build_sf32lb52-lcd_a128r16_hcpu", "main.elf"))

# panel geometry, from LCD_HOR_RES_MAX / LCD_VER_RES_MAX (a128r16 board).
CANVAS_W, CANVAS_H = 390, 450
CANVAS_PIXELS = CANVAS_W * CANVAS_H
CANVAS_BYTES = CANVAS_PIXELS * 2

EPIC = 0x50007000

# only those needed for frame switching/partitions; origins are in DESIGN.md §6.
EPIC_REGS = [
    (0x004, "STATUS"), (0x010, "CANVAS_TL"), (0x014, "CANVAS_BR"),
    (0x018, "CANVAS_BG"), (0x01c, "VL_CFG"), (0x020, "VL_TL_POS"),
    (0x024, "VL_BR_POS"), (0x028, "VL_EXTENTS"), (0x030, "VL_SRC"),
    (0x034, "VL_ROT"), (0x03c, "VL_SCALE_RATIO_H"),
    (0x040, "VL_SCALE_RATIO_V"), (0x048, "VL_MISC_CFG"),
    (0x050, "L0_CFG"), (0x054, "L0_TL_POS"), (0x058, "L0_BR_POS"),
    (0x060, "L0_SRC"), (0x0d0, "COENG_CFG"), (0x0f8, "AHB_CTRL"),
    (0x0fc, "AHB_MEM"), (0x100, "AHB_STRIDE"), (0x108, "VL_ROT_M_CFG1"),
    (0x10c, "VL_ROT_M_CFG2"), (0x110, "VL_ROT_M_CFG3"),
    (0x114, "VL_SCALE_INIT_CFG1"), (0x118, "VL_SCALE_INIT_CFG2"),
]

# field widths inside the registers; shared by several scenarios, kept in one place.
X_MASK = 0x3ff
Y_MASK = 0x3ff << 16
COL_MASK = 0x3ff << 16
LINE_MASK = 0x3ff
PITCH_MASK = 0x3ffffff


# ------------------------------------------------------- gdbstub client
class RSP:
    """A good-enough GDB remote serial protocol client.

    Only implements memory reads, register reads, continue and interrupt; the
    checksum is computed per the protocol and a `-` triggers a resend. `cont()`
    must keep quiet when already running — a second `c` confuses the stub, and
    after that nothing answers Ctrl-C anymore.
    """

    def __init__(self, host, port, timeout=120):
        self.s = socket.create_connection((host, port), timeout=timeout)
        self.s.settimeout(timeout)
        self.buf = b""
        self.last = None
        self.running = False

    def _read1(self):
        while not self.buf:
            d = self.s.recv(65536)
            if not d:
                raise EOFError("closed")
            self.buf += d
        c, self.buf = self.buf[:1], self.buf[1:]
        return c

    def send(self, pkt):
        self.last = pkt
        b = pkt.encode()
        self.s.sendall(b"$" + b + b"#" + ("%02x" % (sum(b) & 0xFF)).encode())

    def recv(self):
        while True:
            c = self._read1()
            if c == b"+":
                continue
            if c == b"-":
                self.send(self.last)
                continue
            if c == b"$":
                data = b""
                while True:
                    d = self._read1()
                    if d == b"#":
                        break
                    data += d
                self._read1()
                self._read1()
                self.s.sendall(b"+")
                return data.decode(errors="replace")

    def cmd(self, pkt):
        self.send(pkt)
        return self.recv()

    def cont(self):
        if self.running:
            return
        b = b"c"
        self.s.sendall(b"$" + b + b"#" + ("%02x" % (sum(b) & 0xFF)).encode())
        self.running = True

    def interrupt(self):
        self.s.sendall(b"\x03")
        self.running = False
        for _ in range(50):
            p = self.recv()
            if p[:1] in ("T", "S", "W", "X"):
                return p
        raise IOError("no stop reply after interrupt")

    def read_mem(self, addr, length, chunk=16384):
        """Read memory. The CPU must be stopped — the caller interrupts first."""
        out = bytearray()
        done = 0
        while done < length:
            n = min(chunk, length - done)
            r = self.cmd("m%x,%x" % (addr + done, n))
            if r.startswith("E"):
                raise IOError("mem read fail @0x%x: %s" % (addr + done, r))
            out += bytes.fromhex(r)
            done += n
        return bytes(out)

    def regs(self):
        raw = bytes.fromhex(self.cmd("g"))
        return [int.from_bytes(raw[i * 4:i * 4 + 4], "little") for i in range(16)]

    def reg32(self, addr):
        return int.from_bytes(self.read_mem(addr, 4), "little")


# ------------------------------------------------------- monitor client
class Mon:
    """QEMU monitor client; used only for screendump."""

    def __init__(self, path, tries=100):
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        for _ in range(tries):
            try:
                self.s.connect(path)
                break
            except OSError:
                time.sleep(0.1)
        else:
            raise IOError("cannot connect to monitor socket %s" % path)
        self.s.settimeout(3)

    def cmd(self, c):
        self.s.sendall((c + "\n").encode())
        time.sleep(0.35)
        out = b""
        while True:
            try:
                d = self.s.recv(65536)
            except socket.timeout:
                break
            if not d:
                break
            out += d
        return out.decode(errors="replace")


# ------------------------------------------------------------------ ELF
# Symbol addresses and sizes come from nm; bytes are found in the ELF by program
# header. **Never hard-code addresses** — they change on every rebuild; and do
# not read read-only assets from guest memory after freeze either — taking them
# straight from the image is simpler and is the same copy the firmware uses.
ELF_MAGIC = b"\x7fELF"


def elf_symbols(elf):
    """{name: (address, size)}; size exists only when nm was given -S."""
    out = subprocess.check_output([ARM_NM, "-S", elf], stderr=subprocess.DEVNULL)
    syms = {}
    for line in out.decode(errors="replace").splitlines():
        p = line.split()
        try:
            if len(p) == 4:
                syms[p[3]] = (int(p[0], 16), int(p[1], 16))
            elif len(p) == 3:
                syms[p[2]] = (int(p[0], 16), 0)
        except ValueError:
            continue
    return syms


def _elf_segments(blob):
    """[(file offset, virtual address, load address, file size)], PT_LOAD only."""
    if blob[:4] != ELF_MAGIC:
        raise ValueError("not an ELF")
    if blob[5] != 1:
        raise ValueError("only little-endian ELF (EI_DATA=%d)" % blob[5])
    if blob[4] == 1:                      # ELF32
        phoff, = struct.unpack_from("<I", blob, 28)
        phentsize, phnum = struct.unpack_from("<HH", blob, 42)
        # byte offsets of the program-header fields: p_offset / p_vaddr /
        # p_paddr / p_filesz (p_type is at 0, 4 bytes, same for both classes).
        off_at, va_at, pa_at, sz_at, word = 4, 8, 12, 16, "<I"
    elif blob[4] == 2:                    # ELF64
        phoff, = struct.unpack_from("<Q", blob, 32)
        phentsize, phnum = struct.unpack_from("<HH", blob, 54)
        off_at, va_at, pa_at, sz_at, word = 8, 16, 24, 32, "<Q"
    else:
        raise ValueError("unknown ELF class %d" % blob[4])

    segs = []
    for i in range(phnum):
        base = phoff + i * phentsize
        ptype, = struct.unpack_from("<I", blob, base)
        if ptype != 1:                    # PT_LOAD
            continue
        fields = [struct.unpack_from(word, blob, base + at)[0]
                  for at in (off_at, va_at, pa_at, sz_at)]
        segs.append(tuple(fields))
    return segs


def elf_read(elf, vaddr, size):
    """Read `size` bytes at `vaddr` from the ELF image.

    Match by virtual address first, then by load address — some sections have a
    VMA in PSRAM and an LMA in flash (`.data` and friends); both addresses point
    at the same file content, which the firmware copies over at boot.
    """
    with open(elf, "rb") as f:
        blob = f.read()
    for off, va, pa, filesz in _elf_segments(blob):
        for base in (va, pa):
            if base <= vaddr < base + filesz:
                start = off + (vaddr - base)
                if start + size > off + filesz:
                    raise ValueError(
                        "want %d bytes at 0x%x, past the end of the segment" % (size, vaddr))
                return blob[start:start + size]
    raise ValueError("address 0x%x not found in the ELF" % vaddr)


def symbol_bytes(elf, name):
    """(address, size, bytes). Raises KeyError when the name is not in the symbol table."""
    syms = elf_symbols(elf)
    if name not in syms:
        raise KeyError("no symbol %s in %s" % (name, elf))
    addr, size = syms[name]
    if not size:
        raise KeyError("%s has no size; nm needs -S" % name)
    return addr, size, elf_read(elf, addr, size)


def resolve_symbols(elf, names):
    """Resolve a batch of symbols with one nm run; returns {name: address}."""
    syms = elf_symbols(elf)
    missing = [n for n in names if n not in syms]
    if missing:
        raise KeyError("no symbols %s in %s" % (", ".join(missing), elf))
    return {n: syms[n][0] for n in names}


# ------------------------------------------------------- dump / parse
def dump_state(rsp, path, regs):
    """The state at the frozen moment: PC, r0-r15, and the EPIC register tables."""
    lines = ["pc=0x%x\n" % regs[15]]
    lines += ["r%-2d = 0x%08x\n" % (i, regs[i]) for i in range(16)]
    for off, name in EPIC_REGS:
        lines.append("%-22s (0x%03x) 0x%08x\n"
                     % (name, off, rsp.reg32(EPIC + off)))
    with open(path, "w") as f:
        f.write("".join(lines))


def parse_regs(path):
    """Read back the txt that dump_state wrote."""
    reg = {}
    for line in open(path):
        p = line.split()
        if len(p) >= 3 and p[1].startswith("(0x"):
            reg[p[0]] = int(p[2], 16)
    return reg


def load_pixels(path, count=CANVAS_PIXELS):
    """390x450 RGB565 dump -> list of pixel values (little-endian)."""
    b = open(path, "rb").read()
    if len(b) < count * 2:
        raise ValueError("%s too short: %d bytes" % (path, len(b)))
    return [b[i * 2] | (b[i * 2 + 1] << 8) for i in range(count)]


def rgb565_to_channels(v):
    return (v >> 11) & 0x1f, (v >> 5) & 0x3f, v & 0x1f


# ------------------------------------------------------ rotation unit mapping
# rotate_and_mask_demo() places the 270x270 mask layer at canvas TL(60,90) with
# pivot at the image centre (135,135) (placement hard-coded in main.c), so the
# rotation centre on the canvas is their sum. The angle itself is never
# hard-coded — it always comes from the VL_ROT register.
ROT_CENTER = (195.0, 225.0)
ROT_PIVOT = (135.0, 135.0)


def rot_index(x, y, theta_deg, center=ROT_CENTER, pivot=ROT_PIVOT):
    """Canvas pixel -> unrotated source coordinate.

    The forward placement is canvas = C + R(theta) * (u - P); inverting gives
    u = R(-theta) * (pos - C) + P. Pure geometry, independent of the model.
    """
    th = math.radians(theta_deg)
    c, s = math.cos(th), math.sin(th)
    dx, dy = x - center[0], y - center[1]
    return (math.floor(c * dx + s * dy + pivot[0]),
            math.floor(-s * dx + c * dy + pivot[1]))


def rot_score(buf, src, sw, sh, theta_deg, stride=1, tol=0):
    """Compare every pixel of the whole canvas under the mapping above; return
    (hits, total pixels landing inside the source).

    `stride=1` is full resolution. `tol` is the tolerance search radius, used
    only to measure "how many pixels off"; the criterion does not use it.
    """
    ok = n = 0
    for y in range(0, CANVAS_H, stride):
        for x in range(0, CANVAS_W, stride):
            iu, ju = rot_index(x, y, theta_deg)
            if not (0 <= iu < sw and 0 <= ju < sh):
                continue
            n += 1
            got = buf[(y * CANVAS_W + x) * 2:(y * CANVAS_W + x) * 2 + 2]
            if got == src[(ju * sw + iu) * 2:(ju * sw + iu) * 2 + 2]:
                ok += 1
            elif tol:
                for dj in range(-tol, tol + 1):
                    for di in range(-tol, tol + 1):
                        a, b = iu + di, ju + dj
                        if 0 <= a < sw and 0 <= b < sh:
                            o = (b * sw + a) * 2
                            if got == src[o:o + 2]:
                                ok += 1
                                break
                    else:
                        continue
                    break
    return ok, n


def rot_mismatches(buf, src, sw, sh, theta_deg, limit=6):
    """The first few mismatching pixels at full resolution, as evidence on failure."""
    out = []
    for y in range(CANVAS_H):
        for x in range(CANVAS_W):
            iu, ju = rot_index(x, y, theta_deg)
            if not (0 <= iu < sw and 0 <= ju < sh):
                continue
            bo = (y * CANVAS_W + x) * 2
            got = buf[bo:bo + 2]
            want = src[(ju * sw + iu) * 2:(ju * sw + iu) * 2 + 2]
            if got != want:
                out.append((x, y, iu, ju, got.hex(), want.hex()))
                if len(out) >= limit:
                    return out
    return out


# ------------------------------------------------------------ EZIP asset
LVGL_HEADER_SIZE = 4
EZIP_ASSET_NAME = "ezip_image.bin"


def lvgl_geometry(blob):
    """Container header of a decoded asset: `[31:21] height [20:10] width [9:0] format`."""
    hdr = int.from_bytes(blob[:LVGL_HEADER_SIZE], "little")
    return (hdr >> 10) & 0x7ff, (hdr >> 21) & 0x7ff, hdr & 0x1f


def build_ezip_asset(elf, dest, tool=None):
    """Decode the firmware's EZIP asset on the spot, write it to `dest`, and
    return (width, height, format).

    This uses **the model's own command** (see hw/display/sifli-ezip.c):

        ezip -convert in/image.ezip -spt 1 -dpt 1 -binfile 1 \\
             -dec_off_no_header 0 -outdir out

    `-dpt 1` is essential: `-spt 1` alone yields a PNG, and `-dpt 0` yields
    another RGB888 variant whose pixels do not match what co-engine really uses
    (off by one rounding step). Input and output must be in separate
    directories — the tool names its output after the input and would otherwise
    overwrite its own input.
    """
    import shutil
    import tempfile

    tool = tool or EZIP_TOOL
    if not os.path.isfile(tool) or not os.access(tool, os.X_OK):
        raise RuntimeError("EZIP decoder unavailable: %s" % tool)

    addr, size, blob = symbol_bytes(elf, "ezip_img_data")
    tmpdir = tempfile.mkdtemp(prefix="sifli-ezip-")
    try:
        in_dir = os.path.join(tmpdir, "in")
        out_dir = os.path.join(tmpdir, "out")
        os.mkdir(in_dir)
        os.mkdir(out_dir)
        with open(os.path.join(in_dir, "image.ezip"), "wb") as f:
            f.write(blob)
        argv = [os.path.abspath(tool), "-convert", "in/image.ezip",
                "-spt", "1", "-dpt", "1", "-binfile", "1",
                "-dec_off_no_header", "0", "-outdir", "out"]
        proc = subprocess.run(argv, cwd=tmpdir, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT)
        out_path = os.path.join(out_dir, "image.bin")
        if proc.returncode != 0 or not os.path.exists(out_path):
            raise RuntimeError(
                "%s decode failed (rc=%d): %s"
                % (tool, proc.returncode,
                   proc.stdout.decode(errors="replace")[-400:]))
        shutil.copyfile(out_path, dest)
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)
    return lvgl_geometry(open(dest, "rb").read())


def load_asset(path):
    """Decoded asset -> (width, height, RGB565 pixel list).

    Sources with alpha are 3 bytes per pixel under the 16-bit tool: the low two
    bytes are RGB565 (little-endian), the third is alpha.
    """
    blob = open(path, "rb").read()
    w, h, fmt = lvgl_geometry(blob)
    if not w or not h:
        raise ValueError("cannot get width/height from %s's container header" % path)
    payload = blob[LVGL_HEADER_SIZE:]
    if len(payload) < w * h * 3:
        raise ValueError("%s's payload is short of %dx%d" % (path, w, h))
    pixels = [payload[i * 3] | (payload[i * 3 + 1] << 8) for i in range(w * h)]
    return w, h, pixels


def bbox(pixels, width=CANVAS_W, height=CANVAS_H):
    """Tight bounding box of non-black pixels; (x, y, w, h, count), None if all black."""
    nz = [(i % width, i // width) for i, v in enumerate(pixels) if v]
    if not nz:
        return None
    xs = [a for a, _ in nz]
    ys = [b for _, b in nz]
    return (min(xs), min(ys), max(xs) - min(xs) + 1, max(ys) - min(ys) + 1,
            len(nz))


# ------------------------------------------------------------ starting a machine
def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


class QemuSession:
    """Start a QEMU, attach gdbstub and monitor, and offer "watch serial ->
    freeze -> dump".

    The command line matches the one in notes/build-and-verify.md; `-S` keeps
    the CPU at the reset vector until gdbstub connects, so the first boot
    markers are not missed.
    """

    def __init__(self, tag, workdir, fw=None, port=None, ezip_tool=None,
                 qemu=None):
        self.tag = tag
        self.workdir = workdir
        self.fw = fw or FW
        self.qemu = qemu or QEMU
        self.ezip_tool = ezip_tool or EZIP_TOOL
        self.port = port or free_port()
        self.serial = os.path.join(workdir, "serial-%s.log" % tag)
        self.monsock = os.path.join(workdir, "mon-%s.sock" % tag)
        self.qemu_log = os.path.join(workdir, "qemu-%s.log" % tag)
        self.guest_log = os.path.join(workdir, "guest-errors-%s.log" % tag)
        self.proc = None
        self.rsp = None
        self.mon = None

    def start(self):
        os.makedirs(self.workdir, exist_ok=True)
        for p in (self.monsock, self.serial):
            if os.path.exists(p):
                os.remove(p)
        cmd = [self.qemu,
               "-M", "sf32lb52x,ezip-tool=%s" % self.ezip_tool,
               "-device", "sifli-lcd-panel", "-display", "none",
               "-serial", "file:%s" % self.serial,
               "-monitor", "unix:%s,server,nowait" % self.monsock,
               "-gdb", "tcp::%d" % self.port, "-S",
               "-d", "guest_errors",
               "-D", self.guest_log,
               "-kernel", self.fw]
        log = open(self.qemu_log, "wb")
        self.proc = subprocess.Popen(cmd, stdout=log, stderr=subprocess.STDOUT)
        print("qemu pid %d (gdb :%d, serial %s)" % (
            self.proc.pid, self.port, self.serial))

        last = None
        for _ in range(200):
            if self.proc.poll() is not None:
                raise RuntimeError("QEMU exited at startup; see %s" % self.qemu_log)
            try:
                self.rsp = RSP("127.0.0.1", self.port, timeout=120)
                break
            except OSError as e:
                last = e
                time.sleep(0.1)
        else:
            raise RuntimeError("cannot connect to gdbstub :%d (%s)" % (self.port, last))

        self.rsp.cmd("?")
        self.rsp.cmd("Hg0")
        self.rsp.cmd("Hc0")
        self.mon = Mon(self.monsock)
        self.rsp.cont()
        return self

    # -- serial -----------------------------------------------------
    def serial_text(self):
        try:
            with open(self.serial, "rb") as f:
                return f.read().decode(errors="replace")
        except FileNotFoundError:
            return ""

    def wait_markers(self, pattern, count, timeout, poll=0.05):
        """Wait until the count of `pattern` matches on serial **exceeds** `count`,
        and return all matches.

        Returns None on timeout (the caller decides whether that is a failure or
        can be ignored).
        """
        rx = re.compile(pattern)
        deadline = time.time() + timeout
        while time.time() < deadline:
            if self.proc.poll() is not None:
                raise RuntimeError("QEMU exited mid-run; see %s" % self.qemu_log)
            m = rx.findall(self.serial_text())
            if len(m) > count:
                return m
            time.sleep(poll)
        return None

    # -- freeze -----------------------------------------------------
    def freeze(self):
        """Interrupt the vCPU and fetch the general-purpose registers.
        **Call this before reading memory.**"""
        self.rsp.interrupt()
        return self.rsp.regs()

    def cont(self):
        self.rsp.cont()

    def read(self, addr, length):
        return self.rsp.read_mem(addr, length)

    def read_frame(self, addr, length=CANVAS_BYTES):
        return self.rsp.read_mem(addr, length)

    def reg32(self, addr):
        return self.rsp.reg32(addr)

    def screendump(self, path):
        return self.mon.cmd("screendump %s" % path)

    # -- cleanup ----------------------------------------------------
    def close(self):
        try:
            if self.rsp:
                self.rsp.cmd("D")
        except Exception:
            pass
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=10)
            except Exception:
                self.proc.kill()

    def __enter__(self):
        return self.start()

    def __exit__(self, *exc):
        self.close()
        return False


# ------------------------------------------------------- PASS/FAIL convention
class Verdict:
    """Same convention as notes/verify-sifli.sh: `  [PASS] ...` / `  [FAIL] ...`,
    exiting non-zero when anything failed."""

    def __init__(self, name):
        self.name = name
        self.failed = 0

    def ok(self, msg):
        print("  [PASS] %s" % msg)

    def bad(self, msg):
        print("  [FAIL] %s" % msg)
        self.failed += 1

    def check(self, cond, msg):
        (self.ok if cond else self.bad)(msg)
        return cond

    def finish(self):
        if self.failed:
            print("%s: %d check(s) failed." % (self.name, self.failed))
            sys.exit(1)
        print("%s: all passed." % self.name)
        sys.exit(0)
