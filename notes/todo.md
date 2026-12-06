# 待办

2026-12-06 对 `worktree-sf32lb56x` 的六笔提交（`51113282c9..HEAD`）做了
code-reviewer 审查和 test-verifier 变异验证。没有 `[BUG]` 或 `[FALSE-PASS]`；
下面是没有当场处理的非 BUG 项，先记录，以后再做。

## 代码健壮性

- [ ] **52x NOR 的 SBUS 别名没有守卫**（[MAYBE]）
  `hw/arm/sifli-sf32lb52x.c` 的 `flash_sbus` 用 32 位 `flash_base + 0x5000_0000`
  挂载：`-M sf32lb52x,mpi1-psram=off,flash-base=0xf0000000` 会回绕到
  `0x40000000` 压住 HPSYS 外设；`psram-size < 4 MB` 时 4 MB 别名会压住 PSRAM。
  56x 的 `sifli_flash_base_overlaps_psram()` 已检查回绕和重叠，默认配置和 SDK
  板子不触发。建议抽共享守卫，并给 52x 补 verify/qtest 用例。
  用户 2026-12-06 决定「先不修」。

- [ ] **`SIFLI_RAMLESS` 缺 `depends on SIFLI_LCDC`**（[MAYBE]）
  `hw/display/Kconfig`。`sifli-ramless.c` 调用 `sifli_lcdc_render_layer()`，
  该符号只在 `CONFIG_SIFLI_LCDC` 下编进 `system_ss`。当前唯一选择者
  `SIFLI_SF32LB56X` 同时 select 两者，所以不可达；将来只 select RAMLESS 的
  机型会链接失败。

- [ ] **56x 面板尺寸写死 1024×600**（[QUESTION]）
  `hw/arm/sifli-sf32lb56x.c` 的 machine init。第二块 56x 板如果屏不同，图像会
  静默按 1024×600 拉伸。等真正支持第二块板时，加 `panel-size` 属性或面板设备。

## 覆盖率

- [ ] **plain DPI 路径只有 qtest**（[NO-COVERAGE]）
  `DPI_CTRL.DPI_EN`/DPIL 由 qtest [20] 覆盖位语义，但 56x 验收固件走 ramless、
  52x 走 QSPI 面板，真机固件都不经过这条路径。要补就得找一块 plain RGB 板的
  固件。

- [ ] **qtest [7e] 分不出旧的 SBUS→CBUS 反算**（[WEAK]）
  两者行为等价，[7e] 钉住的是最终内存视图一致。除非内存映射再变，否则不用动。

- [ ] **qtest [12]/[19] 的 stride 没被区分**（[WEAK]）
  验收固件用全屏层，`width * bpp` 与寄存器 stride 恰好相同；非默认/部分图层的
  stride 错误不会被发现。做部分刷新时补一个用例。

- [ ] **realboard 的 theta==0 拒绝和旧截图清理没有自动反例**（[NO-COVERAGE]）
  加一个注入 theta=0 帧、预置陈旧 `rot_deg*_buffer0.bin` 的用例。

- [ ] **`qtest_run` 自身没有自测**（[NO-COVERAGE]）
  挂死杀进程、首个 OK 重置 deadline 两条元行为没有测试；失败模式是缺应答
  FAIL，不是假通过，风险低。

- [ ] **ramless 次要路径未测**（[NO-COVERAGE]）
  `EXTDMA.IFCR` 清语义、1/2 字节 MMIO、SRAM 图层指针、flash SBUS 别名首字节
  之后的内容、`COMMAND.RESET` 清 DPIL。

- [ ] **缺 SDK 时真机验收项会静默 SKIP**（[SKIPPED]，结构风险）
  verify 的 [12]/[13] 和 qtest 的 ezip 项在资产缺失时打印 `[SKIP]` 仍 exit 0；
  CI 只跑 `qtest-sifli.sh`。裸检出上的「全绿」不能当作真机验收；考虑给 CI 加
  SDK 资产，或在验收运行里把 SKIP 视为失败。

## 流程/结构

- [ ] **老检查仍默认 `/mnt/e` 的 SDK 路径**（[PRE-EXISTING]）
  `notes/verify-sifli.sh`、`notes/qtest-sifli.sh`、`notes/realboard/run.sh` 里
  的老项默认 `/mnt/e`，与新增项的 `~/code/sifli-sdk` 并存；统一成后者。

- [ ] **`380e033d1c` 把 harness 重写和新检查合在一笔**（[STYLE]）
  如果在意 harness 的独立回滚，可以把它拆成排在检查之前的一笔；拆分需要重排
  提交并再跑一轮审查。
