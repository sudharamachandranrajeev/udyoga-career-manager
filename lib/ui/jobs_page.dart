import 'package:brahma_core/brahma_core.dart' hide Release, UpdateException, checksumsName, updaterProvider;
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/providers.dart';
import '../db/database.dart';
import '../domain/advert_fetch.dart';
import '../domain/ai.dart';
import '../domain/countries.dart';
import '../domain/feeds.dart';
import '../domain/json.dart';
import '../domain/listing_check.dart';
import '../domain/page_reader.dart';
import '../domain/pipeline.dart';
import '../domain/profile.dart';
import '../domain/saved_searches.dart';
import '../domain/search_plans.dart';
import '../domain/skip_reasons.dart';
import '../domain/travel.dart';
import 'archive_page.dart';
import 'common.dart';
import 'commute_map.dart';
import 'eligibility_view.dart';
import 'employers_page.dart';
import 'job_page.dart';
import 'job_alert_import.dart';
import 'job_comparison.dart';
import 'kit/kit.dart';
import 'look.dart';
import 'role_search_view.dart';
import 'saved_searches_view.dart';
import 'search_plans_view.dart';
import 'site_page.dart';
import 'skip_reasons_ui.dart';

/// Compare actual endpoints rather than only saved-place and job IDs. A
/// postcode correction or moving an existing map pin must refresh results.
class _CommuteQuery {
  const _CommuteQuery(this.origin, this.mode, this.workplaces);
  final GeoPoint origin;
  final TravelMode mode;
  final Map<String, Workplace> workplaces;

  @override
  bool operator ==(Object other) =>
      other is _CommuteQuery &&
      origin == other.origin &&
      mode == other.mode &&
      mapEquals(workplaces, other.workplaces);

  @override
  int get hashCode => Object.hash(
    origin,
    mode,
    Object.hashAllUnordered(workplaces.entries.map((e) => Object.hash(e.key, e.value))),
  );
}

final _commutesProvider = FutureProvider.autoDispose.family<CommuteResult, _CommuteQuery>((ref, query) {
  var cancelled = false;
  ref.onCancel(() => cancelled = true);
  ref.onDispose(() => cancelled = true);
  ref.onResume(() {
    if (cancelled) ref.invalidateSelf();
  });
  return ref
      .watch(placeLookupProvider)
      .commuteTimes(
        workplaces: query.workplaces,
        origin: query.origin,
        mode: query.mode,
        router: ref.watch(travelTimesProvider),
        cancelled: () => cancelled,
      );
});

class JobsPage extends ConsumerStatefulWidget {
  const JobsPage({super.key});

  @override
  ConsumerState<JobsPage> createState() => _JobsPageState();
}

class _JobsPageState extends ConsumerState<JobsPage> {
  var status = 'new';
  var byFit = true;

  /// Only jobs that fit the new-entrant track (domain/new_entrant.dart).
  var newEntrant = false;

  final search = TextEditingController();

  /// The search box asks the job sites for a role, rather than filtering
  /// the jobs already saved.
  var siteSearch = false;

  /// The role search, so a saved search can be run in it.
  final _roleSearch = GlobalKey<RoleSearchViewState>();

  /// Picking jobs to mark "Didn't apply" or "Not for me" together, and the
  /// ids picked.
  var selecting = false;
  final selected = <String>{};

  /// Max commute filter state.
  int? _maxCommuteMin;
  TravelMode _commuteMode = TravelMode.car;
  String? _commutePlaceId;
  void _clearCommute() => setState(() => _maxCommuteMin = null);

