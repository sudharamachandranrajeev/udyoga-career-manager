import 'package:brahma_core/brahma_core.dart' show SectionCard, today;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/providers.dart';
import '../domain/job_alert_import.dart';
import '../domain/board_links.dart';

const _key = 'udyoga.jobAlerts.paste';
final jobImportEnabledProvider = FutureProvider<bool>(
  (ref) async => await ref.watch(sessionProvider).db.localSetting(_key) != 'off',
);

class JobAlertImportSetting extends ConsumerWidget {
  const JobAlertImportSetting({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final on = ref.watch(jobImportEnabledProvider).value;
    return SectionCard(
      title: 'Job imports',
      child: SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Import job alerts and open search results'),
        subtitle: const Text(
          'Review links from pasted emails or pages you open. Nothing is added until you select it.',
        ),
        value: on ?? false,
        onChanged: on == null
            ? null
            : (value) async {
                try {
                  await ref.read(sessionProvider).db.setLocalSetting(_key, value ? 'on' : 'off');
                  if (context.mounted) ref.invalidate(jobImportEnabledProvider);
                } catch (_) {
                  if (context.mounted) {
                    ScaffoldMessenger.of(context)
                        .showSnackBar(const SnackBar(content: Text('Could not save. Try again.')));
                  }
                }
              },
      ),
    );
  }
}

class JobAlertImportButton extends ConsumerWidget {
  const JobAlertImportButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (ref.watch(jobImportEnabledProvider).value != true) return const SizedBox.shrink();
    return TextButton.icon(
      icon: const Icon(Icons.mark_email_unread_outlined),
      label: const Text('Import job alert'),
      onPressed: () =>
          Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const JobAlertImportPage())),
    );
  }
}

class JobAlertImportPage extends ConsumerStatefulWidget {
  const JobAlertImportPage({super.key, this.board});
  final BoardPreview? board;

  @override
  ConsumerState<JobAlertImportPage> createState() => _JobAlertImportPageState();
}

class _JobAlertImportPageState extends ConsumerState<JobAlertImportPage> {
  final _text = TextEditingController();
  final _selected = <int>{};
  List<AlertVacancy> _jobs = [];
  String _status = '';
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    final preview = widget.board;
    if (preview != null) {
      _jobs = List.of(preview.jobs);
      _status =
          '${_jobs.length} direct job links on this page. ${preview.limited ? "Only part of the page was checked. " : ""}Check the titles and select jobs to add.';
    }
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _reset({bool clear = false}) {
    if (clear) _text.clear();
    _jobs = [];
    _status = '';
    _selected.clear();
  }

  void _preview() {
    setState(() {
      _reset();
      try {
        final result = previewJobAlert(_text.text);
        _jobs = result.jobs;
        _status = _jobs.isEmpty
            ? 'No supported direct job links found. Paste the advert link itself or use Add job.'
            : '${_jobs.length} found. ${result.ignored} duplicate or unsupported links skipped. '
                  'Check the titles and select the jobs you want to add.';
      } on FormatException catch (e) {
        _status = e.message;
      }
    });
  }

  Future<void> _save() async {
    final jobs = [for (final i in _selected) _jobs[i]];
    setState(() {
      _busy = true;
      _status = 'Adding selected jobs…';
    });
    try {
      final count = await ref.mutate((s) => s.book.importJobAlert(jobs, day: today()));
      if (!mounted) return;
      _reset(clear: true);
      _status = 'Added $count to Jobs. ${jobs.length - count} already known or excluded.';
    } on FormatException catch (e) {
      _status = e.message;
    } catch (_) {
      _status = 'Could not add these jobs. Try again or clear the alert.';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(title: Text(widget.board == null ? 'Import job alert' : 'Review job links')),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  if (_jobs.isEmpty && widget.board == null) ...[
                    const Text(
                      'Paste plain text with direct job links, such as NHS Jobs, HSC Jobs, LinkedIn or Indeed. '
                      'Put each title beside or above its link. No links are opened.',
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      key: const Key('jobAlert.text'),
                      controller: _text,
                      autocorrect: false,
                      enableSuggestions: false,
                      minLines: 4,
                      maxLines: 9,
                      decoration: const InputDecoration(
                        labelText: 'Job alert text',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: FilledButton(onPressed: _preview, child: const Text('Review links')),
                    ),
                  ],
                  const SizedBox(height: 12),
                  const Text(
                    'Only selected titles and links are saved. They sync with your jobs if sync is on.',
                  ),
                  if (_status.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Semantics(liveRegion: true, child: Text(_status)),
                    ),
                  if (_busy) const LinearProgressIndicator(),
                  for (var i = 0; i < _jobs.length; i++)
                    Card(
                      key: ValueKey(_jobs[i].url),
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(
                          children: [
                            CheckboxListTile(
                              key: ValueKey('jobAlert.check.$i'),
                              contentPadding: EdgeInsets.zero,
                              controlAffinity: ListTileControlAffinity.leading,
                              title: Text(_jobs[i].url),
                              value: _selected.contains(i),
                              onChanged: _busy
                                  ? null
                                  : (v) => setState(() {
                                      if (v == true) {
                                        _selected.add(i);
                                      } else {
                                        _selected.remove(i);
                                      }
                                    }),
                            ),
                            TextFormField(
                              initialValue: _jobs[i].title,
                              enabled: !_busy,
                              maxLength: 120,
                              decoration: const InputDecoration(labelText: 'Job title'),
                              onChanged: (value) => _jobs[i] = (title: value, url: _jobs[i].url),
                            ),
                          ],
                        ),
                      ),
                    ),
                  Wrap(
                    spacing: 12,
                    children: [
                      if (_jobs.isNotEmpty) ...[
                        FilledButton(
                          onPressed: _busy || _selected.isEmpty ? null : _save,
                          child: Text('Add selected (${_selected.length})'),
                        ),
                        if (widget.board == null)
                          TextButton(
                            onPressed: _busy ? null : () => setState(() => _reset()),
                            child: const Text('Edit alert'),
                          ),
                      ],
                      if (widget.board != null)
                        TextButton(
                          onPressed: _busy ? null : () => Navigator.pop(context),
                          child: const Text('Back to results'),
                        )
                      else
                        TextButton(
                          onPressed: _busy ? null : () => setState(() => _reset(clear: true)),
                          child: const Text('Clear'),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
