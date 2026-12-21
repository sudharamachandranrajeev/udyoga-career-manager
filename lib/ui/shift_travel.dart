import 'package:brahma_core/brahma_core.dart' show SectionCard;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/providers.dart';
import '../domain/travel.dart';
import '../domain/shift_travel.dart';
import 'common.dart';

const _enabled = 'udyoga.shift.on', _url = 'udyoga.shift.server';
final _service = FutureProvider((ref) async {
  final db = ref.watch(sessionProvider).db;
  return (
    on: await db.localSetting(_enabled) != 'off',
    endpoint: timetableEndpoint(await db.localSetting(_url) ?? ''),
  );
});

class TimetableSetting extends ConsumerWidget {
  const TimetableSetting({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(_service);
    final s = state.value;
    if (state.hasError) {
      return TextButton(
        onPressed: () => ref.invalidate(_service),
        child: const Text('Retry timetable settings'),
      );
    }
    if (s == null) return const LinearProgressIndicator();
    Future<void> save(String key, String value) async {
      await ref.read(sessionProvider).db.setLocalSetting(key, value);
      if (context.mounted) ref.invalidate(_service);
    }

    return SectionCard(
      title: 'Shift travel',
      child: Column(
        children: [
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Show bus and train timetables'),
            subtitle: Text(
              s.endpoint?.host ?? 'Connect a trusted OpenTripPlanner GTFS GraphQL service to check shifts.',
            ),
            value: s.on,
            onChanged: (v) => save(_enabled, v ? 'on' : 'off'),
          ),
          if (s.on)
            TextButton(
              onPressed: () async {
                final url = TextEditingController(text: s.endpoint?.toString() ?? '');
                await showFormDialog(
                  context,
                  title: 'Timetable server',
                  fields: (_) => [
                    Field(url, 'HTTPS endpoint', helper: 'Use a trusted service. Clear to disconnect.'),
                  ],
                  onSave: () async {
                    final value = url.text.trim();
                    if (value.isNotEmpty && timetableEndpoint(value) == null) {
                      return 'Use HTTPS without credentials, query or fragment.';
                    }
                    await save(_url, value);
                    return null;
                  },
                );
              },
              child: const Text('Set timetable server'),
            ),
        ],
      ),
    );
  }
}

String _pounds(int pence) => '£${(pence / 100).toStringAsFixed(2)}';

class _FareCalculator extends StatefulWidget {
  const _FareCalculator(this.days);
  final int days;

  @override
  State<_FareCalculator> createState() => _FareCalculatorState();
}

class _FareCalculatorState extends State<_FareCalculator> {
  String fare = '';

  @override
  Widget build(BuildContext context) {
    final monthly = monthlyTravelPence(fare, widget.days);
    return ExpansionTile(
      title: const Text('Estimate monthly fares'),
      tilePadding: EdgeInsets.zero,
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      childrenPadding: const EdgeInsets.only(bottom: 12),
      children: [
        Text(
          'Using ${widget.days} commute days each week and 52 weeks a year. This amount stays on screen only.',
        ),
        const SizedBox(height: 8),
        TextField(
          key: const Key('shift.returnFare'),
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          onChanged: (text) => setState(() => fare = text),
          decoration: InputDecoration(
            labelText: 'Daily return fare (£)',
            hintText: 'Both journeys combined',
            errorText: monthly == null && fare.trim().isNotEmpty ? 'Enter a fare such as 5.60' : null,
          ),
        ),
        if (monthly != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              'Estimated monthly travel · ${_pounds(monthly)}',
              style: Theme.of(context).textTheme.titleSmall,
            ),
          ),
      ],
    );
  }
}

class ShiftPanel extends ConsumerWidget {
  const ShiftPanel(this.home, this.work, {super.key});
  final GeoPoint home, work;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(_service).value;
    if (s == null || !s.on) return const SizedBox.shrink();
    final endpoint = s.endpoint;
    final days = ref.watch(commuteSettingsProvider).value?.daysPerWeek;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (endpoint == null)
          const Text('For shift timetables, connect a server in Settings → Shift travel.')
        else
          _Schedule(home, work, endpoint, key: ValueKey((home, work, endpoint))),
        if (days != null) _FareCalculator(days),
      ],
    );
  }
}

class _Schedule extends ConsumerStatefulWidget {
  const _Schedule(this.home, this.work, this.endpoint, {super.key});
  final GeoPoint home, work;
  final Uri endpoint;
  @override
  ConsumerState<_Schedule> createState() => _ScheduleState();
}

