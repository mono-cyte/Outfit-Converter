//! nif.xml: NiTransform —— 节点局部变换，定长 52 字节。
//!
//! 文件布局：
//!   Translation  [3]f32     (12B)
//!   Rotation     [3][3]f32  (36B，行主序 3x3 矩阵)
//!   Scale        f32        (4B)

translation: [3]f32,
rotation: [3][3]f32,
scale: f32,
