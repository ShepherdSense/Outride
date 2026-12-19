/* SPDX-License-Identifier: GPL-3.0-or-later
 *
 * test_harness.c — host test for voxl_translate.c.
 *
 * Feeds canned ai_detection_t / vio_data_t structs (including the
 * §3.1 coordinate-convention case and a FAILED-VIO case) and
 * asserts EXACT JSON output. Compiles with system gcc against the
 * stub headers (no libmodal-pipe, no voxl-cross toolchain):
 *
 *   gcc -std=c11 -Wall -Wextra -I../stub_headers -I.. \
 *       test_harness.c voxl_translate.c -lm -o test_harness
 *   ./test_harness
 *
 * Exit 0 = all cases pass. The full bridge binary is compile-checked
 * on the VOXL board as a bench step (spec §10.2) — the sandbox has
 * no voxl-cross toolchain.
 */
#include <math.h>
#include <stdio.h>
#include <string.h>

#include "voxl_dedup.h"
#include "voxl_translate.h"

static int failures = 0;
static int checks = 0;

#define CHECK_STR(got, want) do { \
    checks++; \
    if (strcmp((got), (want)) != 0) { \
        failures++; \
        printf("FAIL %s:%d\n  got:  %s\n  want: %s\n", \
               __FILE__, __LINE__, (got), (want)); \
    } else { \
        printf("ok   %s:%d\n", __FILE__, __LINE__); \
    } \
} while (0)

#define CHECK_INT(got, want) do { \
    checks++; \
    if ((got) != (want)) { \
        failures++; \
        printf("FAIL %s:%d: got %d want %d\n", \
               __FILE__, __LINE__, (got), (want)); \
    } else { \
        printf("ok   %s:%d\n", __FILE__, __LINE__); \
    } \
} while (0)

#define CHECK_DBL(got, want, eps) do { \
    checks++; \
    if (fabs((got) - (want)) > (eps)) { \
        failures++; \
        printf("FAIL %s:%d: got %f want %f\n", \
               __FILE__, __LINE__, (got), (want)); \
    } else { \
        printf("ok   %s:%d\n", __FILE__, __LINE__); \
    } \
} while (0)

#define TS_NS 1796000000000000000LL /* 1796000000.0 s */

static void fill_det(ai_detection_t *d, const char *label,
                     const char *cam, float conf, float xmin,
                     float ymin, float xmax, float ymax) {
    memset(d, 0, sizeof(*d));
    d->magic_number = AI_DETECTION_MAGIC_NUMBER;
    d->timestamp_ns = TS_NS;
    d->class_id = 1;
    d->frame_id = 42;
    strncpy(d->class_name, label, sizeof(d->class_name) - 1);
    strncpy(d->cam, cam, sizeof(d->cam) - 1);
    d->class_confidence = 0.9f;
    d->detection_confidence = conf;
    d->x_min = xmin;
    d->y_min = ymin;
    d->x_max = xmax;
    d->y_max = ymax;
}

