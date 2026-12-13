import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:latlong2/latlong.dart';

import 'mapspace/layer_stack.dart';

enum CoverageDirection {
  eastToWest,
  westToEast;

  static CoverageDirection fromName(String? name) {
    return switch (name) {
      'eastToWest' => CoverageDirection.eastToWest,
      'westToEast' => CoverageDirection.westToEast,
      _ => throw ArgumentError.value(
        name,
        'name',
        'A coverage direction is required',
      ),
    };
  }
}

/// Geometry helpers for direction-aware plot coverage.
///
/// Areas are calculated in hectares using a local equirectangular projection,
/// which is appropriate for estate-scale polygons in EPSG:4326.
class PlotCoverageGeometry {
  PlotCoverageGeometry._();

  static const int _binarySearchIterations = 48;

  static double areaInHectares(List<PolygonPart> parts) {
    _validateParts(parts);
    var total = 0.0;
    for (final part in parts) {
      final outerArea = _ringAreaSquareMeters(part.outerRing) / 10000;
      var holeArea = 0.0;
      for (final hole in part.holes) {
        holeArea += _ringAreaSquareMeters(hole) / 10000;
      }
      total += math.max(0, outerArea - holeArea);
    }
    return total;
  }

  static Future<double> areaInHectaresInBackground(List<PolygonPart> parts) {
    final geometry = <List<List<List<double>>>>[];
    for (final part in parts) {
      geometry.add([
        _ringToCoordinates(part.outerRing),
        ...part.holes.map(_ringToCoordinates),
      ]);
    }
    return compute(_areaInHectaresInBackground, geometry);
  }

  static List<PolygonPart> clipToCoverage({
    required List<PolygonPart> parts,
    required double requestedHectares,
    required CoverageDirection direction,
  }) {
    _validateParts(parts);
    if (!requestedHectares.isFinite || requestedHectares <= 0) {
      return const [];
    }

    final fullArea = areaInHectares(parts);
    if (fullArea <= 0) {
      throw ArgumentError('Plot geometry has no usable area');
    }
    if (requestedHectares >= fullArea) return parts;

    double minLongitude = double.infinity;
    double maxLongitude = -double.infinity;
    for (final part in parts) {
      for (final point in part.outerRing) {
        minLongitude = math.min(minLongitude, point.longitude);
        maxLongitude = math.max(maxLongitude, point.longitude);
      }
    }
    if (!minLongitude.isFinite ||
        !maxLongitude.isFinite ||
        minLongitude == maxLongitude) {
      throw ArgumentError('Plot geometry has no longitude span');
    }

    var low = minLongitude;
    var high = maxLongitude;
    var cutLongitude = direction == CoverageDirection.eastToWest
        ? maxLongitude
        : minLongitude;

    for (var iteration = 0; iteration < _binarySearchIterations; iteration++) {
      final midpoint = (low + high) / 2;
      final clipped = _clipParts(parts, midpoint, direction);
      final clippedArea = areaInHectares(clipped);

      if (direction == CoverageDirection.eastToWest) {
        if (clippedArea > requestedHectares) {
          low = midpoint;
        } else {
          high = midpoint;
        }
      } else {
        if (clippedArea < requestedHectares) {
          low = midpoint;
        } else {
          high = midpoint;
        }
      }
      cutLongitude = midpoint;
    }

    return _clipParts(parts, cutLongitude, direction);
  }

  static Future<List<PolygonPart>> clipToCoverageInBackground({
    required List<PolygonPart> parts,
    required double requestedHectares,
    required CoverageDirection direction,
  }) {
    final geometry = <List<List<List<double>>>>[];
    for (final part in parts) {
      geometry.add([
        _ringToCoordinates(part.outerRing),
        ...part.holes.map(_ringToCoordinates),
      ]);
    }
    return compute(_clipCoverageInBackground, (
      geometry: geometry,
      requestedHectares: requestedHectares,
      direction: direction.name,
    )).then(_coordinatesToParts);
  }

  static List<List<double>> _ringToCoordinates(List<LatLng> ring) {
    return [
      for (final point in ring) [point.latitude, point.longitude],
    ];
  }

