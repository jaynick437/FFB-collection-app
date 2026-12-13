import 'package:flutter_test/flutter_test.dart';
import 'package:fruit_collection/harvester_collection_summary.dart';

void main() {
  test('sums today or date-range FFB quantities by harvester', () {
    final entries = [
      HarvesterCollectionLogEntry(
        harvesterCode: ' H-01 ',
        date: DateTime(2026, 1, 5, 8),
        plotName: 'CS1',
        fruitType: 'FFB',
        quantity: 12,
        collectedQty: null,
      ),
      HarvesterCollectionLogEntry(
        harvesterCode: 'H-01',
        date: DateTime(2026, 1, 5, 9),
        plotName: 'CS1',
        fruitType: 'Loose Fruit',
        quantity: 7,
        collectedQty: null,
      ),
      HarvesterCollectionLogEntry(
        harvesterCode: 'H-02',
        date: DateTime(2026, 1, 5),
        plotName: 'CS2',
        fruitType: 'FFB',
        quantity: 4,
        collectedQty: null,
      ),
      HarvesterCollectionLogEntry(
        harvesterCode: 'H-01',
        date: DateTime(2026, 1, 4),
        plotName: 'CS1',
        fruitType: 'FFB',
        quantity: 30,
        collectedQty: null,
      ),
    ];
    final quantities = sumFfbQuantitiesByHarvesterForDate(
      entries,
      DateTime(2026, 1, 5, 18),
    );

    expect(quantities, {'H-01': 12, 'H-02': 4});
    expect(sumFfbQuantitiesByHarvester(entries), {'H-01': 42, 'H-02': 4});
  });

  test('groups plots by Monday week with a record-extended date range', () {
    final summary = summarizeHarvesterCollections([
      HarvesterCollectionLogEntry(
        date: DateTime(2026, 1, 5, 8),
        plotName: 'CS2',
        fruitType: 'FFB',
        quantity: 20,
        collectedQty: 5,
      ),
      HarvesterCollectionLogEntry(
        date: DateTime(2026, 1, 5, 16),
        plotName: ' CS1 ',
        fruitType: 'Loose Fruit',
        quantity: 3,
        collectedQty: null,
      ),
      HarvesterCollectionLogEntry(
        date: DateTime(2026, 1, 11),
        plotName: 'CS1',
        fruitType: 'FFB',
        quantity: 10,
        collectedQty: 4,
      ),
      HarvesterCollectionLogEntry(
        date: DateTime(2026, 1, 12),
        plotName: 'CS3',
        fruitType: 'FFB',
        quantity: 8,
        collectedQty: null,
      ),
      HarvesterCollectionLogEntry(
        date: DateTime(2026, 1, 19),
        plotName: 'CS4',
        fruitType: 'FFB',
        quantity: 9,
        collectedQty: null,
      ),
      HarvesterCollectionLogEntry(
        date: DateTime(2026, 1, 24),
        plotName: 'CS4',
        fruitType: 'FFB',
        quantity: 11,
        collectedQty: null,
      ),
    ]);

    expect(
      summary.dailyLogs
          .map(
            (log) => (
              log.date,
              log.plotsVisited.join(','),
              log.ffbQty,
              log.qtyCollected,
            ),
          )
          .toList(),
      [
        (DateTime(2026, 1, 24), 'CS4', 11, null),
        (DateTime(2026, 1, 19), 'CS4', 9, null),
        (DateTime(2026, 1, 12), 'CS3', 8, null),
        (DateTime(2026, 1, 11), 'CS1', 10, 4),
        (DateTime(2026, 1, 5), 'CS1,CS2', 20, 5),
      ],
    );
    expect(
      summary.weeklyPlots
          .map(
            (week) =>
                (week.weekStart, week.weekEnd, week.plotsVisited.join(',')),
          )
          .toList(),
      [
        (DateTime(2026, 1, 19), DateTime(2026, 1, 24), 'CS4'),
        (DateTime(2026, 1, 12), DateTime(2026, 1, 16), 'CS3'),
        (DateTime(2026, 1, 5), DateTime(2026, 1, 11), 'CS1,CS2'),
      ],
    );
  });
}
