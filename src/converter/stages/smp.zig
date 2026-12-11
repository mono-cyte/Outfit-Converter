//! HDT-SMP 检测与安全网：识别 NIF 的 SMP 标记、读内嵌物理 XML、找出「有质量但未被约束」的骨骼。
//! XML 只覆盖 SMP 实际用到的子集（bone-default/bone/per-*-shape/constraint），
//! 解析失败时不阻断转换，由调用方决定保守策略。

const std = @import("std");
const common = @import("common");
const foundation = @import("foundation");
const fpath = foundation.path;
const log = foundation.log;
const re = foundation.regex;
const text_mod = foundation.text;
const nifly = @import("nifly");
const xml = @import("xml");
const osp = @import("../formats/osp.zig");

/// SMP 物理 XML 的固定标记；Python 用同一字符串判断 NIF 是否带 SMP。
const MARK = "HDT Skinned Mesh Physics Object";

/// 一个形状的骨骼名列表。name 与 bones（及其内部骨骼字符串）都由 allocator 拥有，
/// 用 freeShapeBones 释放（或交由 arena 随 deinit 回收）。保留 [:0]u8 以便正确释放。
pub const ShapeBones = struct { name: [:0]u8, bones: [][:0]u8 };
/// 解析 SMP XML 时"未约束但带质量"的 (形状, 骨骼) 组合，是 SMP 安全网的判定依据。
/// 这些组合会在转换后出现，说明权重写入引入了新的自由刚体。
pub const Falling = struct { shape: []const u8, bone: []const u8 };

/// 判断读取到的 NIF 文件内容（完整二进制）中是否含 HDT-SMP 标记字符串。
pub fn hasSmp(buf: []const u8) bool {
    return std.mem.indexOf(u8, buf, MARK) != null;
}

/// 找出 NIF 内嵌的物理 XML 相对路径（meshes 之后的部分，'\' 分隔）。
/// 只在检测到 SMP 标记时扫描；找不到时返回 null。
pub fn xmlRel(allocator: std.mem.Allocator, buf: []const u8) !?[]u8 {
    if (!hasSmp(buf)) return null;
    const span = (try re.findSpan("[\\x20-\\x7e]+\\.xml", .bytes_ignore_case, buf)) orelse return null;
    const raw = buf[span.start..span.end];
    const s = (try re.findGroup1("(?:^|.*[/\\\\])meshes[/\\\\]+(.+)$", .ignore_case, raw)) orelse
        re.stripPrefix("^[/\\\\]+", .sensitive, raw);
    if (s.len == 0) return null;

    const out = try allocator.dupe(u8, s);
    for (out) |*c| {
        if (c.* == '/') c.* = '\\';
    }
    return out;
}

/// 向上查找 loose XML 的最大层数。
const MAX_XML_SEARCH_DEPTH: usize = 8;

/// 从 NIF 所在目录向上最多 MAX_XML_SEARCH_DEPTH 层找 `<祖先>\meshes\<rel>` 的 loose 文件。
pub fn findLooseXml(
    allocator: std.mem.Allocator,
    io: std.Io,
    nif_path: []const u8,
    rel: []const u8,
) !?[]u8 {
    var dir = try allocator.dupe(u8, fpath.dirName(nif_path));
    errdefer allocator.free(dir);
    var depth: usize = 0;
    while (depth < MAX_XML_SEARCH_DEPTH) : (depth += 1) {
        const cand = try fpath.pathJoin(allocator, &.{ dir, "meshes", rel });
        if (std.Io.Dir.cwd().readFileAlloc(io, cand, allocator, std.Io.Limit.limited(common.MAX_READ))) |data| {
            allocator.free(data);
            allocator.free(dir);
            return cand;
        } else |_| {
            allocator.free(cand);
        }
        const parent = fpath.dirName(dir);
        if (parent.len == 0 or std.mem.eql(u8, parent, dir)) break;
        const next = try allocator.dupe(u8, parent);
        allocator.free(dir);
        dir = next;
    }
    allocator.free(dir);
    return null;
}

/// 从已打开的 nifly.File 读取所有形状及其骨骼名。
pub fn shapeBonesFile(allocator: std.mem.Allocator, file: *nifly.File) ![]ShapeBones {
    const shapes = try file.shapes(allocator);
    defer allocator.free(shapes);

    const out = try allocator.alloc(ShapeBones, shapes.len);
    var filled: usize = 0;
    errdefer freeShapeBones(allocator, out, filled);

    for (shapes, 0..) |s, i| {
        const name = try s.name(allocator);
        errdefer allocator.free(name);
        const names = try s.boneNames(allocator);
        defer allocator.free(names); // 外层数组；内部字符串已借给 bones
        const bones = try allocator.alloc([:0]u8, names.len);
        @memcpy(bones, names);
        out[i] = .{ .name = name, .bones = bones };
        filled += 1;
    }
    return out;
}

