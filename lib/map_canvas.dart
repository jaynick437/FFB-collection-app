// =============================================================================
// MAPSPACE — MAP CANVAS
// =============================================================================
//
// MapCanvas is the top-level map widget.  It owns all map subsystems and
// exposes a backward-compatible public API so existing main.dart callers
// require no changes.
//
// Architecture (QGIS-aligned):
//   MapCanvas
//   ├── MapSettings        — single authoritative CRS/extent/size/DPI
//   ├── LayerStack         — single authoritative layer registry
//   ├── CoordinateTransform — single CRS transform pipeline
//   ├── MapRenderer        — polygon + label widget builder (cached)
//   ├── LabelEngine        — label placement + collision resolution
//   └── BasemapManager     — tile provider + connectivity
//
// Render lifecycle (state machine):
//   LAYER_DIRTY  → rebuild polygon cache + label pass + setState
//   EXTENT_DIRTY → label pass only (debounced 60ms) + setState
//   CRS_DIRTY    → clear transform cache + rebuild all + setState
//
// Startup race fix:
//   Camera commands issued before flutter_map is ready are queued in
//   _pendingCameraCommand.  _onMapReady() drains the queue.
//
// Public API preserved for main.dart:
//   • CustomMapWidget         (StatefulWidget, same constructor)
//   • CustomMapController     (animateCamera, cameraPosition, engine getter)
//   • CameraUpdate            (factories: newLatLngZoom, newLatLngBounds,
//                              newLatLngBoundsWithCenter, zoomIn, zoomOut)
//   • CameraPosition          (target, zoom)
//   • Polygon                 (widget-level selection overlay)
//   • Marker                  (teardrop collection pins)
//   • LatLng                  (re-export from latlong2)
//   • LatLngBounds            (re-export from map_settings.dart)
//
// NEW API exposed on CustomMapController (called by main.dart):
//   • zoomToFeature(layerId, featureId, {padding})
//   • zoomToLayer(layerId, {padding})
//   • zoomToFullExtent({padding})
//   • addLayer(VectorMapLayer)   — replaces engine.addLayer
//   • removeLayer(String)
//   • setLayerVisibility(String, bool)
//   • setLayerOrder(List<String>)
//   • layerStack → LayerStack   — direct access for panels/features sheet
//
// The old MapSpaceMapEngine is replaced by the five subsystem objects above.
// A thin MapSpaceMapEngine shim is provided so any code that still holds
// a reference to _mapController.engine compiles without changes.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart' as fmap;
import 'package:latlong2/latlong.dart' as ll;

import 'mapspace/basemap_manager.dart';
import 'mapspace/coordinate_transform.dart';
import 'mapspace/layer_stack.dart';
import 'mapspace/map_renderer.dart';
import 'mapspace/map_settings.dart';
import 'mapspace/multiscale_geometry_cache.dart';
import 'mapspace/render_context.dart';

// All export directives must precede any declarations in Dart.
export 'mapspace/map_settings.dart'
    show
        LatLngBounds,
        MapExtent,
        CrsDefinition,
        CameraUpdateCommand,
        CameraUpdateLatLngZoom,
        CameraUpdateLatLngBounds,
        CameraUpdateBoundsWithCenter,
        CameraUpdateZoomStep;

export 'mapspace/layer_stack.dart'
    show
        VectorMapLayer,
        VectorFeature,
        FeatureGeometry,
        FeatureGeometryType,
        LayerStyle,
        LayerLabelConfig,
        MapLayer,
        LayerType;

export 'mapspace/map_renderer.dart' show LineFeatureRef;
export 'mapspace/multiscale_geometry_cache.dart' show PlotLodTier;

// Re-export LatLng so callers keep `import 'map_canvas.dart'` working.
typedef LatLng = ll.LatLng;

// =============================================================================
// Camera types (public, backward-compatible)
// =============================================================================

class CameraPosition {
  final LatLng target;
  final double zoom;
  const CameraPosition({required this.target, this.zoom = 13.0});
}

class CameraUpdate {
  final CameraUpdateCommand _cmd;
  const CameraUpdate._(this._cmd);

  static CameraUpdate newLatLngZoom(LatLng target, double zoom) =>
      CameraUpdate._(CameraUpdateLatLngZoom(target, zoom));

  static CameraUpdate newLatLngBounds(LatLngBounds bounds, double padding) =>
      CameraUpdate._(CameraUpdateLatLngBounds(bounds, padding));

  static CameraUpdate newLatLngBoundsWithCenter(
    LatLngBounds bounds,
    double padding,
    LatLng center,
  ) => CameraUpdate._(CameraUpdateBoundsWithCenter(bounds, padding, center));

  static CameraUpdate zoomIn() =>
      const CameraUpdate._(CameraUpdateZoomStep(1.0));

  static CameraUpdate zoomOut() =>
      const CameraUpdate._(CameraUpdateZoomStep(-1.0));
}

// =============================================================================
// Widget-level overlay types (backward-compatible)
// =============================================================================

class Polygon {
  final String polygonId;
  final List<LatLng> points;
  final Color strokeColor;
  final double strokeWidth;
  final Color fillColor;
  final bool visible;

