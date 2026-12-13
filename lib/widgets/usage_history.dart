import 'package:flutter/material.dart';

import '../models/appliance_icons.dart';
import '../models/recognition.dart';
import '../services/recognition_service.dart';
import '../theme.dart';

/// "Usage history" on an appliance's page (objective 2, monitoring), as a
/// table like the one the panel preferred: one row per run, newest first,
/// with its use number ("3 of 7" while learning), when it ran, how long it
/// was on (and the energy) and the turn-off limit WisePlug used that time.
/// Runs that did not count (setup, power cuts...) say why. Every appliance
/// has it, also one still being set up. Loaded when the page opens and with
/// "Refresh", not on every live update.
class UsageHistory extends StatefulWidget {
  final RecognitionService service;
  final RegisteredAppliance appliance;

  /// The app's own way of writing a length of time ("2 hr and 43 min").
  final String Function(int? seconds) duration;

  /// Uses that teach WisePlug the appliance's usual time (7).
  final int learningUses;

  /// The turn-off limit that applies now (shown at the top of the table).
  final int? currentLimitSeconds;

  /// The limit after learning = average of the last [learningUses] uses x
  /// this (1.2 = +20%), for the sum shown above the table.
  final double learnedMargin;
  const UsageHistory({
    super.key,
    required this.service,
    required this.appliance,
    required this.duration,
    this.learningUses = 7,
    this.currentLimitSeconds,
    this.learnedMargin = 1.2,
  });

  @override
  State<UsageHistory> createState() => _UsageHistoryState();
}

class _UsageHistoryState extends State<UsageHistory> {
  /// Null while loading.
  List<UsageRun>? _runs;
  bool _failed = false;

  /// "Counted uses only": hides setup runs, power cuts and the like.
  bool _countedOnly = false;

  /// "Last 7 uses only": just the uses the turn-off limit comes from.
  bool _lastOnly = false;

  /// Learned: the last [UsageHistory.learningUses] counted uses set the
  /// limit. They move with every new counted use.
  bool get _learned => widget.appliance.isLearned;
  bool _setsLimit(int? n) =>
      _learned &&
      n != null &&
      n > widget.appliance.useCount - widget.learningUses;

  static const _green = Color(0xFF2E7D32);

  /// How many runs are loaded: 30 at a time ("Show older uses" adds 30).
  static const _page = 30;
  int _limit = _page;

