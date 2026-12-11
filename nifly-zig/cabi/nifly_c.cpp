/*
 * nifly_c.cpp - C ABI shim over the vendored nifly C++ library.
 *
 * All strings are UTF-8. Output strings use the two-call pattern described in
 * nifly_c.h. Handles are plain pointers into the owning NiflyFile.
 */
#include "nifly_c.h"

#include "NifFile.hpp"

#include <algorithm>
#include <cstring>
#include <filesystem>
#include <map>
#include <sstream>
#include <string>
#include <unordered_map>
#include <vector>

struct NiflyFile {
	nifly::NifFile file;
};

namespace {

int copyOut(const std::string& s, char* buf, int cap) {
	const int need = static_cast<int>(s.size());
	if (buf && cap > 0) {
		const size_t n = std::min<size_t>(static_cast<size_t>(need), static_cast<size_t>(cap));
		if (n)
			memcpy(buf, s.data(), n);
	}
	return need;
}

inline nifly::NiShape* asShape(NiflyShape* shape) {
	return static_cast<nifly::NiShape*>(shape);
}

inline nifly::NiNode* asNode(NiflyNode* node) {
	return static_cast<nifly::NiNode*>(node);
}

nifly::MatTransform toMat(const NiflyTransform& xf) {
	nifly::MatTransform m;
	m.translation = nifly::Vector3(xf.translation[0], xf.translation[1], xf.translation[2]);
	m.rotation = nifly::Matrix3(xf.rotation[0][0], xf.rotation[0][1], xf.rotation[0][2],
								xf.rotation[1][0], xf.rotation[1][1], xf.rotation[1][2],
								xf.rotation[2][0], xf.rotation[2][1], xf.rotation[2][2]);
	m.scale = xf.scale;
	return m;
}

void fromMat(const nifly::MatTransform& m, NiflyTransform* out) {
	out->translation[0] = m.translation.x;
	out->translation[1] = m.translation.y;
	out->translation[2] = m.translation.z;
	for (int r = 0; r < 3; r++) {
		const nifly::Vector3& row = m.rotation[r];
		out->rotation[r][0] = row.x;
		out->rotation[r][1] = row.y;
		out->rotation[r][2] = row.z;
	}
	out->scale = m.scale;
}

} // namespace

/* ------------------------------------------------------------------ file */

NiflyFile* nf_open(const char* utf8_path) {
	if (!utf8_path)
		return nullptr;

	NiflyFile* nf = new NiflyFile();
	if (nf->file.Load(std::filesystem::u8path(utf8_path)) != 0) {
		delete nf;
		return nullptr;
	}
	return nf;
}

NiflyFile* nf_open_buffer(const uint8_t* buf, int len) {
	if (!buf || len <= 0)
		return nullptr;

	std::string s(reinterpret_cast<const char*>(buf), static_cast<size_t>(len));
	std::istringstream iss(s, std::ios::binary);

	NiflyFile* nf = new NiflyFile();
	if (nf->file.Load(iss) != 0) {
		delete nf;
		return nullptr;
	}
	return nf;
}

int nf_save(NiflyFile* nf, const char* utf8_path) {
	if (!nf || !utf8_path)
		return 1;
	return nf->file.Save(std::filesystem::u8path(utf8_path));
}

int nf_save_buffer(NiflyFile* nf, uint8_t* out, int cap) {
	if (!nf)
		return 0;

	std::ostringstream oss(std::ios::binary);
	if (nf->file.Save(oss) != 0)
		return 0;

	std::string s = oss.str();
	const int need = static_cast<int>(s.size());

	if (out && cap >= need)
		memcpy(out, s.data(), static_cast<size_t>(need));

	return need;
}

void nf_close(NiflyFile* nf) {
	delete nf;
}

int nf_game_name(NiflyFile* nf, char* out, int cap) {
	if (!nf)
		return 0;
	return copyOut(nf->file.GetHeader().GetVersion().GetVersionInfo(), out, cap);
}