/// 从缓冲区读取所有形状及其骨骼名。
pub fn shapeBonesBuffer(allocator: std.mem.Allocator, buf: []const u8) ![]ShapeBones {
    var file = try nifly.File.openBuffer(buf);
    defer file.deinit();
    return shapeBonesFile(allocator, &file);
}

/// 释放 shapeBones 的部分/全部结果：`filled` 之前的元素已初始化，外层数组始终整体释放。
fn freeShapeBones(allocator: std.mem.Allocator, out: []ShapeBones, filled: usize) void {
    for (out[0..filled]) |sb| {
        allocator.free(sb.name);
        for (sb.bones) |b| allocator.free(b);
        allocator.free(sb.bones);
    }
    allocator.free(out);
}

const Frame = struct {
    kind: enum { bone, bone_default },
    attrs: []const osp.Attr,
    mass: ?f64 = null,
};

/// 解析 SMP XML，返回所有"有质量但未被约束"的 (形状,骨骼) 组合。
/// 形状名不在本次 NIF 中时忽略；XML 结构异常时尽量继续，返回能确定的部分。
pub fn falling(
    allocator: std.mem.Allocator,
    text: []const u8,
    shapes: []const ShapeBones,
) ![]Falling {
    // 标签属性只在解析期间使用，用局部 arena 收口，避免每帧手工释放。
    var tag_arena_state = std.heap.ArenaAllocator.init(allocator);
    defer tag_arena_state.deinit();
    const tag_allocator = tag_arena_state.allocator();

    var templates = std.StringHashMap(f64).init(allocator);
    defer templates.deinit();
    var mass = std.StringHashMap(f64).init(allocator);
    defer mass.deinit();
    var held = std.StringHashMap(void).init(allocator);
    defer held.deinit();
    var auto: std.ArrayList(Falling) = .empty;
    defer auto.deinit(allocator);
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(allocator);

    var default: f64 = 0;

    // 用外部 XML 库（Reader）流式解析：bone/bone-default 维护帧栈，
    // <mass> 文本赋给当前帧，shape/constraint 标签即时处理。
    // XML 结构异常时中止解析，返回已确定的部分（不阻断转换）。
    var sr: xml.Reader.Static = .init(allocator, text, .{});
    defer sr.deinit();
    const reader = &sr.interface;

    while (true) {
        const node = reader.read() catch |err| switch (err) {
            error.MalformedXml, error.ReadFailed => break,
            else => |e| return e,
        };
        switch (node) {
            .eof => break,
            .element_start => {
                const name = reader.elementName();

                if (std.mem.eql(u8, name, "mass")) {
                    // readElementText 读到 </mass> 为止（解码实体/CDATA），返回 reader 拥有的内存，
                    // 仅在下次 reader 调用前有效，故当即 trim + 解析。
                    const raw = reader.readElementText() catch |err| switch (err) {
                        error.MalformedXml, error.ReadFailed => break,
                        else => |e| return e,
                    };
                    if (stack.items.len > 0) {
                        const t = std.mem.trim(u8, raw, " \t\r\n");
                        if (std.fmt.parseFloat(f64, t)) |v| {
                            if (!std.math.isNan(v)) stack.items[stack.items.len - 1].mass = v;
                        } else |_| {}
                    }
                    continue;
                }

                if (isBoneTag(name)) {
                    // 属性值由 reader 拥有、下次调用即失效，而帧会跨多次 read 存活，故复制进 arena。
                    const frame = Frame{
                        .kind = if (std.mem.eql(u8, name, "bone")) .bone else .bone_default,
                        .attrs = try osp.readAttrs(tag_allocator, reader),
                    };
                    // 自闭合标签（<bone/>）由 Reader 紧接着发射 element_end，
                    // 统一在 end 处弹栈完成，不在这里特判。
                    try stack.append(allocator, frame);
                    continue;
                }

                if (isShapeTag(name)) {
                    // name 属性仅当次比较用，借用 reader 内存即可。
                    const sname = if (reader.attributeIndex("name")) |i|
                        try reader.attributeValue(i)
                    else
                        null;
                    if (sname) |sn| {
                        for (shapes) |sb| {
                            if (!std.mem.eql(u8, sb.name, sn)) continue;
                            for (sb.bones) |b| {
                                if (mass.contains(b)) continue;
                                try mass.put(b, default);
                                if (default > 0) try auto.append(allocator, .{ .shape = sb.name, .bone = b });
                            }
                        }
                    }
                    continue;
                }

                if (isConstraintTag(name)) {
                    // bodyA/bodyB 要存入 held 跨 read 存活，复制进 arena。
                    if (reader.attributeIndex("bodyA")) |i| {
                        try held.put(try tag_allocator.dupe(u8, try reader.attributeValue(i)), {});
                    }
                    if (reader.attributeIndex("bodyB")) |i| {
                        try held.put(try tag_allocator.dupe(u8, try reader.attributeValue(i)), {});
                    }
                    continue;
                }
            },
            .element_end => {
                const name = reader.elementName();
                if (isBoneTag(name) and stack.items.len > 0) {
                    const frame = stack.items[stack.items.len - 1];
                    stack.items.len -= 1;
                    try finishFrame(&templates, &mass, &default, frame);
                }
            },
            else => {},
        }
    }

    var out: std.ArrayList(Falling) = .empty;
    for (auto.items) |f| {
        if (held.contains(f.bone)) continue;
        try out.append(allocator, f);
    }
    return try out.toOwnedSlice(allocator);
}

