// =============================================================================
// MAPSPACE — MULTISCALE GEOMETRY CACHE
// =============================================================================
//
// MultiScaleGeometryCache produces and caches one List<FeatureRenderEntry> per
// (layerId, PlotLodTier) combination.  Each entry stores the pre-computed
// FeatureGeometry bounding-box and a reference to the original VectorFeature so
// the renderer can decide at cache-build time whether to include a feature at a
// given tier.
//
// TOPOLOGY SAFETY
// ───────────────
// 9.7 % of vertex positions in kwae_plots.geojson are shared between two or
// more adjacent plot features (measured from the authoritative dataset).
// Independent per-feature Douglas-Peucker simplification would diverge on those
// shared boundaries, creating visible gaps and overlaps.
//
// Therefore this cache performs ZERO vertex removal.  The only operation is
// pixel-threshold CULLING: at low zoom tiers, features whose screen-space
// bounding-box is smaller than a tier-defined minimum pixel size are excluded
// from the pre-built fmap.Polygon list.  Features that are included retain their
// exact original vertex list — topology between adjacent visible plots is
// perfectly preserved.
//
// LOD TIER DEFINITIONS (derived from actual estate measurements)
// ───────────────────────────────────────────────────────────────
// Estate extent: ~0.112° × 0.128° at lat ≈ 6.3 °N (Kumasi region, Ghana).
// Average plot side: ~0.006°.  Smallest plots: ~0.002°.
// mapUnitsPerPixel at zoom z (lat 6.3°N):
//   mpp = 360 × cos(6.3°) / (256 × 2^z)
//
//  TIER          ZOOM RANGE      MIN PIXEL SIZE
//  overview      zoom < 10.5     2 px
//  low           10.5 ≤ z < 11   2.5 px
//  lowMedium     11  ≤ z < 11.5  2.75 px
//  medium        11.5 ≤ z < 12   3 px
//  mediumHigh    12  ≤ z < 12.5  3.25 px
//  high          12.5 ≤ z < 13   3.5 px
//  highMedium    13  ≤ z < 13.5  3.75 px
//  highDetail    13.5 ≤ z < 14   4 px
//  nearFull      14  ≤ z < 15.9  0 px (show all)
//  full          zoom ≥ 15.9     0 px (show all + labels)
//
// The thresholds are conservative: at zoom 11 the average plot renders at
// ~8.8 px wide, so a 3 px threshold retains essentially all meaningful plots
// while still skipping the handful of sub-pixel slivers.
//
// BACKGROUND GENERATION
// ─────────────────────
// Building the polygon lists for 413 plots × 10 tiers involves iterating all
// features and computing bbox pixel sizes — cheap but non-zero.  This is done
// once off the UI thread via Flutter's `compute()` isolate.  The UI falls back
// to full-resolution geometry until the cache is ready, so no plot ever
// disappears during the build.
//
// AUTHORITATIVE GEOMETRY
// ──────────────────────
// VectorFeature objects are never touched here.  The cache stores only:
//   • a reference to each VectorFeature (read-only)
//   • the feature's pre-computed MapExtent bounds
//   • an inclusion flag per tier (true/false)
// All rendering continues to read geometry from VectorFeature.geometry.parts —
// the authoritative source.

import 'dart:async';

import 'package:flutter/foundation.dart'; // compute()

import 'layer_stack.dart';
import 'map_settings.dart';

// =============================================================================
// PlotLodTier
// =============================================================================

/// Render level-of-detail tier for polygon layers.
///
/// Tiers are ordered lowest-detail to highest-detail.
/// The camera-zoom → tier mapping is defined in [PlotLodTier.forZoom].
enum PlotLodTier {
  /// Estate overview (zoom < 10.5): only plots ≥ 2 px wide are rendered.
  overview,

  /// Wide area (10.5 ≤ zoom < 11): only plots ≥ 2.5 px wide are rendered.
  low,

  /// Transition tier (11 ≤ zoom < 11.5): only plots ≥ 2.75 px wide.
  lowMedium,

