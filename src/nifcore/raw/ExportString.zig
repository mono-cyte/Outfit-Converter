//! nif.xml: ExportString —— 带 u8 长度前缀的导出字符串。
//!
//! 文件布局：
//!   Length   u8
//!   Content  Length 字节（不含结尾符）

length: u8,
content: []const u8,
