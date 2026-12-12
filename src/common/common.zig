//! 跨层共享协议模块：仅承载 discover / recipes / converter 共同依赖的中立领域契约，
//! 不含任何体型字面量。纯基础工具直接从 `foundation` 引入。

/// 单文件读取上限（512 MB）：全项目统一的读文件上限，超限返回 StreamTooLong，
/// 避免畸形/超大文件（NIF/OSD/OSP/ESP/XML）OOM。各层读文件一律走 .limited(MAX_READ)。
pub const MAX_READ: usize = 512 * 1024 * 1024;

/// BodySlide `<OutputFile>` 构建选项；默认值与 BodySlide 协议一致：
/// - `gen_weights`：`true` 输出 `_0.nif`/`_1.nif` 双体重，`false` 输出单体重 `.nif`。
/// - `prevent_morph_file`：`true` 禁止生成 `.tri` 变形文件。
/// - `keep_zapped_shapes`：`true` 整形状被 zap 隐藏时仍保留该 shape 节点。
pub const OutputFileFlags = struct {
    gen_weights: bool = true,
    prevent_morph_file: bool = false,
    keep_zapped_shapes: bool = false,
};

/// 中立的输出身份字段；recipe 层赋值，converter/output 层消费。
/// - `outfit_name`：工程名（= OSP 文件名、SliderSet 名）。
/// - `data_folder`：ShapeData 下目录名（= OSP `<DataFolder>`）。
/// - `base`：游戏内 `meshes\` 相对路径（去 `.nif`），拆成 `<OutputPath>`（目录）+ `<OutputFile>`（文件名）。
/// - `flags`：`<OutputFile>` 构建属性（与 `base` 是否含体重后缀语义耦合）。
pub const OutputIdentity = struct {
    outfit_name: []const u8,
    data_folder: []const u8,
    base: []const u8,
    flags: OutputFileFlags = .{},
};

/// 被替换的源身体形状的临时后缀：避免与 graft 进来的目标形状重名，转换末尾会被物理删除。
pub const OLD_BODY_SUFFIX = "_oldBody";