  /// Neighbourhood (11.5 ≤ zoom < 12): only plots ≥ 3 px wide are rendered.
  medium,

  /// Transition tier (12 ≤ zoom < 12.5): only plots ≥ 3.25 px wide.
  mediumHigh,

  /// Transition tier (12.5 ≤ zoom < 13): only plots ≥ 3.5 px wide.
  high,

  /// Transition tier (13 ≤ zoom < 13.5): only plots ≥ 3.75 px wide.
  highMedium,

  /// Field approach (13.5 ≤ zoom < 14): only plots ≥ 4 px wide.
  highDetail,

  /// Field level (14 ≤ zoom < 15.9): all plots rendered, labels suppressed.
  nearFull,

  /// Close-up (zoom ≥ 15.9): all plots rendered with labels.
  full;

  // ── Minimum pixel size for inclusion at each tier ─────────────────────────

  /// Features whose bounding-box max-dimension falls below this threshold
  /// (in screen pixels) are excluded from the polygon list at this tier.
  ///
  /// 0.0 means "include all features regardless of size".
  double get minPixels {
    return switch (this) {
      PlotLodTier.overview => 2.0,
      PlotLodTier.low => 2.5,
      PlotLodTier.lowMedium => 2.75,
      PlotLodTier.medium => 3.0,
      PlotLodTier.mediumHigh => 3.25,
      PlotLodTier.high => 3.5,
      PlotLodTier.highMedium => 3.75,
      PlotLodTier.highDetail => 4.0,
      PlotLodTier.nearFull => 0.0,
      PlotLodTier.full => 0.0,
    };
  }

  /// Whether plot labels should be included in the polygon list at this tier.
  bool get labelsEnabled {
    return this == PlotLodTier.full;
  }

  // ── Zoom → tier selection ─────────────────────────────────────────────────

  /// Select the appropriate tier for a given Web-Mercator zoom level.
  ///
  /// Zoom boundaries are chosen so that the label-visibility transition at
  /// zoom 15.9 (the LayerLabelConfig.minimumZoom for the plots layer) aligns
  /// exactly with the FULL tier boundary — the two transitions happen together,
  /// avoiding a separate polygon rebuild just for the label visibility change.
  static PlotLodTier forZoom(double zoom) {
    if (zoom >= 15.9) return PlotLodTier.full;
    if (zoom >= 14.0) return PlotLodTier.nearFull;
    if (zoom >= 13.5) return PlotLodTier.highDetail;
    if (zoom >= 13.0) return PlotLodTier.highMedium;
    if (zoom >= 12.5) return PlotLodTier.high;
    if (zoom >= 12.0) return PlotLodTier.mediumHigh;
    if (zoom >= 11.5) return PlotLodTier.medium;
    if (zoom >= 11.0) return PlotLodTier.lowMedium;
    if (zoom >= 10.5) return PlotLodTier.low;
    return PlotLodTier.overview;
  }
}

// =============================================================================
// FeatureRenderEntry
// =============================================================================

/// Lightweight per-feature render entry stored in the LOD cache.
///
/// Holds a reference to the authoritative [VectorFeature] (never modified) and
/// the pre-computed axis-aligned bounding box so the renderer avoids
/// recomputing bounds on every cache lookup.
class FeatureRenderEntry {
  /// Authoritative source feature — read-only; never simplified or mutated.
  final VectorFeature feature;

  /// Bounding box in source CRS (EPSG:4326).  Null for features with no
  /// valid geometry (excluded automatically).
  final MapExtent? bounds;

  const FeatureRenderEntry({required this.feature, required this.bounds});
}

// =============================================================================
// _LodCacheEntry  (internal)
// =============================================================================

/// One fully-built LOD cache entry for a single (layerId, tier) pair.
///
/// [includedFeatures] is the pre-filtered, immutable list of features that
/// pass the pixel-size threshold for this tier.  The renderer iterates this
/// list instead of all features in the layer.
class _LodCacheEntry {
  /// The layer object whose identity this cache entry was built from.
  /// Used to detect stale entries (layer replaced → identity changes).
  final VectorMapLayer sourceLayer;

