/// Native FFI UVC implementation (not web: dart:ffi unavailable).
library;
import 'dart:typed_data';
import 'package:flutter_ffi_uvc/flutter_ffi_uvc.dart';
import 'uvc_camera_feed.dart';

/// Live discovery via `flutter_ffi_uvc`. The [lister] is
/// injectable for tests (defaults to the shared `uvcCamera`
/// instance's `listUsbDevices`). A failed list returns no
/// cameras and records the error — the status line says so,
/// never a crash, never a fake camera list.
class FfiUvcDiscovery implements UvcDiscovery {
  FfiUvcDiscovery({Future<List<UvcUsbDevice>> Function()? lister})
      : _lister = lister ?? (() => uvcCamera.listUsbDevices());

  final Future<List<UvcUsbDevice>> Function() _lister;
  String? _lastError;

  @override
  bool get available => _lastError == null;

  @override
  String get statusLine => _lastError == null
      ? 'UVC discovery ready.'
      : 'UVC discovery failed: $_lastError';

  @override
  Future<List<UvcCameraInfo>> discover() async {
    try {
      final devices = await _lister();
      _lastError = null;
      return devices
          .map(
            (d) => UvcCameraInfo(
              id: d.deviceId.toString(),
              name: d.displayName,
              vendorId: d.vendorId,
              productId: d.productId,
            ),
          )
          .toList();
    } catch (e) {
      _lastError = '$e';
      return const [];
    }
  }
}

/// Real session over `flutter_ffi_uvc`.
class FfiUvcCameraSession implements UvcCameraSession {
  FfiUvcCameraSession() : _camera = UvcCamera();

  final UvcCamera _camera;

  @override
  Future<bool> ensurePermission() => _camera.ensureCameraPermission();

  @override
  Future<void> open(int deviceId) => _camera.openUsbDevice(deviceId);

  @override
  Future<bool> startPreview() async {
    final result = await _camera.startPreviewAuto();
    return result.success;
  }

  @override
  int latestSequence() => _camera.latestFrameSequence();

  @override
  UvcRgbFrame? copyLatestFrame() {
    final f = _camera.copyLatestFrame();
    if (f == null) return null;
    // Full-res RGBA straight through: the tile decodes with
    // engine-side resize (ImageDescriptor targetWidth), so no
    // per-pixel Dart loop runs at 30 fps (freeze fix holds).
    return UvcRgbFrame(
      width: f.width,
      height: f.height,
      rgbBytes: Uint8List(0),
      rgbaBytes: f.rgbaBytes,
    );
  }

  @override
  Future<void> stopPreview() => _camera.stopPreview();

  @override
  Future<void> close() => _camera.closeUsbDevice();

  @override
  void dispose() => _camera.dispose();
}

