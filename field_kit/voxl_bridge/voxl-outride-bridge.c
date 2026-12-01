/* SPDX-License-Identifier: GPL-3.0-or-later
 *
 * voxl-outride-bridge.c — VOXL perception bridge for Outride.
 *
 * Subscribes READ-ONLY to two Modal Pipe Architecture (MPA) pipes
 * on a VOXL 2 / VOXL 2 Mini board and forwards them as Outride
 * Sensor Protocol JSON (voxl_integration_spec.md §5) over UDP
 * 49160 to the Outride app:
 *
 *   <tflite_pipe>_tflite_data  (default mobilenet_tflite_data)
 *       -> ai_detection_t  -> DETECT
 *   <vio_pipe>                 (default ov)
 *       -> vio_data_t     -> POSE
 *   + VOXL_STATUS heartbeat and sensor_announce every 30 s.
 *
 * DEFENSIVE-ONLY, PERCEPTION-ONLY: this program READS two pipes
 * and SENDS UDP. It never writes to a control pipe, never sends
 * `set_cam` or any command, never talks MAVLink, never touches
 * the autopilot. If a pipe is absent, it logs and keeps running
 * without that feed (degrade, never crash) — the libmodal-pipe
 * simple helper auto-reconnects when the server appears.
 *
 * Mapping lives in voxl_translate.c (pipe-independent, host-tested
 * by test_harness.c). This file owns I/O only: MPA subscriptions,
 * UDP socket, config, rate limiting, dedup.
 *
 * BOARD BUILD ONLY: this file links libmodal-pipe and needs the
 * VOXL SDK headers. It is NOT compiled in the Outride sandbox
 * (no voxl-cross toolchain) — the bench step (§10.2 of the spec)
 * builds it with the voxl-cross image; see README.md and the
 * Makefile. Before building, re-verify the struct layouts and
 * the VIO_STATE_* codes against the installed SDK headers
 * (pipe_interfaces/) — the stub headers under stub_headers/ are
 * host-test stand-ins, not the SDK.
 *
 * Written fresh from ModalAI's documented MPA client API
 * (docs.modalai.com: pipe_client_set_simple_helper_cb /
 * pipe_client_open / pipe_client_close_all) and the documented
 * struct layouts — no ModalAI code is copied or vendored (spec §9).
 * License: GPLv3, matching Outride.
 */
#define _POSIX_C_SOURCE 200809L

#include <arpa/inet.h>
#include <errno.h>
#include <math.h>
#include <modal_pipe_client.h>
#include <netinet/in.h>
#include <pipe_interfaces/ai_detection_t.h>
#include <pipe_interfaces/vio_data_t.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#include "voxl_dedup.h"
#include "voxl_translate.h"

/* ------------------------------------------------------------------ */
/* Config                                                              */
/* ------------------------------------------------------------------ */

#define DEFAULT_CONFIG_PATH "/etc/modalai/voxl-outride-bridge.conf"
#define MAX_CAMERAS VOXL_MAX_CAMERAS
#define MAX_HFOV_OVERRIDES 8

typedef struct {
    char app_ip[64];          /* default: subnet broadcast */
    int app_port;             /* default: 49160 */
    char sensor_id[64];       /* default: voxl2_starling */
    char model[64];           /* airframe/model for announce */
    char sdk[32];             /* VOXL SDK version for STATUS/announce */
    char tflite_model[64];    /* model name for STATUS */
    char tflite_pipe[64];     /* default: mobilenet_tflite_data */
    char vio_pipe[64];        /* default: ov */
    char cameras[MAX_CAMERAS][64];
    int n_cameras;
    double hfov_deg;          /* default HFOV, deg */
    char hfov_cam[MAX_HFOV_OVERRIDES][64];
    double hfov_val[MAX_HFOV_OVERRIDES];
    int n_hfov;
    double min_confidence;    /* default: 0.5 */
    long detect_min_interval_ms; /* default: 1000 */
    long pose_min_interval_ms;   /* default: 500 (2 Hz) */
    double heading_offset_deg;   /* takeoff compass heading; only
                                    meaningful when
                                    heading_offset_configured (below) */
    int heading_offset_configured; /* 1 once heading_offset_deg was
                                      set explicitly in the config —
                                      a default 0.0 is NOT a heading
                                      (fail-safe: no absolute heading
                                      is sent until configured) */
    int heading_from_vio;        /* default: 1 */
    long announce_interval_s;    /* default: 30 */
    int verbose;
} bridge_config_t;