  static List<PolygonPart> _coordinatesToParts(
    List<List<List<List<double>>>> geometry,
  ) {
    return [
      for (final part in geometry)
        PolygonPart(
          outerRing: _coordinatesToRing(part.first),
          holes: [for (final hole in part.skip(1)) _coordinatesToRing(hole)],
        ),
    ];
  }

  static List<LatLng> _coordinatesToRing(List<List<double>> ring) {
    return [for (final point in ring) LatLng(point[0], point[1])];
  }

  static List<PolygonPart> _clipParts(
    List<PolygonPart> parts,
    double cutLongitude,
    CoverageDirection direction,
  ) {
    final result = <PolygonPart>[];
    for (final part in parts) {
      final outerRings = _clipRing(part.outerRing, cutLongitude, direction);
      if (outerRings.isEmpty) continue;

      final clippedHoles = <List<LatLng>>[];
      for (final hole in part.holes) {
        clippedHoles.addAll(_clipRing(hole, cutLongitude, direction));
      }

      for (final outer in outerRings) {
        final assignedHoles = clippedHoles
            .where((hole) {
              if (hole.isEmpty) return false;
              return _pointInRing(hole.first, outer);
            })
            .toList(growable: false);
        result.add(
          PolygonPart(
            outerRing: List.unmodifiable(outer),
            holes: List.unmodifiable(assignedHoles),
          ),
        );
      }
    }
    return List.unmodifiable(result);
  }

  static List<List<LatLng>> _clipRing(
    List<LatLng> ring,
    double cutLongitude,
    CoverageDirection direction,
  ) {
    final vertices = _withoutClosingPoint(ring);
    if (vertices.length < 3) return const [];

    final edges = <_BoundaryEdge>[];
    final intersections = <_BoundaryPoint>[];

    for (var i = 0; i < vertices.length; i++) {
      final a = vertices[i];
      final b = vertices[(i + 1) % vertices.length];
      final aInside = _isRetainedLongitude(
        a.longitude,
        cutLongitude,
        direction,
      );
      final bInside = _isRetainedLongitude(
        b.longitude,
        cutLongitude,
        direction,
      );

      if (aInside && bInside) {
        edges.add(_BoundaryEdge(a, b));
      } else if (aInside != bInside) {
        final intersection = _intersectionAtCut(a, b, cutLongitude);
        if (aInside) {
          edges.add(_BoundaryEdge(a, intersection));
        } else {
          edges.add(_BoundaryEdge(intersection, b));
        }
        intersections.add(_BoundaryPoint.fromLatLng(intersection));
      } else {
        continue;
      }

      if (a.longitude == cutLongitude) {
        intersections.add(_BoundaryPoint.fromLatLng(a));
      }
      if (b.longitude == cutLongitude) {
        intersections.add(_BoundaryPoint.fromLatLng(b));
      }
    }

    final uniqueIntersections = _uniqueBoundaryPoints(intersections);
    uniqueIntersections.sort((a, b) {
      final latitudeComparison = a.latitude.compareTo(b.latitude);
      return latitudeComparison != 0
          ? latitudeComparison
          : a.longitude.compareTo(b.longitude);
    });

    for (var i = 0; i + 1 < uniqueIntersections.length; i++) {
      final a = uniqueIntersections[i];
      final b = uniqueIntersections[i + 1];
      final midpoint = LatLng((a.latitude + b.latitude) / 2, cutLongitude);
      if (_pointInRing(midpoint, vertices)) {
        edges.add(_BoundaryEdge(a.toLatLng(), b.toLatLng()));
      }
    }

    return _traceBoundaryLoops(edges);
  }

  static bool _isRetainedLongitude(
    double longitude,
    double cutLongitude,
    CoverageDirection direction,
  ) {
    return direction == CoverageDirection.eastToWest
        ? longitude >= cutLongitude
        : longitude <= cutLongitude;
  }

  static LatLng _intersectionAtCut(LatLng a, LatLng b, double cutLongitude) {
    final longitudeDelta = b.longitude - a.longitude;
    if (longitudeDelta == 0) {
      throw ArgumentError('Cannot intersect a vertical edge at the cut');
    }
    final ratio = (cutLongitude - a.longitude) / longitudeDelta;
    return LatLng(a.latitude + (b.latitude - a.latitude) * ratio, cutLongitude);
  }