  Widget _commuteWarning(String message, VoidCallback retry) => Wrap(
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      Text(message),
      TextButton(onPressed: retry, child: const Text('Retry')),
      TextButton(onPressed: _clearCommute, child: const Text('Clear commute filter')),
    ],
  );

  Future<void> _pickMaxCommute(CommuteSettings settings) async {
    var mode = _commuteMode;
    var maxMin = _maxCommuteMin;
    var placeId =
        settings.places.where((p) => p.id == _commutePlaceId).firstOrNull?.id ??
        settings.primaryPlace?.id ??
        '';

    if (settings.places.isEmpty) {
      final added = await askSavedPlace(context, ref);
      if (added == null || !mounted) return;
      placeId = added.id;
    }

    final refreshed = await ref.read(sessionProvider).book.commuteSettings();
    if (!mounted || refreshed.places.isEmpty) return;
    if (!refreshed.places.any((p) => p.id == placeId)) {
      placeId = refreshed.primaryPlace?.id ?? refreshed.places.first.id;
    }

    final applied = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: const Text('Max commute'),
          scrollable: true,
          content: SizedBox(
            width: 380,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (refreshed.places.length > 1) ...[
                  Text('From', style: Theme.of(ctx).textTheme.titleSmall),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      for (final p in refreshed.places)
                        ChoiceChip(
                          label: Text(p.label),
                          selected: placeId == p.id,
                          onSelected: (_) => setLocal(() => placeId = p.id),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                ],
                Text(
                  'When you apply a time limit, Udyoga looks up workplace postcodes with postcodes.io '
                  'and sends the coordinates of your starting point and matching workplaces to '
                  'routing.openstreetmap.de. This continues as results change. Choose Any to turn it off.',
                  style: Theme.of(ctx).textTheme.bodySmall,
                ),
                const SizedBox(height: 12),
                Text('Mode', style: Theme.of(ctx).textTheme.titleSmall),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final m in TravelMode.values)
                      ChoiceChip(
                        avatar: Icon(travelModeIcon(m), size: 18),
                        label: Text(m.label),
                        selected: mode == m,
                        onSelected: (_) => setLocal(() => mode = m),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                Text('Maximum one-way time', style: Theme.of(ctx).textTheme.titleSmall),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    ChoiceChip(
                      label: const Text('Any'),
                      selected: maxMin == null,
                      onSelected: (_) => setLocal(() => maxMin = null),
                    ),
                    for (final mins in const [15, 30, 45, 60])
                      ChoiceChip(
                        label: Text('$mins min'),
                        selected: maxMin == mins,
                        onSelected: (_) => setLocal(() => maxMin = mins),
                      ),
                  ],
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Apply')),
          ],
        ),
      ),
    );
    if (applied != true || !mounted) return;
    setState(() {
      _commutePlaceId = placeId;
      _commuteMode = mode;
      _maxCommuteMin = maxMin;
    });
  }

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final refresh = ref.watch(refreshProvider);
    final hasAi = ref.watch(advisorProvider).value != null;
    final commuteSettings = ref.watch(commuteSettingsProvider).value ?? const CommuteSettings();
    return PageScaffold(
      title: 'Jobs',
      banner: 'page.jobs',
      actions: [
        if (MediaQuery.sizeOf(context).width < 370)
          PopupMenuButton<String>(
            tooltip: 'More job tools',
            onSelected: (action) {
              switch (action) {
                case 'portals':
                  showPortals(context, ref);
                case 'employers':
                  Navigator.of(context).push(MaterialPageRoute(builder: (_) => const EmployersPage()));
                case 'ai':
                  _run(ai: true, hasAi: hasAi);
              }
            },
            itemBuilder: (_) => [
              const PopupMenuItem(value: 'portals', child: Text('Search job sites')),
              const PopupMenuItem(value: 'employers', child: Text('Employers you watch')),
              PopupMenuItem(value: 'ai', enabled: !refresh.running, child: const Text('AI job search')),
            ],
          )
        else ...[
          HintIconButton(
            'jobs.portals',
            icon: Icons.travel_explore,
            label: 'Search job sites',
            onPressed: () => showPortals(context, ref),
          ),
          HintIconButton(
            'jobs.employers',
            icon: Icons.apartment_outlined,
            label: 'Employers you watch',
            onPressed: () =>
                Navigator.of(context).push(MaterialPageRoute(builder: (_) => const EmployersPage())),
          ),
          HintIconButton(
            'jobs.ai',
            icon: Icons.auto_awesome,
            label: 'AI job search',
            onPressed: refresh.running ? null : () => _run(ai: true, hasAi: hasAi),
          ),
        ],
        HintIconButton(
          'jobs.refresh',
          icon: Icons.refresh,
          label: 'Refresh',
          onPressed: refresh.running ? null : () => _run(),
        ),
      ],
      fab: Hint(
        'jobs.add',
        child: FloatingActionButton.extended(
          heroTag: null,
          onPressed: () => addJob(context, ref),
          icon: const Icon(Icons.add),
          label: const Text('Add job'),
        ),
      ),
      children: [
        const Wrap(
          spacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [JobAlertImportButton(), JobComparisonButton()],
        ),
        if (refresh.running)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Row(
              children: [
                const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 12),
                Expanded(child: Text(refresh.status)),
              ],
            ),
          )
        else if (refresh.last != null || refresh.status.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: StatusLabel(
              refresh.last?.problems.isEmpty ?? false ? Status.good : Status.warning,
              refresh.last?.summary ?? refresh.status,
            ),
          ),
        Align(
          alignment: Alignment.centerLeft,
          child: SegmentedButton<bool>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment(value: false, label: Text('Filter my jobs')),
              ButtonSegment(value: true, label: Text('Search job sites')),
            ],
            selected: {siteSearch},
            onSelectionChanged: (s) => setState(() => siteSearch = s.first),
          ),
        ),
        const SearchPlansSection(),
        SavedSearchesRow(onOpen: _openSearch),
        const SizedBox(height: 12),
        // Kept while hidden, so switching back and forth keeps the search.
        Offstage(
          offstage: !siteSearch,
          child: RoleSearchView(key: _roleSearch),
        ),
        if (!siteSearch) ...[
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final e in jobStatuses.entries)
                ChoiceChip(
                  label: Text(e.value),
                  selected: status == e.key,
                  onSelected: (_) => setState(() {
                    status = e.key;
                    selecting = false;
                    selected.clear();
                  }),
                ),
              const SizedBox(width: 8),
              Hint(
                'jobs.fit',
                child: FilterChip(
                  label: const Text('Best fit first'),
                  selected: byFit,
                  onSelected: (v) => setState(() => byFit = v),
                ),
              ),
              ActionChip(
                key: const Key('jobs-archive'),
                avatar: const Icon(Icons.inventory_2_outlined, size: 18),
                label: const Text('Archive'),
                tooltip: 'Jobs whose adverts have closed',
                onPressed: () =>
                    Navigator.of(context).push(MaterialPageRoute(builder: (_) => const ArchivePage())),
              ),
              FilterChip(
                key: const Key('jobs-new-entrant'),
                label: const Text('New entrant (£33,400+)'),
                tooltip:
                    'UK jobs at the new-entrant pay floor in a code still open to new applicants. You must also '
                    'meet a new-entrant condition.',
                selected: newEntrant,
                onSelected: (v) => setState(() => newEntrant = v),
              ),
              if (commuteSettings.on)
                FilterChip(
                  key: const Key('jobs-max-commute'),
                  avatar: Icon(travelModeIcon(_commuteMode), size: 18),
                  label: Text(
                    _maxCommuteMin == null ? 'Max commute' : '≤ $_maxCommuteMin min (${_commuteMode.label})',
                  ),
                  selected: _maxCommuteMin != null,
                  onSelected: (_) => _pickMaxCommute(commuteSettings),
                ),
              if (status == 'new' || status == 'saved')
                FilterChip(
                  key: const Key('jobs-select'),
                  avatar: const Icon(Icons.checklist, size: 18),
                  label: const Text('Select'),
                  tooltip: "Pick several jobs to mark Didn't apply or Not for me together",
                  selected: selecting,
                  onSelected: (v) => setState(() {
                    selecting = v;
                    selected.clear();
                  }),
                ),
            ],
          ),
          const SizedBox(height: 12),
          TextField(
            controller: search,
            decoration: const InputDecoration(
              prefixIcon: Icon(Icons.search),
              hintText: 'Filter by title, employer or place',
            ),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 12),
          AsyncList(
            ref.watch(liveJobsProvider),
            builder: (everything) => Consumer(
              builder: (context, ref, _) {
                final q = search.text.trim().toLowerCase();
                // The user's exclusions are a hard rule: those jobs never show.
                final all = onPlan(
                  notExcluded(everything, ref.watch(profileProvider).value),
                  pickedOf(
                    ref.watch(searchPlansProvider).value ?? const <SearchPlan>[],
                    ref.watch(pickedPlansProvider),
                  ),
                  ref.watch(sponsorRegisterProvider).value?.lookup,
                );
                final hidden =
                    everything.where((j) => j.status == status).length -
                    all.where((j) => j.status == status).length;
                final baseJobs = all
                    .where((j) => j.status == status)
                    .where((j) => !newEntrant || fitsNewEntrant(j))
                    .where(
                      (j) => q.isEmpty || '${j.title} ${j.company} ${j.location}'.toLowerCase().contains(q),
                    )
                    .toList();
                final commuteOrigin =
                    commuteSettings.places.where((p) => p.id == _commutePlaceId).firstOrNull ??
                    commuteSettings.primaryPlace;
                final commuteActive = commuteSettings.on && _maxCommuteMin != null && commuteOrigin != null;
                CommuteResult? times;
                Widget? warning;
                if (commuteActive && baseJobs.isNotEmpty) {
                  final overrides = ref.watch(areaPostcodesProvider);
                  if (overrides.hasError) {
                    return _commuteWarning(
                      'Could not read workplace postcodes.',
                      () => ref.invalidate(areaPostcodesProvider),
                    );
                  }
                  if (!overrides.isLoading && overrides.hasValue) {
                    final lookup = ref.watch(placeLookupProvider);
                    final request = _commutesProvider(
                      _CommuteQuery(commuteOrigin.point, _commuteMode, {
                        for (final job in baseJobs)
                          job.id: lookup.workplace(
                            location: job.location,
                            description: job.description,
                            country: job.country,
                            typedPostcode: overrides.requireValue[job.id] ?? '',
                          ),
                      }),
                    );
                    final response = ref.watch(request);
                    if (response.hasError) {
                      return _commuteWarning('Could not check commute times.', () => ref.invalidate(request));
                    }
                    if (!response.isLoading) times = response.value;
                    if (times != null && times.warning.isNotEmpty) {
                      warning = _commuteWarning(times.warning, () => ref.invalidate(request));
                    }
                  }
                  if (times == null) {
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      child: Column(
                        children: [
                          const LinearProgressIndicator(),
                          const SizedBox(height: 8),
                          const Text('Checking commute times…'),
                          TextButton(onPressed: _clearCommute, child: const Text('Clear commute filter')),
                        ],
                      ),
                    );
                  }
                }
                final commuteFiltered = times == null
                    ? (matched: baseJobs, unknown: 0)
                    : filterByMaxCommute(baseJobs, minutesByJobId: times.minutes, maxMinutes: _maxCommuteMin);
                final jobs = commuteFiltered.matched.toList();
                if (byFit) jobs.sort((a, b) => (b.fit ?? -1).compareTo(a.fit ?? -1));
                if (jobs.isEmpty) {
                  // One next step that fits the list on show.
                  if (commuteActive && baseJobs.isNotEmpty) {
                    if (warning != null) return warning;
                    return EmptyState(
                      icon: Icons.commute_outlined,
                      title:
                          'No known commutes within $_maxCommuteMin min by ${_commuteMode.label.toLowerCase()}',
                      message: commuteFiltered.unknown > 0
                          ? 'Commute unknown for ${commuteFiltered.unknown} of ${baseJobs.length} jobs. Check workplace postcodes.'
                          : null,
                      actions: [
                        TextButton(onPressed: _clearCommute, child: const Text('Clear commute filter')),
                      ],
                    );
                  }
                  if (q.isNotEmpty) {
                    return EmptyState(
                      icon: Icons.search_off,
                      title: 'No jobs match "${search.text.trim()}"',
                      actions: [
                        TextButton(
                          onPressed: () => setState(search.clear),
                          child: const Text('Clear the filter'),
                        ),
                      ],
                    );
                  }
                  return EmptyState(
                    icon: Icons.work_outline,
                    title: status == 'new' ? 'No new jobs' : 'No ${jobStatuses[status]?.toLowerCase()} jobs',
                    message: status == 'new'
                        ? 'Udyoga checks the job sites for your target roles every few hours.'
                        : 'Jobs you mark ${jobStatuses[status]?.toLowerCase()} show here.',
                    actions: [
                      if (status == 'new')
                        FilledButton.icon(
                          onPressed: refresh.running ? null : () => _run(),
                          icon: const Icon(Icons.refresh),
                          label: const Text('Check the job sites now'),
                        )
                      else
                        TextButton(
                          onPressed: () => setState(() => status = 'new'),
                          child: const Text('See new jobs'),
                        ),
                    ],
                  );
                }
                if (selecting && (status == 'new' || status == 'saved')) {
                  return _SelectList(
                    jobs: jobs,
                    selected: selected,
                    onToggle: (id, on) => setState(() => on ? selected.add(id) : selected.remove(id)),
                    onAll: (on) => setState(() {
                      selected.clear();
                      if (on) selected.addAll(jobs.map((j) => j.id));
                    }),
                    onMark: (kind) async {
                      final picked = jobs.where((j) => selected.contains(j.id)).toList();
                      setState(() {
                        selecting = false;
                        selected.clear();
                      });
                      await markJobsAndAsk(context, ref, picked, kind);
                    },
                    onCancel: () => setState(() {
                      selecting = false;
                      selected.clear();
                    }),
                  );
                }
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ?warning,
                    for (final j in jobs) JobTile(j),
                    if (commuteActive && commuteFiltered.unknown > 0)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(
                          '${commuteFiltered.unknown} ${commuteFiltered.unknown == 1 ? 'job' : 'jobs'} '
                          'hidden because the commute time is unknown.',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                    if (hidden > 0) _HiddenNote(hidden),
                  ],
                );
              },
            ),
          ),
        ],
        // The page's own bottom room is taken by the floating dock, so the
        // "Add job" button (56 high, 16 above the dock) would sit over the
        // last result: room for it too, in both modes.
        const SizedBox(key: ValueKey('jobs.fabRoom'), height: 72),
      ],
    );
  }

  /// Runs saved search [s] in "Search job sites".
  void _openSearch(SavedSearch s) {
    setState(() => siteSearch = true);
    _roleSearch.currentState?.open(s);
  }

  Future<void> _run({bool ai = false, bool hasAi = true}) async {
    if (ai && !hasAi) {
      return showMessage(context, needsAiKey);
    }
    try {
      final r = await ref.read(refreshProvider.notifier).run(force: true, ai: ai);
      if (r != null && mounted) showMessage(context, r.summary);
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }
}

