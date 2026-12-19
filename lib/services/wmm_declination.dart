/// WMM2025 magnetic declination (NOAA NCEI / BGS, public domain
/// coefficients, epoch 2025.0, valid 2025-2029). Declination is
/// degrees, east positive: true = magnetic + declination.
/// Returns null outside validity / bad coords — never guess.
library;

import 'dart:math' as math;

// [g,h,dg,dh] n=1..12,m=0..n
const _c = <List<double>>[
  [-29351.8, 0, 12, 0],
  [-1410.8, 4545.4, 9.7, -21.5],
  [-2556.6, 0, -11.6, 0],
  [2951.1, -3133.6, -5.2, -27.7],
  [1649.3, -815.1, -8, -12.1],
  [1361, 0, -1.3, 0],
  [-2404.1, -56.6, -4.2, 4],
  [1243.8, 237.5, 0.4, -0.3],
  [453.6, -549.5, -15.6, -4.1],
  [895, 0, -1.6, 0],
  [799.5, 278.6, -2.4, -1.1],
  [55.7, -133.9, -6, 4.1],
  [-281.1, 212, 5.6, 1.6],
  [12.1, -375.6, -7, -4.4],
  [-233.2, 0, 0.6, 0],
  [368.9, 45.4, 1.4, -0.5],
  [187.2, 220.2, 0, 2.2],
  [-138.7, -122.9, 0.6, 0.4],
  [-142, 43, 2.2, 1.7],
  [20.9, 106.1, 0.9, 1.9],
  [64.4, 0, -0.2, 0],
  [63.8, -18.4, -0.4, 0.3],
  [76.9, 16.8, 0.9, -1.6],
  [-115.7, 48.8, 1.2, -0.4],
  [-40.9, -59.8, -0.9, 0.9],
  [14.9, 10.9, 0.3, 0.7],
  [-60.7, 72.7, 0.9, 0.9],
  [79.5, 0, 0, 0],
  [-77, -48.9, -0.1, 0.6],
  [-8.8, -14.4, -0.1, 0.5],
  [59.3, -1, 0.5, -0.8],
  [15.8, 23.4, -0.1, 0],
  [2.5, -7.4, -0.8, -1],
  [-11.1, -25.1, -0.8, 0.6],
  [14.2, -2.3, 0.8, -0.2],
  [23.2, 0, -0.1, 0],
  [10.8, 7.1, 0.2, -0.2],
  [-17.5, -12.6, 0, 0.5],
  [2, 11.4, 0.5, -0.4],
  [-21.7, -9.7, -0.1, 0.4],
  [16.9, 12.7, 0.3, -0.5],
  [15, 0.7, 0.2, -0.6],
  [-16.8, -5.2, 0, 0.3],
  [0.9, 3.9, 0.2, 0.2],
  [4.6, 0, 0, 0],
  [7.8, -24.8, -0.1, -0.3],
  [3, 12.2, 0.1, 0.3],
  [-0.2, 8.3, 0.3, -0.3],
  [-2.5, -3.3, -0.3, 0.3],
  [-13.1, -5.2, 0, 0.2],
  [2.4, 7.2, 0.3, -0.1],
  [8.6, -0.6, -0.1, -0.2],
  [-8.7, 0.8, 0.1, 0.4],
  [-12.9, 10, -0.1, 0.1],
  [-1.3, 0, 0.1, 0],
  [-6.4, 3.3, 0, 0],
  [0.2, 0, 0.1, 0],
  [2, 2.4, 0.1, -0.2],
  [-1, 5.3, 0, 0.1],
  [-0.6, -9.1, -0.3, -0.1],
  [-0.9, 0.4, 0, 0.1],
  [1.5, -4.2, -0.1, 0],
  [0.9, -3.8, -0.1, -0.1],
  [-2.7, 0.9, 0, 0.2],
  [-3.9, -9.1, 0, 0],
  [2.9, 0, 0, 0],
  [-1.5, 0, 0, 0],
  [-2.5, 2.9, 0, 0.1],
  [2.4, -0.6, 0, 0],
  [-0.6, 0.2, 0, 0.1],
  [-0.1, 0.5, -0.1, 0],
  [-0.6, -0.3, 0, 0],
  [-0.1, -1.2, 0, 0.1],
  [1.1, -1.7, -0.1, 0],
  [-1, -2.9, -0.1, 0],
  [-0.2, -1.8, -0.1, 0],
  [2.6, -2.3, -0.1, 0],
  [-2, 0, 0, 0],
  [-0.2, -1.3, 0, 0],
  [0.3, 0.7, 0, 0],
  [1.2, 1, 0, -0.1],
  [-1.3, -1.4, 0, 0.1],
  [0.6, 0, 0, 0],
  [0.6, 0.6, 0.1, 0],
  [0.5, -0.1, 0, 0],
  [-0.1, 0.8, 0, 0],
  [-0.4, 0.1, 0, 0],
  [-0.2, -1, 0, 0.1],
  [-1.3, 0.1, 0, 0],
  [-0.7, 0.2, -0.1, -0.1]
];
double? wmmDeclinationDeg(double lat, double lon, DateTime when,
    {double altM = 0}) {
  if (!lat.isFinite || !lon.isFinite || lat.abs() > 90 || lon.abs() > 180)
    return null;
  final start = DateTime.utc(when.year);
  final next = DateTime.utc(when.year + 1);
  final year = when.year +
      when.toUtc().difference(start).inSeconds /
          next.difference(start).inSeconds;
  if (year < 2025 || year >= 2030) return null;
  final dt = year - 2025.0;
  const a = 6378137.0, f = 1 / 298.257223563, e2 = f * (2 - f);
  final phi = lat * math.pi / 180, lam = lon * math.pi / 180;
  final rc = a / math.sqrt(1 - e2 * math.pow(math.sin(phi), 2));
  final p = (rc + altM) * math.cos(phi),
      z = (rc * (1 - e2) + altM) * math.sin(phi);
  final r = math.sqrt(p * p + z * z), phic = math.asin(z / r);
  final sp = math.sin(phic), cp = math.cos(phic);
  // Schmidt semi-normalized Legendre P and dP/dphi, recursion.
  final P = List.generate(14, (_) => List.filled(14, 0.0));
  final dP = List.generate(14, (_) => List.filled(14, 0.0));
  P[0][0] = 1;
  for (var m = 1; m <= 13; m++) {
    P[m][m] =
        cp * (m == 1 ? 1 : math.sqrt((2 * m - 1) / (2 * m))) * P[m - 1][m - 1];
  }
  for (var m = 0; m <= 13; m++) {
    if (m + 1 <= 13) P[m + 1][m] = sp * math.sqrt(2 * m + 1) * P[m][m];
    for (var n = m + 2; n <= 13; n++) {
      final k = (n - 1) * (n - 1) - m * m;
      P[n][m] = (sp * (2 * n - 1) * P[n - 1][m] - math.sqrt(k) * P[n - 2][m]) /
          math.sqrt(n * n - m * m);
    }
  }
  for (var n = 0; n <= 12; n++)
    for (var m = 0; m <= n; m++) {
      final denom = cp.abs() < 1e-10 ? 1e-10 : cp;
      dP[n][m] = n == 0
          ? 0
          : (-n * sp * P[n][m] + math.sqrt(n * n - m * m) * P[n - 1][m]) /
              denom;
    }
  var xp = 0.0, yp = 0.0, zp = 0.0, idx = 0;
  const ar = 6371200.0;
  for (var n = 1; n <= 12; n++) {
    final pow = math.pow(ar / r, n + 2).toDouble();
    for (var m = 0; m <= n; m++, idx++) {
      final g = _c[idx][0] + dt * _c[idx][2], h = _c[idx][1] + dt * _c[idx][3];
      final cm = math.cos(m * lam), sm = math.sin(m * lam);
      xp -= pow * (g * cm + h * sm) * dP[n][m];
      zp -= pow * (n + 1) * (g * cm + h * sm) * P[n][m];
      if (m > 0 && cp.abs() > 1e-10)
        yp += pow * m * (g * sm - h * cm) * P[n][m] / cp;
    }
  }
  final dphi = phic - phi;
  final x = xp * math.cos(dphi) - zp * math.sin(dphi);
  if (lat.abs() > 89 || math.sqrt(x * x + yp * yp) < 1000)
    return null; // pole/blackout: no guess
  return math.atan2(yp, x) * 180 / math.pi;
}
