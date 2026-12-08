import 'dart:async';

import 'package:flutter/material.dart';

import '../theme.dart';

import '../models/appliance_icons.dart';
import '../models/recognition.dart';
import '../services/recognition_service.dart';

/// What the registration pop-up asks the user to do next, decided from the
/// newest run on either outlet.
enum RegistrationStep {
  /// Plug in or switch on the appliance.
  plugIn,

  /// It was already running before registration started: switch it off and
  /// on again, so the plug measures a fresh start.
  restart,

  /// Running; WisePlug is measuring it (Stage 2 comes about a minute in).
  measuring,

  /// Fully measured: record this run as a sample now.
  record,

  /// Recorded; switch it off or unplug it before the next plug-in.
  switchOff,

  /// That run ended before it was fully measured.
  tooShort,

  /// WisePlug recognized this run as a setting the appliance already has
  /// (e.g. the same fan speed again): it is not saved; use another setting.
  alreadyDone,
}

/// The guided "plug it in 3 times" flow as a small state machine, without
/// any UI or network (unit-tested). Each run on the outlet counts once.
class RegistrationTracker {
  /// Runs that started before this (minus a little clock tolerance) were
  /// already going when the user opened registration.
  final DateTime startedAt;

  /// A run the user registers straight from a prompt counts even though it
  /// started earlier.
  final String? initialEventId;

  final _used = <String>{};
  String? _lastRecorded;
  bool _waitingForOff = false;

  /// The appliance being registered, once known (after its first sample):
  /// a run WisePlug recognizes as one of its saved settings is a repeat.
  String? applianceId;

  /// Taking an extra sample of a saved setting: a run WisePlug recognizes as
  /// this appliance is exactly what is wanted, so it is not "already saved".
  bool allowRepeat = false;

  RegistrationTracker({
    required this.startedAt,
    this.initialEventId,
    this.applianceId,
  });

  /// [s] matched a setting [applianceId] already has (alone, or as one of the
  /// appliances it could be).
  bool isRepeat(OutletSession s) =>
      applianceId != null &&
      (s.applianceId == applianceId ||
          s.candidates.any((c) => c.applianceId == applianceId));

  /// [s] started after registration began (or is the run from the pop-up).
  bool isFresh(OutletSession s) =>
      s.eventId == initialEventId ||
      !s.startedAt.isBefore(startedAt.subtract(const Duration(seconds: 5)));

  RegistrationStep next(OutletSession? latest) {
    if (_waitingForOff) {
      // Still the run just recorded, still running: wait for it to stop.
      if (latest != null && latest.eventId == _lastRecorded && latest.isOpen) {
        return RegistrationStep.switchOff;
      }
      _waitingForOff = false;
    }
    final s = latest;
    if (s == null || _used.contains(s.eventId)) return RegistrationStep.plugIn;
    if (!isFresh(s)) {
      return s.isOpen ? RegistrationStep.restart : RegistrationStep.plugIn;
    }
    // The same setting again (e.g. a fan speed already done): never saved,
    // unless the user said they switched setting (levels a few watts apart).
    if (!allowRepeat && isRepeat(s) && !_switched.contains(s.eventId)) {
      // Settings registered in order: measured to the end first, then the
      // user is asked "Did you switch to Level 3?" (not refused early).
      if (askFirst && s.isOpen && !s.measured) {
        return RegistrationStep.measuring;
      }
      if (!s.isOpen) {
        _used.add(s.eventId);
        return RegistrationStep.plugIn;
      }
      return RegistrationStep.alreadyDone;
    }
    if (s.measured) return RegistrationStep.record;
    if (!s.isOpen) {
      _used.add(s.eventId);
      return RegistrationStep.tooShort;
    }
    return RegistrationStep.measuring;
  }

  /// [eventId] became a sample: wait for the appliance to be switched off.
  void recorded(String eventId) {
    _used.add(eventId);
    _lastRecorded = eventId;
    _waitingForOff = true;
  }

  /// [eventId] could not be used (the server refused it): skip it.
  void skip(String eventId) => _used.add(eventId);

  /// Runs that look like a saved setting, but the user said they switched
  /// to the next setting: saved as that one.
  final _switched = <String>{};
  void switched(String eventId) => _switched.add(eventId);

  /// The user is asked about a run that looks like a saved setting (settings
  /// registered in order, not a heating appliance): it is measured to the
  /// end instead of refused at once.
  bool askFirst = false;

  /// [s] is a fully measured new run that would be refused as a setting this
  /// appliance already has (see [next]): worth asking about first.
  /// Asked as soon as it looks like one (while still measuring, or measured).
  bool looksRepeated(OutletSession s) =>
      !allowRepeat &&
      isRepeat(s) &&
      (s.measured || s.isOpen) &&
      isFresh(s) &&
      !_used.contains(s.eventId) &&
      !_switched.contains(s.eventId);
}

/// Shows the registration pop-up for the run [fromSession]: WisePlug detected
/// a new appliance. Registration only ever starts here. Returns true when at
/// least one sample was saved.
Future<bool?> showRegistrationDialog(
  BuildContext context, {
  required RecognitionService service,
  OutletSession? fromSession,
  RegisteredAppliance? appliance,
  String? typeName,
  String? name,
  List<RegisteredAppliance> unfinished = const [],
  RecognitionSettings settings = const RecognitionSettings(),
  double? Function(String outlet)? livePowerW,
  String? addLevel,
  String? extraLevel,
}) => showDialog<bool>(
  context: context,
  barrierDismissible: false,
  builder: (_) => RegistrationDialog(
    service: service,
    fromSession: fromSession,
    appliance: appliance,
    typeName: typeName,
    name: name,
    unfinished: unfinished,
    settings: settings,
    livePowerW: livePowerW,
    addLevel: addLevel,
    extraLevel: extraLevel,
  ),
);

/// The registration pop-up: "New appliance detected", the type and name
/// (both required), then the guided plug-ins (3 in all; the run that opened
/// the pop-up is the first). It can also continue an appliance whose
/// registration was left unfinished. The safe operating time and the modes
/// are set by the system, never here.
class RegistrationDialog extends StatefulWidget {
  final RecognitionService service;

