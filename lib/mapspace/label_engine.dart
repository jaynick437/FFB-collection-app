// =============================================================================
// MAPSPACE — LABEL ENGINE
// =============================================================================
//
// The LabelEngine is the label rendering subsystem.
// Conceptually equivalent to QgsPalLabeling in QGIS.
//
// Labels are part of the render pipeline — they are resolved from the current
// RenderContext (which contains extent, zoom, and the visible layer list) and
// the results are consumed by MapRenderer to build flutter_map Marker widgets.
//
// Design principles:
//   • Label anchor positions (pole-of-inaccessibility) are computed ONCE per
//     feature at layer-load time (stored on VectorFeature.labelAnchorSource).
//   • Transformed anchor positions (source CRS → render CRS) are cached
//     per (featureId, srcCrs) and invalidated on CRS change.
//   • The label pass runs every time the extent/zoom changes (debounced),
//     but does NOT reload geometry or recompute poles of inaccessibility.
//   • Collision resolution uses 2D AABB overlap rejection, sorting by
//     (priority DESC, polygon area DESC) so important/large features win.

import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import 'layer_stack.dart';
import 'map_settings.dart';
import 'render_context.dart';

// =============================================================================
// Value types
// =============================================================================

/// Input to the collision resolver for a single feature label.
class LabelCandidate {
  final String featureId; // layerId:featureId
  final String labelText;
  final LatLng anchor; // in render CRS
  final int priority;
  final double polygonArea; // for tie-breaking
  final double estimatedWidthPx;
  final double estimatedHeightPx;
  final Color textColor;
  final double fontSize;
  final FontWeight fontWeight;
  final String fontFamily;

  /// Polygon bounding-box screen width at the time of this label pass (px).
  final double polyScreenW;

  /// Polygon bounding-box screen height at the time of this label pass (px).
  final double polyScreenH;

  const LabelCandidate({
    required this.featureId,
    required this.labelText,
    required this.anchor,
    required this.priority,
    required this.polygonArea,
    required this.estimatedWidthPx,
    required this.estimatedHeightPx,
    this.textColor = Colors.black,
    this.fontSize = 11.0,
    this.fontWeight = FontWeight.w600,
    this.fontFamily = 'Times New Roman',
    this.polyScreenW = 0,
    this.polyScreenH = 0,
  });
}

/// A label that has passed collision resolution and is ready to render.
class LabelPlacement {
  final String featureId;
  final String labelText;
  final LatLng anchor; // in render CRS
  final Color textColor;
  final double fontSize;
  final FontWeight fontWeight;
  final String fontFamily;

  /// Polygon screen width at the time of the label pass — drives marker size.
  final double polyScreenW;

  /// Polygon screen height at the time of the label pass — drives marker size.
  final double polyScreenH;

  const LabelPlacement({
    required this.featureId,
    required this.labelText,
    required this.anchor,
    required this.textColor,
    required this.fontSize,
    required this.fontWeight,
    required this.fontFamily,
    required this.polyScreenW,
    required this.polyScreenH,
  });
}

// =============================================================================
// AABB helper (private)
// =============================================================================

class _Aabb {
  final double left, top, right, bottom;
  const _Aabb(this.left, this.top, this.right, this.bottom);

  bool overlaps(_Aabb o) =>
      left < o.right && right > o.left && top < o.bottom && bottom > o.top;
}

// =============================================================================
// LabelEngine
// =============================================================================

/// Resolves label placements from the current RenderContext.
///
/// Equivalent to QgsPalLabeling — runs as part of the render pipeline, not
/// as a separate UI widget layer.
class LabelEngine {
  /// Cache of transformed anchor positions: key = 'layerId:featureId:srcCrs'.
  final Map<String, LatLng> _anchorCache = {};

  // ── Cache management ──────────────────────────────────────────────────────

  /// Clear cached transformed anchors (call on CRS change).
  void clearAnchorCache() => _anchorCache.clear();

  // ── Main entry point ──────────────────────────────────────────────────────

