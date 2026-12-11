//! nif.xml: SizedString —— 带 u32 长度前缀的字符串（块类型名表、字符串表使用）。
//!
//! 文件布局：
//!   Length   u32
//!   Content  Length 字节（不含结尾符）

length: u32,
content: []const u8,