/// "Posted 3 days ago" when the site gave a date, else "Found today".
String postedOrFound(Job j, String today) {
  final posted = j.posted;
  if (posted != null && posted.length >= 10 && posted.substring(0, 10).compareTo(today) <= 0) {
    return 'Posted ${relativeDay(posted.substring(0, 10), today)}';
  }
  return 'Found ${relativeDay(j.found, today)}';
}

class JobTile extends StatelessWidget {
  const JobTile(this.job, {super.key, this.list = 'jobs'});
  final Job job;

  /// Which list the tile is in; it keeps the logo's hero tag unique when
  /// the same job shows on two pages at once.
  final String list;

  @override
  Widget build(BuildContext context) {
    final j = job;
    final tag = 'logo-$list-${j.id}';
    final t = Theme.of(context).textTheme;
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final now = today();
    final pay = shortSalary(j);
    final closingSoon =
        j.closing != null && j.closing!.compareTo(addDays(now, 7)) <= 0 && j.closing!.compareTo(now) >= 0;
    final check = checkListing(j, today: now);
    final closes = j.closing;
    final closed = closes != null && closes.compareTo(now) < 0;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Tilt(
        child: SpotlightCard(
          padding: EdgeInsets.zero,
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              onTap: () =>
                  Navigator.of(context).push(MaterialPageRoute(builder: (_) => JobPage(j.id, heroTag: tag))),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Hero(tag: tag, child: OrgLogo(j.company.ifEmpty(j.title))),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                j.title,
                                style: t.titleMedium,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              const SizedBox(height: 2),
                              Text(
                                [j.company, j.location].where((s) => s.isNotEmpty).join(' · '),
                                style: t.bodyMedium?.copyWith(color: muted),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Hint('jobs.fit', child: FitBadge(j.fit, ai: j.assessment.isNotEmpty)),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        if (j.remote) const StatusPill('Remote', icon: Icons.public),
                        if (j.country.isNotEmpty) StatusPill(Country.nameOf(j.country)),
                        if (SourceCredit.needed(j.source))
                          SourceCredit(j.source)
                        else
                          StatusPill('via ${sourceName(j.source)}'),
                        EligibilityPill(j),
                        SponsorBadge(j.company, country: j.country, short: true),
                        if (check.official)
                          const StatusPill(
                            'Official site',
                            status: Status.good,
                            icon: Icons.verified_outlined,
                          ),
                        if (check.problems.isNotEmpty)
                          const StatusPill('Closed', status: Status.serious, icon: Icons.event_busy)
                        else if (check.cautions.isNotEmpty)
                          const StatusPill(
                            'Check it first',
                            status: Status.warning,
                            icon: Icons.warning_amber_rounded,
                          ),
                        if (j.status == 'applied')
                          const StatusPill('Applied', status: Status.good, icon: Icons.send),
                        // With a closing date on show, the posted age goes here.
                        if (closes != null && !closed && j.posted != null)
                          StatusPill(postedOrFound(j, now), icon: Icons.history),
                      ],
                    ),
                    const SizedBox(height: 12),
                    // Pay, the closing date and when it was found: what to weigh
                    // before opening it.
                    // On a narrow card the closing date drops below the pay
                    // rather than cutting either short.
                    Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        Text(
                          pay.isEmpty ? 'Pay not given' : pay,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: pay.isEmpty
                              ? t.bodyMedium?.copyWith(color: muted)
                              : t.titleMedium?.copyWith(fontFamily: headingFont, fontWeight: FontWeight.w800),
                        ),
                        if (closes == null || closed)
                          Text(
                            postedOrFound(j, now),
                            style: t.bodySmall?.copyWith(color: muted),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          )
                        else
                          Tooltip(
                            message: 'Closes ${niceDate(closes)}',
                            child: StatusPill(
                              'Closes ${relativeDay(closes, now)}',
                              status: closingSoon ? Status.serious : null,
                              icon: Icons.event_outlined,
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The jobs on any of the search plans [plans] (all of [jobs] when none is
/// picked). A plan that needs sponsorship keeps only UK jobs at employers
/// [sponsor] finds on the register; jobs elsewhere are kept, as the
/// register is the UK's.
List<Job> onPlan(List<Job> jobs, List<SearchPlan> plans, Object? Function(String employer)? sponsor) {
  if (plans.isEmpty) return jobs;
  bool on(Job j, SearchPlan plan) =>
      planIdsOf(j.plans).contains(plan.id) &&
      (!plan.needsSponsorship || j.country != 'GB' || sponsor == null || sponsor(j.company) != null);
  return [
    for (final j in jobs)
      if (plans.any((p) => on(j, p))) j,
  ];
}

/// The jobs on show as a list to tick, with "Didn't apply" and "Not for me"
/// for every job ticked, one set of reasons for all.
class _SelectList extends StatelessWidget {
  const _SelectList({
    required this.jobs,
    required this.selected,
    required this.onToggle,
    required this.onAll,
    required this.onMark,
    required this.onCancel,
  });
  final List<Job> jobs;
  final Set<String> selected;
  final void Function(String id, bool on) onToggle;
  final ValueChanged<bool> onAll;
  final ValueChanged<SkipKind> onMark;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final n = jobs.where((j) => selected.contains(j.id)).length;
    final all = n == jobs.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(n == 1 ? '1 job selected' : '$n jobs selected', key: const Key('jobs-selected-count')),
                TextButton(
                  onPressed: () => onAll(!all),
                  child: Text(all ? 'Select none' : 'Select all ${jobs.length}'),
                ),
                FilledButton.tonalIcon(
                  key: const Key('jobs-bulk-didnt-apply'),
                  onPressed: n == 0 ? null : () => onMark(SkipKind.didntApply),
                  icon: const Icon(Icons.do_not_disturb_on_outlined),
                  label: const Text("Didn't apply"),
                ),
                FilledButton.tonalIcon(
                  key: const Key('jobs-bulk-not-for-me'),
                  onPressed: n == 0 ? null : () => onMark(SkipKind.notForMe),
                  icon: const Icon(Icons.thumb_down_outlined),
                  label: const Text('Not for me'),
                ),
                TextButton(onPressed: onCancel, child: const Text('Cancel')),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        for (final j in jobs)
          CheckboxListTile(
            key: ValueKey('jobs-select-${j.id}'),
            controlAffinity: ListTileControlAffinity.leading,
            contentPadding: EdgeInsets.zero,
            value: selected.contains(j.id),
            onChanged: (v) => onToggle(j.id, v ?? false),
            title: Text(j.title),
            subtitle: Text(
              [
                j.company,
                j.location,
                if (j.closing != null) 'Closes ${niceDate(j.closing!)}',
              ].where((s) => s.isNotEmpty).join(' · '),
            ),
          ),
      ],
    );
  }
}

/// How many jobs the user's exclusions keep off the list.
class _HiddenNote extends StatelessWidget {
  const _HiddenNote(this.count);
  final int count;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: Text(
      '$count ${count == 1 ? 'job' : 'jobs'} hidden by your exclusions (Profile, Targets).',
      textAlign: TextAlign.center,
      style: Theme.of(context).textTheme.bodySmall
          ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
    ),
  );
}

/// Pay in a few characters ("£32k–38k"), else the advert's own short wording.
String shortSalary(Job j) =>
    shortPay(currency: j.currency, min: j.salaryMin, max: j.salaryMax, text: j.salaryText);

/// [shortSalary] from the parts, for an advert not saved yet.
String shortPay({required String currency, int? min, int? max, String text = ''}) {
  // 1.3m, 45k, 38.5k: short enough for a card at any size of pay.
  String k(int v) => switch (v) {
    >= 1000000 => '${(v / 1000000).toStringAsFixed(v % 1000000 == 0 ? 0 : 1)}m',
    >= 1000 => '${(v / 1000).toStringAsFixed(v % 1000 == 0 || v >= 100000 ? 0 : 1)}k',
    _ => '$v',
  };
  final sym = switch (currency.toUpperCase()) {
    'GBP' => '£',
    'EUR' => '€',
    'USD' || 'CAD' || 'AUD' => r'$',
    'INR' => '₹',
    '' => '',
    final c => '$c ',
  };
  if (max != null || min != null) {
    final lo = min ?? max!, hi = max ?? min!;
    return lo == hi ? '$sym${k(lo)}' : '$sym${k(lo)}–${k(hi)}';
  }
  return text.length <= 24 ? text : '';
}

String sourceName(String source) => switch (source) {
  'adzuna' => 'Adzuna',
  'reed' => 'Reed',
  'nhs' => 'NHS Jobs',
  'remotive' => 'Remotive',
  'jobicy' => 'Jobicy',
  'arbeitnow' => 'Arbeitnow',
  'jobtech' => 'Platsbanken',
  'nav' => 'arbeidsplassen.no',
  'usajobs' => 'USAJOBS',
  'jooble' => 'Jooble',
  'unvacancies' => 'unvacancies.org',
  'greenhouse' => 'Greenhouse',
  'lever' => 'Lever',
  'ashby' => 'Ashby',
  'smartrecruiters' => 'SmartRecruiters',
  'workday' => 'Workday',
  'careers' => 'the careers page',
  'page' => 'a page you read',
  'recipe' => 'a site recipe',
  'ai' => 'AI search',
  'linkedin_helper' => 'LinkedIn alert via helper',
  _ => 'you',
};

/// Searches every job site for the search plans picked on the Jobs page
/// (every plan that is not paused when none is picked): one group of links
/// per place in those plans, within the plan's radius where the site takes
/// one, for the plans' roles (else the profile's). Opened inside Udyoga.
Future<void> showPortals(BuildContext context, WidgetRef ref) async {
  final p = await ref.read(profileProvider.future);
  final plans = await ref.read(searchPlansProvider.future);
  if (!context.mounted) return;
  final using = plansToSearch(plans, pickedOf(plans, ref.read(pickedPlansProvider)));
  final terms = <String>{for (final pl in using) ...(pl.roles.isNotEmpty ? pl.roles : p.searchTerms)}
      .toList();
  if (terms.isEmpty) terms.addAll(p.searchTerms);
  if (terms.isEmpty) {
    return showMessage(context, 'Add your current role or target roles to your profile first.');
  }
  final areas = areasOfPlans(using, p);
  var term = terms.first;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) {
        // A site that does not search by place is listed once.
        final shown = <String>{};
        Widget tile(Portal portal, String place, int? miles) => ListTile(
          key: ValueKey('portal.${portal.name}.$place'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.open_in_new, size: 18),
          title: Text(portal.name),
          subtitle: portal.note.isEmpty ? null : Text(portal.note),
          onTap: () => openSite(
            context,
            url: '${portal.link(term, place, miles: miles)}',
            title: portal.name,
          ),
        );
        bool once(Portal portal) => portal.url.contains('{l') || shown.add(portal.url);
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.7,
          builder: (context, scroll) => ListView(
            controller: scroll,
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
            children: [
              Text('Search job sites', style: Theme.of(context).textTheme.titleLarge),
              if (using.isNotEmpty)
                Text(
                  '${using.length == 1 ? 'Plan' : 'Plans'}: ${using.map((pl) => pl.name).join(', ')}. '
                  'Pick plans on the Jobs page to change this.',
                  key: const Key('portals-plans'),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final t in terms)
                    ChoiceChip(
                      label: Text(t),
                      selected: t == term,
                      onSelected: (_) => setState(() => term = t),
                    ),
                ],
              ),
              if (areas.isNotEmpty)
                for (final a in areas) ...[
                  Subhead(
                    [
                      a.place,
                      if (a.radiusMiles != null) 'within ${a.radiusMiles} miles',
                      if (a.country.isNotEmpty && a.country != p.country) Country.nameOf(a.country),
                    ].join(' · '),
                  ),
                  for (final portal in portalsFor(a.country.isEmpty ? p.country : a.country))
                    if (once(portal)) tile(portal, a.place, a.radiusMiles),
                ]
              else
                for (final c in p.searchCountries.isEmpty ? [''] : p.searchCountries) ...[
                  Subhead(c.isEmpty ? 'Anywhere' : Country.nameOf(c)),
                  for (final portal in portalsFor(c)) tile(portal, _place(p, c), null),
                ],
            ],
          ),
        );
      },
    ),
  );
}

