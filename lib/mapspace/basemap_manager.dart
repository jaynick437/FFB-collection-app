// =============================================================================
// MAPSPACE — BASEMAP MANAGER
// =============================================================================
//
// Manages tile-based basemap providers and their connectivity-dependent
// availability.
//
// Architecture:
//   BasemapManager
//   ├── Provider registry (static, shared across all instances)
//   ├── Current basemap selection
//   ├── Connectivity monitor (connectivity_plus)
//   └── Basemap availability state
//
// Built-in providers:
//   NONE            — solid colour background, no network required
//   OPEN_STREET_MAP — OpenStreetMap standard tile layer, free, open licence
//   GOOGLE_SATELLITE — Google satellite imagery (requires valid referrer /
//                      authorised tile URL for production use)
//
// Adding a custom provider at runtime:
//   BasemapManager.registerProvider(BasemapProvider(
//     id: 'MY_PROVIDER',
//     displayName: 'My Tiles',
//     urlTemplate: 'https://tiles.example.com/{z}/{x}/{y}.png',
//     requiresNetwork: true,
//   ));
//
// Connectivity behaviour:
//   • When the device goes OFFLINE while a network-requiring basemap is
//     active, [basemapUnavailable] is set to true. The tile layer is kept
//     selected so that when connectivity resumes it re-activates
//     automatically without user interaction.
//   • When the device comes ONLINE, [basemapUnavailable] is cleared and
//     listeners are notified so the tile layer resumes loading.
//   • Calling [setBasemap] while offline for a network-requiring basemap
//     records the intent but marks it unavailable — tiles will load once
//     connectivity is restored.

import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';

// -----------------------------------------------------------------------------
// BasemapProvider
// -----------------------------------------------------------------------------

/// Describes a single basemap source that MapSpace can render beneath vector
/// layers.
class BasemapProvider {
  /// Unique identifier used with [BasemapManager.setBasemap].
  final String id;

  /// Human-readable name shown in the basemap control UI.
  final String displayName;

  /// Leaflet/flutter_map tile URL template.
  ///
  /// Placeholders: `{x}`, `{y}`, `{z}`, `{s}` (subdomain).
  /// `null` for non-tile providers (e.g. the [NONE] provider renders a solid
  /// colour background).
  final String? urlTemplate;

  /// Subdomain characters used to round-robin tile requests (e.g. `['a','b','c']`).
  final List<String> subdomains;

  /// Minimum zoom level supported by the tile provider.
  final double minZoom;

  /// Maximum zoom level supported by the tile provider.
  final double maxZoom;

  /// Whether this provider requires an active network connection to load tiles.
  ///
  /// Set to `false` for fully offline providers (MBTiles, pre-cached tiles).
  final bool requiresNetwork;

  /// Package name passed as the `User-Agent` header when fetching tiles.
  ///
  /// Defaults to `com.mapspace.app` if not specified. Many tile servers
  /// require a valid User-Agent to avoid 403 errors.
  final String? userAgentPackageName;

  /// Optional attribution string to display in the map corner.
  final String? attribution;

  const BasemapProvider({
    required this.id,
    required this.displayName,
    this.urlTemplate,
    this.subdomains = const [],
    this.minZoom = 0,
    this.maxZoom = 22,
    this.requiresNetwork = false,
    this.userAgentPackageName,
    this.attribution,
  });

  /// True when this provider has a tile URL and can be rendered as a tile layer.
  bool get isTileProvider => urlTemplate != null;

  @override
  String toString() => 'BasemapProvider($id)';
}

// -----------------------------------------------------------------------------
// BasemapManager
// -----------------------------------------------------------------------------

/// Manages the active basemap and its connectivity-dependent availability.
///
/// Extends [ChangeNotifier] so UI widgets and the map engine can rebuild
/// reactively whenever the basemap state changes.
class BasemapManager extends ChangeNotifier {
  // ── Static provider registry ────────────────────────────────────────────
  static final Map<String, BasemapProvider> _registry = {};

  /// Register a [BasemapProvider] in the global registry.
  ///
  /// Registration is idempotent — re-registering with the same [id] replaces
  /// the previous entry.
  static void registerProvider(BasemapProvider provider) {
    _registry[provider.id] = provider;
  }

  /// Look up a registered provider by its [id]. Returns `null` if not found.
  static BasemapProvider? lookupProvider(String id) => _registry[id];

  static void _ensureBuiltinsRegistered() {
    if (_registry.containsKey('NONE')) return;

    // ── NONE: no tiles, solid colour background ───────────────────────────
    registerProvider(const BasemapProvider(
      id: 'NONE',
      displayName: 'None',
      requiresNetwork: false,
    ));

    // ── OpenStreetMap standard layer ──────────────────────────────────────
    // Licence: © OpenStreetMap contributors (ODbL).
    // Free to use; attribution is required by the licence.
    registerProvider(const BasemapProvider(
      id: 'OPEN_STREET_MAP',
      displayName: 'OpenStreetMap',
      urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
      subdomains: [],
      minZoom: 0,
      maxZoom: 19,
      requiresNetwork: true,
      attribution: '© OpenStreetMap contributors',
    ));

    // ── Google Satellite ─────────────────────────────────────────────────
    // DEVELOPMENT URL — for production replace with an authorised
    // Google Maps Platform URL and API key.
    //
    // The URL below is provided only as a development/testing reference.
    // It must be replaced with a properly authorised Google Maps Platform
    // implementation before any production or commercial deployment.
    registerProvider(const BasemapProvider(
      id: 'GOOGLE_SATELLITE',
      displayName: 'Satellite',
      urlTemplate:
          'http://www.google.cn/maps/vt?lyrs=s@189&gl=cn&x={x}&y={y}&z={z}',
      subdomains: [],
      minZoom: 0,
      maxZoom: 20,
      requiresNetwork: true,
      attribution: '© Google',
    ));
  }

