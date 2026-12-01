/* SPDX-License-Identifier: GPL-3.0-or-later
 *
 * voxl_translate.c — pipe-independent Sensor Protocol translation.
 *
 * Maps VOXL perception structs to Outride Sensor Protocol JSON
 * (voxl_integration_spec.md §5–§6). Pure mapping: no sockets, no
 * libmodal-pipe, no threads — the bridge (voxl-outride-bridge.c)
 * owns I/O, rate limiting and dedup; this unit only answers
 * "what JSON does this struct become".
 *
 * Written fresh from the documented struct layouts in the spec —
 * no ModalAI code is copied or vendored (spec §9).
 */
#include "voxl_translate.h"

#include <math.h>
#include <stdio.h>
#include <string.h>

/* Longest JSON this unit emits (DETECT with long ids/labels) is well
 * under 512 bytes; callers pass >= 1024. The translators refuse to
 * write when the buffer cannot hold the whole datagram. */
#define VOXL_JSON_MAX 1024

int voxl_json_escape(char *dst, size_t dst_len, const char *src,
                     size_t max_len) {
    size_t di = 0;
    size_t si = 0;
    if (dst == NULL || dst_len == 0 || src == NULL) return -1;
    for (; si < max_len && src[si] != '\0'; si++) {
        unsigned char c = (unsigned char)src[si];
        const char *esc = NULL;
        char ubuf[8];
        if (c == '"') {
            esc = "\\\"";
        } else if (c == '\\') {
            esc = "\\\\";
        } else if (c < 0x20 || c == 0x7f) {
            /* Control byte: \u00XX. Labels are sanitized upstream
             * too; this is the belt-and-braces. */
            snprintf(ubuf, sizeof(ubuf), "\\u%04x", c);
            esc = ubuf;
        } else {
            if (di + 1 >= dst_len) return -1;
            dst[di++] = (char)c;
            continue;
        }
        size_t elen = strlen(esc);
        if (di + elen >= dst_len) return -1;
        memcpy(dst + di, esc, elen);
        di += elen;
    }
    if (di >= dst_len) return -1;
    dst[di] = '\0';
    return 0;
}

/* Copy a fixed-size, possibly unterminated char field into a
 * NUL-terminated buffer, trimming trailing whitespace/control
 * bytes. Returns 0 when the result is non-empty, -1 otherwise. */
static int copy_field(char *dst, size_t dst_len, const char *src,
                      size_t src_len) {
    size_t len = 0;
    size_t i;
    if (dst == NULL || dst_len == 0 || src == NULL) return -1;
    /* strnlen: field may not be NUL-terminated within src_len. */
    while (len < src_len && src[len] != '\0') len++;
    while (len > 0 && (unsigned char)src[len - 1] <= 0x20) len--;
    if (len == 0) {
        dst[0] = '\0';
        return -1;
    }
    if (len >= dst_len) len = dst_len - 1;
    for (i = 0; i < len; i++) dst[i] = src[i];
    dst[len] = '\0';
    return 0;
}

static double clamp_d(double v, double lo, double hi) {
    if (!(v >= lo)) return lo; /* NaN -> lo (fail-safe) */
    if (v > hi) return hi;
    return v;
}

/* Seconds since the Unix epoch, as a JSON number. timestamp_ns <= 0
 * means "unknown" — the app treats an insane/missing t as receive
 * time (sensor_protocol.dart), so 0.0 is safe, never a lie. */
static double ts_seconds(int64_t timestamp_ns) {
    if (timestamp_ns <= 0) return 0.0;
    return (double)timestamp_ns / 1000000000.0;
}

