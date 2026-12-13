// Rule-based appliance recognition as the app sees it: the run on each outlet
// (Supabase outlet_sessions, written by recognize-appliance) and the user's
// registered appliances with their mode profiles.
import 'dart:math' as math;

import 'appliance_icons.dart';
import 'esp32_data.dart' show sensorNumber;

/// recognize-appliance's verdict on the run on one outlet.
enum RecognitionStatus {
  recognizing('RECOGNIZING'),
  unknown('UNKNOWN'),
  ambiguous('AMBIGUOUS'),
  sameTypeInUse('SAME_TYPE_IN_USE'),
  provisional('MATCHED_PROVISIONAL'),
  confirmed('MATCHED_CONFIRMED');

  final String wire;
  const RecognitionStatus(this.wire);

  static RecognitionStatus parse(Object? value) => RecognitionStatus.values
      .firstWhere((s) => s.wire == value, orElse: () => recognizing);

  /// The user is asked: these loads run on the safe default limit until then.
  bool get needsAnswer =>
      this == unknown || this == ambiguous || this == sameTypeInUse;
}

/// Outlet letter of a Supabase outlet key: outlet_1 -> A, outlet_2 -> B.
String outletLetter(String key) => key == 'outlet_2' ? 'B' : 'A';
String outletKey(String letter) => letter == 'B' ? 'outlet_2' : 'outlet_1';

/// An appliance offered in a prompt ("Is this Fan 1 or Fan 2?").
class RecognitionCandidate {
  final String applianceId, name, typeName, modeName;
  final double? score;

  /// A charger (phone or laptop): offered as "which charger is it".
  final bool charger;

  RecognitionCandidate.fromJson(Map<String, dynamic> j)
    : applianceId = j['applianceId'].toString(),
      name = j['name']?.toString() ?? 'Appliance',
      typeName = j['typeName']?.toString() ?? '',
      modeName = j['modeName']?.toString() ?? '',
      score = sensorNumber(j['score']),
      charger = j['charger'] == true;
}

/// SAME_TYPE_IN_USE: "This looks like another Fan. Register as Fan 2?"
class RegisterSuggestion {
  final String typeName, name, resembles;
  RegisterSuggestion.fromJson(Map<String, dynamic> j)
    : typeName = j['typeName']?.toString() ?? '',
      name = j['name']?.toString() ?? '',
      resembles = j['resembles']?.toString() ?? '';
}

Map<String, dynamic> _map(Object? v) =>
    v is Map ? v.map((k, v) => MapEntry('$k', v)) : <String, dynamic>{};

/// One run on one outlet (an outlet_sessions row).
class OutletSession {
  final String eventId, deviceId, outlet;
  final int stage;
  final RecognitionStatus status;
  final String? applianceId, applianceName, modeName, confirmedBy;
  final List<RecognitionCandidate> candidates;
  final RecognitionCandidate? suggested;
  final RegisterSuggestion? registerAs;
  final String? promptText, reason;

  /// A charger's reading (recognizeWithChargers): the pop-up only confirms
  /// the charger or picks which charger / phone it is, never "register new".
  final bool chargerChoice;
  final int cutoffSeconds;
  final DateTime startedAt;
  final DateTime? endedAt;

  /// The run's average power as WisePlug measured it (its Stage 1, then
  /// Stage 2 summary), or null before then (about 10 s in).
  final double? measuredPowerW;

  OutletSession.fromRow(Map<String, dynamic> r)
    : eventId = r['event_id'].toString(),
      deviceId = r['device_id'].toString(),
      outlet = r['outlet'].toString(),
      stage = (r['stage'] as num?)?.toInt() ?? 0,
      status = RecognitionStatus.parse(r['status']),
      applianceId = r['appliance_id'] as String?,
      applianceName = _map(r['candidates'])['applianceName'] as String?,
      modeName = _map(r['candidates'])['modeName'] as String?,
      confirmedBy = r['confirmed_by'] as String?,
      candidates = [
        for (final c
            in (_map(r['candidates'])['candidates'] as List?) ?? const [])
          if (c is Map) RecognitionCandidate.fromJson(_map(c)),
      ],
      suggested = _map(r['candidates'])['suggested'] is Map
          ? RecognitionCandidate.fromJson(
              _map(_map(r['candidates'])['suggested']),
            )
          : null,
      registerAs = _map(r['candidates'])['registerAs'] is Map
          ? RegisterSuggestion.fromJson(
              _map(_map(r['candidates'])['registerAs']),
            )
          : null,
      promptText = r['prompt_text'] as String?,
      reason = _map(r['candidates'])['reason'] as String?,
      chargerChoice = _map(r['candidates'])['chargerChoice'] == true,
      cutoffSeconds = (r['cutoff_s'] as num?)?.toInt() ?? 1800,
      startedAt = DateTime.parse(r['started_at'].toString()).toUtc(),
      endedAt = r['ended_at'] == null
          ? null
          : DateTime.parse(r['ended_at'].toString()).toUtc(),
      measuredPowerW = sensorNumber(_map(r['features'])['avg_power_w']);