  const Polygon({
    required this.polygonId,
    required this.points,
    this.strokeColor = Colors.black,
    this.strokeWidth = 1.0,
    this.fillColor = Colors.transparent,
    this.visible = true,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is Polygon && polygonId == other.polygonId;

  @override
  int get hashCode => polygonId.hashCode;
}

class Marker {
  final String markerId;
  final LatLng position;
  final String? label;
  final VoidCallback? onTap;

  /// Pre-extracted pin color so [_rebuildUserPins] never has to parse [label].
  /// Set once by [_rebuildMarkers] in main.dart.
  final Color pinColor;

  /// Pre-extracted count string (e.g. "12") so [_rebuildUserPins] never has to
  /// run a RegExp on [label] for every zoom-bucket change.
  /// Empty string when no count is present.
  final String pinCountText;

  const Marker({
    required this.markerId,
    required this.position,
    this.label,
    this.onTap,
    this.pinColor = Colors.green,
    this.pinCountText = '',
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) || other is Marker && markerId == other.markerId;

  @override
  int get hashCode => markerId.hashCode;
}

// =============================================================================
// MapSpaceMapEngine shim
// =============================================================================
// Provides the same surface that main.dart accesses via
// _mapController.engine.XXX so existing code compiles unchanged.
// All operations delegate to the real subsystems owned by _MapCanvasState.

class MapSpaceMapEngine {
  final LayerStack layerManager; // legacy name kept
  final BasemapManager basemapManager;
  final void Function(VectorMapLayer) _addLayerFn;
  final void Function(String) _removeLayerFn;
  final void Function(String, bool) _setVisibilityFn;
  final void Function(List<String>) _setOrderFn;
  final void Function(String) _zoomToLayerFn;
  final void Function() _zoomToFullExtentFn;
  final MapSettings _settings;

  MapSpaceMapEngine._({
    required this.layerManager,
    required this.basemapManager,
    required this._settings,
    required void Function(VectorMapLayer) addLayer,
    required void Function(String) removeLayer,
    required void Function(String, bool) setVisibility,
    required void Function(List<String>) setOrder,
    required void Function(String) zoomToLayer,
    required void Function() zoomToFullExtent,
  }) : _addLayerFn = addLayer,
       _removeLayerFn = removeLayer,
       _setVisibilityFn = setVisibility,
       _setOrderFn = setOrder,
       _zoomToLayerFn = zoomToLayer,
       _zoomToFullExtentFn = zoomToFullExtent;

  void addLayer(VectorMapLayer layer) => _addLayerFn(layer);
  void removeLayer(String id) => _removeLayerFn(id);
  void setLayerVisibility(String id, bool visible) =>
      _setVisibilityFn(id, visible);
  void setLayerOrder(List<String> ids) => _setOrderFn(ids);
  void zoomToLayerExtent(String id, {double padding = 40.0}) =>
      _zoomToLayerFn(id);
  void zoomToFullExtent({double padding = 40.0}) => _zoomToFullExtentFn();

  String get destinationCrs => _settings.destinationCrs.epsgCode;
  MapExtent? get extent => _settings.extent;
  double get zoom => _settings.zoom;
  LatLng? get center => _settings.center;
}

// =============================================================================
// CustomMapController
// =============================================================================

class CustomMapController {
  _MapCanvasState? _state;
  CameraPosition? _lastPosition;

  CameraPosition? get cameraPosition => _lastPosition;

  /// Shim engine — provides legacy main.dart API.
  MapSpaceMapEngine? get engine => _state?._engine;

  /// Direct access to the layer stack for features panel etc.
  LayerStack? get layerStack => _state?._layerStack;

  void _attach(_MapCanvasState state) => _state = state;

  void dispose() => _state = null;

  void _updatePosition(CameraPosition pos) => _lastPosition = pos;

  // ── Camera animation ─────────────────────────────────────────────────────

  Future<void> animateCamera(CameraUpdate update) async {
    _state?._executeCameraCommand(update._cmd);
  }

  // ── Navigation API (new, also callable from main.dart via engine shim) ───

  void zoomToFeature(
    String layerId,
    String featureId, {
    double padding = 40.0,
  }) => _state?._zoomToFeature(layerId, featureId, padding: padding);

  void zoomToLayer(String layerId, {double padding = 40.0}) =>
      _state?._zoomToLayer(layerId, padding: padding);

  void zoomToFullExtent({double padding = 40.0}) =>
      _state?._zoomToFullExtent(padding: padding);

  // ── Layer management ─────────────────────────────────────────────────────

  void addLayer(VectorMapLayer layer) => _state?._addLayer(layer);
  void removeLayer(String id) => _state?._removeLayer(id);
  void setLayerVisibility(String id, bool visible) =>
      _state?._setLayerVisibility(id, visible);
  void setLayerOrder(List<String> ids) => _state?._setLayerOrder(ids);

  /// Refresh only the dynamic line styling for features whose appearance has
  /// changed (for example road condition colors). This reuses the already-cached
  /// static geometry and avoids a full polygon rebuild on status-only updates.
  void triggerRender() => _state?._refreshDynamicLineStyles();
}

// =============================================================================
// CustomMapWidget
// =============================================================================

class CustomMapWidget extends StatefulWidget {
  final CameraPosition initialCameraPosition;
  final Set<Polygon> polygons; // widget-level selection overlay
  final Set<Marker> markers; // teardrop collection pins
  final Function(CustomMapController)? onMapCreated;
  final Function(CameraPosition)? onCameraMove;
  final Function(LatLng)? onLongPress;
  final bool myLocationEnabled;

  /// A [ValueListenable] that emits the current GPS location.
  /// The canvas subscribes internally and repaints only the location dot
  /// layer — no parent setState is required for location updates.
  /// Pass null when location is disabled.
  final ValueListenable<LatLng?>? locationNotifier;

  final void Function(
    String layerId,
    String featureId,
    Map<String, dynamic> properties,
  )?
  onFeatureTap;

  /// Optional callback that resolves a per-feature stroke color for line layers.
  ///
  /// Called once per render pass for each line-geometry layer with the layer id
  /// and a list of all feature ids in that layer.  Returns a map of
  /// featureId → Color for any features that need a non-default color.
  /// Features absent from the returned map use the layer's default strokeColor.
  ///
  /// Used by main.dart to pass road condition colors without coupling the
  /// canvas to RoadConditionService.
  final Map<String, Color> Function(String layerId, List<String> featureIds)?
  lineFeatureColorResolver;

  /// Optional callback that resolves a per-feature buffer (halo) color.
  ///
  /// Same contract as [lineFeatureColorResolver].  When a feature id is present
  /// in the returned map, a wider semi-transparent stroke is drawn beneath the
  /// main line to create a glow/buffer effect (poor = yellow halo,
  /// critical = red halo).  Features absent from the map get no buffer.
  final Map<String, Color> Function(String layerId, List<String> featureIds)?
  lineFeatureBufferColorResolver;

  const CustomMapWidget({
    super.key,
    required this.initialCameraPosition,
    this.polygons = const {},
    this.markers = const {},
    this.onMapCreated,
    this.onCameraMove,
    this.onLongPress,
    this.myLocationEnabled = false,
    this.locationNotifier,
    this.onFeatureTap,
    this.lineFeatureColorResolver,
    this.lineFeatureBufferColorResolver,
  });

  @override
  State<CustomMapWidget> createState() => _MapCanvasState();
}

// =============================================================================
// _MapCanvasState
// =============================================================================

class _MapCanvasState extends State<CustomMapWidget> {
  // ── Subsystems ────────────────────────────────────────────────────────────
  late final MapSettings _mapSettings;
  late final LayerStack _layerStack;
  late final CoordinateTransform _transform;
  late final MapRenderer _renderer;
  late final BasemapManager _basemapManager;

  // ── Multiscale LOD cache ──────────────────────────────────────────────────
  // Holds pre-filtered feature lists for each (layerId, PlotLodTier) pair.
  // Background-built via compute(); never blocks the UI thread.
  // The canvas falls back to full geometry until the cache is ready.
  late final MultiScaleGeometryCache _lodCache;

  // The LOD tier that was active on the last polygon rebuild.
  // A change here is the only camera-driven event that forces a polygon rebuild.
  PlotLodTier _activeLodTier = PlotLodTier.full;

  // flutter_map controller
  late final fmap.MapController _fmController;

  // Public controller (handed to main.dart via onMapCreated)
  final CustomMapController _controller = CustomMapController();

  // Engine shim (provides legacy API surface)
  late final MapSpaceMapEngine _engine;

  // ── Render state ──────────────────────────────────────────────────────────
  bool _mapReady = false;
  CameraUpdateCommand? _pendingCameraCommand;

  // Built lists handed to flutter_map
  List<fmap.Polygon> _fmEnginePolygons = const [];
  List<fmap.Polygon> _fmOverlayPolygons = const []; // selection highlight
  List<fmap.Polyline> _fmEnginePolylines = const []; // road lines
  List<fmap.Polyline> _fmEngineBufferPolylines =
      const []; // solid buffer halos (poor/critical roads)
  bool _roadsVisible = true;
  List<fmap.Marker> _fmUserPins = const [];
  List<EngineFeatureRef> _featureRefs = const [];
  List<LineFeatureRef> _lineFeatureRefs = const []; // line hit-test refs

  // Dynamic road style updates should not force the entire map geometry to be
  // rebuilt. These caches keep the previous override map so we can detect when
  // only the visual state has changed and refresh just the polyline layers.
  //
  // _lastLineColorOverrides  — per-feature stroke-color overrides (poor/critical)
  // _lastLineBufferOverrides — per-feature buffer-halo overrides (poor/critical)
  //
  // The two maps drive separate PolylineLayer widgets:
  //   _fmEnginePolylines       → road strokes, always cacheable
  //   _fmEngineBufferPolylines → solid halos, rebuilt only on condition change
  Map<String, Color>? _lastLineColorOverrides;
  Map<String, Color>? _lastLineBufferOverrides;

  // Debounce for zoom-triggered pin rebuilds.
  Timer? _pinZoomDebounce;
  static const _kPinZoomDebounce = Duration(milliseconds: 150);
  // Road visibility follows horizontal ground distance across the viewport.
  static const _kRoadVisibilityWidthMeters = 5000.0;

  double? _pinCameraZoom;
  double? _pinCameraZoomBucket;

  // ── Pin list cache ────────────────────────────────────────────────────────
  // Guards _rebuildUserPins() so it allocates nothing when both the marker set
  // identity and the zoom bucket are unchanged (common during rapid pan/zoom).
  double _lastPinZoomBucket = -1.0;
  Set<Marker>? _lastPinMarkersSource; // identity-compared, not value-compared
  Set<Polygon>? _lastOverlayPolygonsSource;

  // Last camera zoom bucket processed for polygon and pin updates.
  double _lastCameraZoomBucket = -1.0;

  // Cached location dot position — updated via locationNotifier subscription.
  // Only _rebuildLocationDot() calls setState; the rest of the canvas is
  // not touched on GPS updates.
  LatLng? _currentLocation;

  // ── Lifecycle ─────────────────────────────────────────────────────────────

  @override
  void initState() {
    super.initState();

    _mapSettings = MapSettings(
      destinationCrs: CrsDefinition.epsg4326,
      outputSize: Size.zero,
      dpi: 96.0,
    );
    _layerStack = LayerStack();
    _transform = CoordinateTransform();
    _renderer = MapRenderer();
    _basemapManager = BasemapManager();
    _fmController = fmap.MapController();

    // Wire the LOD cache so it triggers a polygon rebuild when background
    // generation completes.  The callback is always called on the UI thread
    // by MultiScaleGeometryCache after compute() returns.
    _lodCache = MultiScaleGeometryCache();
    _lodCache.onCacheReady = () {
      if (mounted) _buildPolygons();
    };

    // Build shim engine that delegates to this state.
    _engine = MapSpaceMapEngine._(
      layerManager: _layerStack,
      basemapManager: _basemapManager,
      settings: _mapSettings,
      addLayer: _addLayer,
      removeLayer: _removeLayer,
      setVisibility: _setLayerVisibility,
      setOrder: _setLayerOrder,
      zoomToLayer: (id) => _zoomToLayer(id),
      zoomToFullExtent: () => _zoomToFullExtent(),
    );

    _controller._attach(this);

    _mapSettings.addListener(_onSettingsChanged);
    _layerStack.addListener(_onLayerStackChanged);
    _basemapManager.addListener(_onBasemapChanged);

    // Subscribe to the location notifier so only the dot layer repaints
    // on GPS updates — no parent setState required.
    _currentLocation = widget.locationNotifier?.value;
    widget.locationNotifier?.addListener(_onLocationChanged);

    // Build initial overlay polygons from the provided widget.polygons
    _rebuildOverlayPolygons();
  }

  @override
  void didUpdateWidget(CustomMapWidget old) {
    super.didUpdateWidget(old);
    // Re-subscribe if the notifier instance changed (rare).
    if (!identical(widget.locationNotifier, old.locationNotifier)) {
      old.locationNotifier?.removeListener(_onLocationChanged);
      _currentLocation = widget.locationNotifier?.value;
      widget.locationNotifier?.addListener(_onLocationChanged);
    }
    if (!identical(widget.polygons, old.polygons)) {
      _rebuildOverlayPolygons();
    }
    if (!identical(widget.markers, old.markers)) {
      _rebuildUserPins();
    }
  }

  @override
  void dispose() {
    widget.locationNotifier?.removeListener(_onLocationChanged);
    _pinZoomDebounce?.cancel();
    _mapSettings.removeListener(_onSettingsChanged);
    _layerStack.removeListener(_onLayerStackChanged);
    _basemapManager.removeListener(_onBasemapChanged);
    _lodCache.onCacheReady = null; // prevent callback after widget is gone
    _controller.dispose();
    _fmController.dispose();
    _layerStack.dispose();
    _basemapManager.dispose();
    super.dispose();
  }

  // ── Settings / layer / basemap change handlers ────────────────────────────

  void _onSettingsChanged() {
    final change = _mapSettings.lastChange;
    if (change & MapSettingsChange.crs != 0) {
      _transform.clearCache();
      _renderer.invalidateAll();
      _lodCache.invalidateAll();
      _triggerFullRender();
    } else if (change & MapSettingsChange.extent != 0 ||
        change & MapSettingsChange.zoom != 0) {
      final extent = _mapSettings.extent;
      final roadsVisible =
          extent == null || extent.widthMeters <= _kRoadVisibilityWidthMeters;
      if (roadsVisible != _roadsVisible) {
        _roadsVisible = roadsVisible;
        if (mounted) setState(() {});
      }

      // Compute new 0.5-step zoom bucket for pin-size decisions.
      final newBucket = (_mapSettings.zoom * 2).round() / 2;
      final bucketChanged = newBucket != _lastCameraZoomBucket;

      // Compute new LOD tier for polygon rendering.
      final newTier = PlotLodTier.forZoom(_mapSettings.zoom);
      final tierChanged = newTier != _activeLodTier;

      if (tierChanged) {
        // Tier boundary crossed: update the active tier and force a polygon
        // rebuild so the new tier's cached feature set is used immediately.
        _activeLodTier = newTier;
        _lastCameraZoomBucket = newBucket;
        _buildPolygons();
      } else if (bucketChanged) {
        // Within the same tier, check only the label-visibility boundary.
        _lastCameraZoomBucket = newBucket;
        final ctx = _renderContext();
        if (ctx != null &&
            _renderer.needsPolygonRebuild(ctx, activeTier: newTier)) {
          _buildPolygons();
        }
      }
      // Pan updates and changes within the same tier reuse cached feature lists.
      // Only a tier, layer, or style change rebuilds map geometry.
    } else if (change & MapSettingsChange.outputSize != 0) {
      _triggerFullRender();
    }
  }

  void _onLayerStackChanged() {
    // Any layer mutation is a full polygon + label rebuild.
    _triggerFullRender();
    // After the first real layer load, zoom to full extent.
    if (_mapReady) {
      _zoomToFullExtent();
    } else {
      // Queue the zoom for when the map is ready.
      _pendingCameraCommand = null; // will be replaced by fullExtent below
    }
  }

  void _onBasemapChanged() {
    if (mounted) setState(() {});
  }

  /// Called when the location notifier emits a new GPS position.
  /// Only updates [_currentLocation] and calls setState — the polygon,
  /// polyline, and marker lists are untouched, so flutter_map only
  /// redraws the location dot CircleLayer.
  void _onLocationChanged() {
    if (!mounted) return;
    final next = widget.locationNotifier?.value;
    if (next == _currentLocation) return;
    setState(() => _currentLocation = next);
  }

  // ── Render triggers ───────────────────────────────────────────────────────

  void _triggerFullRender() {
    if (!mounted) return;
    _lastCameraZoomBucket = -1.0;
    _lastPinZoomBucket = -1.0; // force next _rebuildUserPins unconditionally
    // Recompute the active tier from the current zoom so the first polygon
    // build after a CRS/layer change uses the correct LOD.
    _activeLodTier = PlotLodTier.forZoom(_mapSettings.zoom);
    _buildPolygons();
  }

  Map<String, Color>? _resolveLineColorOverrides(RenderContext ctx) {
    final resolver = widget.lineFeatureColorResolver;
    if (resolver == null) return null;

    final combined = <String, Color>{};
    for (final layer in ctx.visibleLayers) {
      if (layer is! VectorMapLayer) continue;
      if (layer.geometryType != FeatureGeometryType.line) continue;
      final ids = layer.features.map((f) => f.id).toList();
      combined.addAll(resolver(layer.id, ids));
    }
    return combined.isEmpty ? null : combined;
  }

  Map<String, Color>? _resolveLineBufferOverrides(RenderContext ctx) {
    final resolver = widget.lineFeatureBufferColorResolver;
    if (resolver == null) return null;

    final combined = <String, Color>{};
    for (final layer in ctx.visibleLayers) {
      if (layer is! VectorMapLayer) continue;
      if (layer.geometryType != FeatureGeometryType.line) continue;
      final ids = layer.features.map((f) => f.id).toList();
      combined.addAll(resolver(layer.id, ids));
    }
    return combined.isEmpty ? null : combined;
  }

  static bool _colorMapsEqual(Map<String, Color>? a, Map<String, Color>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return a == b;
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (b[entry.key] != entry.value) return false;
    }
    return true;
  }

  void _refreshDynamicLineStyles() {
    final ctx = _renderContext();
    if (ctx == null) return;

    final colorOverrides = _resolveLineColorOverrides(ctx);
    final bufferOverrides = _resolveLineBufferOverrides(ctx);
    if (_colorMapsEqual(_lastLineColorOverrides, colorOverrides) &&
        _colorMapsEqual(_lastLineBufferOverrides, bufferOverrides)) {
      return;
    }

    // Phase 3: dashed road layer — never contains buffer halos.
    // Cached in MapRenderer._lineCache regardless of condition state.
    final lines = _renderer.buildPolylines(
      ctx,
      featureColorOverrides: colorOverrides,
    );

    // Phase 3: solid buffer halo layer — separate cache, rebuilt only on
    // condition change. Returns const [] when no conditions are set.
    final bufferLines = _renderer.buildBufferPolylines(
      ctx,
      featureBufferOverrides: bufferOverrides,
    );

    if (!mounted) return;
    setState(() {
      _fmEnginePolylines = lines;
      _fmEngineBufferPolylines = bufferLines;
      _lastLineColorOverrides = colorOverrides;
      _lastLineBufferOverrides = bufferOverrides;
    });
  }

  void _buildPolygons() {
    final ctx = _renderContext();
    if (ctx == null) {
      if (mounted) setState(() {});
      return;
    }

    final polys = _renderer.buildPolygons(
      ctx,
      lodCache: _lodCache,
      activeTier: _activeLodTier,
    );
    final refs = _renderer.buildFeatureRefs(ctx);
    final lineRefs = _renderer.buildLineRefs(ctx);

    final colorOverrides = _resolveLineColorOverrides(ctx);
    final bufferOverrides = _resolveLineBufferOverrides(ctx);

    // Phase 3: build dashed roads and buffer halos as separate lists.
    final lines = _renderer.buildPolylines(
      ctx,
      featureColorOverrides: colorOverrides,
    );
    final bufferLines = _renderer.buildBufferPolylines(
      ctx,
      featureBufferOverrides: bufferOverrides,
    );

    if (mounted) {
      setState(() {
        _fmEnginePolygons = polys;
        _fmEnginePolylines = lines;
        _fmEngineBufferPolylines = bufferLines;
        _featureRefs = refs;
        _lineFeatureRefs = lineRefs;
        _lastLineColorOverrides = colorOverrides;
        _lastLineBufferOverrides = bufferOverrides;
      });
    }
  }

  void _scheduleZoomPinRebuild() {
    _pinZoomDebounce?.cancel();
    _pinZoomDebounce = Timer(_kPinZoomDebounce, () {
      _rebuildUserPins();
    });
  }

  RenderContext? _renderContext() => RenderContext.create(
    settings: _mapSettings,
    layerStack: _layerStack,
    transform: _transform,
    renderCrs: CrsDefinition.epsg4326,
  );

  // ── Map ready callback ────────────────────────────────────────────────────

  void _onMapReady() {
    _mapReady = true;
    final cameraZoom = _fmController.camera.zoom;
    _pinCameraZoom = cameraZoom;
    _pinCameraZoomBucket = (cameraZoom * 4).round() / 4;
    _scheduleZoomPinRebuild();
    _controller._attach(this);
    widget.onMapCreated?.call(_controller);

    // Capture the viewport size now that flutter_map has a layout.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final box = context.findRenderObject() as RenderBox?;
      if (box != null && box.hasSize) {
        _mapSettings.setOutputSize(box.size);
      }
      // Drain any pending camera command that arrived before map was ready.
      final pending = _pendingCameraCommand;
      if (pending != null) {
        _pendingCameraCommand = null;
        _executeCameraCommand(pending);
      } else if (_layerStack.layers.isNotEmpty) {
        // If layers are already loaded, zoom to show them.
        _zoomToFullExtent();
      }
    });
  }