int voxl_detect_to_json(char *out, size_t out_len,
                        const ai_detection_t *det,
                        const voxl_detect_ctx_t *ctx) {
    char label[64];
    char cam[64];
    char label_esc[128];
    char cam_esc[128];
    char sensor_esc[128];
    double conf;
    double xmin, ymin, xmax, ymax, cx, rel, abs_bearing;
    int n;

    if (out == NULL || out_len == 0 || det == NULL || ctx == NULL ||
        ctx->sensor_id == NULL) {
        return VOXL_JSON_NOSPACE;
    }
    /* Magic check (0 = don't check — the board build passes the
     * SDK constant). A bad magic means this is not a detection
     * struct; drop it, never forward garbage. */
    if (ctx->expected_magic != 0 &&
        det->magic_number != ctx->expected_magic) {
        return VOXL_JSON_SKIPPED;
    }
    /* Confidence: detection_confidence, 0..1, finite. A detection
     * without a finite confidence is dropped (malformed). Below
     * the floor: not forwarded. */
    conf = (double)det->detection_confidence;
    if (!isfinite(conf)) return VOXL_JSON_SKIPPED;
    if (conf < ctx->min_confidence) return VOXL_JSON_SKIPPED;
    conf = clamp_d(conf, 0.0, 1.0);

    /* Label + camera: non-empty after trimming, else dropped. */
    if (copy_field(label, sizeof(label), det->class_name,
                   sizeof(det->class_name)) != 0) {
        return VOXL_JSON_SKIPPED;
    }
    if (copy_field(cam, sizeof(cam), det->cam, sizeof(det->cam)) != 0) {
        /* No camera name in the struct: keep the detection and
         * omit "cam" — the app renders "—" for a null cam. A
         * missing camera name is not a reason to drop a real
         * detection. */
        cam[0] = '\0';
    }
    if (voxl_json_escape(label_esc, sizeof(label_esc), label, 48) != 0 ||
        voxl_json_escape(sensor_esc, sizeof(sensor_esc), ctx->sensor_id,
                         48) != 0) {
        return VOXL_JSON_NOSPACE;
    }
    if (cam[0] != '\0' &&
        voxl_json_escape(cam_esc, sizeof(cam_esc), cam, 48) != 0) {
        return VOXL_JSON_NOSPACE;
    }

    /* Box convention (spec §3.1): v1 assumes NORMALIZED 0..1
     * coordinates (as used by the voxl-portal overlay). If the
     * coords look like pixels (any value > 1), the convention is
     * NOT what v1 assumes — drop the detection rather than emit a
     * garbage bearing. The bench step (§10) verifies the
     * convention against a known target before trusting bearings. */
    xmin = (double)det->x_min;
    ymin = (double)det->y_min;
    xmax = (double)det->x_max;
    ymax = (double)det->y_max;
    if (!isfinite(xmin) || !isfinite(ymin) || !isfinite(xmax) ||
        !isfinite(ymax)) {
        return VOXL_JSON_SKIPPED;
    }
    if (xmin < 0.0 || ymin < 0.0 || xmax > 1.0 || ymax > 1.0 ||
        xmax <= xmin || ymax <= ymin) {
        return VOXL_JSON_SKIPPED;
    }

    /* Bearing from the box center (spec §6.1, ESTIMATE). */
    cx = (xmin + xmax) / 2.0;
    rel = (cx - 0.5) * ctx->hfov_deg;

    if (ctx->has_heading) {
        abs_bearing = fmod(ctx->heading_deg + rel, 360.0);
        if (abs_bearing < 0.0) abs_bearing += 360.0;
        if (cam[0] != '\0') {
            n = snprintf(out, out_len,
                         "{\"type\":\"sensor_obs\",\"obs\":\"DETECT\","
                         "\"sensor\":\"%s\",\"label\":\"%s\","
                         "\"confidence\":%.3f,\"bearing_deg\":%.2f,"
                         "\"bearing_rel_deg\":%.2f,\"dist_m\":null,"
                         "\"cam\":\"%s\",\"t\":%.3f}",
                         sensor_esc, label_esc, conf, abs_bearing, rel,
                         cam_esc, ts_seconds(det->timestamp_ns));
        } else {
            n = snprintf(out, out_len,
                         "{\"type\":\"sensor_obs\",\"obs\":\"DETECT\","
                         "\"sensor\":\"%s\",\"label\":\"%s\","
                         "\"confidence\":%.3f,\"bearing_deg\":%.2f,"
                         "\"bearing_rel_deg\":%.2f,\"dist_m\":null,"
                         "\"t\":%.3f}",
                         sensor_esc, label_esc, conf, abs_bearing, rel,
                         ts_seconds(det->timestamp_ns));
        }
    } else {
        /* No heading: absolute bearing is null by omission — the
         * nose-relative bearing still lets the team use it. */
        if (cam[0] != '\0') {
            n = snprintf(out, out_len,
                         "{\"type\":\"sensor_obs\",\"obs\":\"DETECT\","
                         "\"sensor\":\"%s\",\"label\":\"%s\","
                         "\"confidence\":%.3f,"
                         "\"bearing_rel_deg\":%.2f,\"dist_m\":null,"
                         "\"cam\":\"%s\",\"t\":%.3f}",
                         sensor_esc, label_esc, conf, rel, cam_esc,
                         ts_seconds(det->timestamp_ns));
        } else {
            n = snprintf(out, out_len,
                         "{\"type\":\"sensor_obs\",\"obs\":\"DETECT\","
                         "\"sensor\":\"%s\",\"label\":\"%s\","
                         "\"confidence\":%.3f,"
                         "\"bearing_rel_deg\":%.2f,\"dist_m\":null,"
                         "\"t\":%.3f}",
                         sensor_esc, label_esc, conf, rel,
                         ts_seconds(det->timestamp_ns));
        }
    }
    if (n < 0 || (size_t)n >= out_len) return VOXL_JSON_NOSPACE;
    return VOXL_JSON_OK;
}