/* --------------------------------------------------------------- shapes */

int nf_shape_count(NiflyFile* nf) {
	if (!nf)
		return 0;
	return static_cast<int>(nf->file.GetShapes().size());
}

NiflyShape* nf_shape_at(NiflyFile* nf, int index) {
	if (!nf || index < 0)
		return nullptr;
	std::vector<nifly::NiShape*> shapes = nf->file.GetShapes();
	if (index >= static_cast<int>(shapes.size()))
		return nullptr;
	return shapes[static_cast<size_t>(index)];
}

NiflyShape* nf_shape_by_name(NiflyFile* nf, const char* name) {
	if (!nf || !name)
		return nullptr;
	return nf->file.FindBlockByName<nifly::NiShape>(name);
}

int nf_delete_shape(NiflyFile* nf, const char* name) {
	if (!nf || !name)
		return 0;

	nifly::NiShape* shape = nf->file.FindBlockByName<nifly::NiShape>(name);
	if (!shape)
		return 0;

	// DeleteShape 连带删除着色器、蒙皮、分区等子块，但保留被其他形状共用的骨骼节点。
	nf->file.DeleteShape(shape);
	return 1;
}

int nf_shape_name(NiflyShape* shape, char* out, int cap) {
	if (!shape)
		return 0;
	return copyOut(asShape(shape)->name.get(), out, cap);
}

int nf_shape_vertex_count(NiflyShape* shape) {
	if (!shape)
		return 0;
	return static_cast<int>(asShape(shape)->GetNumVertices());
}

int nf_shape_triangle_count(NiflyShape* shape) {
	if (!shape)
		return 0;
	return static_cast<int>(asShape(shape)->GetNumTriangles());
}

int nf_shape_verts(NiflyFile* nf, NiflyShape* shape, float* out, int cap) {
	if (!nf || !shape || !out || cap <= 0)
		return 0;

	std::vector<nifly::Vector3> verts;
	if (!nf->file.GetVertsForShape(asShape(shape), verts))
		return 0;

	int n = std::min<int>(cap, static_cast<int>(verts.size()));
	for (int i = 0; i < n; i++) {
		out[i * 3 + 0] = verts[static_cast<size_t>(i)].x;
		out[i * 3 + 1] = verts[static_cast<size_t>(i)].y;
		out[i * 3 + 2] = verts[static_cast<size_t>(i)].z;
	}
	return n;
}

int nf_shape_uvs(NiflyFile* nf, NiflyShape* shape, float* out, int cap) {
	if (!nf || !shape || !out || cap <= 0)
		return 0;

	std::vector<nifly::Vector2> uvs;
	if (!nf->file.GetUvsForShape(asShape(shape), uvs))
		return 0;

	int n = std::min<int>(cap, static_cast<int>(uvs.size()));
	for (int i = 0; i < n; i++) {
		out[i * 2 + 0] = uvs[static_cast<size_t>(i)].u;
		out[i * 2 + 1] = uvs[static_cast<size_t>(i)].v;
	}
	return n;
}

int nf_shape_normals(NiflyFile* nf, NiflyShape* shape, float* out, int cap) {
	if (!nf || !shape || !out || cap <= 0)
		return 0;

	const std::vector<nifly::Vector3>* norms = nf->file.GetNormalsForShape(asShape(shape));
	if (!norms)
		return 0;

	int n = std::min<int>(cap, static_cast<int>(norms->size()));
	for (int i = 0; i < n; i++) {
		out[i * 3 + 0] = (*norms)[static_cast<size_t>(i)].x;
		out[i * 3 + 1] = (*norms)[static_cast<size_t>(i)].y;
		out[i * 3 + 2] = (*norms)[static_cast<size_t>(i)].z;
	}
	return n;
}