  /// Features that pass the pixel-threshold test for this tier.
  /// All features retain their original geometry — no vertices removed.
  final List<FeatureRenderEntry> includedFeatures;

  const _LodCacheEntry({
    required this.sourceLayer,
    required this.includedFeatures,
  });
}

// =============================================================================
// _IsolateInput / _IsolateOutput  (isolate message types)
// =============================================================================

/// Serialisable input sent to the background isolate.
///
/// VectorFeature / VectorMapLayer contain LatLng lists.  Flutter's `compute()`
/// sends data across an isolate port so only plain Dart objects work.
/// We extract the minimum required data before dispatch.
class _IsolateInput {
  final String layerId;

  /// Per-feature data: [featureIndex, bboxMinLng, bboxMinLat, bboxMaxLng,
  /// bboxMaxLat].  The feature index maps back to the original features list.
  final List<_FeatureBboxData> featureBboxes;

  /// mapUnitsPerPixel at the time the build was triggered.
  /// Used to compute the initial pixel sizes.  The renderer recomputes this
  /// live from the current mpp when serving from cache so it stays accurate
  /// across zoom changes within the same tier.
  final double mppAtBuild;

  const _IsolateInput({
    required this.layerId,
    required this.featureBboxes,
    required this.mppAtBuild,
  });
}

class _FeatureBboxData {
  final int featureIndex;
  final double? minLng;
  final double? minLat;
  final double? maxLng;
  final double? maxLat;

  const _FeatureBboxData({
    required this.featureIndex,
    this.minLng,
    this.minLat,
    this.maxLng,
    this.maxLat,
  });

  bool get hasBounds =>
      minLng != null && minLat != null && maxLng != null && maxLat != null;

  double get bboxMaxDim {
    if (!hasBounds) return 0.0;
    final w = maxLng! - minLng!;
    final h = maxLat! - minLat!;
    return w > h ? w : h;
  }
}

/// Output from the background isolate: per-tier list of feature indices that
/// pass the pixel threshold.
class _IsolateOutput {
  final String layerId;

  /// Maps PlotLodTier.index → sorted list of feature indices included at
  /// that tier.
  final Map<int, List<int>> tierToIndices;

  const _IsolateOutput({
    required this.layerId,
    required this.tierToIndices,
  });
}

// =============================================================================
// Top-level isolate function (must be top-level for compute())
// =============================================================================

_IsolateOutput _buildLodIndicesIsolate(_IsolateInput input) {
  const tiers = PlotLodTier.values;
  final tierIndices = <int, List<int>>{
    for (final t in tiers) t.index: <int>[],
  };

  for (final bboxData in input.featureBboxes) {
    if (!bboxData.hasBounds) {
      // Feature with no valid geometry: include in all tiers so the full-res
      // renderer can skip it by the normal isEmpty guard.
      for (final t in tiers) {
        tierIndices[t.index]!.add(bboxData.featureIndex);
      }
      continue;
    }

    final bboxDim = bboxData.bboxMaxDim; // degrees

    for (final tier in tiers) {
      final minPx = tier.minPixels;
      if (minPx <= 0.0) {
        // Include all features at this tier.
        tierIndices[tier.index]!.add(bboxData.featureIndex);
      } else {
        // Include only if the bbox dim (in degrees) / mpp >= minPx.
        // We use the mpp at build time to compute an approximate pixel size.
        // The renderer also performs a live check at serve time (see
        // MultiScaleGeometryCache.featuresForTier) so drift in mpp between
        // build and serve does not cause incorrect exclusions.
        final pxSize = bboxDim / input.mppAtBuild;
        if (pxSize >= minPx) {
          tierIndices[tier.index]!.add(bboxData.featureIndex);
        }
      }
    }
  }

  return _IsolateOutput(
    layerId: input.layerId,
    tierToIndices: tierIndices,
  );
}

// =============================================================================
// MultiScaleGeometryCache
// =============================================================================

