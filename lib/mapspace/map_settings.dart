// =============================================================================
// MAPSPACE — MAP SETTINGS
// =============================================================================
//
// MapSettings is the single authoritative map-state object.
// Conceptually equivalent to QgsMapSettings in QGIS.
//
// Every rendering decision is derived from this object:
//   • destinationCrs  — the CRS all layers are transformed into for rendering
//   • extent          — the current visible map rectangle (in render CRS units)
//   • outputSize      — the pixel dimensions of the map viewport
//   • dpi             — dots per inch (default 96 for screen)
//
// Derived values (computed on demand, never stored redundantly):
//   • mapUnitsPerPixel
//   • scale
//   • center
//
// All mutations go through the setX() methods, which notify listeners so the
// canvas knows exactly what changed and can decide the cheapest rebuild path.
//
// CameraUpdateCommand subtypes live here because they are pure value types that
// describe intent to change the map state — they belong to the settings layer.

import 'dart:math' as math;
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart';
import 'package:latlong2/latlong.dart';

// =============================================================================
// Value types
// =============================================================================

/// Axis-aligned bounding box in geographic or projected coordinates.
///
/// For render-CRS extents (always EPSG:4326 in the current implementation)
/// x == longitude and y == latitude.
class MapExtent {
  final double xmin;
  final double ymin;
  final double xmax;
  final double ymax;

  const MapExtent({
    required this.xmin,
    required this.ymin,
    required this.xmax,
    required this.ymax,
  });

  double get width => xmax - xmin;
  double get height => ymax - ymin;

  LatLng get center => LatLng((ymin + ymax) / 2, (xmin + xmax) / 2);

  /// Approximate ground distance across this extent at its center latitude.
  ///
  /// Extents in the current map renderer use EPSG:4326 coordinates.
  double get widthMeters {
    final longitudeSpan = width.abs();
    final wrappedSpan = longitudeSpan >= 360
        ? 360.0
        : longitudeSpan > 180
        ? 360 - longitudeSpan
        : longitudeSpan;
    final latitudeRadians = center.latitude * math.pi / 180;
    return 6371008.8 *
        math.cos(latitudeRadians).abs() *
        wrappedSpan *
        math.pi /
        180;
  }

  bool get isValid =>
      width > 1e-12 &&
      height > 1e-12 &&
      xmin.isFinite &&
      ymin.isFinite &&
      xmax.isFinite &&
      ymax.isFinite;

  /// Return a new extent expanded by [fraction] of the current size on
  /// each side (e.g. 0.05 = 5 % padding).
  MapExtent expandByFraction(double fraction) {
    final dX = width * fraction;
    final dY = height * fraction;
    return MapExtent(
      xmin: xmin - dX,
      ymin: ymin - dY,
      xmax: xmax + dX,
      ymax: ymax + dY,
    );
  }

  /// Return a new extent expanded by [pixels] screen pixels given the current
  /// [mapUnitsPerPixel].
  MapExtent expandByPixels(double pixels, double mapUnitsPerPixel) {
    final delta = pixels * mapUnitsPerPixel;
    return MapExtent(
      xmin: xmin - delta,
      ymin: ymin - delta,
      xmax: xmax + delta,
      ymax: ymax + delta,
    );
  }

  /// Merge two extents into the smallest box that contains both.
  MapExtent union(MapExtent other) => MapExtent(
        xmin: math.min(xmin, other.xmin),
        ymin: math.min(ymin, other.ymin),
        xmax: math.max(xmax, other.xmax),
        ymax: math.max(ymax, other.ymax),
      );

  /// Returns true when this extent overlaps [other] (touching edges count).
  ///
  /// The viewport candidate check uses a small safety margin so features that sit
  /// just beyond the exact camera bounds remain visible during zoom/pan.
  /// This is intentionally tiny (a small percentage of the viewport size) so the
  /// spatial-index candidate set stays tight while avoiding false negatives at
  /// the camera edge.
  bool intersects(MapExtent other,
      {double epsilon = 1e-9, double marginFraction = 0.01}) {
    final expanded = expandByFraction(marginFraction);
    return expanded.xmin <= other.xmax + epsilon &&
        expanded.xmax >= other.xmin - epsilon &&
        expanded.ymin <= other.ymax + epsilon &&
        expanded.ymax >= other.ymin - epsilon;
  }