  static List<_BoundaryPoint> _uniqueBoundaryPoints(
    List<_BoundaryPoint> points,
  ) {
    final byKey = <String, _BoundaryPoint>{};
    for (final point in points) {
      byKey.putIfAbsent(point.key, () => point);
    }
    return byKey.values.toList(growable: false);
  }

  static List<List<LatLng>> _traceBoundaryLoops(List<_BoundaryEdge> edges) {
    if (edges.isEmpty) return const [];

    final adjacency = <String, List<int>>{};
    for (var i = 0; i < edges.length; i++) {
      final edge = edges[i];
      final aKey = _BoundaryPoint.fromLatLng(edge.a).key;
      final bKey = _BoundaryPoint.fromLatLng(edge.b).key;
      adjacency.putIfAbsent(aKey, () => []).add(i);
      adjacency.putIfAbsent(bKey, () => []).add(i);
    }

    final used = <int>{};
    final loops = <List<LatLng>>[];
    for (
      var startEdgeIndex = 0;
      startEdgeIndex < edges.length;
      startEdgeIndex++
    ) {
      if (used.contains(startEdgeIndex)) continue;

      final startEdge = edges[startEdgeIndex];
      final start = _BoundaryPoint.fromLatLng(startEdge.a);
      var current = _BoundaryPoint.fromLatLng(startEdge.b);
      final ring = <LatLng>[start.toLatLng(), current.toLatLng()];
      used.add(startEdgeIndex);
      var previousEdgeIndex = startEdgeIndex;

      while (true) {
        final candidates = adjacency[current.key] ?? const <int>[];
        int? nextEdgeIndex;
        for (final candidate in candidates) {
          if (!used.contains(candidate)) {
            nextEdgeIndex = candidate;
            break;
          }
        }

        if (nextEdgeIndex == null) break;
        final nextEdge = edges[nextEdgeIndex];
        used.add(nextEdgeIndex);
        final nextPoint = _BoundaryPoint.fromLatLng(
          _BoundaryPoint.fromLatLng(nextEdge.a).key == current.key
              ? nextEdge.b
              : nextEdge.a,
        );
        ring.add(nextPoint.toLatLng());
        current = nextPoint;
        previousEdgeIndex = nextEdgeIndex;

        if (current.key == start.key) break;
        if (ring.length > edges.length + 1) break;
      }

      if (ring.length >= 4 &&
          ring.first.latitude == ring.last.latitude &&
          ring.first.longitude == ring.last.longitude) {
        ring.removeLast();
      }

      if (ring.length >= 3 &&
          _ringSignedArea(ring).abs() > 1e-15 &&
          _ringIsClosedLoop(ring, edges, previousEdgeIndex)) {
        loops.add(List.unmodifiable(ring));
      }
    }

    return List.unmodifiable(loops);
  }

  static bool _ringIsClosedLoop(
    List<LatLng> ring,
    List<_BoundaryEdge> edges,
    int finalEdgeIndex,
  ) {
    if (ring.length < 3) return false;
    final start = _BoundaryPoint.fromLatLng(ring.first);
    final end = _BoundaryPoint.fromLatLng(ring.last);
    final finalEdge = edges[finalEdgeIndex];
    final aKey = _BoundaryPoint.fromLatLng(finalEdge.a).key;
    final bKey = _BoundaryPoint.fromLatLng(finalEdge.b).key;
    return (aKey == start.key || bKey == start.key) &&
        (aKey == end.key || bKey == end.key);
  }

  static List<LatLng> _withoutClosingPoint(List<LatLng> ring) {
    if (ring.length < 2) return List<LatLng>.from(ring);
    final result = List<LatLng>.from(ring);
    if (result.first.latitude == result.last.latitude &&
        result.first.longitude == result.last.longitude) {
      result.removeLast();
    }
    return result;
  }

  static bool _pointInRing(LatLng point, List<LatLng> ring) {
    var inside = false;
    for (var i = 0, j = ring.length - 1; i < ring.length; j = i++) {
      final a = ring[i];
      final b = ring[j];
      if ((a.latitude > point.latitude) != (b.latitude > point.latitude) &&
          point.longitude <
              (b.longitude - a.longitude) *
                      (point.latitude - a.latitude) /
                      (b.latitude - a.latitude) +
                  a.longitude) {
        inside = !inside;
      }
    }
    return inside;
  }