  /// Run a complete label pass for the given [ctx].
  ///
  /// Returns the list of non-colliding label placements to be rendered.
  /// Safe to call with an empty layer list — returns empty list.
  List<LabelPlacement> resolve(RenderContext ctx) {
    if (ctx.visibleLayers.isEmpty) return const [];

    final candidates = <LabelCandidate>[];

    for (final layer in ctx.visibleLayers) {
      if (layer is! VectorMapLayer) continue;
      if (layer.geometryType != FeatureGeometryType.polygon) continue;

      final cfg = layer.labelConfig;
      if (cfg.field == null && layer.features.isEmpty) continue;

      final zoom = ctx.zoom;
      if (zoom < cfg.minimumZoom) continue;
      if (cfg.maximumZoom != null && zoom > cfg.maximumZoom!) continue;

      final ext = ctx.extent;
      // Viewport margin: 5 % of viewport dimensions to avoid labels popping
      // at the edge during fast pans.
      final marginLat = (ext.height) * 0.05;
      final marginLng = (ext.width) * 0.05;

      for (final feature in layer.features) {
        // Transform label anchor from source CRS to render CRS (cached).
        //
        // The anchor is VectorFeature.labelAnchorSource — a pole-of-inaccessibility
        // computed once per feature on first access.  Using the pole rather than the
        // centroid keeps the label anchor inside concave or irregular polygons.
        final anchorRender = _transformedAnchor(
          ctx,
          layer.id,
          layer.sourceCrs,
          feature,
        );

        // Viewport cull — skip labels clearly outside the visible area.
        if (anchorRender.latitude < ext.ymin - marginLat ||
            anchorRender.latitude > ext.ymax + marginLat ||
            anchorRender.longitude < ext.xmin - marginLng ||
            anchorRender.longitude > ext.xmax + marginLng) {
          continue;
        }

        final text = feature.name;
        if (text.isEmpty) continue;

        // ── Polygon screen dimensions ─────────────────────────────────────
        // Project the polygon's geographic bounding box to screen pixels.
        // This is the AUTHORITATIVE size source: both the label size and the
        // visibility decision are derived from it, so the label always tracks
        // the polygon proportionally as the user zooms in or out.
        double polyW = 0, polyH = 0;
        if (feature.geometry.parts.isNotEmpty) {
          final ring = feature.geometry.parts.first.outerRing;
          if (ring.length >= 2) {
            double minLng = ring.first.longitude;
            double maxLng = ring.first.longitude;
            double minLat = ring.first.latitude;
            double maxLat = ring.first.latitude;
            for (final p in ring) {
              if (p.longitude < minLng) minLng = p.longitude;
              if (p.longitude > maxLng) maxLng = p.longitude;
              if (p.latitude < minLat) minLat = p.latitude;
              if (p.latitude > maxLat) maxLat = p.latitude;
            }
            final swScreen = ctx.mapToScreen(LatLng(minLat, minLng));
            final neScreen = ctx.mapToScreen(LatLng(maxLat, maxLng));
            if (swScreen != null && neScreen != null) {
              polyW = (neScreen.dx - swScreen.dx).abs();
              polyH = (swScreen.dy - neScreen.dy).abs();
            }
          }
        }

        // The label becomes visible only once the polygon is large enough
        // on screen to hold readable text.  30 px is roughly the minimum
        // width that can contain even a 2-character label at 8 px font.
        if (polyW < 30 || polyH < 14) continue;

        // ── Geo-proportional font size ────────────────────────────────────
        // Size the label as a fixed fraction of the polygon's shorter screen
        // dimension so it always occupies the same proportion of the plot.
        // The shorter dimension is used so the label fits inside even tall,
        // narrow plots.  Clamp to a readable range [5 px … cfg.fontSize].
        final shortSide = polyW < polyH ? polyW : polyH;
        final scaledSize =
            (shortSide * 0.18).clamp(5.0, cfg.fontSize).toDouble();

        final estW = scaledSize * text.length * 0.6 + 8.0;
        final estH = scaledSize + 6.0;

        // Suppress if the estimated label text width won't fit inside the
        // polygon bounding box (allows no wasteful collision candidates).
        if (estW > polyW * 0.85 || estH > polyH * 0.85) continue;

        // Compute polygon area from the dominant outer ring for tie-breaking.
        // Use parts.first.outerRing (same ring used by _computeAnchor) rather
        // than the flat rings getter so holes are never counted as outer area.
        double area = 0;
        if (feature.geometry.parts.isNotEmpty) {
          final ring = feature.geometry.parts.first.outerRing;
          for (var i = 0; i < ring.length; i++) {
            final j = (i + 1) % ring.length;
            area += ring[i].longitude * ring[j].latitude;
            area -= ring[j].longitude * ring[i].latitude;
          }
          area = area.abs() / 2;
        }

        candidates.add(LabelCandidate(
          featureId: '${layer.id}:${feature.id}',
          labelText: text,
          anchor: anchorRender,
          priority: cfg.priority,
          polygonArea: area,
          estimatedWidthPx: estW,
          estimatedHeightPx: estH,
          textColor: cfg.textColor,
          fontSize: scaledSize,
          fontWeight: cfg.fontWeight,
          fontFamily: cfg.fontFamily,
          polyScreenW: polyW,
          polyScreenH: polyH,
        ));
      }
    }

    return _resolveCollisions(candidates, ctx);
  }