  String get outletName => outletLetter(outlet);
  bool get isOpen => endedAt == null;

  /// Stage 2 has arrived: the run is fully measured and can be registered.
  bool get measured => stage >= 2;

  /// WisePlug thinks this is a registered appliance and nobody has answered
  /// yet: "Is this X, or a new appliance?" (Stage 1, or confirmed by itself
  /// at Stage 2: confirmed_by "stage2").
  bool get askIsThis =>
      status == RecognitionStatus.provisional ||
      (status == RecognitionStatus.confirmed && confirmedBy == 'stage2');
}

/// One mode profile of an appliance ("Normal", "Low", "High").
class ApplianceMode {
  final String id, name;
  final int sampleCount;
  final double? meanPowerW, meanPf;

  /// A setting registered by level ("Speed 2"): the samples it needs and its
  /// place in the list. Null for profiles made the old way (3 samples).
  final int? requiredSamples, levelPosition;

  ApplianceMode.fromRow(Map<String, dynamic> r)
    : id = r['id'].toString(),
      name = r['mode_name']?.toString() ?? 'Normal',
      sampleCount = (r['sample_count'] as num?)?.toInt() ?? 0,
      requiredSamples = (r['required_samples'] as num?)?.toInt(),
      levelPosition = (r['level_position'] as num?)?.toInt(),
      meanPowerW = sensorNumber(r['avg_power_w_mean']),
      meanPf = sensorNumber(r['avg_pf_mean']);
}

/// A registered appliance (an appliance_instances row) and its modes.
/// Types that are surely not heating appliances (2026-11-23): while still
/// learning they get [nonHeatingLearningSeconds] (4 h) instead of the 30-minute
/// default. The same list as NON_HEATING_ICON_KEYS in
/// supabase/functions/_shared/matching.ts.
const nonHeatingKinds = {
  'fan',
  'tv',
  'refrigerator',
  'laptop_charger',
  'phone_charger',
  'lamp',
};
const nonHeatingLearningSeconds = 4 * 3600;

/// One finished run of an appliance, for its "Usage history": an
/// outlet_sessions row, with the duration and energy of its matching
/// sessions row (same plug, outlet and start time) when there is one.
class UsageRun {
  final DateTime startedAt;
  final String outlet; // "A" / "B"
  final int durationSeconds;
  final double? energyWh, averagePowerW;
  final String endReason;

  /// When it ended; null if not known.
  final DateTime? endedAt;

  /// The turn-off limit WisePlug used for this run (outlet_sessions.cutoff_s).
  final int? limitSeconds;

  /// A registration run ("Setup"): never counted as a use.
  final bool setup;
  const UsageRun({
    required this.startedAt,
    required this.outlet,
    required this.durationSeconds,
    required this.endReason,
    this.energyWh,
    this.averagePowerW,
    this.endedAt,
    this.limitSeconds,
    this.setup = false,
  });

  /// Counted as a use ("Times used"), by log-session's rule: a confirmed run
  /// of at least 10 s that the appliance or the user ended, or (while
  /// learning) one that reached its limit and was switched off by the plug
  /// (the limit plus the plug's 63 s warning).
  bool get counted {
    if (setup || durationSeconds < 10) return false;
    if (endReason == 'APPLIANCE_OFF' || endReason == 'TURNED_OFF') return true;
    final limit = limitSeconds;
    return endReason == 'LOCKED_OUT' &&
        limit != null &&
        durationSeconds >= limit + 62 &&
        durationSeconds <= limit + 65;
  }

