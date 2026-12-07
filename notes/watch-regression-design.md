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

### 52x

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

# 58x 默认（双核）固件要把同一次构建的 ACPU 镜像装到 RAM6；不装的话
# ACPU 从空 RAM 取向量。细节见 notes/sf32lb58x-acpu-design.md。
-M "sf32lb58x,ezip-tool=$E" -device sifli-lcd-panel \
  -device loader,file=.../build_sf32lb58-lcd_n16r32n1_qspi_hcpu/acpu/output/acpu.bin,addr=0x20200000 \
  -kernel .../build_sf32lb58-lcd_n16r32n1_qspi_hcpu/output/main.bin
```

56x 用 `main.elf` 或 `output/main.bin` 结果相同（两种都试过）。

## 现状（2026-12-07）：四系列到 `Trans-anim finish`

### 52x

通过。screendump 390×450（527415 字节），非黑像素 6.4 万～6.6 万，随抓图
时机浮动。

### 56x

两处根因，都是模型缺口：

1. `FT_Init_FreeType` 返回 -1。SDK 预编译的 `libTiny_font_gcc.a` 在
   `FT_Init_FreeType` 入口读 `0x4000b000+4`（HPSYS_CFG.IDR）和
   `0x5000b000+4`，用 `0xfff00000` 掩码比较 `0xc2000000`，不符就返回
   -1。56x 的 IDR 复位值原先只有 `0x00000707`，SID（bits 31:24）是 0；
   改成和 52x/57x/58x 一样的 `0xc2000707` 后字体初始化通过。
2. 之后卡在 `partial_done_cb`。56x 的 1024 宽 DPI_AUX 模式占着 EXTDMA，
   `drv_lcd_fb.c` 在 `LCD_HOR_RES_MAX`(1024) > `LCDC_DPI_MAX_WIDTH`(512)
   时把 `use_extdma` 清 0，整屏连续 flush 因此走 AES bypass 拷贝
   （`drv_aes_copy_async`），完成回调依赖 AES_IRQn（67）。56x machine
   之前没有 AES 设备，拷贝永不完成。补 `TYPE_SIFLI_AES`（base
   `0x4000d000`，IRQ 67）后过转场。

验收：串口到 `Trans-anim finish`；screendump 1024×600、1843216 字节，
非黑像素约 25 万；不挂面板设备（ramless DPI）。

### 57x

根因不是 LCDC EOF，而是 flush 的 AES 拷贝没完成（57x 没有 EXTDMA，
`drv_lcd_fb.c` 同样走 AES bypass）。补 `sifli-aes` 模型后过
`partial_done_cb` 并到 `Trans-anim finish`。screendump 390×450，与 52x
参考图逐像素差不超过 RGB444 量化容差。

### 58x

单核（`CONFIG_DRV_EPIC_NEW_API_SINGLE_CORE=y` 的临时构建）通过：串口到
`Trans-anim finish`，screendump 390×450，布局与 52x 一致、颜色差在
RGB444 量化范围内。

模型侧三处缺口：

1. EXTDMA 只当压缩引擎建模不够：`drv_lcd_fb.c` 还用它做普通 memcpy
   （`EXT_DMA_START_ASYNC`），完成靠 EXTDMA 中断（77），ramless 设备需要
   第二条 IRQ 线和 `CNDTR` 归零。
2. LVGL framebuffer 是压缩的：`CMPRSR` 给宽度/组数，`CMPRNDTR` 计 32 位
   字；每行 390 像素压成 588 字节（RGB444，4 像素 6 字节）。LCDC 侧
   `LAYER0_DECOMP` 打开时按同一格式解压。
3. 58x 的 EPIC 没有 `COENG_CFG`：每层用 `CFG.EZIP_EN`（bit 31）声明自己
   由 EZIP 供像素，MISC_CFG.EZIP_SEL 选解码器。模型原先只认 52x/56x/57x
   的全局 `COENG_CFG`，把 EZIP 压缩流当 ARGB8888 读，图标区和文字区因此
   是噪声。

板级默认的 `DUAL_CORE_HCPU` 构建已经端到端跑通：RAM6–9、`RSTR2.ACPU`
释放、MAILBOX1、EPIC 和 EZIP 的中断分叉都在 `sf32lb58x` machine 里，模块
检查 qtest `[19f]`/`[19g]`/`[19h]` 与 verify `[8c]` 通过；默认双核 watch
到 `Trans-anim finish`，截图与单核 58x 逐像素一致。这里补掉的最后一个缺口
是 EZIP 的完成中断只接到 HCPU：带 co-engine 的 render list 在 EPIC 回调里
提前返回后，ACPU 等不到那个中断。四系列现在都由 `verify-sifli.sh` 的
`[19]` 自动跑，设计见 `notes/sf32lb58x-acpu-design.md`。

## 设计取舍与结果

**D1（57x/56x）LCD framebuffer 完成路径**：按硬件建模拷贝引擎和它的完成
中断，不在 machine 里伪造 `EVENT_WRITE_DONE`。结果：57x 的 flush 不走
LCDC EOF，而是 `drv_lcd_fb.c` 的 AES bypass 拷贝；56x 的整屏 flush 同样
走 AES（EXTDMA 分支没编进该 build）。两系列都靠 `sifli-aes` 的 DONE
中断越过 `partial_done_cb`。56x 的 ramless PTC/DPI 仍是画帧路径，没有
被绕过。

**D2（56x）ramless 写路径**：`FT_Init_FreeType: -1` 与堆/写路径无关，是
预编译字体库读 HPSYS_CFG.IDR 的 SID 位；修正 IDR 复位值即可。字体通过后
才暴露出第二个缺口（AES 拷贝），见 D1。原先“写路径踩 FT 堆”的假设被
证伪。

**D3（58x）ACPU**：单核构建先打通 UI 路径，验收回到板级默认的
`DUAL_CORE_HCPU` 构建。ACPU 的第二颗 M33、RAM6–9、Mailbox/IPC 以及 EPIC
和 EZIP 的中断分叉已按 `notes/sf32lb58x-acpu-design.md` 建模；默认双核
watch 已到 `Trans-anim finish`。EZIP 的分叉是 bring-up 最后发现的缺口：
它的完成回调负责释放 ACPU 的渲染信号量，线只到 HCPU 时会在
`wait_hw_done()` 里挂死。

**D4（验证项）**：`verify-sifli.sh` 的 `[19]` 是四系列的自动入口。四个固件
路径用 `SIFLI_WATCH52_FW` / `...56...` / `...57...` / `...58...` 覆盖，缺
哪份就只 SKIP 哪个系列。断言：串口 `Trans-anim finish`、无 assert/panic、
screendump 尺寸与非黑像素下限、若干实心区域的精确颜色；抓图在 marker 后
1 秒，转场已经结束。52x/57x/58x 的 390×450 采样点相同，56x 的 ramless 屏
单独取。58x 使用默认双核固件，同时需要 `acpu/output/acpu.bin`。

**D5（自动化补齐）**：bring-up 发现的每条模型缺口都在 qtest 或 verify 里有
独立检查，不依赖手表截图的肉眼判断：56x IDR 的 SID 在 qtest `[19d]`；56x
的 LCDC variant 与解压路径在 verify `[8b]`（56x/58x 两个 machine 都跑）；
AES bypass 的完成与 W1C 在 qtest `[19c]`（56x）/ `[57-6]`（57x），56x 真实
flush 另由 `[12]` 端到端覆盖；EXTDMA 的压缩拷贝、普通 memcpy 和中断在
qtest `[19b]`（56x）与 `[19e]`（58x 的映射和 IRQ 接线）；58x 每层
`CFG.EZIP_EN` 在 qtest `[18b]`（无帧时该层必须跳过，不能回退去读 SRC）；
ACPU 的 RAM6–9 与 mailbox 方向/掩码在 qtest `[19f]`/`[19g]`，EZIP 的
两条中断线在 `[19h]`；第二颗核起跑、EPIC IRQ 62、EZIP IRQ 89 和 mailbox
IRQ 78 进它的 NVIC 在 verify `[8c]`。这些检查都做过变异验证。`[19]` 已
加入 `verify-sifli.sh`，2026-12-07 用四份板级默认固件连跑两次都通过；
它本身也做过变异：去掉 EZIP 的 ACPU 输出时 58x 不再出现 marker，把 LCDC
解压的 R/B 对调时 58x 的红色采样点变成蓝色。56x 的采样点不经过
`LAYER0_DECOMP`（该系列 watch 走 ramless RGB565），解压通道由 `[8b]` 的
合成帧覆盖。

## 新会话怎么开始

1. 读这份文档、`AGENTS.md`、`notes/build-and-verify.md` §⑦、
   `notes/peripherals.md` §9（LCDC/EPIC）和 §12（跨系列差异）。
2. 重建四份固件，用本文的命令复现 52x/56x/57x 和 58x 默认双核通过。
3. 跑 `verify-sifli.sh` 的 `[19]`；改模型时做一次 mutation（比如去掉
   mailbox ITR 的 ISR 置位或 EZIP 的 ACPU 输出）确认检查会挂。

## 不要做的事

- 不要为了“有检查”提交一个 56x/57x/58x 全 SKIP 或全红的 `[19]`。
- 不要改 SDK 源码；需要改 Kconfig/板级配置时先让用户拍板，并在文档里写明
  这是配置偏离还是模型缺口。
- 不要用仓库里的 `build/`、`dist/bin/` 验证，也不要拿 `qemu_cortex_m33` 桩
  当验收。
- 不要把 64866/64867 这类非黑像素数写成硬断言；转场结束的抓图时机差一个
  像素。用尺寸、marker 和稳定的采样点。