  // ── Collision resolution ──────────────────────────────────────────────────

  List<LabelPlacement> _resolveCollisions(
    List<LabelCandidate> candidates,
    RenderContext ctx,
  ) {
    if (candidates.isEmpty) return const [];

    // Sort: highest priority first, then largest area.
    final sorted = List<LabelCandidate>.from(candidates)
      ..sort((a, b) {
        final pc = b.priority.compareTo(a.priority);
        if (pc != 0) return pc;
        return b.polygonArea.compareTo(a.polygonArea);
      });

    final accepted = <_Aabb>[];
    final out = <LabelPlacement>[];

    for (final c in sorted) {
      final sp = ctx.mapToScreen(c.anchor);
      if (sp == null) continue;

      final left = sp.dx - c.estimatedWidthPx / 2;
      final top = sp.dy - c.estimatedHeightPx / 2;
      final aabb = _Aabb(
        left,
        top,
        left + c.estimatedWidthPx,
        top + c.estimatedHeightPx,
      );

      if (accepted.any((r) => aabb.overlaps(r))) continue;

      accepted.add(aabb);
      out.add(LabelPlacement(
        featureId: c.featureId,
        labelText: c.labelText,
        anchor: c.anchor,
        textColor: c.textColor,
        fontSize: c.fontSize,
        fontWeight: c.fontWeight,
        fontFamily: c.fontFamily,
        polyScreenW: c.polyScreenW,
        polyScreenH: c.polyScreenH,
      ));
    }

    return List.unmodifiable(out);
  }

  // ── Anchor cache ──────────────────────────────────────────────────────────

  LatLng _transformedAnchor(
    RenderContext ctx,
    String layerId,
    CrsDefinition sourceCrs,
    VectorFeature feature,
  ) {
    // Key includes layerId so features with the same id string in different
    // layers (e.g. two YOP layers sharing a plot id) get independent entries.
    final cacheKey = '$layerId:${feature.id}:${sourceCrs.epsgCode}';
    final cached = _anchorCache[cacheKey];
    if (cached != null) return cached;

    // feature.labelAnchorSource is the pole-of-inaccessibility computed lazily
    // on first access via VectorFeature._computeAnchor().  It is guaranteed to
    // be inside the outer ring (with fallback to interior-point search), so it
    // stays inside irregular/concave polygons — equivalent to
    // QgsPalLabeling using pointOnSurface() for label placement.
    final rendered = ctx.transform.transformPoint(
      sourceCrs,
      ctx.renderCrs,
      feature.labelAnchorSource,
    );
    _anchorCache[cacheKey] = rendered;
    return rendered;
  }
}
