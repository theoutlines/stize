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

  /// Where routes bunch up, as GeoJSON lines for the map's glow layer: every
  /// street piece carries `w`, the weekday trips of all routes of [types]
  /// (empty = all) that run along it, each route counted once. The map can't
  /// add colours on screen, so the adding happens here: routes are snapped to
  /// a ~[gridMeters] grid, so routes on the same street share edges, and runs
  /// of edges with the same weight band are joined into one line.
  String toFlowGeoJson({Set<String> types = const {}, double gridMeters = 25}) {
    final mPerUnit = 40075016.686 * math.cos(44.8 * math.pi / 180) / unit;
    final g = gridMeters / mPerUnit;
    // Undirected edge between two grid nodes → summed trips.
    final sums = <(int, int, int, int), int>{};
    (int, int, int, int) edge(int ax, int ay, int bx, int by) =>
        (ax < bx || (ax == bx && ay <= by))
            ? (ax, ay, bx, by)
            : (bx, by, ax, ay);
    for (final t in traces) {
      if (types.isNotEmpty && !types.contains(t.type)) continue;
      final mine = <(int, int, int, int)>{};
      (int, int)? prev;
      final p = t.points;
      for (var i = 0; i + 3 < p.length; i += 2) {
        final x0 = p[i], y0 = p[i + 1], x1 = p[i + 2], y1 = p[i + 3];
        final len = math.sqrt((x1 - x0) * (x1 - x0) + (y1 - y0) * (y1 - y0));
        final n = math.max(1, (len / (g / 2)).ceil());
        for (var j = 0; j <= n; j++) {
          final c = (
            ((x0 + (x1 - x0) * j / n) / g).round(),
            ((y0 + (y1 - y0) * j / n) / g).round(),
          );
          if (prev != null && c != prev) {
            mine.add(edge(prev.$1, prev.$2, c.$1, c.$2));
          }
          prev = c;
        }
      }
      for (final e in mine) {
        sums[e] = (sums[e] ?? 0) + t.trips;
      }
    }
    // Weight bands of ×√2, so a street keeps one band until a route joins.
    int band(int w) => (2 * math.log(math.max(1, w)) / math.ln2).round();
    final adj = <(int, int), List<(int, int)>>{};
    for (final e in sums.keys) {
      (adj[(e.$1, e.$2)] ??= []).add((e.$3, e.$4));
      (adj[(e.$3, e.$4)] ??= []).add((e.$1, e.$2));
    }
    int wOf((int, int) a, (int, int) b) =>
        sums[edge(a.$1, a.$2, b.$1, b.$2)]!;
    final used = <(int, int, int, int)>{};
    double r5(double v) => (v * 1e5).roundToDouble() / 1e5;
    List<double> lonLat((int, int) c) {
      final (lon, lat) = lonLatOf(
        c.$1 * g / unit + origin.$1,
        c.$2 * g / unit + origin.$2,
      );
      return [r5(lon), r5(lat)];
    }

    final features = <Map<String, Object>>[];
    for (final e in sums.keys) {
      if (used.contains(e)) continue;
      used.add(e);
      final b0 = band(sums[e]!);
      // Grow the run both ways through nodes with exactly two edges.
      List<(int, int)> grow((int, int) from, (int, int) to) {
        final run = <(int, int)>[];
        var a = from, b = to;
        while (true) {
          final next = adj[b]!;
          if (next.length != 2) break;
          final c = next[0] == a ? next[1] : next[0];
          final k = edge(b.$1, b.$2, c.$1, c.$2);
          if (used.contains(k) || band(sums[k]!) != b0) break;
          used.add(k);
          run.add(c);
          a = b;
          b = c;
        }
        return run;
      }

      final a = (e.$1, e.$2), b = (e.$3, e.$4);
      final back = grow(b, a);
      final fwd = grow(a, b);
      final nodes = [...back.reversed, a, b, ...fwd];
      features.add({
        'type': 'Feature',
        'properties': {'w': wOf(a, b)},
        'geometry': {
          'type': 'LineString',
          'coordinates': [for (final c in nodes) lonLat(c)],
        },
      });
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