  // ── Camera execution ──────────────────────────────────────────────────────

  void _executeCameraCommand(CameraUpdateCommand cmd) {
    if (!_mapReady) {
      // Queue the most recent command; it will fire from _onMapReady.
      _pendingCameraCommand = cmd;
      return;
    }
    try {
      if (cmd is CameraUpdateLatLngZoom) {
        _fmController.move(cmd.target, cmd.zoom);
      } else if (cmd is CameraUpdateLatLngBounds) {
        _fmController.fitCamera(
          fmap.CameraFit.bounds(
            bounds: fmap.LatLngBounds(
              cmd.bounds.southwest,
              cmd.bounds.northeast,
            ),
            padding: EdgeInsets.all(cmd.padding),
          ),
        );
      } else if (cmd is CameraUpdateBoundsWithCenter) {
        _fmController.fitCamera(
          fmap.CameraFit.bounds(
            bounds: fmap.LatLngBounds(
              cmd.bounds.southwest,
              cmd.bounds.northeast,
            ),
            padding: EdgeInsets.all(cmd.padding),
          ),
        );
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!_mapReady) return;
          final zoom = _fmController.camera.zoom;
          _fmController.move(cmd.center, zoom);
        });
      } else if (cmd is CameraUpdateZoomStep) {
        final next = (_fmController.camera.zoom + cmd.delta).clamp(0.0, 22.0);
        _fmController.move(_fmController.camera.center, next);
      }
    } catch (e) {
      debugPrint('[MapCanvas] Camera command failed: $e');
    }
  }

  // ── Navigation: zoomToFeature / zoomToLayer / zoomToFullExtent ───────────

  /// Zoom to a single feature within a named layer.
  /// Equivalent to QgsMapCanvas::setExtent(feature.geometry().boundingBox()).
  void _zoomToFeature(
    String layerId,
    String featureId, {
    double padding = 40.0,
  }) {
    final layer = _layerStack.vectorLayerById(layerId);
    if (layer == null) {
      debugPrint('[MapCanvas] zoomToFeature: layer "$layerId" not found');
      return;
    }
    final feature = layer.featureById(featureId);
    if (feature == null) {
      debugPrint(
        '[MapCanvas] zoomToFeature: feature "$featureId" not found in "$layerId"',
      );
      return;
    }
    final srcExtent = feature.geometry.bounds;
    if (srcExtent == null || !srcExtent.isValid) {
      debugPrint('[MapCanvas] zoomToFeature: empty geometry for "$featureId"');
      return;
    }
    // Transform extent from source CRS to render CRS.
    final renderExtent = _transform.transformExtent(
      layer.sourceCrs,
      CrsDefinition.epsg4326,
      srcExtent,
    );
    _fitExtent(renderExtent, padding);
  }

  /// Zoom to the combined extent of all features in a named layer.
  /// Equivalent to QgsMapCanvas::setExtent(layer->extent()).
  void _zoomToLayer(String layerId, {double padding = 40.0}) {
    final layer = _layerStack.vectorLayerById(layerId);
    if (layer == null) {
      debugPrint('[MapCanvas] zoomToLayer: layer "$layerId" not found');
      return;
    }
    final srcExtent = layer.extent;
    if (srcExtent == null || !srcExtent.isValid) {
      debugPrint('[MapCanvas] zoomToLayer: empty extent for "$layerId"');
      return;
    }
    final renderExtent = _transform.transformExtent(
      layer.sourceCrs,
      CrsDefinition.epsg4326,
      srcExtent,
    );
    _fitExtent(renderExtent, padding);
  }

  /// Zoom to the combined extent of all visible layers.
  /// Equivalent to QgsMapCanvas::zoomToFullExtent().
  void _zoomToFullExtent({double padding = 40.0}) {
    MapExtent? combined;
    for (final layer in _layerStack.visibleLayers) {
      if (layer is! VectorMapLayer) continue;
      final srcExtent = layer.extent;
      if (srcExtent == null || !srcExtent.isValid) continue;
      // Transform each layer's extent to render CRS before merging.
      final renderExtent = _transform.transformExtent(
        layer.sourceCrs,
        CrsDefinition.epsg4326,
        srcExtent,
      );
      combined = combined == null ? renderExtent : combined.union(renderExtent);
    }
    if (combined == null || !combined.isValid) {
      debugPrint('[MapCanvas] zoomToFullExtent: no valid extents found');
      return;
    }
    _fitExtent(combined, padding);
  }

  /// Internal: apply padding to [extent] and issue the camera command.
  /// Single shared pipeline for all three zoom operations.
  void _fitExtent(MapExtent extent, double padding) {
    if (!extent.isValid) return;
    final bounds = LatLngBounds(
      southwest: LatLng(extent.ymin, extent.xmin),
      northeast: LatLng(extent.ymax, extent.xmax),
    );
    _executeCameraCommand(CameraUpdateLatLngBounds(bounds, padding));
  }

  // ── Layer management (called by shim and directly) ────────────────────────

  void _addLayer(VectorMapLayer layer) {
    _renderer.invalidateLayer(layer.id);
    _lodCache.invalidateLayer(layer.id);
    _layerStack.addLayer(layer);
    // Schedule background LOD build after the layer is registered.
    // The cache will not be ready until the build completes; _buildPolygons
    // falls back to full geometry in the meantime.
    if (layer.geometryType == FeatureGeometryType.polygon) {
      _lodCache.scheduleBuild(layer, mpp: _mapSettings.mapUnitsPerPixel);
    }
    // _onLayerStackChanged fires automatically via listener.
  }

  void _removeLayer(String id) {
    _renderer.invalidateLayer(id);
    _lodCache.invalidateLayer(id);
    _layerStack.removeLayer(id);
  }

  void _setLayerVisibility(String id, bool visible) {
    _renderer.invalidateLayer(id);
    _lodCache.invalidateLayer(id);
    _layerStack.setVisibility(id, visible);
  }

  void _setLayerOrder(List<String> ids) {
    _renderer.invalidateAll();
    _lodCache.invalidateAll();
    _layerStack.setOrder(ids);
  }

  // ── Overlay polygon rebuild (widget-level selection highlight) ────────────

  void _rebuildOverlayPolygons() {
    if (identical(_lastOverlayPolygonsSource, widget.polygons)) return;
    _lastOverlayPolygonsSource = widget.polygons;

    final out = <fmap.Polygon>[];
    for (final p in widget.polygons) {
      if (!p.visible || p.points.isEmpty) continue;
      out.add(
        fmap.Polygon(
          points: p.points,
          color: p.fillColor,
          borderColor: p.strokeColor,
          borderStrokeWidth: p.strokeWidth.clamp(0.0, 100.0),
        ),
      );
    }
    if (mounted) {
      setState(() => _fmOverlayPolygons = List.unmodifiable(out));
    } else {
      _fmOverlayPolygons = List.unmodifiable(out);
    }
  }

  // ── User pins (collection markers) ───────────────────────────────────────

  void _rebuildUserPins() {
    final settingsZoom = _mapSettings.zoom;
    final cameraZoom = _pinCameraZoom;
    debugPrint(
      '[PIN_CAL] _rebuildUserPins entered '
      'settingsZoom=${settingsZoom.toStringAsFixed(3)} '
      'cameraZoom=${cameraZoom?.toStringAsFixed(3) ?? 'unavailable'}',
    );

    // Use the reference zoom until the first camera callback.
    final zoomBucket = _pinCameraZoomBucket ?? 17.0;

    // Cache guard: if neither the marker set nor the zoom bucket changed,
    // the existing _fmUserPins list is still correct — skip all allocations.
    if (identical(_lastPinMarkersSource, widget.markers) &&
        _lastPinZoomBucket == zoomBucket) {
      return;
    }
    _lastPinMarkersSource = widget.markers;
    _lastPinZoomBucket = zoomBucket;

    // Geometry — computed once for the whole set, not per-marker.
    final r = _pinRadius(zoomBucket);
    final pinW = r * 2 + 4;
    final pinH = r * 2 + r + 4; // circle diameter + tail length + padding
    // TEMPORARY calibration print — remove after logging the three views.
    debugPrint(
      '[PIN_CAL] settingsZoom=${settingsZoom.toStringAsFixed(3)} '
      'cameraZoom=${cameraZoom?.toStringAsFixed(3) ?? 'unavailable'} '
      'bucket=$zoomBucket  r=${r.toStringAsFixed(3)} '
      'pinW=${pinW.toStringAsFixed(2)} pinH=${pinH.toStringAsFixed(2)}',
    );

    final pins = widget.markers.map((m) {
      // Use pre-extracted display fields — no string parsing per zoom change.
      return fmap.Marker(
        key: ValueKey(m.markerId),
        point: m.position,
        width: pinW,
        height: pinH,
        alignment: Alignment.topCenter,
        rotate: false,
        child: GestureDetector(
          onTap: m.onTap,
          behavior: HitTestBehavior.opaque,
          child: RepaintBoundary(
            child: CustomPaint(
              size: Size(pinW, pinH),
              isComplex: true,
              willChange: false,
              painter: _TearDropPainter(
                color: m.pinColor,
                radius: r,
                countText: m.pinCountText,
              ),
            ),
          ),
        ),
      );
    }).toList();

    if (mounted) setState(() => _fmUserPins = List.unmodifiable(pins));
  }

  // ── Scale helpers ─────────────────────────────────────────────────────────

  /// Returns the teardrop circle radius (px) for a camera zoom level.
  static double _pinRadius(double zoom) {
    const kMarkerRefZoom = 17.0;
    const kMarkerRefRadius = 9.0;
    const kMarkerZoomExp = 1.0;
    const kMarkerMinScale = 0.3;
    final scale = math
        .pow(2, kMarkerZoomExp * (zoom - kMarkerRefZoom))
        .clamp(kMarkerMinScale, 1.0)
        .toDouble();
    return kMarkerRefRadius * scale;
  }

  // ── Feature tap hit-testing ───────────────────────────────────────────────

  static bool _pointInRing(LatLng pt, List<LatLng> ring) {
    if (ring.length < 3) return false;
    bool inside = false;
    for (var i = 0, j = ring.length - 1; i < ring.length; j = i++) {
      final xi = ring[i].longitude, yi = ring[i].latitude;
      final xj = ring[j].longitude, yj = ring[j].latitude;
      if (((yi > pt.latitude) != (yj > pt.latitude)) &&
          (pt.longitude <
              (xj - xi) * (pt.latitude - yi) / (yj - yi + 1e-15) + xi)) {
        inside = !inside;
      }
    }
    return inside;
  }

  void _hitTestFeature(LatLng tapped) {
    final onTap = widget.onFeatureTap;
    if (onTap == null) return;
    // Engine polylines are painted above polygons, so check line proximity
    // first and only fall through to plot hit-testing when no line was hit.
    if (_hitTestLineFeature(tapped, onTap)) return;

    for (final ref in _featureRefs.reversed) {
      for (final ring in ref.rings) {
        if (_pointInRing(tapped, ring)) {
          onTap(ref.layerId, ref.featureId, ref.properties);
          return;
        }
      }
    }
  }

  // Geographic tap tolerance for line features: ~0.00012° ≈ 13 m at equator.
  // At zoom 16 this corresponds to roughly 8–10 logical pixels — comfortable
  // finger target without accidentally selecting adjacent parallel roads.
  static const double _kLineTolDeg = 0.00012;

  /// Returns the squared point-to-segment distance in geographic degrees²,
  /// applying a cos(lat) correction so east–west and north–south distances
  /// are treated consistently (equirectangular approximation).
  static double _ptSegDistSq(
    double px,
    double py, // tap point (lng, lat)
    double ax,
    double ay, // segment start
    double bx,
    double by, // segment end
    double cosLat,
  ) {
    final dxAB = (bx - ax) * cosLat;
    final dyAB = by - ay;
    final lenSq = dxAB * dxAB + dyAB * dyAB;
    if (lenSq == 0) {
      final dx = (px - ax) * cosLat;
      final dy = py - ay;
      return dx * dx + dy * dy;
    }
    final t = (((px - ax) * cosLat * dxAB) + ((py - ay) * dyAB)) / lenSq;
    final tc = t.clamp(0.0, 1.0);
    final cx = ax + tc * (bx - ax);
    final cy = ay + tc * (by - ay);
    final dx = (px - cx) * cosLat;
    final dy = py - cy;
    return dx * dx + dy * dy;
  }

  bool _hitTestLineFeature(
    LatLng tapped,
    void Function(String, String, Map<String, dynamic>) onTap,
  ) {
    const tolSq = _kLineTolDeg * _kLineTolDeg;
    final px = tapped.longitude;
    final py = tapped.latitude;
    // cos(lat) correction for the equirectangular distance approximation.
    final cosLat = math.cos(py * math.pi / 180.0);

    // Walk line refs from topmost z-order (last in list = highest z-index).
    for (final ref in _lineFeatureRefs.reversed) {
      if (!_roadsVisible && ref.layerId == 'roads') continue;
      for (final seg in ref.segments) {
        for (var i = 0; i < seg.length - 1; i++) {
          final distSq = _ptSegDistSq(
            px,
            py,
            seg[i].longitude,
            seg[i].latitude,
            seg[i + 1].longitude,
            seg[i + 1].latitude,
            cosLat,
          );
          if (distSq <= tolSq) {
            onTap(ref.layerId, ref.featureId, ref.properties);
            return true;
          }
        }
      }
    }
    return false;
  }

  // ── Build ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final basemap = _basemapManager.currentBasemap;
    final bmEnabled = _basemapManager.basemapEnabled;
    final bmUnavailable = _basemapManager.basemapUnavailable;
    // Capture non-null tile provider separately so Dart null-promotes cleanly.
    final tileProvider =
        (basemap != null &&
            basemap.id != 'NONE' &&
            bmEnabled &&
            !bmUnavailable &&
            basemap.isTileProvider)
        ? basemap
        : null;
    final showTile = tileProvider != null;

    return LayoutBuilder(
      builder: (ctx, constraints) {
        // Keep MapSettings.outputSize in sync with actual widget size.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final sz = Size(constraints.maxWidth, constraints.maxHeight);
          if (sz != _mapSettings.outputSize && sz != Size.zero) {
            _mapSettings.setOutputSize(sz);
          }
        });

        final children = <Widget>[];

        if (!showTile) {
          children.add(
            Positioned.fill(child: ColoredBox(color: Colors.grey.shade300)),
          );
        }
        if (tileProvider != null) {
          children.add(
            fmap.TileLayer(
              key: ValueKey('tile_${tileProvider.id}'),
              urlTemplate: tileProvider.urlTemplate,
              subdomains: tileProvider.subdomains,
              minNativeZoom: tileProvider.minZoom.toInt(),
              maxNativeZoom: tileProvider.maxZoom.toInt(),
              maxZoom: tileProvider.maxZoom,
              userAgentPackageName:
                  tileProvider.userAgentPackageName ??
                  'com.example.fruit_collection',
            ),
          );
        }

        // 2. Engine polygon layers (GeoJSON features)
        //
        children.add(
          fmap.PolygonLayer(
            key: const ValueKey('engine_poly'),
            polygons: _fmEnginePolygons,
            polygonCulling: true,
            polygonLabels: true,
            drawLabelsLast: true,
            simplificationTolerance: 0,
          ),
        );

        // 3. Widget-level overlay (selection highlight)
        if (_fmOverlayPolygons.isNotEmpty) {
          children.add(
            fmap.PolygonLayer(
              key: const ValueKey('overlay_poly'),
              polygons: _fmOverlayPolygons,
              polygonCulling: true,
              polygonLabels: false,
              simplificationTolerance: 0,
            ),
          );
        }

        // 4. Engine polyline layers (road/line features)
        //
        // Split into two PolylineLayer widgets (Phase 3 performance fix):
        //
        //   4a. Condition halos (solid, wide) — visible at every scale and
        //       rendered below road strokes when those are visible.
        //       Only emitted for poor/critical roads; cached until conditions
        //       change.
        //       simplificationTolerance: 0.0 — few features, no benefit needed.
        //
        //   4b. Road lines — hidden when viewport width exceeds 5 km.
        //       All source geometry and hit-test references remain intact.
        //       Served from MapRenderer._lineCache on every pan frame.
        //       The renderer removes only near-collinear vertices. Flutter Map
        //       performs no additional tolerance-based simplification, so bends
        //       and complex geometry remain intact.
        if (_fmEngineBufferPolylines.isNotEmpty) {
          children.add(
            fmap.PolylineLayer(
              key: const ValueKey('engine_buffers'),
              polylines: _fmEngineBufferPolylines,
              cullingMargin: 20,
              simplificationTolerance: 0,
            ),
          );
        }

        if (_roadsVisible && _fmEnginePolylines.isNotEmpty) {
          children.add(
            fmap.PolylineLayer(
              key: const ValueKey('engine_lines'),
              polylines: _fmEnginePolylines,
              cullingMargin: 20,
              simplificationTolerance: 0,
            ),
          );
        }

        // 5. (labels are now drawn by PolygonLayer directly)

        // 6. User teardrop pins
        if (_fmUserPins.isNotEmpty) {
          children.add(
            fmap.MarkerLayer(
              key: const ValueKey('user_pins'),
              markers: _fmUserPins,
              rotate: false,
            ),
          );
        }

        // 7. My-location blue dot
        if (widget.myLocationEnabled && _currentLocation != null) {
          final loc = _currentLocation!;
          children.add(
            fmap.CircleLayer(
              key: const ValueKey('myloc'),
              circles: [
                fmap.CircleMarker(
                  point: loc,
                  radius: 9,
                  color: Colors.blue.withValues(alpha: 0.15),
                  borderColor: Colors.blue.withValues(alpha: 0.35),
                  borderStrokeWidth: 1,
                ),
                fmap.CircleMarker(
                  point: loc,
                  radius: 4,
                  color: Colors.white,
                  borderColor: Colors.white,
                  borderStrokeWidth: 0,
                ),
                fmap.CircleMarker(
                  point: loc,
                  radius: 3,
                  color: const Color(0xFF1A73E8),
                  borderColor: Colors.white,
                  borderStrokeWidth: 1.5,
                ),
              ],
            ),
          );
        }

        final flutterMap = fmap.FlutterMap(
          mapController: _fmController,
          options: fmap.MapOptions(
            initialCenter: widget.initialCameraPosition.target,
            initialZoom: widget.initialCameraPosition.zoom,
            backgroundColor: Colors.grey.shade300,
            onMapReady: _onMapReady,
            onPositionChanged: (camera, hasGesture) {
              final cameraZoom = camera.zoom;
              final cameraZoomBucket = (cameraZoom * 4).round() / 4;
              _pinCameraZoom = cameraZoom;
              if (cameraZoomBucket != _pinCameraZoomBucket) {
                _pinCameraZoomBucket = cameraZoomBucket;
                _scheduleZoomPinRebuild();
              }
              final center = camera.center;
              final bounds = camera.visibleBounds;
              // Update the authoritative MapSettings extent.
              _mapSettings.setExtent(
                MapExtent(
                  xmin: bounds.southWest.longitude,
                  ymin: bounds.southWest.latitude,
                  xmax: bounds.northEast.longitude,
                  ymax: bounds.northEast.latitude,
                ),
              );
              final pos = CameraPosition(target: center, zoom: cameraZoom);
              _controller._updatePosition(pos);
              widget.onCameraMove?.call(pos);
            },
            onLongPress: (tapPos, pt) => widget.onLongPress?.call(pt),
            onTap: widget.onFeatureTap != null
                ? (tapPos, pt) => _hitTestFeature(pt)
                : null,
            interactionOptions: const fmap.InteractionOptions(
              flags: fmap.InteractiveFlag.all & ~fmap.InteractiveFlag.rotate,
              rotationThreshold: 200.0,
            ),
          ),
          children: children,
        );

        return Stack(
          children: [
            flutterMap,
            // Offline banner
            if (bmUnavailable)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: _OfflineBanner(isOnline: _basemapManager.isOnline),
              ),
          ],
        );
      },
    );
  }
}

