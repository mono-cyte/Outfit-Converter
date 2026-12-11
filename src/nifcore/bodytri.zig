//! BODYTRI 定位与失效：在 raw NIF 缓冲区中就地查找/改写 BODYTRI 的 NiStringExtraData。
//! 只依赖 SkyrimNIF；改写由上层 nif.save() 保存。

const std = @import("std");
const SkyrimNIF = @import("SkyrimNIF.zig");

/// 可能作为 BODYTRI 宿主的块类型集合（comptime 常量表）。
/// 这些块都以 NiObjectNET 布局开头，Extra Data List 里可能挂着 NiStringExtraData。
const OWNERS = std.StaticStringMap(void).initComptime(.{
    .{ "BSTriShape", {} },
    .{ "BSDynamicTriShape", {} },
    .{ "NiTriShape", {} },
    .{ "BSSubIndexTriShape", {} },
    .{ "NiNode", {} },
    .{ "BSFadeNode", {} },
});

/// 判断一个块类型是否属于 BODYTRI 宿主集合（集合内成员都以 NiObjectNET 开头）。
/// - block_type：块类型字符串（例如 "BSTriShape"）。
/// 返回：true 表示需要扫描其 Extra Data List。
fn isOwner(block_type: []const u8) bool {
    return OWNERS.has(block_type);
}

/// BODYTRI 条目的定位信息。
const Entry = struct {
    extra: usize, // NiStringExtraData 块下标
    value_index: i32, // Value 字符串下标，-1 表示没有值
};

/// 扫描全部块，按“宿主块下标 → Extra Data List 内顺序”返回 BODYTRI 条目。
///
/// 判定链（与 Python bodytri.entries 一致）：
///   宿主块类型 ∈ OWNERS
///   → NiObjectNET 前缀的 Extra Data List 中的引用
///   → 引用块类型为 NiStringExtraData
///   → 该块 Name 字符串等于 "BODYTRI"
///
/// 只读，不修改缓冲区。越界或非法引用一律当作“不是 BODYTRI”跳过：
/// 损坏文件得到的是更短甚至空的列表，而不是错误。
///
/// 返回的切片由调用者 free；其中 value 指向 nif.header.niheader.strings，
/// 生命周期与 nif 相同，不能比 nif 活得更久。
fn entries(allocator: std.mem.Allocator, nif: *const SkyrimNIF) ![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    errdefer out.deinit(allocator);

    const blocks = nif.header.block_types_by_block;
    const offsets = nif.header.block_offsets;
    const strings = nif.header.niheader.strings;

    for (blocks, 0..) |block_type, bi| {
        if (!isOwner(block_type)) continue;

        // NiObjectNET 前缀：Name(i32) + Extra Data List 数量(u32) + 引用(i32[])
        var r: std.Io.Reader = .fixed(nif.buf);
        r.seek = offsets[bi];
        _ = r.takeInt(i32, .little) catch continue; // Name：此处不需要
        const count = r.takeInt(u32, .little) catch continue;
        if (count > 256) continue;

        // 引用数组紧跟在数量之后，由 Reader 顺序读取；越界即中断本块的扫描。
        for (0..count) |_| {
            const ref = r.takeInt(i32, .little) catch break;
            if (ref >= 0) {
                const extra: usize = @intCast(ref);
                if (extra < blocks.len) {
                    if (std.mem.eql(u8, blocks[extra], "NiStringExtraData")) {
                        // NiStringExtraData：Name(i32) + Value(i32)，两者都是字符串表下标
                        var r_ex: std.Io.Reader = .fixed(nif.buf);
                        r_ex.seek = offsets[extra];
                        const name_index = r_ex.takeInt(i32, .little) catch continue;
                        const value_index = r_ex.takeInt(i32, .little) catch continue;

                        const name_at = std.math.cast(usize, name_index) orelse continue;
                        if (name_at < strings.len) {
                            if (!std.mem.eql(u8, strings[name_at], "BODYTRI")) continue;

                            try out.append(allocator, .{
                                .extra = extra,
                                .value_index = value_index,
                            });
                        }
                    }
                }
            }
        }
    }

    return out.toOwnedSlice(allocator);
}

/// 工程侧：把每条 BODYTRI 的 Name 指向它自己的 Value 字符串，使它不再是 BODYTRI
/// （Value 为 -1 时 Name 也变成 -1）。之后 BodySlide 构建时只会写入唯一的身体形态条目。
/// 每条只改 4 字节，其余字节不动；返回改写的条目数，保存由调用方调用 nif.save()。
pub fn neutralizeSource(allocator: std.mem.Allocator, nif: *SkyrimNIF) !usize {
    const ents = try entries(allocator, nif);
    defer allocator.free(ents);

    for (ents) |e| writeInt32(nif, nif.header.block_offsets[e.extra], e.value_index);
    return ents.len;
}

// 就地写入一个 i32；offset 已由 entries 的读取保证在缓冲区内。
fn writeInt32(nif: *SkyrimNIF, offset: usize, value: i32) void {
    std.mem.writeInt(i32, nif.buf[offset..][0..4], value, .little);
}
