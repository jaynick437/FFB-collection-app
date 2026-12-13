class HarvesterAttendanceEntry {
  final String? harvesterCode;
  final DateTime date;
  final int quantity;

  const HarvesterAttendanceEntry({
    required this.harvesterCode,
    required this.date,
    required this.quantity,
  });
}

class WeeklyHarvesterAttendance {
  final DateTime weekStart;
  final DateTime weekEnd;
  final String harvesterCode;
  final int daysPresent;
  final int totalFruits;
  final int daysWithAttendance;
  final int averageHarvestersPresent;

  const WeeklyHarvesterAttendance({
    required this.weekStart,
    required this.weekEnd,
    required this.harvesterCode,
    required this.daysPresent,
    required this.totalFruits,
    required this.daysWithAttendance,
    required this.averageHarvestersPresent,
  });
}

class MonthlyHarvesterAttendance {
  final DateTime monthStart;
  final int daysWithAttendance;
  final int? averageHarvestersPresent;

  const MonthlyHarvesterAttendance({
    required this.monthStart,
    required this.daysWithAttendance,
    required this.averageHarvestersPresent,
  });
}

List<WeeklyHarvesterAttendance> summarizeWeeklyHarvesterAttendance(
  Iterable<HarvesterAttendanceEntry> entries,
) {
  final attendanceByWeekAndHarvester =
      <DateTime, Map<String, _HarvesterWeekTotals>>{};
  final weekEndByWeek = <DateTime, DateTime>{};
  final attendanceDatesByWeek = <DateTime, Set<DateTime>>{};

  for (final entry in entries) {
    final harvesterCode = entry.harvesterCode?.trim() ?? '';
    if (harvesterCode.isEmpty) continue;

    final date = DateTime(entry.date.year, entry.date.month, entry.date.day);
    final weekStart = DateTime(
      date.year,
      date.month,
      date.day - (date.weekday - DateTime.monday),
    );
    final minimumWeekEnd = weekStart.add(const Duration(days: 4));
    final currentWeekEnd = weekEndByWeek[weekStart] ?? minimumWeekEnd;
    if (date.isAfter(currentWeekEnd)) {
      weekEndByWeek[weekStart] = date;
    } else {
      weekEndByWeek.putIfAbsent(weekStart, () => minimumWeekEnd);
    }
    (attendanceDatesByWeek[weekStart] ??= <DateTime>{}).add(date);
    final daysByHarvester = attendanceByWeekAndHarvester.putIfAbsent(
      weekStart,
      () => {},
    );
    final totals = daysByHarvester.putIfAbsent(
      harvesterCode,
      () => _HarvesterWeekTotals(),
    );
    totals.daysPresent.add(date);
    totals.totalFruits += entry.quantity;
  }

  final attendance = <WeeklyHarvesterAttendance>[];
  for (final week in attendanceByWeekAndHarvester.entries) {
    final daysWithAttendance = attendanceDatesByWeek[week.key]!.length;
    final totalHarvesterDays = week.value.values.fold<int>(
      0,
      (total, harvester) => total + harvester.daysPresent.length,
    );
    final averageHarvestersPresent = (totalHarvesterDays / daysWithAttendance)
        .floor();
    for (final harvester in week.value.entries) {
      attendance.add(
        WeeklyHarvesterAttendance(
          weekStart: week.key,
          weekEnd: weekEndByWeek[week.key]!,
          harvesterCode: harvester.key,
          daysPresent: harvester.value.daysPresent.length,
          totalFruits: harvester.value.totalFruits,
          daysWithAttendance: daysWithAttendance,
          averageHarvestersPresent: averageHarvestersPresent,
        ),
      );
    }
  }

  attendance.sort((a, b) {
    final byWeek = b.weekStart.compareTo(a.weekStart);
    return byWeek != 0 ? byWeek : a.harvesterCode.compareTo(b.harvesterCode);
  });

  return attendance;
}

List<MonthlyHarvesterAttendance> summarizeMonthlyHarvesterAttendance(
  Iterable<HarvesterAttendanceEntry> entries, {
  required DateTime throughMonth,
}) {
  final attendanceByMonthAndHarvester =
      <DateTime, Map<String, Set<DateTime>>>{};
  final attendanceDatesByMonth = <DateTime, Set<DateTime>>{};

  for (final entry in entries) {
    final harvesterCode = entry.harvesterCode?.trim() ?? '';
    if (harvesterCode.isEmpty) continue;

    final date = DateTime(entry.date.year, entry.date.month, entry.date.day);
    final monthStart = DateTime(date.year, date.month);
    (attendanceDatesByMonth[monthStart] ??= <DateTime>{}).add(date);
    final daysByHarvester = attendanceByMonthAndHarvester.putIfAbsent(
      monthStart,
      () => {},
    );
    (daysByHarvester[harvesterCode] ??= <DateTime>{}).add(date);
  }

  final monthlyAttendance = <MonthlyHarvesterAttendance>[];
  final lastMonth = DateTime(throughMonth.year, throughMonth.month);
  for (var monthOffset = 0; monthOffset < 3; monthOffset++) {
    final monthStart = DateTime(lastMonth.year, lastMonth.month - monthOffset);
    final harvesters = attendanceByMonthAndHarvester[monthStart] ?? {};
    final daysWithAttendance = attendanceDatesByMonth[monthStart]?.length ?? 0;
    final totalHarvesterDays = harvesters.values.fold<int>(
      0,
      (total, dates) => total + dates.length,
    );
    monthlyAttendance.add(
      MonthlyHarvesterAttendance(
        monthStart: monthStart,
        daysWithAttendance: daysWithAttendance,
        averageHarvestersPresent: daysWithAttendance == 0
            ? null
            : (totalHarvesterDays / daysWithAttendance).floor(),
      ),
    );
  }

  return monthlyAttendance;
}

class _HarvesterWeekTotals {
  final Set<DateTime> daysPresent = {};
  int totalFruits = 0;
}
