//! Foundation 纯基础层聚合模块：零业务概念，只依赖 `std` 与通用正则引擎。

pub const fs = @import("fs.zig");
pub const vec = @import("vec.zig");
pub const text = @import("text.zig");
pub const path = @import("path.zig");
pub const log = @import("log.zig");
pub const sync = @import("sync.zig");
pub const regex = @import("regex.zig");
