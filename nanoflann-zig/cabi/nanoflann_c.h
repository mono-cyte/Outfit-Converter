/*
 * nanoflann_c.h - nanoflann 的精确 KNN C ABI。
 *
 * 点集由调用方持有，并必须在索引销毁前保持有效且不可修改。
 * 查询结果写入调用方缓冲；距离为平方欧氏距离。
 */
#ifndef NANOFLANN_ZIG_C_H
#define NANOFLANN_ZIG_C_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum NflzScalar {
    NFLZ_SCALAR_F32 = 0,
    NFLZ_SCALAR_F64 = 1,
} NflzScalar;

typedef struct NflzIndex NflzIndex;

/* 失败返回 NULL。point_count 和 dimensions 必须大于零。 */
NflzIndex* nflz_create(
    NflzScalar scalar,
    const void* points,
    size_t point_count,
    size_t dimensions);

void nflz_destroy(NflzIndex* index);

/* 0 = 成功。k 不得超过点集大小，输出缓冲长度均为 query_count * k。 */
int nflz_search(
    const NflzIndex* index,
    const void* queries,
    size_t query_count,
    size_t k,
    size_t* out_indices,
    void* out_distances_squared);

#ifdef __cplusplus
}
#endif

#endif
