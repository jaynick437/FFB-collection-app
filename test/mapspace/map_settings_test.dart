import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:fruit_collection/mapspace/map_settings.dart';

void main() {
  group('MapExtent.widthMeters', () {
    test('measures the ground width at the extent center latitude', () {
      const extent = MapExtent(xmin: 10, ymin: 59.99, xmax: 10.02, ymax: 60.01);

      final expected = 6371008.8 * math.cos(math.pi / 3) * 0.02 * math.pi / 180;

      expect(extent.widthMeters, closeTo(expected, 0.001));
    });

    test('handles longitude extents that wrap around the dateline', () {
      const extent = MapExtent(
        xmin: -179.99,
        ymin: -0.01,
        xmax: 179.99,
        ymax: 0.01,
      );

      expect(extent.widthMeters, closeTo(2223.9, 0.1));
    });
  });
}