String _place(CandidateProfile p, String country) {
  if (country == p.country && p.targets.locations.isNotEmpty) return p.targets.locations.first;
  return Country.nameOf(country);
}

bool _isHttpUrl(String raw) {
  final u = Uri.tryParse(raw.trim());
  return u != null && (u.scheme == 'http' || u.scheme == 'https') && u.host.isNotEmpty;
}

Posting _normalizeFetchedPosting(
  Posting fp, {
  required FetchedAdvert advert,
  required String url,
  required String fallbackCountry,
  String title = '',
  String company = '',
  String location = '',
}) {
  final effectiveUrl = url.isNotEmpty ? url : (_isHttpUrl(fp.url) ? fp.url : '');
  return Posting(
    source: 'manual',
    sourceId: effectiveUrl.isNotEmpty ? effectiveUrl : newId(),
    title: title.isNotEmpty ? title : fp.title,
    company: company.isNotEmpty ? company : fp.company,
    location: location.isNotEmpty ? location : fp.location,
    country: fp.country.isNotEmpty ? fp.country : fallbackCountry,
    remote: fp.remote,
    salaryMin: fp.salaryMin,
    salaryMax: fp.salaryMax,
    currency: fp.currency,
    salaryText: fp.salaryText,
    url: effectiveUrl,
    description: advert.withDetails(fp.description),
    posted: fp.posted,
    closing: fp.closing,
  );
}

