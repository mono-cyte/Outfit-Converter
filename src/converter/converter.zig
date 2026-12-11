//! 转换库公共入口：对外暴露转换器、请求与路线契约。
//! 用法：`@import("converter")`，无需再分别引入实现文件。

const pipeline = @import("pipeline.zig");

pub const Converter = pipeline.Converter;
pub const ConvertOptions = @import("request.zig").ConvertOptions;
pub const Error = pipeline.Error;
pub const route = @import("route.zig");
/// 位移场几何（buildReference / project / interp / Field）。
pub const field = @import("algos/field.zig");
/// BodySlide OSD 读写；公开后调用方可生成/缓存对应关系形变文件（如 CBBE→3BA）。
pub const osd = @import("formats/osd.zig");
