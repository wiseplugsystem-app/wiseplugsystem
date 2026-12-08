import 'package:flutter/material.dart';

import '../models/appliance_icons.dart';
import '../models/recognition.dart';
import '../services/recognition_service.dart';
import '../theme.dart';

/// "Appliance types": the types the user added ("Router"), to add one or
/// remove one no appliance uses. The standard types always stay. Closes with
/// the name of the type added last, if any.
class ApplianceTypesScreen extends StatefulWidget {
  final RecognitionService service;
  final RecognitionSettings settings;
  const ApplianceTypesScreen({
    super.key,
    required this.service,
    this.settings = const RecognitionSettings(),
  });
  @override
  State<ApplianceTypesScreen> createState() => _ApplianceTypesScreenState();
}

class _ApplianceTypesScreenState extends State<ApplianceTypesScreen> {
  /// Null while loading.
  List<ApplianceType>? _types;
  String? _error, _added;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final all = await widget.service.typeDetails();
      if (!mounted) return;
      setState(() {
        _types = [
          for (final t in all)
            if (isOwnType(t.name)) t,
        ];
        _error = null;
      });
    } catch (_) {
      if (!mounted) return;
      setState(
        () => _error = 'Could not load your types. Check your internet.',
      );
    }
  }

  /// Runs one change, says how it went, and reads the list again.
  Future<bool> _change(Future<void> Function() action, String done) async {
    setState(() => _busy = true);
    var ok = false;
    String message;
    try {
      await action();
      ok = true;
      message = done;
    } on StateError catch (e) {
      message = e.message;
    } catch (_) {
      message = 'That did not work. Check your internet and try again.';
    }
    if (!mounted) return ok;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
    await _load();
    if (mounted) setState(() => _busy = false);
    return ok;
  }

  Future<void> _add() async {
    final type = await showDialog<(String, bool)>(
      context: context,
      builder: (_) => _AddTypeDialog(
        taken: {
          for (final t in _types ?? const <ApplianceType>[])
            t.name.toLowerCase(),
        },
      ),
    );
    if (type == null || !mounted) return;
    final (name, heats) = type;
    final ok = await _change(
      () => widget.service.addType(
        name,
        heats: heats,
        iconKey: kindForType(name).key,
      ),
      '$name added.',
    );
    if (ok) _added = name;
  }

  Future<void> _remove(ApplianceType t) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('Remove ${t.name}?'),
        content: const Text(
          'It will no longer be in the list when you add an appliance. You '
          'can add it again later.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    final ok = await _change(
      () => widget.service.removeType(t.id),
      '${t.name} removed.',
    );
    if (ok && _added == t.name) _added = null;
  }

  static String _time(int seconds) {
    final m = seconds ~/ 60;
    if (m < 60 || m % 60 != 0) return '$m minutes';
    return m == 60 ? '1 hour' : '${m ~/ 60} hours';
  }

  String _about(ApplianceType t) => [
    'Safe time at first: ${_time(t.learningSeconds(widget.settings))}',
    if (t.usedBy.isNotEmpty) 'Used by ${t.usedBy.join(', ')}',
  ].join('\n');

  @override
  Widget build(BuildContext context) {
    final types = _types;
    final muted = TextStyle(fontSize: 16, color: context.muted);
    return PopScope<String>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) Navigator.of(context).pop(_added);
      },
      child: Scaffold(
        appBar: AppBar(title: const Text('Appliance types')),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              FilledButton.icon(
                onPressed: _busy || types == null ? null : _add,
                icon: const Icon(Icons.add),
                label: const Text('Add a type'),
              ),
              const SizedBox(height: 20),
              const Text(
                'Types you added',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 8),
              if (_error != null) ...[
                Text(_error!, style: muted),
                TextButton(onPressed: _load, child: const Text('Try again')),
              ] else if (types == null)
                const Center(child: CircularProgressIndicator())
              else if (types.isEmpty)
                Text('None yet.', style: muted),
              for (final t in types ?? const <ApplianceType>[])
                Card(
                  child: ListTile(
                    leading: ApplianceIcon(t.kind, label: t.name),
                    title: Text(t.name),
                    subtitle: Text(_about(t)),
                    trailing: IconButton(
                      tooltip: t.usedBy.isEmpty
                          ? 'Remove ${t.name}'
                          : 'In use: cannot be removed',
                      icon: const Icon(Icons.delete_outline),
                      onPressed: _busy || t.usedBy.isNotEmpty
                          ? null
                          : () => _remove(t),
                    ),
                  ),
                ),
              const SizedBox(height: 12),
              Text(
                'A type that is in use cannot be removed. Change or delete '
                'its appliance first.',
                style: muted,
              ),
              const SizedBox(height: 20),
              const Text(
                'Always in the list',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 8),
              Text(
                [
                  for (final k in applianceKinds)
                    if (canAdd(k)) k.label,
                ].join(', '),
                style: muted,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The new type's name and "Does it heat?"; returns both. Owns its text
/// controller, so it is disposed after the closing animation.
class _AddTypeDialog extends StatefulWidget {
  final Set<String> taken;
  const _AddTypeDialog({required this.taken});
  @override
  State<_AddTypeDialog> createState() => _AddTypeDialogState();
}

class _AddTypeDialogState extends State<_AddTypeDialog> {
  final _name = TextEditingController();
  bool? _heats;
  String? _nameError, _heatsError;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _save() {
    final name = _name.text.trim();
    final lower = name.toLowerCase();
    setState(() {
      _nameError = name.isEmpty
          ? 'Write what it is, e.g. Router'
          : unsupportedKinds.contains(kindForType(name).key)
          ? 'WisePlug cannot power this: it needs more than $maxApplianceText.'
          : widget.taken.contains(lower) ||
                lower == otherKind.label.toLowerCase() ||
                !isOwnType(name)
          ? 'This is already in the list.'
          : null;
      _heatsError = _heats == null ? 'Choose Yes or No.' : null;
    });
    if (_nameError != null || _heatsError != null) return;
    Navigator.pop(context, (name, _heats!));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('Add a type'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _name,
          autofocus: true,
          maxLength: 40,
          decoration: InputDecoration(
            labelText: 'What is it?',
            hintText: 'e.g. Router',
            errorText: _nameError,
            errorMaxLines: 3,
            border: const OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 8),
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
        const SizedBox(height: 10),
        Text(
          'Heating appliances, like a grill or a toaster, get a shorter safe '
          'time. Not sure? Choose Yes.',
          style: TextStyle(fontSize: 16, color: context.muted),
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(onPressed: _save, child: const Text('Add')),
    ],
  );
}