void nf_shape_set_normals(NiflyFile* nf, NiflyShape* shape, const float* normals, int count) {
	if (!nf || !shape || !normals || count <= 0)
		return;

	auto* shapePtr = asShape(shape);
	const int nv = static_cast<int>(shapePtr->GetNumVertices());
	if (count != nv)
		return;

	std::vector<nifly::Vector3> norms;
	norms.reserve(static_cast<size_t>(nv));
	for (int i = 0; i < nv; i++)
		norms.emplace_back(normals[i * 3 + 0], normals[i * 3 + 1], normals[i * 3 + 2]);

	nf->file.SetNormalsForShape(shapePtr, norms);
}

int nf_shape_tris(NiflyFile* nf, NiflyShape* shape, uint16_t* out, int cap) {
	if (!nf || !shape || !out || cap <= 0)
		return 0;

	std::vector<nifly::Triangle> tris;
	if (!asShape(shape)->GetTriangles(tris))
		return 0;

	int n = std::min<int>(cap, static_cast<int>(tris.size()));
	for (int i = 0; i < n; i++) {
		const nifly::Triangle& t = tris[static_cast<size_t>(i)];
		out[i * 3 + 0] = t.p1;
		out[i * 3 + 1] = t.p2;
		out[i * 3 + 2] = t.p3;
	}
	return n;
}

void nf_shape_rename(NiflyShape* shape, const char* name) {
	if (!shape || !name)
		return;
	asShape(shape)->name.get() = name;
}

/* ----------------------------------------------------------- partitions */

int nf_shape_partition_count(NiflyFile* nf, NiflyShape* shape) {
	if (!nf || !shape)
		return 0;

	nifly::NiVector<nifly::BSDismemberSkinInstance::PartitionInfo> info;
	std::vector<int> triParts;
	if (!nf->file.GetShapePartitions(asShape(shape), info, triParts))
		return 0;
	return static_cast<int>(info.size());
}

int nf_shape_partitions(NiflyFile* nf, NiflyShape* shape, NiflyPartition* out, int cap) {
	if (!nf || !shape || !out || cap <= 0)
		return 0;

	nifly::NiVector<nifly::BSDismemberSkinInstance::PartitionInfo> info;
	std::vector<int> triParts;
	if (!nf->file.GetShapePartitions(asShape(shape), info, triParts))
		return 0;

	int n = std::min<int>(cap, static_cast<int>(info.size()));
	for (int i = 0; i < n; i++) {
		const nifly::BSDismemberSkinInstance::PartitionInfo& p = info[static_cast<uint32_t>(i)];
		out[i].flags = static_cast<uint16_t>(p.flags);
		out[i].part_id = p.partID;
	}
	return n;
}

int nf_shape_partition_tri_count(NiflyFile* nf, NiflyShape* shape) {
	if (!nf || !shape)
		return 0;

	nifly::NiVector<nifly::BSDismemberSkinInstance::PartitionInfo> info;
	std::vector<int> triParts;
	if (!nf->file.GetShapePartitions(asShape(shape), info, triParts))
		return 0;
	return static_cast<int>(triParts.size());
}

int nf_shape_partition_tris(NiflyFile* nf, NiflyShape* shape, int32_t* out, int cap) {
	if (!nf || !shape || !out || cap <= 0)
		return 0;

	nifly::NiVector<nifly::BSDismemberSkinInstance::PartitionInfo> info;
	std::vector<int> triParts;
	if (!nf->file.GetShapePartitions(asShape(shape), info, triParts))
		return 0;

	int n = std::min<int>(cap, static_cast<int>(triParts.size()));
	for (int i = 0; i < n; i++)
		out[i] = static_cast<int32_t>(triParts[static_cast<size_t>(i)]);
	return n;
}

