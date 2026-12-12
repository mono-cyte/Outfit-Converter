//! BodySlide 协议层统一测试根：覆盖 OSP 只读摘要与动态参考目录解析。

comptime {
    _ = @import("osp_read.zig");
    _ = @import("ref_catalog.zig");
}