/// A job from its advert: fetched directly when only a link is given (which
/// also resolves Trac embedded boards and schema.org markup), read by the AI
/// when one is set up, otherwise from the fetched advert or what the user
/// typed.
Future<Posting?> readPosting(
  WidgetRef ref, {
  required String url,
  required String text,
  String title = '',
  String company = '',
  String location = '',
}) async {
  final p = await ref.read(profileProvider.future);
  final sourceId = url.isNotEmpty ? url : newId();
  final fetched = url.isNotEmpty && text.isEmpty ? await fetchAdvert(url).catchError((_) => null) : null;
  final effectiveText = text.isNotEmpty ? text : (fetched?.text ?? '');
  if (await ref.read(advisorProvider.future) != null && (url.isNotEmpty || effectiveText.isNotEmpty)) {
    final advisor = await requireAdvisor(ref);
    final a = await advisor.readAdvert(url: url, text: effectiveText);
    if (str(a['title']).isEmpty) {
      final fp = fetched?.posting;
      return fp == null
          ? null
          : _normalizeFetchedPosting(
              fp,
              advert: fetched!,
              url: url,
              fallbackCountry: p.country,
              title: title,
              company: company,
              location: location,
            );
    }
    final fp = fetched?.posting;
    final salaryText = str(a['salaryText']).isNotEmpty ? str(a['salaryText']) : (fp?.salaryText ?? '');
    final (low, high) = salaryIn(salaryText.isNotEmpty ? salaryText : effectiveText);
    final description = str(a['description']).isNotEmpty
        ? str(a['description'])
        : (effectiveText.isNotEmpty ? effectiveText : (fp?.description ?? ''));
    return Posting(
      source: 'manual',
      sourceId: sourceId,
      title: str(a['title']),
      company: str(a['company']).isNotEmpty ? str(a['company']) : (fp?.company ?? company),
      location: str(a['location']).isNotEmpty ? str(a['location']) : (fp?.location ?? location),
      country: str(a['country']).isNotEmpty ? str(a['country']).toUpperCase() : (fp?.country ?? p.country),
      remote: a['remote'] == true,
      salaryText: salaryText,
      salaryMin: low ?? fp?.salaryMin,
      salaryMax: high ?? fp?.salaryMax,
      currency: low != null ? 'GBP' : (fp?.currency ?? ''),
      url: url,
      description: fetched?.withDetails(description) ?? description,
      posted: str(a['posted']).length == 10 ? str(a['posted']) : fp?.posted,
      // The page's own words when the AI missed the date.
      closing: str(a['closing']).length == 10 ? str(a['closing']) : (fp?.closing ?? closingIn(effectiveText)),
    );
  }
  if (fetched?.posting != null) {
    return _normalizeFetchedPosting(
      fetched!.posting!,
      advert: fetched,
      url: url,
      fallbackCountry: p.country,
      title: title,
      company: company,
      location: location,
    );
  }
  if (effectiveText.isNotEmpty && title.isEmpty) {
    final job = recordsFromText(
      fetched?.withDetails(effectiveText) ?? effectiveText,
      url: url,
      title: fetched?.title ?? '',
    ).where((r) => r.kind == RecordKind.job).firstOrNull;
    if (job != null) return job.toPosting(country: p.country, source: 'manual');
  }
  if (title.isEmpty && url.isNotEmpty) return null;
  final (low, high) = salaryIn(effectiveText);
  return Posting(
    source: 'manual',
    sourceId: sourceId,
    title: title,
    company: company,
    location: location,
    country: p.country,
    salaryMin: low,
    salaryMax: high,
    currency: low == null ? '' : 'GBP',
    url: url,
    description: fetched?.withDetails(effectiveText) ?? effectiveText,
    closing: closingIn(effectiveText),
  );
}