void nf_shape_set_partitions(NiflyFile* nf, NiflyShape* shape, const NiflyPartition* parts, int nparts,
							 const int32_t* tri_parts, int ntri_parts) {
	if (!nf || !shape || nparts < 0 || ntri_parts < 0)
		return;
	if (nparts > 0 && !parts)
		return;
	if (ntri_parts > 0 && !tri_parts)
		return;

	nifly::NiVector<nifly::BSDismemberSkinInstance::PartitionInfo> info(static_cast<uint32_t>(nparts));
	for (int i = 0; i < nparts; i++) {
		info[static_cast<uint32_t>(i)].flags = static_cast<nifly::PartitionFlags>(parts[i].flags);
		info[static_cast<uint32_t>(i)].partID = parts[i].part_id;
	}

	std::vector<int> tri;
	if (ntri_parts > 0)
		tri.assign(tri_parts, tri_parts + ntri_parts);
	nf->file.SetShapePartitions(asShape(shape), info, tri, true);
}

/* ---------------------------------------------------------------- bones */

int nf_shape_bone_count(NiflyFile* nf, NiflyShape* shape) {
	if (!nf || !shape)
		return 0;

	std::vector<std::string> bones;
	return static_cast<int>(nf->file.GetShapeBoneList(asShape(shape), bones));
}

int nf_shape_bone_names(NiflyFile* nf, NiflyShape* shape, char* out, int cap) {
	if (!nf || !shape)
		return 0;

	std::vector<std::string> bones;
	nf->file.GetShapeBoneList(asShape(shape), bones);

	std::string joined;
	for (size_t i = 0; i < bones.size(); i++) {
		if (i)
			joined += '\n';
		joined += bones[i];
	}
	return copyOut(joined, out, cap);
}

int nf_shape_bone_ids(NiflyFile* nf, NiflyShape* shape, int32_t* out, int cap) {
	if (!nf || !shape || !out || cap <= 0)
		return 0;

	std::vector<int> ids;
	nf->file.GetShapeBoneIDList(asShape(shape), ids);

	int n = std::min<int>(cap, static_cast<int>(ids.size()));
	for (int i = 0; i < n; i++)
		out[i] = static_cast<int32_t>(ids[static_cast<size_t>(i)]);
	return n;
}

int nf_shape_bone_weight_count(NiflyFile* nf, NiflyShape* shape, int pos) {
	if (!nf || !shape || pos < 0)
		return 0;

	std::vector<int> ids;
	nf->file.GetShapeBoneIDList(asShape(shape), ids);
	if (pos >= static_cast<int>(ids.size()))
		return 0;

	std::unordered_map<uint16_t, float> weights;
	nf->file.GetShapeBoneWeights(asShape(shape), static_cast<uint32_t>(pos), weights);
	return static_cast<int>(weights.size());
}

int nf_shape_bone_weights(NiflyFile* nf, NiflyShape* shape, int pos, NiflyVertexWeight* out, int cap) {
	if (!nf || !shape || !out || cap <= 0 || pos < 0)
		return 0;

	std::vector<int> ids;
	nf->file.GetShapeBoneIDList(asShape(shape), ids);
	if (pos >= static_cast<int>(ids.size()))
		return 0;

	std::unordered_map<uint16_t, float> weights;
	nf->file.GetShapeBoneWeights(asShape(shape), static_cast<uint32_t>(pos), weights);

	std::map<uint16_t, float> sorted(weights.begin(), weights.end());
	int n = std::min<int>(cap, static_cast<int>(sorted.size()));
	int i = 0;
	for (auto& kv : sorted) {
		if (i >= n)
			break;
		out[i].vertex = kv.first;
		out[i].weight = kv.second;
		i++;
	}
	return i;
}

/* ------------------------------------------------------------ transforms */

int nf_shape_global_to_skin(NiflyFile* nf, NiflyShape* shape, NiflyTransform* out) {
	if (!nf || !shape || !out)
		return 0;

	nifly::MatTransform xf;
	if (!nf->file.GetShapeTransformGlobalToSkin(asShape(shape), xf))
		return 0;
	fromMat(xf, out);
	return 1;
}

void nf_shape_set_global_to_skin(NiflyFile* nf, NiflyShape* shape, const NiflyTransform* xf) {
	if (!nf || !shape || !xf)
		return;
	nf->file.SetShapeTransformGlobalToSkin(asShape(shape), toMat(*xf));
}

