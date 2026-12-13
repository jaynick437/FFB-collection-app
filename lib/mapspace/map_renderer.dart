// =============================================================================
// MAPSPACE — MAP RENDERER
// =============================================================================
//
// MapRenderer converts a RenderContext into the list of flutter_map layer
// widgets (PolygonLayer, PolylineLayer, MarkerLayer) that are passed to
// FlutterMap.children.
//
// Conceptually equivalent to QgsMapRendererParallelJob / QgsMapRenderer.
//
// Performance design:
//   • Polygon geometry is transformed and cached in a Map<layerId, List<fmap.Polygon>>.
//   • Polyline geometry is transformed and cached in a Map<layerId, List<fmap.Polyline>>.
//   • Both caches are invalidated ONLY when:
//       – a layer is added / removed / style-changed (LAYER_DIRTY)
//       – the destination CRS changes (CRS_DIRTY)
//       – the active LOD tier changes (LOD_DIRTY)
//   • Pan / zoom (EXTENT_DIRTY) does NOT invalidate either cache.
//     flutter_map handles the viewport repositioning of existing geometry.
//   • Dashed roads use a CustomPainter-based stroke via fmap.Polyline.
//     The dash pattern is stored in LayerStyle.strokeDashArray and applied
//     once per layer at cache-build time — no per-frame allocation.
//
// Buffer-halo separation (performance fix — Phase 3):
//   • buildPolylines()       → dashed/colored road lines only.  Always
//                              cacheable regardless of whether road-condition
//                              overrides are active.
//   • buildBufferPolylines() → solid wide-stroke buffer halos for poor/critical
//                              roads only.  Separate cache keyed on the content
//                              of the buffer-override map.
//
//   Previously both were emitted from one buildPolylines call that bypassed
//   the cache whenever any override map was non-empty.  Splitting them means:
//     – The main dashed layer (all 1 823 roads) can always be served from
//       _lineCache during a pan, even when road conditions exist.
//     – Only the small buffer layer (typically 0–50 halos) is rebuilt when a
//       road condition changes.
//
// Viewport pre-test for override path (performance fix — Phase 4):
//   • When featureColorOverrides is non-empty, the color cache is bypassed.
//   • Before calling transformRing() for each feature a geographic bounding-box
//     check skips features whose bounds do not intersect the current viewport.
//   • Same pre-test applied in buildBufferPolylines.
//
// Multiscale LOD (Phase 5):
//   • buildPolygons() accepts an optional [MultiScaleGeometryCache] and a
//     [PlotLodTier].  When the cache has a valid entry for the active tier the
//     renderer iterates only the pre-filtered feature list rather than all
//     features, substantially reducing the polygon count at low zoom.
//   • The LOD cache is keyed on (layerId, tier); a tier change forces a single
//     polygon rebuild after which the new tier's cache is served unchanged for
//     all subsequent pan frames.
//   • Hit-test refs (buildFeatureRefs) ALWAYS iterate the FULL feature list so
//     taps on plots that are culled from the render layer still resolve
//     correctly to the authoritative geometry.
//   • No vertex is ever removed or modified — only the set of features included
//     in the fmap.Polygon list changes.
//
// The label widget cache (canvas-rendered image widgets) is keyed on
// (text + fontSize + fontWeight + color) so style variants are stored
// independently and reused across frames.

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart' as fmap;
import 'package:latlong2/latlong.dart';

import 'layer_stack.dart';
import 'map_settings.dart';
import 'multiscale_geometry_cache.dart';
import 'render_context.dart';

// =============================================================================
// MapRenderer
// =============================================================================

class MapRenderer {
  // ── Polygon cache ─────────────────────────────────────────────────────────

  /// Maps layer id → pre-built fmap.Polygon list.
  /// Valid until the layer data, style, destination CRS, or active LOD tier
  /// changes.
  final Map<String, List<_CachedPolygon>> _polyCache = {};

  /// Maps layer id → source layer reference used to build the cache entry.
  /// Used to detect style/data changes without a full rebuild.
  final Map<String, VectorMapLayer> _polyCacheSource = {};

  /// For labelled layers, also track whether labels were visible when the
  /// cache was built. Polygon geometry does not depend on intermediate zooms.
  final Map<String, bool> _polyCacheLabelsVisible = {};

  /// The LOD tier that was active when each layer's polygon cache was built.
  /// A tier change forces a single rebuild; subsequent pan frames are cached.
  final Map<String, PlotLodTier> _polyCacheTier = {};

