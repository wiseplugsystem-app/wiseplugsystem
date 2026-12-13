import 'dart:async';

import 'package:supabase_flutter/supabase_flutter.dart';

import '../models/recognition.dart';
import 'device_binding.dart';

/// Rule-based appliance recognition in Supabase, for the app: follows the
/// run on each outlet, answers the prompts (confirm-match), registers
/// appliances (register-sample) and manages them (manage-appliance).
///
/// Reads go straight to the tables (row-level security lets the owner read
/// their plug's rows); every write goes through an Edge Function.
class RecognitionService {
  final String deviceId;
  final SupabaseClient? _clientOverride;

  /// How often the open runs are re-read. Polling keeps it simple and well
  /// inside the free tier (one small query every few seconds while open).
  final Duration pollEvery;

  RecognitionService({
    this.deviceId = DeviceBinding.gadgetId,
    SupabaseClient? client,
    this.pollEvery = const Duration(seconds: 3),
  }) : _clientOverride = client;

  SupabaseClient get _db => _clientOverride ?? Supabase.instance.client;

  /// The open run on each outlet ('A' / 'B'), refreshed every [pollEvery],
  /// and at once when Supabase reports a change (Realtime, see
  /// [_sessionChanges]): pop-ups appear as soon as Supabase has the answer.
  Stream<Map<String, OutletSession>> openSessions() =>
      _poll(pollEvery, wake: _sessionChanges(), () async {
        final rows = await _db
            .from('outlet_sessions')
            .select()
            .eq('device_id', deviceId)
            .isFilter('ended_at', null);
        return {
          for (final r in rows)
            outletLetter(r['outlet'].toString()): OutletSession.fromRow(r),
        };
      });

  /// Supabase Realtime: a signal for every change to this plug's runs
  /// (outlet_sessions must be in the supabase_realtime publication). If the
  /// live link is off or drops (weak signal), nothing is lost: the
  /// [pollEvery] check still runs.
  Stream<void> _sessionChanges() {
    late final StreamController<void> changes;
    RealtimeChannel? channel;
    changes = StreamController<void>(
      onListen: () {
        try {
          channel = _db
              .channel('outlet_sessions_$deviceId')
              .onPostgresChanges(
                event: PostgresChangeEvent.all,
                schema: 'public',
                table: 'outlet_sessions',
                filter: PostgresChangeFilter(
                  type: PostgresChangeFilterType.eq,
                  column: 'device_id',
                  value: deviceId,
                ),
                callback: (_) {
                  if (!changes.isClosed) changes.add(null);
                },
              )
              .subscribe();
        } catch (_) {
          // No live link: the regular check keeps everything up to date.
        }
      },
      onCancel: () async {
        final c = channel;
        channel = null;
        if (c != null) {
          try {
            await _db.removeChannel(c);
          } catch (_) {}
        }
      },
    );
    return changes.stream;
  }

  /// The latest run on [outlet] ('A' / 'B'), open or ended.
  Future<OutletSession?> latestSession(String outlet) async {
    final rows = await _db
        .from('outlet_sessions')
        .select()
        .eq('device_id', deviceId)
        .eq('outlet', outletKey(outlet))
        .order('started_at', ascending: false)
        .limit(1);
    return rows.isEmpty ? null : OutletSession.fromRow(rows.first);
  }

  /// The user's appliances with their modes and where each is running.
  Future<List<RegisteredAppliance>> appliances() async {
    final results = await Future.wait([
      _db
          .from('appliance_instances')
          .select(
            'id, name, max_runtime_mins, is_learned, use_count, '
            'baseline_runtime_s, last_outlet, appliance_types(name, icon_key)',
          )
          .order('name'),
      _db.from('appliance_profiles').select().order('mode_name'),
      _db
          .from('outlet_sessions')
          .select('appliance_id, outlet')
          .isFilter('ended_at', null)
          .not('appliance_id', 'is', null),
    ]);
    final running = {
      for (final s in results[2])
        s['appliance_id'].toString(): s['outlet'].toString(),
    };
    return [
      for (final r in results[0])
        RegisteredAppliance.fromRow(
          r,
          modes: [
            for (final p in results[1])
              if (p['appliance_id'] == r['id']) ApplianceMode.fromRow(p),
          ],
          runningOn: running[r['id'].toString()],
        ),
    ];
  }