int nf_shape_skin_to_bone(NiflyFile* nf, NiflyShape* shape, const char* bone, NiflyTransform* out) {
	if (!nf || !shape || !bone || !out)
		return 0;

	nifly::MatTransform xf;
	if (!nf->file.GetShapeTransformSkinToBone(asShape(shape), bone, xf))
		return 0;
	fromMat(xf, out);
	return 1;
}

void nf_shape_set_skin_to_bone(NiflyFile* nf, NiflyShape* shape, const char* bone, const NiflyTransform* xf) {
	if (!nf || !shape || !bone || !xf)
		return;

	std::vector<std::string> bones;
	nf->file.GetShapeBoneList(asShape(shape), bones);
	const std::string name = bone;
	for (size_t i = 0; i < bones.size(); i++) {
		if (bones[i] == name) {
			nf->file.SetShapeTransformSkinToBone(asShape(shape), static_cast<uint32_t>(i), toMat(*xf));
			return;
		}
	}
}

/* -------------------------------------------------------------- skinning */

void nf_shape_create_skinning(NiflyFile* nf, NiflyShape* shape) {
	if (!nf || !shape)
		return;
	nf->file.CreateSkinning(asShape(shape));
}

NiflyNode* nf_add_bone(NiflyFile* nf, NiflyShape* shape, const char* name,
					   const NiflyTransform* xform_to_parent, const char* parent_name) {
	if (!nf || !name)
		return nullptr;

	nifly::MatTransform xf;
	if (xform_to_parent)
		xf = toMat(*xform_to_parent);

	nifly::NiNode* parent = parent_name ? nf->file.FindBlockByName<nifly::NiNode>(parent_name) : nullptr;

	nifly::NiNode* node = nf->file.FindBlockByName<nifly::NiNode>(name);
	if (!node)
		node = nf->file.AddNode(name, xf, parent);
	// 节点已存在时不覆盖其变换。参考骨架（扁平 ShapeData）的局部值等于世界坐标，
	// 写进完整层级骨架（局部相对父骨）的节点变换槽，会把骨骼瞬移到错误位置，
	// 连带拉歪所有蒙皮到它的网格（Sangria boots 的右小腿即因此被拉成尖刺）。
	// 这里只确保节点存在，再由下方 shape 分支把它追加到形状调色板。
	if (!node)
		return nullptr;

	if (shape) {
		auto* shapePtr = asShape(shape);
		std::vector<std::string> bones;
		nf->file.GetShapeBoneList(shapePtr, bones);
		const std::string boneName = name;
		if (std::find(bones.begin(), bones.end(), boneName) == bones.end()) {
			// 只追加，不调用 SetShapeBoneList：后者在骨骼数量变化时会清空并重建
			// NiSkinData::bones，把已有骨骼的 skin->bone 绑定矩阵（boneTransform）
			// 和每骨权重一起丢掉。绑定矩阵一旦变成单位阵，游戏会把顶点按骨骼世界
			// 矩阵再变换一次（双重变换），表现为整个网格朝骨骼方向拉伸成橡胶人。
			auto& hdr = nf->file.GetHeader();
			auto* skinInst = hdr.GetBlock<nifly::NiSkinInstance>(shapePtr->SkinInstanceRef());
			auto* skinData = skinInst ? hdr.GetBlock(skinInst->dataRef) : nullptr;
			if (skinInst && skinData) {
				skinInst->boneRefs.AddBlockRef(nf->file.GetBlockID(node));
				skinData->bones.emplace_back();
				skinData->numBones = static_cast<uint32_t>(skinData->bones.size());
			} else {
				// 未蒙皮形状没有 NiSkinData：交给 nifly 整表写入（不存在要保住的绑定数据）。
				bones.push_back(boneName);
				nf->file.SetShapeBoneList(shapePtr, bones);
			}
		}
	}

	return node;
}

