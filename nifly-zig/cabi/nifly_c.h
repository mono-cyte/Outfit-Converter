/*
 * nifly_c.h - C ABI shim over the vendored nifly C++ library.
 *
 * All strings are UTF-8. Output strings use the two-call pattern: call with
 * (NULL, 0) to get the required byte count (excluding the terminating NUL),
 * then call again with a buffer of at least that size.
 *
 * Handles (NiflyFile/NiflyShape/NiflyNode) remain valid until the owning file
 * is closed. nifly is not thread-safe; do not share a file across threads.
 */
#ifndef NIFLY_C_H
#define NIFLY_C_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct NiflyFile NiflyFile; /* owns a nifly::NifFile */
typedef void NiflyShape;            /* nifly::NiShape* */
typedef void NiflyNode;             /* nifly::NiNode*  */

typedef struct {
	float translation[3];
	float rotation[3][3]; /* row-major, matches nifly::Matrix3 */
	float scale;
} NiflyTransform;

typedef struct {
	uint16_t vertex;
	float weight;
} NiflyVertexWeight;

/* One per-vertex weight entry: `vertex` is the shape's vertex index,
 * `bone` is the position in the shape's bone list (palette), and `weight`
 * is the raw (un-normalized) weight. */
typedef struct {
	uint16_t vertex;
	uint8_t bone;
	float weight;
} NiflyShapeWeight;

typedef struct {
	uint16_t flags;
	uint16_t part_id;
} NiflyPartition;

/* ------------------------------------------------------------------ file */

NiflyFile* nf_open(const char* utf8_path); /* NULL on failure */
NiflyFile* nf_open_buffer(const uint8_t* buf, int len);
int nf_save(NiflyFile*, const char* utf8_path); /* 0 = success */
int nf_save_buffer(NiflyFile*, uint8_t* out, int cap);
void nf_close(NiflyFile*);
int nf_game_name(NiflyFile*, char* out, int cap); /* version/header info */

/* --------------------------------------------------------------- shapes */

int nf_shape_count(NiflyFile*);
NiflyShape* nf_shape_at(NiflyFile*, int index);
NiflyShape* nf_shape_by_name(NiflyFile*, const char* name);
int nf_delete_shape(NiflyFile*, const char* name); /* 1 = deleted, 0 = not found */
int nf_shape_name(NiflyShape*, char* out, int cap);
int nf_shape_vertex_count(NiflyShape*);
int nf_shape_triangle_count(NiflyShape*);
int nf_shape_verts(NiflyFile*, NiflyShape*, float* out, int cap); /* cap = vertex count */
int nf_shape_uvs(NiflyFile*, NiflyShape*, float* out, int cap);
int nf_shape_normals(NiflyFile*, NiflyShape*, float* out, int cap);
void nf_shape_set_normals(NiflyFile*, NiflyShape*, const float* normals, int count); /* count must equal vertex count */
int nf_shape_tris(NiflyFile*, NiflyShape*, uint16_t* out, int cap); /* cap = triangle count */
void nf_shape_rename(NiflyShape*, const char* name);

/* ----------------------------------------------------------- partitions */
/* triParts holds one partition index per triangle, -1 = unassigned. */

int nf_shape_partition_count(NiflyFile*, NiflyShape*);
int nf_shape_partitions(NiflyFile*, NiflyShape*, NiflyPartition* out, int cap);
int nf_shape_partition_tri_count(NiflyFile*, NiflyShape*);
int nf_shape_partition_tris(NiflyFile*, NiflyShape*, int32_t* out, int cap);
void nf_shape_set_partitions(NiflyFile*, NiflyShape*, const NiflyPartition* parts, int nparts,
							 const int32_t* tri_parts, int ntri_parts);

/* ---------------------------------------------------------------- bones */
/* pos is the position in the shape's bone list (same index as
 * NifFile::GetShapeBoneWeights). */