  /// Why a run is not counted, in plain words (null when it is counted).
  String? get notCountedReason {
    if (counted) return null;
    if (setup) return 'Setup';
    if (durationSeconds < 10) return 'Too short';
    return switch (endReason) {
      'LOCKED_OUT' => 'Power cut or safety stop',
      'NOT_RUNNING' ||
      'SUPERSEDED' ||
      'STALE' ||
      'REBOOT' ||
      'ENDED' => 'Plug restarted',
      _ => 'Not counted',
    };
  }

  /// How it ended, in plain words.
  String get howItEnded => switch (endReason) {
    'APPLIANCE_OFF' => 'Switched off or unplugged',
    'TURNED_OFF' => 'Turned off in WisePlug',
    'LOCKED_OUT' => 'Turned off for safety, or a power cut',
    'NOT_RUNNING' || 'SUPERSEDED' || 'STALE' => 'Ended (plug restarted)',
    _ => 'Ended',
  };
}

/// One of the user's appliance types (an appliance_types row), for the
/// "Appliance types" page.
class ApplianceType {
  final String id, name;
  final String? iconKey;

  /// Its maximum safe time (a heating type's cap, otherwise 7 days: none).
  final int maxMinutes;

  /// The registered appliances of this type: it can be removed when empty.
  final List<String> usedBy;

  ApplianceType.fromRow(Map<String, dynamic> r)
    : id = r['id'].toString(),
      name = r['name'].toString(),
      iconKey = r['icon_key']?.toString(),
      maxMinutes = (r['default_max_runtime_mins'] as num?)?.toInt() ?? 30,
      usedBy = [
        for (final a in (r['appliance_instances'] as List?) ?? const [])
          _map(a)['name'].toString(),
      ];

  ApplianceKind get kind => kindForType(name, iconKey: iconKey);

  /// The safe time of its appliances until their 7 uses are learned.
  int learningSeconds(RecognitionSettings s) =>
      (iconKey == nonHeatingKey || nonHeatingKinds.contains(kind.key)
              ? math.max(s.defaultCutoffMinutes * 60, nonHeatingLearningSeconds)
              : s.defaultCutoffMinutes * 60)
          .clamp(0, maxMinutes * 60);
}

class RegisteredAppliance {
  final String id, name, typeName;

  /// Its type's icon (appliance_types.icon_key), if stored.
  final String? typeIconKey;
  final int cutoffMinutes;
  final bool isLearned;
  final int useCount;
  final int? baselineRuntimeSeconds;
  final String? lastOutlet;
  final List<ApplianceMode> modes;

  /// The outlet it is running on now (an open outlet session), or null.
  final String? runningOn;

  RegisteredAppliance.fromRow(
    Map<String, dynamic> r, {
    required this.modes,
    this.runningOn,
  }) : id = r['id'].toString(),
       name = r['name'].toString(),
       typeName = _map(r['appliance_types'])['name']?.toString() ?? 'Appliance',
       typeIconKey = _map(r['appliance_types'])['icon_key']?.toString(),
       cutoffMinutes = (r['max_runtime_mins'] as num?)?.toInt() ?? 30,
       isLearned = r['is_learned'] == true,
       useCount = (r['use_count'] as num?)?.toInt() ?? 0,
       baselineRuntimeSeconds = (r['baseline_runtime_s'] as num?)?.toInt(),
       lastOutlet = r['last_outlet'] as String?;

  /// The safe time the plug enforces, in seconds. [cutoffMinutes]
  /// (max_runtime_mins) is only a ceiling: a heating appliance's cap (iron
  /// 60 min...), otherwise 7 days, i.e. none. Until its 7 uses are learned:
  /// the default (30 min). Then: its usual time x learned_margin, at least
  /// min_learned_cutoff, never above that ceiling. The same rule as confirmedCutoffS()
  /// (supabase/functions/_shared/matching.ts), which sets the plug's cutoff.
  int safeTimeSeconds(RecognitionSettings s) {
    final own = cutoffMinutes * 60;
    final usual = baselineRuntimeSeconds;
    // Still learning: the default, or a heating cap if shorter (a kettle).
    // A non-heating type (fan, charger…): 4 h instead of the default.
    if (!isLearned || usual == null) {
      final learning =
          typeIconKey == nonHeatingKey || nonHeatingKinds.contains(kind.key)
          ? math.max(s.defaultCutoffMinutes * 60, nonHeatingLearningSeconds)
          : s.defaultCutoffMinutes * 60;
      return learning.clamp(0, own);
    }
    final learned = (usual * s.learnedMargin).clamp(
      s.minLearnedCutoffMinutes * 60.0,
      double.infinity,
    );
    return learned.round().clamp(0, own);
  }

