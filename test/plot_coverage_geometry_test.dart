import 'package:flutter_test/flutter_test.dart';
import 'package:fruit_collection/mapspace/layer_stack.dart';
import 'package:fruit_collection/plot_coverage_geometry.dart';
import 'package:latlong2/latlong.dart';

void main() {
  group('PlotCoverageGeometry', () {
    test('calculates geographic polygon area in hectares', () {
      final rectangle = _rectangle(west: 0, south: 0, east: 0.01, north: 0.01);

      expect(
        PlotCoverageGeometry.areaInHectares([rectangle]),
        closeTo(123.05, 0.1),
      );
    });

    test('partial coverage produces approximately the requested area', () {
      final rectangle = _rectangle(west: 0, south: 0, east: 0.04, north: 0.04);
      final fullArea = PlotCoverageGeometry.areaInHectares([rectangle]);

      final clipped = PlotCoverageGeometry.clipToCoverage(
        parts: [rectangle],
        requestedHectares: fullArea * 0.35,
        direction: CoverageDirection.eastToWest,
      );

      expect(
        PlotCoverageGeometry.areaInHectares(clipped),
        closeTo(fullArea * 0.35, 0.001),
      );
    });

    test('background clipping preserves the requested area', () async {
      final rectangle = _rectangle(west: 0, south: 0, east: 0.04, north: 0.04);
      final fullArea = PlotCoverageGeometry.areaInHectares([rectangle]);

      final clipped = await PlotCoverageGeometry.clipToCoverageInBackground(
        parts: [rectangle],
        requestedHectares: fullArea * 0.3,
        direction: CoverageDirection.westToEast,
      );

      expect(
        PlotCoverageGeometry.areaInHectares(clipped),
        closeTo(fullArea * 0.3, 0.002),
      );
    });

    test('clips MultiPolygon plots across independent parts', () {
      final first = _rectangle(west: 0, south: 0, east: 0.02, north: 0.02);
      final second = _rectangle(west: 0.03, south: 0, east: 0.05, north: 0.02);
      final parts = [first, second];
      final fullArea = PlotCoverageGeometry.areaInHectares(parts);

      final clipped = PlotCoverageGeometry.clipToCoverage(
        parts: parts,
        requestedHectares: fullArea * 0.5,
        direction: CoverageDirection.eastToWest,
      );

      expect(clipped, isNotEmpty);
      expect(
        PlotCoverageGeometry.areaInHectares(clipped),
        closeTo(fullArea * 0.5, 0.002),
      );
    });

    test('east-to-west and west-to-east fill opposite sides', () {
      final rectangle = _rectangle(west: 0, south: 0, east: 0.04, north: 0.04);
      final east = PlotCoverageGeometry.clipToCoverage(
        parts: [rectangle],
        requestedHectares: 10,
        direction: CoverageDirection.eastToWest,
      );
      final west = PlotCoverageGeometry.clipToCoverage(
        parts: [rectangle],
        requestedHectares: 10,
        direction: CoverageDirection.westToEast,
      );

      final eastBounds = _bounds(east);
      final westBounds = _bounds(west);
      expect(eastBounds.minLongitude, greaterThan(westBounds.minLongitude));
      expect(westBounds.maxLongitude, lessThan(eastBounds.maxLongitude));
    });

    test('polygon holes remain excluded from clipped area', () {
      final outer = _rectangle(west: 0, south: 0, east: 0.04, north: 0.04);
      final hole = _rectangle(
        west: 0.015,
        south: 0.015,
        east: 0.025,
        north: 0.025,
      );
      final polygon = PolygonPart(
        outerRing: outer.outerRing,
        holes: [hole.outerRing],
      );
      final fullArea = PlotCoverageGeometry.areaInHectares([polygon]);

      final clipped = PlotCoverageGeometry.clipToCoverage(
        parts: [polygon],
        requestedHectares: fullArea * 0.5,
        direction: CoverageDirection.eastToWest,
      );

      expect(clipped.single.holes, isNotEmpty);
      expect(
        PlotCoverageGeometry.areaInHectares(clipped),
        closeTo(fullArea * 0.5, 0.002),
      );
    });

    test('concave polygons clip correctly', () {
      const concave = PolygonPart(
        outerRing: [
          LatLng(0, 0),
          LatLng(0, 0.04),
          LatLng(0.02, 0.04),
          LatLng(0.02, 0.02),
          LatLng(0.04, 0.02),
          LatLng(0.04, 0),
          LatLng(0, 0),
        ],
      );
      final fullArea = PlotCoverageGeometry.areaInHectares([concave]);

      final clipped = PlotCoverageGeometry.clipToCoverage(
        parts: [concave],
        requestedHectares: fullArea * 0.4,
        direction: CoverageDirection.westToEast,
      );

      expect(clipped, isNotEmpty);
      expect(
        PlotCoverageGeometry.areaInHectares(clipped),
        closeTo(fullArea * 0.4, 0.002),
      );
    });

    test('completed coverage uses the full polygon', () {
      final rectangle = _rectangle(west: 0, south: 0, east: 0.04, north: 0.04);
      final fullArea = PlotCoverageGeometry.areaInHectares([rectangle]);

      final clipped = PlotCoverageGeometry.clipToCoverage(
        parts: [rectangle],
        requestedHectares: fullArea * 2,
        direction: CoverageDirection.eastToWest,
      );

      expect(clipped, hasLength(1));
      expect(clipped.single, same(rectangle));
      expect(
        PlotCoverageGeometry.areaInHectares(clipped),
        closeTo(fullArea, 0.0001),
      );
    });

    test('coverage cannot exceed plot area', () {
      final rectangle = _rectangle(west: 0, south: 0, east: 0.04, north: 0.04);
      final fullArea = PlotCoverageGeometry.areaInHectares([rectangle]);

      final clipped = PlotCoverageGeometry.clipToCoverage(
        parts: [rectangle],
        requestedHectares: fullArea * 10,
        direction: CoverageDirection.westToEast,
      );

      expect(
        PlotCoverageGeometry.areaInHectares(clipped),
        closeTo(fullArea, 0.0001),
      );
    });

    test('zero and invalid coverage return no geometry', () {
      final rectangle = _rectangle(west: 0, south: 0, east: 0.04, north: 0.04);

      expect(
        PlotCoverageGeometry.clipToCoverage(
          parts: [rectangle],
          requestedHectares: 0,
          direction: CoverageDirection.eastToWest,
        ),
        isEmpty,
      );
      expect(
        PlotCoverageGeometry.clipToCoverage(
          parts: [rectangle],
          requestedHectares: double.nan,
          direction: CoverageDirection.eastToWest,
        ),
        isEmpty,
      );
    });
  });
}

PolygonPart _rectangle({
  required double west,
  required double south,
  required double east,
  required double north,
}) {
  return PolygonPart(
    outerRing: [
      LatLng(south, west),
      LatLng(north, west),
      LatLng(north, east),
      LatLng(south, east),
      LatLng(south, west),
    ],
  );
}

_Bounds _bounds(List<PolygonPart> parts) {
  var minLongitude = double.infinity;
  var maxLongitude = -double.infinity;
  for (final part in parts) {
    for (final point in part.outerRing) {
      minLongitude = point.longitude < minLongitude
          ? point.longitude
          : minLongitude;
      maxLongitude = point.longitude > maxLongitude
          ? point.longitude
          : maxLongitude;
    }
  }
  return _Bounds(minLongitude, maxLongitude);
}

class _Bounds {
  final double minLongitude;
  final double maxLongitude;

  const _Bounds(this.minLongitude, this.maxLongitude);
}
