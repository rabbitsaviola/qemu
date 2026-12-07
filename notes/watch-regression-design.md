# watch 整机回归设计（52x / 56x / 57x / 58x）

## 目标

`example/multimedia/lvgl/watch`（LVGL v8）是唯一能一次覆盖 freetype 字体、
EZIP 调色板、EPIC 图层变换与缩放、LCDC 帧路径和触控的整机回归。目标是让
同一份**未改源码**的 watch 固件在四台 machine 上都启动到主菜单、跑完转场
动画，并把它做成 `notes/verify-sifli.sh` 的一个检查项。

板子按用户 2026-12-06 的指定，四个系列都用 LCD 板：

| 系列 | 板子（scons --board=..._hcpu） | 构建目录 |
|---|---|---|
| 52x | `sf32lb52-lcd_n16r8` | `build_sf32lb52-lcd_n16r8_hcpu` |
| 56x | `sf32lb56-lcd_n16r12n1` | `build_sf32lb56-lcd_n16r12n1_hcpu` |
| 57x | `sf32lb57-dpi-hdk_n16r8_qspi` | `build_sf32lb57-dpi-hdk_n16r8_qspi_hcpu` |
| 58x | `sf32lb58-lcd_n16r32n1_qspi` | `build_sf32lb58-lcd_n16r32n1_qspi_hcpu` |

52x/57x/58x 是 QSPI CO5300（390×450），要 `-device sifli-lcd-panel`；56x 是
1024×600 的 HTM_H070A20 RGB 屏，走 ramless（`BSP_USING_RAMLESS_LCD`），
**不要**挂 QSPI 面板设备，screendump 是 1024×600。

## 构建

```bash
cd ~/code/sifli-sdk && source ./export.sh
cd example/multimedia/lvgl/watch/project
scons --board=sf32lb52-lcd_n16r8_hcpu -j8
scons --board=sf32lb56-lcd_n16r12n1_hcpu -j8
scons --board=sf32lb57-dpi-hdk_n16r8_qspi_hcpu -j8
scons --board=sf32lb58-lcd_n16r32n1_qspi_hcpu -j8
```

2026-12-07 时四个构建目录都已存在；重新构建一次再验，别用旧产物。QEMU 只认
`$HOME/build-sifli`，不要用仓库里的 `build/` 或 `dist/bin/`。

## 运行命令

公共部分：`E=$HOME/code/sifli-sdk/tools/png2ezip/ezip_linux`，`-display none`，
`-serial file:...`，`-monitor unix:...,server=on,wait=off`。

### 52x（当前唯一通过）

```bash
B=~/code/sifli-sdk/example/multimedia/lvgl/watch/project/build_sf32lb52-lcd_n16r8_hcpu
~/build-sifli/qemu-system-arm \
  -M "sf32lb52x,flash-base=0x12020000,flash-size=0x700000,psram-size=0x800000,ezip-tool=$E" \
  -device sifli-lcd-panel -display none \
  -serial file:/tmp/w52.log -monitor unix:/tmp/w52.sock,server=on,wait=off \
  -device loader,file=$B/output/main.hcpu_flash2_img.bin,addr=0x12320000 \
  -device loader,file=$B/output/main.hcpu_flash2_font.bin,addr=0x12420000 \
  -kernel $B/output/main.app.bin
```

判据：串口出现 `Trans-anim finish`；screendump 390×450，行距 1172（4 字节对齐），
本次实测 527415 字节、非黑像素 64866。`build-and-verify.md` §⑦ 记的是 64867，
差的一个像素来自转场结束的抓图时机，**不要把非黑像素数当硬指标**。

### 56x / 57x / 58x

