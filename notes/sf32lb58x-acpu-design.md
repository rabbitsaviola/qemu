# SF32LB58x ACPU 设计

## 目标

58x 板级默认配置 `CONFIG_DRV_EPIC_NEW_API_DUAL_CORE_HCPU=y`：EPIC render
list 由 HCPU 通过 IPC 交给 ACPU 执行，HCPU 只等回执。machine 目前只有
HCPU，所以 `acpu_run_task()` 在 `acpu_ctrl.c:143` 超时断言，watch 停在
`Trans-anim setup done`。

这一步的目标是让**未改源码的板级固件**在 `sf32lb58x` machine 上跑通：
ACPU 真正启动、收到 IPC 任务、执行 EPIC render list 并回执，watch 到达
`Trans-anim finish`。

单核（`CONFIG_DRV_EPIC_NEW_API_SINGLE_CORE=y`）只是排查手段，不作为验收
口径。

## 固件分支与它逼出来的模型

`drv_epic_rl_mng.c:468` → `acpu_run_task()` → `ipc_queue_write()` →
mailbox `ITR` → ACPU 侧 mailbox 中断 → ACPU 执行 render list。

HCPU 侧入口 `acpu_init()`（`INIT_PRE_APP_EXPORT`）先建 IPC 队列，再
`acpu_power_on()`：

```c
HAL_RCC_ResetACPU();          /* RSTR2.ACPU = 1  */
HAL_RCC_EnableModule(RCC_MOD_ACPU);
HAL_RCC_ReleaseACPU();        /* 58x 无参数：只清 RSTR2.ACPU */
```

`acpu_run_task()` 写队列后在 `rt_sem_take(sem, 1000)` 上等回执；回执由
`queue_rx_ind()` 从 ACPU→HCPU 队列读出（`p_msg->is_rsp`），释放同一个
信号量。因此 ACPU 必须真的运行并回消息，不能靠 machine 伪造回执。

## 地址与中断

| 项 | 值 | 来源 |
|---|---|---|
| ACPU 代码/向量表 | `0x20200000`（HPSYS_RAM6_BASE） | `mem_map.h:374` |
| ACPU 可用 RAM | RAM6–RAM9，共 512 KB，`0x20200000`–`0x20280000` | `mem_map.h:20200000..` |
| HPSYS RAM（HCPU） | `0x20000000`，2 MB（RAM0–RAM5）已建模 | machine |
| ACPU 固件 flash 落点 | `0x18F60000`（板级 ImgBurnList），由 bootloader 拷到 RAM6 | `ImgBurnList.ini` |
| `acpu.bin` 头 | 裸向量表：SP=`0x20209448`，Reset=`0x20207179` | `xxd acpu.bin` |
| ELF 入口 | `0x2020de1f`（`entry`），`Reset_Handler=0x20207178` | `acpu.elf` |
| HCPU↔ACPU 队列 | `0x2007F800` / `0x2007FA00`，各 512 B | `mem_map.h:81-87` |
| mailbox | MAILBOX1 `0x40002000`，通道 C3=H2A、C4=A2H | `register.h:723-733` |
| ACPU2HCPU_IRQn | 78（HCPU 侧） | `register.h:118` |
| HCPU2ACPU_IRQn | 78（ACPU 侧） | `register.h:119` |
| EPIC_IRQn | 62（ACPU 侧同样用它等 render list 完成） | `drv_epic_rl_ll.c:89,484` |
| `__NVIC_PRIO_BITS` | 3 | `register.h:285` |

ACPU 的 RT-Thread tick 用 SysTick：`BSP_PM_FREQ_SCALING` 未开，走
`HAL_SYSTICK_Config(HAL_RCC_GetHCLKFreq()/RT_TICK_PER_SECOND)` +
`SYSTICK_CLKSOURCE_HCLK`（processor clock），所以第二颗 M33 的 `cpuclk`
接同一个 `sysclk`；`refclk` 是否接按 HCPU 的做法保留，由固件自己选。

## 模型设计

**D1 真跑第二颗核。** 新增第二个 `TYPE_ARMV7M` 容器：`num-irq`、
`num-prio-bits=3`、`cpu-type=cortex-m33`、`init-svtor=init-nsvtor=0x20200000`、
`cpuclk=sysclk`。两个容器的 NVIC/PPB 各自独立，外设 MMIO 与 RAM 共用同一份
地址空间。不新增 “假的 ACPU” 或半主机桩。