  // ── Polyline cache ────────────────────────────────────────────────────────

  /// Maps layer id → pre-built fmap.Polyline list (dashed/colored road lines).
  /// Never contains buffer halos — those live in _bufferLineCache.
  /// Invalidated under the same conditions as the polygon cache.
  final Map<String, List<_CachedPolyline>> _lineCache = {};

  /// Maps layer id → source layer reference for the polyline cache.
  final Map<String, VectorMapLayer> _lineCacheSource = {};

  // ── Buffer-halo polyline cache ────────────────────────────────────────────

  /// Maps layer id → pre-built solid-stroke buffer-halo Polyline list.
  /// Only populated for features with a buffer-color override (poor/critical).
  /// Cached separately so the main road layer stays in _lineCache even when
  /// road conditions are active.
  final Map<String, List<fmap.Polyline>> _bufferLineCache = {};

  /// Maps layer id → the buffer-override map used to build _bufferLineCache.
  /// Cache is valid while the map content is unchanged.
  final Map<String, Map<String, Color>?> _bufferLineCacheOverrides = {};

  // ── Hit-test ref caches ───────────────────────────────────────────────────

  /// Maps layer id → pre-built EngineFeatureRef list for polygon hit-testing.
  /// ALWAYS built from the FULL feature list, regardless of LOD tier.
  /// Tap resolution must work for every plot, including those culled from
  /// the render layer at low zoom.
  final Map<String, List<EngineFeatureRef>> _featureRefCache = {};
  final Map<String, VectorMapLayer> _featureRefCacheSource = {};

  /// Maps layer id → pre-built LineFeatureRef list for line hit-testing.
  /// Invalidated alongside the polyline cache under the same conditions.
  final Map<String, List<LineFeatureRef>> _lineRefCache = {};
  final Map<String, VectorMapLayer> _lineRefCacheSource = {};

  // ── Label widget cache ────────────────────────────────────────────────────
  // (removed — labels are now synchronous Flutter Text widgets, no PNG cache needed)

  // ── Cache invalidation ────────────────────────────────────────────────────

  /// Invalidate cached polygons for a specific layer.
  void invalidateLayer(String layerId) {
    _polyCache.remove(layerId);
    _polyCacheSource.remove(layerId);
    _polyCacheLabelsVisible.remove(layerId);
    _polyCacheTier.remove(layerId);
    _lineCache.remove(layerId);
    _lineCacheSource.remove(layerId);
    _bufferLineCache.remove(layerId);
    _bufferLineCacheOverrides.remove(layerId);
    _featureRefCache.remove(layerId);
    _featureRefCacheSource.remove(layerId);
    _lineRefCache.remove(layerId);
    _lineRefCacheSource.remove(layerId);
  }

  /// Invalidate all polygon caches (e.g. on CRS change).
  void invalidateAll() {
    _polyCache.clear();
    _polyCacheSource.clear();
    _polyCacheLabelsVisible.clear();
    _polyCacheTier.clear();
    _lineCache.clear();
    _lineCacheSource.clear();
    _bufferLineCache.clear();
    _bufferLineCacheOverrides.clear();
    _featureRefCache.clear();
    _featureRefCacheSource.clear();
    _lineRefCache.clear();
    _lineRefCacheSource.clear();
  }

  // ── Polygon rendering ─────────────────────────────────────────────────────

  /// Whether camera-driven polygon rebuilding can change visible output.
  ///
  /// Returns true when any of these have changed:
  ///   • layer identity (new data/style)
  ///   • label visibility (zoom crossing minimumZoom threshold)
  ///   • active LOD tier (zoom crossing a tier boundary)
  ///   • LOD cache has become available for a tier that previously fell back
  ///     to full resolution (onCacheReady triggers a rebuild via canvas)
  bool needsPolygonRebuild(RenderContext ctx, {PlotLodTier? activeTier}) {
    for (final layer in ctx.visibleLayers) {
      if (layer is! VectorMapLayer ||
          layer.geometryType != FeatureGeometryType.polygon) {
        continue;
      }

      final cached = _polyCache[layer.id];
      final cachedSource = _polyCacheSource[layer.id];
      if (cached == null || !identical(cachedSource, layer)) return true;

      if (layer.labelConfig.field != null) {
        final labelsVisible = ctx.zoom >= layer.labelConfig.minimumZoom &&
            (layer.labelConfig.maximumZoom == null ||
                ctx.zoom <= layer.labelConfig.maximumZoom!);
        if (_polyCacheLabelsVisible[layer.id] != labelsVisible) return true;
      }

      // LOD tier change forces a rebuild.
      if (activeTier != null && _polyCacheTier[layer.id] != activeTier) {
        return true;
      }
    }
    return false;
  }