```bash
# 56x：板级 ptab 是 PSRAM1 8 MB + PSRAM2 4 MB（0x60800000），machine 默认只有
# 8 MB，不放大到 12 MB 时 .RW_PSRAM2 没有落点。屏幕走 ramless，不挂面板设备。
-M "sf32lb56x,psram-size=0xc00000,ezip-tool=$E" \
  -kernel .../build_sf32lb56-lcd_n16r12n1_hcpu/output/main.bin

-M "sf32lb57x,ezip-tool=$E" -device sifli-lcd-panel \
  -kernel .../build_sf32lb57-dpi-hdk_n16r8_qspi_hcpu/main.elf

-M "sf32lb58x,ezip-tool=$E" -device sifli-lcd-panel \
  -kernel .../build_sf32lb58-lcd_n16r32n1_qspi_hcpu/main.elf
```

56x 用 `main.elf` 或 `output/main.bin` 结果相同（两种都试过）。

## 现状：只有 52x 通过

### 56x

停在字体初始化，串口：

```
lvsf_font_load: faces 1 ft_cache_size 300000
Error in FT_Init_FreeType: -1
Assertion failed at function:lvsf_font_load, line number:357 ,(0)
```

证据：

- 从 monitor 读回的 `app_ft_memheap`（0x2005279c）：pool `0x60258000`、
  `pool_size=400000`（0x61a80）、`available_size=399928`（0x61a38），只用了
  72 字节——正好是 `FT_MemoryRec`。所以不是简单的堆耗尽。
- `app_ft_cache` 在 `0x60258000`，属于 `.RW_PSRAM1`（0x60000000，0x3dda60）；
  `.RW_PSRAM2` 在 0x60800000（0x258000），`psram-size=0xc00000` 已覆盖。
- 按正确的 1024×600、不挂面板设备重跑，仍在同一处失败；screendump 是
  1843216 字节（1024×600，行距 3072），失败发生在第一次画帧之前。
- 用 qtest 在 `0x60800000` 和 `0x60258000` 读写都正常，映射不是问题。

未证实的假设：字体加载之前，ramless/LCD framebuffer 的写路径把 FT cache 或
memheap 写坏了，导致 `FT_LibraryRec` 的分配失败/读到垃圾。下一步用 gdb 在
`rt_memheap_alloc` 上打印最后一次请求的 size，或在 LCD 初始化后重读 memheap
的自由链表，确认是否被踩。**先找根因，不要在字体代码里绕。**

### 57x

能启动、认屏，卡在第一次 flush：

```
Found lcd co5300 id:331100h
Trans-anim setup done.
Assertion failed at function:partial_done_cb, line number:333 ,(RT_EOK == err)
```

`partial_done_cb` 在 `middleware/lvgl/lv_drivers/lv_lcd.c:333`，等的是
`rt_sem_take(&lcd_sema, LCD_FLUSH_EXP_MS)`；信号量由 `lcd_flush_done` 释放，
而它作为 `drv_lcd_fb_write_send()` 的完成回调，依赖
`rtos/rtthread/bsp/sifli/drivers/drv_lcd_fb.c` 里的事件/DMA 链：
`EVENT_WRITE_DONE` → `write_fb_async()` → `write_fb_cb_done_send()` →
`fb_flush_start()`。模型现在会画 EPIC 图层，但没有把这条 LCDC/QSPI
帧完成事件交回去。

### 58x

同样到 `Trans-anim setup done`，然后：

```
[109843] I/drv.lcd lcd_task: Found lcd co5300 id:331100h
[113349] I/APP.SCHE app_watc: Trans-anim setup done.
Assertion failed at function:acpu_run_task, line number:143 ,(RT_EOK == err)
```

板级配置选了 `CONFIG_DRV_EPIC_NEW_API_DUAL_CORE_HCPU`（见构建目录
`rtconfig.h`），`drv_epic_rl_mng.c` 把 EPIC render list 通过
`ipc_queue_write()` 发给 ACPU，再 `rt_sem_take(sem, 1000)` 等回执；
`acpu_ctrl.c:143` 的超时断言就是这么来的。machine 只跑 HCPU，没有 ACPU 核，
也没有 IPC/mailbox。另外注意 58x 认屏用了约 110 秒，默认 180 秒超时只是勉强
够用；ACPU 超时可能在重试。

