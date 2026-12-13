import 'package:flutter_test/flutter_test.dart';
import 'package:fruit_collection/row_count_logic.dart';
import 'package:latlong2/latlong.dart';

void main() {
  test('hides rows when the same harvester is within 25 m horizontally', () {
    const position = LatLng(6.0, 0.0002);
    final prior = <({LatLng position, String? harvesterCode})>[
      (position: const LatLng(6.0, 0), harvesterCode: 'H-01'),
    ];

    expect(
      shouldShowRowsField(
        harvesterCode: 'h-01',
        position: position,
        priorLocations: prior,
      ),
      isFalse,
    );
  });

  test('shows rows when the same harvester is farther than 25 m east-west', () {
    const position = LatLng(6.0, 0.0003);
    final prior = <({LatLng position, String? harvesterCode})>[
      (position: const LatLng(6.0, 0), harvesterCode: 'H-01'),
    ];

    expect(
      shouldShowRowsField(
        harvesterCode: 'H-01',
        position: position,
        priorLocations: prior,
      ),
      isTrue,
    );
  });

  test('ignores locations belonging to another harvester', () {
    const position = LatLng(6.0, 0.0001);
    final prior = <({LatLng position, String? harvesterCode})>[
      (position: const LatLng(6.0, 0), harvesterCode: 'H-02'),
    ];

    expect(
      shouldShowRowsField(
        harvesterCode: 'H-01',
        position: position,
        priorLocations: prior,
      ),
      isTrue,
    );
  });

  test('north-south movement does not trigger the rows field', () {
    const position = LatLng(6.01, 0);
    final prior = <({LatLng position, String? harvesterCode})>[
      (position: const LatLng(6.0, 0), harvesterCode: 'H-01'),
    ];

    expect(
      shouldShowRowsField(
        harvesterCode: 'H-01',
        position: position,
        priorLocations: prior,
      ),
      isFalse,
    );
  });
}
