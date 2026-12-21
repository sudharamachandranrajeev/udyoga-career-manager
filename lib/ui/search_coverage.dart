import 'package:brahma_core/brahma_core.dart' hide Release, UpdateException, checksumsName, updaterProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/providers.dart';
import '../domain/search_coverage.dart';
import '../domain/search_plans.dart';

final _enabled = FutureProvider<bool>((ref) {
  ref.watch(revisionProvider);
  return ref.watch(sessionProvider).book.coverageEnabled();
});

final _checks = FutureProvider.autoDispose.family<List<FeedCoverage>, String>((ref, id) async {
  ref.watch(revisionProvider);
  final rows = await ref.watch(sessionProvider).book.coverageFor(id);
  return rows.values.toList()..sort((a, b) => a.name.compareTo(b.name));
});

class SearchCoverageSetting extends ConsumerWidget {
  const SearchCoverageSetting({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final enabled = ref.watch(_enabled);
    return SwitchListTile(
      key: const Key('settings.searchCoverage'),
      title: const Text('Search coverage'),
      subtitle: const Text('Keep and show the last job feed counts and errors on this device.'),
      value: enabled.value ?? true,
      onChanged: enabled.value == null
          ? null
          : (value) async {
              try {
                await ref.read(sessionProvider).db.setLocalSetting(searchCoverageKey, value ? 'on' : 'off');
                if (context.mounted) ref.invalidate(_enabled);
              } catch (e) {
                if (context.mounted) showError(context, e);
              }
            },
    );
  }
}

class SearchCoverage extends ConsumerWidget {
  const SearchCoverage(this.plans, {super.key});
  final List<SearchPlan> plans;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (ref.watch(_enabled).value != true || plans.isEmpty) return const SizedBox.shrink();
    return ExpansionTile(
      key: const Key('jobs.searchCoverage'),
      tilePadding: EdgeInsets.zero,
      leading: const Icon(Icons.fact_check_outlined),
      title: const Text('Search coverage'),
      expandedAlignment: Alignment.topLeft,
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Last check on this device for each feed. Counts are before your plan filters. '
          'A vacancy can match several searches. Site totals cover the queries sent, not the entire site. '
          'Link-only sites are not checked here.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        for (final plan in plans) _PlanCoverage(plan, key: ValueKey(plan.id)),
      ],
    );
  }
}

class _PlanCoverage extends ConsumerWidget {
  const _PlanCoverage(this.plan, {super.key});
  final SearchPlan plan;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(refreshProvider);
    final checks = ref.watch(_checks(plan.id));
    final rows = checks.value ?? const <FeedCoverage>[];
    final style = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(plan.name, style: style.titleSmall),
          if (checks.hasError)
            TextButton(
              onPressed: () => ref.invalidate(_checks(plan.id)),
              child: const Text('Retry loading counts'),
            )
          else if (checks.isLoading && rows.isEmpty)
            const LinearProgressIndicator()
          else if (rows.isEmpty)
            const Text('No feed checks recorded yet. Check your roles, target countries and feed settings.')
          else
            for (final row in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(row.name, style: style.labelLarge),
                    Text(row.counts),
                    Text(
                      'Checked ${row.checked.toLocal().toString().substring(0, 16)}',
                      style: style.bodySmall,
                    ),
                    if (row.unchanged > 0 && row.found > 0)
                      const Text('Some pages were unchanged and excluded from this count.'),
                    if (row.problem.isNotEmpty)
                      Text(row.problem, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                  ],
                ),
              ),
          if (state.running) Text(state.status),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: ValueKey('coverage.retry.${plan.id}'),
              icon: const Icon(Icons.refresh, size: 18),
              label: Text(rows.any((row) => row.problem.isNotEmpty) ? 'Retry plan' : 'Check plan now'),
              onPressed: state.running
                  ? null
                  : () async {
                      try {
                        final report = await ref.read(refreshProvider.notifier).run(plans: {plan.id});
                        if (context.mounted && report != null) showMessage(context, report.summary);
                      } catch (e) {
                        if (context.mounted) showError(context, e);
                      }
                    },
            ),
          ),
        ],
      ),
    );
  }
}
