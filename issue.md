# 历史 Bug 与问题追踪（Issue Log）

本文件专门记录用户反馈与排查确认过的历史 Bug、复现条件、根因分析、修复方案及验证结论，作为后续回归测试与架构演进的依据。

---

## 总览

| 编号 | 状态 | 模块 | 简述 | 典型复现资产 |
| :--- | :--- | :--- | :--- | :--- |
| [ISSUE-001](#issue-001) | 已解决（持续跟踪） | `slider` / `clipping_fix` | 转换后应用预设出现明显身体穿模，需移植 BodySlide `fix_clipping` | `Somewhere in Between - 3BA Armor`（Vampire 系列 `Top` / `Stockings`） |
| [ISSUE-002](#issue-002) | 已解决 | `fitting` / `clipping_pipeline` | 初版 `fix_clipping` 仅作用于基础 NIF 且限制 `0..100`，对预设穿模改善有限 | Vampire 系列 + BodySlide 预设 |
| [ISSUE-003](#issue-003) | 已修复（待目视复核） | `clipping_fix` / `mesh_ops` / `slider` | 启用逐滑块 `fix_clipping` 后肩颈盔甲与毛领产生径向极大变形与部分悬空割裂 | `DH 3BA Wolf armor`（`WolfArm`/`Fur*`）、`DH 3BA Dwarven armor`（`Pauldron*`/`Neck*`） |
| [ISSUE-004](#issue-004) | 待评估（Backlog） | `fitting` / `geometry` | 0% 静息态转换阶段未对 `visible` 可见身体局部凸出做主动 anti-clip，存在与 `ref` 差值相关的潜在静息残留穿模 | 跨 `Uni` / `Release` 差异区域 |
| [ISSUE-005](#issue-005) | 已修复（待目视复核） | `source_zap` | 源身体 zap 迁移忽略 OSD 零位移记录，导致胸口、颈根、锁骨与上臂/腹部大面积身体被误隐藏 | `DH 3BA Iron armor`（`HTop` / `HLegs`） |
| [ISSUE-006](#issue-006) | 已修复（待目视复核） | `ube/model` / `geometry` / `fitting` | 胸甲平台在乳房上方胸壁与矢状面交线附近产生突兀微突起，未按参考体 `Uni_All` 保号调和 | `DH 3BA Dwarven armor`、`ahz - Wayward Knight Armor`、`DH 3BA Iron armor` 等跨乳沟胸甲 |

---

## 详细记录

### ISSUE-001
- **标题**：Vampire 系列等服装转换后应用预设出现明显穿模
- **状态**：已解决（基础架构已落地，随真实资产反馈持续微调）
- **涉及资产与复现条件**：
  - Mod：`Somewhere in Between - 3BA Armor`
  - 典型服装：`DH 3BA Vampire armor DLC1`（以及同系列变体），重点 shape 为 `Top`、`Stockings`、`Sleeves`
  - 复现条件：3BA → UBE 转换后，在 BodySlide / Outfit Studio 中套用体型预设（如 `UBE Freysha 04`）出现明显穿模；在 BodySlide 中开启 `Fix Clipping` 可显著改善。
- **现象**：0% 静息态大体符合预期，但启用多滑块预设后，紧身衣面、袖子与丝袜多处被身体穿透。
- **根因**：
  1. 转换阶段（`fitting.fit`）仅保证 0% 静息态贴合；
  2. 滑块生成阶段仅基于参考身体（`Uni`）做位移场插值，未针对单滑块形变后的局部穿入（含平滑跟随滞后，以及 `ref` 参考身体与 `output` 可见身体之间的局部形态差）进行防穿修正。
- **解决方案**：
  - 参照 BodySlide `Fix Clipping` 机制，对外暴露 `fix_clipping: number` 配置（遵循 BodySlide 百分比强度刻度），规范已合入 [agent.md](agent.md)。
  - 实施逐滑块两阶段防穿修正：阶段 A 以 `ref` 为主碰撞体保持整体板甲形态，阶段 B 以 `output` 可见身体做严格局部残差补偿并加 `ref` 回归门保护，修正增量直接合并进 OSD 滑块行。
- **关联文件**：
  - [src/converter/algos/clipping_fix.zig](src/converter/algos/clipping_fix.zig)
  - [src/converter/algos/clipping_pipeline.zig](src/converter/algos/clipping_pipeline.zig)
  - [src/converter/algos/slider.zig](src/converter/algos/slider.zig)

---

### ISSUE-002
- **标题**：初版 `fix_clipping` 作用于基础 NIF 且限制 `0..100`，对预设穿模改善有限
- **状态**：已解决
- **涉及资产与复现条件**：
  - Vampire 系列等测试护甲在开启初版 `fix_clipping`（如 `50`）后套用预设，仍残留大量穿模。
- **现象**：
  1. 开启 `fix_clipping` 后基础 NIF 被整体外扩，但拉动预设后穿模改善微弱；
  2. 强度被硬限制在 `0..100` 区间，不符合 BodySlide 百分比刻度语义；
  3. 若直接用可见身体替代参考身体做大范围防穿，会引发胸甲平台塌陷等形态破坏风险。
- **根因**：
  - 初版将 `fix_clipping` 放在 `fitting.fit`（0% 静息态）中执行，修改了基础 NIF 却未修正各滑块端点形变自身造成的穿入。
- **解决方案**：
  - 取消对基础 NIF 的任何修改（验证 `fc0 == fc20 == fc50` 基础 NIF 字节 100% 一致）；
  - 取消 `fix_clipping` 上界限制（`<= 0` 关闭，有限正值启用，不设上界）；
  - 明确逐滑块修正策略：不承诺任意多滑块线性组合绝对零穿模，但逐滑块按 BodySlide 单位存储增量语义（`scale = 1.0`）修正并写回 OSD。
- **验证记录**：
  - Vampire Armor 等测试集在 `fix_clipping = 50` 下基础 NIF 字节一致，预设穿模显著下降。
- **关联文件**：
  - [agent.md](agent.md)
  - [src/converter/algos/fitting.zig](src/converter/algos/fitting.zig)
  - [src/converter/algos/clipping_pipeline.zig](src/converter/algos/clipping_pipeline.zig)

---

### ISSUE-003
- **标题**：启用逐滑块 `fix_clipping` 后，Wolf / Dwarven 护甲肩颈与毛领发生径向极大变形及部分悬空割裂
- **状态**：已修复（已通过单测与真机 A/B 数值验证，待 Outfit Studio 目视复核）
- **涉及资产与复现条件**：
  - Mod：`Somewhere in Between - 3BA Armor`
  - 资产 1：`DH 3BA Wolf armor` — `WolfArm`、`Fur`、`Fur2`、`Fur3`
  - 资产 2：`DH 3BA Dwarven armor` — `PauldronR02`、`PauldronL02`、`PauldronL01`、`Neck02`、`Neck03` 等
  - 复现条件：`fix_clipping = 50`，Preset `UBE Freysha 04`（High）。
- **现象**：
  - 领口盔甲与毛领装饰圈产生极大径向外扩，少数独立毛片直接悬空飞出头顶上方并与主体割裂；
  - 实测修复前 Preset 叠加偏移：`WolfArm` 达 `8.646 u`（峰值可达 `11+ u`）、`Fur` 达 `9.801 u`、`Fur3` 达 `7.475 u`、`Dwarven PauldronR02/L02` 达 `16.510 / 16.586 u`。
- **根因（四重叠加）**：
  1. **运动门限被 UBE OSD 导出噪声穿透**：旧门槛为 `1e-4 u`（`len2 < 1e-8`），而 `UBE SE 2.0 Uni_All.osd` 在颈肩处带有 `0.00024–0.00043 u` 的量化导出抖动，导致 15–18 个无关下肢/手臂滑块（如 `Shin_Forward`、`CalfUpperSize`、`GluteSize` 等）全部在颈肩处误触发。
  2. **静息守卫仅按顶点插值，漏判长边弦切**：`Fur` 等透明毛片单条边长达 `8.43 u`，3 个顶点静息都在脖子外侧（`+0.98 / +0.27 / +2.37 u`），按顶点线性插值误判中点在体外，但实际弦中点静息已穿入颈柱（`sd ≈ -1.1 u`）。
  3. **开放边界处守卫 fail-open**：`WolfArm` 上领顶点（`z = 114.51`）逼近/越过身体颈口开放边界（`Release` 顶 `114.48`），静息投影因 `!clear` 存入 `+inf`；旧逻辑遇到非有限 `rest_sd` 时直接跳过整个静息守卫（fail-open），导致内折领口（`sd ≈ -1.3 u`）在每个滑块上都被猛推。
  4. **非因果推力在多滑块 Preset 下线性堆叠**：旧公式直接推 `ds.inflation - sd`，未按该滑块自身造成的新增穿入量 `pen_delta` 设上限；微小噪声或轻微擦碰也能叠加出 10+ 单位的径向爆炸。
- **修复方案**：
  1. **焊接式几何开放边界检测（[mesh_ops.zig](src/converter/algos/mesh_ops.zig)）**：新增 `OpenBoundary`，先按 `SEAM_WELD_EPS` 焊接重合点以忽略背部/腿部 UV 接缝，仅屏蔽真实开放边界（颈口/腕口/踝口）上的投影。
  2. **逐样本同拓扑静息求值（[clipping_sampling.zig](src/converter/algos/clipping_sampling.zig)、[slider.zig](src/converter/algos/slider.zig)）**：在静息态 `F0` 上每 shape 一次性生成 `(tri, bary)` 样本并计算精确 `rest_sample_sd`，在所有滑块端点通过 `positionsOnMesh` 1:1 复核。
  3. **严格因果守卫与推力缩放（[clipping_fix.zig](src/converter/algos/clipping_fix.zig)、[clipping_pipeline.zig](src/converter/algos/clipping_pipeline.zig)）**：
     - 局部运动去噪门限提高至 `LOCAL_MOTION_EPS = 5e-3 u`；
     - `rest_sample_sd` 为非有限（`!clear` 或开放边界）或 `< -0.02` 一律 fail-closed 跳过；
     - 要求因果加深量 `pen_delta = rest_sd - sd > 5e-3 u`，推力收敛为 `min(-sd, pen_delta) + min(ds.inflation, pen_delta)`（恒有 `<= 2 * pen_delta`）。
- **验证记录**：
  - `zig build check --summary all`：24/24 步、107/107 单元测试全通过（含 UV 接缝开放边界、OSD 抖动过滤、跨脊长边毛片、`+inf` fail-closed、因果推力缩放回归测试）。
  - `UBE Freysha 04`（High，`fix_clipping=50`）修复前后对比（Base NIF 全部字节一致）：
    - `Wolf / WolfArm`：`8.646 u -> 0.058 u`（-99.3%）
    - `Wolf / Fur`：`9.801 u -> 0.267 u`（-97.3%）
    - `Wolf / Fur3`：`7.475 u -> 0.235 u`（-96.9%）
    - `Dwarven / PauldronR02`：`16.510 u -> 0.956 u`（-94.2%，仅 4 个真实上背/肩肌滑块触发）
    - `Dwarven / PauldronL02`：`16.586 u -> 0.961 u`（-94.2%）
    - `Dwarven / Armor / Top / Pants / OnePiece`：穿模分别由 `19/11/7/5` 降至 `0`；`Vampire / Sleeves` 由 `38` 降至 `2`。

---

### ISSUE-004
- **标题**：0% 静息态转换阶段未对 `visible` 输出身体局部凸出执行主动 anti-clip（待独立评估）
- **状态**：待评估（Backlog）
- **背景**：
  - 在排查 ISSUE-003 期间明确了职责边界：0% 静息态“正常紧身衣面”的视觉无穿模应由转换阶段（[src/converter/algos/fitting.zig](src/converter/algos/fitting.zig)）负责，而不能依赖 `fix_clipping` 兜底；同时 `fix_clipping` 必须对静息态客观存在的合法负 `sd`（内折收口、开放边界、大毛片弦切）保持幂等不动。
- **已知缺口**：
  1. `fitting.processAntiClip` 当前只对参考身体 `anti`（`Uni`）做 `pushOut`，对可见输出身体 `visible`（`Release`）只在 `limitGap` 里作为防回缩硬下限，未处理 0% 静息态下 `visible` 局部凸出于 `anti` 的差值；
  2. `pushOut` 后经 40 轮平滑可能产生极轻微局部回弹（约 `-0.02 ~ -0.05 u`）。
- **后续方向**：
  - 单独开项排查真实 0% 静息态视觉穿模样本，在不破坏内折收口、板甲轮廓与透明毛片的前提下，评估是否需要补充 `visible` 局部静息 anti-clip。

---

### ISSUE-005
- **标题**：源身体 zap 迁移忽略 OSD 零位移记录，导致胸颈锁骨等可见身体区域被误隐藏
- **状态**：已修复（已通过单元测试与真机数值/投影验证，待 Outfit Studio 目视复核）
- **涉及资产与复现条件**：
  - Mod：`Somewhere in Between - 3BA Armor`
  - 典型服装：`DH 3BA Iron armor`（身体 zap 滑块 `HTop` / `HLegs`）
  - 复现条件：3BA → UBE 转换后在 BodySlide / Outfit Studio 预览，可见身体在胸口镂空上半部、锁骨、前颈根及上臂前侧大片渲染缺失。
- **现象**：
  - 转换生成的 `src_3BAHTop` 隐藏了 `7,420 / 29,298` 个 `BaseShape` 顶点，前胸上缘与锁骨区域（`y > 0, |x| < 10, z ∈ [98, 110]`）被隐藏高达 `77.1%`（`1,346 / 1,746`），距遮挡盔甲超过 `3.0 u` 的裸露误藏顶点达 `147` 个（最大 `5.30 u`）。
- **根因**：
  1. 源工程 `DH 3BA Iron armor.osd` 的 `3BAHTop`（`8,096` 条）中含 `2,332` 条精确零向量 `(0, 0, 0)`（作者在 Outfit Studio 擦除/反选/Conform 后残留的未激活记录，位于前胸、锁骨、前颈根、上臂与腹部）；`3BAHLegs`（`1,928` 条）亦含 `198` 条 `(0, 0, 0)`。
  2. [source_zap.zig](src/converter/stages/source_zap.zig) 的 `migrateBodyRow` 仅遍历 `entry.idx` 置位 `hidden_set[vi] = true`，完全忽略 `entry.delta`，且在写入输出 OSD 时统一覆写为 `.{ 0, 1, 0 }`，将原本在源工程中不生效的零位移顶点“复活”为有效身体 zap。
- **修复方案**：
  1. 在 [source_zap.zig](src/converter/stages/source_zap.zig) 新增 `ZAP_DELTA_EPS = 1e-4`（对标 `nifly::EPSILON` / `!Vector3::IsZero(true)`）与 `buildHiddenSet`：按 `(entry.idx, entry.delta)` 顺序判定（遵循 OSD 后写覆盖先写语义，非有限值 fail-closed），过滤零位移与亚容差记录；有效隐藏顶点为 `0` 时直接跳过该行。
  2. 装备 zap 维持原样逐字节透传；身体跨网格映射暂维持 `k=1` 最近点逻辑。
  3. 将 `stages/source_zap.zig` 正式登记到 [src/converter/tests.zig](src/converter/tests.zig)（同步修复其原有未运行单测 `collectHidden` 的越界数组长度），新增 `buildHiddenSet` 回归测试。
- **验证记录**：
  - `zig build check --summary all`：24/24 步、111/111 单元测试全通过（含 `fmt-check` 与 `source_zap` 4 项单测）。
  - `DH 3BA Iron armor`（`ReleaseFast`，`fix_clipping=50`）修复前后对比：
    - `src_3BAHTop`：`7,420 -> 4,589` 顶点（`src active=5764/8096`）；`src_3BAHLegs`：`5,538 -> 4,924` 顶点（`src active=1730/1928`）；
    - 前胸上缘/锁骨隐藏占比：`77.1% (1,346/1,746) -> 15.6% (272/1,746)`（仅余肩甲与胸侧遮挡区）；
    - 距盔甲 `> 3.0 u` 误藏顶点数：`147 (max 5.30 u) -> 0 (max 2.71 u)`。
- **关联文件**：
  - [src/converter/stages/source_zap.zig](src/converter/stages/source_zap.zig)
  - [src/converter/tests.zig](src/converter/tests.zig)

---

### ISSUE-006
- **标题**：胸甲平台在乳房上方胸壁与矢状面交线附近微突起，未严格遵循 `Uni_All` 参考形态
- **状态**：已修复（已通过单元测试与多套胸甲 0% / 预设 3D 法向净距回归验证，待 Outfit Studio 目视复核）
- **涉及资产与复现条件**：
  - 典型服装：`DH 3BA Dwarven armor`（`Armor`）、`ahz - Wayward Knight Armor`（`wk_bp0` / `wa_topbp`）、`DH 3BA Iron armor`（`IronChest`）等跨乳沟板甲/胸甲
  - 复现条件：`ref = UBE SE 2.0 Uni_All`，套用 `UBE Freysha 04` / `Big` / `Too Big` 等大胸或上胸预设时，在乳房上方胸壁平面与矢状面 `x = 0` 交线附近出现突兀微突起。
- **现象**：
  - 0% 静息态下平跨 3BA 乳沟的胸甲中线额外多拱 `+0.15 ~ +0.68 u`（如 `Dwarven Armor` `z=96` 净多拱 `+0.36 u`，`IronChest` `z=96` 达 `+0.68 u`）；
  - 套用 `UBE Freysha 04` 后，甚至贴身层 `ahz wa_topbp` 在上胸壁 `z ∈ [102, 104)` 也出现相对两侧 `+0.215 u` 的中线突起（中心 `sd` 升至 `+0.380 u`，两侧反塌至 `+0.127 u`）。
- **根因（滑块层 + 0% 静息层双重叠加）**：
  1. **滑块层（主因）**：[src/recipes/ube/model.zig](src/recipes/ube/model.zig) 残留了实验性 `.sampling = .{ .transform = field_transform.smooth }`（5 轮未焊接拉普拉斯平滑）。由于 `UBE SE 2.0 Uni_All.nif` 的 Uniboob 补片沿上胸壁（`x = 0, z ≈ 101.09` 的 `uvi = 4654` 及 `z ≈ 105.8` 等处）存在未焊接拓扑接缝，单侧邻域平滑在接缝上沿凭空造出 `+0.24 ~ +0.44 u`（Y 向）和 `+0.15 u`（Z 向）的外翻拱唇，同时将两侧凸起乳房向内压低 `-0.16 u`（不仅制造中线突起，还加剧侧胸穿模）。
  2. **0% 静息层（底噪叠加）**：对应链 `3BA -> Uni_All` 在乳沟区带有 `+1.2 u` 填平位移，原本已架空跨沟的胸甲直接采样该位移导致二次叠加；`applyAirborneSmoothing` 仅做 40 步低通扩散而不扣除多余积分总量，在 `x = 0` 留下 `+0.2 ~ +0.7 u` 残差并在套预设后随 `+Δz ≈ +2.0 u` 上抬至胸壁视野正中。
- **修复方案**：
  1. **滑块层（[src/recipes/ube/model.zig](src/recipes/ube/model.zig)）**：移除残留的实验性 `field_transform.smooth` 覆写，恢复默认 `field_transform.none`，严格以用户提供的 `ref` 滑块场为基准。
  2. **0% 静息层（[src/converter/algos/geometry.zig](src/converter/algos/geometry.zig)、[src/converter/algos/fitting.zig](src/converter/algos/fitting.zig)）**：在 `applyAirborneSmoothing` 之前新增 `deductBridgeFill`（零硬编码坐标，自动覆盖乳沟/臀沟等所有 `anti` 相对 `visible` 桥接区）。按 `deduct = min(bridge, disp_out, avail, raw_clearance)` 四重有界扣除，保证紧贴凹沟布料完全不受影响、跨沟胸甲消除二次填平叠加、源凸脊保留且绝不拉穿 `anti + min_gap`。
- **验证记录**：
  - `zig build check --summary all`：24/24 步、112/112 单元测试通过（含 `deductBridgeFill` 5 场景单测）。
  - 真机 4 套回归（`ReleaseFast`，`fix_clipping = 50`）：
    - 0% 中线额外拱起：`Dwarven Armor` `z=96/98/100` 由 `+0.36/+0.24/+0.15 u` 全部降至 `0.00 u`；`IronChest` `z=96` 由 `+0.68 u` 降至 `0.00 u`；`ahz wk_bp0` `z=99/101` 由 `+0.23/+0.14 u` 降至 `-0.03/+0.02 u`。
    - `UBE Freysha 04` 上胸壁 3D 法向净距：`ahz wa_topbp` `z∈[102,104)` 中心相对两侧突起由 `+0.215 u` 降至 `+0.020 u`（-91%）；`Dwarven Armor` `z∈[100,102)` 0% 中心/两侧差 `-0.001 u`，`Freysha 04` 胸区 0 穿模；`DH 3BA Iron armor` `fix_clipping` 主修顶点数因消除平滑内塌同步由 `52,130` 降至 `18,172`（-65%）。
- **关联文件**：
  - [src/recipes/ube/model.zig](src/recipes/ube/model.zig)
  - [src/converter/algos/geometry.zig](src/converter/algos/geometry.zig)
  - [src/converter/algos/fitting.zig](src/converter/algos/fitting.zig)

---

## 新增条目模板

```markdown
### ISSUE-XXX
- **标题**：
- **状态**：待排查 / 修复中 / 已修复 / 待评估
- **涉及资产与复现条件**：
  - Mod / Outfit / Shape：
  - 配置与预设：
- **现象**：
- **根因**：
- **修复方案**：
- **验证记录**：
- **关联文件**：
```