/* ------------------------------------------------------- whole-shape weights */

int nf_shape_weights_get(NiflyFile* nf, NiflyShape* shape, NiflyShapeWeight* out, int cap) {
	if (!nf || !shape)
		return 0;

	auto* triShape = dynamic_cast<nifly::BSTriShape*>(asShape(shape));
	if (!triShape)
		return 0;

	int n = 0;
	const uint16_t nv = static_cast<uint16_t>(triShape->vertData.size());
	for (uint16_t v = 0; v < nv; v++) {
		const auto& vd = triShape->vertData[v];
		for (int s = 0; s < 4; s++) {
			if (vd.weights[s] <= 0.0f)
				continue;
			if (out && n < cap) {
				out[n].vertex = v;
				out[n].bone = vd.weightBones[s];
				out[n].weight = vd.weights[s];
			}
			n++;
		}
	}
	return n;
}

void nf_shape_weights_set(NiflyFile* nf, NiflyShape* shape, const NiflyShapeWeight* pairs, int npairs) {
	if (!nf || !shape || !pairs || npairs < 0)
		return;

	auto* shapePtr = asShape(shape);
	auto* triShape = dynamic_cast<nifly::BSTriShape*>(shapePtr);
	if (!triShape)
		return;

	const uint16_t nv = static_cast<uint16_t>(triShape->vertData.size());

	// 1) 清空每个顶点的 4 个权重槽，避免旧权重残留挤占名额。
	for (auto& vd : triShape->vertData) {
		for (int s = 0; s < 4; s++) {
			vd.weights[s] = 0.0f;
			vd.weightBones[s] = 0;
		}
	}

	// 2) 按顶点聚合：同名骨相加，最终只保留最强的 4 根。
	struct Slot {
		uint8_t bone;
		float weight;
	};
	std::vector<std::vector<Slot>> perVertex(nv);
	for (int i = 0; i < npairs; i++) {
		const NiflyShapeWeight& p = pairs[i];
		if (p.vertex >= nv || p.weight <= 0.0f)
			continue;
		auto& slots = perVertex[p.vertex];
		bool merged = false;
		for (auto& s : slots) {
			if (s.bone == p.bone) {
				s.weight += p.weight;
				merged = true;
				break;
			}
		}
		if (!merged)
			slots.push_back({p.bone, p.weight});
	}

	// 3) 每顶点归一化后写回顶点数据（nifly 的读路径与保存的 vertData 都用它）。
	for (uint16_t v = 0; v < nv; v++) {
		auto& slots = perVertex[v];
		if (slots.empty())
			continue;
		if (slots.size() > 4) {
			std::sort(slots.begin(), slots.end(),
					  [](const Slot& a, const Slot& b) { return a.weight > b.weight; });
			slots.resize(4);
		}
		float sum = 0.0f;
		for (const auto& s : slots)
			sum += s.weight;
		if (sum <= 0.0f)
			continue;
		for (size_t s = 0; s < slots.size(); s++) {
			triShape->vertData[v].weightBones[s] = slots[s].bone;
			triShape->vertData[v].weights[s] = slots[s].weight / sum;
		}
	}

	// 4) 重建 NiSkinData 的每骨稀疏权重：UpdateSkinPartitions 从这里取数据。
	auto* skinInst = nf->file.GetHeader().GetBlock<nifly::NiSkinInstance>(shapePtr->SkinInstanceRef());
	if (!skinInst)
		return;
	auto* skinData = nf->file.GetHeader().GetBlock(skinInst->dataRef);
	if (!skinData)
		return;

	for (auto& bone : skinData->bones)
		bone.vertexWeights.clear();
	for (uint16_t v = 0; v < nv; v++) {
		const auto& vd = triShape->vertData[v];
		for (int s = 0; s < 4; s++) {
			if (vd.weights[s] <= 0.0f)
				continue;
			const uint8_t b = vd.weightBones[s];
			if (b >= skinData->bones.size())
				continue;
			skinData->bones[b].vertexWeights.emplace_back(nifly::SkinWeight(v, vd.weights[s]));
		}
	}
	for (auto& bone : skinData->bones)
		bone.numVertices = static_cast<uint16_t>(bone.vertexWeights.size());
	skinData->hasVertWeights = true;

	// 5) 由 NiSkinData 重建分区 vertexWeights/boneIndices —— OS/游戏真正读取的就是这层。
	nf->file.UpdateSkinPartitions(shapePtr);
}