  /// Build the list of fmap.Polygon objects for all visible vector layers.
  ///
  /// When a [lodCache] and [activeTier] are supplied the renderer uses the
  /// pre-filtered feature list from the cache for each polygon layer.  If the
  /// cache is not yet ready for a layer the full feature list is used as a
  /// fallback so no plot ever disappears during background cache generation.
  ///
  /// Geometry is transformed from source CRS → render CRS (EPSG:4326) using
  /// CoordinateTransform — never manually.
  List<fmap.Polygon> buildPolygons(
    RenderContext ctx, {
    MultiScaleGeometryCache? lodCache,
    PlotLodTier activeTier = PlotLodTier.full,
  }) {
    final result = <fmap.Polygon>[];

    for (final layer in ctx.visibleLayers) {
      if (layer is! VectorMapLayer) continue;
      if (layer.geometryType != FeatureGeometryType.polygon) continue;

      final hasLabels = layer.labelConfig.field != null;
      final labelsVisible = ctx.zoom >= layer.labelConfig.minimumZoom &&
          (layer.labelConfig.maximumZoom == null ||
              ctx.zoom <= layer.labelConfig.maximumZoom!);
      final cached = _polyCache[layer.id];
      final cachedSource = _polyCacheSource[layer.id];
      final cachedLabelsVisible = _polyCacheLabelsVisible[layer.id];
      final cachedTier = _polyCacheTier[layer.id];

      // Cache is valid when:
      //  • the layer object hasn't changed (same data/style), AND
      //  • for labelled layers: label visibility is unchanged, AND
      //  • the active LOD tier is unchanged.
      final cacheValid = cached != null &&
          cachedSource != null &&
          identical(cachedSource, layer) &&
          (!hasLabels || cachedLabelsVisible == labelsVisible) &&
          cachedTier == activeTier;

      if (cacheValid) {
        result.addAll(_visiblePolygons(cached, ctx.extent));
        continue;
      }

      final built = _buildLayerPolygons(
        layer,
        ctx,
        lodCache: lodCache,
        activeTier: activeTier,
      );
      _polyCache[layer.id] = built;
      _polyCacheSource[layer.id] = layer;
      _polyCacheTier[layer.id] = activeTier;
      if (hasLabels) _polyCacheLabelsVisible[layer.id] = labelsVisible;
      result.addAll(_visiblePolygons(built, ctx.extent));
    }

    return result;
  }

  List<_CachedPolygon> _buildLayerPolygons(
    VectorMapLayer layer,
    RenderContext ctx, {
    MultiScaleGeometryCache? lodCache,
    PlotLodTier activeTier = PlotLodTier.full,
  }) {
    final out = <_CachedPolygon>[];
    final style = layer.style;
    final renderCrs = ctx.renderCrs;
    final srcCrs = layer.sourceCrs;
    final mpp = ctx.settings.mapUnitsPerPixel;

    // ── Feature source selection ──────────────────────────────────────────
    //
    // Try the LOD cache first.  If the cache has a valid entry for this layer
    // at the active tier, use its pre-filtered FeatureRenderEntry list.
    // The live re-filter inside featuresForTier() accounts for mpp drift
    // within the same tier.
    //
    // If the cache is not ready yet (background build still in progress),
    // fall back to the full feature list — every plot remains visible during
    // the initial build.
    //
    // Hit-test refs are built separately from the full feature list in
    // buildFeatureRefs() and are never affected by LOD filtering.

    final lodEntries = lodCache?.featuresForTier(layer, activeTier, mpp: mpp);

    if (lodEntries != null) {
      // LOD path: iterate only the pre-filtered feature entries.
      for (final entry in lodEntries) {
        final feature = entry.feature;
        if (feature.geometry.isEmpty) continue;
        _appendPolygonParts(
          out,
          feature: feature,
          layer: layer,
          ctx: ctx,
          style: style,
          renderCrs: renderCrs,
          srcCrs: srcCrs,
        );
      }
    } else {
      // Fallback path: full feature list (cache not ready, or non-polygon
      // layer type, or LOD cache not provided).
      for (final feature in layer.features) {
        if (feature.geometry.isEmpty) continue;
        _appendPolygonParts(
          out,
          feature: feature,
          layer: layer,
          ctx: ctx,
          style: style,
          renderCrs: renderCrs,
          srcCrs: srcCrs,
        );
      }
    }

    return List.unmodifiable(out);
  }