static void config_defaults(bridge_config_t *c) {
    memset(c, 0, sizeof(*c));
    snprintf(c->app_ip, sizeof(c->app_ip), "255.255.255.255");
    c->app_port = 49160;
    snprintf(c->sensor_id, sizeof(c->sensor_id), "voxl2_starling");
    snprintf(c->model, sizeof(c->model), "VOXL 2");
    snprintf(c->sdk, sizeof(c->sdk), "unknown");
    snprintf(c->tflite_model, sizeof(c->tflite_model), "unknown");
    snprintf(c->tflite_pipe, sizeof(c->tflite_pipe),
             "mobilenet_tflite_data");
    snprintf(c->vio_pipe, sizeof(c->vio_pipe), "ov");
    c->n_cameras = 0;
    c->hfov_deg = 60.0;
    c->n_hfov = 0;
    c->min_confidence = 0.5;
    c->detect_min_interval_ms = 1000;
    c->pose_min_interval_ms = 500;
    c->heading_offset_deg = 0.0;
    c->heading_offset_configured = 0;
    c->heading_from_vio = 1;
    c->announce_interval_s = 30;
    c->verbose = 0;
}

/* Trim leading/trailing whitespace in place. */
static char *trim(char *s) {
    char *e;
    while (*s == ' ' || *s == '\t' || *s == '\r' || *s == '\n') s++;
    e = s + strlen(s);
    while (e > s && (e[-1] == ' ' || e[-1] == '\t' || e[-1] == '\r' ||
                     e[-1] == '\n')) {
        *--e = '\0';
    }
    return s;
}

static void config_load(bridge_config_t *c, const char *path) {
    FILE *f = fopen(path, "r");
    char line[512];
    if (f == NULL) {
        fprintf(stderr,
                "[voxl-outride-bridge] no config at %s (%s) — "
                "using defaults; copy voxl-outride-bridge.conf.example "
                "to %s and edit it.\n",
                path, strerror(errno), path);
        return;
    }
    while (fgets(line, sizeof(line), f) != NULL) {
        char *s = trim(line);
        char *eq;
        char *key;
        char *val;
        if (s[0] == '\0' || s[0] == '#') continue;
        eq = strchr(s, '=');
        if (eq == NULL) continue;
        *eq = '\0';
        key = trim(s);
        val = trim(eq + 1);
        if (strcmp(key, "app_ip") == 0) {
            snprintf(c->app_ip, sizeof(c->app_ip), "%s", val);
        } else if (strcmp(key, "app_port") == 0) {
            c->app_port = atoi(val);
        } else if (strcmp(key, "sensor_id") == 0) {
            snprintf(c->sensor_id, sizeof(c->sensor_id), "%s", val);
        } else if (strcmp(key, "model") == 0) {
            snprintf(c->model, sizeof(c->model), "%s", val);
        } else if (strcmp(key, "sdk") == 0) {
            snprintf(c->sdk, sizeof(c->sdk), "%s", val);
        } else if (strcmp(key, "tflite_model") == 0) {
            snprintf(c->tflite_model, sizeof(c->tflite_model), "%s", val);
        } else if (strcmp(key, "tflite_pipe") == 0) {
            snprintf(c->tflite_pipe, sizeof(c->tflite_pipe), "%s", val);
        } else if (strcmp(key, "vio_pipe") == 0) {
            snprintf(c->vio_pipe, sizeof(c->vio_pipe), "%s", val);
        } else if (strcmp(key, "cameras") == 0) {
            char *save = NULL;
            char *tok = strtok_r(val, ",", &save);
            c->n_cameras = 0;
            while (tok != NULL && c->n_cameras < MAX_CAMERAS) {
                char *t = trim(tok);
                if (t[0] != '\0') {
                    snprintf(c->cameras[c->n_cameras],
                             sizeof(c->cameras[0]), "%s", t);
                    c->n_cameras++;
                }
                tok = strtok_r(NULL, ",", &save);
            }
        } else if (strcmp(key, "hfov_deg") == 0) {
            c->hfov_deg = atof(val);
        } else if (strncmp(key, "hfov_", 5) == 0) {
            if (c->n_hfov < MAX_HFOV_OVERRIDES) {
                snprintf(c->hfov_cam[c->n_hfov],
                         sizeof(c->hfov_cam[0]), "%s", key + 5);
                c->hfov_val[c->n_hfov] = atof(val);
                c->n_hfov++;
            }
        } else if (strcmp(key, "min_confidence") == 0) {
            c->min_confidence = atof(val);
        } else if (strcmp(key, "detect_min_interval_ms") == 0) {
            c->detect_min_interval_ms = atol(val);
        } else if (strcmp(key, "pose_min_interval_ms") == 0) {
            c->pose_min_interval_ms = atol(val);
        } else if (strcmp(key, "heading_offset_deg") == 0) {
            c->heading_offset_deg = atof(val);
            c->heading_offset_configured = 1;
        } else if (strcmp(key, "heading_from_vio") == 0) {
            c->heading_from_vio = atoi(val) != 0;
        } else if (strcmp(key, "announce_interval_s") == 0) {
            c->announce_interval_s = atol(val);
        } else if (strcmp(key, "verbose") == 0) {
            c->verbose = atoi(val) != 0;
        } else {
            fprintf(stderr,
                    "[voxl-outride-bridge] unknown config key '%s' "
                    "(ignored)\n",
                    key);
        }
    }
    fclose(f);
}

