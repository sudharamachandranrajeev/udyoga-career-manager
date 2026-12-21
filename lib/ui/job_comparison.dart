import 'package:brahma_core/brahma_core.dart' hide Release, UpdateException, checksumsName, updaterProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/providers.dart';
import '../db/database.dart';
import '../domain/job_comparison.dart';
import 'eligibility_view.dart';

final _enabled = FutureProvider<bool>(
  (ref) async => await ref.watch(sessionProvider).db.localSetting(jobComparisonKey) != 'off',
);

class JobComparisonSetting extends ConsumerWidget {
  const JobComparisonSetting({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final enabled = ref.watch(_enabled).value;
    return SwitchListTile(
      key: const Key('settings.jobComparison'),
      title: const Text('Job comparison and application results'),
      subtitle: const Text(
        'Compare costs and hours on Jobs. Group results by employer or role on Applications.',
      ),
      value: enabled ?? true,
      onChanged: enabled == null
          ? null
          : (value) async {
              try {
                await ref.read(sessionProvider).db.setLocalSetting(jobComparisonKey, value ? 'on' : 'off');
                if (context.mounted) ref.invalidate(_enabled);
              } catch (e) {
                if (context.mounted) showError(context, e);
              }
            },
    );
  }
}

class JobComparisonButton extends ConsumerWidget {
  const JobComparisonButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) => ref.watch(_enabled).value == true
      ? TextButton.icon(
          key: const Key('jobs.compare'),
          label: const Text('Compare jobs'),
          icon: const Icon(Icons.compare_arrows),
          onPressed: () =>
              Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const _Compare())),
        )
      : const SizedBox.shrink();
}

class _Compare extends ConsumerStatefulWidget {
  const _Compare();
  @override
  ConsumerState<_Compare> createState() => _CompareState();
}

class _CompareState extends ConsumerState<_Compare> {
  static const labels = [
    'Monthly net pay',
    'Travel per month',
    'Parking per month',
    'Childcare per month',
    'Work hours per week',
    'Commute hours per week',
  ];
  final values = List.generate(2, (_) => List.filled(labels.length, ''));
  final titles = ['Job A', 'Job B'];

  JobValue? _calculate(int column) {
    double field(int i) {
      final text = values[column][i].trim();
      if (text.isEmpty && i != 0 && i != 4) return 0;
      if (!RegExp(r'^(?:\d{1,12}(?:\.\d{0,2})?|\.\d{1,2})$').hasMatch(text)) return double.nan;
      return double.tryParse(text) ?? double.nan;
    }

    return JobValue.calculate(
      net: field(0),
      travel: field(1),
      parking: field(2),
      childcare: field(3),
      workHours: field(4),
      commuteHours: field(5),
    );
  }