  /// More runs than loaded may exist (a full page came back).
  bool get _maybeOlder => (_runs?.length ?? 0) >= _limit;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _failed = false);
    try {
      final runs = await widget.service.usageHistory(
        widget.appliance.id,
        limit: _limit,
      );
      if (mounted) setState(() => _runs = runs);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  static const _months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];

  static String _day(DateTime l) => '${_months[l.month - 1]} ${l.day}';
  static String _clock(DateTime l) {
    final h = l.hour % 12 == 0 ? 12 : l.hour % 12;
    return '$h:${l.minute.toString().padLeft(2, '0')} '
        '${l.hour < 12 ? 'AM' : 'PM'}';
  }

  /// "0.25 kWh" from 100 Wh, "12 Wh" below.
  static String _energy(double wh) => wh <= 0
      ? '0 Wh'
      : wh >= 100
      ? '${(wh / 1000).toStringAsFixed(wh >= 10000 ? 1 : 2)} kWh'
      : '${wh.toStringAsFixed(wh >= 10 ? 0 : 1)} Wh';

  @override
  Widget build(BuildContext context) {
    final runs = _runs;
    final muted = TextStyle(fontSize: 16, color: context.muted);
    final week = DateTime.now().subtract(const Duration(days: 7));
    final recent = [
      for (final r in runs ?? const <UsageRun>[])
        if (r.startedAt.isAfter(week)) r,
    ];
    final weekSeconds = recent.fold(0, (s, r) => s + r.durationSeconds);
    final weekWh = recent.fold(0.0, (s, r) => s + (r.energyWh ?? 0));
    // Use numbers: the newest counted run is "Times used", then down.
    final number = <UsageRun, int>{};
    var n = widget.appliance.useCount;
    for (final r in runs ?? const <UsageRun>[]) {
      if (r.counted && n > 0) number[r] = n--;
    }
    final lastOnly = _lastOnly && _learned;
    final shown = [
      for (final r in runs ?? const <UsageRun>[])
        if (lastOnly ? _setsLimit(number[r]) : (!_countedOnly || r.counted)) r,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            const Expanded(
              child: Text(
                'Usage history',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
              ),
            ),
            TextButton.icon(
              onPressed: runs == null && !_failed ? null : _load,
              icon: const Icon(Icons.refresh),
              label: const Text('Refresh'),
            ),
          ],
        ),
        if (_failed)
          Text('Could not load the history. Check your internet.', style: muted)
        else if (runs == null)
          const Padding(
            padding: EdgeInsets.all(12),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (runs.isEmpty)
          Text('No uses yet.', style: muted)
        else ...[
          Text(
            'Last 7 days: ${recent.length} '
            '${recent.length == 1 ? 'time' : 'times'} on · '
            '${widget.duration(weekSeconds)} · ${_energy(weekWh)}',
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
          ),
          if (widget.currentLimitSeconds case final limit?)
            _currentLimit(context, limit),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Counted uses only'),
            value: _countedOnly,
            onChanged: (v) => setState(() => _countedOnly = v),
          ),
          if (_learned)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text('Last ${widget.learningUses} uses only'),
              subtitle: const Text('The uses the turn-off limit comes from'),
              value: _lastOnly,
              onChanged: (v) => setState(() => _lastOnly = v),
            ),
          if (shown.isEmpty)
            Text('No counted uses yet.', style: muted)
          else
            _table(context, shown, number),
          const SizedBox(height: 8),
          Text(
            _maybeOlder
                ? 'Showing the newest ${runs.length} runs.'
                : 'Showing all ${runs.length} '
                      '${runs.length == 1 ? 'run' : 'runs'}.',
            style: muted,
          ),
          if (_maybeOlder)
            OutlinedButton.icon(
              onPressed: () {
                setState(() => _limit += _page);
                _load();
              },
              icon: const Icon(Icons.expand_more),
              label: const Text('Show older uses'),
            ),
          const SizedBox(height: 10),
          Text(
            'Use: the first ${widget.learningUses} uses teach WisePlug how '
            'long you usually use it. After that it keeps counting.\n'
            'Turn-off limit: how long WisePlug let it run that time before '
            'warning you. It comes from the last ${widget.learningUses} '
            'uses, so it follows how you use it now.'
            '${_learned ? '\nGreen rows: the last ${widget.learningUses} '
                      'uses. When you use it again, the newest use turns '
                      'green and the oldest green one drops out.' : ''}',
            style: muted,
          ),
        ],
      ],
    );
  }

  Widget _table(
    BuildContext context,
    List<UsageRun> runs,
    Map<UsageRun, int> number,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final line = BorderSide(color: scheme.primary.withValues(alpha: .35));
    const bold = TextStyle(fontSize: 15, fontWeight: FontWeight.w800);
    const body = TextStyle(fontSize: 15);
    final small = TextStyle(fontSize: 14, color: context.muted);
    final kind = widget.appliance.kind;
    Widget cell(List<Widget> lines, {bool center = false}) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
      child: Column(
        crossAxisAlignment: center
            ? CrossAxisAlignment.center
            : CrossAxisAlignment.start,
        children: lines,
      ),
    );
    Widget head(String text) => cell([
      Text(text, style: bold, textAlign: TextAlign.center),
    ], center: true);
    return Table(
      border: TableBorder(
        top: line,
        bottom: line,
        left: line,
        right: line,
        horizontalInside: line,
        verticalInside: line,
      ),
      columnWidths: const {
        0: FlexColumnWidth(.95),
        1: FlexColumnWidth(1.6),
        2: FlexColumnWidth(1.25),
        3: FlexColumnWidth(1.25),
      },
      defaultVerticalAlignment: TableCellVerticalAlignment.middle,
      children: [
        TableRow(
          decoration: BoxDecoration(
            color: scheme.primary.withValues(alpha: .14),
          ),
          children: [
            head('Use'),
            head('When'),
            head('On for'),
            head('Turn-off limit'),
          ],
        ),
        for (final (i, r) in runs.indexed)
          TableRow(
            decoration: BoxDecoration(
              color: _setsLimit(number[r])
                  ? _green.withValues(alpha: .16)
                  : i.isOdd
                  ? scheme.primary.withValues(alpha: .04)
                  : null,
            ),
            children: [
              cell([
                if (number[r] case final n?) ...[
                  Text(
                    n <= widget.learningUses
                        ? '$n of ${widget.learningUses}'
                        : '$n',
                    style: bold,
                  ),
                  if (_setsLimit(n))
                    Text(
                      'sets limit',
                      textAlign: TextAlign.center,
                      style: small.copyWith(
                        color: _green,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                ] else
                  Text('–', style: bold.copyWith(color: context.muted)),
              ], center: true),
              cell([
                Text(_day(r.startedAt.toLocal()), style: bold),
                Text(_times(r), style: body),
                if (r.notCountedReason case final why?)
                  Text('Not counted: $why', style: small),
              ]),
              cell([
                Text(widget.duration(r.durationSeconds), style: body),
                if (r.energyWh case final wh?) Text(_energy(wh), style: small),
                ?_riceCooker(kind, r, small),
              ]),
              cell([
                Text(
                  r.limitSeconds == null
                      ? '–'
                      : widget.duration(r.limitSeconds),
                  style: body,
                ),
                if (number[r] case final n? when n <= widget.learningUses)
                  Text('(default)', style: small),
              ]),
            ],
          ),
      ],
    );
  }

  /// The limit in effect now, highlighted, with how it was set.
  Widget _currentLimit(BuildContext context, int seconds) {
    final scheme = Theme.of(context).colorScheme;
    final a = widget.appliance;
    final learning = !a.isLearned;
    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.primary.withValues(alpha: .10),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.primary.withValues(alpha: .45)),
      ),
      child: Row(
        children: [
          Icon(Icons.timer_outlined, color: scheme.primary, size: 28),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Turn-off limit now: ${widget.duration(seconds)}',
                  style: const TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                Text(
                  learning
                      ? 'Default while learning '
                            '(${a.useCount.clamp(0, widget.learningUses)} of '
                            '${widget.learningUses} uses)'
                      : _howLearned(seconds),
                  style: TextStyle(fontSize: 15, color: context.muted),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// "Average of the 7 green uses (2 hr and 16 min) + 20%", or, when the
  /// limit was raised to the minimum or cut to the appliance's cap, just
  /// where it comes from.
  String _howLearned(int seconds) {
    final usual = widget.appliance.baselineRuntimeSeconds;
    final uses = widget.learningUses;
    if (usual != null && (usual * widget.learnedMargin).round() == seconds) {
      final pct = ((widget.learnedMargin - 1) * 100).round();
      return 'Average of the $uses green uses '
          '(${widget.duration(usual)})${pct > 0 ? ' + $pct%' : ''}';
    }
    return 'From the last $uses uses (green in the table)';
  }

  /// "1:31 AM to 2:15 AM", with the end day when it ended on a later day.
  String _times(UsageRun r) {
    final start = r.startedAt.toLocal();
    final end = r.endedAt?.toLocal();
    if (end == null) return _clock(start);
    final sameDay =
        end.year == start.year &&
        end.month == start.month &&
        end.day == start.day;
    return '${_clock(start)} to ${_clock(end)}'
        '${sameDay
            ? ''
            : _nextDay(start, end)
            ? ' next day'
            : ' (${_day(end)})'}';
  }

  static bool _nextDay(DateTime start, DateTime end) {
    final d = DateTime(start.year, start.month, start.day + 1);
    return end.year == d.year && end.month == d.month && end.day == d.day;
  }

  static Widget? _riceCooker(ApplianceKind kind, UsageRun r, TextStyle style) {
    final s = riceCookerState(kind, r.averagePowerW);
    return s == null ? null : Text(s, style: style);
  }
}
