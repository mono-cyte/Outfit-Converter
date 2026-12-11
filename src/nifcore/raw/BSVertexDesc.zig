//! nif.xml: BSVertexDesc —— Skyrim SE 顶点描述符。

/// u64 位域；位序从低位到高位，各 size/offset 字段的单位均为 4 字节。
/// 位域无法写成文件顶层字段，故保留具名 packed struct。
pub const BSVertexDesc = packed struct(u64) {
    vertex_data_size: u4, // bits 0-3：每顶点字节数 ÷ 4
    dynamic_vertex_size: u4, // bits 4-7
    uv1_offset: u4, // bits 8-11
    uv2_offset: u4, // bits 12-15
    normal_offset: u4, // bits 16-19
    tangent_offset: u4, // bits 20-23
    color_offset: u4, // bits 24-27
    skinning_data_offset: u4, // bits 28-31
    landscape_data_offset: u4, // bits 32-35
    eye_data_offset: u4, // bits 36-39
    unused_01: u4, // bits 40-43
    vertex_attributes: u12, // bits 44-55
    reserved: u8, // bits 56-63，官方未定义

    /// 每顶点字节数。
    pub fn vertex_data_stride(self: *const BSVertexDesc) usize {
        return 4 * @as(usize, self.vertex_data_size);
    }
};