  /// The user's appliance types ("Fan", "Charger"), for the registration form.
  Future<List<String>> types() async {
    final rows = await _db.from('appliance_types').select('name').order('name');
    return [for (final r in rows) r['name'].toString()];
  }

  /// [applianceId]'s finished runs, newest first (at most [limit]), for its
  /// "Usage history". The plug reports each run twice: to recognize it
  /// (outlet_sessions, which knows the appliance) and when it ends (sessions,
  /// with its energy); they are matched by outlet and start time.
  Future<List<UsageRun>> usageHistory(
    String applianceId, {
    int limit = 30,
  }) async {
    final runs = await _db
        .from('outlet_sessions')
        .select(
          'outlet, started_at, ended_at, end_reason, features, cutoff_s, '
          'confirmed_by',
        )
        .eq('appliance_id', applianceId)
        .not('ended_at', 'is', null)
        .order('started_at', ascending: false)
        .limit(limit);
    if (runs.isEmpty) return const [];
    DateTime at(Object? v) => DateTime.parse(v as String).toUtc();
    final oldest = at(runs.last['started_at']);
    final ends = await _db
        .from('sessions')
        .select('outlet, started_at, duration_s, energy_wh, avg_power_w')
        .eq('device_id', deviceId)
        .gte(
          'started_at',
          oldest.subtract(const Duration(seconds: 5)).toIso8601String(),
        );
    Map<String, dynamic>? endOf(Map<String, dynamic> r) {
      final start = at(r['started_at']);
      for (final s in ends) {
        if (s['outlet'] == r['outlet'] &&
            at(s['started_at']).difference(start).inSeconds.abs() <= 5) {
          return s;
        }
      }
      return null;
    }

    double? number(Object? v) =>
        v is num ? v.toDouble() : double.tryParse('$v');
    return [
      for (final r in runs)
        if (endOf(r) case final s)
          UsageRun(
            startedAt: at(r['started_at']),
            outlet: r['outlet'] == 'outlet_2' ? 'B' : 'A',
            durationSeconds: s?['duration_s'] is num
                ? (s!['duration_s'] as num).toInt()
                : at(r['ended_at']).difference(at(r['started_at'])).inSeconds,
            energyWh: number(s?['energy_wh']),
            averagePowerW:
                number(s?['avg_power_w']) ??
                number((r['features'] as Map?)?['avg_power_w']),
            endReason: (r['end_reason'] ?? s?['end_reason'] ?? '').toString(),
            endedAt: at(r['ended_at']),
            limitSeconds: (r['cutoff_s'] as num?)?.toInt(),
            setup: r['confirmed_by'] == 'registration',
          ),
    ];
  }

  /// The user's types with the appliances using each ("Appliance types").
  Future<List<ApplianceType>> typeDetails() async {
    final rows = await _db
        .from('appliance_types')
        .select(
          'id, name, icon_key, default_max_runtime_mins, '
          'appliance_instances(name)',
        )
        .order('name');
    return [for (final r in rows) ApplianceType.fromRow(r)];
  }

  /// Removes a type no appliance uses (the server refuses it otherwise).
  Future<void> removeType(String typeId) =>
      _invoke('manage-appliance', {'action': 'remove-type', 'typeId': typeId});

  Future<RecognitionSettings> settings() async {
    final rows = await _db.from('recognition_config').select().limit(1);
    return rows.isEmpty
        ? const RecognitionSettings()
        : RecognitionSettings.fromRow(rows.first);
  }

