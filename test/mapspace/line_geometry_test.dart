import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_map/flutter_map.dart' as fmap;
import 'package:fruit_collection/map_canvas.dart' as canvas;
import 'package:fruit_collection/mapspace/coordinate_transform.dart';
import 'package:fruit_collection/mapspace/layer_stack.dart';
import 'package:fruit_collection/mapspace/map_renderer.dart';
import 'package:fruit_collection/mapspace/map_settings.dart';
import 'package:fruit_collection/mapspace/render_context.dart';
import 'package:flutter/services.dart';
import 'package:latlong2/latlong.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('GeoJSON road line rendering', () {
    test('renders 2-point, 3-point, and long LineStrings in source order', () {
      final twoPoint = [
        [0.1, 1.1],
        [0.2, 1.2],
      ];
      final threePoint = [
        [0.3, 1.3],
        [0.4, 1.4],
        [0.5, 1.5],
      ];
      final longLine = [
        [0.6, 1.6],
        [0.7, 1.7],
        [0.8, 1.9],
        [0.9, 1.8],
        [1.0, 2.0],
      ];
      final layer = _roadLayer([
        _feature('two', 'LineString', twoPoint),
        _feature('three', 'LineString', threePoint),
        _feature('long', 'LineString', longLine),
      ]);

      final lines = _renderLines(layer);

      expect(lines, hasLength(3));
      expect(lines[0].points, _latLngs(twoPoint));
      expect(lines[1].points, [
        _latLngs(threePoint).first,
        _latLngs(threePoint).last,
      ]);
      expect(lines[2].points, _latLngs(longLine));
      expect(
        layer.features.every((feature) => !feature.geometry.isEmpty),
        isTrue,
      );
    });

    test(
      'renders every valid MultiLineString part, including 2-point parts',
      () {
        final firstPart = [
          [0.1, 1.1],
          [0.2, 1.2],
        ];
        final secondPart = [
          [0.3, 1.3],
          [0.4, 1.4],
          [0.5, 1.5],
        ];
        final thirdPart = [
          [0.6, 1.6],
          [0.7, 1.7],
        ];
        final layer = _roadLayer([
          _feature('multi', 'MultiLineString', [
            firstPart,
            [
              [0.25, 1.25],
            ],
            secondPart,
            [],
            thirdPart,
          ]),
        ]);

        final lines = _renderLines(layer);

        expect(layer.features.single.geometry.parts, hasLength(3));
        expect(lines, hasLength(3));
        expect(lines[0].points, _latLngs(firstPart));
        expect(lines[1].points, [
          _latLngs(secondPart).first,
          _latLngs(secondPart).last,
        ]);
        expect(lines[2].points, _latLngs(thirdPart));
      },
    );

    test('rejects empty and 1-point line geometry', () {
      final layer = _roadLayer([
        _feature('empty', 'LineString', []),
        _feature('one', 'LineString', [
          [0.1, 1.1],
        ]),
        _feature('empty-multi', 'MultiLineString', [[], []]),
      ]);

      expect(layer.features, isEmpty);
      expect(_renderLines(layer), isEmpty);
      expect(
        const FeatureGeometry(
          type: FeatureGeometryType.line,
          parts: [
            PolygonPart(outerRing: [LatLng(1.1, 0.1)]),
          ],
        ).isEmpty,
        isTrue,
      );
    });

    test('treats near-edge road bounds as visible to the viewport', () {
      const viewport = MapExtent(xmin: 0.0, ymin: 0.0, xmax: 1.0, ymax: 1.0);
      const roadBounds = MapExtent(
        xmin: 1.0000000005,
        ymin: 0.25,
        xmax: 1.5000000005,
        ymax: 0.75,
      );

      expect(viewport.intersects(roadBounds), isTrue);
      expect(roadBounds.intersects(viewport), isTrue);
      expect(
        viewport.intersects(
          const MapExtent(xmin: 1.005, ymin: 0.25, xmax: 1.500, ymax: 0.75),
          marginFraction: 0.01,
        ),
        isTrue,
      );
    });

    test('removes only near-collinear vertices and preserves bends', () {
      final layer = _roadLayer([
        _feature('straight', 'LineString', [
          [0.0, 0.0],
          [1.0, 1.0],
          [2.0, 2.0],
          [3.0, 3.0],
        ]),
        _feature('bend', 'LineString', [
          [0.0, 0.0],
          [1.0, 1.0],
          [2.0, 0.0],
          [3.0, 1.0],
        ]),
      ]);

      final lines = _renderLines(layer);

      expect(lines[0].points, hasLength(2));
      expect(lines[1].points, hasLength(4));
    });

    test(
      'simplifies near-straight display runs by zoom without changing source or hit-test geometry',
      () {
        final straightRun = [
          [0.0, 0.0],
          [1.0, 0.0005],
          [2.0, 0.0],
          [3.0, 0.0005],
          [4.0, 0.0],
        ];
        final curve = [
          [0.0, 0.0],
          [1.0, 1.0],
          [2.0, 0.0],
          [3.0, 1.0],
        ];
        final layer = canvas.buildVectorLayerFromGeoJson(
          id: 'roads-render-detail-test',
          name: 'Roads',
          zIndex: 5,
          style: const LayerStyle(strokeDashArray: [12.0, 8.0]),
          featureCollection: {
            'type': 'FeatureCollection',
            'features': [
              _feature('straight-run', 'LineString', straightRun),
              _feature('curve', 'LineString', curve),
            ],
          },
        );
        final renderer = MapRenderer();

        final overviewContext = _contextFor(layer, zoom: 11.5);
        final overviewLines = renderer.buildPolylines(overviewContext);
        final lineRefs = renderer.buildLineRefs(overviewContext);

        expect(overviewLines[0].points, [
          _latLngs(straightRun).first,
          _latLngs(straightRun).last,
        ]);
        expect(overviewLines[1].points, _latLngs(curve));
        expect(overviewLines.first.pattern, const fmap.StrokePattern.solid());
        expect(
          layer.features.first.geometry.parts.single.outerRing,
          _latLngs(straightRun),
        );
        expect(lineRefs.first.segments.single, _latLngs(straightRun));
        expect(lineRefs.last.segments.single, _latLngs(curve));

        final detailLines = renderer.buildPolylines(
          _contextFor(layer, zoom: 16),
        );
        expect(detailLines[0].points, _latLngs(straightRun));
        expect(detailLines[1].points, _latLngs(curve));
        expect(detailLines.first.pattern.segments, [12.0, 8.0]);
      },
    );

    test('reuses cached road geometry when the viewport changes', () {
      final layer = _roadLayer([
        _feature('west', 'LineString', [
          [-10.0, 0.0],
          [-9.0, 0.0],
        ]),
        _feature('inside', 'LineString', [
          [0.1, 0.1],
          [0.2, 0.2],
        ]),
      ]);
      final renderer = MapRenderer();

      expect(renderer.buildPolylines(_contextFor(layer)), hasLength(2));
      expect(
        renderer.buildPolylines(
          _contextFor(
            layer,
            extent: const MapExtent(xmin: 0, ymin: 0, xmax: 1, ymax: 1),
          ),
        ),
        hasLength(2),
      );
    });

    test('renders every valid line part in the roads GeoJSON asset', () async {
      final featureCollection =
          jsonDecode(await rootBundle.loadString('kwae_roads.geojson'))
              as Map<String, dynamic>;
      final sourceFeatures = featureCollection['features'] as List<dynamic>;
      final expectedLineParts = sourceFeatures.fold<int>(0, (count, raw) {
        final feature = raw as Map<String, dynamic>;
        final geometry = feature['geometry'] as Map<String, dynamic>;
        final coordinates = geometry['coordinates'] as List<dynamic>;
        if (geometry['type'] == 'LineString') {
          return count + (coordinates.length >= 2 ? 1 : 0);
        }
        if (geometry['type'] == 'MultiLineString') {
          return count +
              coordinates
                  .whereType<List<dynamic>>()
                  .where((part) => part.length >= 2)
                  .length;
        }
        return count;
      });
      final roads = canvas.buildVectorLayerFromGeoJson(
        id: 'source-roads-test',
        name: 'Source Roads',
        zIndex: 5,
        featureCollection: featureCollection,
      );

      final renderedLines = _renderLines(roads);
      final lineRefs = MapRenderer().buildLineRefs(_contextFor(roads));

      expect(expectedLineParts, 1837);
      expect(renderedLines, hasLength(expectedLineParts));
      expect(lineRefs, hasLength(sourceFeatures.length));
      expect(
        lineRefs.fold<int>(0, (count, ref) => count + ref.segments.length),
        expectedLineParts,
      );
    });
  });

  group('polygon geometry validation and rendering', () {
    test(
      'keeps the 3-point polygon minimum and renders Polygon/MultiPolygon',
      () {
        final triangle = [
          [0.1, 1.1],
          [0.2, 1.1],
          [0.2, 1.2],
        ];
        final polygonRing = [
          [0.3, 1.3],
          [0.4, 1.3],
          [0.4, 1.4],
          [0.3, 1.4],
          [0.3, 1.3],
        ];
        final multiRingOne = [
          [0.5, 1.5],
          [0.6, 1.5],
          [0.6, 1.6],
          [0.5, 1.6],
          [0.5, 1.5],
        ];
        final multiRingTwo = [
          [0.7, 1.7],
          [0.8, 1.7],
          [0.8, 1.8],
          [0.7, 1.8],
          [0.7, 1.7],
        ];
        final layer = canvas.buildVectorLayerFromGeoJson(
          id: 'plots-test',
          name: 'Plots',
          zIndex: 10,
          featureCollection: {
            'type': 'FeatureCollection',
            'features': [
              _feature('triangle', 'Polygon', [triangle]),
              _feature('polygon', 'Polygon', [polygonRing]),
              _feature('multi', 'MultiPolygon', [
                [multiRingOne],
                [multiRingTwo],
              ]),
            ],
          },
        );
        const twoPointPolygon = FeatureGeometry(
          type: FeatureGeometryType.polygon,
          parts: [
            PolygonPart(outerRing: [LatLng(1.1, 0.1), LatLng(1.2, 0.2)]),
          ],
        );

        final polygons = _renderPolygons(layer);

        expect(twoPointPolygon.isEmpty, isTrue);
        expect(layer.features, hasLength(3));
        expect(polygons, hasLength(4));
        expect(polygons[0].points, _latLngs(triangle));
        expect(polygons[1].points, _latLngs(polygonRing));
        expect(polygons[2].points, _latLngs(multiRingOne));
        expect(polygons[3].points, _latLngs(multiRingTwo));
      },
    );

    test('removes polygon collinear points without changing corners', () {
      final layer = canvas.buildVectorLayerFromGeoJson(
        id: 'plot-collinear-test',
        name: 'Plots',
        zIndex: 10,
        featureCollection: {
          'type': 'FeatureCollection',
          'features': [
            _feature('straight-edge', 'Polygon', [
              [
                [0.0, 0.0],
                [1.0, 0.0],
                [2.0, 0.0],
                [2.0, 1.0],
                [0.0, 1.0],
                [0.0, 0.0],
              ],
            ]),
          ],
        },
      );

      final polygons = _renderPolygons(layer);

      expect(polygons, hasLength(1));
      expect(polygons.single.points, hasLength(5));
      expect(polygons.single.points.map((point) => point.longitude), [
        0.0,
        2.0,
        2.0,
        0.0,
        0.0,
      ]);
      expect(polygons.single.points.map((point) => point.latitude), [
        0.0,
        0.0,
        1.0,
        1.0,
        0.0,
      ]);
    });

    test('reuses cached plot geometry when the viewport changes', () {
      final layer = canvas.buildVectorLayerFromGeoJson(
        id: 'plots-cache-test',
        name: 'Plots',
        zIndex: 10,
        featureCollection: {
          'type': 'FeatureCollection',
          'features': [
            _feature('west', 'Polygon', [
              [
                [-10.0, 0.0],
                [-9.0, 0.0],
                [-9.0, 1.0],
                [-10.0, 0.0],
              ],
            ]),
            _feature('inside', 'Polygon', [
              [
                [0.1, 0.1],
                [0.2, 0.1],
                [0.2, 0.2],
                [0.1, 0.1],
              ],
            ]),
          ],
        },
      );
      final renderer = MapRenderer();

      expect(renderer.buildPolygons(_contextFor(layer)), hasLength(2));
      expect(
        renderer.buildPolygons(
          _contextFor(
            layer,
            extent: const MapExtent(xmin: 0, ymin: 0, xmax: 1, ymax: 1),
          ),
        ),
        hasLength(2),
      );
    });
  });
}