class _ScheduleState extends ConsumerState<_Schedule> {
  int kind = 0;
  DateTime? when;
  DateTime? homeBy;
  bool get late => kind == 3;
  bool get canCheck => when != null && (!late || (homeBy != null && validReturnWindow(when!, homeBy!)));
  bool loading = false;
  String message = '';
  List<ShiftJourney> trips = [];
  String stamp(DateTime d) => d.toString().substring(0, 16);
  void clear() {
    trips = [];
    message = '';
  }

  Future<void> choose({bool cutoff = false}) async {
    final now = DateTime.now();
    final initial = cutoff ? (homeBy ?? when!.add(const Duration(hours: 3))) : (when ?? now);
    final first = DateUtils.dateOnly(cutoff ? when! : now);
    final last = cutoff ? DateUtils.dateOnly(when!.add(maxReturnWindow)) : now.add(const Duration(days: 365));
    final date = await showDatePicker(
      context: context,
      firstDate: first,
      lastDate: last,
      initialDate: initial.isBefore(first)
          ? first
          : initial.isAfter(last)
          ? last
          : initial,
    );
    if (!mounted || date == null) return;
    final time = await showTimePicker(context: context, initialTime: TimeOfDay.fromDateTime(initial));
    if (!mounted || time == null) return;
    setState(() {
      final picked = DateTime(date.year, date.month, date.day, time.hour, time.minute);
      if (cutoff) {
        homeBy = picked;
      } else {
        when = picked;
        homeBy = null;
      }
      clear();
    });
  }

  Future<void> search() async {
    setState(() {
      loading = true;
      clear();
    });
    try {
      final found = await shiftJourneys(
        ref.read(httpClientProvider),
        endpoint: widget.endpoint,
        from: kind == 0 ? widget.home : widget.work,
        to: kind == 0 ? widget.work : widget.home,
        time: late ? homeBy! : when!,
        shiftEnd: late ? when : null,
        arriveBy: kind != 1,
      );
      if (!mounted) return;
      setState(() {
        trips = found;
        message = found.isEmpty
            ? 'No matching journey returned. Check times and coverage with the operator.'
            : '';
      });
    } on Exception {
      if (mounted) setState(() => message = 'Timetable unavailable. Check the server and retry.');
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => ExpansionTile(
    title: const Text('Plan a shift by bus or train'),
    tilePadding: EdgeInsets.zero,
    expandedCrossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Wrap(
        spacing: 6,
        children: [
          for (final (i, label) in [
            'Arrive at work by',
            'Leave work after',
            'Arrive home by',
            'Late shift home',
          ].indexed)
            ChoiceChip(
              label: Text(label),
              selected: kind == i,
              onSelected: loading
                  ? null
                  : (_) => setState(() {
                      if (kind != i) {
                        when = null;
                        homeBy = null;
                      }
                      kind = i;
                      clear();
                    }),
            ),
        ],
      ),
      TextButton(
        onPressed: loading ? null : () => choose(),
        child: Text(
          late
              ? 'Shift ends · ${when == null ? 'Choose date and time' : stamp(when!)}'
              : when == null
              ? 'Choose date and time'
              : stamp(when!),
        ),
      ),
      if (late) ...[
        TextButton(
          onPressed: loading || when == null ? null : () => choose(cutoff: true),
          child: Text('Home by · ${homeBy == null ? 'Choose date and time' : stamp(homeBy!)}'),
        ),
        Text(
          'Choose the next date for travel after midnight. Allow up to 12 hours after your shift.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        if (homeBy != null && !canCheck)
          Text(
            'Choose a later deadline within 12 hours of your shift ending.',
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
      ],
      Text(
        'Device local time. Checking sends both locations and the search times to ${widget.endpoint.host}.',
      ),
      FilledButton.tonal(
        onPressed: !canCheck || loading ? null : search,
        child: Text(message.isEmpty ? 'Check timetable' : 'Retry'),
      ),
      if (loading) ...[const LinearProgressIndicator(), const Text('Checking scheduled journeys…')],
      if (message.isNotEmpty) Text(message),
      if (trips.isNotEmpty)
        const Text(
          'Up to 10 scheduled results. Confirm last services and ticket conditions with the operator.',
        ),
      for (final (index, t) in trips.indexed)
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (late && index == 0)
                Text('Latest departure found', style: Theme.of(context).textTheme.titleSmall),
              Text('${stamp(t.start)} → ${stamp(t.end)}'),
            ],
          ),
          subtitle: Text(
            '${t.steps}\n${t.farePence == null ? 'Fare unavailable' : 'Ticket estimate · ${_pounds(t.farePence!)}'}',
          ),
        ),
    ],
  );
}
