/* SPDX-License-Identifier: GPL-3.0-or-later
 *
 * voxl_translate.h — pipe-independent Sensor Protocol translation.
 *
 * Maps VOXL perception structs (ai_detection_t, vio_data_t) to
 * Outride Sensor Protocol JSON (voxl_integration_spec.md §5) with NO
 * libmodal-pipe dependency, so this unit compiles on a host with
 * system gcc against the stub headers under stub_headers/ and is
 * exercised by test_harness.c.
 *
 * The struct layouts come from the ModalAI pipe-interface headers:
 *   <pipe_interfaces/ai_detection_t.h>
 *   <pipe_interfaces/vio_data_t.h>
 * On the VOXL board these are the SDK headers; on a host they are
 * the stubs (same documented layout). The include path (-I)
 * selects which. This file never includes libmodal-pipe itself.
 *
 * Written fresh from the documented struct layouts in the spec —
 * no ModalAI code is copied or vendored (spec §9).
 */
#ifndef VOXL_TRANSLATE_H
#define VOXL_TRANSLATE_H

#include <stdint.h>
#include <stddef.h>

#include <pipe_interfaces/ai_detection_t.h>
#include <pipe_interfaces/vio_data_t.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Return codes from the *_to_json translators. */
#define VOXL_JSON_OK 1      /* JSON written to out[] */
#define VOXL_JSON_SKIPPED 0 /* valid input, not forwarded (below the
                               confidence floor, malformed box, bad
                               magic, ...) — the caller counts it */
#define VOXL_JSON_NOSPACE -1 /* out[] too small */

/* Context for one DETECT translation. */
typedef struct {
    /* Sensor id, e.g. "voxl2_starling" (required, non-NULL). */
    const char *sensor_id;
    /* Horizontal field of view of the camera feeding detection,
     * degrees — from the bridge config (camera datasheet /
     * voxl-camera-server config). Bearings scale linearly with
     * this value, so a wrong HFOV means wrong bearings. */
    double hfov_deg;
    /* 1 when heading_deg is valid; 0 omits bearing_deg (the
     * nose-relative bearing is still sent). */
    int has_heading;
    /* Drone heading, clockwise from north (VIO yaw + takeoff
     * alignment, or PX4 heading when available). */
    double heading_deg;
    /* Forward floor (default 0.5); detections below it are not
     * forwarded. Never below the model's own threshold. */
    double min_confidence;
    /* AI_DETECTION_MAGIC_NUMBER from the SDK header, or 0 to skip
     * the magic check. */
    uint32_t expected_magic;
} voxl_detect_ctx_t;

/* Translate one ai_detection_t into a DETECT datagram.
 *
 *   {"type":"sensor_obs","obs":"DETECT","sensor":"...",
 *    "label":"person","confidence":0.82,"bearing_deg":137.0,
 *    "bearing_rel_deg":12.5,"dist_m":null,"cam":"...","t":...}
 *
 * Bearing (spec §6.1, ESTIMATE — pinhole approximation, no lens
 * correction in v1): box center cx = (x_min + x_max) / 2 in the
 * frame's NORMALIZED coordinates (v1 assumption, verified on the
 * bench per spec §3.1); bearing_rel = (cx - 0.5) * hfov_deg;
 * bearing_deg = (heading_deg + bearing_rel) % 360 when heading is
 * known, else omitted. dist_m is always null in v1 (no depth
 * source — never estimated from box size).
 *
 * Returns VOXL_JSON_OK / VOXL_JSON_SKIPPED / VOXL_JSON_NOSPACE.
 */
int voxl_detect_to_json(char *out, size_t out_len,
                        const ai_detection_t *det,
                        const voxl_detect_ctx_t *ctx);

/* Context for one POSE translation. */
typedef struct {
    /* Sensor id (required, non-NULL). */
    const char *sensor_id;
    /* 1 when heading_deg is valid; 0 omits it. The bridge fills
     * this from voxl_vio_yaw_deg() + heading_offset_deg. */
    int has_heading;
    double heading_deg;
} voxl_pose_ctx_t;