/// 关闭 <bone>/<bone-default> 标签帧时结算其质量：
/// - bone-default：作为模板存入 templates（有 name）或更新 default（无 name）
/// - bone：质量 = 自身 mass 属性 or 其 template / extends 对应模板的质量；存入 mass map
/// 解析链：<mass> → frame.mass → finishFrame 落盘到 templates/mass/default 三者之一。
fn finishFrame(
    templates: *std.StringHashMap(f64),
    mass: *std.StringHashMap(f64),
    default: *f64,
    frame: Frame,
) !void {
    var base = default.*;
    if (frame.kind == .bone_default) {
        if (osp.attrValue(frame.attrs, "extends")) |e| {
            if (templates.get(e)) |v| base = v;
        }
    } else {
        if (osp.attrValue(frame.attrs, "template")) |t| {
            if (templates.get(t)) |v| base = v;
        }
    }

    const m = frame.mass orelse base;
    const name = osp.attrValue(frame.attrs, "name");
    if (frame.kind == .bone_default) {
        if (name) |n| {
            try templates.put(n, m);
        } else {
            default.* = m;
        }
        return;
    }
    if (name) |n| {
        if (!mass.contains(n)) try mass.put(n, m);
    }
}

// ------------------------------------------------------------------ 小工具

/// XML 标签是否为 SMP 骨骼定义（<bone> 或 <bone-default>）。两种都进入帧栈：
/// bone-default 用于定义模板/默认质量；bone 是具体骨骼，可引用 template 或继承 extends。
fn isBoneTag(name: []const u8) bool {
    return std.mem.eql(u8, name, "bone") or std.mem.eql(u8, name, "bone-default");
}

/// XML 标签是否为 SMP 形状覆盖（per-vertex-shape / per-triangle-shape）。
/// 这两个标签声明每个形状需要默认质量的骨骼集合（解析时用 default 质量自动填入）。
fn isShapeTag(name: []const u8) bool {
    return std.mem.eql(u8, name, "per-vertex-shape") or std.mem.eql(u8, name, "per-triangle-shape");
}

/// XML 标签是否为 SMP 约束。约束中的 bodyA/bodyB 骨骼从 "会下坠" 集合中移除（held）。
/// 三种约束：generic-constraint / stiffspring-constraint / conetwist-constraint。
fn isConstraintTag(name: []const u8) bool {
    return std.mem.eql(u8, name, "generic-constraint") or
        std.mem.eql(u8, name, "stiffspring-constraint") or
        std.mem.eql(u8, name, "conetwist-constraint");
}

