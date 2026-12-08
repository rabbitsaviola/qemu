#!/usr/bin/env python3
"""Verify the touch chain with qtest: I2C controller -> FT6146 -> GPIO1 -> NVIC.

Called by item 17 of notes/qtest-sifli.sh. Can also run alone:

    python3 notes/qtest-touch.py [build directory]

**Why Python**: this item needs two protocols at once. Registers are poked with
qtest (consistent with the other items, through address_space_write/read), but
"finger pressed" can only be injected through QMP's qom-set — qtest has no qom
command (system/qtest.c has none). The two protocols must interleave: configure
GPIO, inject, read ISR, with barriers in between. Doing that in bash needs a
coproc plus a second client, so it is written out instead.

**What this item pins**: on real hardware "touch works" means the controller
pulls FT6146's interrupt line low, GPIO latches the falling edge, the firmware
reads the status and the line releases, and the next touch is another new
falling edge. Break any of the four and the symptom is "the driver came up but
touch never arrives"; on real firmware you cannot tell which link broke. Each
link is pinned here.

SPDX-License-Identifier: GPL-2.0-or-later
"""

import json
import os
import socket
import subprocess
import sys
import tempfile
import time

BUILD = sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser(
    "~/build-sifli")
QEMU = os.path.join(BUILD, "qemu-system-arm")

# GPIO1 bank0 (PA00-PA31). These are the HAL's set/clear aliases; reads come
# from the readback register beside each one — see include/hw/misc/sifli-gpio.h.
GPIO_BASE = 0x500a0000
GPIO_DIR = 0x00          # read-only: current level of each pin
GPIO_DOECR = 0x18        # W1C: DOER; clearing it makes the pin an input
GPIO_IESR = 0x20         # W1S: IER
GPIO_IECR = 0x24         # W1C: IER
GPIO_ITSR = 0x2c         # W1S: ITR, edge-triggered
GPIO_IPHCR = 0x3c        # W1C: IPHR, do not want rising edge
GPIO_IPLSR = 0x44        # W1S: IPL, want falling edge
GPIO_IPLCR = 0x48        # W1C: IPL
GPIO_ISR = 0x4c          # W1C: latched interrupt status

TOUCH_PIN = 31
TOUCH_BIT = 1 << TOUCH_PIN

# GPIO1's interrupt line is wired to NVIC line 84 (GPIO1_IRQn, register.h:120).
#
# What we want to see is "did this line reach the NVIC", but qtest cannot get
# that fine-grained: this CPU has TrustZone (cortex-m33; the real-board
# exception log says "pending secure exception 100"), interrupts target Secure by
# default, and qtest performs **non-secure** accesses — every NVIC read tied to a
# specific vector is filtered to 0 by `attrs.secure || s->itns[vec]` in
# hw/intc/armv7m_nvic.c (that covers ISPR reads as well as ISER and ITNS writes).
#
# Only ICSR.ISRPENDING escapes that filter: nvic_isrpending() walks
# vectors[].pending directly and ignores itns. So this test settles for asking
# "is any external interrupt pending".
#
# The cost is that it cannot pin the number: a wrong but still valid IRQ number
# (say 50) still lands on vector 66 and this bit is still 1. **Whether the number
# is right is pinned by verify-sifli.sh [14]** — that runs real firmware, the
# real CPU takes vector 100, and a wrong number means "Touch down" never appears.
# The two together are complete.
NVIC_ICSR = 0xE000ED04
ICSR_ISRPENDING = 1 << 22

I2C1_BASE = 0x5009c000
I2C_CR = 0x00
I2C_TCR = 0x04
I2C_SR = 0x0c
I2C_DBR = 0x10
I2C2_BASE = 0x5009d000

TCR_TB = 1 << 0
TCR_START = 1 << 1
TCR_STOP = 1 << 2
TCR_NACK = 1 << 3

I2C_SR_TE = 1 << 6
I2C_SR_BED = 1 << 10
I2C_SR_MSD = 1 << 12

FT6146_ADDR = 0x38
# This is exactly how much the driver reads: read_regs(0x01, 2 + 6 * MAX_POINT_NUM),
# MAX_POINT_NUM=2. The first byte is reg 0x01; the second is TD_STATUS.
FT6146_READ_LEN = 14
FT6146_TD_STATUS = 1     # index in point_data[], i.e. register 0x02