/* Translate one vio_data_t into a POSE datagram.
 *
 *   {"type":"sensor_obs","obs":"POSE","sensor":"...",
 *    "x_m":12.4,"y_m":-3.1,"z_m":8.0,"heading_deg":137.0,
 *    "speed_mps":2.3,"quality":0.85,"state":"OK","t":...}
 *
 * x/y/z are the VIO LOCAL frame (meters relative to takeoff, FRD) —
 * NEVER GPS. speed is |vel_imu_wrt_vio|. quality is clamped 0..1
 * (NaN/missing → 0). state maps VIO_STATE_* to
 * "OK"/"INITIALIZING"/"FAILED"; any other value maps to "FAILED"
 * (fail-safe: never usable for geometry).
 *
 * Returns VOXL_JSON_OK / VOXL_JSON_NOSPACE. A FAILED pose is still
 * a valid translation (the app stores it as "VIO failed" status).
 */
int voxl_pose_to_json(char *out, size_t out_len,
                      const vio_data_t *vio,
                      const voxl_pose_ctx_t *ctx);

/* Yaw (deg) of the IMU forward axis relative to the VIO frame
 * x-axis, extracted from R_imu_to_vio (standard DCM yaw:
 * atan2(R[1][0], R[0][0])).
 *
 * UNVERIFIED CONVENTION (spec §3.2/§5.2): the VIO frame's yaw
 * reference and the matrix layout must be confirmed against the
 * installed SDK headers and a compass on the bench. The bridge
 * adds heading_offset_deg (takeoff compass heading) to this yaw
 * to produce an absolute heading. If the convention is wrong,
 * absolute bearings will be systematically off — the bench check
 * (known target at a known bearing) catches it, and the
 * nose-relative bearing is unaffected.
 */
double voxl_vio_yaw_deg(const vio_data_t *vio);

/* Absolute heading (deg, 0..360, clockwise from north) from VIO
 * yaw + the takeoff compass offset.
 *
 * Returns 1 and writes *heading_deg when the heading is usable:
 * heading_from_vio is set AND the takeoff offset was explicitly
 * configured (offset_configured). Returns 0 otherwise — a default
 * offset of 0.0 that was never configured is NOT a heading: VIO
 * yaw + 0 would be sent as north-referenced when it is not, so
 * the caller omits heading_deg and bearings stay nose-relative
 * (bearing_rel_deg is still sent). Fail-safe default: no offset
 * configured, no absolute heading.
 */
int voxl_absolute_heading_deg(double yaw_deg, double offset_deg,
                              int heading_from_vio,
                              int offset_configured,
                              double *heading_deg);

/* Identity shared by the STATUS heartbeat and the announce. */
#define VOXL_MAX_CAMERAS 8
typedef struct {
    const char *sensor_id; /* required, non-NULL */
    const char *model;     /* airframe/model string, or NULL */
    const char *sdk;       /* VOXL SDK version, or NULL */
    const char *cameras[VOXL_MAX_CAMERAS];
    int n_cameras;
    int tflite_running;       /* STATUS only */
    const char *tflite_model; /* STATUS only, or NULL */
} voxl_identity_t;

/* STATUS heartbeat datagram (spec §5.3). */
int voxl_status_to_json(char *out, size_t out_len,
                        const voxl_identity_t *id, int64_t timestamp_ns);

/* sensor_announce registration datagram (spec §5.4). */
int voxl_announce_to_json(char *out, size_t out_len,
                          const voxl_identity_t *id, int64_t timestamp_ns);

/* JSON-escape at most max_len chars of src into dst (NUL-terminated).
 * Escapes '"' and '\\' and control characters (\u00XX); truncates
 * to max_len source chars. Returns 0 on success, -1 when dst is
 * too small. */
int voxl_json_escape(char *dst, size_t dst_len, const char *src,
                     size_t max_len);

#ifdef __cplusplus
}
#endif

#endif /* VOXL_TRANSLATE_H */
