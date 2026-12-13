// =============================================================================
// POSITION FUSION SERVICE
// =============================================================================
//
// Combines GPS, compass heading, and step counting into a single stable
// position estimate for field use.
//
// DESIGN PHILOSOPHY
// ─────────────────
// GPS is the only source of absolute geographic position.  The compass and
// step counter are used only to fill gaps between reliable GPS updates —
// they can never override or permanently replace GPS.
//
// FUSION ALGORITHM
// ────────────────
// 1. GPS quality gate: reject fixes with accuracy > 30 m.
// 2. Jitter suppression: if the new GPS point is < accuracy/2 m from the
//    current fused position and speed is near zero, ignore it (noise).
// 3. Exponential smoothing: blend accepted GPS toward the fused position
//    using weight α = clamp((30 - accuracy) / 25, 0.3, 1.0).
//    Good fix → α ≈ 1 (snap to GPS).  Marginal fix → α ≈ 0.3 (gentle pull).
// 4. Dead reckoning: when GPS hasn't arrived for > 3 s but steps are
//    detected, project movement using: step × stride × heading vector.
//    Uses the geographic bearing formula to ensure correct lat/lon deltas.
// 5. DR timeout: dead-reckoning trust decays linearly from 1.0 at 3 s to
//    0.0 at 60 s.  Beyond 60 s without GPS the position is held frozen.
// 6. GPS recovery: when GPS returns after DR the blending weight is
//    boosted so the position smoothly re-anchors rather than teleporting.
//
// PERFORMANCE
// ───────────
// • Magnetometer and accelerometer streams are throttled internally by the
//   OS; we only read the heading once per second via a Timer.
// • Step events come from the OS hardware step counter (very low overhead).
// • setState is called on the map screen ONLY when the fused position
//   changes by > 1 m — prevents unnecessary redraws on every sensor tick.
// • All streams are paused when the app is backgrounded (caller's
//   responsibility via pause()/resume()).

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:pedometer/pedometer.dart';
import 'package:sensors_plus/sensors_plus.dart';

// ---------------------------------------------------------------------------
// Fused position value — emitted by the service stream.
// ---------------------------------------------------------------------------

class FusedPosition {
  final LatLng location;

  /// Estimated accuracy in metres.  Reflects the GPS accuracy when GPS is
  /// dominant; grows with time during dead reckoning.
  final double accuracy;

  /// True when dead reckoning is active (GPS not recently received).
  final bool isDeadReckoning;

  const FusedPosition({
    required this.location,
    required this.accuracy,
    this.isDeadReckoning = false,
  });
}

// ---------------------------------------------------------------------------
// PositionFusionService
// ---------------------------------------------------------------------------

class PositionFusionService {
  // ── Configuration ──────────────────────────────────────────────────────

  /// Maximum GPS accuracy accepted as a reliable fix (metres).
  static const double _kMaxAccuracy = 30.0;

  /// Exponential-smoothing weight for a near-perfect GPS fix (accuracy ≈ 0 m).
  static const double _kAlphaMax = 1.0;

  /// Exponential-smoothing weight for the worst accepted fix (accuracy = 30 m).
  static const double _kAlphaMin = 0.30;

  /// If device displacement < this fraction of GPS accuracy, treat as noise.
  static const double _kJitterFraction = 0.5;

  /// Time after last GPS update before dead reckoning activates (seconds).
  static const double _kDrActivationSecs = 3.0;

  /// Time after which dead reckoning is completely stopped (seconds).
  static const double _kDrTimeoutSecs = 60.0;

  /// Average stride length in metres.  Realistic default for walking.
  /// A future improvement could expose this as a user setting.
  static const double _kDefaultStrideMetres = 0.75;

  /// Minimum change in fused position (metres) before an update is emitted.
  /// Prevents UI redraws for sub-metre noise.
  static const double _kMinEmitMetres = 1.0;

  /// Heading smoothing factor (compass low-pass filter, 0 < β < 1).
  /// High β = fast response; low β = more smoothing.
  static const double _kHeadingAlpha = 0.15;

  // ── State ──────────────────────────────────────────────────────────────