int nf_shape_bone_count(NiflyFile*, NiflyShape*);
int nf_shape_bone_names(NiflyFile*, NiflyShape*, char* out, int cap); /* '\n' joined, duplicates kept */
int nf_shape_bone_ids(NiflyFile*, NiflyShape*, int32_t* out, int cap); /* node block indices */
int nf_shape_bone_weight_count(NiflyFile*, NiflyShape*, int pos);
int nf_shape_bone_weights(NiflyFile*, NiflyShape*, int pos, NiflyVertexWeight* out, int cap);

/* ------------------------------------------------------------ transforms */

int nf_shape_global_to_skin(NiflyFile*, NiflyShape*, NiflyTransform* out); /* 1 = stored */
void nf_shape_set_global_to_skin(NiflyFile*, NiflyShape*, const NiflyTransform*);
int nf_shape_skin_to_bone(NiflyFile*, NiflyShape*, const char* bone, NiflyTransform* out);
void nf_shape_set_skin_to_bone(NiflyFile*, NiflyShape*, const char* bone, const NiflyTransform*);

/* -------------------------------------------------------------- skinning */

void nf_shape_create_skinning(NiflyFile*, NiflyShape*);
NiflyNode* nf_add_bone(NiflyFile*, NiflyShape*, const char* name,
					   const NiflyTransform* xform_to_parent, const char* parent_name);

/* ------------------------------------------------- whole-shape weights */
/* Whole-shape atomic weight I/O for BSTriShape (Skyrim SE / FO4).
 *
 * `nf_shape_weights_get` returns the number of (vertex, bone, weight) entries
 * (each vertex has at most 4) and fills `out` up to `cap`. Pass `out = NULL`
 * with `cap = 0` to probe the count.
 *
 * `nf_shape_weights_set` REPLACES every vertex's weights (no merge): it clears
 * the vertex data, aggregates/normalizes the input (sum duplicate bones, keep
 * the strongest 4), rebuilds `NiSkinData.bones[].vertexWeights`, and regenerates
 * the partition `vertexWeights`/`boneIndices` that OS/the game actually read.
 * This is the only write path that keeps all three representations in sync. */
int nf_shape_weights_get(NiflyFile*, NiflyShape*, NiflyShapeWeight* out, int cap);
void nf_shape_weights_set(NiflyFile*, NiflyShape*, const NiflyShapeWeight* pairs, int npairs);

/* 读取“OS/游戏真正使用”的分区权重（NiSkinPartition.partitions[].vertexWeights +
 * boneIndices，并把 partition-local 骨索引映射回调色板位置）。audit 工具应当用它，
 * 而不是 `nf_shape_weights_get`（后者读的是 nifly 的 vertData 副本）。 */
int nf_shape_weights_get_partition(NiflyFile*, NiflyShape*, NiflyShapeWeight* out, int cap);

/* -------------------------------------------------------------- textures */
/* slot is the raw zero-based index inside BSShaderTextureSet (or the
 * BSEffectShaderProperty texture fields when no texture set exists). */

int nf_shape_texture_slot_count(NiflyFile*, NiflyShape*);
int nf_shape_texture(NiflyFile*, NiflyShape*, int slot, char* out, int cap); /* 0 = empty */
void nf_shape_set_texture(NiflyFile*, NiflyShape*, int slot, const char* path);
int nf_shape_copy_shader(NiflyFile* dst, NiflyShape* dst_shape,
						 NiflyFile* src, NiflyShape* src_shape); /* 1 = copied */

/* ------------------------------------------------------------ shape data */

NiflyShape* nf_create_shape_from_data(NiflyFile*, const char* name,
									  const float* verts, int nverts,
									  const uint16_t* tris, int ntris,
									  const float* uvs, const float* normals);

/* ------------------------------------------------------------------ nodes */

NiflyNode* nf_root(NiflyFile*);
int nf_node_count(NiflyFile*);
NiflyNode* nf_node_at(NiflyFile*, int index);
NiflyNode* nf_node_by_name(NiflyFile*, const char* name);
NiflyNode* nf_node_parent(NiflyFile*, NiflyNode*);
int nf_node_name(NiflyNode*, char* out, int cap);
void nf_node_transform(NiflyNode*, NiflyTransform* out); /* to parent */

#ifdef __cplusplus
}
#endif

#endif /* NIFLY_C_H */
