import 'package:flutter/material.dart';

import '../models/appliance_icons.dart';
import '../models/recognition.dart';
import '../services/recognition_service.dart';
import '../theme.dart';

/// "Usage history" on an appliance's page (objective 2, monitoring): its
/// last runs, newest first, with how long each lasted, the energy it used,
/// the outlet and how it ended, and a total for the last 7 days. Loaded once
/// when the page opens (and with "Refresh"), not on every live update.
class UsageHistory extends StatefulWidget {
  final RecognitionService service;
  final RegisteredAppliance appliance;

  /// The app's own way of writing a length of time ("2 hr and 43 min").
  final String Function(int? seconds) duration;
  const UsageHistory({
    super.key,
    required this.service,
    required this.appliance,
    required this.duration,
  });

  @override
  State<UsageHistory> createState() => _UsageHistoryState();
}

class _UsageHistoryState extends State<UsageHistory> {
  /// Null while loading.
  List<UsageRun>? _runs;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _failed = false);
    try {
      final runs = await widget.service.usageHistory(widget.appliance.id);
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

  /// "Dec 9, 12:40 PM" (the phone's local time).
  static String _when(DateTime t) {
    final l = t.toLocal();
    final h = l.hour % 12 == 0 ? 12 : l.hour % 12;
    return '${_months[l.month - 1]} ${l.day}, $h:'
        '${l.minute.toString().padLeft(2, '0')} ${l.hour < 12 ? 'AM' : 'PM'}';
  }

  /// "0.25 kWh" from 1 kWh up to 3 decimals, "12 Wh" below.
  static String _energy(double wh) => wh >= 100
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
    final kind = widget.appliance.kind;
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
            '${recent.length == 1 ? 'use' : 'uses'} · '
            '${widget.duration(weekSeconds)} · ${_energy(weekWh)}',
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 8),
          for (final r in runs)
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _when(r.startedAt),
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      [
                        'On for ${widget.duration(r.durationSeconds)}',
                        if (r.energyWh case final wh?) _energy(wh),
                        'Outlet ${r.outlet}',
                        ?riceCookerState(kind, r.averagePowerW),
                      ].join(' · '),
                      style: const TextStyle(fontSize: 16),
                    ),
                    Text(r.howItEnded, style: muted),
                  ],
                ),
              ),
            ),
        ],
      ],
    );
  }
}