int nf_shape_weights_get_partition(NiflyFile* nf, NiflyShape* shape, NiflyShapeWeight* out, int cap) {
	if (!nf || !shape)
		return 0;

	auto* shapePtr = asShape(shape);
	auto* skinInst = nf->file.GetHeader().GetBlock<nifly::NiSkinInstance>(shapePtr->SkinInstanceRef());
	if (!skinInst)
		return 0;
	auto* skinPart = nf->file.GetHeader().GetBlock(skinInst->skinPartitionRef);
	if (!skinPart)
		return 0;

	int n = 0;
	for (auto& part : skinPart->partitions) {
		if (!part.hasVertexWeights || !part.hasBoneIndices)
			continue;
		const size_t count = std::min(part.vertexMap.size(), part.vertexWeights.size());
		for (size_t i = 0; i < count; i++) {
			const auto& w = part.vertexWeights[i];
			nifly::BoneIndices bi;
			if (i < part.boneIndices.size())
				bi = part.boneIndices[i];
			const float ws[4] = {w.w1, w.w2, w.w3, w.w4};
			const uint8_t bs[4] = {bi.i1, bi.i2, bi.i3, bi.i4};
			for (int s = 0; s < 4; s++) {
				if (ws[s] <= 0.0f)
					continue;
				uint8_t paletteBone = 0;
				if (bs[s] < part.bones.size())
					paletteBone = static_cast<uint8_t>(part.bones[bs[s]]);
				if (out && n < cap) {
					out[n].vertex = part.vertexMap[i];
					out[n].bone = paletteBone;
					out[n].weight = ws[s];
				}
				n++;
			}
		}
	}
	return n;
}

/* -------------------------------------------------------------- textures */

int nf_shape_texture_slot_count(NiflyFile* nf, NiflyShape* shape) {
	if (!nf || !shape)
		return 0;

	nifly::NiShader* shader = nf->file.GetShader(asShape(shape));
	if (!shader)
		return 0;

	auto* prop = dynamic_cast<nifly::BSShaderProperty*>(shader);
	if (!prop)
		return 0;

	const nifly::NiBlockRef<nifly::BSShaderTextureSet>* texRef = prop->TextureSetRef();
	auto* texSet = nf->file.GetHeader().GetBlock<nifly::BSShaderTextureSet>(texRef);
	if (!texSet)
		return 0;

	return static_cast<int>(texSet->textures.size());
}

int nf_shape_texture(NiflyFile* nf, NiflyShape* shape, int slot, char* out, int cap) {
	if (!nf || !shape || slot < 0)
		return 0;

	std::string tex;
	if (nf->file.GetTextureSlot(asShape(shape), tex, static_cast<uint32_t>(slot)) == 0)
		return 0;
	return copyOut(tex, out, cap);
}

void nf_shape_set_texture(NiflyFile* nf, NiflyShape* shape, int slot, const char* path) {
	if (!nf || !shape || !path || slot < 0)
		return;

	std::string tex = path;
	nf->file.SetTextureSlot(asShape(shape), tex, static_cast<uint32_t>(slot));
}