  // ── Instance state ───────────────────────────────────────────────────────

  final Connectivity _connectivity;
  StreamSubscription<List<ConnectivityResult>>? _connSub;

  /// True when the device has an active network connection.
  bool _isOnline = false;

  /// The ID of the currently-selected basemap (regardless of availability).
  String _currentBasemapId;

  /// Whether basemap tile loading is enabled.
  ///
  /// Calling [disableBasemap] sets this to false; calling [enableBasemap] or
  /// [setBasemap] (with a non-NONE provider) sets it to true.
  bool _basemapEnabled = false;

  /// True when the selected basemap requires a network connection that is
  /// currently unavailable.
  ///
  /// The UI should show an "offline" indicator when this is true.
  bool _basemapUnavailable = false;

  BasemapManager({
    String initialBasemapId = 'NONE',
    Connectivity? connectivity,
  })  : _connectivity = connectivity ?? Connectivity(),
        _currentBasemapId = initialBasemapId {
    _ensureBuiltinsRegistered();
    _basemapEnabled = initialBasemapId != 'NONE';
    _initConnectivity();
  }

  // ── Getters ──────────────────────────────────────────────────────────────

  /// The currently-selected provider ID.
  String get currentBasemapId => _currentBasemapId;

  /// The currently-selected [BasemapProvider], or `null` if the ID is unknown.
  BasemapProvider? get currentBasemap => lookupProvider(_currentBasemapId);

  /// Whether basemap tile loading is enabled.
  bool get basemapEnabled => _basemapEnabled;

  /// True when the selected basemap cannot load because the device is offline.
  bool get basemapUnavailable => _basemapUnavailable;

  /// True when the device currently has network connectivity.
  bool get isOnline => _isOnline;

  /// Whether the current basemap provider requires a network connection.
  bool get requiresCurrentNetwork => currentBasemap?.requiresNetwork ?? false;

  /// All registered provider IDs.
  List<String> get availableIds => List.unmodifiable(_registry.keys);

  /// All registered providers.
  List<BasemapProvider> get availableProviders =>
      List.unmodifiable(_registry.values);

  // ── Public API ───────────────────────────────────────────────────────────

  /// Switch to the basemap identified by [id].
  ///
  /// - If [id] is `'NONE'`, disables tile loading immediately.
  /// - If the provider requires a network connection and the device is offline,
  ///   the selection is recorded as the **intent** and [basemapUnavailable] is
  ///   set to `true`. Tiles will load automatically when connectivity resumes.
  /// - Unknown IDs are silently ignored (a debug message is printed).
  void setBasemap(String id) {
    if (!_registry.containsKey(id)) {
      debugPrint('[MapSpace][Basemap] Unknown basemap id: "$id" — ignored.');
      return;
    }
    final provider = _registry[id]!;
    _currentBasemapId = id;
    _basemapEnabled = id != 'NONE';

    if (provider.requiresNetwork && !_isOnline) {
      // Record intent but mark unavailable until connectivity is restored.
      _basemapUnavailable = true;
    } else {
      _basemapUnavailable = false;
    }
    notifyListeners();
  }

  /// Returns the currently-active [BasemapProvider].
  BasemapProvider? getBasemap() => currentBasemap;

  /// Enable the current basemap tile layer.
  ///
  /// No-ops if the current basemap is NONE.
  /// Sets [basemapUnavailable] if the provider requires a network connection
  /// and the device is offline.
  void enableBasemap() {
    final p = currentBasemap;
    if (p == null || p.id == 'NONE') return;
    if (p.requiresNetwork && !_isOnline) {
      _basemapUnavailable = true;
      notifyListeners();
      return;
    }
    _basemapEnabled = true;
    _basemapUnavailable = false;
    notifyListeners();
  }

  /// Disable basemap tile loading without changing the selected provider.
  ///
  /// Vector layers continue to render normally.
  void disableBasemap() {
    if (!_basemapEnabled) return;
    _basemapEnabled = false;
    _basemapUnavailable = false;
    notifyListeners();
  }

  // ── Connectivity monitoring ──────────────────────────────────────────────

  Future<void> _initConnectivity() async {
    try {
      final results = await _connectivity.checkConnectivity();
      _isOnline = !results.contains(ConnectivityResult.none);
    } catch (_) {
      _isOnline = false;
    }

    // Resolve initial availability state now that we know connectivity.
    _updateAvailability();

    _connSub =
        _connectivity.onConnectivityChanged.listen(_onConnectivityChanged);
  }

  void _onConnectivityChanged(List<ConnectivityResult> results) {
    final nowOnline = !results.contains(ConnectivityResult.none);
    if (nowOnline == _isOnline) return;
    _isOnline = nowOnline;
    _updateAvailability();
    notifyListeners();
  }

  /// Recalculates [_basemapUnavailable] based on the current provider and
  /// connectivity state.
  ///
  /// Called after every connectivity change so the UI reflects reality
  /// without requiring user interaction.
  void _updateAvailability() {
    final p = currentBasemap;
    if (p == null || !_basemapEnabled) {
      _basemapUnavailable = false;
      return;
    }
    if (p.requiresNetwork && !_isOnline) {
      _basemapUnavailable = true;
    } else {
      // Connectivity restored — clear the unavailable flag so tiles can load.
      _basemapUnavailable = false;
    }
  }

  @override
  void dispose() {
    _connSub?.cancel();
    _connSub = null;
    super.dispose();
  }
}