/// SMP 安全网：比较转换后与源 NIF 的「未约束但带质量」骨骼组合，出现新组合时返回 true。
pub fn checkSafety(
    arena: std.mem.Allocator,
    io: std.Io,
    out_nif_path: []const u8,
    before_buf: []const u8,
    ref_shapes: []const []const u8,
    file: *nifly.File,
) !bool {
    const path: ?[]const u8 = if (try xmlRel(arena, before_buf)) |rel|
        try findLooseXml(arena, io, out_nif_path, rel)
    else
        null;
    const xml_path = path orelse {
        log.warn("smp", "loose SMP XML not found for {s}", .{out_nif_path});
        return false;
    };
    const xml_text = std.Io.Dir.cwd().readFileAlloc(io, xml_path, arena, std.Io.Limit.limited(common.MAX_READ)) catch {
        log.warn("smp", "cannot read XML: {s}", .{xml_path});
        return false;
    };

    const out_bones = try shapeBonesFile(arena, file);
    const src_bones = try shapeBonesBuffer(arena, before_buf);
    const out_fall = try falling(arena, xml_text, out_bones);
    const src_fall = try falling(arena, xml_text, src_bones);

    var new_bad: usize = 0;
    for (out_fall) |f| {
        if (text_mod.containsName(ref_shapes, f.shape)) continue;
        var seen = false;
        for (src_fall) |source_falling| {
            if (std.mem.eql(u8, source_falling.shape, f.shape) and
                std.mem.eql(u8, source_falling.bone, f.bone))
            {
                seen = true;
                break;
            }
        }
        if (seen) continue;
        new_bad += 1;
        if (new_bad == 1) log.warn("smp", "falling: {s} / {s}", .{ f.shape, f.bone });
    }
    return new_bad > 0;
}

fn testShapes(allocator: std.mem.Allocator, name: []const u8, bones: []const []const u8) ![]ShapeBones {
    const out = try allocator.alloc(ShapeBones, 1);
    out[0].name = try allocator.dupeSentinel(u8, name, 0);
    out[0].bones = try allocator.alloc([:0]u8, bones.len);
    for (bones, 0..) |b, i| out[0].bones[i] = try allocator.dupeSentinel(u8, b, 0);
    return out;
}

test "smp.falling: 最小 XML 表驱动" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const shapes = try testShapes(arena, "Body", &.{"NPC L Breast"});

    const Case = struct {
        xml: []const u8,
        expected: usize,
    };
    const cases = [_]Case{
        // 1. 没有默认质量：不会自动收骨。
        .{ .xml = "<system><per-vertex-shape name=\"Body\"/></system>", .expected = 0 },
        // 2. 默认质量 > 0：形状内所有骨骼都成为候选。
        .{ .xml = "<system><bone-default><mass>1</mass></bone-default><per-vertex-shape name=\"Body\"/></system>", .expected = 1 },
        // 3. 被约束 hold 的骨骼剔除。
        .{ .xml = "<system><bone-default><mass>1</mass></bone-default><per-vertex-shape name=\"Body\"/><generic-constraint bodyA=\"NPC L Breast\" bodyB=\"X\"/></system>", .expected = 0 },
        // 4. XML 已声明质量的骨骼不进入 auto 集（当前实现的真实语义）。
        .{ .xml = "<system><bone name=\"NPC L Breast\"><mass>1</mass></bone><bone-default><mass>1</mass></bone-default><per-vertex-shape name=\"Body\"/></system>", .expected = 0 },
        // 5. extends 模板继承出的默认质量。
        .{ .xml = "<system><bone-default name=\"tpl\"><mass>1</mass></bone-default><bone-default extends=\"tpl\"/><per-vertex-shape name=\"Body\"/></system>", .expected = 1 },
        // 6. per-triangle-shape 与 per-vertex-shape 等价。
        .{ .xml = "<system><bone-default><mass>1</mass></bone-default><per-triangle-shape name=\"Body\"/></system>", .expected = 1 },
        // 7. 畸形 XML：不返回错误，返回空或部分结果。
        .{ .xml = "<system><bone-default><mass>1", .expected = 0 },
    };
    for (cases) |c| {
        const got = try falling(arena, c.xml, shapes);
        try std.testing.expectEqual(c.expected, got.len);
    }

    // 命中时返回的 (形状, 骨骼) 对符合 XML 与形状骨骼表。
    const hits = try falling(arena, cases[1].xml, shapes);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqualStrings("Body", hits[0].shape);
    try std.testing.expectEqualStrings("NPC L Breast", hits[0].bone);
}

test "smp.xmlRel: 从二进制 NIF 缓冲正则提取物理 XML 相对路径" {
    const a = std.testing.allocator;
    const raw = "\x00\x01" ++ MARK ++ "\x00\x02Data/MESHES/armor/test_smp.XML\x00tail";
    const rel = (try xmlRel(a, raw)).?;
    defer a.free(rel);
    try std.testing.expectEqualStrings("armor\\test_smp.XML", rel);

    const no_mark = "\x00meshes/armor/a.xml\x00";
    try std.testing.expect((try xmlRel(a, no_mark)) == null);
}
