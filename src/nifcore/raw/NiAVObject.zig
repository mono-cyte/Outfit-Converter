//! nif.xml: NiAVObject —— 场景图节点（继承 NiObjectNET）。
//!
//! 文件字段顺序：
//!   NiObjectNET 的全部字段（Name / Extra Data List / Controller）
//!   Flags             u32（Skyrim SE 布局；更早的版本为 u16）
//!   Transform         NiTransform（52B）
//!   Collision Object  Ref

const NiObjectNET = @import("NiObjectNET.zig");
const NiTransform = @import("NiTransform.zig");
const Ref = @import("Ref.zig").Ref;

net: NiObjectNET,
flags: u32,
transform: NiTransform,
collision_object: Ref,
