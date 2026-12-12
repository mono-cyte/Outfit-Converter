//! BodySlide OSD 读写，移植自 nifly_env.read_osd 与 make_projects.write_osd。
//! OSD 文件只存滑块实际移动的顶点（稀疏），读取时统一展开成逐顶点稠密位移数组。

const std = @import("std");
const common = @import("common");
const foundation = @import("foundation");
const fs = foundation.fs;
const fpath = foundation.path;

pub const Error = error{
    NotOsd,
    TruncatedOsd,
    NameTooLong,
    TooManyVertices,
    TooManyEntries,
};

/// 一个滑块条目的稀疏表示：只存被该滑块移动过的顶点。
/// idx 与 delta 一一对应（顶点下标 u16 + 3×f32 位移），由 Document 统一持有。
/// OSD 源格式本身就是 f32；稠密 f64 展开按需由 `Document.dense` 完成（f32→f64 精确，数值零变化）。
pub const Entry = struct {
    name: []u8,
    idx: []u16,
    delta: [][3]f32,
};

const magic_bin = "\x00DSO";
const magic_text = "OSD\x00";

/// 已载入的 OSD 文档，拥有所有条目的 name/idx/delta 及外层切片。
/// 常驻内存 = 稀疏数据（接近文件体积）；稠密 f64 数组只在需要时按调用方 allocator 临时展开。
pub const Document = struct {
    allocator: std.mem.Allocator,
    entries: []Entry,
    nverts: usize, // 形状顶点数，dense() 展开时使用
    /// 名称 → entries 下标的哈希索引（首次出现优先，与旧线性扫描语义一致）。
    entry_index: std.StringHashMapUnmanaged(usize) = .empty,

    /// 读取 OSD 并保留稀疏表示，调用方用 deinit 释放。
    ///
    /// 文件布局（全部小端）：magic(4) + version(u32) + count(u32)，
    /// 随后每条记录为 name_len(u8) + name + nd(u16) + nd × (index(u16) + 3×f32)。
    /// 索引越界的记录由 dense() 忽略（numpy 版会抛异常，这里按损坏文件容错处理）。
    pub fn init(allocator: std.mem.Allocator, io: std.Io, path: []const u8, nverts: usize) !Document {
        // OSD 通常只有几百 KB，整文件读入后顺序解析，省去流式状态机。
        var fbuf: [4096]u8 = undefined;
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        var reader = file.reader(io, &fbuf);
        const buf = try reader.interface.allocRemaining(allocator, std.Io.Limit.limited(common.MAX_READ));
        defer allocator.free(buf);

        if (buf.len < 12) return error.TruncatedOsd;
        // 二进制版写 "\0DSO"，旧文本版写 "OSD\0"，两者都接受。
        const magic = buf[0..4];
        if (!std.mem.eql(u8, magic, magic_bin) and !std.mem.eql(u8, magic, magic_text)) return error.NotOsd;

        // version 字段（buf[4..8]）当前不参与判断。
        const count = std.mem.readInt(u32, buf[8..12], .little);
        if (count > std.math.maxInt(u16)) return error.TooManyEntries;

        var entries = try allocator.alloc(Entry, count);
        errdefer allocator.free(entries);

        // 解析中途失败时，已完成的条目也要释放。
        var filled: usize = 0;
        errdefer for (entries[0..filled]) |e| {
            allocator.free(e.name);
            allocator.free(e.idx);
            allocator.free(e.delta);
        };

        var pos: usize = 12;
        for (entries) |*entry| {
            if (pos >= buf.len) return error.TruncatedOsd;
            const nlen: usize = buf[pos];
            pos += 1;
            if (pos + nlen + 2 > buf.len) return error.TruncatedOsd;
            const name = try allocator.dupe(u8, buf[pos .. pos + nlen]);
            errdefer allocator.free(name);
            pos += nlen;

            const nd = std.mem.readInt(u16, buf[pos..][0..2], .little);
            pos += 2;
            const rec_size: usize = 14; // u16 index + 3 × f32
            if (pos + @as(usize, nd) * rec_size > buf.len) {
                return error.TruncatedOsd; // errdefer 负责释放 name
            }

            const idx = try allocator.alloc(u16, nd);
            errdefer allocator.free(idx);
            const delta = try allocator.alloc([3]f32, nd);
            errdefer allocator.free(delta);

            for (0..nd) |i| {
                idx[i] = std.mem.readInt(u16, buf[pos..][0..2], .little);
                const d0: f32 = @bitCast(std.mem.readInt(u32, buf[pos + 2 ..][0..4], .little));
                const d1: f32 = @bitCast(std.mem.readInt(u32, buf[pos + 6 ..][0..4], .little));
                const d2: f32 = @bitCast(std.mem.readInt(u32, buf[pos + 10 ..][0..4], .little));
                pos += rec_size;
                delta[i] = .{ d0, d1, d2 };
            }

            entry.* = .{ .name = name, .idx = idx, .delta = delta };
            filled += 1;
        }

        var entry_index: std.StringHashMapUnmanaged(usize) = .empty;
        errdefer entry_index.deinit(allocator);
        try entry_index.ensureTotalCapacity(allocator, @intCast(entries.len));
        for (entries, 0..) |e, ei| {
            const gop = entry_index.getOrPutAssumeCapacity(e.name);
            if (!gop.found_existing) gop.value_ptr.* = ei;
        }

        return .{ .allocator = allocator, .entries = entries, .nverts = nverts, .entry_index = entry_index };
    }

    /// 创建不含滑块条目的空文档。
    pub fn initEmpty(allocator: std.mem.Allocator) Document {
        return .{ .allocator = allocator, .entries = &.{}, .nverts = 0 };
    }

    /// 释放每个条目的 name/idx/delta 以及外层切片。
    pub fn deinit(self: *Document) void {
        self.entry_index.deinit(self.allocator);
        for (self.entries) |e| {
            self.allocator.free(e.name);
            self.allocator.free(e.idx);
            self.allocator.free(e.delta);
        }
        if (self.entries.len > 0) self.allocator.free(self.entries);
        self.* = undefined;
    }

    /// 按名字查找滑块条目（O(1) 哈希查找；未建索引时退回线性扫描以兼容字面量测试构造）。
    pub fn find(self: *const Document, name: []const u8) ?*const Entry {
        if (self.entry_index.count() > 0) {
            const idx = self.entry_index.get(name) orelse return null;
            return &self.entries[idx];
        }
        for (self.entries) |*e| {
            if (std.mem.eql(u8, e.name, name)) return e;
        }
        return null;
    }

    /// 把稀疏条目稠密展开成逐顶点 f64 位移；返回由 allocator 分配，调用方负责 free。
    /// 未受该滑块影响的顶点为 (0,0,0)；越界索引忽略（与旧稠密加载一致，后写覆盖先写）。
    pub fn dense(self: *const Document, e: *const Entry, allocator: std.mem.Allocator) ![]const [3]f64 {
        const out = try allocator.alloc([3]f64, self.nverts);
        self.denseInto(e, out);
        return out;
    }

    /// 同 dense，但写入调用方提供的 dst（长度必须 == nverts），零分配。
    pub fn denseInto(self: *const Document, e: *const Entry, dst: [][3]f64) void {
        @memset(dst, .{ 0, 0, 0 });
        for (e.idx, e.delta) |vi, d| {
            if (vi < self.nverts) dst[vi] = .{ d[0], d[1], d[2] };
        }
    }
};

