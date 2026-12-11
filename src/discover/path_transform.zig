//! 路径词法基础与路径变换函数类型。
//!
//! 本文件只依赖 std：
//! - `canonicalPath` 是唯一的词法规范化实现（`/`→`\`、去前后分隔符、剥开头一个 `meshes\`）；
//! - `PathFn` 是路径变换的普通函数指针。**契约**：入参恒为 canonical logical path，
//!   返回值也必须是 canonical logical path。本库**不再**对返回值做二次规范化，
//!   脏输出（`/`、前后分隔符、`meshes\` 前缀）由调用者负责。
//!
//! 文件/目录的语义差异不进入函数签名：`PathFn` 只吃一个路径切片。
//! 目录变换（如 OSP 的 OutputPath）可以返回空串表示「输出落在 meshes 根」，
//! 这是字段级契约，由各消费字段的文档说明，而非运行时参数。

const std = @import("std");

// ------------------------------------------------------------------ 词法基础

const meshes_prefix = "meshes\\";

/// 把任意声明路径规范为 canonical logical path：
/// `/`→`\`、去前导分隔符、剥开头一个 `meshes\`、去结尾分隔符。
/// 保留原始大小写、扩展名、重量后缀与首尾空白（不 trim 空白）。
/// 返回新分配切片，归 `allocator` 所有。
pub fn canonicalPath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.ensureTotalCapacity(allocator, path.len);
    for (path) |c| buf.appendAssumeCapacity(if (c == '/') '\\' else c);

    var start: usize = 0;
    while (start < buf.items.len and buf.items[start] == '\\') start += 1;
    if (std.ascii.startsWithIgnoreCase(buf.items[start..], meshes_prefix)) {
        start += meshes_prefix.len;
        // malformed `meshes\\x`：剥掉前缀后的前导分隔符也不应留在 canonical 结果里。
        while (start < buf.items.len and buf.items[start] == '\\') start += 1;
    }

    var end = buf.items.len;
    while (end > start and buf.items[end - 1] == '\\') end -= 1;

    return allocator.dupe(u8, buf.items[start..end]);
}

// ------------------------------------------------------------------ 变换函数类型

/// 路径变换函数：`f(allocator, canonical_path) -> canonical_path'`。
///
/// **契约（由顶级调用者实现并保证）**：
/// - 入参 `path` 恒为 canonical logical path（`canonicalPath` 的产物）；
/// - 返回值必须也是 canonical logical path；
/// - 本库**不再**对返回值做 `canonicalPath` 二次规范化，因此禁止返回含 `/`、
///   前导/结尾分隔符或 `meshes\` 前缀的脏输出，否则会污染 key finalize / 命名 / base 拼接。
///
/// 常见实现：直接在入参上做前缀/后缀切片（切片自 canonical 输入，天然 canonical），
/// 或 `allocator.dupe` / `allocPrint` 一个保持 canonical 形式的字符串。
///
/// 目录变换（如 OSP 的 OutputPath）可以返回空串，表示「输出落在 meshes 根」；
/// 文件变换（完整文件路径）通常不应返回空串。这一差异由消费字段的文档约定。
pub const PathFn = *const fn (allocator: std.mem.Allocator, path: []const u8) anyerror![]const u8;

/// 恒等路径变换：原样返回入参（借用，不分配）。入参已 canonical，故返回值也 canonical。
pub fn identityPath(allocator: std.mem.Allocator, path: []const u8) anyerror![]const u8 {
    _ = allocator;
    return path;
}