  /// Continue this appliance (still collecting samples); null for a new one.
  final RegisteredAppliance? appliance;

  /// The run that opened the pop-up, if any. Either outlet can be used:
  /// appliances are portable, so registration watches both.
  final OutletSession? fromSession;
  final String? typeName, name;

  /// Appliances whose registration is unfinished: the new load may be one.
  final List<RegisteredAppliance> unfinished;
  final RecognitionSettings settings;
  final Duration pollEvery;

  /// The outlet's live watts ('A' / 'B'), shown while a sample is measured.
  final double? Function(String outlet)? livePowerW;

  /// For a registered [appliance] (its page): a new setting to add, or one
  /// more sample of one of its settings. The steps start at once.
  final String? addLevel, extraLevel;

  const RegistrationDialog({
    super.key,
    required this.service,
    this.appliance,
    this.fromSession,
    this.typeName,
    this.name,
    this.unfinished = const [],
    this.settings = const RecognitionSettings(),
    this.pollEvery = const Duration(seconds: 2),
    this.livePowerW,
    this.addLevel,
    this.extraLevel,
  });

  @override
  State<RegistrationDialog> createState() => _RegistrationDialogState();
}

class _RegistrationDialogState extends State<RegistrationDialog> {
  final _form = GlobalKey<FormState>();
  late final _type = TextEditingController(text: widget.typeName ?? '');
  late final _name = TextEditingController(text: widget.name ?? '');
  List<String> _types = [];

  /// "Other" was picked: the type is typed in.
  late bool _otherType =
      (widget.typeName ?? '').isNotEmpty &&
      !applianceKinds.any(
        (k) => k.label.toLowerCase() == widget.typeName!.toLowerCase(),
      );
  String? _typeError;

  /// "Does it heat?", for a new type typed in under "Other" (null: not
  /// answered yet). It decides the type's safe time.
  bool? _heats;
  String? _heatsError;

  /// Asked only for a new type: one already in the list has its safe time,
  /// and a charger is known by its name.
  bool get _askHeats {
    final typed = _type.text.trim().toLowerCase();
    return _newAppliance &&
        _otherType &&
        !_isCharger(_kind) &&
        isOwnType(typed) &&
        !_types.any((t) => t.toLowerCase() == typed);
  }

  /// The appliance being continued (from the widget, or chosen here).
  late RegisteredAppliance? _appliance = widget.appliance;

  /// Set once Register is pressed: the samples are being collected.
  RegistrationTracker? _tracker;
  RegistrationStep _step = RegistrationStep.plugIn;

  /// When the run being measured started (shown as "On for 35 s").
  DateTime? _measuringSince;
  String? _applianceId;
  String _applianceName = '';
  int _collected = 0;
  bool _complete = false, _busy = false;
  String? _error;
  Timer? _timer;

  /// The saved setting the current run repeats (RegistrationStep.alreadyDone).
  String? _repeatMode;

  /// A fan's number of speeds (1 to 4).
  int _speeds = 3;

  /// The run being watched (its outlet, and its measured power).
  OutletSession? _run;

  /// The power of each setting sampled so far ("Level 1" -> 45 W): this
  /// pop-up's samples, and an appliance being continued's saved settings.
  final _savedWatts = <String, double>{};

  /// A heating appliance's number of heat settings, as the user chose
  /// (null: its usual number).
  int? _heatCount;

  /// Heating appliance: its settings heat at the same power, so a setting
  /// matching one already saved is still saved (not "already saved").
  bool get _heatAppliance =>
      isHeatKind(_newAppliance ? _kind : _appliance!.kind);

  /// An "Other" appliance's own settings, after its first one.
  final _extraLevels = <String>[];

  /// The setting the next sample is for (null: the old 3-sample way).
  String? _level;

  /// "Take another sample" (after registration is done): the setting it is
  /// for, while it is being taken; null otherwise. [_extras]: how many extra
  /// samples were saved in this pop-up.
  String? _extraLevel;
  int _extras = 0;

  /// The extra sample is a NEW setting (added from the appliance's page):
  /// saved as a new setting, and "same as Level X" still applies.
  bool _newLevel = false;

  bool get _newAppliance => _appliance == null;
  int get _legacy => widget.settings.registrationSamples;

  /// What is being added, from the picture chosen or the words typed.
  ApplianceKind get _kind => kindForType(_type.text.trim());

  /// The settings to sample, in order: the type's ("Speed 1", "Speed 2"…),
  /// or, for one being finished, the ones it was registered with.
  List<String> get _levels => _newAppliance
      ? [
          ...(isHeatKind(_kind)
              ? heatLevelsFor(_kind, _heatCount ?? levelsFor(_kind).length)
              : levelsFor(_kind, speeds: _speeds)),
          ..._extraLevels,
        ]
      : [for (final m in _appliance!.levels) m.name];

  /// Samples in all: one for each setting (samples_per_level); a charger
  /// samples_per_charger, since its power changes with the battery.
  int get _required => _newAppliance
      ? _levels.length *
            (_isCharger(_kind)
                ? widget.settings.samplesPerCharger
                : widget.settings.samplesPerLevel)
      : _appliance!.samplesNeeded(_legacy);

  static bool _isCharger(ApplianceKind k) =>
      k.key == 'laptop_charger' || k.key == 'phone_charger';