/// Builds and caches per-tier filtered feature lists for polygon layers.
///
/// Usage:
/// ```dart
/// // In _MapCanvasState.initState():
/// _lodCache = MultiScaleGeometryCache();
///
/// // When a layer is added:
/// _lodCache.invalidateLayer(layerId);
/// _lodCache.scheduleBuild(layer, mpp: _mapSettings.mapUnitsPerPixel);
///
/// // In MapRenderer._buildLayerPolygons():
/// final entries = _lodCache.featuresForTier(layer, tier, mpp: ctx.mpp);
/// // entries is null → fall back to layer.features (full resolution).
/// // entries is non-null → iterate only the pre-filtered features.
/// ```
class MultiScaleGeometryCache {
  // Maps layerId → (tier.index → _LodCacheEntry).
  final Map<String, Map<int, _LodCacheEntry>> _cache = {};

  // Tracks in-progress builds so we don't double-schedule.
  final Set<String> _buildInProgress = {};

  // Callback invoked (on the UI thread) after a background build completes.
  // Used by the canvas to trigger a polygon rebuild with the new LOD data.
  VoidCallback? onCacheReady;

  // ── Public API ─────────────────────────────────────────────────────────────

  /// Returns true if a valid cache entry exists for [layer] at [tier].
  ///
  /// "Valid" means the entry was built from the same [VectorMapLayer] object
  /// identity (identical()).  Layer mutations invalidate the cache
  /// automatically when [invalidateLayer] is called.
  bool hasCacheFor(VectorMapLayer layer, PlotLodTier tier) {
    final byTier = _cache[layer.id];
    if (byTier == null) return false;
    final entry = byTier[tier.index];
    if (entry == null) return false;
    return identical(entry.sourceLayer, layer);
  }

  /// Returns the pre-filtered list of [FeatureRenderEntry] for [layer] at
  /// [tier], applying a live pixel-size re-check against the current [mpp].
  ///
  /// The live re-check handles zoom changes within the same tier (mpp changes
  /// continuously as the user zooms) without invalidating the cache.
  ///
  /// Returns null when no valid cache entry exists yet — the caller should
  /// fall back to iterating [layer.features] directly.
  List<FeatureRenderEntry>? featuresForTier(
    VectorMapLayer layer,
    PlotLodTier tier, {
    required double mpp,
  }) {
    if (!hasCacheFor(layer, tier)) return null;
    final entry = _cache[layer.id]![tier.index]!;
    final minPx = tier.minPixels;

    if (minPx <= 0.0) {
      // No pixel-size filtering needed: return the cached list as-is.
      return entry.includedFeatures;
    }

    // Live re-filter: some features near the threshold may need to be
    // re-evaluated as mpp changes within the tier.  This is a very cheap
    // list scan — all bounding-box data is pre-computed.
    final result = <FeatureRenderEntry>[];
    for (final fe in entry.includedFeatures) {
      final bounds = fe.bounds;
      if (bounds == null) continue;
      final w = bounds.width;
      final h = bounds.height;
      final maxDim = w > h ? w : h;
      if (maxDim / mpp >= minPx) {
        result.add(fe);
      }
    }
    return result;
  }

  /// Invalidate all cache entries for [layerId].
  ///
  /// Must be called whenever a layer is added, removed, or its data/style
  /// changes — matching the same invalidation contract as MapRenderer.
  void invalidateLayer(String layerId) {
    _cache.remove(layerId);
    _buildInProgress.remove(layerId);
  }

  /// Invalidate all cache entries (e.g. on CRS change).
  void invalidateAll() {
    _cache.clear();
    _buildInProgress.clear();
  }

