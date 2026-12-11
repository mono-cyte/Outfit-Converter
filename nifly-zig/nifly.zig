//! Thin Zig wrapper over the C ABI shim (`nifly_c.h`) for the vendored nifly
//! C++ NIF library.
//!
//! Ownership / lifetime rules:
//! - nifly is not thread-safe: never touch a `File` (or anything derived from
//!   it) from two threads at once.
//! - `Shape` and `Node` handles are owned by the `File` that produced them and
//!   become invalid after `File.deinit()`.
//! - `Shape`/`Node` store a `*File`, so a `File` must stay at a stable address
//!   for as long as any derived value is alive (do not move it out of a stack
//!   slot or copy it).
//! - Every returned string/slice is owned by the caller's allocator unless the
//!   doc comment says otherwise.

const std = @import("std");

// Zig 0.17 removed `@cImport`; the header is translated by a `translate-c`
// build step (see build.zig) and exposed as the `nifly_c` module.
const c = @import("nifly_c");

pub const Vec2 = [2]f32;
pub const Vec3 = [3]f32;
pub const Tri = [3]u16;

pub const Transform = struct { translation: [3]f32, rotation: [3][3]f32, scale: f32 };
pub const Partition = extern struct { flags: u16, part_id: u16 };
pub const VertexWeight = extern struct { vertex: u16, weight: f32 };
pub const BoneWeights = struct { bone: [:0]u8, pairs: []VertexWeight };
/// One per-vertex weight entry for the whole-shape atomic API. `bone` is the
/// position in the shape's bone list (palette). Mirrors `NiflyShapeWeight`.
pub const ShapeWeight = extern struct { vertex: u16, bone: u8, weight: f32 };

pub const Error = error{
    OpenFileFailed,
    CreateShapeFailed,
    SaveFailed,
    NoShader,
    NoRootNode,
    AddBoneFailed,
    OutOfMemory,
    InvalidUTF8,
};

