/* SPDX-License-Identifier: GPL-3.0-or-later
 *
 * stub_headers/pipe_interfaces/ai_detection_t.h — HOST TEST STUB.
 *
 * Restates the ai_detection_t layout from ModalAI's public
 * documentation (docs.modalai.com/voxl-tflite-server/, also
 * voxl_integration_spec.md §3.1) so voxl_translate.c compiles on a
 * host with system gcc. NOT the SDK header: on the VOXL board the
 * real SDK header is used instead (the -I path selects which).
 *
 * BUF_LEN = 64: the documented struct uses char[BUF_LEN] for
 * class_name/cam, and the wire size implied by ModalAI's own
 * worked examples is 64-byte strings. Re-verify against the
 * installed SDK header at build time on the board — if it differs,
 * the board build (not this stub) governs.
 *
 * No ModalAI code is copied here: this is a fresh re-statement of
 * a documented interface layout (spec §9).
 */
#ifndef STUB_AI_DETECTION_T_H
#define STUB_AI_DETECTION_T_H

#include <stdint.h>

#ifndef BUF_LEN
#define BUF_LEN 64
#endif

/* Magic stamped by voxl-tflite-server into every detection.
 * The SDK's VALUE lives in its header (AI_DETECTION_MAGIC_NUMBER)
 * and is used by the board build. The value below is a HARNESS
 * placeholder only — it lets test_harness.c exercise the
 * magic-check path; it is NOT the SDK's constant and must never
 * be used on the board. */
#ifndef AI_DETECTION_MAGIC_NUMBER
#define AI_DETECTION_MAGIC_NUMBER 0xABCD1234u
#endif

typedef struct ai_detection_t {
    uint32_t magic_number;
    int64_t  timestamp_ns;
    uint32_t class_id;
    int32_t  frame_id;
    char     class_name[BUF_LEN];
    char     cam[BUF_LEN];
    float    class_confidence;
    float    detection_confidence;
    float    x_min;
    float    y_min;
    float    x_max;
    float    y_max;
} __attribute__((packed)) ai_detection_t;

#endif /* STUB_AI_DETECTION_T_H */