  /// Append fmap.Polygon objects for each PolygonPart of [feature].
  ///
  /// Extracted into a helper so both the LOD path and the fallback path share
  /// identical polygon construction logic — no divergence between code paths.
  void _appendPolygonParts(
    List<_CachedPolygon> out, {
    required VectorFeature feature,
    required VectorMapLayer layer,
    required RenderContext ctx,
    required LayerStyle style,
    required CrsDefinition renderCrs,
    required CrsDefinition srcCrs,
  }) {
    for (final part in feature.geometry.parts) {
      if (part.isEmpty) continue;

      // Transform outer ring.
      // EPSG:4326 → EPSG:4326 is identity: CoordinateTransform returns
      // List.unmodifiable(ring) with zero projection math.
      final outer =
          ctx.transform.transformRing(srcCrs, renderCrs, part.outerRing);
      if (outer.length < 3) continue;

      // Transform hole rings (empty for most plot polygons).
      final holes = <List<LatLng>>[];
      for (final hole in part.holes) {
        final transformed =
            ctx.transform.transformRing(srcCrs, renderCrs, hole);
        if (transformed.length >= 3) holes.add(transformed);
      }

      // Label: only at full tier (zoom ≥ minimumZoom) and when the feature
      // has a non-empty name.  Exactly matches the existing label behaviour
      // so the label zoom boundary works identically.
      final labelText = feature.name.isNotEmpty &&
              ctx.zoom >= layer.labelConfig.minimumZoom &&
              (layer.labelConfig.maximumZoom == null ||
                  ctx.zoom <= layer.labelConfig.maximumZoom!.toDouble())
          ? feature.name
          : null;

      out.add(_CachedPolygon(
        polygon: fmap.Polygon(
          points: outer,
          holePointsList: holes.isEmpty ? null : holes,
          color: style.fillColor,
          borderColor: style.strokeColor,
          borderStrokeWidth: style.strokeWidth.clamp(0.0, 100.0),
          label: labelText,
          labelStyle: TextStyle(
            color: layer.labelConfig.textColor,
            fontSize: layer.labelConfig.fontSize * 0.85,
            fontWeight: layer.labelConfig.fontWeight,
            fontFamily: layer.labelConfig.fontFamily,
          ),
        ),
        bounds: _boundsForPoints(outer),
      ));
    }
  }

  // ── Polyline rendering ────────────────────────────────────────────────────

  /// Build the list of fmap.Polyline objects for all visible line-geometry
  /// vector layers — dashed/colored road lines only, never buffer halos.
  ///
  /// Use [buildBufferPolylines] for the solid halo layer that sits beneath.
  ///
  /// Same caching strategy as buildPolygons: the list is built once per layer
  /// and reused on every pan/zoom frame until the layer data or style changes.
  /// flutter_map's PolylineLayer handles viewport reprojection internally so
  /// no per-frame work is needed here.
  ///
  /// [featureColorOverrides] overrides the stroke color per feature id for
  /// poor/critical condition roads.  When non-empty the cache is bypassed but
  /// a viewport pre-test (Phase 4) skips features outside the current extent.
  List<fmap.Polyline> buildPolylines(
    RenderContext ctx, {
    Map<String, Color>? featureColorOverrides,
  }) {
    final result = <fmap.Polyline>[];

    for (final layer in ctx.visibleLayers) {
      if (layer is! VectorMapLayer) continue;
      if (layer.geometryType != FeatureGeometryType.line) continue;

      final hasColorOverrides =
          featureColorOverrides != null && featureColorOverrides.isNotEmpty;

      if (!hasColorOverrides) {
        final cached = _lineCache[layer.id];
        final cachedSource = _lineCacheSource[layer.id];
        if (cached != null &&
            cachedSource != null &&
            identical(cachedSource, layer)) {
          result.addAll(_visiblePolylines(cached, ctx.extent));
          continue;
        }
      }

      final built = _buildLayerPolylines(
        layer,
        ctx,
        featureColorOverrides: featureColorOverrides,
      );

      if (!hasColorOverrides) {
        _lineCache[layer.id] = built;
        _lineCacheSource[layer.id] = layer;
        result.addAll(_visiblePolylines(built, ctx.extent));
      } else {
        result.addAll(built.map((entry) => entry.polyline));
      }
    }

    return result;
  }