/// Copies `s` into a NUL-terminated buffer owned by `allocator`.
fn dupeZ(allocator: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error![:0]u8 {
    return allocator.dupeSentinel(u8, s, 0);
}

/// Allocates the output buffer for the two-call string convention: `n` is the
/// byte count returned by the probe call (excluding the NUL).
fn allocOut(allocator: std.mem.Allocator, n: c_int) ![:0]u8 {
    if (n <= 0) return allocator.allocSentinel(u8, 0, 0);
    return allocator.allocSentinel(u8, @intCast(n), 0);
}

fn toCTransform(xf: Transform) c.NiflyTransform {
    var out: c.NiflyTransform = undefined;
    out.translation[0] = xf.translation[0];
    out.translation[1] = xf.translation[1];
    out.translation[2] = xf.translation[2];
    for (0..3) |r| {
        for (0..3) |col| out.rotation[r][col] = xf.rotation[r][col];
    }
    out.scale = xf.scale;
    return out;
}

fn fromCTransform(xf: c.NiflyTransform) Transform {
    var out: Transform = undefined;
    out.translation[0] = xf.translation[0];
    out.translation[1] = xf.translation[1];
    out.translation[2] = xf.translation[2];
    for (0..3) |r| {
        for (0..3) |col| out.rotation[r][col] = xf.rotation[r][col];
    }
    out.scale = xf.scale;
    return out;
}

fn lessThanVertex(_: void, a: VertexWeight, b: VertexWeight) bool {
    return a.vertex < b.vertex;
}

fn toCount(n: c_int) usize {
    return if (n <= 0) 0 else @intCast(n);
}

/// An open NIF file. Owns every `Shape`/`Node` handle obtained from it.
pub const File = struct {
    handle: *c.NiflyFile,

    /// Loads a NIF from `path`. The path is UTF-8.
    pub fn open(allocator: std.mem.Allocator, path: []const u8) Error!File {
        const path_z = try dupeZ(allocator, path);
        defer allocator.free(path_z);
        const handle = c.nf_open(path_z.ptr) orelse return error.OpenFileFailed;
        return .{ .handle = handle };
    }

    /// Loads a NIF from a memory buffer.
    pub fn openBuffer(buf: []const u8) Error!File {
        const handle = c.nf_open_buffer(buf.ptr, @intCast(buf.len)) orelse return error.OpenFileFailed;
        return .{ .handle = handle };
    }

    /// Closes the file. All derived `Shape`/`Node` values are invalid after this.
    pub fn deinit(self: *File) void {
        c.nf_close(self.handle);
    }

    /// Writes the file to `path`.
    pub fn save(self: *File, allocator: std.mem.Allocator, path: []const u8) !void {
        const path_z = try dupeZ(allocator, path);
        defer allocator.free(path_z);
        if (c.nf_save(self.handle, path_z.ptr) != 0) return error.SaveFailed;
    }

    /// Writes the file to a memory buffer. Returns a new slice owned by `allocator`.
    pub fn saveBuffer(self: *File, allocator: std.mem.Allocator) ![]u8 {
        const n = c.nf_save_buffer(self.handle, null, 0);
        if (n <= 0) return error.SaveFailed;

        const out = try allocator.alloc(u8, @intCast(n));
        errdefer allocator.free(out);
        if (c.nf_save_buffer(self.handle, out.ptr, n) <= 0) return error.SaveFailed;
        return out;
    }

    /// Human readable game/version info from the header.
    pub fn gameName(self: *File, allocator: std.mem.Allocator) ![:0]u8 {
        const n = c.nf_game_name(self.handle, null, 0);
        const out = try allocOut(allocator, n);
        if (n > 0) _ = c.nf_game_name(self.handle, out.ptr, n);
        return out;
    }

    /// All shapes in the file, in file order.
    pub fn shapes(self: *File, allocator: std.mem.Allocator) ![]Shape {
        const count = c.nf_shape_count(self.handle);
        if (count <= 0) return allocator.alloc(Shape, 0);

        const list = try allocator.alloc(Shape, @intCast(count));
        var used: usize = 0;
        var i: c_int = 0;
        while (i < count) : (i += 1) {
            const handle = c.nf_shape_at(self.handle, i) orelse continue;
            list[used] = .{ .file = self, .handle = handle };
            used += 1;
        }
        if (used < list.len) {
            const resized = allocator.realloc(list, used) catch |err| {
                allocator.free(list);
                return err;
            };
            return resized;
        }
        return list;
    }

    /// Finds a shape by block name.
    pub fn shapeByName(self: *File, name: []const u8) ?Shape {
        const page = std.heap.page_allocator;
        const name_z = page.dupeSentinel(u8, name, 0) catch return null;
        defer page.free(name_z);
        const handle = c.nf_shape_by_name(self.handle, name_z.ptr) orelse return null;
        return .{ .file = self, .handle = handle };
    }

    /// Deletes the shape named `name` together with its shader/skinning/partition
    /// child blocks. Returns true when a shape was deleted.
    /// Deletion renumbers blocks, so discard every `Shape`/`Node` handle obtained
    /// from this file before calling this.
    pub fn deleteShape(self: *File, name: []const u8) bool {
        const page = std.heap.page_allocator;
        const name_z = page.dupeSentinel(u8, name, 0) catch return false;
        defer page.free(name_z);
        return c.nf_delete_shape(self.handle, name_z.ptr) != 0;
    }

    /// Creates a new triangle shape from raw vertex/triangle data.
    pub fn createShapeFromData(
        self: *File,
        allocator: std.mem.Allocator,
        name: []const u8,
        verts: []const Vec3,
        tris: []const Tri,
        uvs: ?[]const Vec2,
        normals: ?[]const Vec3,
    ) !Shape {
        const name_z = try dupeZ(allocator, name);
        defer allocator.free(name_z);

        const flat_verts = try allocator.alloc(f32, verts.len * 3);
        defer allocator.free(flat_verts);
        for (verts, 0..) |v, i| {
            flat_verts[i * 3 + 0] = v[0];
            flat_verts[i * 3 + 1] = v[1];
            flat_verts[i * 3 + 2] = v[2];
        }

        const flat_tris = try allocator.alloc(u16, tris.len * 3);
        defer allocator.free(flat_tris);
        for (tris, 0..) |t, i| {
            flat_tris[i * 3 + 0] = t[0];
            flat_tris[i * 3 + 1] = t[1];
            flat_tris[i * 3 + 2] = t[2];
        }

        var flat_uvs: ?[]f32 = null;
        defer if (flat_uvs) |buf| allocator.free(buf);
        if (uvs) |src| {
            const buf = try allocator.alloc(f32, verts.len * 2);
            for (0..@min(verts.len, src.len)) |i| {
                buf[i * 2 + 0] = src[i][0];
                buf[i * 2 + 1] = src[i][1];
            }
            flat_uvs = buf;
        }

        var flat_normals: ?[]f32 = null;
        defer if (flat_normals) |buf| allocator.free(buf);
        if (normals) |src| {
            const buf = try allocator.alloc(f32, verts.len * 3);
            for (0..@min(verts.len, src.len)) |i| {
                buf[i * 3 + 0] = src[i][0];
                buf[i * 3 + 1] = src[i][1];
                buf[i * 3 + 2] = src[i][2];
            }
            flat_normals = buf;
        }

        var uv_ptr: [*c]const f32 = null;
        if (flat_uvs) |buf| uv_ptr = buf.ptr;
        var normals_ptr: [*c]const f32 = null;
        if (flat_normals) |buf| normals_ptr = buf.ptr;

        const handle = c.nf_create_shape_from_data(
            self.handle,
            name_z.ptr,
            flat_verts.ptr,
            @intCast(verts.len),
            flat_tris.ptr,
            @intCast(tris.len),
            uv_ptr,
            normals_ptr,
        ) orelse return error.CreateShapeFailed;
        return .{ .file = self, .handle = handle };
    }

    /// The root node of the file.
    pub fn root(self: *File) !Node {
        const handle = c.nf_root(self.handle) orelse return error.NoRootNode;
        return .{ .file = self, .handle = handle };
    }

    /// All nodes in the file, skipping null entries.
    pub fn nodes(self: *File, allocator: std.mem.Allocator) ![]Node {
        const count = c.nf_node_count(self.handle);
        if (count <= 0) return allocator.alloc(Node, 0);

        const list = try allocator.alloc(Node, @intCast(count));
        var used: usize = 0;
        var i: c_int = 0;
        while (i < count) : (i += 1) {
            const handle = c.nf_node_at(self.handle, i) orelse continue;
            list[used] = .{ .file = self, .handle = handle };
            used += 1;
        }
        if (used < list.len) {
            const resized = allocator.realloc(list, used) catch |err| {
                allocator.free(list);
                return err;
            };
            return resized;
        }
        return list;
    }

    /// Finds a node by block name.
    pub fn nodeByName(self: *File, name: []const u8) ?Node {
        const page = std.heap.page_allocator;
        const name_z = page.dupeSentinel(u8, name, 0) catch return null;
        defer page.free(name_z);
        const handle = c.nf_node_by_name(self.handle, name_z.ptr) orelse return null;
        return .{ .file = self, .handle = handle };
    }
};

/// A geometry shape inside a `File`.
pub const Shape = struct {
    file: *File,
    handle: *c.NiflyShape,

    pub fn name(self: Shape, allocator: std.mem.Allocator) ![:0]u8 {
        const n = c.nf_shape_name(self.handle, null, 0);
        const out = try allocOut(allocator, n);
        if (n > 0) _ = c.nf_shape_name(self.handle, out.ptr, n);
        return out;
    }

    pub fn rename(self: Shape, allocator: std.mem.Allocator, new_name: []const u8) !void {
        const name_z = try dupeZ(allocator, new_name);
        defer allocator.free(name_z);
        c.nf_shape_rename(self.handle, name_z.ptr);
    }

    pub fn vertexCount(self: Shape) u32 {
        const n = c.nf_shape_vertex_count(self.handle);
        return if (n < 0) 0 else @intCast(n);
    }

    pub fn triangleCount(self: Shape) u32 {
        const n = c.nf_shape_triangle_count(self.handle);
        return if (n < 0) 0 else @intCast(n);
    }

    pub fn verts(self: Shape, allocator: std.mem.Allocator) ![]Vec3 {
        const cap = self.vertexCount();
        if (cap == 0) return allocator.alloc(Vec3, 0);

        const out = try allocator.alloc(Vec3, cap);
        const out_f32: [*]f32 = @ptrCast(out.ptr);
        const got = c.nf_shape_verts(self.file.handle, self.handle, out_f32, @intCast(cap));
        if (got <= 0) {
            allocator.free(out);
            return allocator.alloc(Vec3, 0);
        }
        const got_size: usize = @intCast(got);
        if (got_size < cap) {
            const resized = allocator.realloc(out, got_size) catch |err| {
                allocator.free(out);
                return err;
            };
            return resized;
        }
        return out;
    }

    pub fn uvs(self: Shape, allocator: std.mem.Allocator) ![]Vec2 {
        const cap = self.vertexCount();
        if (cap == 0) return allocator.alloc(Vec2, 0);

        const out = try allocator.alloc(Vec2, cap);
        const out_f32: [*]f32 = @ptrCast(out.ptr);
        const got = c.nf_shape_uvs(self.file.handle, self.handle, out_f32, @intCast(cap));
        if (got <= 0) {
            allocator.free(out);
            return allocator.alloc(Vec2, 0);
        }
        const got_size: usize = @intCast(got);
        if (got_size < cap) {
            const resized = allocator.realloc(out, got_size) catch |err| {
                allocator.free(out);
                return err;
            };
            return resized;
        }
        return out;
    }

    pub fn normals(self: Shape, allocator: std.mem.Allocator) ![]Vec3 {
        const cap = self.vertexCount();
        if (cap == 0) return allocator.alloc(Vec3, 0);

        const out = try allocator.alloc(Vec3, cap);
        const out_f32: [*]f32 = @ptrCast(out.ptr);
        const got = c.nf_shape_normals(self.file.handle, self.handle, out_f32, @intCast(cap));
        if (got <= 0) {
            allocator.free(out);
            return allocator.alloc(Vec3, 0);
        }
        const got_size: usize = @intCast(got);
        if (got_size < cap) {
            const resized = allocator.realloc(out, got_size) catch |err| {
                allocator.free(out);
                return err;
            };
            return resized;
        }
        return out;
    }

    /// Writes per-vertex normals to the shape. `norms` length must equal the
    /// vertex count; the C side ignores a mismatch (no-op) to avoid corrupting
    /// the vertex layout.
    pub fn setNormals(self: Shape, norms: []const Vec3) void {
        if (norms.len == 0) return;
        const flat: [*]const f32 = @ptrCast(norms.ptr);
        c.nf_shape_set_normals(self.file.handle, self.handle, flat, @intCast(norms.len));
    }

    pub fn tris(self: Shape, allocator: std.mem.Allocator) ![]Tri {
        const cap = self.triangleCount();
        if (cap == 0) return allocator.alloc(Tri, 0);

        const out = try allocator.alloc(Tri, cap);
        const out_u16: [*]u16 = @ptrCast(out.ptr);
        const got = c.nf_shape_tris(self.file.handle, self.handle, out_u16, @intCast(cap));
        if (got <= 0) {
            allocator.free(out);
            return allocator.alloc(Tri, 0);
        }
        const got_size: usize = @intCast(got);
        if (got_size < cap) {
            const resized = allocator.realloc(out, got_size) catch |err| {
                allocator.free(out);
                return err;
            };
            return resized;
        }
        return out;
    }

    pub fn partitions(self: Shape, allocator: std.mem.Allocator) ![]Partition {
        const n = c.nf_shape_partition_count(self.file.handle, self.handle);
        if (n <= 0) return allocator.alloc(Partition, 0);

        const cap: usize = @intCast(n);
        const out = try allocator.alloc(Partition, cap);
        const out_c: [*]c.NiflyPartition = @ptrCast(out.ptr);
        const got = c.nf_shape_partitions(self.file.handle, self.handle, out_c, n);
        if (got <= 0) {
            allocator.free(out);
            return allocator.alloc(Partition, 0);
        }
        const got_size: usize = @intCast(got);
        if (got_size < cap) {
            const resized = allocator.realloc(out, got_size) catch |err| {
                allocator.free(out);
                return err;
            };
            return resized;
        }
        return out;
    }

    /// One partition index per triangle, `-1` for unassigned.
    pub fn partitionTris(self: Shape, allocator: std.mem.Allocator) ![]i32 {
        const n = c.nf_shape_partition_tri_count(self.file.handle, self.handle);
        if (n <= 0) return allocator.alloc(i32, 0);

        const cap: usize = @intCast(n);
        const out = try allocator.alloc(i32, cap);
        const got = c.nf_shape_partition_tris(self.file.handle, self.handle, out.ptr, n);
        if (got <= 0) {
            allocator.free(out);
            return allocator.alloc(i32, 0);
        }
        const got_size: usize = @intCast(got);
        if (got_size < cap) {
            const resized = allocator.realloc(out, got_size) catch |err| {
                allocator.free(out);
                return err;
            };
            return resized;
        }
        return out;
    }

    pub fn setPartitions(self: Shape, parts: []const Partition, tri_parts: []const i32) void {
        var parts_ptr: [*c]const c.NiflyPartition = null;
        if (parts.len > 0) parts_ptr = @ptrCast(parts.ptr);
        var tri_ptr: [*c]const i32 = null;
        if (tri_parts.len > 0) tri_ptr = tri_parts.ptr;

        c.nf_shape_set_partitions(
            self.file.handle,
            self.handle,
            parts_ptr,
            @intCast(parts.len),
            tri_ptr,
            @intCast(tri_parts.len),
        );
    }

    /// Number of entries in the shape's bone list (may contain duplicates).
    pub fn boneCount(self: Shape) u32 {
        const n = c.nf_shape_bone_count(self.file.handle, self.handle);
        return if (n < 0) 0 else @intCast(n);
    }

    /// Bone names, one per bone-list position. Duplicates are kept.
    pub fn boneNames(self: Shape, allocator: std.mem.Allocator) ![]([:0]u8) {
        const n = c.nf_shape_bone_names(self.file.handle, self.handle, null, 0);
        if (n <= 0) return allocator.alloc([:0]u8, 0);

        const buf = try allocOut(allocator, n);
        defer allocator.free(buf);
        _ = c.nf_shape_bone_names(self.file.handle, self.handle, buf.ptr, n);

        var list: std.ArrayList([:0]u8) = .empty;
        errdefer {
            for (list.items) |item| allocator.free(item);
            list.deinit(allocator);
        }

        var it = std.mem.splitScalar(u8, buf, '\n');
        while (it.next()) |part| {
            try list.append(allocator, try dupeZ(allocator, part));
        }
        return list.toOwnedSlice(allocator);
    }

    /// Node block index for each bone-list position.
    pub fn boneIds(self: Shape, allocator: std.mem.Allocator) ![]i32 {
        const n = c.nf_shape_bone_count(self.file.handle, self.handle);
        if (n <= 0) return allocator.alloc(i32, 0);

        const cap: usize = @intCast(n);
        const out = try allocator.alloc(i32, cap);
        const got = c.nf_shape_bone_ids(self.file.handle, self.handle, out.ptr, n);
        if (got <= 0) {
            allocator.free(out);
            return allocator.alloc(i32, 0);
        }
        const got_size: usize = @intCast(got);
        if (got_size < cap) {
            const resized = allocator.realloc(out, got_size) catch |err| {
                allocator.free(out);
                return err;
            };
            return resized;
        }
        return out;
    }

    /// Vertex/weight pairs for the bone at position `pos` in the bone list.
    pub fn boneWeightPairs(self: Shape, allocator: std.mem.Allocator, pos: usize) ![]VertexWeight {
        const n = c.nf_shape_bone_weight_count(self.file.handle, self.handle, @intCast(pos));
        if (n <= 0) return allocator.alloc(VertexWeight, 0);

        const cap: usize = @intCast(n);
        const out = try allocator.alloc(VertexWeight, cap);
        const out_c: [*]c.NiflyVertexWeight = @ptrCast(out.ptr);
        const got = c.nf_shape_bone_weights(self.file.handle, self.handle, @intCast(pos), out_c, n);
        if (got <= 0) {
            allocator.free(out);
            return allocator.alloc(VertexWeight, 0);
        }
        const got_size: usize = @intCast(got);
        if (got_size < cap) {
            const resized = allocator.realloc(out, got_size) catch |err| {
                allocator.free(out);
                return err;
            };
            return resized;
        }
        return out;
    }

    /// Weights grouped by unique bone node id (palette positions sharing a node
    /// id are merged and their per-vertex weights summed). Output order follows
    /// the first appearance of each node id. Per group, pairs are sorted by
    /// vertex index ascending.
    ///
    /// The caller frees each `bone`, each `pairs`, and the outer slice.
    pub fn boneWeights(self: Shape, allocator: std.mem.Allocator) ![]BoneWeights {
        const names = try self.boneNames(allocator);
        defer {
            for (names) |item| allocator.free(item);
            allocator.free(names);
        }
        const ids = try self.boneIds(allocator);
        defer allocator.free(ids);

        const Group = struct {
            id: i32,
            name: [:0]u8,
            pairs: std.ArrayList(VertexWeight),
        };

        var groups: std.ArrayList(Group) = .empty;
        defer {
            for (groups.items) |*g| {
                allocator.free(g.name);
                g.pairs.deinit(allocator);
            }
            groups.deinit(allocator);
        }

        const n = @min(names.len, ids.len);
        var pos: usize = 0;
        while (pos < n) : (pos += 1) {
            const id = ids[pos];
            var found: ?*Group = null;
            for (groups.items) |*g| {
                if (g.id == id) {
                    found = g;
                    break;
                }
            }
            if (found == null) {
                try groups.append(allocator, .{
                    .id = id,
                    .name = try dupeZ(allocator, names[pos]),
                    .pairs = .empty,
                });
                found = &groups.items[groups.items.len - 1];
            }

            const pairs = try self.boneWeightPairs(allocator, pos);
            defer allocator.free(pairs);
            for (pairs) |pair| {
                var merged = false;
                for (found.?.pairs.items) |*existing| {
                    if (existing.vertex == pair.vertex) {
                        existing.weight += pair.weight;
                        merged = true;
                        break;
                    }
                }
                if (!merged) try found.?.pairs.append(allocator, pair);
            }
        }

        for (groups.items) |*g| {
            std.mem.sort(VertexWeight, g.pairs.items, {}, lessThanVertex);
        }

        const out = try allocator.alloc(BoneWeights, groups.items.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |bw| {
                allocator.free(bw.bone);
                allocator.free(bw.pairs);
            }
            allocator.free(out);
        }

        for (groups.items, 0..) |*g, i| {
            const pairs = try g.pairs.toOwnedSlice(allocator);
            g.pairs = .empty;
            out[i] = .{ .bone = g.name, .pairs = pairs };
            g.name = try allocator.allocSentinel(u8, 0, 0);
            built += 1;
        }
        return out;
    }

    pub fn globalToSkin(self: Shape) ?Transform {
        var xf: c.NiflyTransform = undefined;
        if (c.nf_shape_global_to_skin(self.file.handle, self.handle, &xf) == 0) return null;
        return fromCTransform(xf);
    }

    pub fn setGlobalToSkin(self: Shape, xf: Transform) void {
        const cxf = toCTransform(xf);
        c.nf_shape_set_global_to_skin(self.file.handle, self.handle, &cxf);
    }

    pub fn skinToBone(self: Shape, allocator: std.mem.Allocator, bone: []const u8) ?Transform {
        const bone_z = dupeZ(allocator, bone) catch return null;
        defer allocator.free(bone_z);
        var xf: c.NiflyTransform = undefined;
        if (c.nf_shape_skin_to_bone(self.file.handle, self.handle, bone_z.ptr, &xf) == 0) return null;
        return fromCTransform(xf);
    }

    pub fn setSkinToBone(self: Shape, allocator: std.mem.Allocator, bone: []const u8, xf: Transform) void {
        const bone_z = dupeZ(allocator, bone) catch return;
        defer allocator.free(bone_z);
        const cxf = toCTransform(xf);
        c.nf_shape_set_skin_to_bone(self.file.handle, self.handle, bone_z.ptr, &cxf);
    }

    pub fn createSkinning(self: Shape) void {
        c.nf_shape_create_skinning(self.file.handle, self.handle);
    }

    /// Adds (or re-positions) a bone node and appends it to this shape's bone
    /// list if missing. `parent` is a node name, or null for no parent.
    ///
    /// Append-only: existing bones' skin-to-bone transforms and per-bone weights
    /// are preserved (the C shim must not rebuild the palette, see nf_add_bone).
    pub fn addBone(
        self: Shape,
        allocator: std.mem.Allocator,
        bone_name: []const u8,
        xf: Transform,
        parent: ?[]const u8,
    ) !Node {
        const name_z = try dupeZ(allocator, bone_name);
        defer allocator.free(name_z);

        var parent_z: ?[:0]u8 = null;
        defer if (parent_z) |p| allocator.free(p);
        var parent_ptr: [*c]const u8 = null;
        if (parent) |p| {
            parent_z = try dupeZ(allocator, p);
            parent_ptr = parent_z.?.ptr;
        }

        const cxf = toCTransform(xf);
        const handle = c.nf_add_bone(self.file.handle, self.handle, name_z.ptr, &cxf, parent_ptr) orelse
            return error.AddBoneFailed;
        return .{ .file = self.file, .handle = handle };
    }

    /// Reads every vertex weight of the shape as (vertex, bone, weight) entries.
    /// Each vertex has at most 4 entries. Caller frees the returned slice.
    pub fn weightsGet(self: Shape, allocator: std.mem.Allocator) ![]ShapeWeight {
        const n = c.nf_shape_weights_get(self.file.handle, self.handle, null, 0);
        if (n <= 0) return allocator.alloc(ShapeWeight, 0);
        const cap: usize = @intCast(n);
        const out = try allocator.alloc(ShapeWeight, cap);
        const out_c: [*]c.NiflyShapeWeight = @ptrCast(out.ptr);
        const got = c.nf_shape_weights_get(self.file.handle, self.handle, out_c, n);
        if (got <= 0) {
            allocator.free(out);
            return allocator.alloc(ShapeWeight, 0);
        }
        const got_size: usize = @intCast(got);
        if (got_size < cap) {
            const resized = allocator.realloc(out, got_size) catch |err| {
                allocator.free(out);
                return err;
            };
            return resized;
        }
        return out;
    }

    /// Replaces every weight of the shape atomically (no merge): clears the
    /// vertex data, aggregates/normalizes the input, rebuilds `NiSkinData` and
    /// regenerates the partition `vertexWeights`/`boneIndices` that OS/the game
    /// read. `bone` in each entry is the palette position after all `addBone`.
    pub fn weightsSet(self: Shape, pairs: []const ShapeWeight) void {
        if (pairs.len == 0) return;
        const pairs_c: [*]const c.NiflyShapeWeight = @ptrCast(pairs.ptr);
        c.nf_shape_weights_set(self.file.handle, self.handle, pairs_c, @intCast(pairs.len));
    }

    /// Reads the weights the game/OS actually use: the `NiSkinPartition`
    /// per-partition `vertexWeights`/`boneIndices` (mapped back to palette
    /// positions). Caller frees the returned slice.
    pub fn weightsGetPartition(self: Shape, allocator: std.mem.Allocator) ![]ShapeWeight {
        const n = c.nf_shape_weights_get_partition(self.file.handle, self.handle, null, 0);
        if (n <= 0) return allocator.alloc(ShapeWeight, 0);
        const cap: usize = @intCast(n);
        const out = try allocator.alloc(ShapeWeight, cap);
        const out_c: [*]c.NiflyShapeWeight = @ptrCast(out.ptr);
        const got = c.nf_shape_weights_get_partition(self.file.handle, self.handle, out_c, n);
        if (got <= 0) {
            allocator.free(out);
            return allocator.alloc(ShapeWeight, 0);
        }
        const got_size: usize = @intCast(got);
        if (got_size < cap) {
            const resized = allocator.realloc(out, got_size) catch |err| {
                allocator.free(out);
                return err;
            };
            return resized;
        }
        return out;
    }

    pub fn textureSlotCount(self: Shape) usize {
        return toCount(c.nf_shape_texture_slot_count(self.file.handle, self.handle));
    }

    /// Texture path at `slot`, or null when the slot is empty.
    pub fn texture(self: Shape, allocator: std.mem.Allocator, slot: usize) !?[:0]u8 {
        const n = c.nf_shape_texture(self.file.handle, self.handle, @intCast(slot), null, 0);
        if (n <= 0) return null;
        const out = try allocOut(allocator, n);
        _ = c.nf_shape_texture(self.file.handle, self.handle, @intCast(slot), out.ptr, n);
        return out;
    }

    pub fn setTexture(self: Shape, allocator: std.mem.Allocator, slot: usize, path: []const u8) void {
        const path_z = dupeZ(allocator, path) catch return;
        defer allocator.free(path_z);
        c.nf_shape_set_texture(self.file.handle, self.handle, @intCast(slot), path_z.ptr);
    }

    /// Clones the shader of `src` onto this shape. `src` may live in another file.
    pub fn copyShader(self: Shape, src: Shape) !void {
        if (c.nf_shape_copy_shader(self.file.handle, self.handle, src.file.handle, src.handle) == 0)
            return error.NoShader;
    }
};

/// A node (bone) inside a `File`.
pub const Node = struct {
    file: *File,
    handle: *c.NiflyNode,

    pub fn name(self: Node, allocator: std.mem.Allocator) ![:0]u8 {
        const n = c.nf_node_name(self.handle, null, 0);
        const out = try allocOut(allocator, n);
        if (n > 0) _ = c.nf_node_name(self.handle, out.ptr, n);
        return out;
    }

    pub fn parent(self: Node) ?Node {
        const handle = c.nf_node_parent(self.file.handle, self.handle) orelse return null;
        return .{ .file = self.file, .handle = handle };
    }

    /// Transform relative to the parent node.
    pub fn transform(self: Node) Transform {
        var xf: c.NiflyTransform = undefined;
        c.nf_node_transform(self.handle, &xf);
        return fromCTransform(xf);
    }
};

// ------------------------------------------------------------- smoke test

extern "kernel32" fn GetEnvironmentVariableW(
    name: [*:0]const u16,
    buffer: ?[*]u16,
    size: std.os.windows.DWORD,
) callconv(.winapi) std.os.windows.DWORD;

// Zig 0.17 moved `std.fs.deleteFileAbsolute` under the `std.Io` interface; a
// raw kernel32 call keeps the cleanup free of an `Io` instance.
extern "kernel32" fn DeleteFileW(path: [*:0]const u16) callconv(.winapi) std.os.windows.BOOL;

/// Reads a UTF-8 environment variable. Returns null when it is not set.
fn getEnvUtf8(allocator: std.mem.Allocator, name: []const u8) !?[]u8 {
    const name_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, name);
    defer allocator.free(name_w);

    // Probe call: required size in UTF-16 code units, including the NUL.
    var needed = GetEnvironmentVariableW(name_w.ptr, null, 0);
    if (needed == 0) return null;

    const buf = try allocator.alloc(u16, needed);
    defer allocator.free(buf);

    // Second call: characters written, excluding the NUL.
    needed = GetEnvironmentVariableW(name_w.ptr, buf.ptr, @intCast(buf.len));
    if (needed == 0 or needed >= buf.len) return null;
    return try std.unicode.utf16LeToUtf8Alloc(allocator, buf[0..needed]);
}