int main(void) {
    char out[1024];
    int rc;

    /* ---- DETECT: centered box, heading known ------------------ */
    {
        ai_detection_t d;
        voxl_detect_ctx_t ctx = {
            .sensor_id = "voxl2_starling",
            .hfov_deg = 90.0,
            .has_heading = 1,
            .heading_deg = 137.0,
            .min_confidence = 0.5,
            .expected_magic = AI_DETECTION_MAGIC_NUMBER,
        };
        fill_det(&d, "person", "hires_small_color", 0.82f,
                 0.4f, 0.3f, 0.6f, 0.7f);
        /* cx = 0.5 -> rel 0.00, abs 137.00 */
        rc = voxl_detect_to_json(out, sizeof(out), &d, &ctx);
        CHECK_INT(rc, VOXL_JSON_OK);
        CHECK_STR(out,
                  "{\"type\":\"sensor_obs\",\"obs\":\"DETECT\","
                  "\"sensor\":\"voxl2_starling\",\"label\":\"person\","
                  "\"confidence\":0.820,\"bearing_deg\":137.00,"
                  "\"bearing_rel_deg\":0.00,\"dist_m\":null,"
                  "\"cam\":\"hires_small_color\",\"t\":1796000000.000}");
    }

    /* ---- DETECT: off-center box -> rel + abs bearing ---------- */
    {
        ai_detection_t d;
        voxl_detect_ctx_t ctx = {
            .sensor_id = "voxl2_starling",
            .hfov_deg = 90.0,
            .has_heading = 1,
            .heading_deg = 137.0,
            .min_confidence = 0.5,
            .expected_magic = AI_DETECTION_MAGIC_NUMBER,
        };
        fill_det(&d, "car", "tracking_front", 0.65f,
                 0.6f, 0.2f, 0.8f, 0.6f);
        /* cx = 0.7 -> rel 18.00, abs 155.00 */
        rc = voxl_detect_to_json(out, sizeof(out), &d, &ctx);
        CHECK_INT(rc, VOXL_JSON_OK);
        CHECK_STR(out,
                  "{\"type\":\"sensor_obs\",\"obs\":\"DETECT\","
                  "\"sensor\":\"voxl2_starling\",\"label\":\"car\","
                  "\"confidence\":0.650,\"bearing_deg\":155.00,"
                  "\"bearing_rel_deg\":18.00,\"dist_m\":null,"
                  "\"cam\":\"tracking_front\",\"t\":1796000000.000}");
    }

    /* ---- DETECT: no heading -> bearing_deg omitted ------------ */
    {
        ai_detection_t d;
        voxl_detect_ctx_t ctx = {
            .sensor_id = "voxl2_starling",
            .hfov_deg = 90.0,
            .has_heading = 0,
            .heading_deg = 0.0,
            .min_confidence = 0.5,
            .expected_magic = AI_DETECTION_MAGIC_NUMBER,
        };
        fill_det(&d, "person", "hires_small_color", 0.82f,
                 0.4f, 0.3f, 0.6f, 0.7f);
        rc = voxl_detect_to_json(out, sizeof(out), &d, &ctx);
        CHECK_INT(rc, VOXL_JSON_OK);
        CHECK_STR(out,
                  "{\"type\":\"sensor_obs\",\"obs\":\"DETECT\","
                  "\"sensor\":\"voxl2_starling\",\"label\":\"person\","
                  "\"confidence\":0.820,"
                  "\"bearing_rel_deg\":0.00,\"dist_m\":null,"
                  "\"cam\":\"hires_small_color\",\"t\":1796000000.000}");
    }

    /* ---- DETECT: below the confidence floor -> skipped -------- */
    {
        ai_detection_t d;
        voxl_detect_ctx_t ctx = {
            .sensor_id = "voxl2_starling",
            .hfov_deg = 90.0,
            .has_heading = 1,
            .heading_deg = 137.0,
            .min_confidence = 0.5,
            .expected_magic = AI_DETECTION_MAGIC_NUMBER,
        };
        fill_det(&d, "person", "hires_small_color", 0.40f,
                 0.4f, 0.3f, 0.6f, 0.7f);
        rc = voxl_detect_to_json(out, sizeof(out), &d, &ctx);
        CHECK_INT(rc, VOXL_JSON_SKIPPED);
    }

    /* ---- DETECT: §3.1 coordinate-convention case -------------
     * Pixel coords (x_max = 640) are NOT the normalized 0..1
     * convention v1 assumes — the detection is dropped rather
     * than emitting a garbage bearing. The bench step verifies
     * the convention against a known target. */
    {
        ai_detection_t d;
        voxl_detect_ctx_t ctx = {
            .sensor_id = "voxl2_starling",
            .hfov_deg = 90.0,
            .has_heading = 1,
            .heading_deg = 137.0,
            .min_confidence = 0.5,
            .expected_magic = AI_DETECTION_MAGIC_NUMBER,
        };
        fill_det(&d, "person", "hires_small_color", 0.90f,
                 256.0f, 100.0f, 640.0f, 400.0f);
        rc = voxl_detect_to_json(out, sizeof(out), &d, &ctx);
        CHECK_INT(rc, VOXL_JSON_SKIPPED);
    }

    /* ---- DETECT: bad magic -> skipped -------------------------- */
    {
        ai_detection_t d;
        voxl_detect_ctx_t ctx = {
            .sensor_id = "voxl2_starling",
            .hfov_deg = 90.0,
            .has_heading = 1,
            .heading_deg = 137.0,
            .min_confidence = 0.5,
            .expected_magic = AI_DETECTION_MAGIC_NUMBER,
        };
        fill_det(&d, "person", "hires_small_color", 0.90f,
                 0.4f, 0.3f, 0.6f, 0.7f);
        d.magic_number = 0xDEADBEEFu;
        rc = voxl_detect_to_json(out, sizeof(out), &d, &ctx);
        CHECK_INT(rc, VOXL_JSON_SKIPPED);
    }

    /* ---- DETECT: inverted box -> skipped ----------------------- */
    {
        ai_detection_t d;
        voxl_detect_ctx_t ctx = {
            .sensor_id = "voxl2_starling",
            .hfov_deg = 90.0,
            .has_heading = 1,
            .heading_deg = 137.0,
            .min_confidence = 0.5,
            .expected_magic = AI_DETECTION_MAGIC_NUMBER,
        };
        fill_det(&d, "person", "hires_small_color", 0.90f,
                 0.6f, 0.3f, 0.4f, 0.7f);
        rc = voxl_detect_to_json(out, sizeof(out), &d, &ctx);
        CHECK_INT(rc, VOXL_JSON_SKIPPED);
    }

    /* ---- DETECT: tiny output buffer -> NOSPACE ----------------- */
    {
        ai_detection_t d;
        char small[16];
        voxl_detect_ctx_t ctx = {
            .sensor_id = "voxl2_starling",
            .hfov_deg = 90.0,
            .has_heading = 1,
            .heading_deg = 137.0,
            .min_confidence = 0.5,
            .expected_magic = AI_DETECTION_MAGIC_NUMBER,
        };
        fill_det(&d, "person", "hires_small_color", 0.90f,
                 0.4f, 0.3f, 0.6f, 0.7f);
        rc = voxl_detect_to_json(small, sizeof(small), &d, &ctx);
        CHECK_INT(rc, VOXL_JSON_NOSPACE);
    }

    /* ---- DETECT: heading wrap-around ---------------------------
     * heading 350 + rel 20 -> bearing_deg 10.00, not 370. */
    {
        ai_detection_t d;
        voxl_detect_ctx_t ctx = {
            .sensor_id = "voxl2_starling",
            .hfov_deg = 90.0,
            .has_heading = 1,
            .heading_deg = 350.0,
            .min_confidence = 0.5,
            .expected_magic = AI_DETECTION_MAGIC_NUMBER,
        };
        fill_det(&d, "person", "hires_small_color", 0.90f,
                 0.6222f, 0.3f, 0.8222f, 0.7f);
        /* cx = 0.7222 -> rel 20.00, abs (350 + 20) % 360 = 10.00 */
        rc = voxl_detect_to_json(out, sizeof(out), &d, &ctx);
        CHECK_INT(rc, VOXL_JSON_OK);
        CHECK_STR(out,
                  "{\"type\":\"sensor_obs\",\"obs\":\"DETECT\","
                  "\"sensor\":\"voxl2_starling\",\"label\":\"person\","
                  "\"confidence\":0.900,\"bearing_deg\":10.00,"
                  "\"bearing_rel_deg\":20.00,\"dist_m\":null,"
                  "\"cam\":\"hires_small_color\",\"t\":1796000000.000}");
    }

    /* ---- DETECT: NaN confidence -> skipped, never forwarded ---- */
    {
        ai_detection_t d;
        voxl_detect_ctx_t ctx = {
            .sensor_id = "voxl2_starling",
            .hfov_deg = 90.0,
            .has_heading = 1,
            .heading_deg = 137.0,
            .min_confidence = 0.5,
            .expected_magic = AI_DETECTION_MAGIC_NUMBER,
        };
        fill_det(&d, "person", "hires_small_color", NAN,
                 0.4f, 0.3f, 0.6f, 0.7f);
        rc = voxl_detect_to_json(out, sizeof(out), &d, &ctx);
        CHECK_INT(rc, VOXL_JSON_SKIPPED);
    }

    /* ---- Dedup ordering: a dropped detection must not occupy
     * the slot -----------------------------------------------
     * Simulates the bridge's check -> translate -> stamp-only-
     * on-OK sequence: two identical detections 500 ms apart,
     * first conf 0.4 (below the 0.5 floor), second 0.9. The 0.9
     * one MUST be forwarded — under the old stamp-before-
     * translate order it was dropped as a "duplicate". */
    {
        voxl_dedup_t dd;
        voxl_detect_ctx_t ctx = {
            .sensor_id = "voxl2_starling",
            .hfov_deg = 90.0,
            .has_heading = 0,
            .heading_deg = 0.0,
            .min_confidence = 0.5,
            .expected_magic = AI_DETECTION_MAGIC_NUMBER,
        };
        ai_detection_t d;
        voxl_dedup_init(&dd);
        /* t = 0: conf 0.4, below the floor. */
        fill_det(&d, "person", "hires_small_color", 0.40f,
                 0.4f, 0.3f, 0.6f, 0.7f);
        CHECK_INT(voxl_dedup_is_duplicate(&dd, "person",
                                          "hires_small_color", 0, 1000),
                  0);
        rc = voxl_detect_to_json(out, sizeof(out), &d, &ctx);
        CHECK_INT(rc, VOXL_JSON_SKIPPED);
        /* No stamp on SKIPPED (the bridge stamps only on OK). */
        /* t = 500: same label/cam, conf 0.9 — must NOT be a
         * duplicate, and must forward. */
        fill_det(&d, "person", "hires_small_color", 0.90f,
                 0.4f, 0.3f, 0.6f, 0.7f);
        CHECK_INT(voxl_dedup_is_duplicate(&dd, "person",
                                          "hires_small_color", 500,
                                          1000),
                  0);
        rc = voxl_detect_to_json(out, sizeof(out), &d, &ctx);
        CHECK_INT(rc, VOXL_JSON_OK);
        voxl_dedup_stamp(&dd, "person", "hires_small_color", 500);
        /* t = 900: inside the window after a real forward — drop. */
        CHECK_INT(voxl_dedup_is_duplicate(&dd, "person",
                                          "hires_small_color", 900,
                                          1000),
                  1);
        /* t = 1600: window expired — forward again. A different
         * label/cam is never a duplicate either. */
        CHECK_INT(voxl_dedup_is_duplicate(&dd, "person",
                                          "hires_small_color", 1600,
                                          1000),
                  0);
        CHECK_INT(voxl_dedup_is_duplicate(&dd, "car",
                                          "hires_small_color", 900,
                                          1000),
                  0);
        CHECK_INT(voxl_dedup_is_duplicate(&dd, "person",
                                          "tracking_front", 900, 1000),
                  0);
    }

    /* ---- Absolute heading: fail-safe default -------------------
     * No absolute heading until the takeoff offset is explicitly
     * configured — VIO yaw + an unconfigured 0.0 must never be
     * sent as north-referenced. */
    {
        double h = -1.0;
        /* heading_from_vio off -> no heading, even configured. */
        CHECK_INT(voxl_absolute_heading_deg(10.0, 20.0, 0, 1, &h), 0);
        /* Offset never configured -> no heading (the fail-safe
         * default: heading_from_vio on, offset 0.0). */
        CHECK_INT(voxl_absolute_heading_deg(10.0, 0.0, 1, 0, &h), 0);
        /* NULL out -> no heading. */
        CHECK_INT(voxl_absolute_heading_deg(10.0, 20.0, 1, 1, NULL),
                  0);
        /* Configured: yaw + offset, wrapped to 0..360. */
        CHECK_INT(voxl_absolute_heading_deg(350.0, 20.0, 1, 1, &h),
                  1);
        CHECK_DBL(h, 10.0, 1e-9);
        CHECK_INT(voxl_absolute_heading_deg(-10.0, 0.0, 1, 1, &h),
                  1);
        CHECK_DBL(h, 350.0, 1e-9);
    }

    /* ---- POSE: OK, heading known ------------------------------- */
    {
        vio_data_t v;
        voxl_pose_ctx_t ctx = {
            .sensor_id = "voxl2_starling",
            .has_heading = 1,
            .heading_deg = 137.0,
        };
        memset(&v, 0, sizeof(v));
        v.timestamp_ns = TS_NS;
        v.T_imu_wrt_vio[0] = 12.4;
        v.T_imu_wrt_vio[1] = -3.1;
        v.T_imu_wrt_vio[2] = 8.0;
        v.vel_imu_wrt_vio[0] = 2.0;
        v.vel_imu_wrt_vio[1] = 1.0;
        v.vel_imu_wrt_vio[2] = 0.5; /* |v| = sqrt(5.25) = 2.291 */
        v.quality = 0.85f;
        v.state = VIO_STATE_OK;
        rc = voxl_pose_to_json(out, sizeof(out), &v, &ctx);
        CHECK_INT(rc, VOXL_JSON_OK);
        CHECK_STR(out,
                  "{\"type\":\"sensor_obs\",\"obs\":\"POSE\","
                  "\"sensor\":\"voxl2_starling\",\"x_m\":12.400,"
                  "\"y_m\":-3.100,\"z_m\":8.000,"
                  "\"heading_deg\":137.00,\"speed_mps\":2.291,"
                  "\"quality\":0.850,\"state\":\"OK\","
                  "\"t\":1796000000.000}");
    }

    /* ---- POSE: FAILED-VIO case ---------------------------------
     * Still a valid translation — the app stores it as "VIO
     * failed" and never uses it for geometry. */
    {
        vio_data_t v;
        voxl_pose_ctx_t ctx = {
            .sensor_id = "voxl2_starling",
            .has_heading = 0,
            .heading_deg = 0.0,
        };
        memset(&v, 0, sizeof(v));
        v.timestamp_ns = TS_NS;
        v.T_imu_wrt_vio[0] = 0.0;
        v.T_imu_wrt_vio[1] = 0.0;
        v.T_imu_wrt_vio[2] = 0.0;
        v.quality = 0.12f;
        v.state = VIO_STATE_FAILED;
        rc = voxl_pose_to_json(out, sizeof(out), &v, &ctx);
        CHECK_INT(rc, VOXL_JSON_OK);
        CHECK_STR(out,
                  "{\"type\":\"sensor_obs\",\"obs\":\"POSE\","
                  "\"sensor\":\"voxl2_starling\",\"x_m\":0.000,"
                  "\"y_m\":0.000,\"z_m\":0.000,"
                  "\"speed_mps\":0.000,\"quality\":0.120,"
                  "\"state\":\"FAILED\",\"t\":1796000000.000}");
    }

    /* ---- POSE: INITIALIZING, unknown state -> FAILED ---------- */
    {
        vio_data_t v;
        voxl_pose_ctx_t ctx = {
            .sensor_id = "voxl2_starling",
            .has_heading = 0,
            .heading_deg = 0.0,
        };
        memset(&v, 0, sizeof(v));
        v.timestamp_ns = TS_NS;
        v.quality = 0.0f;
        v.state = VIO_STATE_INITIALIZING;
        rc = voxl_pose_to_json(out, sizeof(out), &v, &ctx);
        CHECK_INT(rc, VOXL_JSON_OK);
        CHECK_STR(out,
                  "{\"type\":\"sensor_obs\",\"obs\":\"POSE\","
                  "\"sensor\":\"voxl2_starling\",\"x_m\":0.000,"
                  "\"y_m\":0.000,\"z_m\":0.000,"
                  "\"speed_mps\":0.000,\"quality\":0.000,"
                  "\"state\":\"INITIALIZING\",\"t\":1796000000.000}");

        /* An out-of-range state code fails safe to FAILED. */
        v.state = 99;
        rc = voxl_pose_to_json(out, sizeof(out), &v, &ctx);
        CHECK_INT(rc, VOXL_JSON_OK);
        CHECK_STR(out,
                  "{\"type\":\"sensor_obs\",\"obs\":\"POSE\","
                  "\"sensor\":\"voxl2_starling\",\"x_m\":0.000,"
                  "\"y_m\":0.000,\"z_m\":0.000,"
                  "\"speed_mps\":0.000,\"quality\":0.000,"
                  "\"state\":\"FAILED\",\"t\":1796000000.000}");
    }

    /* ---- POSE: non-finite position -> SKIPPED (invalid input,
     * not a short buffer) --------------------------------------- */
    {
        vio_data_t v;
        voxl_pose_ctx_t ctx = {
            .sensor_id = "voxl2_starling",
            .has_heading = 0,
            .heading_deg = 0.0,
        };
        memset(&v, 0, sizeof(v));
        v.timestamp_ns = TS_NS;
        v.T_imu_wrt_vio[0] = NAN;
        v.T_imu_wrt_vio[1] = 0.0;
        v.T_imu_wrt_vio[2] = 0.0;
        v.quality = 0.9f;
        v.state = VIO_STATE_OK;
        rc = voxl_pose_to_json(out, sizeof(out), &v, &ctx);
        CHECK_INT(rc, VOXL_JSON_SKIPPED);
    }

    /* ---- Yaw extraction from R_imu_to_vio ---------------------- */
    {
        vio_data_t v;
        memset(&v, 0, sizeof(v));
        /* Identity -> yaw 0. */
        v.R_imu_to_vio[0][0] = 1.0f;
        v.R_imu_to_vio[1][1] = 1.0f;
        v.R_imu_to_vio[2][2] = 1.0f;
        CHECK_DBL(voxl_vio_yaw_deg(&v), 0.0, 1e-6);
        /* RotZ(+90 deg): R[0][0] = 0, R[1][0] = 1 -> yaw +90. */
        v.R_imu_to_vio[0][0] = 0.0f;
        v.R_imu_to_vio[0][1] = -1.0f;
        v.R_imu_to_vio[1][0] = 1.0f;
        v.R_imu_to_vio[1][1] = 0.0f;
        CHECK_DBL(voxl_vio_yaw_deg(&v), 90.0, 1e-6);
        /* RotZ(-45 deg) -> yaw -45. */
        v.R_imu_to_vio[0][0] = 0.70710678f;
        v.R_imu_to_vio[0][1] = 0.70710678f;
        v.R_imu_to_vio[1][0] = -0.70710678f;
        v.R_imu_to_vio[1][1] = 0.70710678f;
        CHECK_DBL(voxl_vio_yaw_deg(&v), -45.0, 1e-4);
    }

    /* ---- STATUS heartbeat -------------------------------------- */
    {
        const char *cams[] = {"hires_small_color"};
        voxl_identity_t id = {
            .sensor_id = "voxl2_starling",
            .model = "Starling 2 Max",
            .sdk = "1.8.1",
            .cameras = {cams[0]},
            .n_cameras = 1,
            .tflite_running = 1,
            .tflite_model = "yolov11n",
        };
        rc = voxl_status_to_json(out, sizeof(out), &id, TS_NS);
        CHECK_INT(rc, VOXL_JSON_OK);
        CHECK_STR(out,
                  "{\"type\":\"sensor_obs\",\"obs\":\"VOXL_STATUS\","
                  "\"sensor\":\"voxl2_starling\","
                  "\"cameras\":[\"hires_small_color\"],"
                  "\"tflite_running\":true,\"model\":\"yolov11n\","
                  "\"sdk\":\"1.8.1\",\"t\":1796000000.000}");
    }

    /* ---- ANNOUNCE ---------------------------------------------- */
    {
        const char *cams[] = {"hires_small_color"};
        voxl_identity_t id = {
            .sensor_id = "voxl2_starling",
            .model = "Starling 2 Max",
            .sdk = "1.8.1",
            .cameras = {cams[0]},
            .n_cameras = 1,
            .tflite_running = 0,
            .tflite_model = NULL,
        };
        rc = voxl_announce_to_json(out, sizeof(out), &id, TS_NS);
        CHECK_INT(rc, VOXL_JSON_OK);
        CHECK_STR(out,
                  "{\"type\":\"sensor_announce\",\"kind\":\"voxl\","
                  "\"sensor\":\"voxl2_starling\","
                  "\"model\":\"Starling 2 Max\","
                  "\"cameras\":[\"hires_small_color\"],"
                  "\"sdk\":\"1.8.1\",\"t\":1796000000.000}");
    }

    /* ---- JSON escaping ------------------------------------------ */
    {
        char esc[64];
        rc = voxl_json_escape(esc, sizeof(esc), "a\"b\\c", 48);
        CHECK_INT(rc, 0);
        CHECK_STR(esc, "a\\\"b\\\\c");
        rc = voxl_json_escape(esc, sizeof(esc), "a\x01" "b", 48);
        CHECK_INT(rc, 0);
        CHECK_STR(esc, "a\\u0001b");
    }

    printf("\n%d checks, %d failures\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