  /// Build the solid wide-stroke buffer halos for poor/critical condition roads.
  ///
  /// Returns an empty list immediately when [featureBufferOverrides] is null
  /// or empty — the fast path used during normal panning with no conditions set.
  ///
  /// Cached separately from the main road lines.  The cache is keyed on the
  /// content of [featureBufferOverrides] so it is rebuilt only when road
  /// conditions actually change, not on every pan frame.
  ///
  /// A viewport pre-test skips features whose geographic bounding box does not
  /// intersect the current extent before calling transformRing.
  List<fmap.Polyline> buildBufferPolylines(
    RenderContext ctx, {
    required Map<String, Color>? featureBufferOverrides,
  }) {
    if (featureBufferOverrides == null || featureBufferOverrides.isEmpty) {
      return const [];
    }

    final result = <fmap.Polyline>[];

    for (final layer in ctx.visibleLayers) {
      if (layer is! VectorMapLayer) continue;
      if (layer.geometryType != FeatureGeometryType.line) continue;

      // Cache: valid while the buffer-override map has the same content.
      final cachedOverrides = _bufferLineCacheOverrides[layer.id];
      if (_colorMapsEqual(cachedOverrides, featureBufferOverrides)) {
        final cached = _bufferLineCache[layer.id];
        if (cached != null) {
          result.addAll(cached);
          continue;
        }
      }

      final built = _buildLayerBufferPolylines(
        layer,
        ctx,
        featureBufferOverrides: featureBufferOverrides,
      );

      _bufferLineCache[layer.id] = built;
      // Store an unmodifiable snapshot of the override map as the cache key.
      _bufferLineCacheOverrides[layer.id] =
          Map.unmodifiable(featureBufferOverrides);

      result.addAll(built);
    }

    return result;
  }

  // ── Internal helpers ──────────────────────────────────────────────────────

