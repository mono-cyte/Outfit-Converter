//! nif.xml: BlockTypeIndex —— 头部中每个块对应的类型名表索引。
//!
//! 官方定义为 16 位整数（basic 类型），不是位域：
//!   低 15 位：Block Types 数组下标（读取时与 0x7FFF 掩码）
//!   最高位 ：PhysX 块类型标志
//!            （官方原文：The upper bit appears to be a flag used for PhysX block types.）
//!
//! 位域无法写成文件顶层字段，故保留具名 packed struct，并提供互转与掩码辅助。

pub const BlockTypeIndex = packed struct(u16) {
    block_type: u15, // Block Types 数组下标
    physx: u1,
};