  @override
  Widget build(BuildContext context) {
    final profile = ref.watch(profileProvider).value;
    final jobs = profile == null
        ? const <Job>[]
        : notExcluded(ref.watch(liveJobsProvider).value ?? const <Job>[], profile);
    final results = [_calculate(0), _calculate(1)];
    final theme = Theme.of(context);
    Widget row(String label, Widget Function(int) cell) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          Expanded(flex: 4, child: Text(label)),
          for (var i = 0; i < 2; i++)
            Expanded(
              flex: 3,
              child: Padding(padding: const EdgeInsets.only(left: 6), child: cell(i)),
            ),
        ],
      ),
    );
    Widget metric(String label, double Function(JobValue) get) => row(
      label,
      (i) => Text(
        results[i] == null ? '—' : get(results[i]!).toStringAsFixed(2),
        style: theme.textTheme.titleSmall,
      ),
    );
    return Scaffold(
      appBar: AppBar(title: const Text('Compare jobs')),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Use the same currency for both jobs. Enter your own take-home pay and weekly work hours. '
                    'Leave other fields blank for zero. These figures disappear when you leave this page.',
                  ),
                  const SizedBox(height: 12),
                  row(
                    'Choose a job or use A and B',
                    (i) => OutlinedButton(
                      key: ValueKey('compare.pick.$i'),
                      onPressed: () async {
                        final label = await showDialog<String>(
                          context: context,
                          builder: (_) => _PickJob(jobs),
                        );
                        if (mounted && label != null) setState(() => titles[i] = label);
                      },
                      style: OutlinedButton.styleFrom(padding: const EdgeInsets.all(8)),
                      child: Text(titles[i], maxLines: 4, overflow: TextOverflow.ellipsis),
                    ),
                  ),
                  for (var j = 0; j < labels.length; j++)
                    row(
                      labels[j],
                      (i) => Semantics(
                        label: '${titles[i]}, ${labels[j]}',
                        child: TextField(
                          key: ValueKey('compare.$i.$j'),
                          keyboardType: const TextInputType.numberWithOptions(decimal: true),
                          onChanged: (v) => setState(() => values[i][j] = v),
                          decoration: InputDecoration(
                            isDense: true,
                            border: const OutlineInputBorder(),
                            hintText: j == 0 || j == 4 ? 'Enter' : '0',
                          ),
                        ),
                      ),
                    ),
                  const Divider(),
                  metric('Left per month', (r) => r.left),
                  metric('Hours per week including travel', (r) => r.weeklyHours),
                  metric('Left per hour', (r) => r.hourly),
                  if (results.any((r) => r == null))
                    const Text(
                      'Enter non-negative numbers with up to two decimal places. Work hours must be positive. '
                      'Work and travel together cannot exceed 168 hours a week.',
                    )
                  else if ((results[1]!.left - results[0]!.left).abs() < 0.005)
                    const Text('Both jobs leave the same amount per month.')
                  else
                    Text(
                      'The second job leaves ${(results[1]!.left - results[0]!.left).abs().toStringAsFixed(2)} '
                      '${results[1]!.left >= results[0]!.left ? 'more' : 'less'} per month than the first.',
                    ),
                  const SizedBox(height: 10),
                  Text(
                    'Hourly figures spread monthly pay after costs over 52 weeks of work and commuting each year. '
                    'Include both directions of travel.',
                    style: theme.textTheme.bodySmall,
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

class _PickJob extends StatefulWidget {
  const _PickJob(this.jobs);
  final List<Job> jobs;
  @override
  State<_PickJob> createState() => _PickJobState();
}

class _PickJobState extends State<_PickJob> {
  var filter = '';
  @override
  Widget build(BuildContext context) {
    final labels = [
      for (final job in widget.jobs)
        if (job.status != 'dismissed')
          [job.title, job.company, job.location].where((v) => v.isNotEmpty).join(' · '),
    ].where((s) => s.toLowerCase().contains(filter.toLowerCase())).toList();
    return AlertDialog(
      title: const Text('Job label'),
      content: SizedBox(
        width: 440,
        height: 340,
        child: Column(
          children: [
            TextField(
              autofocus: true,
              onChanged: (v) => setState(() => filter = v.trim()),
              decoration: const InputDecoration(labelText: 'Search jobs or type a label'),
            ),
            if (filter.isNotEmpty)
              TextButton(
                onPressed: () => Navigator.pop(context, filter),
                child: const Text('Use typed label'),
              ),
            Expanded(
              child: ListView.builder(
                itemCount: labels.length,
                itemBuilder: (_, i) =>
                    ListTile(title: Text(labels[i]), onTap: () => Navigator.pop(context, labels[i])),
              ),
            ),
          ],
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel'))],
    );
  }
}

class ApplicationOutcomes extends ConsumerStatefulWidget {
  const ApplicationOutcomes({super.key});
  @override
  ConsumerState<ApplicationOutcomes> createState() => _ApplicationOutcomesState();
}

class _ApplicationOutcomesState extends ConsumerState<ApplicationOutcomes> {
  var byRole = false;
  var showAll = false;
  @override
  Widget build(BuildContext context) {
    if (ref.watch(_enabled).value != true) return const SizedBox.shrink();
    final apps = ref.watch(applicationsProvider).value;
    final events = ref.watch(eventsProvider).value;
    if (apps == null || events == null) return const SizedBox.shrink();
    final rows = applicationResults(apps, events, byRole: byRole);
    if (rows.isEmpty) return const SizedBox.shrink();
    return ExpansionTile(
      key: const Key('applications.results'),
      tilePadding: EdgeInsets.zero,
      title: const Text('Application results'),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SegmentedButton<bool>(
          showSelectedIcon: false,
          segments: const [
            ButtonSegment(value: false, label: Text('Employer')),
            ButtonSegment(value: true, label: Text('Role')),
          ],
          selected: {byRole},
          onSelectionChanged: (v) => setState(() {
            byRole = v.first;
            showAll = false;
          }),
        ),
        const SizedBox(height: 8),
        const Text(
          'All submitted applications, active and closed. Each counts once per recorded milestone. '
          'Offers without a recorded interview count only as offers.',
        ),
        for (final row in rows.take(showAll ? rows.length : 5))
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(row.label),
            subtitle: Text(
              '${row.sent} sent · ${row.interviews} reached interview · ${row.offers} received offers',
            ),
          ),
        if (rows.length > 5)
          TextButton(
            onPressed: () => setState(() => showAll = !showAll),
            child: Text(showAll ? 'Show fewer' : 'Show all ${rows.length}'),
          ),
      ],
    );
  }
}