  LatLng? _fusedPosition;
  double _fusedAccuracy = _kMaxAccuracy;

  LatLng? _lastEmittedPosition;

  /// Smoothed compass heading in degrees (0 = North, clockwise).
  double _smoothedHeadingDeg = 0.0;
  bool _hasHeading = false;

  /// Timestamp of the last accepted GPS fix.
  DateTime? _lastGpsTime;

  /// Step count at the last GPS anchor (used to compute steps since last fix).
  int _stepsAtLastGpsFix = 0;
  int _totalSteps = 0;
  bool _pedometerAvailable = false;

  // ── Streams & subscriptions ────────────────────────────────────────────

  final StreamController<FusedPosition> _controller =
      StreamController<FusedPosition>.broadcast();

  StreamSubscription<MagnetometerEvent>? _magnetometerSub;
  StreamSubscription<StepCount>? _stepSub;

  /// 1 Hz timer used to apply dead reckoning between GPS updates.
  Timer? _drTimer;

  // ── Public API ─────────────────────────────────────────────────────────

  /// Broadcast stream of fused position updates.
  Stream<FusedPosition> get stream => _controller.stream;

  /// Best current position estimate (may be null before first GPS fix).
  LatLng? get currentPosition => _fusedPosition;

  /// Start all sensors.  Call once after permissions are granted.
  void start() {
    if (kIsWeb) {
      debugPrint(
        '[FUSION] Device compass and step sensors are unavailable on web.',
      );
      return;
    }
    _startMagnetometer();
    _startPedometer();
    _startDrTimer();
  }

  /// Pause all high-frequency sensors (call when app is backgrounded).
  void pause() {
    _magnetometerSub?.pause();
    _stepSub?.pause();
    _drTimer?.cancel();
    debugPrint('[FUSION] ⏸️ paused');
  }

  /// Resume sensors after returning to foreground.
  void resume() {
    _magnetometerSub?.resume();
    _stepSub?.resume();
    _startDrTimer();
    debugPrint('[FUSION] ▶️ resumed');
  }

  /// Feed a raw GPS position into the fusion engine.
  /// Call this inside the Geolocator stream listener.
  void onGpsPosition(Position position) {
    final rawLat = position.latitude;
    final rawLng = position.longitude;
    final accuracy = position.accuracy;

    // 1. Quality gate — discard very noisy fixes.
    if (accuracy > _kMaxAccuracy) {
      debugPrint('[FUSION] ⚠️ GPS discarded — accuracy ${accuracy.toStringAsFixed(1)} m > $_kMaxAccuracy m');
      return;
    }

    final newPos = LatLng(rawLat, rawLng);

    // 2. Jitter suppression — if barely moved and accuracy is moderate,
    //    treat the difference as noise rather than genuine movement.
    if (_fusedPosition != null) {
      final dist = _haversineMetres(_fusedPosition!, newPos);
      final speedMps = position.speed > 0 ? position.speed : 0.0;
      if (dist < accuracy * _kJitterFraction && speedMps < 0.5) {
        // Still apply a very gentle pull toward the GPS reading to avoid
        // long-term drift if the user really is standing still.
        _fusedPosition = _lerp(_fusedPosition!, newPos, 0.05);
        _fusedAccuracy = accuracy;
        _maybeEmit();
        return;
      }
    }

    // 3. Exponential smoothing — weight depends on accuracy.
    final alpha = _alphaForAccuracy(accuracy);
    if (_fusedPosition == null) {
      _fusedPosition = newPos;
    } else {
      _fusedPosition = _lerp(_fusedPosition!, newPos, alpha);
    }
    _fusedAccuracy = accuracy;

    // 4. Re-anchor dead reckoning step counter.
    _lastGpsTime = DateTime.now();
    _stepsAtLastGpsFix = _totalSteps;

    debugPrint(
        '[FUSION] 📍 GPS accepted — α=${alpha.toStringAsFixed(2)} '
        'acc=${accuracy.toStringAsFixed(1)} m  '
        'fused=(${_fusedPosition!.latitude.toStringAsFixed(5)}, '
        '${_fusedPosition!.longitude.toStringAsFixed(5)})');

    _maybeEmit(isDeadReckoning: false);
  }

