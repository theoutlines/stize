import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

/// One city route direction for the Coverage map: its vehicle type (`bus`,
/// `trolleybus`, `tram`), weekday trips and shape in Web Mercator world
/// units (0..1), relative to [CoverageTraces.origin] and scaled by
/// [CoverageTraces.unit] so the numbers stay small (float precision).
class CoverageTrace {
  const CoverageTrace({
    required this.type,
    required this.trips,
    required this.points,
  });

  final String type;
  final int trips;

  /// Flat x0, y0, x1, y1… in local units.
  final Float32List points;
}

/// Every route trace (backend `/api/v1/coverage/routes`), ready to draw.
class CoverageTraces {
  CoverageTraces(this.traces);

  /// World point the local units are measured from: central Belgrade.
  static const origin = (0.5568, 0.3594);

  /// Local units per world unit: ~0.6 m per unit at Belgrade's latitude.
  static const unit = 1e5;

  final List<CoverageTrace> traces;

  /// Decodes the backend's delta-encoded `{routes: [{t, n, p}]}`.
  factory CoverageTraces.fromJson(Map<String, dynamic> json) {
    final out = <CoverageTrace>[];
    for (final r in (json['routes'] as List? ?? const [])) {
      final m = r as Map<String, dynamic>;
      final p = (m['p'] as List).cast<num>();
      final pts = Float32List(p.length);
      var lon = 0;
      var lat = 0;
      for (var i = 0; i + 1 < p.length; i += 2) {
        lon += p[i].toInt();
        lat += p[i + 1].toInt();
        final (x, y) = worldOf(lon / 1e5, lat / 1e5);
        pts[i] = ((x - origin.$1) * unit).toDouble();
        pts[i + 1] = ((y - origin.$2) * unit).toDouble();
      }
      out.add(
        CoverageTrace(
          type: m['t'] as String,
          trips: (m['n'] as num).toInt(),
          points: pts,
        ),
      );
    }
    return CoverageTraces(out);
  }

  /// The routes as a GeoJSON FeatureCollection of LineStrings with `type`
  /// and `trips`, for the map's own line layers.
  String toGeoJson() {
    double r5(double v) => (v * 1e5).roundToDouble() / 1e5;
    final features = [
      for (final t in traces)
        {
          'type': 'Feature',
          'properties': {'type': t.type, 'trips': t.trips},
          'geometry': {
            'type': 'LineString',
            'coordinates': [
              for (var i = 0; i + 1 < t.points.length; i += 2)
                () {
                  final (lon, lat) = lonLatOf(
                    t.points[i] / unit + origin.$1,
                    t.points[i + 1] / unit + origin.$2,
                  );
                  return [r5(lon), r5(lat)];
                }(),
            ],
          },
        },
    ];
    return jsonEncode({'type': 'FeatureCollection', 'features': features});
  }

  /// Where routes bunch up, as GeoJSON lines for the map's glow: each route
  /// of [types] (empty = all) cut into pieces along its own geometry, each
  /// with `w`, the summed weekday trips of every route that crosses the same
  /// ~[cellMeters] squares (each route counted once). The map can't add
  /// colours on screen, so the adding happens here. Pieces change only when
  /// the weight at least doubles or halves, so a route is a few pieces, not
  /// hundreds. An earlier grid-snapped version zigzagged on diagonal streets.
  String toFlowGeoJson({Set<String> types = const {}, double cellMeters = 30}) {
    final mPerUnit = 40075016.686 * math.cos(44.8 * math.pi / 180) / unit;
    final g = cellMeters / mPerUnit;
    final picked = [
      for (final t in traces)
        if (types.isEmpty || types.contains(t.type)) t,
    ];
    (int, int) cellOf(double x, double y) =>
        ((x / g).floor(), (y / g).floor());
    // Each segment sampled every half square.
    Iterable<(double, double)> samples(double x0, double y0, double x1, double y1) sync* {
      final len = math.sqrt((x1 - x0) * (x1 - x0) + (y1 - y0) * (y1 - y0));
      final n = math.max(1, (len / (g / 2)).ceil());
      for (var j = 0; j <= n; j++) {
        yield (x0 + (x1 - x0) * j / n, y0 + (y1 - y0) * j / n);
      }
    }

    final cells = <(int, int), int>{};
    for (final t in picked) {
      final mine = <(int, int)>{};
      final p = t.points;
      for (var i = 0; i + 3 < p.length; i += 2) {
        for (final (x, y) in samples(p[i], p[i + 1], p[i + 2], p[i + 3])) {
          mine.add(cellOf(x, y));
        }
      }
      for (final c in mine) {
        cells[c] = (cells[c] ?? 0) + t.trips;
      }
    }
    double r5(double v) => (v * 1e5).roundToDouble() / 1e5;
    List<double> lonLat(double x, double y) {
      final (lon, lat) = lonLatOf(x / unit + origin.$1, y / unit + origin.$2);
      return [r5(lon), r5(lat)];
    }

    int band(int w) => (math.log(math.max(1, w)) / math.ln2).round();
    final features = <Map<String, Object>>[];
    void emit(int w, List<List<double>> coords) => features.add({
      'type': 'Feature',
      'properties': {'w': w},
      'geometry': {'type': 'LineString', 'coordinates': coords},
    });
    for (final t in picked) {
      final p = t.points;
      if (p.length < 4) continue;
      var coords = [lonLat(p[0], p[1])];
      int? curBand;
      var curW = 0;
      for (var i = 0; i + 3 < p.length; i += 2) {
        // The busiest square this segment crosses.
        var w = 0;
        for (final (x, y) in samples(p[i], p[i + 1], p[i + 2], p[i + 3])) {
          w = math.max(w, cells[cellOf(x, y)] ?? 0);
        }
        final b = band(w);
        if (curBand == null) {
          curBand = b;
          curW = w;
        } else if ((b - curBand).abs() >= 2 && coords.length > 1) {
          emit(curW, coords);
          coords = [lonLat(p[i], p[i + 1])];
          curBand = b;
          curW = w;
        }
        coords.add(lonLat(p[i + 2], p[i + 3]));
      }
      if (coords.length > 1) emit(curW, coords);
    }
    return jsonEncode({'type': 'FeatureCollection', 'features': features});
  }

  /// Web Mercator world coordinates (0..1, y down) of a lon/lat.
  static (double, double) worldOf(double lon, double lat) {
    final x = (lon + 180) / 360;
    final s = math.sin(lat * math.pi / 180);
    final y = 0.5 - math.log((1 + s) / (1 - s)) / (4 * math.pi);
    return (x, y);
  }

  /// The lon/lat of a world point.
  static (double, double) lonLatOf(double x, double y) {
    final lon = x * 360 - 180;
    final n = math.pi - 2 * math.pi * y;
    final lat = 180 / math.pi * math.atan(0.5 * (math.exp(n) - math.exp(-n)));
    return (lon, lat);
  }
}
