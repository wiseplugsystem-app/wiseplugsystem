import 'package:flutter/material.dart';

import '../models/appliance_icons.dart';
import '../models/recognition.dart';
import '../services/recognition_service.dart';
import '../theme.dart';

/// "Appliance types": the types the user added ("Router"), to remove one no
/// appliance uses. The standard types always stay. A type is added by
/// registering an appliance under "Other".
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
  String? _error;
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
  Future<void> _change(Future<void> Function() action, String done) async {
    setState(() => _busy = true);
    String message;
    try {
      await action();
      message = done;
    } on StateError catch (e) {
      message = e.message;
    } catch (_) {
      message = 'That did not work. Check your internet and try again.';
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
    await _load();
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _remove(ApplianceType t) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('Remove ${t.name}?'),
        content: const Text(
          'It will no longer be in the list when you add an appliance. You '
          'can add it again later, under "Other".',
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
    await _change(() => widget.service.removeType(t.id), '${t.name} removed.');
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
    return Scaffold(
      appBar: AppBar(title: const Text('Appliance types')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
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
              'To add a type, choose "Other" when you register an '
              'appliance.\n\n'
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
    );
  }
}