FAILED = 0
RESULTS = []

# [13i] feeds QMP exactly the events a window click would send.
BTN_LEFT_DOWN = {"type": "btn", "data": {"down": True, "button": "left"}}
BTN_LEFT_UP = {"type": "btn", "data": {"down": False, "button": "left"}}


def ABS_X(value):
    return {"type": "abs", "data": {"axis": "x", "value": value}}


def ABS_Y(value):
    return {"type": "abs", "data": {"axis": "y", "value": value}}


def check(what, want, got):
    global FAILED
    if got == want:
        RESULTS.append("  [PASS] %-44s = 0x%x" % (what, got))
    else:
        RESULTS.append("  [FAIL] %-44s expected 0x%x, got 0x%x"
                       % (what, want, got))
        FAILED += 1


class Qtest:
    """The qtest stdio side. Every command write reads back one line, a natural barrier."""

    def __init__(self, proc):
        self.proc = proc

    def cmd(self, line):
        self.proc.stdin.write(line + "\n")
        self.proc.stdin.flush()
        resp = self.proc.stdout.readline().strip()
        if not resp.startswith("OK"):
            # An empty reply usually means QEMU already died; bring its stderr along.
            raise RuntimeError("qtest %r -> %r%s"
                               % (line, resp, self._why()))
        return resp[2:].strip()

    def _why(self):
        if self.proc.poll() is None:
            return ""
        return "(QEMU exited, rc=%s)" % self.proc.returncode

    def writel(self, addr, val):
        self.cmd("writel 0x%x 0x%x" % (addr, val))

    def readl(self, addr):
        return int(self.cmd("readl 0x%x" % addr), 16)


class Qmp:
    """The QMP side; used only to inject touches."""

    def __init__(self, path):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.connect(path)
        self.f = self.sock.makefile("rwb")
        self._read()
        self.cmd("qmp_capabilities")

    def _read(self):
        while True:
            line = self.f.readline()
            if not line:
                raise RuntimeError("QMP disconnected")
            msg = json.loads(line)
            if "event" not in msg:
                return msg

    def cmd(self, name, **args):
        self.f.write((json.dumps({"execute": name, "arguments": args}) + "\n")
                     .encode())
        self.f.flush()
        msg = self._read()
        if "error" in msg:
            raise RuntimeError("%s: %s" % (name, msg["error"]))
        return msg.get("return")

    def touch(self, **props):
        for prop, value in props.items():
            self.cmd("qom-set", path="/machine/peripheral/touch",
                     property="touch-" + prop, value=value)

    def send(self, events):
        return self.cmd("input-send-event", events=events)

    def mice(self):
        return self.cmd("query-mice") or []


def mice_with_geometry(geom):
    """Attach a chip with a different panel size and ask whether it claimed the
    window's mouse.

    max-x/max-y are fixed before realize, so changing the size needs another
    QEMU process. This side needs no qtest; it asks and exits.
    """
    d = tempfile.mkdtemp(prefix="qtest-touch-geom-")
    sock = os.path.join(d, "qmp.sock")
    errlog = os.path.join(d, "stderr")
    with open(errlog, "w") as errf:
        proc = subprocess.Popen(
            [QEMU, "-M", "sf32lb52x", "-display", "none", "-serial", "none",
             "-accel", "qtest",
             "-device", "ft6146,id=touch,bus=i2c1,irqchip=gpio1,irq-pin=31,"
                        + geom,
             "-qmp", "unix:%s,server,nowait" % sock],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=errf)

    qmp = None
    try:
        for _ in range(200):
            if os.path.exists(sock):
                break
            time.sleep(0.05)
        qmp = Qmp(sock)
        return qmp.mice()
    finally:
        try:
            if qmp is not None:
                qmp.cmd("quit")
        except Exception:
            pass
        try:
            proc.wait(timeout=10)
        except Exception:
            proc.kill()