double voxl_vio_yaw_deg(const vio_data_t *vio) {
    double yaw;
    if (vio == NULL) return 0.0;
    /* Standard DCM yaw: angle of the IMU x-axis (forward) in the
     * VIO frame's x-y plane. See the header comment for the
     * UNVERIFIED-convention warning. */
    yaw = atan2((double)vio->R_imu_to_vio[1][0],
                (double)vio->R_imu_to_vio[0][0]) *
          180.0 / 3.14159265358979323846;
    return yaw;
}

int voxl_absolute_heading_deg(double yaw_deg, double offset_deg,
                              int heading_from_vio,
                              int offset_configured,
                              double *heading_deg) {
    double h;
    if (!heading_from_vio || !offset_configured || heading_deg == NULL) {
        return 0;
    }
    h = fmod(yaw_deg + offset_deg, 360.0);
    if (h < 0.0) h += 360.0;
    *heading_deg = h;
    return 1;
}

int voxl_pose_to_json(char *out, size_t out_len,
                      const vio_data_t *vio,
                      const voxl_pose_ctx_t *ctx) {
    char sensor_esc[128];
    double q, speed, vx, vy, vz;
    const char *state;
    int n;

    if (out == NULL || out_len == 0 || vio == NULL || ctx == NULL ||
        ctx->sensor_id == NULL) {
        return VOXL_JSON_NOSPACE;
    }
    if (!isfinite((double)vio->T_imu_wrt_vio[0]) ||
        !isfinite((double)vio->T_imu_wrt_vio[1]) ||
        !isfinite((double)vio->T_imu_wrt_vio[2])) {
        /* Non-finite position is invalid input, not a short
         * buffer: SKIPPED, never forwarded. */
        return VOXL_JSON_SKIPPED;
    }
    if (voxl_json_escape(sensor_esc, sizeof(sensor_esc), ctx->sensor_id,
                         48) != 0) {
        return VOXL_JSON_NOSPACE;
    }
    /* quality: clamp 0..1; NaN/missing -> 0 (never usable). */
    q = clamp_d((double)vio->quality, 0.0, 1.0);
    /* speed: |vel_imu_wrt_vio|; non-finite components -> 0. */
    vx = (double)vio->vel_imu_wrt_vio[0];
    vy = (double)vio->vel_imu_wrt_vio[1];
    vz = (double)vio->vel_imu_wrt_vio[2];
    if (!isfinite(vx) || !isfinite(vy) || !isfinite(vz)) {
        speed = 0.0;
    } else {
        speed = sqrt(vx * vx + vy * vy + vz * vz);
    }
    /* state: unknown values fail safe to FAILED (never usable). */
    if (vio->state == VIO_STATE_OK) {
        state = "OK";
    } else if (vio->state == VIO_STATE_INITIALIZING) {
        state = "INITIALIZING";
    } else {
        state = "FAILED";
    }

    if (ctx->has_heading) {
        n = snprintf(out, out_len,
                     "{\"type\":\"sensor_obs\",\"obs\":\"POSE\","
                     "\"sensor\":\"%s\",\"x_m\":%.3f,\"y_m\":%.3f,"
                     "\"z_m\":%.3f,\"heading_deg\":%.2f,"
                     "\"speed_mps\":%.3f,\"quality\":%.3f,"
                     "\"state\":\"%s\",\"t\":%.3f}",
                     sensor_esc, (double)vio->T_imu_wrt_vio[0],
                     (double)vio->T_imu_wrt_vio[1],
                     (double)vio->T_imu_wrt_vio[2], ctx->heading_deg,
                     speed, q, state, ts_seconds(vio->timestamp_ns));
    } else {
        n = snprintf(out, out_len,
                     "{\"type\":\"sensor_obs\",\"obs\":\"POSE\","
                     "\"sensor\":\"%s\",\"x_m\":%.3f,\"y_m\":%.3f,"
                     "\"z_m\":%.3f,"
                     "\"speed_mps\":%.3f,\"quality\":%.3f,"
                     "\"state\":\"%s\",\"t\":%.3f}",
                     sensor_esc, (double)vio->T_imu_wrt_vio[0],
                     (double)vio->T_imu_wrt_vio[1],
                     (double)vio->T_imu_wrt_vio[2], speed, q, state,
                     ts_seconds(vio->timestamp_ns));
    }
    if (n < 0 || (size_t)n >= out_len) return VOXL_JSON_NOSPACE;
    return VOXL_JSON_OK;
}

