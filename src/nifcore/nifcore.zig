//! NIF 核心聚合子库：将 `SkyrimNIF` 与 `bodytri` 通过单一 `@import("nifcore")` 暴露。
//!
//! ## 子库定位（对标 `nifly` 的 Zig 原生语义化 NIF 库）
//! `SkyrimNIF` 旨在逐步成长为独立可维护的 Zig NIF 子库，以更完整、符合人类直觉的
//! 强类型语义数据结构替代 C++ `nifly` 的黑盒接口。
//!
//! ## 命名约定
//! - 表示核心二进制结构体/类型句柄的文件沿用 Zig 类型命名习惯采用 `PascalCase.zig`
//!   （`SkyrimNIF.zig`、`raw/NiHeader.zig`、`raw/BSTriShape.zig` 等）；
//! - 面向功能/算法的模块文件采用 `snake_case.zig`（`nifcore.zig`、`bodytri.zig`、`tests.zig`）。
//!
//! ## 能力对照与迁移路线（当前与 `nifly` 并存）
//! - `SkyrimNIF` 已原生覆盖：Header 解析、块偏移/类型索引、形状枚举、双副本顶点位置原地读写
//!   （`BSTriShape` + `NiSkinPartition`）、顶点 Alpha 掩码读取、局部↔全局坐标/增量换算、
//!   包围球重算、BODYTRI 原地中和。
//! - 暂由 `nifly` 承担（待按独立 round-trip 门禁逐步迁入 `SkyrimNIF`）：
//!   形状深拷贝与嫁接（graft）、骨骼/蒙皮权重重写、BSDismember 分区读写、着色器与纹理路径编辑、
//!   块增删与完整序列化。

pub const skyrimnif = @import("SkyrimNIF.zig");
pub const bodytri = @import("bodytri.zig");