/* HFOV for one camera: per-camera override, else the default. */
static double hfov_for(const bridge_config_t *c, const char *cam) {
    int i;
    if (cam != NULL) {
        for (i = 0; i < c->n_hfov; i++) {
            if (strcmp(c->hfov_cam[i], cam) == 0) return c->hfov_val[i];
        }
    }
    return c->hfov_deg;
}

/* ------------------------------------------------------------------ */
/* Runtime state                                                       */
/* ------------------------------------------------------------------ */

static volatile sig_atomic_t main_running = 1;
static bridge_config_t g_cfg;
static int g_udp_fd = -1;
static struct sockaddr_in g_dest;
static pthread_mutex_t g_send_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_state_lock = PTHREAD_MUTEX_INITIALIZER;

/* tflite channel connected right now (STATUS tflite_running). Set by
 * the connect/disconnect callbacks; read by the heartbeat. */
static int g_tflite_connected = 0;

/* Latest heading (VIO yaw + takeoff offset) shared with the
 * detection callback for absolute bearings. Set by vio_cb; read by
 * tflite_cb. Guarded by g_state_lock. */
static int g_has_heading = 0;
static double g_heading_deg = 0.0;

/* Last POSE forward, monotonic ms (rate limit). */
static int64_t g_last_pose_ms = -1000000;

/* DETECT dedup table: one entry per (label, cam) — see
 * voxl_dedup.h for the stamp-only-on-forward contract. */
static voxl_dedup_t g_dedup;

static void on_signal(int sig) {
    (void)sig;
    main_running = 0;
}

static int64_t now_mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static int64_t now_realtime_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (int64_t)ts.tv_sec * 1000000000LL + ts.tv_nsec;
}

static void log_msg(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "[voxl-outride-bridge] ");
    vfprintf(stderr, fmt, ap);
    fprintf(stderr, "\n");
    va_end(ap);
}

/* Send one datagram (already JSON). Thread-safe. Send errors are
 * logged unconditionally but throttled to at most one per minute,
 * so a dead network / wrong app IP is visible without journal
 * spam. The throttle timestamp is best-effort (a benign race
 * between callback threads can only log one extra line). */
static int64_t g_last_udp_err_ms = -1000000;

static void udp_send(const char *json) {
    ssize_t n;
    pthread_mutex_lock(&g_send_lock);
    n = sendto(g_udp_fd, json, strlen(json), 0,
               (struct sockaddr *)&g_dest, sizeof(g_dest));
    pthread_mutex_unlock(&g_send_lock);
    if (n < 0) {
        const int64_t now_ms = now_mono_ms();
        if (now_ms - g_last_udp_err_ms >= 60000) {
            g_last_udp_err_ms = now_ms;
            log_msg("UDP send failed: %s", strerror(errno));
        }
    }
}

