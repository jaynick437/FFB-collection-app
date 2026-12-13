// =============================================================================
// MAPSPACE — COORDINATE TRANSFORM
// =============================================================================
//
// Single CRS transformation pipeline for the entire MapSpace canvas.
// Conceptually equivalent to QgsCoordinateTransform in QGIS.
//
// Design:
//   • proj4dart is the underlying projection library (same as before).
//   • EPSG:4326 and EPSG:3857 are pre-registered at construction time.
//   • An LRU-style bounded cache (max 32 000 entries) avoids repeated
//     transforms during pan/zoom.
//   • Cache keys use integer microdegrees (value × 1e7, rounded) instead of
//     formatted strings — eliminates two string allocations per lookup.
//   • clearCache() is called by the canvas whenever destinationCrs changes.
//   • No other class performs coordinate math.
//
// flutter_map renders in EPSG:4326 (geographic lat/lng), so the render CRS
// should always be CrsDefinition.epsg4326 unless flutter_map's CRS changes.

import 'package:latlong2/latlong.dart';
import 'package:proj4dart/proj4dart.dart';

import 'map_settings.dart';

// Raised from 8 000 → 32 000 so a 500-plot estate (~15 000 unique vertices)
// plus road line vertices fit entirely in cache without eviction during normal
// use.  Each entry is ~100 bytes → ~3.2 MB peak, well within mobile budgets.
const int _kMaxCacheSize = 32000;

// ── Integer cache key ─────────────────────────────────────────────────────────
//
// Encode (srcCode, dstCode, x, y) as a single String-keyed integer pair.
// x and y are quantised to 1e-7 degree resolution (≈ 1 cm at the equator),
// matching the precision of double coordinates stored in GeoJSON.
// Using integers avoids toStringAsFixed(10) allocations on every lookup.

String _key(String src, String dst, double x, double y) {
  final xi = (x * 1e7).round();
  final yi = (y * 1e7).round();
  // Compact encoding: "SRC|DST|xi|yi"
  // String concatenation with integer literals avoids toStringAsFixed overhead.
  return '$src|$dst|$xi|$yi';
}

/// Transforms coordinates between any two registered CRSes.
///
/// Equivalent to QgsCoordinateTransform — stateless except for the projection
/// registry and the point cache.
class CoordinateTransform {
  final Map<String, Projection> _projections = {};
  final Map<String, LatLng> _cache = {}; // insertion-ordered for LRU eviction

  CoordinateTransform() {
    _ensureProjection(CrsDefinition.epsg4326);
    _ensureProjection(CrsDefinition.epsg3857);
  }

  // ── Public API ────────────────────────────────────────────────────────────

  bool isCrsSupported(String epsgCode) {
    final up = epsgCode.toUpperCase().trim();
    return _projections.containsKey(up) || Projection.get(up) != null;
  }

  void registerCrs(String epsgCode, String projDef) {
    if (projDef.isEmpty) throw ArgumentError('proj4 string must not be empty');
    _ensureProjection(CrsDefinition.custom(epsgCode, projDef));
  }

  /// Transform a single point.
  /// Returns the input unchanged if source == destination (identity).
  LatLng transformPoint(
    CrsDefinition src,
    CrsDefinition dst,
    LatLng point,
  ) {
    if (src == dst) return point;
    final k = _key(src.epsgCode, dst.epsgCode, point.longitude, point.latitude);
    final cached = _cache[k];
    if (cached != null) {
      return cached;
    }
    final result = _transformRaw(src, dst, point.longitude, point.latitude);
    _insertCache(k, result);
    return result;
  }

  /// Transform a ring of coordinates from [src] to [dst].
  List<LatLng> transformRing(
    CrsDefinition src,
    CrsDefinition dst,
    List<LatLng> ring,
  ) {
    if (src == dst) return List.unmodifiable(ring);
    return List.unmodifiable(
      List.generate(ring.length, (i) => transformPoint(src, dst, ring[i])),
    );
  }

  /// Transform a list of rings (polygon + holes, or multi-polygon component).
  List<List<LatLng>> transformRings(
    CrsDefinition src,
    CrsDefinition dst,
    List<List<LatLng>> rings,
  ) {
    if (src == dst) return List.unmodifiable(rings.map(List.unmodifiable));
    return List.unmodifiable(
      List.generate(rings.length, (i) => transformRing(src, dst, rings[i])),
    );
  }

  /// Transform a [MapExtent] from [src] to [dst] by transforming all four
  /// corners and computing the bounding box of the result.
  ///
  /// Equivalent to QgsCoordinateTransform::transformBoundingBox().
  MapExtent transformExtent(
    CrsDefinition src,
    CrsDefinition dst,
    MapExtent extent,
  ) {
    if (src == dst) return extent;
    final corners = [
      LatLng(extent.ymin, extent.xmin),
      LatLng(extent.ymin, extent.xmax),
      LatLng(extent.ymax, extent.xmin),
      LatLng(extent.ymax, extent.xmax),
    ].map((pt) => transformPoint(src, dst, pt)).toList();

    double minLat = corners[0].latitude, maxLat = corners[0].latitude;
    double minLng = corners[0].longitude, maxLng = corners[0].longitude;
    for (final c in corners) {
      if (c.latitude < minLat) minLat = c.latitude;
      if (c.latitude > maxLat) maxLat = c.latitude;
      if (c.longitude < minLng) minLng = c.longitude;
      if (c.longitude > maxLng) maxLng = c.longitude;
    }
    return MapExtent(xmin: minLng, ymin: minLat, xmax: maxLng, ymax: maxLat);
  }

  /// Evict all cached results.
  /// Must be called when the destination CRS changes.
  void clearCache() => _cache.clear();

  // ── Private helpers ───────────────────────────────────────────────────────

  void _ensureProjection(CrsDefinition crs) {
    final code = crs.epsgCode;
    if (_projections.containsKey(code)) return;
    Projection? proj = Projection.get(code);
    if (proj == null) {
      final def = crs.projDefinition;
      if (def != null && def.isNotEmpty) {
        proj = Projection.add(code, def);
      } else {
        proj = Projection.add(code, code);
      }
    }
    _projections[code] = proj;
  }

  LatLng _transformRaw(
    CrsDefinition src,
    CrsDefinition dst,
    double x,
    double y,
  ) {
    try {
      _ensureProjection(src);
      _ensureProjection(dst);
      final srcProj = _projections[src.epsgCode]!;
      final dstProj = _projections[dst.epsgCode]!;
      final result = srcProj.transform(dstProj, Point(x: x, y: y));
      return LatLng(result.y, result.x);
    } catch (e) {
      // On transform failure return the original point (graceful degradation).
      // This matches QGIS behaviour of returning the input when transformation
      // is undefined rather than throwing.
      return LatLng(y, x);
    }
  }

  void _insertCache(String k, LatLng value) {
    if (_cache.length >= _kMaxCacheSize) {
      // Evict oldest 10 % to amortise the cost of eviction across inserts.
      final toRemove = (_kMaxCacheSize * 0.1).ceil();
      final keys = _cache.keys.take(toRemove).toList();
      for (final key in keys) {
        _cache.remove(key);
      }
    }
    _cache[k] = value;
  }
}
