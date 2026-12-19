/* SPDX-License-Identifier: GPL-3.0-or-later
 *
 * stub_headers/pipe_interfaces/vio_data_t.h — HOST TEST STUB.
 *
 * Restates the vio_data_t layout from ModalAI's public
 * documentation (docs.modalai.com/voxl-open-vins-pipes/,
 * voxl_integration_spec.md §3.2) so voxl_translate.c compiles on a
 * host with system gcc. NOT the SDK header: on the VOXL board the
 * real SDK header is used instead (the -I path selects which).
 *
 * RE-VERIFY against the installed SDK header at build time on the
 * board: the public docs page names the fields (timestamp_ns,
 * T_imu_wrt_vio, R_imu_to_vio, vel_imu_wrt_vio, quality, state,
 * error_code, n_feature_points) but does not pin member types or
 * the numeric VIO_STATE_* codes. The numeric codes below are the
 * documented order (INITIALIZING, OK, FAILED); if the installed
 * header disagrees, the board build's mapping governs — and an
 * out-of-range code fails safe here (unknown states map to FAILED,
 * which the app never uses for geometry). A permutation *within*
 * {0, 1, 2} would not fail safe (e.g. INITIALIZING read as OK),
 * so the bench check must confirm the actual codes.
 *
 * VIO position is LOCAL-FRAME (meters relative to takeoff, FRD:
 * x forward, y right, z down) — it is NOT GPS. The bridge and the
 * app must NEVER present it as latitude/longitude.
 *
 * No ModalAI code is copied here: this is a fresh re-statement of
 * a documented interface layout (spec §9).
 */
#ifndef STUB_VIO_DATA_T_H
#define STUB_VIO_DATA_T_H

#include <stdint.h>

#ifndef VIO_STATE_INITIALIZING
#define VIO_STATE_INITIALIZING 0
#endif
#ifndef VIO_STATE_OK
#define VIO_STATE_OK 1
#endif
#ifndef VIO_STATE_FAILED
#define VIO_STATE_FAILED 2
#endif

typedef struct vio_data_t {
    int64_t timestamp_ns;
    double  T_imu_wrt_vio[3];   /* position, m (FRD, rel. takeoff) */
    float   R_imu_to_vio[3][3]; /* rotation, IMU frame -> VIO frame */
    double  vel_imu_wrt_vio[3]; /* velocity, m/s */
    float   quality;            /* 0..1 */
    int32_t state;              /* VIO_STATE_* */
    int32_t error_code;
    int32_t n_feature_points;
} vio_data_t;

#endif /* STUB_VIO_DATA_T_H */