`memory` 不能直接指 sysmem：一个 MemoryRegion 只能属于一个 container，第二个
ARMv7M 接管它会触发 `subregion->container` 断言。ACPU 改用 sysmem 的
`memory_region_init_alias()`。每颗核还要自己的 DWT，HAL 的延时循环才转。
machine 的 `default_cpus` 和 `max_cpus` 都设成 2：TCG 按 `smp.max_cpus` 分配
per-CPU context 表，只改 `max_cpus` 时第二颗核起线程会断言；`min_cpus` 也设 2，
这样 `-smp 1` 会直接报错而不是走到断言。

**D2 ACPU 镜像装载。** machine 补 RAM6–RAM9（512 KB，`0x20200000`）。
验收命令用 `-device loader,file=<build>/acpu/output/acpu.bin,addr=0x20200000`
把镜像放进 RAM6，等价于真实 bootloader 从 flash `0x18F60000` 拷贝这一步。
这是与真实启动路径的已知偏差，和 52x 用 `-device loader` 装 flash2 图片
是同一类简化；不把 bootloader 一起建模。

**D3 复位保持/释放。** 第二颗核创建后保持 halted，直到 HPSYS_RCC 的
`RSTR2.ACPU`（bit 31）被清零。机制是 regbank 的通用写通知：
`sifli_regbank_set_write_notify()` 由 machine 在 HPSYS_RCC 的 bank 上注册，
`HAL_RCC_ResetACPU()` 置位时保持 halted，`HAL_RCC_ReleaseACPU()` 清零时
`cpu_reset()` 并从 `0x20200000` 取向量后放开运行；`sf32lb58x-periph.c` 的
寄存器表本身不用改。两个边沿都复位；
复位和 halted 变更通过 `async_run_on_cpu()` 投到 ACPU 自己的线程——MTTCG 下
写这个 MMIO 的是 HCPU 线程，直接改另一颗核的状态不是线程安全的。用寄存器
写入而不是 `-global` 开关，是因为固件自己决定何时上电。ACPU 还要调一次
`armv7m_load_kernel(..., NULL, ...)`：它同时负责注册 M-profile CPU 的系统
复位处理器，不传内核时只注册这一项。

**D4 mailbox。** 新增 `sifli-mailbox`（MAILBOX1 布局：4 通道 ×
{IER,ITR,ICR,ISR,MISR,EXR}，`register.h:723-733`）。语义：

- `ITR` 写入把对应通道 ISR 置位（发送方）；
- `ICR` 写 1 清 ISR；
- `MISR = ISR & IER`；
- 通道方向固定：C3 只由 HCPU 触发、ACPU 接收，C4 反之，所以共享寄存器
  文件不会混淆两边的 ISR。

两个独立 IRQ 输出：

- `hcpu_irq` = C4 的 `ISR & IER` → HCPU NVIC 78（`A2H_MAILBOX`）；
- `acpu_irq` = C3 的 `ISR & IER` → ACPU NVIC 78（`H2A_MAILBOX`）。

MAILBOX2（`0x50002000`，LCPU）不在本任务内；先只映射 MAILBOX1，LCPU 相关
通道（C1/C2）存寄存器不产生行为，并在注释里写明。

**D5 中断分叉。** ACPU 的 render-list 等待由 `EPIC_IRQn` 唤醒，同一个 EPIC
设备的 IRQ 要同时进 HCPU 和 ACPU 的 NVIC。本树的 QEMU 没有
`qemu_irq_split()`，所以 EPIC 加第二个 `qemu_irq` 输出，machine 把它接到
ACPU 的 IRQ 62。LCD 面板帧完成的路径仍在 HCPU，不改。

同样的分叉要加到 EZIP：带 co-engine 的 render list 在 EPIC 完成回调里看到
`coeng_state` 非零就返回，收尾和 `epic_sema` 的释放由 EZIP 的完成中断完成
（`EPIC_EzipCpltCallback`，`bf0_hal_epic.c:6138`）。EZIP 原来只有接 HCPU 的
一路输出，双核运行时会停在 `wait_hw_done()`；现在第二个输出接 ACPU 的
IRQ 89。

