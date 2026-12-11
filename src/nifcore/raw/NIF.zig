//! NIF 结构定义的汇总入口（每个类型一个同名文件）。
//!
//! 文件顶层字段即类型本身（Zig 的文件就是容器）；变长字段用切片表示，
//! 所以这些类型描述的是“字段读取顺序”，不是可 memcpy 的二进制镜像。
//! 例外：Ref/StringRef 是类型别名、BSVertexDesc 是 u64 位域，
//! 只能在同名文件里用 pub const 声明。

pub const Ref = @import("Ref.zig").Ref;
pub const StringRef = @import("StringRef.zig").StringRef;

pub const ExportString = @import("ExportString.zig");
pub const SizedString = @import("SizedString.zig");
pub const BlockTypeIndex = @import("BlockTypeIndex.zig").BlockTypeIndex;

pub const NiHeader = @import("NiHeader.zig");
pub const NiObjectNET = @import("NiObjectNET.zig");
pub const NiTransform = @import("NiTransform.zig");
pub const NiAVObject = @import("NiAVObject.zig");
pub const BoundingSphere = @import("BoundingSphere.zig");
pub const BSVertexDesc = @import("BSVertexDesc.zig").BSVertexDesc;
pub const BSTriShape = @import("BSTriShape.zig");