/* ------------------------------------------------------------------ */
/* MPA callbacks (run on libmodal-pipe helper threads)                 */
/* ------------------------------------------------------------------ */

enum {
    CH_TFLITE = 0,
    CH_VIO = 1,
};

static void tflite_connect_cb(int ch, void *context) {
    (void)ch;
    (void)context;
    pthread_mutex_lock(&g_state_lock);
    g_tflite_connected = 1;
    pthread_mutex_unlock(&g_state_lock);
    log_msg("tflite pipe connected (%s)", g_cfg.tflite_pipe);
}

static void tflite_disconnect_cb(int ch, void *context) {
    (void)ch;
    (void)context;
    pthread_mutex_lock(&g_state_lock);
    g_tflite_connected = 0;
    pthread_mutex_unlock(&g_state_lock);
    log_msg("tflite pipe disconnected — waiting for "
            "voxl-tflite-server (detections paused, bridge keeps "
            "running)");
}

static void vio_connect_cb(int ch, void *context) {
    (void)ch;
    (void)context;
    log_msg("VIO pipe connected (%s)", g_cfg.vio_pipe);
}

static void vio_disconnect_cb(int ch, void *context) {
    (void)ch;
    (void)context;
    log_msg("VIO pipe disconnected — waiting for "
            "voxl-open-vins-server (poses paused, bridge keeps "
            "running)");
}

/* One callback can carry MULTIPLE detections (bytes /
 * sizeof(ai_detection_t)) — loop over all of them. */
static void tflite_cb(int ch, char *data, int bytes, void *context) {
    int count;
    int i;
    (void)ch;
    (void)context;
    if (data == NULL || bytes < (int)sizeof(ai_detection_t)) return;
    count = bytes / (int)sizeof(ai_detection_t);
    for (i = 0; i < count; i++) {
        const ai_detection_t *det =
            (const ai_detection_t *)(data + i * sizeof(ai_detection_t));
        voxl_detect_ctx_t ctx;
        char json[1024];
        char cam[64];
        char label[64];
        size_t cam_len = 0;
        size_t label_len = 0;
        int rc;
        int64_t now_ms;

        /* Camera + label names (NUL-safe copies) for the HFOV
         * lookup and the dedup key. */
        while (cam_len < sizeof(det->cam) && det->cam[cam_len] != '\0') {
            cam_len++;
        }
        if (cam_len >= sizeof(cam)) cam_len = sizeof(cam) - 1;
        memcpy(cam, det->cam, cam_len);
        cam[cam_len] = '\0';
        while (label_len < sizeof(det->class_name) &&
               det->class_name[label_len] != '\0') {
            label_len++;
        }
        if (label_len >= sizeof(label)) label_len = sizeof(label) - 1;
        memcpy(label, det->class_name, label_len);
        label[label_len] = '\0';

        ctx.sensor_id = g_cfg.sensor_id;
        ctx.hfov_deg = hfov_for(&g_cfg, cam_len > 0 ? cam : NULL);
        ctx.has_heading = 0; /* filled below when heading is known */
        ctx.heading_deg = 0.0;
        ctx.min_confidence = g_cfg.min_confidence;
        ctx.expected_magic = AI_DETECTION_MAGIC_NUMBER;

        /* Heading for the absolute bearing: VIO yaw + takeoff
         * offset, from the latest pose (see vio_cb). When no pose
         * has arrived yet, the detection still forwards with the
         * nose-relative bearing only. */
        pthread_mutex_lock(&g_state_lock);
        if (g_has_heading) {
            ctx.has_heading = 1;
            ctx.heading_deg = g_heading_deg;
        }
        pthread_mutex_unlock(&g_state_lock);

        /* Dedup: at most one DETECT per (label, camera) per
         * detect_min_interval_ms — the tflite server can run 30+
         * fps and the app must not drown in duplicates. The slot
         * is stamped ONLY when translation returns VOXL_JSON_OK:
         * a sub-floor detection (dropped, never forwarded) must
         * not occupy the slot, or the first VALID detection
         * inside the window would be dropped too. The check,
         * translate and conditional stamp run under one lock hold
         * so two identical callbacks cannot both slip through. */
        now_ms = now_mono_ms();
        pthread_mutex_lock(&g_state_lock);
        if (voxl_dedup_is_duplicate(&g_dedup, label, cam, now_ms,
                                     g_cfg.detect_min_interval_ms)) {
            pthread_mutex_unlock(&g_state_lock);
            continue; /* duplicate inside the window: drop */
        }
        rc = voxl_detect_to_json(json, sizeof(json), det, &ctx);
        if (rc == VOXL_JSON_OK) {
            voxl_dedup_stamp(&g_dedup, label, cam, now_ms);
        }
        pthread_mutex_unlock(&g_state_lock);
        if (rc == VOXL_JSON_OK) {
            udp_send(json);
            if (g_cfg.verbose) log_msg("DETECT %s", json);
        } else if (rc == VOXL_JSON_SKIPPED && g_cfg.verbose) {
            log_msg("DETECT skipped (floor/box/magic)");
        }
    }
}