/* Shared camera-list rendering for STATUS + announce:
 * writes ["cam1","cam2"] (or []) into out at *pos. */
static int append_cameras(char *out, size_t out_len, size_t *pos,
                          const voxl_identity_t *id) {
    int i;
    int first = 1;
    size_t p = *pos;
    int n;
    if (p + 1 >= out_len) return -1;
    out[p++] = '[';
    for (i = 0; i < id->n_cameras && i < VOXL_MAX_CAMERAS; i++) {
        char esc[128];
        if (id->cameras[i] == NULL) continue;
        if (voxl_json_escape(esc, sizeof(esc), id->cameras[i], 48) != 0) {
            return -1;
        }
        n = snprintf(out + p, out_len - p, "%s\"%s\"",
                     first ? "" : ",", esc);
        if (n < 0 || (size_t)n >= out_len - p) return -1;
        p += (size_t)n;
        first = 0;
    }
    if (p + 1 >= out_len) return -1;
    out[p++] = ']';
    out[p] = '\0';
    *pos = p;
    return 0;
}

int voxl_status_to_json(char *out, size_t out_len,
                        const voxl_identity_t *id, int64_t timestamp_ns) {
    char sensor_esc[128];
    char model_esc[128];
    char sdk_esc[128];
    size_t p = 0;
    int n;

    if (out == NULL || out_len == 0 || id == NULL ||
        id->sensor_id == NULL) {
        return VOXL_JSON_NOSPACE;
    }
    if (voxl_json_escape(sensor_esc, sizeof(sensor_esc), id->sensor_id,
                         48) != 0) {
        return VOXL_JSON_NOSPACE;
    }
    n = snprintf(out, out_len,
                 "{\"type\":\"sensor_obs\",\"obs\":\"VOXL_STATUS\","
                 "\"sensor\":\"%s\",\"cameras\":",
                 sensor_esc);
    if (n < 0 || (size_t)n >= out_len) return VOXL_JSON_NOSPACE;
    p = (size_t)n;
    if (append_cameras(out, out_len, &p, id) != 0) {
        return VOXL_JSON_NOSPACE;
    }
    n = snprintf(out + p, out_len - p, ",\"tflite_running\":%s,",
                 id->tflite_running ? "true" : "false");
    if (n < 0 || (size_t)n >= out_len - p) return VOXL_JSON_NOSPACE;
    p += (size_t)n;
    if (id->tflite_model != NULL) {
        if (voxl_json_escape(model_esc, sizeof(model_esc),
                             id->tflite_model, 48) != 0) {
            return VOXL_JSON_NOSPACE;
        }
        n = snprintf(out + p, out_len - p, "\"model\":\"%s\",", model_esc);
        if (n < 0 || (size_t)n >= out_len - p) return VOXL_JSON_NOSPACE;
        p += (size_t)n;
    }
    if (id->sdk != NULL) {
        if (voxl_json_escape(sdk_esc, sizeof(sdk_esc), id->sdk, 48) != 0) {
            return VOXL_JSON_NOSPACE;
        }
        n = snprintf(out + p, out_len - p, "\"sdk\":\"%s\",", sdk_esc);
        if (n < 0 || (size_t)n >= out_len - p) return VOXL_JSON_NOSPACE;
        p += (size_t)n;
    }
    n = snprintf(out + p, out_len - p, "\"t\":%.3f}",
                 ts_seconds(timestamp_ns));
    if (n < 0 || (size_t)n >= out_len - p) return VOXL_JSON_NOSPACE;
    return VOXL_JSON_OK;
}

