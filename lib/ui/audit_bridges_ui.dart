import 'package:brahma_core/brahma_core.dart' hide Release, UpdateException, checksumsName, updaterProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app/providers.dart';
import '../domain/approval_inbox.dart';
import '../domain/brahma_bridges.dart';

/// Whether watched-site hits and browsing notes wait for approval before
/// saving (default ON).
final reviewBeforeSaveProvider = FutureProvider<bool>((ref) async {
  ref.watch(revisionProvider);
  return reviewBeforeSaveOn(await ref.watch(sessionProvider).db.localSetting(reviewBeforeSaveKey));
});

Future<void> setReviewBeforeSave(WidgetRef ref, bool on) async {
  await ref.read(sessionProvider).db.setLocalSetting(reviewBeforeSaveKey, on ? 'on' : 'off');
  ref.invalidate(reviewBeforeSaveProvider);
}

final pendingApprovalsProvider = FutureProvider<List<PendingApproval>>((ref) {
  ref.watch(revisionProvider);
  return ref.watch(sessionProvider).book.pendingApprovals();
});

final otherAppsTodayProvider = FutureProvider<List<OtherAppToday>>((ref) {
  ref.watch(revisionProvider);
  return ref.watch(sessionProvider).book.otherAppsToday();
});

final publishTodayProvider = FutureProvider<void>((ref) async {
  ref.watch(revisionProvider);
  final day = today();
  final now = DateTime.now().toUtc().toIso8601String();
  await ref.watch(sessionProvider).book.publishTodaySummary(today: day, now: now);
});

/// Concise approval card on Today for pending site-watch hits and browsing
/// notes, keeping source link and date visible before anything saves.
class PendingReviewCard extends ConsumerWidget {
  const PendingReviewCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final items = ref.watch(pendingApprovalsProvider).value ?? const <PendingApproval>[];
    if (items.isEmpty) return const SizedBox.shrink();
    final profile = ref.watch(profileProvider).value;
    final day = today();
    return SectionCard(
      key: const ValueKey('today.pendingReview'),
      title: 'Pending review (${items.length})',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final item in items.take(5))
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(item.title, style: Theme.of(context).textTheme.titleSmall),
                  if (item.detail.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(item.detail, maxLines: 2, overflow: TextOverflow.ellipsis),
                  ],
                  const SizedBox(height: 2),
                  Wrap(
                    spacing: 12,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (item.sourceDate.isNotEmpty)
                        Text('Dated ${item.sourceDate}', style: Theme.of(context).textTheme.bodySmall),
                      if (item.sourceUrl.isNotEmpty)
                        InkWell(
                          onTap: () =>
                              launchUrl(Uri.parse(item.sourceUrl), mode: LaunchMode.externalApplication),
                          child: Text(
                            'Open source',
                            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: Theme.of(context).colorScheme.primary,
                              decoration: TextDecoration.underline,
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 8,
                    children: [
                      FilledButton.tonal(
                        onPressed: profile == null
                            ? null
                            : () async {
                                final saved = await ref.mutate(
                                  (s) => s.book.approvePending(item.id, profile: profile, today: day),
                                );
                                if (!saved && context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                      content: Text(
                                        'No new item saved. Check exclusions or existing jobs, then retry or reject.',
                                      ),
                                    ),
                                  );
                                }
                              },
                        child: const Text('Approve'),
                      ),
                      TextButton(
                        onPressed: () => ref.mutate((s) => s.book.rejectPending(item.id)),
                        child: const Text('Reject'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// Shows daily summary cards synced from Vidya and Sachiva.
class AcrossBrahmaTodayCard extends ConsumerWidget {
  const AcrossBrahmaTodayCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Keeps Udyoga's own summary fresh in bridge_today_summary.
    ref.watch(publishTodayProvider);
    final others = ref.watch(otherAppsTodayProvider).value ?? const <OtherAppToday>[];
    if (others.isEmpty) return const SizedBox.shrink();
    return SectionCard(
      key: const ValueKey('today.acrossBrahma'),
      title: 'Across Brahma',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final o in others) ...[
            Text(
              '${_appLabel(o.source)} — ${o.summary.headline}',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            for (final item in o.summary.items.take(3))
              Padding(
                padding: const EdgeInsets.only(top: 2, left: 8),
                child: Text(
                  '• ${item.label}${item.detail.isNotEmpty ? ' (${item.detail})' : ''}',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            const SizedBox(height: 8),
          ],
        ],
      ),
    );
  }
}

String _appLabel(String source) => switch (source.toLowerCase()) {
  'vidya' => 'Vidya',
  'sachiva' => 'Sachiva',
  'udyoga' => 'Udyoga',
  _ => source,
};
