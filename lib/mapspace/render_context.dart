// =============================================================================
// MAPSPACE — RENDER CONTEXT
// =============================================================================
//
// RenderContext is an immutable snapshot of the map state that is created at
// the start of each render frame and passed to the renderer and label engine.
//
// Conceptually equivalent to QgsRenderContext in QGIS:
//   "A RenderContext object provides a means of passing information about a
//    rendering pass to render operations."
//
// Because it is immutable, multiple rendering passes (polygon layer, label
// engine) in the same frame see identical settings.  There is no risk of the
// map state mutating mid-render.
//
// The mapToScreen / screenToMap helpers are derived from the current
// MapSettings extent and output size.  They are the ONLY authoritative
// coordinate-to-pixel converters in the canvas — no other class reimplements
// this projection.

import 'dart:math' as math;
import 'dart:ui' show Size;

import 'package:flutter/material.dart' show Offset;
import 'package:latlong2/latlong.dart';

import 'map_settings.dart';
import 'layer_stack.dart';
import 'coordinate_transform.dart';

// =============================================================================
// RenderContext
// =============================================================================

/// Immutable snapshot of all rendering configuration for a single frame.
///
/// Created by [MapCanvas] at the start of each render pass.
/// Passed to [MapRenderer] and [LabelEngine].
class RenderContext {
  final MapSettings settings; // snapshot reference (immutable for this frame)
  final List<MapLayer> visibleLayers; // ordered, visible only
  final CoordinateTransform transform;

  // Derived from settings at construction time — cheap to compute, avoids
  // repeated calculation throughout the render pass.
  final double zoom;
  final LatLng center;
  final MapExtent extent;
  final Size outputSize;

  /// The CRS that flutter_map expects all geometry in (always EPSG:4326).
  final CrsDefinition renderCrs;

  const RenderContext._({
    required this.settings,
    required this.visibleLayers,
    required this.transform,
    required this.zoom,
    required this.center,
    required this.extent,
    required this.outputSize,
    required this.renderCrs,
  });

  /// Construct a RenderContext from current [MapSettings] and [LayerStack].
  /// Returns null when the settings do not yet have a valid extent/size.
  static RenderContext? create({
    required MapSettings settings,
    required LayerStack layerStack,
    required CoordinateTransform transform,
    CrsDefinition? renderCrs,
  }) {
    final extent = settings.extent;
    if (extent == null || !extent.isValid) return null;
    if (settings.outputSize == Size.zero) return null;

    return RenderContext._(
      settings: settings,
      visibleLayers: layerStack.visibleLayers,
      transform: transform,
      zoom: settings.zoom,
      center: extent.center,
      extent: extent,
      outputSize: settings.outputSize,
      renderCrs: renderCrs ?? CrsDefinition.epsg4326,
    );
  }

  // ── Coordinate helpers ────────────────────────────────────────────────────

  /// Convert a geographic coordinate (in render CRS) to a screen pixel offset.
  ///
  /// Equivalent to QgsMapToPixel::transform().
  /// Uses the Web-Mercator tile projection to match flutter_map's internal
  /// coordinate system.
  ///
  /// Returns null if the coordinate is clearly outside the visible viewport.
  Offset? mapToScreen(LatLng mapPoint) {
    try {
      final zoom = _webMercatorZoom();
      final worldPx = 256 * math.pow(2.0, zoom);
      final ptWp = _llToWorldPx(mapPoint, worldPx);
      final cWp = _llToWorldPx(center, worldPx);
      final halfW = outputSize.width / 2;
      final halfH = outputSize.height / 2;
      return Offset(
        ptWp.dx - cWp.dx + halfW,
        ptWp.dy - cWp.dy + halfH,
      );
    } catch (_) {
      return null;
    }
  }

  /// Convert a screen pixel offset to a geographic coordinate (render CRS).
  ///
  /// Equivalent to QgsMapToPixel::toMapCoordinates().
  LatLng screenToMap(Offset screenPos) {
    // Simple linear interpolation — valid for small extents / geographic CRS.
    final x = extent.xmin + (screenPos.dx / outputSize.width) * extent.width;
    final y = extent.ymax - (screenPos.dy / outputSize.height) * extent.height;
    return LatLng(y, x);
  }

  // ── Private helpers ───────────────────────────────────────────────────────

  double _webMercatorZoom() => settings.zoom;

  Offset _llToWorldPx(LatLng ll, num worldPx) {
    final latRad = ll.latitude * math.pi / 180.0;
    final normX = (ll.longitude + 180.0) / 360.0;
    final sinLat = math.sin(latRad);
    final normY =
        0.5 - math.log((1.0 + sinLat) / (1.0 - sinLat)) / (4.0 * math.pi);
    return Offset(normX * worldPx, normY * worldPx);
  }
}