int voxl_announce_to_json(char *out, size_t out_len,
                          const voxl_identity_t *id, int64_t timestamp_ns) {
    char sensor_esc[128];
    char model_esc[128];
    char sdk_esc[128];
    size_t p = 0;
    int n;

    if (out == NULL || out_len == 0 || id == NULL ||
        id->sensor_id == NULL) {
        return VOXL_JSON_NOSPACE;
    }
    if (voxl_json_escape(sensor_esc, sizeof(sensor_esc), id->sensor_id,
                         48) != 0) {
        return VOXL_JSON_NOSPACE;
    }
    n = snprintf(out, out_len,
                 "{\"type\":\"sensor_announce\",\"kind\":\"voxl\","
                 "\"sensor\":\"%s\",",
                 sensor_esc);
    if (n < 0 || (size_t)n >= out_len) return VOXL_JSON_NOSPACE;
    p = (size_t)n;
    if (id->model != NULL) {
        if (voxl_json_escape(model_esc, sizeof(model_esc), id->model,
                             48) != 0) {
            return VOXL_JSON_NOSPACE;
        }
        n = snprintf(out + p, out_len - p, "\"model\":\"%s\",", model_esc);
        if (n < 0 || (size_t)n >= out_len - p) return VOXL_JSON_NOSPACE;
        p += (size_t)n;
    }
    n = snprintf(out + p, out_len - p, "\"cameras\":");
    if (n < 0 || (size_t)n >= out_len - p) return VOXL_JSON_NOSPACE;
    p += (size_t)n;
    if (append_cameras(out, out_len, &p, id) != 0) {
        return VOXL_JSON_NOSPACE;
    }
    if (id->sdk != NULL) {
        if (voxl_json_escape(sdk_esc, sizeof(sdk_esc), id->sdk, 48) != 0) {
            return VOXL_JSON_NOSPACE;
        }
        n = snprintf(out + p, out_len - p, ",\"sdk\":\"%s\"", sdk_esc);
        if (n < 0 || (size_t)n >= out_len - p) return VOXL_JSON_NOSPACE;
        p += (size_t)n;
    }
    n = snprintf(out + p, out_len - p, ",\"t\":%.3f}",
                 ts_seconds(timestamp_ns));
    if (n < 0 || (size_t)n >= out_len - p) return VOXL_JSON_NOSPACE;
    return VOXL_JSON_OK;
}
