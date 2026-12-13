class HarvesterCollectionLogEntry {
  final String? harvesterCode;
  final DateTime date;
  final String? plotName;
  final String fruitType;
  final int quantity;
  final int? collectedQty;

  const HarvesterCollectionLogEntry({
    this.harvesterCode,
    required this.date,
    required this.plotName,
    required this.fruitType,
    required this.quantity,
    required this.collectedQty,
  });
}

class HarvesterDailyCollectionLog {
  final DateTime date;
  final List<String> plotsVisited;
  final int ffbQty;
  final int? qtyCollected;

  const HarvesterDailyCollectionLog({
    required this.date,
    required this.plotsVisited,
    required this.ffbQty,
    required this.qtyCollected,
  });
}

class HarvesterWeeklyPlots {
  final DateTime weekStart;
  final DateTime weekEnd;
  final List<String> plotsVisited;

  const HarvesterWeeklyPlots({
    required this.weekStart,
    required this.weekEnd,
    required this.plotsVisited,
  });
}

class HarvesterCollectionSummary {
  final List<HarvesterDailyCollectionLog> dailyLogs;
  final List<HarvesterWeeklyPlots> weeklyPlots;

  const HarvesterCollectionSummary({
    required this.dailyLogs,
    required this.weeklyPlots,
  });
}

HarvesterCollectionSummary summarizeHarvesterCollections(
  Iterable<HarvesterCollectionLogEntry> entries,
) {
  final dailyTotals = <DateTime, _DailyCollectionTotals>{};
  final plotsByWeek = <DateTime, _WeeklyPlotTotals>{};

  for (final entry in entries) {
    final date = DateTime(entry.date.year, entry.date.month, entry.date.day);
    final daily = dailyTotals.putIfAbsent(date, _DailyCollectionTotals.new);
    final weekStart = DateTime(
      date.year,
      date.month,
      date.day - (date.weekday - DateTime.monday),
    );
    final weekTotals = plotsByWeek.putIfAbsent(
      weekStart,
      () => _WeeklyPlotTotals(weekEnd: weekStart.add(const Duration(days: 4))),
    );
    if (date.isAfter(weekTotals.weekEnd)) {
      weekTotals.weekEnd = date;
    }

    final plot = entry.plotName?.trim() ?? '';
    if (plot.isNotEmpty) {
      daily.plotsVisited.add(plot);
      weekTotals.plotsVisited.add(plot);
    }

    if (entry.fruitType == 'FFB') {
      daily.ffbQty += entry.quantity;
    }
    final collectedQty = entry.collectedQty;
    if (collectedQty != null) {
      daily.qtyCollected += collectedQty;
      daily.hasCollectedQty = true;
    }
  }

  final dailyLogs = dailyTotals.entries.map((entry) {
    final plots = entry.value.plotsVisited.toList()..sort();
    return HarvesterDailyCollectionLog(
      date: entry.key,
      plotsVisited: plots,
      ffbQty: entry.value.ffbQty,
      qtyCollected: entry.value.hasCollectedQty
          ? entry.value.qtyCollected
          : null,
    );
  }).toList()..sort((a, b) => b.date.compareTo(a.date));

  final weeklyPlots =
      plotsByWeek.entries
          .where((entry) => entry.value.plotsVisited.isNotEmpty)
          .map((entry) {
            final plots = entry.value.plotsVisited.toList()..sort();
            return HarvesterWeeklyPlots(
              weekStart: entry.key,
              weekEnd: entry.value.weekEnd,
              plotsVisited: plots,
            );
          })
          .toList()
        ..sort((a, b) => b.weekStart.compareTo(a.weekStart));

  return HarvesterCollectionSummary(
    dailyLogs: dailyLogs,
    weeklyPlots: weeklyPlots,
  );
}

Map<String, int> sumFfbQuantitiesByHarvester(
  Iterable<HarvesterCollectionLogEntry> entries,
) {
  final quantitiesByHarvester = <String, int>{};

  for (final entry in entries) {
    final harvesterCode = entry.harvesterCode?.trim() ?? '';
    if (harvesterCode.isEmpty || entry.fruitType != 'FFB') continue;

    quantitiesByHarvester[harvesterCode] =
        (quantitiesByHarvester[harvesterCode] ?? 0) + entry.quantity;
  }

  return quantitiesByHarvester;
}

Map<String, int> sumFfbQuantitiesByHarvesterForDate(
  Iterable<HarvesterCollectionLogEntry> entries,
  DateTime date,
) {
  final targetDate = DateTime(date.year, date.month, date.day);
  return sumFfbQuantitiesByHarvester(
    entries.where((entry) {
      final entryDate = DateTime(
        entry.date.year,
        entry.date.month,
        entry.date.day,
      );
      return entryDate == targetDate;
    }),
  );
}

class _DailyCollectionTotals {
  final Set<String> plotsVisited = {};
  int ffbQty = 0;
  int qtyCollected = 0;
  bool hasCollectedQty = false;
}

class _WeeklyPlotTotals {
  DateTime weekEnd;
  final Set<String> plotsVisited = {};

  _WeeklyPlotTotals({required this.weekEnd});
}