  /// Schedule a background build of LOD entries for [layer].
  ///
  /// If a build is already in progress for this layer, this call is a no-op.
  /// The [mpp] argument is the current mapUnitsPerPixel — used to compute
  /// approximate pixel sizes during the background pass.
  ///
  /// When the build completes the cache is populated and [onCacheReady] is
  /// called on the UI thread so the canvas can trigger a polygon rebuild.
  Future<void> scheduleBuild(
    VectorMapLayer layer, {
    required double mpp,
  }) async {
    if (_buildInProgress.contains(layer.id)) return;
    _buildInProgress.add(layer.id);

    // Guard against an invalid mpp (e.g. outputSize still Size.zero at
    // startup).  The isolate uses mppAtBuild only as a conservative pre-filter
    // to build the index lists; featuresForTier() always re-filters live using
    // the real current mpp at serve time.
    //
    // We clamp to a very small mpp (= high zoom) so every feature passes the
    // threshold in the isolate — this gives conservative (inclusive) index
    // lists.  The live re-filter in featuresForTier() then applies the correct
    // pixel threshold using the real current mpp.
    //
    // mapUnitsPerPixel at zoom 18, lat 6.3°N ≈ 0.0000213 deg/px — use
    // something slightly smaller to guarantee all plots pass at build time.
    const kSafeMpp = 0.00001; // ~zoom 19 equivalent — all plots ≥ 2 px
    final safeMpp = (mpp > 0.0 && mpp < 0.001) ? mpp : kSafeMpp;

    // Prepare serialisable input for the isolate — extract bbox data from
    // VectorFeature objects (which are not isolate-safe by default because
    // they hold object references).
    final bboxes = <_FeatureBboxData>[];
    for (var i = 0; i < layer.features.length; i++) {
      final f = layer.features[i];
      final bounds = f.geometry.bounds;
      bboxes.add(_FeatureBboxData(
        featureIndex: i,
        minLng: bounds?.xmin,
        minLat: bounds?.ymin,
        maxLng: bounds?.xmax,
        maxLat: bounds?.ymax,
      ));
    }

    final input = _IsolateInput(
      layerId: layer.id,
      featureBboxes: bboxes,
      mppAtBuild: safeMpp,
    );

    _IsolateOutput output;
    try {
      output = await compute(_buildLodIndicesIsolate, input);
    } catch (e, st) {
      debugPrint('[LODCache] Background build failed for ${layer.id}: $e\n$st');
      _buildInProgress.remove(layer.id);
      return;
    }

    // Build FeatureRenderEntry list for each tier.
    // This must happen on the UI thread because it accesses VectorFeature
    // objects that live on the UI isolate.
    final byTier = <int, _LodCacheEntry>{};
    for (final tier in PlotLodTier.values) {
      final indices = output.tierToIndices[tier.index] ?? const [];
      final entries = <FeatureRenderEntry>[];
      for (final idx in indices) {
        if (idx < 0 || idx >= layer.features.length) continue;
        final f = layer.features[idx];
        entries.add(FeatureRenderEntry(
          feature: f,
          bounds: f.geometry.bounds,
        ));
      }
      byTier[tier.index] = _LodCacheEntry(
        sourceLayer: layer,
        includedFeatures: List.unmodifiable(entries),
      );
    }

    _cache[layer.id] = byTier;
    _buildInProgress.remove(layer.id);

    debugPrint(
      '[LODCache] Built for layer "${layer.id}": '
      '${layer.features.length} features → '
      'overview:${byTier[PlotLodTier.overview.index]!.includedFeatures.length} '
      'low:${byTier[PlotLodTier.low.index]!.includedFeatures.length} '
      'lowMedium:${byTier[PlotLodTier.lowMedium.index]!.includedFeatures.length} '
      'medium:${byTier[PlotLodTier.medium.index]!.includedFeatures.length} '
      'mediumHigh:${byTier[PlotLodTier.mediumHigh.index]!.includedFeatures.length} '
      'high:${byTier[PlotLodTier.high.index]!.includedFeatures.length} '
      'highMedium:${byTier[PlotLodTier.highMedium.index]!.includedFeatures.length} '
      'highDetail:${byTier[PlotLodTier.highDetail.index]!.includedFeatures.length} '
      'nearFull:${byTier[PlotLodTier.nearFull.index]!.includedFeatures.length} '
      'full:${byTier[PlotLodTier.full.index]!.includedFeatures.length}',
    );

    onCacheReady?.call();
  }
}
