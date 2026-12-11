#include "nanoflann_c.h"

#include <nanoflann.hpp>

#include <limits>
#include <new>

struct NflzIndex {
    virtual ~NflzIndex() = default;
    virtual int search(
        const void* queries,
        size_t query_count,
        size_t k,
        size_t* out_indices,
        void* out_distances_squared) const = 0;
};

namespace {

template <typename Scalar>
struct PointCloud {
    const Scalar* points;
    size_t point_count;
    size_t dimensions;

    size_t kdtree_get_point_count() const { return point_count; }

    Scalar kdtree_get_pt(size_t index, size_t component) const {
        return points[index * dimensions + component];
    }

    template <typename Bbox>
    bool kdtree_get_bbox(Bbox&) const {
        return false;
    }
};

template <typename Scalar, int Dimensions>
struct Index final : NflzIndex {
    using Cloud = PointCloud<Scalar>;
    using Distance = nanoflann::L2_Simple_Adaptor<Scalar, Cloud>;
    using Tree = nanoflann::KDTreeSingleIndexAdaptor<Distance, Cloud, Dimensions, size_t>;

    Cloud cloud;
    Tree tree;

    Index(const Scalar* points, size_t point_count, size_t dimensions)
        : cloud{points, point_count, dimensions},
          tree(
              (int32_t)dimensions,
              cloud,
              nanoflann::KDTreeSingleIndexAdaptorParams(10)) {}

    int search(
        const void* queries,
        size_t query_count,
        size_t k,
        size_t* out_indices,
        void* out_distances_squared) const override {
        const Scalar* query_points = (const Scalar*)queries;
        Scalar* distances = (Scalar*)out_distances_squared;
        for (size_t qi = 0; qi < query_count; ++qi) {
            const size_t found = tree.knnSearch(
                query_points + qi * cloud.dimensions,
                k,
                out_indices + qi * k,
                distances + qi * k);
            if (found != k) return 1;
        }
        return 0;
    }
};

template <typename Scalar>
NflzIndex* createTyped(const void* points, size_t point_count, size_t dimensions) {
    const Scalar* typed = (const Scalar*)points;
    if (dimensions == 3)
        return new (std::nothrow) Index<Scalar, 3>(typed, point_count, dimensions);
    return new (std::nothrow) Index<Scalar, -1>(typed, point_count, dimensions);
}

} // namespace

extern "C" {

NflzIndex* nflz_create(
    NflzScalar scalar,
    const void* points,
    size_t point_count,
    size_t dimensions) {
    if (!points || point_count == 0 || dimensions == 0 ||
        dimensions > (size_t)std::numeric_limits<int32_t>::max())
        return nullptr;

    if (scalar == NFLZ_SCALAR_F32)
        return createTyped<float>(points, point_count, dimensions);
    if (scalar == NFLZ_SCALAR_F64)
        return createTyped<double>(points, point_count, dimensions);
    return nullptr;
}

void nflz_destroy(NflzIndex* index) {
    delete index;
}

int nflz_search(
    const NflzIndex* index,
    const void* queries,
    size_t query_count,
    size_t k,
    size_t* out_indices,
    void* out_distances_squared) {
    if (!index || k == 0 || !out_indices || !out_distances_squared) return 1;
    if (query_count > 0 && !queries) return 1;
    return index->search(queries, query_count, k, out_indices, out_distances_squared);
}

} // extern "C"
