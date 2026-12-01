/* SPDX-License-Identifier: GPL-3.0-or-later
 *
 * voxl_dedup.h — DETECT rate-limit dedup for the VOXL bridge.
 *
 * Pure, host-testable: one entry per (label, camera); at most one
 * forwarded DETECT per entry per min_interval_ms. The bridge owns
 * the ORDERING contract — check first, translate, stamp the slot
 * ONLY when translation returns VOXL_JSON_OK. A detection dropped
 * by translation (below the confidence floor, bad box, bad magic)
 * must never occupy the slot, or the first VALID detection inside
 * the window would be dropped too.
 *
 * No libmodal-pipe dependency; exercised by test_harness.c.
 */
#ifndef VOXL_DEDUP_H
#define VOXL_DEDUP_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define VOXL_DEDUP_TABLE_SIZE 32

typedef struct {
    char label[64];
    char cam[64];
    int64_t last_ms;
    int used;
} voxl_dedup_entry_t;

typedef struct {
    voxl_dedup_entry_t entries[VOXL_DEDUP_TABLE_SIZE];
} voxl_dedup_t;

/* Zero the table (all slots free). */
void voxl_dedup_init(voxl_dedup_t *t);

/* 1 when a detection with this (label, cam) was stamped less than
 * min_interval_ms ago — the caller drops it. 0 otherwise. Never
 * stamps: a dropped detection must not occupy the slot (see the
 * header comment). label/cam are NUL-terminated strings. */
int voxl_dedup_is_duplicate(voxl_dedup_t *t, const char *label,
                            const char *cam, int64_t now_ms,
                            int64_t min_interval_ms);

/* Record a FORWARDED detection: occupies (or refreshes) the
 * (label, cam) slot at now_ms. Call only after translation
 * returned VOXL_JSON_OK. When the table is full and the pair is
 * new, the stamp is a no-op (forwarding wins over dedup). */
void voxl_dedup_stamp(voxl_dedup_t *t, const char *label,
                      const char *cam, int64_t now_ms);

#ifdef __cplusplus
}
#endif

#endif /* VOXL_DEDUP_H */