def ft6146_read(qt, reg, length, mid_check=None):
    """Copy the driver's read_regs(): write the register pointer, STOP, then
    START again to read.

    The pointer must survive both transfers (with STOP in between), so this
    sequence also verifies FT6146's register-pointer semantics — get it wrong and
    every read returns the same status-register byte.

    mid_check is called once between the two halves: at that instant the data has
    not been read yet, so the interrupt line should still be held low. It is the
    only moment to observe "did the write transfer's STOP release the line by
    mistake".
    """
    qt.writel(I2C1_BASE + I2C_DBR, (FT6146_ADDR << 1))
    qt.writel(I2C1_BASE + I2C_TCR, TCR_START)
    qt.writel(I2C1_BASE + I2C_DBR, reg)
    qt.writel(I2C1_BASE + I2C_TCR, TCR_TB)
    qt.writel(I2C1_BASE + I2C_TCR, TCR_STOP)

    if mid_check is not None:
        mid_check()

    qt.writel(I2C1_BASE + I2C_DBR, (FT6146_ADDR << 1) | 1)
    qt.writel(I2C1_BASE + I2C_TCR, TCR_START)

    out = []
    for i in range(length):
        last = (i == length - 1)
        # for the last byte the HAL writes TB|STOP|NACK together, receiving and
        # finishing in one write.
        qt.writel(I2C1_BASE + I2C_TCR,
                  TCR_TB | (TCR_STOP | TCR_NACK if last else 0))
        out.append(qt.readl(I2C1_BASE + I2C_DBR))
    return out


