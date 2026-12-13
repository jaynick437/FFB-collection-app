import 'package:flutter_test/flutter_test.dart';
import 'package:fruit_collection/harvester_attendance.dart';

void main() {
  test('summarizes attendance for the selected and previous two months', () {
    final monthlyAttendance = summarizeMonthlyHarvesterAttendance([
      HarvesterAttendanceEntry(
        harvesterCode: 'H-01',
        date: DateTime(2026, 9, 30),
        quantity: 1,
      ),
      HarvesterAttendanceEntry(
        harvesterCode: 'H-01',
        date: DateTime(2026, 10, 1),
        quantity: 1,
      ),
      HarvesterAttendanceEntry(
        harvesterCode: 'H-02',
        date: DateTime(2026, 10, 1),
        quantity: 1,
      ),
      HarvesterAttendanceEntry(
        harvesterCode: 'H-01',
        date: DateTime(2026, 11, 1),
        quantity: 1,
      ),
      HarvesterAttendanceEntry(
        harvesterCode: 'H-02',
        date: DateTime(2026, 11, 1),
        quantity: 1,
      ),
      HarvesterAttendanceEntry(
        harvesterCode: 'H-01',
        date: DateTime(2026, 11, 2),
        quantity: 1,
      ),
      HarvesterAttendanceEntry(
        harvesterCode: 'H-01',
        date: DateTime(2026, 12, 1),
        quantity: 1,
      ),
      HarvesterAttendanceEntry(
        harvesterCode: 'H-02',
        date: DateTime(2026, 12, 1),
        quantity: 1,
      ),
      HarvesterAttendanceEntry(
        harvesterCode: 'H-01',
        date: DateTime(2026, 12, 2),
        quantity: 1,
      ),
    ], throughMonth: DateTime(2026, 12));

    expect(
      monthlyAttendance
          .map(
            (month) => (
              month.monthStart,
              month.daysWithAttendance,
              month.averageHarvestersPresent,
            ),
          )
          .toList(),
      [
        (DateTime(2026, 12), 2, 1),
        (DateTime(2026, 11), 2, 1),
        (DateTime(2026, 10), 1, 2),
      ],
    );
  });

  group('summarizeWeeklyHarvesterAttendance', () {
    test('counts distinct dates and uses record-extended week ranges', () {
      final attendance = summarizeWeeklyHarvesterAttendance([
        HarvesterAttendanceEntry(
          harvesterCode: ' H-01 ',
          date: DateTime(2026, 1, 5, 8),
          quantity: 3,
        ),
        HarvesterAttendanceEntry(
          harvesterCode: 'H-01',
          date: DateTime(2026, 1, 5, 16),
          quantity: 5,
        ),
        HarvesterAttendanceEntry(
          harvesterCode: 'H-01',
          date: DateTime(2026, 1, 11),
          quantity: 7,
        ),
        HarvesterAttendanceEntry(
          harvesterCode: 'H-02',
          date: DateTime(2026, 1, 11),
          quantity: 4,
        ),
        HarvesterAttendanceEntry(
          harvesterCode: 'H-01',
          date: DateTime(2026, 1, 12),
          quantity: 6,
        ),
        HarvesterAttendanceEntry(
          harvesterCode: 'H-03',
          date: DateTime(2026, 1, 19),
          quantity: 2,
        ),
        HarvesterAttendanceEntry(
          harvesterCode: 'H-03',
          date: DateTime(2026, 1, 24),
          quantity: 3,
        ),
        HarvesterAttendanceEntry(
          harvesterCode: ' ',
          date: DateTime(2026, 1, 6),
          quantity: 10,
        ),
      ]);

      expect(
        attendance
            .map(
              (row) => (
                row.weekStart,
                row.weekEnd,
                row.harvesterCode,
                row.daysPresent,
                row.totalFruits,
                row.daysWithAttendance,
                row.averageHarvestersPresent,
              ),
            )
            .toList(),
        [
          (DateTime(2026, 1, 19), DateTime(2026, 1, 24), 'H-03', 2, 5, 2, 1.0),
          (DateTime(2026, 1, 12), DateTime(2026, 1, 16), 'H-01', 1, 6, 1, 1.0),
          (DateTime(2026, 1, 5), DateTime(2026, 1, 11), 'H-01', 2, 15, 2, 1),
          (DateTime(2026, 1, 5), DateTime(2026, 1, 11), 'H-02', 1, 4, 2, 1),
        ],
      );
    });

    test(
      'returns an empty summary when no valid harvester codes are present',
      () {
        expect(
          summarizeWeeklyHarvesterAttendance([
            HarvesterAttendanceEntry(
              harvesterCode: null,
              date: DateTime(2026, 1, 5),
              quantity: 2,
            ),
          ]),
          isEmpty,
        );
      },
    );
  });
}