Map<String, dynamic> _feature(
  String id,
  String geometryType,
  List<dynamic> coordinates,
) => {
  'type': 'Feature',
  'properties': {'roadid': id, 'name': id},
  'geometry': {'type': geometryType, 'coordinates': coordinates},
};

VectorMapLayer _roadLayer(List<Map<String, dynamic>> features) =>
    canvas.buildVectorLayerFromGeoJson(
      id: 'roads-test',
      name: 'Roads',
      zIndex: 5,
      featureCollection: {'type': 'FeatureCollection', 'features': features},
    );

List<LatLng> _latLngs(List<dynamic> coordinates) => coordinates
    .map(
      (point) =>
          LatLng((point[1] as num).toDouble(), (point[0] as num).toDouble()),
    )
    .toList(growable: false);

RenderContext _contextFor(
  VectorMapLayer layer, {
  MapExtent extent = const MapExtent(xmin: -20, ymin: -20, xmax: 20, ymax: 20),
  double? zoom,
}) {
  final layerStack = LayerStack()..addLayer(layer);
  final settings = MapSettings(
    extent: zoom == null ? extent : _extentForZoom(zoom),
    outputSize: const Size(400, 300),
  );
  return RenderContext.create(
    settings: settings,
    layerStack: layerStack,
    transform: CoordinateTransform(),
  )!;
}

MapExtent _extentForZoom(double zoom) {
  const circumference = 2 * math.pi * 6378137.0;
  final metersPerPixel = circumference / (256 * math.pow(2, zoom));
  final width = metersPerPixel * 400;
  return MapExtent(xmin: -width / 2, ymin: -1, xmax: width / 2, ymax: 1);
}

List<fmap.Polyline> _renderLines(VectorMapLayer layer) =>
    MapRenderer().buildPolylines(_contextFor(layer));

List<fmap.Polygon> _renderPolygons(VectorMapLayer layer) =>
    MapRenderer().buildPolygons(_contextFor(layer));