static void vio_cb(int ch, char *data, int bytes, void *context) {
    const vio_data_t *vio;
    voxl_pose_ctx_t ctx;
    char json[1024];
    int64_t now_ms;
    int rc;
    (void)ch;
    (void)context;
    if (data == NULL || bytes < (int)sizeof(vio_data_t)) return;
    vio = (const vio_data_t *)data;

    /* Rate limit: VIO publishes ~60 Hz; the app needs position,
     * not a 60 Hz stream (spec §6.3: at most 2 Hz). */
    now_ms = now_mono_ms();
    pthread_mutex_lock(&g_state_lock);
    if (now_ms - g_last_pose_ms < g_cfg.pose_min_interval_ms) {
        pthread_mutex_unlock(&g_state_lock);
        return;
    }
    g_last_pose_ms = now_ms;

    /* Heading from VIO yaw + takeoff offset (see
     * voxl_absolute_heading_deg — convention UNVERIFIED, bench step
     * checks it). The heading is shared with the detection
     * callback for absolute bearings. No absolute heading is
     * produced until the takeoff offset is explicitly configured:
     * VIO yaw + an unconfigured 0.0 would be sent as
     * north-referenced when it is not. */
    {
        double h = 0.0;
        if (voxl_absolute_heading_deg(voxl_vio_yaw_deg(vio),
                                      g_cfg.heading_offset_deg,
                                      g_cfg.heading_from_vio,
                                      g_cfg.heading_offset_configured,
                                      &h)) {
            g_has_heading = 1;
            g_heading_deg = h;
        } else {
            g_has_heading = 0;
        }
    }
    pthread_mutex_unlock(&g_state_lock);

    ctx.sensor_id = g_cfg.sensor_id;
    pthread_mutex_lock(&g_state_lock);
    ctx.has_heading = g_has_heading;
    ctx.heading_deg = g_heading_deg;
    pthread_mutex_unlock(&g_state_lock);

    rc = voxl_pose_to_json(json, sizeof(json), vio, &ctx);
    if (rc == VOXL_JSON_OK) {
        udp_send(json);
        if (g_cfg.verbose) log_msg("POSE %s", json);
    }
}

/* ------------------------------------------------------------------ */
/* Heartbeat: announce + STATUS every announce_interval_s             */
/* ------------------------------------------------------------------ */

static void send_heartbeat(void) {
    voxl_identity_t id;
    char json[1024];
    int64_t now_ns = now_realtime_ns();
    int i;
    int rc;

    memset(&id, 0, sizeof(id));
    id.sensor_id = g_cfg.sensor_id;
    id.model = g_cfg.model;
    id.sdk = g_cfg.sdk;
    for (i = 0; i < g_cfg.n_cameras && i < MAX_CAMERAS; i++) {
        id.cameras[i] = g_cfg.cameras[i];
    }
    id.n_cameras = g_cfg.n_cameras;
    pthread_mutex_lock(&g_state_lock);
    id.tflite_running = g_tflite_connected;
    pthread_mutex_unlock(&g_state_lock);
    id.tflite_model = g_cfg.tflite_model;

    rc = voxl_announce_to_json(json, sizeof(json), &id, now_ns);
    if (rc == VOXL_JSON_OK) udp_send(json);
    rc = voxl_status_to_json(json, sizeof(json), &id, now_ns);
    if (rc == VOXL_JSON_OK) udp_send(json);
    if (g_cfg.verbose) log_msg("heartbeat sent (announce + STATUS)");
}

