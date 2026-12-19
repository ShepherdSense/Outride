/// Web stub: UVC FFI unavailable in browser, honest unavailable.
library;
import 'uvc_camera_feed.dart';

class FfiUvcDiscovery implements UvcDiscovery {
  FfiUvcDiscovery({Object? lister});
  @override bool get available => false;
  @override String get statusLine => 'UVC discovery unavailable in web sim.';
  @override Future<List<UvcCameraInfo>> discover() async => const [];
}
class FfiUvcCameraSession implements UvcCameraSession {
  @override Future<bool> ensurePermission() async => false;
  @override Future<void> open(int deviceId) async {}
  @override Future<bool> startPreview() async => false;
  @override int latestSequence() => -1;
  @override UvcRgbFrame? copyLatestFrame() => null;
  @override Future<void> stopPreview() async {}
  @override Future<void> close() async {}
  @override void dispose() {}
}
