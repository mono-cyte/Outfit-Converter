//! nif.xml: BSTriShape —— Skyrim SE 的三角网格块。
//!
//! 文件字段顺序：
//!   NiAVObject 的全部字段（Name / Extra Data List / Controller / Flags /
//!                          Transform / Collision Object）
//!   Bounding Sphere   BoundingSphere (16B)
//!   Skin              Ref -> NiSkinInstance / BSDismemberSkinInstance
//!   Shader Property   Ref -> BSShaderProperty
//!   Alpha Property    Ref -> NiAlphaProperty
//!   Vertex Desc       BSVertexDesc (u64)
//!   Num Triangles     u16
//!   Num Vertices      u16
//!   Data Size         u32
//!   Vertex Data       data_size 字节（data_size == 0 时不存在）
//!   Triangles         num_triangles 个三角形；SSE 每个三角形 3 × u16
//!
//! 尾部两项长度由前面的计数字段决定，无法放进定长结构体：
//! vertex_data 是原始字节（逐顶点布局由 vertex_desc 决定），
//! triangles 是展平后的索引数组（长度 = num_triangles * 3）。

const NiAVObject = @import("NiAVObject.zig");
const BoundingSphere = @import("BoundingSphere.zig");
const BSVertexDesc = @import("BSVertexDesc.zig").BSVertexDesc;
const Ref = @import("Ref.zig").Ref;

object: NiAVObject,
bound: BoundingSphere,
skin: Ref,
shader_property: Ref,
alpha_property: Ref,
vertex_desc: BSVertexDesc,
num_triangles: u16,
num_vertices: u16,
data_size: u32,
vertex_data: []const u8,
// 三角形索引是文件缓冲区的零拷贝视图，块起始偏移不保证 2 字节对齐，故声明为 align(1)。
triangles: []align(1) const u16,