def main():
    if not os.access(QEMU, os.X_OK):
        print("  cannot find %s; run notes/build-sifli.sh first" % QEMU)
        return 1

    sockdir = tempfile.mkdtemp(prefix="qtest-touch-")
    sock = os.path.join(sockdir, "qmp.sock")
    errlog = os.path.join(sockdir, "stderr")

    # The touch chip is a board matter and the machine no longer creates it, so
    # attach one here — using exactly the real-board acceptance -device (bus
    # I2C1, interrupt on GPIO1's PA31). id=touch just gives QMP a stable path
    # for injecting touches.
    #
    # This item runs no firmware, but QEMU must not sit at `-S`: QMP's
    # input-send-event is refused with "VM not running" when the runstate is not
    # running (ui/input.c:145), and the [13i] section needs it to drive the
    # window path.
    #
    # So this uses `-accel qtest` rather than `-S`. The difference is whether the
    # CPU runs: under default TCG it fetches from address 0 and locks up into
    # HardFault, aborting QEMU entirely; accel/qtest uses dummy-cpus
    # (accel/dummy-cpus.c), where the vCPU only waits for events and executes no
    # instruction, so it reaches RUN_STATE_RUNNING without running away. MMIO
    # still works — qtest goes through address_space and needs no CPU.
    with open(errlog, "w") as errf:
        proc = subprocess.Popen(
            [QEMU, "-M", "sf32lb52x", "-display", "none", "-serial", "none",
             "-accel", "qtest",
             "-device", "ft6146,id=touch,bus=i2c1,irqchip=gpio1,irq-pin=31",
             "-qtest", "stdio",
             "-qmp", "unix:%s,server,nowait" % sock],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=errf, text=True)

    qmp = None
    try:
        # qmp.sock must wait for QEMU to create it.
        for _ in range(200):
            if os.path.exists(sock):
                break
            time.sleep(0.05)

        qt = Qtest(proc)
        qmp = Qmp(sock)

        # --- configure PA31 as a falling-edge interrupt. This sequence copies
        #     what the firmware writes on the real board, in the same order
        #     (recorded from the GPIO write trace).
        qt.writel(GPIO_BASE + GPIO_IECR, TOUCH_BIT)
        qt.writel(GPIO_BASE + GPIO_ISR, TOUCH_BIT)
        qt.writel(GPIO_BASE + GPIO_IPHCR, TOUCH_BIT)
        qt.writel(GPIO_BASE + GPIO_IPLCR, TOUCH_BIT)
        qt.writel(GPIO_BASE + GPIO_DOECR, TOUCH_BIT)
        qt.writel(GPIO_BASE + GPIO_ITSR, TOUCH_BIT)
        qt.writel(GPIO_BASE + GPIO_IPLSR, TOUCH_BIT)
        qt.writel(GPIO_BASE + GPIO_IESR, TOUCH_BIT)

        print()
        print("[17] touch chain: I2C controller -> FT6146 -> GPIO1")
        print("  [17a] after reset: the interrupt line is idle (high), nothing pending")

        check("ISR is empty before PA31 is configured", 0,
              qt.readl(GPIO_BASE + GPIO_ISR))

        # after reset FT6146 drives the line high (the reset-exit phase). This
        # read proves "the pin is an input and the level is high" — if DOER's bit
        # were not cleared, the falling edge below would never latch, and the only
        # symptom would be "touch never arrives".
        check("PA31 reads high (idle)", TOUCH_BIT,
              qt.readl(GPIO_BASE + GPIO_DIR))

        data = ft6146_read(qt, 0x01, FT6146_READ_LEN)
        check("TD_STATUS is 0 after reset", 0, data[FT6146_TD_STATUS])

        print("  [17b] inject one press: the falling edge is latched")
        # first prove "no other external interrupt is pending before injection":
        # ICSR.ISRPENDING is set for any external vector, not specifically 84.
        # Without this, a broken GPIO1->NVIC would still show green below when
        # some other line happened to be pending.
        check("NVIC has no external interrupt pending before injection", 0,
              qt.readl(NVIC_ICSR) & ICSR_ISRPENDING)
        qmp.touch(x=120, y=200, down=True)
        check("ISR latched PA31", TOUCH_BIT, qt.readl(GPIO_BASE + GPIO_ISR))

        # By now GPIO should have raised its IRQ line, and the NVIC should show
        # it pending. qtest runs -accel qtest (accel/dummy-cpus.c's fake vCPU),
        # which executes not one guest instruction, so "did the CPU take the
        # exception" is invisible — but the step before it is visible: once the
        # NVIC receives GPIO's output line it sets pending unconditionally
        # (do_armv7m_nvic_set_pending sends external interrupts straight to
        # vec->pending = 1), and "is it pending" can be read.
        #
        # This closes a real gap: with sysbus_connect_irq broken or GPIO's
        # qemu_set_irq not driving, [17a]~[17f] all stay green — they read GPIO's
        # own ISR/DIR and FT6146's DBR, none of which involves the output line.
        check("GPIO's interrupt line reached the NVIC (an external interrupt is pending)", ICSR_ISRPENDING,
              qt.readl(NVIC_ICSR) & ICSR_ISRPENDING)

        print("  [17c] firmware clears the interrupt (W1C); the host has not read, so the line is still low")
        qt.writel(GPIO_BASE + GPIO_ISR, TOUCH_BIT)
        check("ISR clears after writing 1", 0, qt.readl(GPIO_BASE + GPIO_ISR))

        # This cell pins "the interrupt line stays low until the host takes the
        # data". The host has not read, so the line is low, and reporting again
        # now is not a new falling edge — ISR must still be 0. Releasing the line
        # before the host reads would produce an extra interrupt here, whose
        # symptom is duplicate touch reports.
        qmp.touch(x=300)
        check("reporting again before the host reads leaves ISR at 0", 0,
              qt.readl(GPIO_BASE + GPIO_ISR))

        print("  [17d] the host reads the status: the line releases, and the data is the latest coordinate")
        # The pointer-write half's STOP must not release the line: the data is
        # still in the registers and the host has not read a single word. This
        # pins the scope of the "status read" flag — it belongs to one transfer,
        # and residue from the previous read must not be evaluated when this write
        # transfer finishes, otherwise every read_regs() would release the line
        # before reading.
        data = ft6146_read(qt, 0x01, FT6146_READ_LEN,
                           mid_check=lambda: check(
                               "the pointer write's STOP does not release the line", 0,
                               qt.readl(GPIO_BASE + GPIO_DIR)))
        check("TD_STATUS reports 1 touch point", 1, data[FT6146_TD_STATUS])
        check("X = 300 (the latest one)", 300, ((data[2] & 0x0f) << 8) | data[3])
        check("Y = 200", 200, ((data[4] & 0x0f) << 8) | data[5])
        check("event bits are CTP_DOWN(0)", 0, data[2] >> 6)

        print("  [17e] after the line releases, the next touch is a new falling edge")
        qmp.touch(y=400)
        check("ISR latches PA31 again", TOUCH_BIT, qt.readl(GPIO_BASE + GPIO_ISR))

        qt.writel(GPIO_BASE + GPIO_ISR, TOUCH_BIT)
        data = ft6146_read(qt, 0x01, FT6146_READ_LEN)
        check("X = 300", 300, ((data[2] & 0x0f) << 8) | data[3])
        check("Y = 400", 400, ((data[4] & 0x0f) << 8) | data[5])

        print("  [17f] release: TD_STATUS goes back to 0")
        qt.writel(GPIO_BASE + GPIO_ISR, TOUCH_BIT)
        qmp.touch(down=False)
        check("ISR latches once more", TOUCH_BIT, qt.readl(GPIO_BASE + GPIO_ISR))
        data = ft6146_read(qt, 0x01, FT6146_READ_LEN)
        check("TD_STATUS back to 0", 0, data[FT6146_TD_STATUS])

        print("  [17g] address phase: ACK sets TE, NACK sets BED and clears TE")
        # SR is W1C, and the ft6146_read() calls above left TE set. Without
        # clearing it, the read below cannot prove "this START set TE".
        qt.writel(I2C1_BASE + I2C_SR, I2C_SR_TE | I2C_SR_BED | I2C_SR_MSD)
        qt.writel(I2C1_BASE + I2C_DBR, (FT6146_ADDR << 1))
        qt.writel(I2C1_BASE + I2C_TCR, TCR_START)
        sr = qt.readl(I2C1_BASE + I2C_SR)
        check("START sets TE(bit6) when a slave acknowledges", I2C_SR_TE, sr & I2C_SR_TE)
        check("BED(bit10) is not set when a slave acknowledges", 0, sr & I2C_SR_BED)
        qt.writel(I2C1_BASE + I2C_TCR, TCR_STOP)

        # The HAL's I2C_WaitOnFlagAndDetectError waits for TE first and only
        # enters the loop body to check BED/EBB while TE is still 0. Leaving TE
        # set on NACK makes the poll exit under the illusion that the address
        # went out, clears BED along the way, and then sends data bytes onto a bus
        # that was never established, with every failed HAL call waiting out 5000
        # ticks. The lchspi board's AW32001 sits on i2c2 and is not modelled, which
        # used to add about 27 seconds to boot.
        #
        # On an empty controller a NACK can only prove "TE was 0 already". Do one
        # ACKed START to set TE (STOP does not clear it), then START at 0x50 with
        # no slave, to pin the "clear leftover TE" half; FT6146 answers only 0x38.
        qt.writel(I2C1_BASE + I2C_DBR, (FT6146_ADDR << 1))
        qt.writel(I2C1_BASE + I2C_TCR, TCR_START)
        qt.writel(I2C1_BASE + I2C_TCR, TCR_STOP)
        qt.writel(I2C1_BASE + I2C_DBR, 0x50 << 1)
        qt.writel(I2C1_BASE + I2C_TCR, TCR_START)
        sr = qt.readl(I2C1_BASE + I2C_SR)
        check("NACK clears the TE left by the previous transfer (bit6)", 0, sr & I2C_SR_TE)
        check("NACK sets BED in SR(bit10)", I2C_SR_BED, sr & I2C_SR_BED)

        # nothing responds on i2c2, which is the path the firmware hits with
        # AW32001: the first START after reset likewise reports only BED.
        qt.writel(I2C2_BASE + I2C_DBR, (FT6146_ADDR << 1))
        qt.writel(I2C2_BASE + I2C_TCR, TCR_START)
        sr = qt.readl(I2C2_BASE + I2C_SR)
        check("nothing acknowledges on I2C2, so SR sets BED(bit10)", I2C_SR_BED,
              sr & I2C_SR_BED)
        check("TE(bit6) is not set without an acknowledgement, so the HAL falls through to error checking", 0,
              sr & I2C_SR_TE)

        print("  [13h] the panel is visible to the window: registers only when a size is reported, and absolute coordinates")
        # The frontend is opt-in: the chip registers a handler only when it
        # reports max-x/max-y, because without a size there is nothing to scale.
        # SDL looks for ABS in the handler's mask and enters absolute mouse mode,
        # not grabbing the mouse, when it is there. Pin both — miss either and
        # the symptom is "clicking in the window does nothing", indistinguishable
        # from the real board.
        mice = qmp.mice()
        check("registered one pointer device", 1, len(mice))
        check("named touch panel and reports absolute coordinates", 1,
              int(bool(mice) and mice[0]["name"] == "touch panel"
                  and mice[0]["absolute"]))

        print("  [13i] one window click: button -> two ABS -> button release")
        # This goes through the window path (input-send-event -> ui/input.c's
        # handler -> touch_panel_ui_event), not qom-set. The panel is 390x450,
        # the UI layer's full scale 0x7FFF maps to 0..389 / 0..449, so the two
        # numbers below are computable.
        #
        # From here on ui_have_pos is still false: everything above went through
        # qom-set, and only the window path sets it.
        qt.writel(GPIO_BASE + GPIO_ISR, TOUCH_BIT)
        qmp.send([BTN_LEFT_DOWN])
        check("button only, no coordinate seen yet: no report (no position to report)", 0,
              qt.readl(GPIO_BASE + GPIO_ISR))

        # coordinates arrive one axis at a time, like SDL, so send one each.
        qmp.send([ABS_X(0x4000)])
        qmp.send([ABS_Y(0x7FFF)])
        check("coordinates arrived: latch one falling edge", TOUCH_BIT,
              qt.readl(GPIO_BASE + GPIO_ISR))
        data = ft6146_read(qt, 0x01, FT6146_READ_LEN)
        check("TD_STATUS reports 1 touch point", 1, data[FT6146_TD_STATUS])
        check("x: 0x4000 maps into 0..389 as 194", 194,
              ((data[2] & 0x0f) << 8) | data[3])
        check("y: full scale lands on max_y-1 = 449", 449,
              ((data[4] & 0x0f) << 8) | data[5])
        check("event bits are CTP_DOWN(0)", 0, data[2] >> 6)

        qmp.send([BTN_LEFT_UP])
        data = ft6146_read(qt, 0x01, FT6146_READ_LEN)
        check("release: TD_STATUS goes back to 0", 0, data[FT6146_TD_STATUS])

        # Click once more, this time sending only the button and no coordinate —
        # which is what GTK does (gtk.c:1111's gd_button_event only queue_btn and
        # syncs, relying on pointer motion for position). Now that a position is
        # available, sync must report this press at the previous position.
        qt.writel(GPIO_BASE + GPIO_ISR, TOUCH_BIT)
        qmp.send([BTN_LEFT_DOWN])
        check("a position is available now: a button-only press still reports (sync report)", TOUCH_BIT,
              qt.readl(GPIO_BASE + GPIO_ISR))
        data = ft6146_read(qt, 0x01, FT6146_READ_LEN)
        check("it reports the previous position, x = 194", 194,
              ((data[2] & 0x0f) << 8) | data[3])
        qmp.send([BTN_LEFT_UP])

        print("  [13j] a chip that reports no size does not claim the mouse (the opt-in half)")
        # [13h] uses the default size, so it pins "default non-zero -> register";
        # deleting `if (tp->max_x && tp->max_y)` from touch-panel.c would still
        # pass it. This cell starts another session with a different size and pins
        # both directions.
        check("max-x=0: no pointer device", 0,
              len(mice_with_geometry("max-x=0,max-y=0")))
        check("240x240: still registers one", 1,
              len(mice_with_geometry("max-x=240,max-y=240")))

        for line in RESULTS:
            print(line)

        if FAILED == 0:
            print("  touch chain all passed.")
            return 0
        print("  %d item(s) failed." % FAILED)
        return 1
    finally:
        # qtest has no quit command, so shutdown goes through QMP. Closing stdin
        # also works, but that waits for QEMU to notice EOF; issuing the command
        # is cleaner.
        try:
            if qmp is not None:
                qmp.cmd("quit")
        except Exception:
            pass
        try:
            proc.stdin.close()
        except Exception:
            pass
        try:
            proc.wait(timeout=10)
        except Exception:
            proc.kill()
            proc.wait()
        if proc.returncode not in (0, None):
            with open(errlog) as f:
                tail = f.read().strip().splitlines()[-5:]
            print("  QEMU exit code %s; tail of stderr:" % proc.returncode)
            for line in tail:
                print("    " + line)
        try:
            os.unlink(sock)
            os.unlink(errlog)
            os.rmdir(sockdir)
        except OSError:
            pass


if __name__ == "__main__":
    sys.exit(main())