  /// "Yes, this is [applianceId]" for the run [eventId].
  Future<void> confirm(String eventId, String applianceId) => _invoke(
    'confirm-match',
    {'eventId': eventId, 'applianceId': applianceId},
  );

  /// Records the run [eventId] as a registration sample. The first sample of
  /// a new appliance gives its [typeName] and [name] (both required); later
  /// samples give [applianceId]. The safe operating time and the modes are set
  /// by the system, never here.
  Future<RegistrationProgress> registerSample({
    required String eventId,
    String? applianceId,
    String? typeName,
    String? name,
    String? iconKey,
    // "Does it heat?", asked for a new type under "Other": it decides the
    // type's safe time (a name like "iron" always counts as heating).
    bool? heats,
    List<String>? levels,
    String? level,
    // "Take another sample": one more sample of a setting already saved.
    bool extra = false,
  }) async => RegistrationProgress.fromJson(
    await _invoke('register-sample', {
      'eventId': eventId,
      'applianceId': ?applianceId,
      'typeName': ?typeName,
      'name': ?name,
      'iconKey': ?iconKey,
      'heats': ?heats,
      // A new appliance's settings, and the one this sample is for.
      'levels': ?levels,
      'level': ?level,
      if (extra) 'extra': true,
    }),
  );

  Future<void> rename(String applianceId, String name) => _invoke(
    'manage-appliance',
    {'action': 'rename', 'applianceId': applianceId, 'name': name},
  );

  /// What the appliance is ("Flat iron"); it gets that type's safe time.
  /// [idleOutlets]: the outlets ('outlet_1', 'outlet_2') the online plug
  /// shows with nothing running now, so the server can close a run whose
  /// end never arrived instead of saying the appliance is running.
  Future<void> changeType(
    String applianceId,
    String typeName,
    String? iconKey, {
    List<String> idleOutlets = const [],
  }) => _invoke('manage-appliance', {
    'action': 'change-type',
    'applianceId': applianceId,
    'typeName': typeName,
    'iconKey': ?iconKey,
    'idleOutlets': idleOutlets,
  });

  Future<void> deleteAppliance(
    String applianceId, {
    List<String> idleOutlets = const [],
  }) => _invoke('manage-appliance', {
    'action': 'delete',
    'applianceId': applianceId,
    'idleOutlets': idleOutlets,
  });

  Future<Map<String, dynamic>> _invoke(
    String function,
    Map<String, dynamic> body,
  ) async {
    try {
      final res = await _db.functions.invoke(
        function,
        body: {'deviceId': deviceId, ...body},
      );
      return (res.data as Map).cast<String, dynamic>();
    } on FunctionException catch (e) {
      final details = e.details;
      throw StateError(
        details is Map && details['error'] != null
            ? '${details['error']}'
            : 'Could not reach WisePlug\'s server ($function, ${e.status}).',
      );
    }
  }
}

/// A stream that runs [load] now and then every [every] while it is listened
/// to; a failed load is reported as an error and the next one is tried.
/// [wake]: also run it at once on each of its events (e.g. a Realtime change).
Stream<T> _poll<T>(
  Duration every,
  Future<T> Function() load, {
  Stream<void>? wake,
}) {
  late final StreamController<T> controller;
  Timer? timer;
  StreamSubscription<void>? woken;
  var busy = false, again = false;
  Future<void> tick() async {
    if (busy) {
      again = true; // a change came in meanwhile: load once more after
      return;
    }
    busy = true;
    try {
      final value = await load();
      if (controller.hasListener) controller.add(value);
    } catch (error, stack) {
      if (controller.hasListener) controller.addError(error, stack);
    } finally {
      busy = false;
    }
    if (again && controller.hasListener) {
      again = false;
      await tick();
    }
  }

  controller = StreamController<T>(
    onListen: () {
      tick();
      timer = Timer.periodic(every, (_) => tick());
      woken = wake?.listen((_) => tick(), onError: (_) {});
    },
    onCancel: () {
      timer?.cancel();
      woken?.cancel();
    },
  );
  return controller.stream;
}