// =============================================================================
// TearDrop painter
// =============================================================================

/// Paints the teardrop collection pin directly onto Flutter's canvas.
///
/// Using [CustomPainter] instead of a rasterised PNG means the output is
/// rendered at the device's native pixel density — text and shapes are
/// always crisp regardless of screen DPI.  This is the same approach used
/// by the plot labels (drawn by flutter_map's PolygonLayer painter).
class _TearDropPainter extends CustomPainter {
  final Color color;
  final double radius;
  final String countText;
  final TextPainter? _countPainter;

  _TearDropPainter({
    required this.color,
    required this.radius,
    required this.countText,
  }) : _countPainter = _createCountPainter(countText, radius),
       _pinShape = _createPinShape(radius);

  final Path _pinShape;

  static Path _createPinShape(double radius) {
    final cx = radius + 2;
    final cy = radius + 2;
    return Path()
      ..addOval(Rect.fromCircle(center: Offset(cx, cy), radius: radius))
      ..moveTo(cx - radius * 0.52, cy + radius * 0.52)
      ..lineTo(cx + radius * 0.52, cy + radius * 0.52)
      ..lineTo(cx, cy + radius + radius)
      ..close();
  }

  static TextPainter? _createCountPainter(String countText, double radius) {
    if (countText.isEmpty) return null;

    final fontSize = (radius * 0.7).clamp(4.0, 11.0);
    return TextPainter(
      text: TextSpan(
        text: countText,
        style: TextStyle(
          color: Colors.white,
          fontSize: fontSize,
          fontWeight: FontWeight.bold,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
  }

  late final Paint _shadowPaint = Paint()
    ..color = Colors.black.withValues(alpha: 0.22);
  late final Paint _pinPaint = Paint()..color = color;
  late final Paint _whitePaint = Paint()..color = Colors.white;

  @override
  void paint(Canvas canvas, Size size) {
    final r = radius;
    final cx = size.width / 2;
    final cy = r + 2;

    // Drop shadow
    canvas.drawCircle(Offset(cx + 1, cy + 2), r, _shadowPaint);

    // Circle body
    canvas.drawPath(_pinShape, _pinPaint);

    final countPainter = _countPainter;
    if (countPainter == null) {
      // Empty dot
      canvas.drawCircle(Offset(cx, cy), r * 0.38, _whitePaint);
    } else {
      countPainter.paint(
        canvas,
        Offset(cx - countPainter.width / 2, cy - countPainter.height / 2),
      );
    }
  }

  @override
  bool shouldRepaint(_TearDropPainter old) =>
      old.color != color || old.radius != radius || old.countText != countText;
}

// =============================================================================
// BasemapControlBridge
// =============================================================================
// The existing MapSpaceBasemapControl expects a MapSpaceMapEngine.
// This bridge adapts the standalone BasemapManager to the same widget.

class _BasemapControlBridge extends StatefulWidget {
  final BasemapManager basemapManager;
  const _BasemapControlBridge({required this.basemapManager});

  @override
  State<_BasemapControlBridge> createState() => _BasemapControlBridgeState();
}

class _BasemapControlBridgeState extends State<_BasemapControlBridge>
    with SingleTickerProviderStateMixin {
  bool _expanded = false;
  late AnimationController _animCtrl;
  late Animation<double> _fadeAnim;

  @override
  void initState() {
    super.initState();
    _animCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 180),
    );
    _fadeAnim = CurvedAnimation(parent: _animCtrl, curve: Curves.easeInOut);
    widget.basemapManager.addListener(_onChanged);
  }

  @override
  void dispose() {
    widget.basemapManager.removeListener(_onChanged);
    _animCtrl.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  void _toggle() {
    setState(() => _expanded = !_expanded);
    _expanded ? _animCtrl.forward() : _animCtrl.reverse();
  }

  void _select(String id) {
    widget.basemapManager.setBasemap(id);
    Future.delayed(const Duration(milliseconds: 220), () {
      if (mounted) {
        setState(() => _expanded = false);
        _animCtrl.reverse();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final mgr = widget.basemapManager;
    final currentId = mgr.currentBasemapId;
    final unavailable = mgr.basemapUnavailable;
    final isOnline = mgr.isOnline;
    final providers = mgr.availableProviders;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_expanded)
          FadeTransition(
            opacity: _fadeAnim,
            child: Container(
              margin: const EdgeInsets.only(bottom: 8),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(14),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.18),
                    blurRadius: 12,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: IntrinsicWidth(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
                      child: Text(
                        'Basemap',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.4,
                          color: Colors.grey.shade600,
                        ),
                      ),
                    ),
                    const Divider(height: 1, thickness: 1),
                    ...providers.map(
                      (p) => _ProviderRow(
                        provider: p,
                        isSelected: p.id == currentId,
                        isUnavailable: p.id == currentId && unavailable,
                        isOnline: isOnline,
                        onTap: () => _select(p.id),
                      ),
                    ),
                    if (!isOnline)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(14, 6, 14, 10),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.wifi_off,
                              size: 12,
                              color: Colors.orange,
                            ),
                            const SizedBox(width: 5),
                            Text(
                              'Satellite unavailable offline',
                              style: TextStyle(
                                fontSize: 10,
                                color: Colors.orange.shade700,
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        _BasemapToggleBtn(
          expanded: _expanded,
          currentId: currentId,
          unavailable: unavailable,
          onTap: _toggle,
        ),
      ],
    );
  }
}

class _ProviderRow extends StatelessWidget {
  final BasemapProvider provider;
  final bool isSelected, isUnavailable, isOnline;
  final VoidCallback onTap;

  const _ProviderRow({
    required this.provider,
    required this.isSelected,
    required this.isUnavailable,
    required this.isOnline,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    const darkGreen = Color(0xFF315F32);
    final greyedOut = provider.requiresNetwork && !isOnline;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 150),
              width: 18,
              height: 18,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: isSelected ? darkGreen : Colors.grey.shade400,
                  width: 2,
                ),
              ),
              child: isSelected
                  ? Center(
                      child: Container(
                        width: 8,
                        height: 8,
                        decoration: const BoxDecoration(
                          shape: BoxShape.circle,
                          color: darkGreen,
                        ),
                      ),
                    )
                  : null,
            ),
            const SizedBox(width: 10),
            Text(
              provider.displayName,
              style: TextStyle(
                fontSize: 13,
                fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
                color: greyedOut
                    ? Colors.grey.shade400
                    : const Color(0xFF111111),
              ),
            ),
            if (isUnavailable) ...[
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.orange.shade100,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: Colors.orange.shade300),
                ),
                child: Text(
                  'Offline',
                  style: TextStyle(
                    fontSize: 9,
                    fontWeight: FontWeight.w700,
                    color: Colors.orange.shade800,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _BasemapToggleBtn extends StatelessWidget {
  final bool expanded, unavailable;
  final String currentId;
  final VoidCallback onTap;

  const _BasemapToggleBtn({
    required this.expanded,
    required this.unavailable,
    required this.currentId,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    const darkGreen = Color(0xFF315F32);
    final hasTiles = currentId != 'NONE' && !unavailable;
    return Material(
      elevation: 4,
      borderRadius: BorderRadius.circular(12),
      color: Colors.white,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: SizedBox(
          width: 48,
          height: 48,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Icon(
                hasTiles ? Icons.satellite_alt : Icons.map_outlined,
                color: darkGreen,
                size: 22,
              ),
              if (hasTiles)
                Positioned(
                  top: 8,
                  right: 8,
                  child: Container(
                    width: 7,
                    height: 7,
                    decoration: const BoxDecoration(
                      shape: BoxShape.circle,
                      color: Color(0xFF315F32),
                    ),
                  ),
                ),
              if (unavailable)
                Positioned(
                  top: 8,
                  right: 8,
                  child: Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: Colors.orange.shade600,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _OfflineBanner extends StatelessWidget {
  final bool isOnline;
  const _OfflineBanner({required this.isOnline});

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        color: Colors.orange.shade700.withValues(alpha: 0.92),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.wifi_off, color: Colors.white, size: 14),
            const SizedBox(width: 8),
            Text(
              isOnline
                  ? 'Satellite tiles unavailable'
                  : 'No internet connection — satellite unavailable',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// =============================================================================
// GeoJSON → VectorMapLayer builder
// =============================================================================
// Utility used by main.dart to construct a VectorMapLayer from a raw GeoJSON
// FeatureCollection map.
//
// Ring structure is preserved exactly as GeoJSON specifies it:
//   Polygon:      coordinates[0]      = outer ring
//                 coordinates[1..n]   = hole rings
//   MultiPolygon: each element is a Polygon coordinate array as above.
//
// Each polygon component is stored as a PolygonPart(outerRing, holes) so the
// renderer can call fmap.Polygon(points: outer, holePointsList: holes) and
// the label engine operates only on outer rings.

VectorMapLayer buildVectorLayerFromGeoJson({
  required String id,
  required String name,
  required Map<String, dynamic> featureCollection,
  required int zIndex,
  LayerStyle style = const LayerStyle(),
  LayerLabelConfig labelConfig = const LayerLabelConfig(),
  String sourceCrsCode = 'EPSG:4326',
}) {
  final srcCrs = CrsDefinition.fromCode(sourceCrsCode);
  final features = <VectorFeature>[];

  final rawList = featureCollection['features'];
  if (rawList is! List) {
    return VectorMapLayer(
      id: id,
      name: name,
      sourceCrs: srcCrs,
      geometryType: FeatureGeometryType.polygon,
      features: const [],
      zIndex: zIndex,
      style: style,
      labelConfig: labelConfig,
    );
  }

  for (var i = 0; i < rawList.length; i++) {
    final f = rawList[i];
    if (f is! Map<String, dynamic>) continue;

    final props = (f['properties'] as Map<String, dynamic>?) ?? {};
    final geom = f['geometry'] as Map<String, dynamic>? ?? {};
    final gtype = geom['type'] as String? ?? '';
    final coords = geom['coordinates'];

    // ── Resolve feature name from label field → fallback chain ────────────
    final labelField = labelConfig.field;
    final dynamic rawName = (labelField != null && props[labelField] != null)
        ? props[labelField]
        : (props['name'] ??
              props['plot_name'] ??
              props['Field name'] ??
              props['id'] ??
              f['id'] ??
              '${id}_ft_$i');
    final featureId = rawName.toString();

    // ── Parse geometry into PolygonPart list ──────────────────────────────
    // For polygon features: each PolygonPart holds outer ring + holes.
    // For line features: each PolygonPart holds the vertex sequence in
    //   outerRing (holes always empty) — the renderer uses outerRing for
    //   both polygon and polyline geometry.
    final parts = <PolygonPart>[];
    FeatureGeometryType geomType = FeatureGeometryType.polygon;

    if (gtype == 'Polygon' && coords is List) {
      final part = _polygonCoordsToPart(coords);
      if (part != null) parts.add(part);
    } else if (gtype == 'MultiPolygon' && coords is List) {
      for (final polyCoords in coords) {
        if (polyCoords is! List) continue;
        final part = _polygonCoordsToPart(polyCoords);
        if (part != null) parts.add(part);
      }
    } else if (gtype == 'LineString' && coords is List) {
      geomType = FeatureGeometryType.line;
      final pts = _geoJsonRingToLatLng(coords);
      if (pts.length >= 2) {
        parts.add(PolygonPart(outerRing: pts, holes: const []));
      }
    } else if (gtype == 'MultiLineString' && coords is List) {
      geomType = FeatureGeometryType.line;
      for (final lineCoords in coords) {
        if (lineCoords is! List) continue;
        final pts = _geoJsonRingToLatLng(lineCoords);
        if (pts.length >= 2) {
          parts.add(PolygonPart(outerRing: pts, holes: const []));
        }
      }
    }

    if (parts.isEmpty) continue;

    features.add(
      VectorFeature(
        id: featureId,
        name: featureId,
        geometry: FeatureGeometry(
          type: geomType,
          parts: List.unmodifiable(parts),
        ),
        properties: Map.unmodifiable(props),
      ),
    );
  }

  // Determine the dominant geometry type from the parsed features so the
  // layer geometryType field is accurate (all-line layers → line, else polygon).
  final layerGeomType =
      features.isNotEmpty &&
          features.every((f) => f.geometry.type == FeatureGeometryType.line)
      ? FeatureGeometryType.line
      : FeatureGeometryType.polygon;

  return VectorMapLayer(
    id: id,
    name: name,
    sourceCrs: srcCrs,
    geometryType: layerGeomType,
    features: List.unmodifiable(features),
    zIndex: zIndex,
    style: style,
    labelConfig: labelConfig,
  );
}

/// Parse a GeoJSON Polygon coordinate array into a [PolygonPart].
///
/// [polyCoords] is the value of a GeoJSON Polygon's "coordinates" field:
///   [ outerRing, hole1, hole2, ... ]
///
/// Returns null if the outer ring has fewer than 3 points.
PolygonPart? _polygonCoordsToPart(List<dynamic> polyCoords) {
  if (polyCoords.isEmpty) return null;

  // First ring = outer boundary.
  final outerRaw = polyCoords[0];
  if (outerRaw is! List) return null;
  final outer = _geoJsonRingToLatLng(outerRaw);
  if (outer.length < 3) return null;

  // Remaining rings = holes.
  final holes = <List<LatLng>>[];
  for (var r = 1; r < polyCoords.length; r++) {
    final holeRaw = polyCoords[r];
    if (holeRaw is! List) continue;
    final hole = _geoJsonRingToLatLng(holeRaw);
    if (hole.length >= 3) holes.add(hole);
  }

  return PolygonPart(outerRing: outer, holes: List.unmodifiable(holes));
}

/// Convert a GeoJSON coordinate ring array to a List<LatLng>.
/// GeoJSON order is [longitude, latitude] (x, y).
List<LatLng> _geoJsonRingToLatLng(List<dynamic> ring) {
  final out = <LatLng>[];
  for (final coord in ring) {
    if (coord is List && coord.length >= 2) {
      final lng = (coord[0] as num).toDouble();
      final lat = (coord[1] as num).toDouble();
      out.add(LatLng(lat, lng));
    }
  }
  return List.unmodifiable(out);
}
