/* SPDX-License-Identifier: GPL-3.0-or-later
 *
 * voxl_dedup.c — DETECT rate-limit dedup (see voxl_dedup.h).
 *
 * Pure mapping state: no sockets, no libmodal-pipe, no threads.
 */
#include "voxl_dedup.h"

#include <string.h>

void voxl_dedup_init(voxl_dedup_t *t) {
    if (t == NULL) return;
    memset(t, 0, sizeof(*t));
}

int voxl_dedup_is_duplicate(voxl_dedup_t *t, const char *label,
                            const char *cam, int64_t now_ms,
                            int64_t min_interval_ms) {
    int j;
    if (t == NULL || label == NULL || cam == NULL) return 0;
    for (j = 0; j < VOXL_DEDUP_TABLE_SIZE; j++) {
        if (t->entries[j].used &&
            strncmp(t->entries[j].label, label,
                    sizeof(t->entries[j].label)) == 0 &&
            strncmp(t->entries[j].cam, cam,
                    sizeof(t->entries[j].cam)) == 0) {
            return now_ms - t->entries[j].last_ms < min_interval_ms;
        }
    }
    return 0;
}

void voxl_dedup_stamp(voxl_dedup_t *t, const char *label,
                      const char *cam, int64_t now_ms) {
    int j;
    int slot = -1;
    if (t == NULL || label == NULL || cam == NULL) return;
    for (j = 0; j < VOXL_DEDUP_TABLE_SIZE; j++) {
        if (t->entries[j].used &&
            strncmp(t->entries[j].label, label,
                    sizeof(t->entries[j].label)) == 0 &&
            strncmp(t->entries[j].cam, cam,
                    sizeof(t->entries[j].cam)) == 0) {
            slot = j;
            break;
        }
        if (slot < 0 && !t->entries[j].used) slot = j;
    }
    if (slot < 0) return; /* table full, pair new: forward wins */
    memset(&t->entries[slot], 0, sizeof(t->entries[slot]));
    t->entries[slot].used = 1;
    t->entries[slot].last_ms = now_ms;
    strncpy(t->entries[slot].label, label,
            sizeof(t->entries[slot].label) - 1);
    strncpy(t->entries[slot].cam, cam,
            sizeof(t->entries[slot].cam) - 1);
}