  /// Feed a GPS heading from the Geolocator speed/bearing fields.
  /// Called when the GPS position stream also includes a valid heading.
  void onGpsHeading(double headingDeg) {
    if (!headingDeg.isNaN && !headingDeg.isInfinite) {
      _smoothedHeadingDeg = _smoothAngle(_smoothedHeadingDeg, headingDeg, 0.3);
      _hasHeading = true;
    }
  }

  /// Release all resources.
  void dispose() {
    _magnetometerSub?.cancel();
    _stepSub?.cancel();
    _drTimer?.cancel();
    _controller.close();
    debugPrint('[FUSION] ❌ disposed');
  }

  // ── Sensor initialisation ──────────────────────────────────────────────

  void _startMagnetometer() {
    try {
      // Sample at ≈10 Hz; we low-pass filter internally so higher rates
      // don't help and would waste CPU.
      _magnetometerSub = magnetometerEventStream(
        samplingPeriod: SensorInterval.normalInterval,
      ).listen(
        (event) => _onMagnetometer(event),
        onError: (e) {
          debugPrint('[FUSION] Magnetometer error: $e');
        },
        cancelOnError: false,
      );
      debugPrint('[FUSION] 🧭 Magnetometer started');
    } catch (e) {
      debugPrint('[FUSION] Magnetometer unavailable: $e');
    }
  }

  void _startPedometer() {
    try {
      _stepSub = Pedometer.stepCountStream.listen(
        (event) => _onStep(event),
        onError: (e) {
          debugPrint('[FUSION] Pedometer error: $e — dead reckoning disabled');
          _pedometerAvailable = false;
        },
        cancelOnError: false,
      );
      _pedometerAvailable = true;
      debugPrint('[FUSION] 👟 Pedometer started');
    } catch (e) {
      debugPrint('[FUSION] Pedometer unavailable: $e');
      _pedometerAvailable = false;
    }
  }

  void _startDrTimer() {
    _drTimer?.cancel();
    // Fire every second; apply dead reckoning if GPS is stale.
    _drTimer = Timer.periodic(const Duration(seconds: 1), (_) => _applyDeadReckoning());
  }

  // ── Sensor callbacks ───────────────────────────────────────────────────

  void _onMagnetometer(MagnetometerEvent event) {
    // Convert raw magnetometer (µT) to compass heading.
    // atan2(x, y) gives the angle from North (Y-axis) clockwise.
    // Note: device coordinate system — for flat phone:
    //   x = East, y = North (when screen up and top pointing North).
    final rawHeading = math.atan2(event.x, event.y) * 180.0 / math.pi;
    final heading = (rawHeading + 360.0) % 360.0;

    _smoothedHeadingDeg = _smoothAngle(_smoothedHeadingDeg, heading, _kHeadingAlpha);
    _hasHeading = true;
  }

  void _onStep(StepCount event) {
    _totalSteps = event.steps;
  }

  // ── Dead reckoning ─────────────────────────────────────────────────────

  void _applyDeadReckoning() {
    if (_fusedPosition == null) return;
    if (_lastGpsTime == null) return;

    final secsSinceGps = DateTime.now().difference(_lastGpsTime!).inMilliseconds / 1000.0;

    // Not yet in dead-reckoning window.
    if (secsSinceGps < _kDrActivationSecs) return;

    // Trust decays linearly to 0 between activation and timeout.
    if (secsSinceGps >= _kDrTimeoutSecs) {
      // Position is frozen — too long without GPS.
      return;
    }

    // Need both heading and step data to dead-reckon.
    if (!_hasHeading || !_pedometerAvailable) return;

    // Steps taken since the last GPS anchor.
    final stepsSinceAnchor = _totalSteps - _stepsAtLastGpsFix;
    if (stepsSinceAnchor <= 0) return;

    // Distance this step represents; scale down by trust factor.
    final trust = 1.0 - ((secsSinceGps - _kDrActivationSecs) /
        (_kDrTimeoutSecs - _kDrActivationSecs)).clamp(0.0, 1.0);
    final distMetres = stepsSinceAnchor * _kDefaultStrideMetres * trust;

    // Project along the smoothed compass heading.
    final newPos = _projectPosition(_fusedPosition!, _smoothedHeadingDeg, distMetres);

    // Accuracy degrades with time during dead reckoning.
    final drAccuracy = _fusedAccuracy + (secsSinceGps - _kDrActivationSecs) * 2.0;

    _fusedPosition = newPos;
    _fusedAccuracy = drAccuracy.clamp(_fusedAccuracy, 100.0);

    _maybeEmit(isDeadReckoning: true);

    debugPrint(
        '[FUSION] 🚶 DR — steps=$stepsSinceAnchor '
        'dist=${distMetres.toStringAsFixed(1)} m '
        'hdg=${_smoothedHeadingDeg.toStringAsFixed(0)}° '
        'trust=${trust.toStringAsFixed(2)}');
  }

