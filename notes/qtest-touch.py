#!/usr/bin/env python3
"""用 qtest 验证触控那条链：I2C 控制器 → FT6146 → GPIO1 → NVIC。

被 notes/qtest-sifli.sh 的第 17 项调用。单独跑也可以：

    python3 notes/qtest-touch.py [构建目录]

**为什么要 Python**：这一项同时要两个协议。寄存器用 qtest 敲（和其余各项
一致，走 address_space_write/read），但"手指按下去"这件事只能从 QMP 的
qom-set 注入——qtest 没有 qom 命令（system/qtest.c 里没有）。两个协议要
交错：先配好 GPIO，再注入，再读 ISR，中间还得有屏障。bash 里做这个要
coproc 加第二个客户端，不如直接写出来。

**这一项钉的是什么**：真机上"触摸能用"= 控制器把 FT6146 的中断线拉低、
GPIO 锁存下降沿、固件读走状态后中断线松开、下一次触摸又是新的一条下降沿。
四条里任何一条断了，现象都是"驱动起来了但永远收不到触摸"，在真机固件上
看不出来是哪一环。这里逐环钉死。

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

# GPIO1 的 bank0（PA00-PA31）。这些是 HAL 的 set/clear 别名，读的是旁边
# 那个回读寄存器——见 include/hw/misc/sifli-gpio.h。
GPIO_BASE = 0x500a0000
GPIO_DIR = 0x00          # 只读：各脚当前电平
GPIO_DOECR = 0x18        # W1C: DOER，清掉就是把脚变输入
GPIO_IESR = 0x20         # W1S: IER
GPIO_IECR = 0x24         # W1C: IER
GPIO_ITSR = 0x2c         # W1S: ITR，边沿触发
GPIO_IPHCR = 0x3c        # W1C: IPHR，别要上升沿
GPIO_IPLSR = 0x44        # W1S: IPL，要下降沿
GPIO_IPLCR = 0x48        # W1C: IPL
GPIO_ISR = 0x4c          # W1C: 锁存的中断状态

TOUCH_PIN = 31
TOUCH_BIT = 1 << TOUCH_PIN

# GPIO1 的中断线接在 NVIC 的 84 号上（GPIO1_IRQn，register.h:120）。
#
# 想看的是"这条线有没有到 NVIC"，但 qtest 够不着那么细：这颗 CPU 有 TrustZone
# （cortex-m33，真机上异常日志写的是 "pending secure exception 100"），中断默认
# 定位到 Secure，而 qtest 走的是**非安全**访问 —— NVIC 里凡是和某个具体向量
# 有关的读，都会被 hw/intc/armv7m_nvic.c 里那句 `attrs.secure || s->itns[vec]`
# 滤成 0（ISPR 如此，ISER 的写、ITNS 的写也一样被挡）。
#
# 只有 ICSR.ISRPENDING 不带这层过滤：nvic_isrpending() 直接遍历 vectors[].pending，
# 不看 itns。所以这里退而求其次，问"有没有外部中断挂起"。
#
# 代价是它钉不住号：IRQ 号写错但仍是条合法的线（比如写成 50），脉冲照样落到
# 向量 66 上，这一位还是 1。**号的对错由 verify-sifli.sh 的 [14] 钉** —— 那边
# 跑真固件、真 CPU 取向量 100，号错了"Touch down"就永远不出现。两条合起来才完整。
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
# 驱动读的就是这么长：read_regs(0x01, 2 + 6 * MAX_POINT_NUM)，MAX_POINT_NUM=2。
# 第一个字节是 reg 0x01，第二个才是 TD_STATUS。
FT6146_READ_LEN = 14
FT6146_TD_STATUS = 1     # 在 point_data[] 里的下标，即寄存器 0x02

FAILED = 0
RESULTS = []

# [13i] 往 QMP 里塞的就是窗口会塞的那几个事件。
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
        RESULTS.append("  [FAIL] %-44s 期望 0x%x，实际 0x%x"
                       % (what, want, got))
        FAILED += 1


class Qtest:
    """qtest stdio 那一头。每次写命令都会读回一行，天然是屏障。"""

    def __init__(self, proc):
        self.proc = proc

    def cmd(self, line):
        self.proc.stdin.write(line + "\n")
        self.proc.stdin.flush()
        resp = self.proc.stdout.readline().strip()
        if not resp.startswith("OK"):
            # 空回多半是 QEMU 已经死了，把它的 stderr 带出来。
            raise RuntimeError("qtest %r -> %r%s"
                               % (line, resp, self._why()))
        return resp[2:].strip()

    def _why(self):
        if self.proc.poll() is None:
            return ""
        return "（QEMU 已退出，rc=%s）" % self.proc.returncode

    def writel(self, addr, val):
        self.cmd("writel 0x%x 0x%x" % (addr, val))

    def readl(self, addr):
        return int(self.cmd("readl 0x%x" % addr), 16)


class Qmp:
    """QMP 那一头，只用来注入触摸。"""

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
                raise RuntimeError("QMP 断了")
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
    """换个面板尺寸挂一颗芯片，问它有没有认领窗口的鼠标。

    max-x/max-y 是 realize 之前定好的，换尺寸只能换一个 QEMU 进程。这一头
    不需要 qtest，问完就退。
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
    """照抄驱动 read_regs()：写寄存器指针，STOP，再重新 START 读。

    指针要跨这两次传输活下来（中间隔着 STOP），所以这一串同时也在验
    FT6146 的寄存器指针语义——写错了读回来全是状态寄存器那一个字节。

    mid_check 在两段之间被调一次：那一瞬数据还没被读走，中断线应当还压着，
    所以是观察"写传输的 STOP 有没有误松线"的唯一时机。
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
        # 最后一个字节 HAL 是 TB|STOP|NACK 一起写的，收发和收尾同一次写。
        qt.writel(I2C1_BASE + I2C_TCR,
                  TCR_TB | (TCR_STOP | TCR_NACK if last else 0))
        out.append(qt.readl(I2C1_BASE + I2C_DBR))
    return out


def main():
    if not os.access(QEMU, os.X_OK):
        print("  找不到 %s，先跑 notes/build-sifli.sh" % QEMU)
        return 1

    sockdir = tempfile.mkdtemp(prefix="qtest-touch-")
    sock = os.path.join(sockdir, "qmp.sock")
    errlog = os.path.join(sockdir, "stderr")

    # 触控芯片是板子的事，machine 不再建它，所以这里自己挂一个——用的正是
    # 真机验收那条 -device（bus 选 I2C1，中断接 GPIO1 的 PA31）。id=touch
    # 只是给 QMP 一个稳定的路径来注入触摸。
    #
    # 这一项不跑固件，但 QEMU 不能是 `-S` 停着的：QMP 的 input-send-event 在
    # runstate 不是 running 时会被 "VM not running" 拒掉（ui/input.c:145），
    # 而 [13i] 那一段要靠它来驱动窗口那条路径。
    #
    # 所以这里是 `-accel qtest` 而不是 `-S`。差别在于 CPU 到底跑不跑：默认的
    # TCG 下它从地址 0 取指令、Lockup 到 HardFault 把 QEMU 整个 abort 掉；
    # accel/qtest 用的是 dummy-cpus（accel/dummy-cpus.c），vCPU 只等事件、
    # 一条指令都不执行，所以既到得了 RUN_STATE_RUNNING，也不会跑飞。MMIO
    # 照样读写——qtest 走的是 address_space，不需要 CPU。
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
        # qmp.sock 要等 QEMU 建出来。
        for _ in range(200):
            if os.path.exists(sock):
                break
            time.sleep(0.05)

        qt = Qtest(proc)
        qmp = Qmp(sock)

        # --- PA31 配成下降沿中断。这一串是照抄固件在真机上写的那一串，
        #     顺序也一样（从 GPIO 的写 trace 里录的）。
        qt.writel(GPIO_BASE + GPIO_IECR, TOUCH_BIT)
        qt.writel(GPIO_BASE + GPIO_ISR, TOUCH_BIT)
        qt.writel(GPIO_BASE + GPIO_IPHCR, TOUCH_BIT)
        qt.writel(GPIO_BASE + GPIO_IPLCR, TOUCH_BIT)
        qt.writel(GPIO_BASE + GPIO_DOECR, TOUCH_BIT)
        qt.writel(GPIO_BASE + GPIO_ITSR, TOUCH_BIT)
        qt.writel(GPIO_BASE + GPIO_IPLSR, TOUCH_BIT)
        qt.writel(GPIO_BASE + GPIO_IESR, TOUCH_BIT)

        print()
        print("[17] 触控链：I2C 控制器 → FT6146 → GPIO1")
        print("  [17a] 复位后：中断线是空闲（高），没有待处理中断")

        check("PA31 没配好之前 ISR 是空的", 0,
              qt.readl(GPIO_BASE + GPIO_ISR))

        # 复位之后 FT6146 把线驱到高电平（reset exit 那一相）。这一读是
        # 在证明"脚是输入、电平为高"——要是 doer 那一位没清掉，下面那条
        # 下降沿永远锁不上，而现象只是"收不到触摸"。
        check("PA31 读回高电平（空闲）", TOUCH_BIT,
              qt.readl(GPIO_BASE + GPIO_DIR))

        data = ft6146_read(qt, 0x01, FT6146_READ_LEN)
        check("复位后 TD_STATUS 为 0", 0, data[FT6146_TD_STATUS])

        print("  [17b] 注入一次按下：下降沿被锁存")
        # 先证明"注入前没有别的外部中断挂着"：ICSR.ISRPENDING 对任何外部
        # 向量都置位，不看具体是 84。少了这一条，GPIO1→NVIC 断掉但别的线
        # 恰好挂着时，下面那条会假绿。
        check("注入前 NVIC 没有外部中断挂起", 0,
              qt.readl(NVIC_ICSR) & ICSR_ISRPENDING)
        qmp.touch(x=120, y=200, down=True)
        check("ISR 锁存 PA31", TOUCH_BIT, qt.readl(GPIO_BASE + GPIO_ISR))

        # 到这里 GPIO 该把自己的 IRQ 线拉起来了，NVIC 那一头应当挂起。qtest
        # 跑的是 -accel qtest（accel/dummy-cpus.c 的假 vCPU），一条 guest 指令
        # 都不执行，所以"CPU 有没有取异常"看不到 —— 但它前面那一步看得到：
        # NVIC 收到 GPIO 的输出线后无条件置 pending（do_armv7m_nvic_set_pending
        # 里外部中断直接走到 vec->pending = 1），而"有没有挂起"能读出来。
        #
        # 这一条补的是真空缺：机器里 sysbus_connect_irq 断掉、GPIO 的
        # qemu_set_irq 不驱动，[17a]~[17f] 全部照样绿 —— 它们读的都是 GPIO
        # 自己的 ISR/DIR 和 FT6146 的 DBR，跟输出线无关。
        check("GPIO 的中断线到了 NVIC（有外部中断挂起）", ICSR_ISRPENDING,
              qt.readl(NVIC_ICSR) & ICSR_ISRPENDING)

        print("  [17c] 固件清中断（W1C）；主机还没读，线还低着")
        qt.writel(GPIO_BASE + GPIO_ISR, TOUCH_BIT)
        check("写 1 之后 ISR 清零", 0, qt.readl(GPIO_BASE + GPIO_ISR))

        # 这一格钉的是"中断线一直低到主机把数据取走"。主机还没读，线就是
        # 低的，此时再报一次不构成新的下降沿——ISR 必须还是 0。要是在主机
        # 取走之前就把线松开，这里会多出一次中断，现象是触摸事件重复上报。
        qmp.touch(x=300)
        check("主机没读走之前再报，ISR 仍是 0", 0,
              qt.readl(GPIO_BASE + GPIO_ISR))

        print("  [17d] 主机读走状态：线松开，且读到的就是最新坐标")
        # 写指针那段的 STOP 不能松线：数据还在寄存器里，主机一个字都还没读。
        # 这条钉的是"读没读过状态"这个标志的作用域——它得属于一次传输，
        # 上一次读留下的残留不能在这次写传输的收尾上被求值，否则每个
        # read_regs() 都会在读之前先把线放开。
        data = ft6146_read(qt, 0x01, FT6146_READ_LEN,
                           mid_check=lambda: check(
                               "写指针的 STOP 不松线", 0,
                               qt.readl(GPIO_BASE + GPIO_DIR)))
        check("TD_STATUS 报 1 个触点", 1, data[FT6146_TD_STATUS])
        check("X = 300（最新那一次）", 300, ((data[2] & 0x0f) << 8) | data[3])
        check("Y = 200", 200, ((data[4] & 0x0f) << 8) | data[5])
        check("event 位是 CTP_DOWN(0)", 0, data[2] >> 6)

        print("  [17e] 线松开之后，下一次触摸又是新的一条下降沿")
        qmp.touch(y=400)
        check("ISR 再次锁存 PA31", TOUCH_BIT, qt.readl(GPIO_BASE + GPIO_ISR))

        qt.writel(GPIO_BASE + GPIO_ISR, TOUCH_BIT)
        data = ft6146_read(qt, 0x01, FT6146_READ_LEN)
        check("X = 300", 300, ((data[2] & 0x0f) << 8) | data[3])
        check("Y = 400", 400, ((data[4] & 0x0f) << 8) | data[5])

        print("  [17f] 抬起：TD_STATUS 归零")
        qt.writel(GPIO_BASE + GPIO_ISR, TOUCH_BIT)
        qmp.touch(down=False)
        check("ISR 又锁存一次", TOUCH_BIT, qt.readl(GPIO_BASE + GPIO_ISR))
        data = ft6146_read(qt, 0x01, FT6146_READ_LEN)
        check("TD_STATUS 回到 0", 0, data[FT6146_TD_STATUS])

        print("  [17g] 地址阶段：ACK 置 TE，NACK 置 BED 并清掉 TE")
        # SR 是 W1C，前面 ft6146_read() 的读写都留下了 TE。不清掉的话，
        # 下面那一读证明不了"这次 START 置了 TE"。
        qt.writel(I2C1_BASE + I2C_SR, I2C_SR_TE | I2C_SR_BED | I2C_SR_MSD)
        qt.writel(I2C1_BASE + I2C_DBR, (FT6146_ADDR << 1))
        qt.writel(I2C1_BASE + I2C_TCR, TCR_START)
        sr = qt.readl(I2C1_BASE + I2C_SR)
        check("有从机应答时 START 置 TE(bit6)", I2C_SR_TE, sr & I2C_SR_TE)
        check("有从机应答时不置 BED(bit10)", 0, sr & I2C_SR_BED)
        qt.writel(I2C1_BASE + I2C_TCR, TCR_STOP)

        # HAL 的 I2C_WaitOnFlagAndDetectError 先等 TE，只有 TE 还是 0 才进
        # 循环体查 BED/EBB。NACK 时留着 TE 的话，轮询带着"地址发出去了"的
        # 假象退出、顺手清掉 BED，再把数据字节发给一条没建立的总线，每次
        # 失败的 HAL 调用都要等满 5000 tick。lchspi 板的 AW32001 挂在 i2c2
        # 而模型里没有它，开机因此多花约 27 秒。
        #
        # 在空控制器上 NACK 只能证明"TE 本来就是 0"。先做一次 ACK 的 START
        # 把 TE 置上（STOP 不清它），再对没有从机的 0x50 START，才钉得住
        # 清残留 TE 这一半；FT6146 只应 0x38。
        qt.writel(I2C1_BASE + I2C_DBR, (FT6146_ADDR << 1))
        qt.writel(I2C1_BASE + I2C_TCR, TCR_START)
        qt.writel(I2C1_BASE + I2C_TCR, TCR_STOP)
        qt.writel(I2C1_BASE + I2C_DBR, 0x50 << 1)
        qt.writel(I2C1_BASE + I2C_TCR, TCR_START)
        sr = qt.readl(I2C1_BASE + I2C_SR)
        check("NACK 清掉上一次传输留下的 TE(bit6)", 0, sr & I2C_SR_TE)
        check("NACK 时 SR 置 BED(bit10)", I2C_SR_BED, sr & I2C_SR_BED)

        # i2c2 上没有任何从机，也就是固件遇到 AW32001 的那条路：复位后的
        # 第一次 START 同样只报 BED。
        qt.writel(I2C2_BASE + I2C_DBR, (FT6146_ADDR << 1))
        qt.writel(I2C2_BASE + I2C_TCR, TCR_START)
        sr = qt.readl(I2C2_BASE + I2C_SR)
        check("I2C2 上无人应答，SR 置 BED(bit10)", I2C_SR_BED,
              sr & I2C_SR_BED)
        check("无人应答时不置 TE(bit6)，HAL 才会落到错误检查上", 0,
              sr & I2C_SR_TE)

        print("  [13h] 面板对窗口可见：报了尺寸才注册，且是绝对坐标")
        # 前端是 opt-in 的：芯片报了 max-x/max-y 才注册 handler，因为没
        # 尺寸就没得缩放。而 SDL 那头看的是 handler 的 mask 里有没有 ABS，
        # 有就进绝对鼠标模式、不抓鼠标。两件事一起钉——少哪一件，现象都是
        # "窗口里点下去没反应"，和在真机上看不出区别。
        mice = qmp.mice()
        check("注册了一个指针设备", 1, len(mice))
        check("叫 touch panel，且报绝对坐标", 1,
              int(bool(mice) and mice[0]["name"] == "touch panel"
                  and mice[0]["absolute"]))

        print("  [13i] 一次窗口点击：按钮 → 两次 ABS → 按钮抬起")
        # 走的是窗口那条路（input-send-event → ui/input.c 的 handler →
        # touch_panel_ui_event），不是 qom-set。面板 390x450，UI 层满量程
        # 0x7FFF 映到 0..389 / 0..449，所以下面两个数是能算出来的。
        #
        # 从这里开始 ui_have_pos 还是假：前面几段都走 qom-set，只有窗口这条
        # 路才会置它。
        qt.writel(GPIO_BASE + GPIO_ISR, TOUCH_BIT)
        qmp.send([BTN_LEFT_DOWN])
        check("只按按钮、还没有过坐标：不报（没位置可报）", 0,
              qt.readl(GPIO_BASE + GPIO_ISR))

        # 坐标和 SDL 一样一次一个轴，各发一条。
        qmp.send([ABS_X(0x4000)])
        qmp.send([ABS_Y(0x7FFF)])
        check("坐标到了：锁存一条下降沿", TOUCH_BIT,
              qt.readl(GPIO_BASE + GPIO_ISR))
        data = ft6146_read(qt, 0x01, FT6146_READ_LEN)
        check("TD_STATUS 报 1 个触点", 1, data[FT6146_TD_STATUS])
        check("x：0x4000 映到 0..389 上 = 194", 194,
              ((data[2] & 0x0f) << 8) | data[3])
        check("y：满量程落在 max_y-1 = 449", 449,
              ((data[4] & 0x0f) << 8) | data[5])
        check("event 位是 CTP_DOWN(0)", 0, data[2] >> 6)

        qmp.send([BTN_LEFT_UP])
        data = ft6146_read(qt, 0x01, FT6146_READ_LEN)
        check("抬起：TD_STATUS 归零", 0, data[FT6146_TD_STATUS])

        # 再点一次，这次只发按钮、不发坐标——GTK 就是这样（gtk.c:1111 的
        # gd_button_event 只 queue_btn 再 sync，位置全指望指针移动）。有位置
        # 可用了，sync 那一下就得把这个按下补报出来，报在上一次的位置上。
        qt.writel(GPIO_BASE + GPIO_ISR, TOUCH_BIT)
        qmp.send([BTN_LEFT_DOWN])
        check("有位置了：光按按钮也报（sync 补报）", TOUCH_BIT,
              qt.readl(GPIO_BASE + GPIO_ISR))
        data = ft6146_read(qt, 0x01, FT6146_READ_LEN)
        check("报的就是上一次那个位置 x = 194", 194,
              ((data[2] & 0x0f) << 8) | data[3])
        qmp.send([BTN_LEFT_UP])

        print("  [13j] 没报尺寸的芯片不认领鼠标（opt-in 的那一半）")
        # [13h] 用的是默认尺寸，所以它钉的是"默认非零 → 注册"；把
        # touch-panel.c 里那个 `if (tp->max_x && tp->max_y)` 删掉它照样全过。
        # 这一格换个尺寸另起一个会话，两个方向都钉。
        check("max-x=0：没有指针设备", 0,
              len(mice_with_geometry("max-x=0,max-y=0")))
        check("240x240：照样注册一个", 1,
              len(mice_with_geometry("max-x=240,max-y=240")))

        for line in RESULTS:
            print(line)

        if FAILED == 0:
            print("  触控链全部通过。")
            return 0
        print("  有 %d 项失败。" % FAILED)
        return 1
    finally:
        # qtest 没有 quit 命令，停机要从 QMP 说。关掉 stdin 也一样能收尾，
        # 但那要让 QEMU 自己发现 EOF，不如直接下令干净。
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
            print("  QEMU 退出码 %s，stderr 末尾：" % proc.returncode)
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