  @override
  String toString() =>
      'MapExtent(${xmin.toStringAsFixed(6)},${ymin.toStringAsFixed(6)} → '
      '${xmax.toStringAsFixed(6)},${ymax.toStringAsFixed(6)})';
}

/// Simple axis-aligned bounding box expressed as LatLng corners.
/// Equivalent to QGIS QgsRectangle in geographic coordinates.
class LatLngBounds {
  final LatLng southwest;
  final LatLng northeast;

  const LatLngBounds({required this.southwest, required this.northeast});

  factory LatLngBounds.fromPoints(List<LatLng> points) {
    assert(points.isNotEmpty);
    double minLat = points.first.latitude;
    double maxLat = points.first.latitude;
    double minLng = points.first.longitude;
    double maxLng = points.first.longitude;
    for (final p in points) {
      if (p.latitude < minLat) minLat = p.latitude;
      if (p.latitude > maxLat) maxLat = p.latitude;
      if (p.longitude < minLng) minLng = p.longitude;
      if (p.longitude > maxLng) maxLng = p.longitude;
    }
    return LatLngBounds(
      southwest: LatLng(minLat, minLng),
      northeast: LatLng(maxLat, maxLng),
    );
  }

  MapExtent toMapExtent() => MapExtent(
        xmin: southwest.longitude,
        ymin: southwest.latitude,
        xmax: northeast.longitude,
        ymax: northeast.latitude,
      );
}

// =============================================================================
// Camera command types
// =============================================================================

/// Base class for all camera update commands.
/// Equivalent to the intent carried by QgsMapCanvas::setExtent() variants.
abstract class CameraUpdateCommand {
  const CameraUpdateCommand();
}

class CameraUpdateLatLngZoom extends CameraUpdateCommand {
  final LatLng target;
  final double zoom;
  const CameraUpdateLatLngZoom(this.target, this.zoom);
}

class CameraUpdateLatLngBounds extends CameraUpdateCommand {
  final LatLngBounds bounds;
  final double padding;
  const CameraUpdateLatLngBounds(this.bounds, this.padding);
}

class CameraUpdateBoundsWithCenter extends CameraUpdateCommand {
  final LatLngBounds bounds;
  final double padding;
  final LatLng center;
  const CameraUpdateBoundsWithCenter(this.bounds, this.padding, this.center);
}

class CameraUpdateZoomStep extends CameraUpdateCommand {
  final double delta;
  const CameraUpdateZoomStep(this.delta);
}

// =============================================================================
// CRS definition
// =============================================================================

/// Describes a Coordinate Reference System.
/// Equivalent to QgsCoordinateReferenceSystem (identifier + proj4 string).
class CrsDefinition {
  final String epsgCode;
  final String? projDefinition;

  const CrsDefinition._(this.epsgCode, [this.projDefinition]);

  static const epsg4326 = CrsDefinition._('EPSG:4326');
  static const epsg3857 = CrsDefinition._('EPSG:3857');

  static CrsDefinition fromCode(String code) {
    final up = code.toUpperCase().trim();
    if (up == 'EPSG:4326') return epsg4326;
    if (up == 'EPSG:3857') return epsg3857;
    return CrsDefinition._(up);
  }

  static CrsDefinition custom(String epsgCode, String proj4String) =>
      CrsDefinition._(epsgCode.toUpperCase().trim(), proj4String);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CrsDefinition && epsgCode == other.epsgCode;

  @override
  int get hashCode => epsgCode.hashCode;

  @override
  String toString() => epsgCode;
}

// =============================================================================
// Change flags
// =============================================================================

/// Bit-flags describing what changed in a MapSettings mutation.
/// The canvas uses these to decide the cheapest rebuild path.
class MapSettingsChange {
  static const int none = 0;
  static const int extent = 1 << 0;
  static const int outputSize = 1 << 1;
  static const int dpi = 1 << 2;
  static const int crs = 1 << 3;
  static const int zoom = 1 << 4; // derived from extent change
  static const int all = extent | outputSize | dpi | crs;
}

