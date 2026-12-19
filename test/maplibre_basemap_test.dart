import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/widgets/maplibre_basemap.dart';

void main() {
  test('style has USGS raster + DEM hillshade, no token', () {
    for (final k in BasemapKind.values) {
      final s = jsonDecode(maplibreStyleJson(k)) as Map;
      expect((s['sources'] as Map).keys, containsAll(['base', 'dem']));
      expect(jsonEncode(s), contains('basemap.nationalmap.gov'));
      expect(jsonEncode(s), contains('hillshade'));
      expect(jsonEncode(s), isNot(contains('apiKey')));
    }
    expect(maplibreStyleJson(BasemapKind.satellite), contains('USGSImageryOnly'));
    expect(maplibreStyleJson(BasemapKind.topo), contains('USGSTopo'));
  });
  test('zoom math', () {
    expect(conusZoom(1200), inInclusiveRange(3.5, 4.2));
    expect(conusZoom(360, 640), inInclusiveRange(2.0, 2.6));
    expect(zoomForScale(50, 35), greaterThan(18)); // field alignment, no clamp lie
    // z16 at lat 35: mpp ~1.96, px/m ~0.511 (512px world)
    expect(zoomForScale(0.511, 35), closeTo(15, 0.2));
  });
}