/// Saves [posting] to the user's jobs. Returns its id, or null when it is
/// already on the list.
Future<String?> saveAdvert(WidgetRef ref, Posting posting) async {
  final p = await ref.read(profileProvider.future);
  final added = await ref.mutate((s) => s.book.importPostings([posting], p, today: today()));
  final id = added.firstOrNull;
  if (id != null) await ref.mutate((s) => s.book.setJobStatus(id, 'saved'));
  return id;
}

/// Adds a job from its link or advert text (read by the AI), or typed in.
Future<void> addJob(BuildContext context, WidgetRef ref) async {
  final url = TextEditingController();
  final advert = TextEditingController();
  final title = TextEditingController();
  final company = TextEditingController();
  final location = TextEditingController();
  final hasAi = await ref.read(advisorProvider.future) != null;
  if (!context.mounted) return;
  String? id;
  final ok = await showFormDialog(
    context,
    title: 'Add a job',
    action: 'Add',
    width: 600,
    fields: (_) => [
      Field(url, 'Link to the advert', hint: 'https://…', autofocus: true),
      Field(
        advert,
        'Advert text',
        lines: 4,
        helper: hasAi
            ? 'Paste the advert, or leave it empty and Udyoga reads the link.'
            : 'Paste the advert, or leave it empty to try reading the link.',
      ),
      Builder(
        builder: (ctx) => Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: () {
              final link = url.text.trim();
              if (!_isHttpUrl(link)) {
                showMessage(ctx, 'Enter a link starting with http:// or https:// first.');
                return;
              }
              Navigator.pop(ctx, false);
              if (context.mounted) openSite(context, url: link, title: 'Job advert');
            },
            icon: const Icon(Icons.open_in_browser),
            label: const Text('Open link in Udyoga browser'),
          ),
        ),
      ),
      if (!hasAi) ...[Field(title, 'Job title'), Field(company, 'Employer'), Field(location, 'Location')],
    ],
    onSave: () async {
      final link = url.text.trim();
      final text = advert.text.trim();
      if (link.isNotEmpty && !_isHttpUrl(link)) {
        return 'The link must start with http:// or https://';
      }
      if (!hasAi && link.isEmpty && title.text.trim().isEmpty) return 'Enter the job title.';
      final posting = await readPosting(
        ref,
        url: link,
        text: text,
        title: title.text.trim(),
        company: company.text.trim(),
        location: location.text.trim(),
      );
      if (posting == null) {
        return 'Could not read a job advert from that link. Open it in the Udyoga browser, or paste the advert text.';
      }
      id = await saveAdvert(ref, posting);
      return id == null ? 'That job is already on your list.' : null;
    },
  );
  if (ok && id != null && context.mounted) {
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => JobPage(id!)));
  }
}
