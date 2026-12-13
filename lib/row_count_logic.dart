import 'dart:math' as math;

import 'package:latlong2/latlong.dart';

const double kSameRowsHorizontalDistanceMetres = 25;

bool shouldShowRowsField({
  required String? harvesterCode,
  required LatLng position,
  required Iterable<({LatLng position, String? harvesterCode})> priorLocations,
}) {
  final normalizedCode = harvesterCode?.trim();
  if (normalizedCode == null || normalizedCode.isEmpty) return false;

  for (final prior in priorLocations) {
    if (prior.harvesterCode?.trim().toUpperCase() !=
        normalizedCode.toUpperCase()) {
      continue;
    }
    if (horizontalDistanceMetres(position, prior.position) <=
        kSameRowsHorizontalDistanceMetres) {
      return false;
    }
  }
  return true;
}

double horizontalDistanceMetres(LatLng a, LatLng b) {
  final meanLatitude = (a.latitude + b.latitude) / 2 * math.pi / 180;
  final longitudeDeltaDegrees = (a.longitude - b.longitude).abs();
  return longitudeDeltaDegrees * 111320 * math.cos(meanLatitude).abs();
}