**D6 其他外设。** ACPU 镜像的 rtconfig 里还有 UART4 console、LPTIM2
hwtimer、DMA、GPIO、SPI flash、AES。它们和 HCPU 共用同一份模型：
未实现的外设按 machine 的 `ignore_memory_transaction_failures` 读回 0；
如果 ACPU 在某个 ready 位上死等，就先按现象补最小行为，不预先把所有外设
都建模。UART4 两个核共用，串口日志会交错，验收脚本不依赖 ACPU 的日志
文本。

## 验收

构建（板级默认配置，不改 proj.conf）：

```bash
cd ~/code/sifli-sdk && source ./export.sh
cd example/multimedia/lvgl/watch/project
scons --board=sf32lb58-lcd_n16r32n1_qspi_hcpu -j8
```

运行（ACPU 镜像来自同一次构建）：

```bash
B=~/code/sifli-sdk/example/multimedia/lvgl/watch/project/build_sf32lb58-lcd_n16r32n1_qspi_hcpu
~/build-sifli/qemu-system-arm -M "sf32lb58x,ezip-tool=$E" \
  -device sifli-lcd-panel -display none -serial file:/tmp/w58.log \
  -monitor unix:/tmp/w58.sock,server=on,wait=off \
  -device loader,file=$B/acpu/output/acpu.bin,addr=0x20200000 \
  -kernel $B/output/main.bin
```

判据：

- 串口出现 `Trans-anim finish`，且没有 `Assertion failed` / `acpu assert` /
  `fatal error`；
- screendump 390×450（527415 字节），非黑像素数量级与 52x 参考一致，
  采样点颜色与同一系列的参考图一致（`[19]` 对 52x/57x/58x 用同一组
  390×450 采样点；58x 的截图与单核构建逐像素一致）；
- 故意把 `ITR` 置位或 IRQ 分叉关掉时检查必须挂（mutation）。

## 未决问题与证伪

1. **ACPU BSP 初始化是否会卡在未建模外设。** 若 ACPU 串口没有任何输出、
   IPC 仍超时：用 `-d guest_errors` 和 QEMU 的未实现设备日志定位第一个
   读回 0 的 ready 位；证伪方法是先只补该寄存器，看 ACPU 是否继续推进。
2. **ACPU 是否只写 EPIC、不写 LCDC。** 若出现 LCDC 寄存器访问，说明帧
   完成路径也要分叉；证伪：在 LCDC 模型里记录访问方 CPU。
3. **两个 M33 共用 sysmem 时的 MPU/缓存语义。** QEMU 不做一致性维护，
   固件里的 cache clean/invalidate 是 no-op；若 ACPU 看不到 HCPU 写的
   队列内容，说明两边地址映射不一致（而不是缓存问题），用 qtest 在
   `0x2007F800` 写入后从 ACPU 侧读取确认。
4. **mailbox 的 ISR/ITR 语义。** 如果 HCPU 收不到回执但 ACPU 侧 MISR
   已置位，先怀疑 IRQ 接到错误核或 IER 方向；证伪：在 `ITR` 写入处
   打印通道与目标核，和两边的 `MISR` 对照。
5. **ACPU 镜像装载地址。** `-device loader` 写 RAM6 成功是最低门槛；
   若 loader 报 “not RAM”，说明 RAM6–RAM9 没映射或和 LCPU RAM 重叠。

## 状态

- 2026-12-07：设计与实现完成。qtest `[19f]`/`[19g]`/`[19h]` 覆盖 RAM6-9、
  mailbox 的方向与掩码、EZIP 的两条中断线；verify `[8c]` 用 TCG 让 HCPU 写
  `RSTR2.ACPU` 释放第二颗核，ACPU 自己从 RAM6 取向量，响应 EPIC 的 IRQ 62、
  EZIP 的 IRQ 89 和 mailbox 的 C3→IRQ 78，再用 C4 回执到 HCPU 的 IRQ 78。
- 默认双核 watch 已经端到端跑通：板级 `CONFIG_DRV_EPIC_NEW_API_DUAL_CORE_HCPU=y`
  构建出的 `main.bin` 配同一次构建的 `acpu.bin`，串口出现 `Trans-anim finish`，
  390×450 截图与单核 58x 逐像素一致。
- 默认双核固件复现（修复前）：`Trans-anim setup done` 后
  `Assertion failed at function:acpu_run_task, line number:143`；串口另有
  `[I/FAL] The FAL MTD NOR device (acpu) created successfully`。定位结果是
  带 EZIP 图层的 render list 在 EPIC 回调里提前返回后，等不到只接到 HCPU 的
  EZIP 完成中断。