/* ------------------------------------------------------------------ */
/* Main                                                                */
/* ------------------------------------------------------------------ */

static void usage(const char *prog) {
    fprintf(stderr,
            "usage: %s [-c config] [-v]\n"
            "  -c path   config file (default %s)\n"
            "  -v        verbose logging (every datagram)\n",
            prog, DEFAULT_CONFIG_PATH);
}

int main(int argc, char *argv[]) {
    const char *config_path = DEFAULT_CONFIG_PATH;
    int opt;
    int ret;
    struct sigaction sa;

    while ((opt = getopt(argc, argv, "c:vh")) != -1) {
        switch (opt) {
        case 'c':
            config_path = optarg;
            break;
        case 'v':
            g_cfg.verbose = 1; /* applied again after defaults */
            break;
        case 'h':
        default:
            usage(argv[0]);
            return opt == 'h' ? 0 : 1;
        }
    }
    /* -v was parsed before defaults were loaded; re-apply. */
    {
        int verbose_flag = g_cfg.verbose;
        config_defaults(&g_cfg);
        config_load(&g_cfg, config_path);
        if (verbose_flag) g_cfg.verbose = 1;
    }
    if (g_cfg.app_port <= 0 || g_cfg.app_port > 65535) {
        fprintf(stderr, "[voxl-outride-bridge] bad app_port %d\n",
                g_cfg.app_port);
        return 1;
    }
    if (g_cfg.min_confidence < 0.0 || g_cfg.min_confidence > 1.0) {
        fprintf(stderr, "[voxl-outride-bridge] bad min_confidence %f\n",
                g_cfg.min_confidence);
        return 1;
    }
    /* Fail fast on nonsense values instead of silently running
     * with garbage geometry / a heartbeat that fires every loop
     * iteration (announce_interval_s <= 0) or a pose stream that
     * can never fire (negative interval). */
    if (!(g_cfg.hfov_deg > 0.0) || g_cfg.hfov_deg > 180.0) {
        fprintf(stderr,
                "[voxl-outride-bridge] bad hfov_deg %f "
                "(must be 0 < hfov_deg <= 180)\n",
                g_cfg.hfov_deg);
        return 1;
    }
    {
        int i;
        for (i = 0; i < g_cfg.n_hfov; i++) {
            if (!(g_cfg.hfov_val[i] > 0.0) || g_cfg.hfov_val[i] > 180.0) {
                fprintf(stderr,
                        "[voxl-outride-bridge] bad hfov_%s %f "
                        "(must be 0 < hfov <= 180)\n",
                        g_cfg.hfov_cam[i], g_cfg.hfov_val[i]);
                return 1;
            }
        }
    }
    if (g_cfg.detect_min_interval_ms < 0 ||
        g_cfg.pose_min_interval_ms < 0) {
        fprintf(stderr,
                "[voxl-outride-bridge] bad rate limit: "
                "detect_min_interval_ms %ld, pose_min_interval_ms %ld "
                "(must be >= 0)\n",
                g_cfg.detect_min_interval_ms,
                g_cfg.pose_min_interval_ms);
        return 1;
    }
    if (g_cfg.announce_interval_s <= 0) {
        fprintf(stderr,
                "[voxl-outride-bridge] bad announce_interval_s %ld "
                "(must be > 0)\n",
                g_cfg.announce_interval_s);
        return 1;
    }

    /* UDP socket (broadcast-capable). */
    g_udp_fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (g_udp_fd < 0) {
        fprintf(stderr, "[voxl-outride-bridge] socket: %s\n",
                strerror(errno));
        return 1;
    }
    {
        int one = 1;
        if (setsockopt(g_udp_fd, SOL_SOCKET, SO_BROADCAST, &one,
                       sizeof(one)) != 0) {
            fprintf(stderr, "[voxl-outride-bridge] SO_BROADCAST: %s\n",
                    strerror(errno));
            return 1;
        }
    }
    memset(&g_dest, 0, sizeof(g_dest));
    g_dest.sin_family = AF_INET;
    g_dest.sin_port = htons((uint16_t)g_cfg.app_port);
    if (inet_pton(AF_INET, g_cfg.app_ip, &g_dest.sin_addr) != 1) {
        fprintf(stderr,
                "[voxl-outride-bridge] bad app_ip '%s' (must be an "
                "IPv4 address, e.g. 255.255.255.255 for broadcast)\n",
                g_cfg.app_ip);
        return 1;
    }

    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_signal;
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);

    log_msg("starting: sensor=%s app=%s:%d tflite_pipe=%s vio_pipe=%s",
            g_cfg.sensor_id, g_cfg.app_ip, g_cfg.app_port,
            g_cfg.tflite_pipe, g_cfg.vio_pipe);
    if (g_cfg.heading_offset_configured) {
        log_msg("takeoff heading offset configured: %.1f deg — "
                "absolute headings enabled",
                g_cfg.heading_offset_deg);
    } else {
        log_msg("takeoff heading offset NOT configured — no absolute "
                "heading is sent (bearings stay nose-relative) until "
                "heading_offset_deg is set in the config");
    }
    log_msg("UNVERIFIED CONVENTIONS (bench must confirm, spec §3): "
            "detection boxes assumed NORMALIZED 0..1; VIO yaw from "
            "R_imu_to_vio + heading_offset_deg (when configured); "
            "VIO_STATE_* codes from the installed SDK header; "
            "AI_DETECTION_MAGIC_NUMBER is a placeholder until "
            "confirmed against the installed SDK header");

    voxl_dedup_init(&g_dedup);

    /* Read-only subscriptions. The simple helper runs a background
     * thread per channel: it auto-connects when the server appears
     * and auto-reconnects after a drop. We never write to a control
     * pipe and never send commands. */
    pipe_client_set_simple_helper_cb(CH_TFLITE, tflite_cb, NULL);
    pipe_client_set_connect_cb(CH_TFLITE, tflite_connect_cb, NULL);
    pipe_client_set_disconnect_cb(CH_TFLITE, tflite_disconnect_cb, NULL);
    ret = pipe_client_open(CH_TFLITE, g_cfg.tflite_pipe,
                           "voxl-outride-bridge",
                           CLIENT_FLAG_EN_SIMPLE_HELPER,
                           16 * (int)sizeof(ai_detection_t));
    if (ret != 0) {
        log_msg("tflite pipe open returned %d — helper will keep "
                "retrying; start voxl-tflite-server to feed detections",
                ret);
    }
    pipe_client_set_simple_helper_cb(CH_VIO, vio_cb, NULL);
    pipe_client_set_connect_cb(CH_VIO, vio_connect_cb, NULL);
    pipe_client_set_disconnect_cb(CH_VIO, vio_disconnect_cb, NULL);
    ret = pipe_client_open(CH_VIO, g_cfg.vio_pipe, "voxl-outride-bridge",
                           CLIENT_FLAG_EN_SIMPLE_HELPER,
                           8 * (int)sizeof(vio_data_t));
    if (ret != 0) {
        log_msg("VIO pipe open returned %d — helper will keep "
                "retrying; start voxl-open-vins-server to feed poses",
                ret);
    }

    /* Announce immediately, then every announce_interval_s. */
    send_heartbeat();
    {
        int64_t last_beat_ms = now_mono_ms();
        while (main_running) {
            struct timespec nap = {0, 200 * 1000 * 1000};
            nanosleep(&nap, NULL);
            if (now_mono_ms() - last_beat_ms >=
                g_cfg.announce_interval_s * 1000) {
                last_beat_ms = now_mono_ms();
                send_heartbeat();
            }
        }
    }

    log_msg("shutting down");
    pipe_client_close_all();
    close(g_udp_fd);
    return 0;
}