/// 写 OSD 的输入条目：idx 与 diff 一一对应，只包含被该滑块移动过的顶点。
/// name/idx/diff 都由调用方持有，write 不接管所有权。
pub const OutEntry = struct {
    name: []const u8,
    idx: []const u32,
    diff: []const [3]f32,
};

/// 把若干滑块写成 BodySlide 能读的二进制 OSD。
///
/// 布局与 Document.init 对应：magic "\0DSO" + version 1 + 条目数，
/// 每条 name(u8 len) + 顶点数(u16) + (u16 索引, 3×f32) 记录。
/// 流式写：先写同目录临时文件，成功后 rename 原子覆盖目标，避免半写状态与全量缓冲。
pub fn write(allocator: std.mem.Allocator, io: std.Io, path: []const u8, entries: []const OutEntry) !void {
    if (entries.len > std.math.maxInt(u32)) return error.TooManyEntries;
    try fs.validateOutputPath(path);
    const parent = fpath.dirName(path);
    if (parent.len > 0) try fs.ensureDir(io, parent);

    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
    defer allocator.free(tmp_path);
    defer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};

    {
        var file = try std.Io.Dir.cwd().createFile(io, tmp_path, .{});
        defer file.close(io);
        var wbuf: [65536]u8 = undefined;
        var w = file.writerStreaming(io, &wbuf);
        const wi = &w.interface;

        try wi.writeAll(magic_bin);
        try putInt(wi, u32, 1);
        try putInt(wi, u32, @intCast(entries.len));

        for (entries) |e| {
            // 格式限制：名字长度 u8、单条顶点数 u16。
            if (e.name.len > std.math.maxInt(u8)) return error.NameTooLong;
            if (e.idx.len != e.diff.len) return error.TruncatedOsd;
            if (e.idx.len > std.math.maxInt(u16)) return error.TooManyVertices;

            try wi.writeByte(@intCast(e.name.len));
            try wi.writeAll(e.name);
            try putInt(wi, u16, @intCast(e.idx.len));

            for (e.idx, e.diff) |vi, d| {
                if (vi > std.math.maxInt(u16)) return error.TooManyVertices;
                try putInt(wi, u16, @intCast(vi));
                // f32 以位模式写入，避免任何精度转换。
                try putInt(wi, u32, @bitCast(d[0]));
                try putInt(wi, u32, @bitCast(d[1]));
                try putInt(wi, u32, @bitCast(d[2]));
            }
        }
        try w.flush();
    }

    try std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), path, io);
}