// =============================================================================
// MapSettings
// =============================================================================

/// Single authoritative map-configuration object.
///
/// Equivalent to QgsMapSettings — holds the destination CRS, extent, output
/// dimensions, and DPI.  All derived quantities (scale, mapUnitsPerPixel,
/// center) are computed from these four values on demand.
///
/// Extends ChangeNotifier so the canvas can react to mutations.
class MapSettings extends ChangeNotifier {
  CrsDefinition _destinationCrs;
  MapExtent? _extent;
  Size _outputSize;
  double _dpi;

  // Tracks what changed in the last notification so listeners can optimise.
  int _lastChange = MapSettingsChange.none;

  MapSettings({
    CrsDefinition? destinationCrs,
    MapExtent? extent,
    Size outputSize = Size.zero,
    double dpi = 96.0,
  })  : _destinationCrs = destinationCrs ?? CrsDefinition.epsg4326,
        // Public parameter names must remain available to other libraries.
        // ignore: prefer_initializing_formals
        _extent = extent,
        // ignore: prefer_initializing_formals
        _outputSize = outputSize,
        // ignore: prefer_initializing_formals
        _dpi = dpi;

  // ── Getters ─────────────────────────────────────────────────────────────

  CrsDefinition get destinationCrs => _destinationCrs;
  MapExtent? get extent => _extent;
  Size get outputSize => _outputSize;
  double get dpi => _dpi;

  /// Last-change bitmask — valid only during the notifyListeners() call.
  int get lastChange => _lastChange;

  bool get hasExtent =>
      _extent != null && _extent!.isValid && _outputSize != Size.zero;

  /// Map units (degrees or metres) per screen pixel.
  /// Equivalent to QgsMapSettings::mapUnitsPerPixel().
  double get mapUnitsPerPixel {
    final e = _extent;
    if (e == null || _outputSize.width <= 0) return 1.0;
    return e.width / _outputSize.width;
  }

  /// Approximate Web-Mercator zoom level derived from current state.
  /// Matches flutter_map's zoom convention so camera commands stay in sync.
  double get zoom {
    final lat = _extent?.center.latitude ?? 0.0;
    final cosLat = math.cos(lat * math.pi / 180.0).clamp(1e-9, 1.0);
    const earthCircumference = 2 * math.pi * 6378137.0;
    const tileSizePx = 256;
    final mpp = mapUnitsPerPixel;
    if (mpp <= 0) return 15.0;
    // mpp = earthCircumference * cos(lat) / (tileSizePx * 2^zoom)
    // → zoom = log2(earthCircumference * cos(lat) / (tileSizePx * mpp))
    final z =
        math.log(earthCircumference * cosLat / (tileSizePx * mpp)) / math.ln2;
    return z.clamp(0.0, 22.0);
  }

  LatLng? get center => _extent?.center;

  // ── Setters ─────────────────────────────────────────────────────────────

  void setDestinationCrs(CrsDefinition crs) {
    if (crs == _destinationCrs) return;
    _destinationCrs = crs;
    _notify(MapSettingsChange.crs);
  }

  void setExtent(MapExtent extent) {
    if (_extent != null &&
        (_extent!.xmin - extent.xmin).abs() < 1e-12 &&
        (_extent!.ymin - extent.ymin).abs() < 1e-12 &&
        (_extent!.xmax - extent.xmax).abs() < 1e-12 &&
        (_extent!.ymax - extent.ymax).abs() < 1e-12) {
      return;
    }
    _extent = extent;
    _notify(MapSettingsChange.extent | MapSettingsChange.zoom);
  }

  void setOutputSize(Size size) {
    if (size == _outputSize) return;
    _outputSize = size;
    _notify(MapSettingsChange.outputSize);
  }

  void setDpi(double dpi) {
    if ((dpi - _dpi).abs() < 0.01) return;
    _dpi = dpi;
    _notify(MapSettingsChange.dpi);
  }

  void _notify(int change) {
    _lastChange = change;
    notifyListeners();
    _lastChange = MapSettingsChange.none;
  }
}
