import 'package:flutter_test/flutter_test.dart';
import 'package:fruit_collection/mapspace/multiscale_geometry_cache.dart';

void main() {
  group('PlotLodTier', () {
    test('defines ten tiers with gradually changing pixel thresholds', () {
      expect(PlotLodTier.values, hasLength(10));
      expect(
        PlotLodTier.values.map((tier) => tier.minPixels),
        [2.0, 2.5, 2.75, 3.0, 3.25, 3.5, 3.75, 4.0, 0.0, 0.0],
      );
    });

    test('selects a tier at each zoom boundary', () {
      expect(PlotLodTier.forZoom(10.49), PlotLodTier.overview);
      expect(PlotLodTier.forZoom(10.5), PlotLodTier.low);
      expect(PlotLodTier.forZoom(11.0), PlotLodTier.lowMedium);
      expect(PlotLodTier.forZoom(11.5), PlotLodTier.medium);
      expect(PlotLodTier.forZoom(12.0), PlotLodTier.mediumHigh);
      expect(PlotLodTier.forZoom(12.5), PlotLodTier.high);
      expect(PlotLodTier.forZoom(13.0), PlotLodTier.highMedium);
      expect(PlotLodTier.forZoom(13.5), PlotLodTier.highDetail);
      expect(PlotLodTier.forZoom(14.0), PlotLodTier.nearFull);
      expect(PlotLodTier.forZoom(15.89), PlotLodTier.nearFull);
      expect(PlotLodTier.forZoom(15.9), PlotLodTier.full);
    });

    test('enables labels only in the full tier', () {
      expect(
        PlotLodTier.values.where((tier) => tier.labelsEnabled),
        [PlotLodTier.full],
      );
    });
  });
}