  /// Deep equality for color override maps.
  static bool _colorMapsEqual(Map<String, Color>? a, Map<String, Color>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return a == b;
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (b[entry.key] != entry.value) return false;
    }
    return true;
  }

  List<_CachedPolyline> _buildLayerPolylines(
    VectorMapLayer layer,
    RenderContext ctx, {
    Map<String, Color>? featureColorOverrides,
  }) {
    final out = <_CachedPolyline>[];
    final style = layer.style;
    final renderCrs = ctx.renderCrs;
    final srcCrs = layer.sourceCrs;
    final viewport = ctx.extent; // geographic viewport for pre-test

    // Build the stroke pattern once for the whole layer.
    final dashArray = style.strokeDashArray;
    final fmap.StrokePattern pattern;
    if (dashArray != null && dashArray.length >= 2) {
      pattern = fmap.StrokePattern.dashed(
        segments: dashArray,
        patternFit: fmap.PatternFit.scaleUp,
      );
    } else {
      pattern = const fmap.StrokePattern.solid();
    }

    final hasColorOverrides =
        featureColorOverrides != null && featureColorOverrides.isNotEmpty;

    for (final feature in layer.features) {
      if (feature.geometry.isEmpty) continue;

      // Phase 4 viewport pre-test: when the cache is bypassed due to color
      // overrides, skip features that lie entirely outside the viewport before
      // paying for any CRS transform work.
      final bbox = feature.geometry.bounds;
      if (hasColorOverrides &&
          bbox != null &&
          !viewport.intersects(bbox, marginFraction: 0.01)) {
        continue;
      }

      final featureColor =
          featureColorOverrides?[feature.id] ?? style.strokeColor;

      for (final part in feature.geometry.parts) {
        if (part.outerRing.length < 2) continue;

        final points = ctx.transform.transformRing(
          srcCrs,
          renderCrs,
          part.outerRing,
        );
        if (points.length < 2) continue;

        out.add(_CachedPolyline(
          polyline: fmap.Polyline(
            points: points,
            strokeWidth: style.strokeWidth.clamp(0.5, 20.0),
            color: featureColor,
            pattern: pattern,
            strokeCap: StrokeCap.round,
            strokeJoin: StrokeJoin.round,
          ),
          bounds: bbox,
        ));
      }
    }
    return List.unmodifiable(out);
  }

  static List<fmap.Polygon> _visiblePolygons(
    List<_CachedPolygon> cached,
    MapExtent viewport,
  ) {
    final visible = <fmap.Polygon>[];
    for (final entry in cached) {
      final bounds = entry.bounds;
      if (bounds != null &&
          !viewport.intersects(bounds, marginFraction: 0.01)) {
        continue;
      }
      visible.add(entry.polygon);
    }
    return List.unmodifiable(visible);
  }

  static List<fmap.Polyline> _visiblePolylines(
    List<_CachedPolyline> cached,
    MapExtent viewport,
  ) {
    final visible = <fmap.Polyline>[];
    for (final entry in cached) {
      final bounds = entry.bounds;
      if (bounds != null &&
          !viewport.intersects(bounds, marginFraction: 0.01)) {
        continue;
      }
      visible.add(entry.polyline);
    }
    return List.unmodifiable(visible);
  }

  static MapExtent? _boundsForPoints(List<LatLng> points) {
    if (points.isEmpty) return null;
    var xmin = points.first.longitude;
    var xmax = xmin;
    var ymin = points.first.latitude;
    var ymax = ymin;
    for (final point in points.skip(1)) {
      if (point.longitude < xmin) xmin = point.longitude;
      if (point.longitude > xmax) xmax = point.longitude;
      if (point.latitude < ymin) ymin = point.latitude;
      if (point.latitude > ymax) ymax = point.latitude;
    }
    return MapExtent(xmin: xmin, ymin: ymin, xmax: xmax, ymax: ymax);
  }

  List<fmap.Polyline> _buildLayerBufferPolylines(
    VectorMapLayer layer,
    RenderContext ctx, {
    required Map<String, Color> featureBufferOverrides,
  }) {
    final out = <fmap.Polyline>[];
    final style = layer.style;
    final renderCrs = ctx.renderCrs;
    final srcCrs = layer.sourceCrs;
    final viewport = ctx.extent;

    for (final feature in layer.features) {
      // Only features that have a buffer color need processing.
      final bufferColor = featureBufferOverrides[feature.id];
      if (bufferColor == null) continue;
      if (feature.geometry.isEmpty) continue;

      // Viewport pre-test: skip off-screen features.
      final bbox = feature.geometry.bounds;
      if (bbox != null && !viewport.intersects(bbox, marginFraction: 0.01)) {
        continue;
      }

      for (final part in feature.geometry.parts) {
        if (part.outerRing.length < 2) continue;

        final points = ctx.transform.transformRing(
          srcCrs,
          renderCrs,
          part.outerRing,
        );
        if (points.length < 2) continue;

        out.add(fmap.Polyline(
          points: points,
          strokeWidth: (style.strokeWidth + 6.0).clamp(2.0, 26.0),
          color: bufferColor,
          pattern: const fmap.StrokePattern.solid(),
          strokeCap: StrokeCap.round,
          strokeJoin: StrokeJoin.round,
        ));
      }
    }
    return List.unmodifiable(out);
  }

  // ── Hit-test references ───────────────────────────────────────────────────

  /// Build a flat list of feature references for tap hit-testing.
  /// Called alongside buildPolygons so the canvas always has current refs.
  ///
  /// IMPORTANT: Always iterates the FULL feature list from [layer.features],
  /// regardless of the active LOD tier.  Tap hit-testing must work for every
  /// plot, including those that are culled from the render polygon list at low
  /// zoom — a user should be able to tap a plot even when it is represented
  /// as a hairline boundary at overview scale.
  ///
  /// Cached per layer identity so the outer ring vertices are never
  /// re-transformed for camera changes.
  List<EngineFeatureRef> buildFeatureRefs(RenderContext ctx) {
    final result = <EngineFeatureRef>[];

    for (final layer in ctx.visibleLayers) {
      if (layer is! VectorMapLayer) continue;
      if (layer.geometryType != FeatureGeometryType.polygon) continue;

      final cached = _featureRefCache[layer.id];
      final cachedSource = _featureRefCacheSource[layer.id];

      // Cache is valid while the source layer remains unchanged.
      if (cached != null &&
          cachedSource != null &&
          identical(cachedSource, layer)) {
        result.addAll(cached);
        continue;
      }

      // Build refs for this layer — ALWAYS from the full feature list.
      final built = <EngineFeatureRef>[];
      for (final feature in layer.features) {
        if (feature.geometry.isEmpty) continue;

        final outerRings = <List<LatLng>>[];
        for (final part in feature.geometry.parts) {
          if (part.isEmpty) continue;
          final transformed = ctx.transform.transformRing(
            layer.sourceCrs,
            ctx.renderCrs,
            part.outerRing,
          );
          if (transformed.length >= 3) outerRings.add(transformed);
        }
        if (outerRings.isEmpty) continue;

        built.add(EngineFeatureRef(
          layerId: layer.id,
          featureId: feature.id,
          rings: List.unmodifiable(outerRings),
          properties: feature.properties,
        ));
      }

      final builtUnmod = List<EngineFeatureRef>.unmodifiable(built);
      _featureRefCache[layer.id] = builtUnmod;
      _featureRefCacheSource[layer.id] = layer;
      result.addAll(builtUnmod);
    }

    return List.unmodifiable(result);
  }

  // ── Line hit-test references ──────────────────────────────────────────────

  /// Build a flat list of [LineFeatureRef] for all visible line-geometry layers.
  ///
  /// Cached per layer keyed on layer identity — the same invalidation
  /// conditions as the polyline cache.  On cache hit the ref list is returned
  /// directly with zero vertex re-transforms.
  List<LineFeatureRef> buildLineRefs(RenderContext ctx) {
    final result = <LineFeatureRef>[];

    for (final layer in ctx.visibleLayers) {
      if (layer is! VectorMapLayer) continue;
      if (layer.geometryType != FeatureGeometryType.line) continue;

      final cached = _lineRefCache[layer.id];
      final cachedSource = _lineRefCacheSource[layer.id];

      if (cached != null &&
          cachedSource != null &&
          identical(cachedSource, layer)) {
        result.addAll(cached);
        continue;
      }

      // Build refs for this layer.
      final built = <LineFeatureRef>[];
      for (final feature in layer.features) {
        if (feature.geometry.isEmpty) continue;

        final segs = <List<LatLng>>[];
        for (final part in feature.geometry.parts) {
          if (part.outerRing.length < 2) continue;
          final pts = ctx.transform.transformRing(
            layer.sourceCrs,
            ctx.renderCrs,
            part.outerRing,
          );
          if (pts.length >= 2) segs.add(pts);
        }
        if (segs.isEmpty) continue;

        built.add(LineFeatureRef(
          layerId: layer.id,
          featureId: feature.id,
          segments: List.unmodifiable(segs),
          properties: feature.properties,
        ));
      }

      final builtUnmod = List<LineFeatureRef>.unmodifiable(built);
      _lineRefCache[layer.id] = builtUnmod;
      _lineRefCacheSource[layer.id] = layer;
      result.addAll(builtUnmod);
    }

    return List.unmodifiable(result);
  }
}