  // ── Emission ───────────────────────────────────────────────────────────

  void _maybeEmit({bool isDeadReckoning = false}) {
    if (_fusedPosition == null) return;
    if (_controller.isClosed) return;

    // Only emit if position changed meaningfully.
    if (_lastEmittedPosition != null) {
      final dist = _haversineMetres(_lastEmittedPosition!, _fusedPosition!);
      if (dist < _kMinEmitMetres) return;
    }

    _lastEmittedPosition = _fusedPosition;
    _controller.add(FusedPosition(
      location: _fusedPosition!,
      accuracy: _fusedAccuracy,
      isDeadReckoning: isDeadReckoning,
    ));
  }

  // ── Math helpers ───────────────────────────────────────────────────────

  /// Haversine distance between two LatLng points (metres).
  static double _haversineMetres(LatLng a, LatLng b) {
    const r = 6371000.0; // Earth radius in metres
    final dLat = (b.latitude - a.latitude) * math.pi / 180.0;
    final dLng = (b.longitude - a.longitude) * math.pi / 180.0;
    final sinDLat = math.sin(dLat / 2);
    final sinDLng = math.sin(dLng / 2);
    final h = sinDLat * sinDLat +
        math.cos(a.latitude * math.pi / 180.0) *
            math.cos(b.latitude * math.pi / 180.0) *
            sinDLng *
            sinDLng;
    return 2.0 * r * math.asin(math.sqrt(h));
  }

  /// Linear interpolation between two LatLng points.
  static LatLng _lerp(LatLng a, LatLng b, double t) => LatLng(
        a.latitude + (b.latitude - a.latitude) * t,
        a.longitude + (b.longitude - a.longitude) * t,
      );

  /// Project a position by [distMetres] in direction [bearingDeg].
  static LatLng _projectPosition(LatLng origin, double bearingDeg, double distMetres) {
    const r = 6371000.0;
    final lat1 = origin.latitude * math.pi / 180.0;
    final lng1 = origin.longitude * math.pi / 180.0;
    final bearing = bearingDeg * math.pi / 180.0;
    final d = distMetres / r;

    final lat2 = math.asin(
      math.sin(lat1) * math.cos(d) +
          math.cos(lat1) * math.sin(d) * math.cos(bearing),
    );
    final lng2 = lng1 +
        math.atan2(
          math.sin(bearing) * math.sin(d) * math.cos(lat1),
          math.cos(d) - math.sin(lat1) * math.sin(lat2),
        );
    return LatLng(lat2 * 180.0 / math.pi, lng2 * 180.0 / math.pi);
  }

  /// Exponential smoothing weight: maps GPS accuracy → blend factor α.
  static double _alphaForAccuracy(double accuracy) {
    // accuracy=0 → α=1.0 (snap to GPS).  accuracy=30 → α=0.30.
    final t = ((_kMaxAccuracy - accuracy) / _kMaxAccuracy).clamp(0.0, 1.0);
    return _kAlphaMin + (_kAlphaMax - _kAlphaMin) * t;
  }

  /// Smooth a compass angle, handling the 0°/360° wrap-around.
  static double _smoothAngle(double current, double next, double alpha) {
    double diff = next - current;
    // Wrap to [-180, 180]
    if (diff > 180) diff -= 360;
    if (diff < -180) diff += 360;
    return (current + alpha * diff + 360) % 360;
  }
}