## 设计取舍

**D1（57x/56x）LCD framebuffer 完成路径**：应该按硬件建模——LCDC 的
frame-done/EOF、EXTDMA（56x 还有 PTC1 ramless）——让
`drv_lcd_fb_write_send()` 现有代码自己走完，而不是在 machine 里伪造事件。
52x 已经能在这条链上完成 flush，先对照它的 LCDC/面板路径把完成事件放在哪
一步。57x 走 QSPI 屏，帧入口仍是 `COMMAND.START`，但它的接口寄存器偏移被
variant 表搬过家，要确认 flush 走的是哪一条。**证伪**：在 57x 上让一次
flush 的 `EVENT_WRITE_DONE` 事件到达，串口应越过 `partial_done_cb`；如果
仍然超时，说明等的是另一路中断。

**D2（56x）ramless 写路径**：复用它已有的 PTC1 + EXTDMA 模型（§9.6），先
确认 FT 堆被踩的根因。**证伪**：把 LCD framebuffer 关闭或把 FT cache 临时
挪到 SRAM 后 watch 能过字体初始化，说明是写路径踩内存；如果仍然 `-1`，要
回到 freetype 分配器本身。

**D3（58x）ACPU 还是单核**：SDK 支持
`CONFIG_DRV_EPIC_NEW_API_SINGLE_CORE`。两条路：

- 单核：改板级配置重编，最快能让 watch UI 跑起来，但不是板子的默认固件，
  验收口径要说明；
- ACPU：给 machine 加第二颗 Cortex-M33、共享内存和 mailbox/IPC，工作量大，
  应该独立设计，不能和 watch 回归混在一笔。

建议先按用户意见定，默认先走单核只为把 UI 路径打通，ACPU 另立设计文档。

**D4（验证项）**：四系列都能过之后再在 `verify-sifli.sh` 加 `[19]`，用
`SIFLI_WATCH52_FW` / `...56...` / `...57...` / `...58...` 覆盖固件路径，缺
固件 `[SKIP]`。断言：串口 marker、无 assert/panic、screendump 尺寸与非黑
像素下限、若干采样点颜色（从 52x 参考图取），并且故意改坏一处模型时检查
必须挂。**在四系列绿之前不要提交只覆盖 52x 的检查。**

## 新会话怎么开始

1. 读这份文档、`AGENTS.md`、`notes/build-and-verify.md` §⑦、
   `notes/peripherals.md` §9（LCDC/EPIC）和 §12（跨系列差异）。
2. 重建四份固件，先复现 52x 通过和另外三条失败，确认环境一致。
3. 从 57x 入手：找 52x 在 `drv_lcd_fb_write_send()` 这条链上已经 modeled
   的完成点，补 57x 的 LCDC/QSPI 帧完成，再用一次 mutation（把完成事件去掉）
   确认检查会挂。
4. 再做 56x 的堆被踩根因；最后按用户决定处理 58x 的单核/ACPU。
5. 四系列都过后，把 `[19]` 加进 `verify-sifli.sh`，更新
   `notes/build-and-verify.md` 的项数和命令表，跑完整套 verify。

## 不要做的事

- 不要为了“有检查”提交一个 56x/57x/58x 全 SKIP 或全红的 `[19]`。
- 不要改 SDK 源码；需要改 Kconfig/板级配置时先让用户拍板，并在文档里写明
  这是配置偏离还是模型缺口。
- 不要用仓库里的 `build/`、`dist/bin/` 验证，也不要拿 `qemu_cortex_m33` 桩
  当验收。
- 不要把 64866/64867 这类非黑像素数写成硬断言；转场结束的抓图时机差一个
  像素。用尺寸、marker 和稳定的采样点。