test "smoke: read real nif" {
    const allocator = std.testing.allocator;

    const path = (try getEnvUtf8(allocator, "NIFLY_TEST_NIF")) orelse return error.SkipZigTest;
    defer allocator.free(path);

    var file = try File.open(allocator, path);
    defer file.deinit();

    const game = try file.gameName(allocator);
    defer allocator.free(game);
    try std.testing.expect(game.len > 0);

    const shapes = try file.shapes(allocator);
    defer allocator.free(shapes);
    try std.testing.expect(shapes.len > 0);

    const first = shapes[0];

    const first_name = try first.name(allocator);
    defer allocator.free(first_name);
    try std.testing.expect(first_name.len > 0);

    const verts = try first.verts(allocator);
    defer allocator.free(verts);
    const tris = try first.tris(allocator);
    defer allocator.free(tris);
    const uvs = try first.uvs(allocator);
    defer allocator.free(uvs);
    const normals = try first.normals(allocator);
    defer allocator.free(normals);

    try std.testing.expectEqual(@as(usize, first.vertexCount()), verts.len);
    try std.testing.expectEqual(@as(usize, first.triangleCount()), tris.len);

    if (first.boneCount() > 0) {
        const bone_names = try first.boneNames(allocator);
        defer {
            for (bone_names) |n| allocator.free(n);
            allocator.free(bone_names);
        }
        const bone_ids = try first.boneIds(allocator);
        defer allocator.free(bone_ids);
        try std.testing.expectEqual(@as(usize, first.boneCount()), bone_names.len);
        try std.testing.expectEqual(@as(usize, first.boneCount()), bone_ids.len);
    }

    const parts = try first.partitions(allocator);
    defer allocator.free(parts);
    if (parts.len > 0) {
        const part_tris = try first.partitionTris(allocator);
        defer allocator.free(part_tris);
        try std.testing.expectEqual(@as(usize, first.triangleCount()), part_tris.len);
    }

    _ = try file.root();

    // Roundtrip: clone the first shape and save to a temp file.
    const src_slots = first.textureSlotCount();
    const uv_arg: ?[]const Vec2 = if (uvs.len == verts.len) uvs else null;
    const normal_arg: ?[]const Vec3 = if (normals.len == verts.len) normals else null;
    const copied = try file.createShapeFromData(allocator, "UBE_Smoke", verts, tris, uv_arg, normal_arg);
    try copied.copyShader(first);

    const tmp_path = "C:\\Users\\Developer\\AppData\\Local\\Temp\\nifly_smoke_out.nif";
    try file.save(allocator, tmp_path);

    {
        var out = try File.open(allocator, tmp_path);
        defer out.deinit();

        const out_shapes = try out.shapes(allocator);
        defer allocator.free(out_shapes);
        try std.testing.expectEqual(shapes.len + 1, out_shapes.len);

        const smoke = out.shapeByName("UBE_Smoke") orelse return error.CreateShapeFailed;
        try std.testing.expectEqual(first.vertexCount(), smoke.vertexCount());
        try std.testing.expectEqual(src_slots, smoke.textureSlotCount());
    }
    _ = DeleteFileW(std.unicode.utf8ToUtf16LeStringLiteral(tmp_path));
}