  static double _ringSignedArea(List<LatLng> ring) {
    var area = 0.0;
    for (var i = 0; i < ring.length; i++) {
      final a = ring[i];
      final b = ring[(i + 1) % ring.length];
      area += a.longitude * b.latitude - b.longitude * a.latitude;
    }
    return area / 2;
  }

  static double _ringAreaSquareMeters(List<LatLng> ring) {
    if (ring.length < 3) return 0;
    final meanLatitude =
        ring.fold<double>(0, (sum, point) => sum + point.latitude) /
        ring.length;
    const latitudeScale = 110540;
    final longitudeScale = 111320 * math.cos(meanLatitude * math.pi / 180);
    final projected = ring
        .map(
          (point) => _ProjectedPoint(
            point.longitude * longitudeScale,
            point.latitude * latitudeScale,
          ),
        )
        .toList(growable: false);

    var area = 0.0;
    for (var i = 0; i < projected.length; i++) {
      final a = projected[i];
      final b = projected[(i + 1) % projected.length];
      area += a.x * b.y - b.x * a.y;
    }
    return area.abs() / 2;
  }

  static void _validateParts(List<PolygonPart> parts) {
    if (parts.isEmpty) {
      throw ArgumentError('Plot geometry must contain at least one polygon');
    }
    for (final part in parts) {
      _validateRing(part.outerRing, 'outer ring');
      for (final hole in part.holes) {
        _validateRing(hole, 'hole ring');
      }
    }
  }

  static void _validateRing(List<LatLng> ring, String label) {
    if (ring.length < 3) {
      throw ArgumentError('Plot $label must contain at least 3 points');
    }
    for (final point in ring) {
      if (!point.latitude.isFinite || !point.longitude.isFinite) {
        throw ArgumentError('Plot $label contains an invalid coordinate');
      }
    }
  }
}

double _areaInHectaresInBackground(List<List<List<List<double>>>> geometry) {
  final parts = [
    for (final part in geometry)
      PolygonPart(
        outerRing: [for (final point in part.first) LatLng(point[0], point[1])],
        holes: [
          for (final hole in part.skip(1))
            [for (final point in hole) LatLng(point[0], point[1])],
        ],
      ),
  ];
  return PlotCoverageGeometry.areaInHectares(parts);
}

List<List<List<List<double>>>> _clipCoverageInBackground(
  ({
    List<List<List<List<double>>>> geometry,
    double requestedHectares,
    String direction,
  })
  input,
) {
  final parts = [
    for (final part in input.geometry)
      PolygonPart(
        outerRing: [for (final point in part.first) LatLng(point[0], point[1])],
        holes: [
          for (final hole in part.skip(1))
            [for (final point in hole) LatLng(point[0], point[1])],
        ],
      ),
  ];
  final clipped = PlotCoverageGeometry.clipToCoverage(
    parts: parts,
    requestedHectares: input.requestedHectares,
    direction: CoverageDirection.fromName(input.direction),
  );
  return [
    for (final part in clipped)
      [
        [
          for (final point in part.outerRing) [point.latitude, point.longitude],
        ],
        ...part.holes.map(
          (hole) => [
            for (final point in hole) [point.latitude, point.longitude],
          ],
        ),
      ],
  ];
}

class _BoundaryEdge {
  final LatLng a;
  final LatLng b;

  const _BoundaryEdge(this.a, this.b);

  String get aKey => _BoundaryPoint.fromLatLng(a).key;
  String get bKey => _BoundaryPoint.fromLatLng(b).key;
}

class _BoundaryPoint {
  final double latitude;
  final double longitude;

  const _BoundaryPoint(this.latitude, this.longitude);

  factory _BoundaryPoint.fromLatLng(LatLng point) =>
      _BoundaryPoint(point.latitude, point.longitude);

  String get key =>
      '${latitude.toStringAsFixed(12)},${longitude.toStringAsFixed(12)}';

  LatLng toLatLng() => LatLng(latitude, longitude);
}

class _ProjectedPoint {
  final double x;
  final double y;

  const _ProjectedPoint(this.x, this.y);
}