class _CachedPolygon {
  final fmap.Polygon polygon;
  final MapExtent? bounds;

  const _CachedPolygon({required this.polygon, required this.bounds});
}

class _CachedPolyline {
  final fmap.Polyline polyline;
  final MapExtent? bounds;

  const _CachedPolyline({required this.polyline, required this.bounds});
}

// =============================================================================
// EngineFeatureRef
// =============================================================================

/// Associates a rendered polygon with its layer + feature ids and properties.
/// Used for tap hit-testing in the canvas.
class EngineFeatureRef {
  final String layerId;
  final String featureId;
  final List<List<LatLng>> rings; // render CRS (EPSG:4326)
  final Map<String, dynamic> properties;

  const EngineFeatureRef({
    required this.layerId,
    required this.featureId,
    required this.rings,
    required this.properties,
  });
}

// =============================================================================
// LineFeatureRef
// =============================================================================

/// Associates a rendered polyline with its layer + feature ids and properties.
/// Used for tap hit-testing on line-geometry layers (roads).
///
/// Hit-testing is a point-to-segment proximity check, not point-in-ring.
/// See [MapRenderer.buildLineRefs] for construction and
/// [_MapCanvasState._hitTestLineFeature] for the proximity test.
class LineFeatureRef {
  final String layerId;
  final String featureId;
  final List<List<LatLng>> segments; // one List<LatLng> per polyline part
  final Map<String, dynamic> properties;

  const LineFeatureRef({
    required this.layerId,
    required this.featureId,
    required this.segments,
    required this.properties,
  });
}
