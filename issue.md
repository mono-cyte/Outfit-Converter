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
| [ISSUE-007](#issue-007) | 已修复（待目视复核） | `detectors/foot` / `detectors/shoe` / `algos/field` | 部分高跟脚鞋转换后鞋偏内旋、脚偏外旋，脚外侧（小趾/第五跖骨侧）穿出鞋带与鞋面；高筒/过膝靴被全形状中位数过滤误跳过 | `BDOR Kharoxia Shoes 3BA`、`BDOR Ynixtra Shoes 3BA` |
| [ISSUE-008](#issue-008) | 已修复（待目视复核） | `stages/source` / `stages/zap` / `types` | `NiSkinInstance`（无 BSDismember 分区）源高跟鞋的 `Feet` 因复用 `femalebody` 贴图被误判为 `body`，导致高跟被压平且未嫁接 `Feet`（仅剩 `BaseShape` 脚踝一环） | `BDOR Coco Shoes`、`BDOR Sephia Shoes` |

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

### ISSUE-007
- **标题**：部分高跟鞋转换后鞋内旋而脚外旋，脚外侧对鞋面/绑带穿模
- **状态**：已修复（已通过单测、Python 绑定与 `BDOR Kharoxia Shoes 3BA` 真机 3D 定量回归，待 Outfit Studio / BodySlide 目视复核）
- **涉及资产与复现条件**：
  - Mod / Outfit / Shape：`BDOR 2024 - The Complete Collection` → `BDOR Kharoxia Shoes 3BA`（`Shoes` / `ShoesFur` / `ShoesLeather` / `ShoesMetal` / `Feet`）与 `BDOR Ynixtra Shoes 3BA`（`ShoesGold` / `ShoesSteel` / `Feet`，均已拆分至 `example/test-cases/mods/`）
  - 配置与预设：0% 静息态与 100% 预设下均稳定复现
- **现象**：
  - 俯视与外侧视角下，鞋相对脚明显偏内旋（脚偏外旋），内侧鞋底空出一大截（`1.1 ~ 1.7 u`），脚外侧（小趾及第五跖骨外缘）穿透黑色鞋带与鞋面（`+0.18 ~ +0.89 u`）。
- **设计约束（用户确认）**：
  - 脚部网格细节极其精密、轻微形变即明显露馅，**脚必须保持只读/仅走官方纯高跟 morph，不得对脚做逐点变形或扭转**；应通过调整鞋使鞋正确包裹脚。
- **根因（真机定量实测确认）**：
  1. **源脚钉零导致鞋停留在 3BA 内旋/窄站距原位，未对齐摆姿后的 UBE 脚（[field.zig](src/converter/algos/field.zig)、[geometry_stage.zig](src/converter/stages/geometry_stage.zig)）**：
     - [field.zig](src/converter/algos/field.zig) 在 `fitting` 前把源内嵌脚 `E_feet` 钉死为 `disp = (0, 0, 0)`，强行把鞋固定在 3BA 源脚原位；
     - 实测 `BDOR Kharoxia Shoes 3BA` 左脚（`x > 0`）：源 `E_feet` 前掌 `|x| = [10.97, 18.07]`（中线 `14.52`，`PCA_xy yaw_out = +17.06°`），而摆姿后的 `UBE Feet (h=0.88)` 前掌 `|x| = [11.71, 18.95]`（中线 `15.33`，`PCA_xy yaw_out = +23.38°`），从脚跟到脚尖中线相对源脚线性外移 `0.00 -> +1.35 u`，导致 `6,598 / 8,837`（75%）脚顶点落在源脚外部（最大 `1.271 u`）；
     - 同时 `geometry_stage.zig` 中 `foot.pose` 排在 `Field` 与 `fitting.fit` 之后，贴合阶段根本不知道摆姿后的 UBE 脚位姿。
  2. **高跟单滑块足长偏差（[foot.zig](src/converter/detectors/foot.zig)、[ube/refs.zig](src/recipes/ube/refs.zig)）**：
     - 仅搜索单条 `HiHeelz_CBBE` 时，脚尖 `maxY = 4.72` 比源脚 `3.70` 长出 `+1.02 u`（平均距离 `0.538`）；UBE 官方 `Release Feet.osd` 内置配对的 `HiHeelz_CBBE_to_UBE` 未纳入拟合。
  3. **鞋侧清障未剔除反向鞋底/内衬面与远距露空，且全形状中位数过滤漏判高筒/过膝靴（[shoe.zig](src/converter/detectors/shoe.zig)）**：
     - `detectPenetration` 未检查鞋面法线与脚法线同向（`dot(n_foot, n_shoe) > 0`）也未限制投影距离，导致踩在鞋底顶面的脚底与凉鞋露空脚面产生大量误判；
     - `detectCombinedPenetration` 用**全形状**顶点到脚的中位距离 `<= 3.0 u` 筛选包脚鞋面：对于过膝/大腿高筒靴（如 `BDOR Ynixtra Shoes 3BA` `Z ∈ [-8.21, 47.94]`，67% 顶点在小腿/大腿上，全形状中位数高达 `17.13 u`；`Kharoxia` 主鞋壳 `Shoes` 亦被跳过），整件高筒靴被直接判成 `shapes = 0` 跳过清障，导致 UBE 脚外侧局部较 3BA 偏丰满的 `+0.11 ~ +0.33 u` 穿模原封不动残留。
  4. **仅 output 脚滑块未采样摆姿脚面（[slider.zig](src/converter/algos/slider.zig)）**：
     - `appendVisibleFallbackRows` 对仅存在于 `Release Feet.osd` 的滑块（如 `ToesRotation*` / `ToesUp*`）直接用平脚 `geom.visible` 投影，未复用脚区 `foot_projection` 混合。
- **修复方案**：
  1. **路线级官方高跟配置聚合（[route.zig](src/converter/route.zig)、[bundle.zig](src/converter/bundle.zig)、[pipeline.zig](src/converter/pipeline.zig)、[ube/refs.zig](src/recipes/ube/refs.zig)）**：将平行字段收敛为单一值对象 `route.HeelSpec { primary, adjust }`（UBE 路线声明 `HiHeelz_CBBE` + `HiHeelz_CBBE_to_UBE`，其余路线保持 `null`）；[foot.zig](src/converter/detectors/foot.zig) 通过 `loadHeelBasis` 统一加载并在 `h >= 0.5` 时自动评估 `adjust ∈ {0, 0.5, 1.0}`（平脚 `h = 0` 强制 `adjust = 0`），脚部 100% 保持纯官方 morph、零逐点变形。
  2. **前置脚部摆姿 + 左右独立 2D-XY 鞋体对齐（[types.zig](src/converter/types.zig)、[foot.zig](src/converter/detectors/foot.zig)、[geometry_stage.zig](src/converter/stages/geometry_stage.zig)、[field.zig](src/converter/algos/field.zig)、[fitting.zig](src/converter/algos/fitting.zig)）**：
     - 将 `foot.process`（合并为 `ProcessInput` 单一入参）前移至 `Field.initFromEmbedded` 之前；
     - 在 [foot.zig](src/converter/detectors/foot.zig) 新增单遍单调收敛的 `fitShoeAlignment`：排除顶部 20% 脚踝环后，左右脚各自独立求解 `E_feet → posed UBE Feet` 闭式 2D-XY Procrustes ICP（`Δz = 0` 保地平与鞋跟垂直、`|yaw| <= 12°`、`scale ∈ [1.0, 1.08]` 仅单向微放绝不缩小、`|t| <= 3.0 u`），并彻底删除旧 `buildCorrection` 解耦 `foot.zig ↔ shoe.zig`；
     - 将 `shoe_align.delta(E_feet)` 替代 `zeros` 写入 `Field`，并在 `fitting.processField` 对 `z <= foot_region_z` 严格施加精确 2D-XY 变换（保住探出脚底的高跟鞋跟块与尖头不变形），在 `[foot_z, foot_z + 4.0]` 脚踝过渡带平滑衔接到小腿位移场。
  3. **鞋侧清障深度驱动重构、高筒靴脚区子集筛选与脚区滑块统一（[shoe.zig](src/converter/detectors/shoe.zig)、[slider.zig](src/converter/algos/slider.zig)）**：
     - `shoe.detectCombinedPenetration` 改为按**脚区近邻子集**（`dist <= MAX_MEDIAN_DIST` 且顶点数 `>= MIN_SHAPE_VERTS`）筛选包脚形状，彻底修复过膝/高筒靴因小腿顶点拉高全局中位数被整件漏判的缺陷；
     - `shoe.detectPenetration` 增加同向法线判定 `dot(n_foot, n_shoe) > 0` 与近距上限 `MAX_PEN_DIST = 1.5 u`，保留真实穿入深度 `depth[i]`，替代盲推 `INFLATE = 0.5` 为按实际穿入量 `min(depth + 0.15, 0.80)` 局部外推（衰减半径收紧至 `1.0..2.5 u`），并直接复用 `fitted.masks` 与加入每轮单调回滚保护（未降低真穿模即回滚停步）；
     - `slider.zig` 提取共享 `buildFootField` / `blendFootField`，使 `appendVisibleFallbackRows` 与 `appendSliderRows` 统一在脚区采样摆姿脚面。
- **验证记录**：
  - `zig build check --summary all`：24/24 步、84/84 单元测试全通过（含 `fmt-check` 与新增 `foot.fitShoeAlignment` 单测，并已将 `detectors/foot.zig` 正式登记至 [src/converter/tests.zig](src/converter/tests.zig)）。
  - `tests/python/check_bindings.py`：7/7 全部通过。
  - `BDOR Kharoxia Shoes 3BA`（`ReleaseFast`，`fix_clipping = 50`）：
    - 脚部拟合：`h=0.88 -> h=1.00 + adjust=1.00`，平均距离 `0.538 -> 0.379`（-29.6%），脚尖 `maxY 4.72 -> 3.70`；
    - 鞋体对齐：`L(yaw=+3.20°, s=1.014, t=(+0.66, -0.05))`、`R(yaw=+3.17°, s=1.016, t=(-0.58, -0.05))`，`Δz = 0`，`hidden Feet = 0/8837`；
    - 命中形状 `1 -> 2`（主鞋壳 `Shoes` + `ShoesLeather` 均被正确识别），左脚全区间（`Y ∈ [-11, +5)`）外侧穿模全部归零（`-0.64 ~ -2.56 u`）。
  - `BDOR Ynixtra Shoes 3BA`（`ReleaseFast`，`fix_clipping = 50`）：
    - 命中形状 `0 -> 2`（`ShoesGold` + `ShoesSteel` 过膝长靴同步清障，两层外缘 `19.54 / 19.55` 严格贴合同步）；
    - 左脚外侧穿模由 `Y=[-7,-5) +0.33`、`[-5,-3) +0.11`、`[-1,1) +0.20` 全部清零，全足长区间外侧净距 `-0.43 ~ -1.39 u`、内侧 `-0.71 ~ -1.23 u`。
- **关联文件**：
  - [src/converter/types.zig](src/converter/types.zig)
  - [src/converter/route.zig](src/converter/route.zig)
  - [src/converter/bundle.zig](src/converter/bundle.zig)
  - [src/converter/pipeline.zig](src/converter/pipeline.zig)
  - [src/converter/stages/geometry_stage.zig](src/converter/stages/geometry_stage.zig)
  - [src/converter/algos/field.zig](src/converter/algos/field.zig)
  - [src/converter/algos/fitting.zig](src/converter/algos/fitting.zig)
  - [src/converter/algos/slider.zig](src/converter/algos/slider.zig)
  - [src/converter/detectors/foot.zig](src/converter/detectors/foot.zig)
  - [src/converter/detectors/shoe.zig](src/converter/detectors/shoe.zig)
  - [src/recipes/ube/refs.zig](src/recipes/ube/refs.zig)
  - [src/converter/tests.zig](src/converter/tests.zig)

---

### ISSUE-008
- **标题**：`NiSkinInstance`（无 BSDismember 分区）源高跟鞋被误判为 `body`，导致高跟异常压平与脚部未嫁接（仅剩脚踝一环）
- **状态**：已修复（已通过单测、Python 绑定与全量 9 套真机资产回归，待 BodySlide / Outfit Studio 目视复核）
- **涉及资产与复现条件**：
  - Mod / Outfit / Shape：`BDOR 2024 - The Complete Collection` → `BDOR Coco Shoes`（`Shoes` / `Feet`）与 `BDOR Sephia Shoes`（`Shoes` / `ShoesDec` / `Feet`，均已拆分至 `example/test-cases/mods/`）
  - 复现条件：源 NIF 仅使用 `NiSkinInstance`（无 `BSDismemberSkinInstance`），且 `Feet` 复用 `textures\actors\character\female\femalebody_1.dds`。
- **现象**：
  - `BDOR Coco Shoes`：高跟鞋被明显拉平，并误触发无脚丝袜路径（`NOHEEL SLIDER`）；
  - `BDOR Sephia Shoes`：全脚渲染缺失，仅脚踝切口处剩下一环皮肤（实际为被隐藏 `28,476 / 29,298` 顶点后的 `BaseShape` 脚踝边缘）。
- **根因**：
  1. [source.zig](src/converter/stages/source.zig) 的 `selectBodyShapes` 在无分区兜底时仅检查贴图关键字，遇到复用 `femalebody_1.dds` 的 `Feet` 误判为 `roles = [.body]`，使 `resolveBody` 嫁接了 `BaseShape` 而非 `Feet`；
  2. `splitEmbeddedBody` 仅靠 `partitions` 是否含 `37` 划分 `E_feet`，无分区时把整双高跟 `Feet` 塞入 `E_rest`，导致 `Field.initFromEmbedded` 将其按平脚参考体拉平；
  3. [zap.zig](src/converter/stages/zap.zig) 收集 `old_parts` 亦仅查 `BSDismember` 分区号，无分区 `Feet` / `Hands` 会漏匹配旧部件。
- **修复方案**：
  1. 在 [types.zig](src/converter/types.zig) 为 `Meta` 新增顶点高度范围 `min_z` / `max_z`（由 [source.zig](src/converter/stages/source.zig) `readMetasFrom` 一次遍历填入）；
  2. 移除 `route.SourceBody.feet_partition`，在 [source.zig](src/converter/stages/source.zig) 沉淀唯一分类器 `classifyBodyMeta(meta, output_segments, body_fallback_tokens) -> BodyRoles` 与 `metaCoversSegment`：几何严格在脚部带（`min_z < 8.0 && max_z <= 16.0`）优先纠偏为 `.feet`；有分区时按 `output.segments` 声明映射角色；无分区时按贴图 token 回落；
  3. `selectBodyShapes`、`splitEmbeddedBody` 与 [zap.zig](src/converter/stages/zap.zig) 统一消费该分类器，彻底消除跨文件特判（同时覆盖无分区 `Feet` / `Hands` 与混合 NIF）。
- **验证记录**：
  - `zig build check --summary all`：24/24 步、85/85 单测通过（含新增 `source.isFeetBodyMeta & selectBodyShapes` 单测）；`tests/python/check_bindings.py`：7/7 通过。
  - `BDOR Coco Shoes`：`graft=[body] -> [feet]`，`heel pose h=0.88 + adjust=1.00 (mean 0.284)`，高跟底部高度 `Z=-7.83` 100% 保持不压平，`hidden Feet = 0/8837`，左脚全区间净距 `-0.33 ~ -1.58 u`（外侧）/ `-0.34 ~ -1.59 u`（内侧）。
  - `BDOR Sephia Shoes`：`graft=[body] -> [feet]`，`heel pose h=0.75 + adjust=1.00 (mean 0.268)`，`hidden BaseShape:28476 -> hidden Feet:0/8837`（全脚完整渲染），鞋侧穿透 `1042 -> 117`（-88.8%），左脚全区间净距 `-0.80 ~ -2.13 u`（外侧）/ `-0.84 ~ -1.43 u`（内侧）。
- **关联文件**：
  - [src/converter/types.zig](src/converter/types.zig)
  - [src/converter/stages/source.zig](src/converter/stages/source.zig)
  - [src/converter/stages/zap.zig](src/converter/stages/zap.zig)

---

### ISSUE-009
- **标题**：封闭高跟靴鞋垫误检导致脚部清障回滚 + 脚踝碰撞盲区，引起 `Sangria Boots` 的 `3_shoes` / `decal` / `3_shoes_pannel` / `decal2` 在 0% 与预设下穿模
- **状态**：已修复（已通过单测、Python 绑定与全量 10 套真机资产回归，待 BodySlide / Outfit Studio 目视复核）
- **涉及资产与复现条件**：
  - Mod / Outfit / Shape：`Sangria Boots`（`[Caenarvon] Sangria Boots (3BA)`，已拆分至 `example/test-cases/mods/`）中的 `3_shoes` / `decal`（7,333 顶点的完全重合靴壳+贴花）与 `3_shoes_pannel` / `decal2`（168 顶点的完全重合低模脚背面板+贴花）
  - 配置与预设：0% 静息态与 100% 预设下均复现
- **现象**：
  - `3_shoes_pannel` / `decal2` 在脚背 `Z ∈ [5.93, 9.55]` 出现 28 处脚面穿出（最深 `0.157 u`）；
  - `3_shoes` / `decal` 在脚踝带 `Z ∈ [11.2, 12.9]` 穿透 `BaseShape`（最深 `-0.120 u`），且因 0% 静息态穿入触发 `ISSUE-003` 的静息保护门槛而在预设下继续残留。
- **根因**：
  1. **旧 `Foot → Shoe` 检测方向的鞋垫结构性误判（[shoe.zig](src/converter/detectors/shoe.zig)）**：
     - 在封闭鞋靴中，脚趾顶面（`fnm = +Z`）距离正下方鞋垫（法线同样 `+Z`）比距离上方靴面更近，旧 `Foot → Shoe` 投影落到鞋垫上且 `dot(+Z, +Z) = +1 > 0`、`s > 0`，产生 `1,649` 处假穿模（连未改动的 3BA 源鞋都报 735 处），触发单调回滚归零（`max disp = 0.00`），真实脚背穿模完全未被处理（同根因亦导致 `BDOR Coco Shoes` 回滚）。
  2. **低模面片弦切**：`3_shoes_pannel` / `decal2` 仅 168 顶点（边长 `0.54 ~ 1.79 u`），顶点仅微穿（`-0.007 u`），主要穿模发生在三角形质心对弯曲脚背的弦切（`-0.088 u`）。
  3. **源/输出脚踝高度不匹配造成碰撞真空带（[geometry_stage.zig](src/converter/stages/geometry_stage.zig)、[fitting.zig](src/converter/algos/fitting.zig)）**：
     - `UBE Release Feet` 顶边与 `UBE Release Body` 底边均在 `z = 11.41`，但 `fitting` 与 `clipping_pipeline` 一直使用源 3BA 脚顶 `12.07` 加 `FOOT_REGION_BAND = 4.0`，把 `anti-clip` 与 `fix_clipping` 压制到 `z = 16.07`，导致 `z ∈ [11.41, 16.07]` 既超出 `Feet` 又被 `BaseShape` 忽略。
- **修复方案（体系化减法重构）**：
  1. **统一 `Shoe → Foot` 清障引擎（[shoe.zig](src/converter/detectors/shoe.zig)、[clipping_fix.zig](src/converter/algos/clipping_fix.zig)、[finalize.zig](src/converter/stages/finalize.zig)）**：
     - 彻底移除旧 `Foot → Shoe`（`OpenBoundary` 开口启发式、单调回滚）与独立的 `pushSockClearance`，合并为单一 `Shoe → Foot` 求解器（复用 `clipping_fix.generateSamples` 覆盖顶点/面质心/长边、`clipping_fix.evalBodyHit` + `foot_ob` 跳过踝口开放边界、三角形绕向门控 `winding_dot >= -0.25` 天然免疫鞋垫/内衬、源脚 `E_feet` 因果保护 `src_sd < -0.15` 跳过作者深埋锚点、共享局部 IDW 外推场带动外层饰件与重合贴花同步、数据保真调和平滑 + `weldSeams` + 地面接触带保护，目标净距直接复用用户 `min_gap`）；`shoe.zig` 逻辑净缩减 ~43%。
  2. **脚踝边界锚定输出脚顶与收紧过渡带（[vec.zig](src/foundation/vec.zig)、[geometry_stage.zig](src/converter/stages/geometry_stage.zig)、[fitting.zig](src/converter/algos/fitting.zig)、[pipeline.zig](src/converter/pipeline.zig)）**：
     - `foot_region_z` 锚定到实际摆姿输出脚顶 `vec.maxZ(foot_result.conformed)`（UBE `11.41` / 3BA `12.07`，双向路线对称），`FOOT_REGION_BAND` 由 `4.0` 收紧至 `2.0`，消除脚踝盲区并保持 `fitting` / `slider` / `clipping_pipeline` 口径一致。
- **验证记录**：
  - `zig build check --summary all`：24/24 步、87/87 单测通过（含 `fmt-check` 与新增 [shoe.zig](src/converter/detectors/shoe.zig) 单元测试，已登记至 [src/converter/tests.zig](src/converter/tests.zig)）；`tests/python/check_bindings.py`：7/7 通过。
  - 5 套鞋类真机定量回归（`ReleaseFast`，`fix_clipping = 50`）：
    - `Sangria Boots`：`3_shoes -> Feet` `min_sd -0.048 -> +0.090`（0 穿模），`3_shoes_pannel -> Feet` `min_sd -0.073 -> +0.098`（面板内脚穿出 `28 -> 0`），`3_shoes -> UBE Body (11.2..30)` `min_sd -0.098 -> +0.053`（0 穿模）；`decal`/`decal2` 与主体 `max_diff = 0.000000`、`3_shoes min_z = -5.2341` 精确接地、滑块行严格对齐（`65/65` 与 `23/23`）。
    - `BDOR Kharoxia Shoes 3BA` / `BDOR Ynixtra Shoes 3BA` / `BDOR Coco Shoes` / `BDOR Sephia Shoes`：脚区与脚踝区全部 `0` 穿模（`min_sd ∈ [+0.024, +0.276]`），`Coco` 中位位移 `0.000` / P95 `0.131` 无膨胀，全员接地 `min_z` 零偏移。
  - 5 套盔甲真机回归（`ahz` / `Dwarven` / `Iron` / `Vampire` / `Wolf`）：5/5 成功，零回归。
- **关联文件**：
  - [src/foundation/vec.zig](src/foundation/vec.zig)
  - [src/converter/algos/clipping_fix.zig](src/converter/algos/clipping_fix.zig)
  - [src/converter/algos/fitting.zig](src/converter/algos/fitting.zig)
  - [src/converter/detectors/shoe.zig](src/converter/detectors/shoe.zig)
  - [src/converter/stages/geometry_stage.zig](src/converter/stages/geometry_stage.zig)
  - [src/converter/stages/finalize.zig](src/converter/stages/finalize.zig)
  - [src/converter/pipeline.zig](src/converter/pipeline.zig)
  - [src/converter/tests.zig](src/converter/tests.zig)

---

### ISSUE-010
- **标题**：配置 `UBE 2.0 Uni_everything`（或自定义/改名参考）时转换直接失败（`NoPartShapes`）
- **状态**：已修复（已通过全仓单测、Python 绑定、5 种名称形式 `smoke` 与真机转换验证）
- **涉及资产与复现条件**：
  - Mod / Outfit / Shape：`UBE Conversion references` 中的 `UBE 2.0 Uni_everything`（NIF 内形状名为 `UBE_Uni_everything`）、`UBE 2.0 Uni_everything+string`（NIF 内形状名为 `UBE_Uni_everything+string`），以及任何用户自定义、新增或改名的参考模板
  - 配置与预设：`converter.toml` 中设置 `ref = "UBE 2.0 Uni_everything"` 后执行 `outfit2ube run`
- **现象**：
  - `outfit2ube run` 在初始化 `Converter` 时立刻以 `NoPartShapes` 失败，整个 Mod 0 件成功。
- **根因**：
  1. [src/recipes/ube/refs.zig](src/recipes/ube/refs.zig) 过去采用静态路径模板硬编码假设：`RefTemplates\UBE 2.0 TBD and 3BA conversion sliders\{name}.osp`、`ShapeData\{name}\{name}.nif`、`ShapeData\{name}\{name}.osd` 且 NIF 内部形状名必须等于 `{name}`；
  2. 官方 `UBE 2.0 Uni_everything.nif` 实际形状名为 `UBE_Uni_everything`，导致 `bundle.loadSegment` 调用 `file.shapeByName("UBE 2.0 Uni_everything")` 返回 `null` 并抛 `error.NoPartShapes`；同理任何用户自定义、改名或放在其他子目录的参考都会直接失效。
- **修复方案（体系化重构）**：
  1. **新增 BodySlide 动态参考目录模块 [src/bodyslide/ref_catalog.zig](src/bodyslide/ref_catalog.zig)**（复用于 [src/foundation/fs.zig](src/foundation/fs.zig) 新增的 `walkDirFiles`）：
     - 递归扫描 `UBE Conversion references\CalienteTools\Bodyslide` 下的 `RefTemplates\*.xml`、`RefTemplates\**\*.osp`、`SliderSets\**\*.osp` 及模板额外引用的 `.osp`；
     - 从 OSP 本身读取真实 `<DataFolder>`、`<SourceFile>`（NIF）、`<Shape target>`、`<Slider><Data>`（本地/非本地 OSD）与 `<SliderSet name>`；
     - 按确定性 5 级优先级（每级先精确、再大小写不敏感，且校验 NIF 磁盘存在）解析名称：Template 显示名 → `<SliderSet name>` → `.osp` 文件名 stem → `<DataFolder>` → `<Shape target>`。
  2. **多 SliderSet / 多形状精确滑块读取（[route.zig](src/converter/route.zig)、[bundle.zig](src/converter/bundle.zig)、[osp.zig](src/converter/formats/osp.zig)）**：
     - `route.Segment` 新增可选 `sliders_set`，`osp.readSliders` 改为接收 `SliderQuery{ folder, set_name, target_shape }`，支持单 `.osp` 内多 `<SliderSet>` 与多 `<Shape>` 精确匹配。
  3. **收口 [src/recipes/ube/refs.zig](src/recipes/ube/refs.zig) 与增量指纹（[app/main_ube.zig](app/main_ube.zig)）**：
     - 移除 `validateReference`、`initUnchecked` 及硬编码子目录，统一通过 `Paths.init` 动态解析；查找失败时在日志中列出实际扫描到的全部可用参考名；`hashRefAssets` 改为对动态解析出的真实 `nif`/`osd`/`osp`/`shape`/`sliders_set` 计算指纹。
- **验证记录**：
  - `zig build check --summary all`：24/24 步全部通过（含 `fmt-check` 与新增 [src/bodyslide/ref_catalog.zig](src/bodyslide/ref_catalog.zig) 5 级查找/多集合/非本地 OSD 单测、[src/converter/error_path_tests.zig](src/converter/error_path_tests.zig) 多集合多形状滑块单测）；
  - `tests/python/check_bindings.py`：7/7 通过；
  - `zig build smoke` 5 种写法全部 `INIT OK`：`UBE 2.0 Uni_everything`、`11 UBE 2.0 Uni_smoothed_details`（XML 模板显示名）、`UBE_Uni_everything`（Shape 名）、`UBE 2.0 Uni_everything+string`、`UBE SE 2.0 Uni_All`；
  - `ReleaseFast` `outfit2ube.exe` 端到端转换 `Sangria Boots`（`--ref-name "UBE 2.0 Uni_everything"`）：1/1 成功，208/209 滑块全部正常载入；非法名称正确返回 `InvalidReference` 并打印全部已扫描参考清单。
- **关联文件**：
  - [src/foundation/fs.zig](src/foundation/fs.zig)
  - [src/bodyslide/ref_catalog.zig](src/bodyslide/ref_catalog.zig)
  - [src/bodyslide/tests.zig](src/bodyslide/tests.zig)
  - [src/converter/route.zig](src/converter/route.zig)
  - [src/converter/bundle.zig](src/converter/bundle.zig)
  - [src/converter/formats/osp.zig](src/converter/formats/osp.zig)
  - [src/converter/error_path_tests.zig](src/converter/error_path_tests.zig)
  - [src/recipes/ube/refs.zig](src/recipes/ube/refs.zig)
  - [src/recipes/ube/model.zig](src/recipes/ube/model.zig)
  - [app/main_ube.zig](app/main_ube.zig)
  - [build.zig](build.zig)

---

### ISSUE-011
- **标题**：输出目录/文件名可能带尾随空格导致 Windows 无法打开或删除目录，且跳过头部件会残留空 `ShapeData` 目录
- **状态**：已修复（已通过全仓单测、Python 绑定与 `Somewhere in Between - 3BA Clothes` 全量真机审计）
- **涉及资产与复现条件**：
  - Mod / Outfit：`Somewhere in Between - 3BA Clothes` → `DH 3BA Necromancer Robe.osp` 中存在带尾随空格的 `<SliderSet name="DH 3BA Necromancer Hood ">`（以及任何含尾随空格/点、非法字符、保留名或 `mod_dir` 带尾部斜杠的场景）
- **现象**：
  - Zig 在 Windows 上通过 NT 原生 `NtCreateFile`（`\??\...`）建目录，不会像 Win32 API 那样自动剥离尾随空格/点，因此直接创建出字面末尾带空格的 NTFS 目录（如 `ShapeData\[UBE] DH 3BA Necromancer Robe - DH 3BA Necromancer Hood `），导致资源管理器、BodySlide、MO2 等 Win32 程序无法打开或删除（`0x80070003`）；
  - 同时 `pipeline.zig` 在 `HeadPiece` 判定前即调用 `createDirPath`，使每个被跳过的头部件都会在 `ShapeData\` 下残留空目录。
- **根因**：
  1. `output.Paths.plan` 与 `recipe_plan.planWork` 对 `data_folder` 均未做路径段清洗，直接把源 OSP 的 `<DataFolder>` / `<SliderSet name>` 拼入 `ShapeData\{folder}`；
  2. `osp.safe` 仅替换非法字符，未剥离首尾空白、尾部空格与 `.` 也未拦截 Windows 保留设备名（`CON`/`NUL`/`COM1` 等）；`osp.writeGroup` 未清洗 `group_file`；
  3. `fpath.splitPath` / `baseName` 未忽略尾部斜杠，当 `mod_dir` 末尾带 `\` 时 `label` 会退化为带尾随空格的 `"[UBE] "`；
  4. 写盘逻辑分散在 `pipeline.zig` / `osp.zig` / `osd.zig` / `state.zig` / `main_*.zig`，缺乏统一的输出路径安全门禁与原子写盘；`pipeline.zig` 过早建目录。
- **修复方案（体系化重构）**：
  1. **Foundation 单一路径清洗与安全写盘门禁（[path.zig](src/foundation/path.zig)、[fs.zig](src/foundation/fs.zig)）**：
     - `splitPath` / `pathJoin` 规范尾部与混合分隔符；新增唯一清洗原语 `sanitizeSegment` / `finalizeSegment` / `sanitizeRelPath`（替换 Windows 非法字符与控制字符，剥离首尾空白与尾部全部空格/`.`，空串回落 `_`，拦截 `CON`/`PRN`/`AUX`/`NUL`/`COM1-9`/`LPT1-9`）；
     - 新增 `fs.validateOutputPath` / `fs.ensureDir` / `fs.writeFileAtomic`：所有写盘/建目录在 OS 边界强制校验每级路径段（防线兜底，遇到未清洗尾随空格/点立即返回 `error.UnsafePathComponent`）并通过 `.tmp` + `rename` 原子写盘。
  2. **转换器输出与全链路收口（[output.zig](src/converter/output.zig)、[osp.zig](src/converter/formats/osp.zig)、[osd.zig](src/converter/formats/osd.zig)、[pipeline.zig](src/converter/pipeline.zig)）**：
     - `osp.safe` 复用 `fpath.finalizeSegment`；`writeOspDoc` 先剥 `.osp` 再清洗；`writeGroup` 清洗 `group_file`；
     - `output.Paths.plan` 统一清洗并持有 `data_folder`，`buildSliderSet` 回写同一份 `paths.data_folder` 保证 XML `<DataFolder>` 与磁盘目录 100% 一致；
     - `pipeline.zig` 移除提前建目录（改为纯内存 `validateOutputPath`，由 `fs.writeFileAtomic` 在写 NIF 时惰性建目录），消除跳过头部件时的空目录残留。
  3. **配方与 CLI 入口一致性（[plan.zig](src/recipes/plan.zig)、[ube/model.zig](src/recipes/ube/model.zig)、[ba3/model.zig](src/recipes/ba3/model.zig)、[ba3/refs.zig](src/recipes/ba3/refs.zig)、[workspace.zig](app/workspace.zig)、[state.zig](app/state.zig)、[main_ube.zig](app/main_ube.zig)、[main_ba3.zig](app/main_ba3.zig)）**：
     - `planWork` 在重名去重前后统一清洗 `data_folder` 并修剪 `outfit_name`，同时保留原始 `source_set` 不破坏源 OSP zap/override 匹配；
     - `renameUbe` / `renameTo3ba` / `label` / `state.outputDirNonEmpty` / `workspace` 统一清洗与原子写盘。
- **验证记录**：
  - `zig build check --summary all`：24/24 步、104/104 单测通过（含新增 `path.sanitizeSegment`、`fs.validateOutputPath`、`planWork` 尾随空格碰撞单测）；
  - `tests/python/check_bindings.py`：7/7 通过；
  - 真机端到端转换 `Somewhere in Between - 3BA Clothes`（145 件成功、9 件头部件跳过）：产出 597 个目录与文件全部 0 尾随空格/点、145 份 `.osp` `<DataFolder>` 与磁盘 100% 一致、无空头部件目录残留，普通 Win32 删除正常通过。
- **关联文件**：
  - [src/foundation/path.zig](src/foundation/path.zig)
  - [src/foundation/fs.zig](src/foundation/fs.zig)
  - [src/converter/output.zig](src/converter/output.zig)
  - [src/converter/formats/osp.zig](src/converter/formats/osp.zig)
  - [src/converter/formats/osd.zig](src/converter/formats/osd.zig)
  - [src/converter/pipeline.zig](src/converter/pipeline.zig)
  - [src/recipes/plan.zig](src/recipes/plan.zig)
  - [src/recipes/ube/model.zig](src/recipes/ube/model.zig)
  - [src/recipes/ube/refs.zig](src/recipes/ube/refs.zig)
  - [src/recipes/ba3/model.zig](src/recipes/ba3/model.zig)
  - [src/recipes/ba3/refs.zig](src/recipes/ba3/refs.zig)
  - [app/workspace.zig](app/workspace.zig)
  - [app/state.zig](app/state.zig)
  - [app/main_ube.zig](app/main_ube.zig)
  - [app/main_ba3.zig](app/main_ba3.zig)

---

### ISSUE-012
- **标题**：单体重部件转换后被强制写成双体重（`GenWeights="true"`）且丢弃 `<OutputFile>` 属性，导致 SSEEdit 转换后的 ESP 找不到网格
- **状态**：已修复（已通过全仓单测、Python 绑定与 `outfit2ube` 四场景端到端验证）
- **涉及资产与复现条件**：
  - Mod / Outfit / Shape：任意声明 `GenWeights="false"`（或 `PreventMorphFile="true"` / `KeepZappedShapes="true"`）的源 OSP 部件（如发饰、饰品、头发碰撞体），以及 ESP 回落路径下 `ARMA.DNAM[3] == 0` 的单体重件（如 `ahzWaywardKnight` 的 `helmcrest.nif`）和 `ARMA.DNAM[3] == 2` 的双体重件
- **现象**：
  - 原本单体重的部件被强制写出 `GenWeights="true"`，BodySlide 构建产出 `<name>_0.nif` + `<name>_1.nif`，而 SSEEdit 转换的 ESP 仍指向单体重 `<name>.nif`，导致游戏内网格读取失败；
  - 同源问题：ESP 回落路径下双体重件（如 `cuirass_1.nif`）的 `defaultEsp` 未剥去 `_1`，导致 BodySlide 产出 `cuirass_1_0.nif` / `cuirass_1_1.nif`。
- **根因**：
  1. [src/converter/formats/osp.zig](src/converter/formats/osp.zig) 的 `writeSliderSet` 硬编码 `GenWeights="true"`、`PreventMorphFile="false"`、`KeepZappedShapes="false"`；
  2. [src/bodyslide/osp_read.zig](src/bodyslide/osp_read.zig) 的 `readSliderSets` 仅读取 `<OutputFile>` 文本，丢弃了全部 XML 属性；
  3. [src/discover/esp_index.zig](src/discover/esp_index.zig) 未读取 `ARMA.DNAM` 的女性体重开关位（`DNAM[3] & 0x02`）；
  4. [src/recipes/naming.zig](src/recipes/naming.zig) 的 `defaultEsp` 无条件只剥 `.nif`，未根据双/单体重区分是否剥离 `_0`/`_1`。
- **修复方案（体系化接入）**：
  1. **中立契约层（[src/common/common.zig](src/common/common.zig)）**：新增 `OutputFileFlags{ gen_weights = true, prevent_morph_file = false, keep_zapped_shapes = false }` 并挂入 `OutputIdentity.flags`（与 `base` 语义耦合，使 `ube` / `ba3` 两条路线自动继承，零重复透传）；
  2. **BodySlide 协议读取（[src/bodyslide/osp_read.zig](src/bodyslide/osp_read.zig)、[build.zig](build.zig)）**：在 `readElementText` 前解析 `<OutputFile>` 的 `GenWeights` / `PreventMorphFile` / `KeepZappedShapes`（尊重原作者原始声明，缺省按协议默认值，集合结束时重置）；
  3. **发现层（[mesh_index.zig](src/discover/mesh_index.zig)、[osp_index.zig](src/discover/osp_index.zig)、[esp_index.zig](src/discover/esp_index.zig)、[discover/plan.zig](src/discover/plan.zig)）**：OSP 优先并原样透传 `OspRef.output_flags`；ESP 读取 `ARMA.DNAM[3] & 0x02`（缺 `DNAM` 时回落 `_[01].nif` 后缀）写入 `EspRef.gen_weights`；`cloneOsp`/`cloneEsp` 完整拷贝；
  4. **配方与写出层（[naming.zig](src/recipes/naming.zig)、[recipes/plan.zig](src/recipes/plan.zig)、[output.zig](src/converter/output.zig)、[osp.zig](src/converter/formats/osp.zig)、[app/state.zig](app/state.zig)）**：`defaultOsp` 透传 `output_flags`；`defaultEsp` 仅在 `gen_weights == true` 时剥 `_0`/`_1`、单体重时保留文件名原貌（含作为编号的 `_1`）并置 `gen_weights = false`；`buildSliderSet` 与 `writeSliderSet` 按 `OutputFileFlags` 写出三个属性；`ENGINE_STATE_VERSION` 升至 `3` 自动刷新旧缓存。
- **验证记录**：
  - `zig build check --summary all`：24/24 步全部通过（含 `fmt-check` 与新增 `osp_read`、`osp_index`、`esp_index`、`discover/plan`、`recipes/naming`、`recipes/plan`、`converter/output`、`converter/formats/osp` 单测）；
  - `zig build -Doptimize=ReleaseFast`：48/48 步全部成功；
  - `tests/python/check_bindings.py`：7/7 通过；
  - `outfit2ube.exe` 四场景端到端验证通过：OSP 自定义三属性（`GenWeights="false" PreventMorphFile="true" KeepZappedShapes="true"`）、OSP 缺省属性、ESP 单体重编号文件（`hairpin_1.nif` → `hairpin_1` + `GenWeights="false"`）、ESP 双体重文件（`cuirass_1.nif` → `cuirass` + `GenWeights="true"`）。
- **关联文件**：
  - [build.zig](build.zig)
  - [src/common/common.zig](src/common/common.zig)
  - [src/bodyslide/osp_read.zig](src/bodyslide/osp_read.zig)
  - [src/discover/mesh_index.zig](src/discover/mesh_index.zig)
  - [src/discover/osp_index.zig](src/discover/osp_index.zig)
  - [src/discover/esp_index.zig](src/discover/esp_index.zig)
  - [src/discover/plan.zig](src/discover/plan.zig)
  - [src/discover/tests.zig](src/discover/tests.zig)
  - [src/recipes/naming.zig](src/recipes/naming.zig)
  - [src/recipes/plan.zig](src/recipes/plan.zig)
  - [src/converter/output.zig](src/converter/output.zig)
  - [src/converter/formats/osp.zig](src/converter/formats/osp.zig)
  - [app/state.zig](app/state.zig)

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
