//! nif.xml: NiObjectNET —— 所有 NIF 对象的基类。
//!
//! 文件字段顺序：
//!   Name             StringRef (i32)
//!   Extra Data List  u32 数量，随后跟该数量个 Ref
//!   Controller       Ref (i32)
//!
//! Extra Data List 长度可变，故本类型描述的是“读取顺序”，不是定长二进制镜像：
//! 解析时先读数量，再读对应个数的 Ref。

const StringRef = @import("StringRef.zig").StringRef;
const Ref = @import("Ref.zig").Ref;

name: StringRef,
extra_data: []align(1) const Ref,
controller: Ref,