/// 按小端把一个整数写入 Writer。
fn putInt(w: *std.Io.Writer, comptime T: type, value: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try w.writeAll(&bytes);
}

test "OSD writer rejects a vertex index outside the u16 format range" {
    const io = std.testing.io;
    const path = "test_osd_index_overflow.osd";
    const indices = [_]u32{65_536};
    const deltas = [_][3]f32{.{ 1, 0, 0 }};
    const entries = [_]OutEntry{.{ .name = "Overflow", .idx = &indices, .diff = &deltas }};
    try std.testing.expectError(error.TooManyVertices, write(std.testing.allocator, io, path, &entries));
}

test "Document.dense: 清零、越界忽略且重复索引后写覆盖先写" {
    var indices = [_]u16{ 1, 9, 1 };
    var deltas = [_][3]f32{ .{ 1, 2, 3 }, .{ 9, 9, 9 }, .{ -1, -2, -3 } };
    var entries: [0]Entry = .{};
    var entry = Entry{ .name = @constCast("Pulse"), .idx = &indices, .delta = &deltas };
    const doc = Document{ .allocator = std.testing.allocator, .entries = &entries, .nverts = 4 };

    const dense = try doc.dense(&entry, std.testing.allocator);
    defer std.testing.allocator.free(dense);
    try std.testing.expectEqual(@as(usize, 4), dense.len);
    try std.testing.expectEqual([3]f64{ 0, 0, 0 }, dense[0]);
    try std.testing.expectEqual([3]f64{ -1, -2, -3 }, dense[1]);
    try std.testing.expectEqual([3]f64{ 0, 0, 0 }, dense[2]);
    try std.testing.expectEqual([3]f64{ 0, 0, 0 }, dense[3]);

    var dst: [4][3]f64 = undefined;
    doc.denseInto(&entry, &dst);
    for (dense, dst) |expected, actual| try std.testing.expectEqual(expected, actual);
}