int nf_shape_copy_shader(NiflyFile* dst, NiflyShape* dst_shape, NiflyFile* src, NiflyShape* src_shape) {
	if (!dst || !dst_shape || !src || !src_shape)
		return 0;

	nifly::NiShader* srcShader = src->file.GetShader(asShape(src_shape));
	if (!srcShader)
		return 0;

	nifly::NiShape* dstShape = asShape(dst_shape);
	nifly::NiBlockRef<nifly::NiShader>* shaderRef = dstShape->ShaderPropertyRef();
	if (!shaderRef)
		return 0;

	std::unique_ptr<nifly::NiShader> clone = srcShader->Clone();
	const uint32_t id = dst->file.GetHeader().AddBlock(std::move(clone));

	nifly::NiShader* dstShader = dst->file.GetHeader().GetBlock<nifly::NiShader>(id);
	if (!dstShader)
		return 0;

	// Cross-file clone: the cloned shader still references the source file's
	// block indices, so clone its children (texture set) into this file.
	if (src != dst)
		dst->file.CloneChildren(dstShader, &src->file);

	shaderRef->index = id;
	return 1;
}

/* ------------------------------------------------------------ shape data */

NiflyShape* nf_create_shape_from_data(NiflyFile* nf, const char* name,
									  const float* verts, int nverts,
									  const uint16_t* tris, int ntris,
									  const float* uvs, const float* normals) {
	if (!nf || !name || !verts || !tris || nverts < 0 || ntris < 0)
		return nullptr;

	std::vector<nifly::Vector3> v(static_cast<size_t>(nverts));
	for (int i = 0; i < nverts; i++)
		v[static_cast<size_t>(i)] = nifly::Vector3(verts[i * 3 + 0], verts[i * 3 + 1], verts[i * 3 + 2]);

	std::vector<nifly::Triangle> t(static_cast<size_t>(ntris));
	for (int i = 0; i < ntris; i++)
		t[static_cast<size_t>(i)] = nifly::Triangle(tris[i * 3 + 0], tris[i * 3 + 1], tris[i * 3 + 2]);

	std::vector<nifly::Vector2> uv;
	if (uvs) {
		uv.resize(static_cast<size_t>(nverts));
		for (int i = 0; i < nverts; i++)
			uv[static_cast<size_t>(i)] = nifly::Vector2(uvs[i * 2 + 0], uvs[i * 2 + 1]);
	}

	std::vector<nifly::Vector3> norms;
	if (normals) {
		norms.resize(static_cast<size_t>(nverts));
		for (int i = 0; i < nverts; i++)
			norms[static_cast<size_t>(i)] =
				nifly::Vector3(normals[i * 3 + 0], normals[i * 3 + 1], normals[i * 3 + 2]);
	}

	return nf->file.CreateShapeFromData(name, &v, &t, uvs ? &uv : nullptr, normals ? &norms : nullptr);
}

/* ------------------------------------------------------------------ nodes */

NiflyNode* nf_root(NiflyFile* nf) {
	if (!nf)
		return nullptr;
	return nf->file.GetRootNode();
}

int nf_node_count(NiflyFile* nf) {
	if (!nf)
		return 0;
	return static_cast<int>(nf->file.GetNodes().size());
}

NiflyNode* nf_node_at(NiflyFile* nf, int index) {
	if (!nf || index < 0)
		return nullptr;
	std::vector<nifly::NiNode*> nodes = nf->file.GetNodes();
	if (index >= static_cast<int>(nodes.size()))
		return nullptr;
	return nodes[static_cast<size_t>(index)];
}

NiflyNode* nf_node_by_name(NiflyFile* nf, const char* name) {
	if (!nf || !name)
		return nullptr;
	return nf->file.FindBlockByName<nifly::NiNode>(name);
}

NiflyNode* nf_node_parent(NiflyFile* nf, NiflyNode* node) {
	if (!nf || !node)
		return nullptr;
	return nf->file.GetParentNode(asNode(node));
}

int nf_node_name(NiflyNode* node, char* out, int cap) {
	if (!node)
		return 0;
	return copyOut(asNode(node)->name.get(), out, cap);
}

void nf_node_transform(NiflyNode* node, NiflyTransform* out) {
	if (!node || !out)
		return;
	fromMat(asNode(node)->transform, out);
}