  /// What it is, for its icon (lib/models/appliance_icons.dart).
  ApplianceKind get kind => kindForType(typeName, iconKey: typeIconKey);

  /// Its settings, registered by level, in order (empty: registered the old
  /// way, 3 samples in one profile).
  List<ApplianceMode> get levels => [
    ...modes.where((m) => m.requiredSamples != null),
  ]..sort((a, b) => (a.levelPosition ?? 99).compareTo(b.levelPosition ?? 99));

  /// Samples registration needs in all, and has ([legacy]: the old count).
  int samplesNeeded(int legacy) => levels.isEmpty
      ? legacy
      : levels.fold(0, (sum, m) => sum + m.requiredSamples!);
  int samplesDone(int legacy) => levels.isEmpty
      ? (modes.isEmpty
            ? 0
            : modes.map((m) => m.sampleCount).reduce((x, y) => x < y ? x : y))
      : levels.fold(
          0,
          (sum, m) =>
              sum +
              (m.sampleCount < m.requiredSamples!
                  ? m.sampleCount
                  : m.requiredSamples!),
        );

  /// The setting the next sample is for, or null.
  String? get nextLevel {
    for (final m in levels) {
      if (m.sampleCount < m.requiredSamples!) return m.name;
    }
    return null;
  }

  /// Registration is finished: every setting has its sample (or, the old way,
  /// a mode has all [requiredSamples]).
  bool isReady(int requiredSamples) => levels.isEmpty
      ? modes.any((m) => m.sampleCount >= requiredSamples)
      : nextLevel == null;
}

/// The numbers the app shows from recognition_config.
class RecognitionSettings {
  final int registrationSamples, defaultCutoffMinutes, learningUses;

  /// Samples for each setting when registering by level.
  final int samplesPerLevel;

  /// A charger's samples: its power changes with the battery.
  final int samplesPerCharger;

  /// After the 7 uses: safe time = usual time x [learnedMargin], at least
  /// [minLearnedCutoffMinutes].
  final double learnedMargin;
  final int minLearnedCutoffMinutes;

  /// recognition_config.floor_power_pct: how close two powers count as "the
  /// same" (registration's "same as Level 1" warning uses it too).
  final double floorPowerPct;
  const RecognitionSettings({
    this.registrationSamples = 3,
    this.defaultCutoffMinutes = 30,
    this.learningUses = 7,
    this.samplesPerLevel = 1,
    this.samplesPerCharger = 3,
    this.learnedMargin = 1.2,
    this.minLearnedCutoffMinutes = 5,
    this.floorPowerPct = 0.10,
  });
  RecognitionSettings.fromRow(Map<String, dynamic> r)
    : learnedMargin = sensorNumber(r['learned_margin']) ?? 1.2,
      floorPowerPct = sensorNumber(r['floor_power_pct']) ?? 0.10,
      minLearnedCutoffMinutes =
          (r['min_learned_cutoff_minutes'] as num?)?.toInt() ?? 5,
      registrationSamples = (r['registration_samples'] as num?)?.toInt() ?? 3,
      samplesPerLevel = (r['samples_per_level'] as num?)?.toInt() ?? 1,
      samplesPerCharger = (r['samples_per_charger'] as num?)?.toInt() ?? 3,
      defaultCutoffMinutes =
          (r['default_cutoff_minutes'] as num?)?.toInt() ?? 30,
      learningUses = (r['learning_uses'] as num?)?.toInt() ?? 7;
}

/// register-sample's reply.
class RegistrationProgress {
  final String applianceId, applianceName, profileId, modeName;
  final int samplesCollected, samplesRequired;
  final bool complete;

  /// The setting the next sample is for ("Speed 2"), or null.
  final String? nextLevel;

  RegistrationProgress.fromJson(Map<String, dynamic> j)
    : applianceId = _map(j['appliance'])['id'].toString(),
      applianceName = _map(j['appliance'])['name'].toString(),
      profileId = _map(j['profile'])['id'].toString(),
      modeName = _map(j['profile'])['modeName']?.toString() ?? 'Normal',
      samplesCollected = (j['samplesCollected'] as num).toInt(),
      samplesRequired = (j['samplesRequired'] as num).toInt(),
      complete = j['complete'] == true,
      nextLevel = j['nextLevel']?.toString();
}