  @override
  void initState() {
    super.initState();
    // From an appliance's page: straight to the steps.
    if (widget.addLevel != null || widget.extraLevel != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _startForAppliance();
      });
    }
    widget.service.types().then((t) {
      if (mounted) setState(() => _types = t);
    }, onError: (_) {});
  }

  @override
  void dispose() {
    _timer?.cancel();
    _type.dispose();
    _name.dispose();
    super.dispose();
  }

  void _start() {
    if (_newAppliance) {
      final noType = _type.text.trim().isEmpty;
      // "Other" typed as an aircon is refused too.
      final tooBig = unsupportedKinds.contains(kindForType(_type.text).key);
      setState(
        () => _typeError = noType
            ? 'Choose what you are adding.'
            : tooBig
            ? 'WisePlug cannot power this: it needs more than '
                  '$maxApplianceText.'
            : null,
      );
      final noAnswer = _askHeats && _heats == null;
      setState(() => _heatsError = noAnswer ? 'Choose Yes or No.' : null);
      if (!_form.currentState!.validate() || noType || tooBig) return;
      if (noAnswer) return;
    }
    setState(() {
      _applianceId = _appliance?.id;
      _applianceName = _appliance?.name ?? _name.text.trim();
      _collected = _appliance == null ? 0 : _appliance!.samplesDone(_legacy);
      _level = _newAppliance ? _levels.first : _appliance!.nextLevel;
      for (final m in _appliance?.modes ?? const <ApplianceMode>[]) {
        if (m.meanPowerW case final w?) _savedWatts[m.name] = w;
      }
      _tracker = RegistrationTracker(
        startedAt: DateTime.now().toUtc(),
        initialEventId: widget.fromSession?.eventId,
        applianceId: _appliance?.id,
      )..allowRepeat = _heatAppliance;
    });
    _poll();
    _timer = Timer.periodic(widget.pollEvery, (_) => _poll());
  }

  /// A new setting or one more sample for a registered appliance.
  void _startForAppliance() {
    _start();
    final tracker = _tracker;
    if (tracker == null) return;
    setState(() {
      _complete = true; // already registered: back to "All done" after
      _newLevel = widget.addLevel != null;
      _extraLevel = widget.addLevel ?? widget.extraLevel;
      // One more sample of a saved setting: the same again is wanted.
      tracker.allowRepeat = _newLevel ? _heatAppliance : true;
      _step = RegistrationStep.plugIn;
    });
  }

  Future<void> _poll() async {
    final tracker = _tracker;
    if (tracker == null || _busy || (_complete && _extraLevel == null)) {
      return;
    }
    _busy = true;
    try {
      // Both outlets: the newest run that started after Register (runs
      // already going on the other outlet belong to other appliances).
      final runs = await Future.wait([
        widget.service.latestSession('A'),
        widget.service.latestSession('B'),
      ]);
      final fresh = [
        for (final r in runs)
          if (r != null && tracker.isFresh(r)) r,
      ]..sort((a, b) => b.startedAt.compareTo(a.startedAt));
      final latest = fresh.isEmpty ? null : fresh.first;
      tracker.askFirst =
          _level != null && _extraLevel == null && !_heatAppliance;
      // Levels only a few watts apart (Level 1 50 W, Level 2 55 W): a run
      // that looks like a setting already saved is ASKED about ("Did you
      // switch to Level 2?") instead of refused. "Yes" saves it as the next
      // setting; "No" is the old "already done" (switch it, try again).
      // Asked once per run, only while registering settings in order.
      if (latest != null &&
          _level != null &&
          _extraLevel == null &&
          !_heatAppliance &&
          !_askedSwitch.containsKey(latest.eventId)) {
        final saved = tracker.looksRepeated(latest)
            // "Which appliance?" (several fans fit) has no setting of its
            // own: this appliance's setting among the choices, or else the
            // closest saved one by watts, or "a saved setting".
            ? (latest.modeName?.isNotEmpty == true ? latest.modeName : null) ??
                  latest.candidates
                      .where(
                        (c) =>
                            c.applianceId == tracker.applianceId &&
                            c.modeName.isNotEmpty,
                      )
                      .firstOrNull
                      ?.modeName ??
                  _sameAs(latest.measuredPowerW)?.$1 ??
                  'a saved setting'
            // As soon as its watts look like a saved setting (asked early,
            // so the user does not wait the minute for the question).
            : (latest.measured || latest.isOpen) &&
                  tracker.isFresh(latest) &&
                  !tracker._used.contains(latest.eventId)
            ? _sameAs(latest.measuredPowerW)?.$1
            : null;
        if (saved != null && saved != _level) {
          final yes = await _confirmSwitched(saved, latest.measuredPowerW);
          if (!mounted) return;
          _askedSwitch[latest.eventId] = yes == true;
          if (yes == true) tracker.switched(latest.eventId);
          if (yes != true) _declinedAs[latest.eventId] = saved;
        }
      }
      var step = tracker.next(latest);
      // "No, I'll switch it" (asked while measuring): "already saved" at
      // once, so the user switches setting without waiting the minute.
      final declined = _declinedAs[latest?.eventId];
      if (declined != null &&
          (step == RegistrationStep.measuring ||
              step == RegistrationStep.record)) {
        final run = latest!;
        if (!run.isOpen) tracker.skip(run.eventId);
        if (mounted) {
          setState(() {
            _run = latest;
            _step = RegistrationStep.alreadyDone;
            _repeatMode = declined;
            _measuringSince = null;
          });
        }
        return;
      }
      // About the same power as a setting already sampled: not saved (fans
      // and others): "use a different level". A heating appliance's levels
      // draw the same power, so it is only told, and still saved. (Saved
      // after all when the user said they switched setting, above.)
      final same = _sameAs(latest?.measuredPowerW);
      if (step == RegistrationStep.record &&
          same != null &&
          !_heatAppliance &&
          _askedSwitch[latest?.eventId] != true) {
        if (!latest!.isOpen) tracker.skip(latest.eventId);
        step = RegistrationStep.alreadyDone;
        if (mounted) {
          setState(() {
            _run = latest;
            _step = step;
            _repeatMode = same.$1;
            _measuringSince = null;
          });
        }
        return;
      }
      // The run matched a DIFFERENT registered appliance (e.g. your Fan):
      // asked which one it is before it is saved as a sample of this one.
      // (Not the run that opened the pop-up: the user already answered for
      // it.) Once the user has said "It's <this one>", the next samples that
      // look like the same appliance are saved without asking again.
      if (step == RegistrationStep.record &&
          latest != null &&
          latest.eventId != tracker.initialEventId &&
          !_askedOther.contains(latest.eventId)) {
        if (_otherMatch(latest) case final other? when !_lookalikesConfirmed) {
          _askedOther.add(latest.eventId);
          final save = await _confirmOther(other);
          if (!mounted) return;
          if (save == true) {
            _lookalikesConfirmed = true;
          } else {
            tracker.skip(latest.eventId);
            setState(() {
              _run = latest;
              _step = RegistrationStep.plugIn;
              _measuringSince = null;
              _error =
                  'Not saved: that was your $other. Turn it off, then plug '
                  'in ${_applianceName.isEmpty ? 'the new appliance' : _applianceName} '
                  'and turn it on.';
            });
            return;
          }
        }
      }
      if (step == RegistrationStep.record && latest != null) {
        await _record(tracker, latest);
      } else if (mounted) {
        setState(() {
          _run = latest;
          _step = step;
          _repeatMode = step == RegistrationStep.alreadyDone
              ? latest?.modeName
              : null;
          _measuringSince = step == RegistrationStep.measuring
              ? latest?.startedAt
              : null;
        });
      }
    } catch (_) {
      // Offline for a moment: the next poll tries again.
    } finally {
      _busy = false;
    }
  }

  /// Runs already asked about by [_confirmOther] (asked once each).
  final _askedOther = <String>{};

  /// The registered appliance(s) [run] matched, other than the one being
  /// registered ("Fan", "Fan or Charger"), or null.
  String? _otherMatch(OutletSession run) {
    final mine = _applianceId;
    if (run.applianceId != null && run.applianceId != mine) {
      return run.applianceName ?? 'another appliance';
    }
    if (run.status == RecognitionStatus.ambiguous &&
        run.candidates.isNotEmpty &&
        run.candidates.every((c) => c.applianceId != mine)) {
      return run.candidates.map((c) => c.name).join(' or ');
    }
    return null;
  }

  /// Runs asked "Did you switch to Level 2?" and the answer (true: switched,
  /// saved as the next setting).
  final _askedSwitch = <String, bool>{};

  /// Runs answered "No, I'll switch it", with the setting they looked like.
  final _declinedAs = <String, String>{};

  /// "This looks like Level 1 (about 50 W). Did you switch to Level 2?"
  /// True: save it as the next setting.
  Future<bool?> _confirmSwitched(String saved, double? watts) {
    final next = _level ?? 'the next setting';
    final about = watts == null ? '' : ' (about ${watts.round()} W)';
    return showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('Did you switch to $next?'),
        content: Text(
          'This looks like $saved$about. Some appliances use almost the same '
          'power at each setting.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: Text("No, I'll switch it"),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Yes, save it'),
          ),
        ],
      ),
    );
  }

  /// The user said a run that looked like another appliance is the one being
  /// registered: later lookalike samples are saved without asking again.
  bool _lookalikesConfirmed = false;

  /// "Which appliance is this? Its readings look like your Fan."
  /// [It's my Fan (don't save)] / [It's Desk lamp (save it)]. True: save.
  Future<bool?> _confirmOther(String other) {
    final mine = _applianceName.isEmpty ? 'the new appliance' : _applianceName;
    return showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Which appliance is this?'),
        content: Text('Its readings look like your $other.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: Text("It's my $other (don't save)"),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: Text("It's $mine (save it)"),
          ),
        ],
      ),
    );
  }

  Future<void> _record(RegistrationTracker tracker, OutletSession run) async {
    try {
      final first = _applianceId == null;
      final progress = await widget.service.registerSample(
        eventId: run.eventId,
        applianceId: _applianceId,
        typeName: first ? _type.text.trim() : null,
        name: first ? _name.text.trim() : null,
        // Its type's icon (lib/models/appliance_icons.dart).
        iconKey: first ? kindForType(_type.text.trim()).key : null,
        heats: first && _askHeats ? _heats : null,
        levels: first ? _levels : null,
        level: _extraLevel ?? _level,
        // A new setting is created by its first sample, not "extra".
        extra: _extraLevel != null && !_newLevel,
      );
      tracker.recorded(run.eventId);
      tracker.applianceId = progress.applianceId;
      if ((_extraLevel ?? _level, run.measuredPowerW) case (
        final l?,
        final w?,
      )) {
        _savedWatts.putIfAbsent(l, () => w);
      }
      if (!mounted) return;
      if (_extraLevel != null) {
        // One more sample saved: back to the "All done" screen.
        tracker.allowRepeat = _heatAppliance;
        _timer?.cancel();
        setState(() {
          _extraLevel = null;
          _newLevel = false;
          _extras++;
          _step = RegistrationStep.switchOff;
          _error = null;
        });
        return;
      }
      setState(() {
        _applianceId = progress.applianceId;
        _applianceName = progress.applianceName;
        _collected = progress.samplesCollected;
        _complete = progress.complete;
        _level = progress.nextLevel;
        _step = RegistrationStep.switchOff;
        _error = null;
      });
      if (_complete) _timer?.cancel();
    } catch (error) {
      tracker.skip(run.eventId);
      if (mounted) {
        setState(() => _error = '$error'.replaceFirst('Bad state: ', ''));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final outlet = widget.fromSession == null
        ? ''
        : ' on Outlet ${widget.fromSession!.outletName}';
    final title = _newAppliance
        ? 'Something new$outlet'
        : widget.addLevel != null || widget.extraLevel != null
        ? 'Add to ${_appliance!.name}'
        : 'Finish adding ${_appliance!.name}';
    return Dialog(
      insetPadding: const EdgeInsets.all(20),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        // The form scrolls; Not now / Register stay in view at the bottom.
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(22, 22, 22, 8),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        // A new load: a question mark; continuing: what it is.
                        ApplianceIcon(
                          _newAppliance ? unknownKind : _appliance!.kind,
                          size: 24,
                          label: title,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            title,
                            style: const TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    ...(_tracker == null ? _formFields() : _progress()),
                  ],
                ),
              ),
            ),
            if (_tracker == null)
              Padding(
                padding: const EdgeInsets.fromLTRB(22, 8, 22, 18),
                child: _formActions(),
              ),
          ],
        ),
      ),
    );
  }

  List<Widget> _formFields() => [
    if (_newAppliance) ...[
      const Text('Tell WisePlug what it is, so it knows it next time.'),
      // The new load may be an appliance whose registration was left unfinished.
      for (final a in widget.unfinished)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: OutlinedButton(
            onPressed: () => setState(() => _appliance = a),
            child: Text(
              'It is ${a.name}: continue '
              '(${a.samplesDone(_legacy)} of ${a.samplesNeeded(_legacy)} done)',
            ),
          ),
        ),
      const SizedBox(height: 16),
      Form(
        key: _form,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'What are you adding?',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 4),
            // The hardware's limit, before the user picks.
            Text(
              'Up to $maxApplianceText: check the label on the appliance.',
              style: TextStyle(fontSize: 16, color: context.muted),
            ),
            const SizedBox(height: 10),
            // Every standard appliance, then the user's own types, then
            // Other: cards of one size, in even columns.
            _typeGrid([
              for (final k in applianceKinds)
                if (canAdd(k)) _typeTile(k.label, k),
              for (final t in _types)
                if (isOwnType(t)) _typeTile(t, kindForType(t)),
              _typeTile(otherKind.label, otherKind, other: true),
            ]),
            if (_typeError != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  _typeError!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            if (_otherType) ...[
              const SizedBox(height: 12),
              TextFormField(
                controller: _type,
                autofocus: true,
                // "Does it heat?" depends on what is typed.
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(
                  labelText: 'What is it?',
                  hintText: 'e.g. Electric grill',
                  border: OutlineInputBorder(),
                ),
                validator: (v) => (v ?? '').trim().isEmpty
                    ? 'Write what it is, e.g. Electric grill'
                    : null,
              ),
              if (_askHeats) ..._heatsQuestion(),
            ],
            const SizedBox(height: 14),
            TextFormField(
              // Keeps the keyboard when "Does it heat?" comes or goes above it.
              key: const ValueKey('name'),
              controller: _name,
              decoration: const InputDecoration(
                labelText: 'Name',
                hintText: 'e.g. Bedroom fan',
                border: OutlineInputBorder(),
              ),
              validator: (v) => (v ?? '').trim().isEmpty
                  ? 'Give it a name you will recognise'
                  : null,
            ),
            ..._levelsSection(),
          ],
        ),
      ),
    ] else
      Text(
        'Turn ${_appliance!.name} on and off '
        '${_required - _appliance!.samplesDone(_legacy)} more '
        '${_required - _appliance!.samplesDone(_legacy) == 1 ? 'time' : 'times'}, '
        'so WisePlug knows it.',
      ),
    const SizedBox(height: 14),
    ..._howItWorks(),
  ];

  /// "Does it heat?": Yes or No, under the name of a new type.
  List<Widget> _heatsQuestion() => [
    const SizedBox(height: 12),
    const Text(
      'Does it heat?',
      style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
    ),
    const SizedBox(height: 8),
    SegmentedButton<bool>(
      emptySelectionAllowed: true,
      segments: const [
        ButtonSegment(value: true, label: Text('Yes')),
        ButtonSegment(value: false, label: Text('No')),
      ],
      selected: {?_heats},
      onSelectionChanged: (s) => setState(() {
        _heats = s.firstOrNull;
        _heatsError = null;
      }),
    ),
    if (_heatsError != null)
      Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Text(
          _heatsError!,
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
      ),
    const SizedBox(height: 6),
    Text(
      'Heating appliances, like a grill or a toaster, get a shorter safe '
      'time. Not sure? Choose Yes.',
      style: TextStyle(fontSize: 16, color: context.muted),
    ),
  ];

  /// The whole job in three short steps, the same for everyone.
  List<Widget> _howItWorks() {
    Widget step(int n, IconData icon, String text) => Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: [
          CircleAvatar(
            radius: 16,
            backgroundColor: Theme.of(context).colorScheme.primary,
            foregroundColor: Colors.white,
            child: Text(
              '$n',
              style: const TextStyle(fontWeight: FontWeight.w800),
            ),
          ),
          const SizedBox(width: 10),
          Icon(icon, size: 28, color: Theme.of(context).colorScheme.primary),
          const SizedBox(width: 10),
          Expanded(child: Text(text, style: const TextStyle(fontSize: 16))),
        ],
      ),
    );
    return [
      const Text(
        'How it works:',
        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
      ),
      step(1, Icons.power, 'Turn it on.'),
      step(
        2,
        Icons.timer_outlined,
        'Leave it on for about 1 minute. Don\'t touch the buttons.',
      ),
      step(3, Icons.power_off, 'Turn it off.'),
      const SizedBox(height: 10),
      Text(
        _required == 1
            ? 'Do this 1 time.'
            : _levels.length > 1
            ? _levels.every(_isSpeed)
                  ? 'Do this $_required times, a different speed each time '
                        '(any order).'
                  : 'Do this $_required times, one time for each setting:'
            : 'Do this $_required times.',
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
      ),
      if (_levels.length > 1 && !_levels.every(_isSpeed)) ...[
        const SizedBox(height: 4),
        Text(_levels.join('  →  '), style: const TextStyle(fontSize: 16)),
      ],
      const SizedBox(height: 4),
      Text(
        'Outlet A or B, both work.',
        style: TextStyle(color: context.muted, fontSize: 16),
      ),
      const SizedBox(height: 6),
      Text(
        'Until then, WisePlug turns it off after '
        '${widget.settings.defaultCutoffMinutes} minutes to keep you safe.',
        style: TextStyle(color: context.muted, fontSize: 16),
      ),
    ];
  }

  // Side by side when they fit, stacked on a narrow phone.
  Widget _formActions() => OverflowBar(
    alignment: MainAxisAlignment.end,
    overflowAlignment: OverflowBarAlignment.end,
    spacing: 8,
    children: [
      TextButton(
        onPressed: () => Navigator.pop(context, false),
        child: const Text('Not now'),
      ),
      FilledButton(
        onPressed: _start,
        child: Text(_newAppliance ? 'Register' : 'Continue'),
      ),
    ],
  );

  /// One choice of the "What are you adding?" grid: its icon (48 dp) with
  /// its name under it.
  Widget _typeTile(String label, ApplianceKind kind, {bool other = false}) {
    final selected = other
        ? _otherType
        : !_otherType && _type.text.trim().toLowerCase() == label.toLowerCase();
    final scheme = Theme.of(context).colorScheme;
    // Its usual power, so the user can compare it with the limit.
    final watts = other ? null : wattRangeText(kind.key);
    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => setState(() {
          _typeError = null;
          _otherType = other;
          _type.text = other ? '' : label;
        }),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: selected
                  ? scheme.primary
                  : Colors.grey.withValues(alpha: .35),
              width: selected ? 2.5 : 1,
            ),
          ),
          // The same room on every card: two lines for the name, one for
          // the power, so all cards line up.
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              ApplianceIcon(kind, size: 48, label: label),
              const SizedBox(height: 6),
              SizedBox(
                height: _lines(context, 16, 2),
                child: Center(
                  child: Text(
                    label,
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 16,
                      height: 1.2,
                      fontWeight: selected ? FontWeight.w800 : FontWeight.w500,
                    ),
                  ),
                ),
              ),
              SizedBox(
                height: _lines(context, 14, 1),
                child: Text(
                  watts ?? (other ? 'Write its name' : ''),
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    height: 1.2,
                    color: context.muted,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Height of [count] lines of [size] text at the phone's text size.
  static double _lines(BuildContext context, double size, int count) =>
      MediaQuery.textScalerOf(context).scale(size) * 1.2 * count + 2;

  /// The cards in even columns (2 on a phone, 3 on a wider screen), every
  /// card the same width, and each row as tall as its tallest card.
  Widget _typeGrid(List<Widget> cards) => LayoutBuilder(
    builder: (context, box) {
      // 2 on a phone (room for "1,000–1,500 W"), 3 on a wider screen.
      final columns = box.maxWidth >= 420 ? 3 : 2;
      return Column(
        children: [
          for (var i = 0; i < cards.length; i += columns)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var j = i; j < i + columns; j++) ...[
                      if (j > i) const SizedBox(width: 8),
                      Expanded(
                        child: j < cards.length
                            ? cards[j]
                            : const SizedBox.shrink(),
                      ),
                    ],
                  ],
                ),
              ),
            ),
        ],
      );
    },
  );

  /// A fan's speeds are saved as "Level 1", "Level 2"…, but users may not
  /// know which button is which: they do them in any order, a different
  /// speed each time (the samples all belong to the same fan).
  /// A heating appliance's "Level 2" is a heat setting, done in order ("Set
  /// it to Level 2"), not a fan speed.
  bool _isSpeed(String? level) =>
      !_heatAppliance && (level?.startsWith('Level ') ?? false);

  /// What to do for sample [sample] at [level]. A charger draws more on a
  /// low battery and less when nearly full, so each of its samples asks for
  /// a different battery level and WisePlug learns all its speeds.
  String _levelHint(String? level, int sample) => switch (level) {
    null || 'Normal' => '',
    _ when _isSpeed(level) =>
      sample == 1 ? 'Use any speed. ' : 'Use a speed you have NOT done yet. ',
    // One sample (samples_per_charger = 1): just charge with it.
    'Charging' when widget.settings.samplesPerCharger <= 1 =>
      'Charge a laptop or phone with it. ',
    'Charging' => switch (sample) {
      1 => 'Charge a phone or laptop whose battery is LOW (under 30%). ',
      2 => 'Charge it when the battery is about HALF full (40–60%). ',
      3 => 'Charge it when the battery is NEARLY FULL (over 80%). ',
      _ => 'Charge a phone or laptop with it (any battery level). ',
    },
    'Heating' => 'Set the dial to any setting and let it heat up. ',
    _ => 'Set it to $level. ',
  };

  /// The settings WisePlug will take a sample of: a fan's number of speeds
  /// can be chosen, and an "Other" appliance can get more settings.
  List<Widget> _levelsSection() {
    if (_type.text.trim().isEmpty && !_otherType) return const [];
    final kind = _kind;
    final fan = kind.key == 'fan';
    final charger = kind.key == 'laptop_charger' || kind.key == 'phone_charger';
    final canAddMore = kind == otherKind && _levels.length < maxLevels;
    return [
      const SizedBox(height: 16),
      Text(
        fan ? 'How many speeds does your fan have?' : 'Its settings:',
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
      ),
      const SizedBox(height: 8),
      if (fan)
        Wrap(
          spacing: 8,
          children: [
            for (var n = 1; n <= 4; n++)
              ChoiceChip(
                label: Text('$n'),
                selected: _speeds == n,
                onSelected: (_) => setState(() => _speeds = n),
              ),
          ],
        ),
      if (fan)
        Padding(
          padding: const EdgeInsets.only(top: 6, bottom: 8),
          child: Text(
            'Count its speed buttons. You will turn it on once at each '
            'speed, in any order.',
            style: TextStyle(color: context.muted, fontSize: 16),
          ),
        ),
      // A heating appliance: the user chooses how many heat settings.
      if (isHeatKind(kind)) ...[
        Text(
          'How many heat settings does it have?',
          style: TextStyle(fontSize: 16, color: context.muted),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          children: [
            for (var n = 1; n <= maxHeatLevels; n++)
              ChoiceChip(
                label: Text('$n'),
                selected: (_heatCount ?? levelsFor(kind).length) == n,
                onSelected: (_) => setState(() => _heatCount = n),
              ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.only(top: 6, bottom: 8),
          child: Text(
            'Count the settings on its dial or buttons. You will turn it on '
            'once at each setting. WisePlug will know the appliance; it may '
            'not tell its settings apart, since they heat at the same power.',
            style: TextStyle(color: context.muted, fontSize: 16),
          ),
        ),
      ],
      // A fan's speeds are just counted above (no "Level 1/2/3" to match).
      if (!fan)
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final l in _levels)
              Chip(
                label: Text(l),
                onDeleted: _extraLevels.contains(l)
                    ? () => setState(() => _extraLevels.remove(l))
                    : null,
              ),
          ],
        ),
      if (charger && widget.settings.samplesPerCharger > 1)
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(
            'A charger uses more power when the battery is low and less when '
            'it is nearly full, so WisePlug takes '
            '${widget.settings.samplesPerCharger} samples: one with the '
            'battery low, one about half full, and one nearly full.',
            style: TextStyle(color: context.muted, fontSize: 16),
          ),
        ),
      if (canAddMore)
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: _addLevel,
            icon: const Icon(Icons.add),
            label: const Text('Add another setting'),
          ),
        ),
    ];
  }

  /// "Other": the user names one more setting (e.g. High).
  Future<void> _addLevel() async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => const _AddLevelDialog(),
    );
    if (name == null || name.isEmpty || !mounted) return;
    if (_levels.any((l) => l.toLowerCase() == name.toLowerCase())) return;
    setState(() => _extraLevels.add(name));
  }

  /// After a step, what the next one is: "Then turn it on at a different
  /// speed." / "Then turn it on again: set it to Keep warm."
  String _nextHint(String? next, int sample) => switch (next) {
    null => '',
    _ when _isSpeed(next) => 'Then turn it on at a DIFFERENT speed. ',
    'Normal' || 'Heating' => 'Then turn it on again. ',
    'Charging' => 'Then charge again: ${_levelHint(next, sample)}',
    _ => 'Then turn it on again and set it to $next. ',
  };

  /// "Take another sample" of [level]: watch for the next run again.
  void _takeExtra(String level) {
    final tracker = _tracker;
    if (tracker == null) return;
    tracker.allowRepeat = true;
    setState(() {
      _extraLevel = level;
      _step = RegistrationStep.plugIn;
      _error = null;
    });
    _timer?.cancel();
    _poll();
    _timer = Timer.periodic(widget.pollEvery, (_) => _poll());
  }

  void _stopExtra() {
    _tracker?.allowRepeat = _heatAppliance;
    _timer?.cancel();
    setState(() {
      _extraLevel = null;
      _error = null;
    });
  }

  /// The settings an extra sample can be for: the appliance's settings.
  List<String> get _sampleLevels {
    final l = _levels;
    return l.isEmpty ? const ['Normal'] : l;
  }

  /// "Take another sample" while it is being taken: what to do now.
  (IconData, String) _extraStep(String name) {
    final level = _extraLevel!;
    return switch (_step) {
      RegistrationStep.restart => (
        Icons.restart_alt,
        '${_cap(name)} is already on. Turn it off, count to 5, then turn it '
            'on again at $level.',
      ),
      RegistrationStep.measuring => (
        Icons.hourglass_top,
        'Please wait about 1 minute. Leave it on at $level and don\'t touch '
            'its buttons. WisePlug is taking one more sample.',
      ),
      RegistrationStep.record => (
        Icons.save_outlined,
        'Saving… please wait a few seconds.',
      ),
      RegistrationStep.tooShort => (
        Icons.timer_off_outlined,
        'That was too short. Turn it on again at $level and leave it on for '
            'about 1 minute.',
      ),
      _ => (
        Icons.power,
        _newLevel
            ? 'New setting $level: turn $name off, wait 5 seconds, then '
                  'turn it on at $level and leave it on for about 1 minute.'
            : 'One more sample of $level: turn $name off, wait 5 seconds, then '
                  'turn it on at $level and leave it on for about 1 minute.',
      ),
    };
  }

  /// A setting already sampled whose power this run's is about the same as
  /// (within recognition_config.floor_power_pct): ("Level 1", 45.0). Not
  /// while taking an extra sample (the same setting again is wanted).
  (String, double)? _sameAs(double? watts) {
    // A new setting (from the appliance's page) is checked like any other.
    if (watts == null || (_extraLevel != null && !_newLevel)) return null;
    for (final e in _savedWatts.entries) {
      if (e.key == (_newLevel ? _extraLevel : _level)) continue;
      if ((watts - e.value).abs() <= e.value * widget.settings.floorPowerPct) {
        return (e.key, e.value);
      }
    }
    return null;
  }

  /// The live watts of the outlet being measured, if the plug sends them.
  double? _liveWatts() {
    final run = _run, live = widget.livePowerW;
    return run == null || live == null ? null : live(run.outletName);
  }

  /// " (about 33 W)": the power of the saved setting this run repeated, when
  /// the app has it (an appliance being continued); else nothing.
  String _repeatWatts() {
    final mode = _repeatMode;
    final w = mode == null
        ? null
        : _appliance?.modes
                  .where((m) => m.name == mode)
                  .firstOrNull
                  ?.meanPowerW ??
              _savedWatts[mode];
    return w == null ? '' : ' (about ${w.round()} W)';
  }

  /// "the fan" -> "The fan", at the start of a sentence.
  static String _cap(String s) =>
      s.isEmpty ? s : s[0].toUpperCase() + s.substring(1);

  List<Widget> _progress() {
    final name = _applianceName.isEmpty ? 'the appliance' : _applianceName;
    final sample = (_collected + 1).clamp(1, _required);
    final (icon, text) = _complete && _extraLevel != null
        ? _extraStep(name)
        : _complete
        ? (
            Icons.check_circle,
            'All done! WisePlug knows $name now.'
                '${_extras > 0 ? ' Extra samples saved: $_extras.' : ''}',
          )
        : switch (_step) {
            RegistrationStep.plugIn => (
              Icons.power,
              'Step $sample of $_required: Turn $name on. '
                  '${_levelHint(_level, sample)}',
            ),
            RegistrationStep.restart => (
              Icons.restart_alt,
              '${_cap(name)} is already on. Turn it off, count to 5, then turn '
                  'it on again${_isSpeed(_level) ? ' at a speed you have NOT done yet' : ''}.',
            ),
            RegistrationStep.measuring => (
              Icons.hourglass_top,
              'Please wait about 1 minute. Leave it on and don\'t touch its '
                  'buttons. WisePlug is learning it (step $sample of '
                  '$_required).',
            ),
            RegistrationStep.record => (
              Icons.save_outlined,
              'Saving… please wait a few seconds.',
            ),
            RegistrationStep.switchOff => (
              Icons.power_off,
              'Step $_collected of $_required done! Now turn $name off and '
                  'wait 5 seconds. ${_nextHint(_level, _collected + 1)}'
                  'You will wait about 1 minute again.',
            ),
            RegistrationStep.alreadyDone => (
              Icons.replay,
              'That ${_isSpeed(_level) ? 'speed' : 'setting'} is already '
                  'saved${_repeatWatts()}. It will not be saved again. Turn '
                  '$name off, wait 5 seconds, then turn it on at a DIFFERENT '
                  '${_isSpeed(_level) ? 'speed' : 'setting'}.',
            ),
            RegistrationStep.tooShort => (
              Icons.timer_off_outlined,
              'That was too short. Turn it on again and leave it on for '
                  'about 1 minute.',
            ),
          };
    return [
      Row(
        children: [
          for (var i = 0; i < _required; i++)
            Expanded(
              child: Container(
                height: 8,
                margin: const EdgeInsets.symmetric(horizontal: 3),
                decoration: BoxDecoration(
                  color: i < _collected
                      ? Theme.of(context).colorScheme.primary
                      : Colors.grey.withValues(alpha: .25),
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
            ),
        ],
      ),
      const SizedBox(height: 8),
      Text(
        '$_collected of $_required done',
        textAlign: TextAlign.center,
        style: TextStyle(color: context.muted),
      ),
      const SizedBox(height: 24),
      Icon(icon, size: 48, color: Theme.of(context).colorScheme.primary),
      const SizedBox(height: 12),
      Text(
        text,
        textAlign: TextAlign.center,
        style: const TextStyle(fontSize: 16),
      ),
      // While the appliance is on but not being measured (e.g. "already
      // saved", "turn it off"): its live watts too, so the user sees which
      // setting the plug is reading.
      if ((!_complete || _extraLevel != null) &&
          _step != RegistrationStep.measuring &&
          _run?.isOpen == true)
        if (_liveWatts() case final w?) ...[
          const SizedBox(height: 14),
          Text(
            'Now: ${w.toStringAsFixed(1)} W',
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
          ),
        ],
      if ((!_complete || _extraLevel != null) &&
          _step == RegistrationStep.measuring) ...[
        // What the plug measures right now, so the user sees it working.
        if (_liveWatts() case final w?) ...[
          const SizedBox(height: 14),
          Text(
            'Measuring: ${w.toStringAsFixed(1)} W',
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
          ),
          Text(
            'Please wait. Leave it on and don\'t touch it.',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 16, color: context.muted),
          ),
        ],
        if (_sameAs(_run?.measuredPowerW) case (final level, final w)) ...[
          const SizedBox(height: 10),
          Text(
            _heatAppliance
                ? 'This looks the same as $level (about ${w.round()} W). '
                      'Heating appliances use the same power at every level, '
                      'so that is normal: keep it on.'
                : 'This looks like $level (about ${w.round()} W). If you '
                      'are on ${_level ?? 'the next setting'}, keep it on: '
                      'WisePlug will ask you.',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: _heatAppliance
                  ? context.muted
                  : context.readable(Colors.orange),
            ),
          ),
        ],
        const SizedBox(height: 16),
        const LinearProgressIndicator(),
        if (_measuringSince case final since?) ...[
          const SizedBox(height: 8),
          Builder(
            builder: (context) {
              final s = DateTime.now()
                  .difference(since)
                  .inSeconds
                  .clamp(0, 9999);
              return Text(
                // Over 2 minutes: the measurement is not getting through.
                s > 120
                    ? 'On for ${s ~/ 60} min ${s % 60} s. This is taking '
                          'longer than usual: check that the WisePlug is '
                          'online.'
                    : 'On for $s s of about 60 s',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 16, color: context.muted),
              );
            },
          ),
        ],
      ],
      if (_error != null) ...[
        const SizedBox(height: 12),
        Text(
          _error!,
          textAlign: TextAlign.center,
          style: TextStyle(color: context.readable(Colors.red)),
        ),
      ],
      const SizedBox(height: 20),
      if (_complete && _extraLevel != null)
        TextButton(
          onPressed: _stopExtra,
          child: const Text('Cancel this extra sample'),
        )
      else if (_complete) ...[
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Done'),
        ),
        // More samples make recognition more accurate: as many as the user
        // wants, of any setting.
        const SizedBox(height: 16),
        Text(
          'More samples help WisePlug recognize it better.',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 16, color: context.muted),
        ),
        const SizedBox(height: 8),
        for (final l in _sampleLevels)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: OutlinedButton.icon(
              onPressed: () => _takeExtra(l),
              icon: const Icon(Icons.add),
              label: Text(
                _sampleLevels.length == 1
                    ? 'Take another sample'
                    : 'Take another sample: $l',
              ),
            ),
          ),
      ] else
        TextButton(
          onPressed: () => Navigator.pop(context, _collected > 0),
          child: Text(_collected > 0 ? 'Finish later' : 'Cancel'),
        ),
      if (!_complete && _collected > 0)
        Text(
          'You can finish later. Just turn it on again and WisePlug will ask '
          'you. WisePlug knows it only after all $_required.',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 16, color: context.muted),
        ),
    ];
  }
}

/// Asks for the name of one more setting. It owns its text field, so the
/// field lives until the dialog has finished closing.
class _AddLevelDialog extends StatefulWidget {
  const _AddLevelDialog();
  @override
  State<_AddLevelDialog> createState() => _AddLevelDialogState();
}

class _AddLevelDialogState extends State<_AddLevelDialog> {
  final _text = TextEditingController();

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('Another setting'),
    content: TextField(
      controller: _text,
      autofocus: true,
      maxLength: 40,
      decoration: const InputDecoration(
        labelText: 'Its name',
        hintText: 'e.g. High',
        border: OutlineInputBorder(),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, _text.text.trim()),
        child: const Text('Add'),
      ),
    ],
  );
}
