import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:brahma_core/brahma_core.dart' hide Release, UpdateException, checksumsName, updaterProvider;
import 'package:flutter_test/flutter_test.dart';
import 'package:udyoga/domain/ai.dart';
import 'package:udyoga/domain/antigravity.dart';
import 'package:udyoga/domain/book.dart';
import 'package:udyoga/domain/schema.dart';
import 'package:udyoga/domain/subscription.dart';

import 'support.dart';

class _FakeProcess implements Process {
  _FakeProcess(String out, {String err = '', int code = 0})
    : stdout = Stream.value(utf8.encode(out)),
      stderr = Stream.value(utf8.encode(err)),
      exitCode = Future.value(code);

  @override
  final Stream<List<int>> stdout, stderr;
  @override
  final Future<int> exitCode;
  final sink = _CaptureSink();
  @override
  IOSink get stdin => sink;
  @override
  int get pid => 1;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;
}

class _CaptureSink implements IOSink {
  final text = StringBuffer();
  @override
  Encoding encoding = utf8;
  @override
  void write(Object? o) => text.write(o);
  @override
  void writeln([Object? o = '']) => text.writeln(o);
  @override
  Future close() async {}
  @override
  dynamic noSuchMethod(Invocation i) => null;
}

String _lines(List<Map<String, Object?>> events) => '${events.map(jsonEncode).join('\n')}\n';

void main() {
  group('Google / Gemini subscription (Antigravity CLI)', () {
    final at = DateTime.utc(2026, 12, 18, 12);
    final grant = SubscriptionGrant(at: at, account: 'a@example.com', exe: '/usr/bin/agy');

    test('models, keys and grant persistence work on device', () async {
      expect(AiProvider.of(AntigravityModels.standard), AiProvider.antigravity);
      expect(AiProvider.of('${AntigravityModels.prefix}gemini-4-neon'), AiProvider.antigravity);
      expect(AiProvider.antigravity.subscription, isTrue);
      expect(AiProvider.antigravity.images, isTrue);
      expect(aiModels, contains(AntigravityModels.standard));
      expect(
        effectiveModel('', {AiProvider.antigravity: 'subscription', AiProvider.gemini: 'g'}),
        AntigravityModels.standard,
      );

      final db = memoryDatabase();
      final book = CareerBook(await Store.open(db));
      expect(await book.grant(AiProvider.antigravity), isNull);
      await book.setGrant(AiProvider.antigravity, grant);
      expect((await book.grant(AiProvider.antigravity))!.account, 'a@example.com');
      expect(await book.grant(AiProvider.claudeCode), isNull);
      expect((await book.aiKeys())[AiProvider.antigravity], 'subscription');

      // Re-reading through a fresh CareerBook over the same DB proves persistence.
      final reopened = CareerBook(await Store.open(db));
      expect((await reopened.grant(AiProvider.antigravity))!.exe, '/usr/bin/agy');

      await book.setGrant(AiProvider.antigravity, null);
      expect(await book.grant(AiProvider.antigravity), isNull);
    });

    test('streams NDJSON stdin/stdout, enforces settings and reports progress + sources', () async {
      final progress = <String>[];
      late _FakeProcess proc;
      late List<String> argv;
      late Map<String, Object?> settingsJson;
      final ai = Antigravity(
        grant: grant,
        model: '${AntigravityModels.prefix}gemini-4-neon',
        now: () => at.add(const Duration(hours: 1)),
        start: (exe, args, {workingDirectory, runInShell = false}) async {
          argv = args;
          final schemaFile = args[args.indexOf('--json-schema') + 1];
          final settingsFile = args[args.indexOf('--settings') + 1];
          expect(jsonDecode(File(schemaFile).readAsStringSync()), object({'name': string()}));
          settingsJson = jsonDecode(File(settingsFile).readAsStringSync()) as Map<String, Object?>;
          return proc = _FakeProcess(
            _lines([
              {'event': 'init', 'conversation_id': 'c1'},
              {
                'event': 'step_update',
                'step_update': {
                  'step_type': 'tool',
                  'tool_name': 'search_web',
                  'tool_info': {
                    'name': 'search_web',
                    'parameters': {'query': 'NHS radiotherapy jobs'},
                  },
                },
              },
              {
                'event': 'step_update',
                'step_update': {
                  'step_type': 'tool',
                  'tool_name': 'read_url_content',
                  'tool_info': {
                    'name': 'read_url_content',
                    'parameters': {'Url': 'https://www.enherts-tr.nhs.uk/careers/vacancies/'},
                  },
                },
              },
              {
                'event': 'step_update',
                'step_update': {'step_type': 'agent_response'},
              },
              {
                'event': 'result',
                'result': {
                  'status': 'SUCCESS',
                  'structured_output': {'name': 'ok'},
                  'response': '{"name":"ok"}',
                },
              },
            ]),
          );
        },
      );

      final r = await ai.ask(
        system: 'be exact',
        content: [
          {'type': 'text', 'text': 'hi'},
        ],
        schema: object({'name': string()}),
        web: true,
        effort: 'low',
        onProgress: progress.add,
      );

      expect(r.data['name'], 'ok');
      expect(r.sources.map((s) => s.url), contains('https://www.enherts-tr.nhs.uk/careers/vacancies/'));
      expect(
        progress,
        containsAll(['Searching: NHS radiotherapy jobs', 'Reading www.enherts-tr.nhs.uk', 'Writing up…']),
      );
      expect(argv, containsAllInOrder(['--input-format', 'stream-json']));
      expect(argv, containsAllInOrder(['--output-format', 'stream-json']));
      expect(argv, containsAllInOrder(['--model', 'gemini-4-neon-low']));
      expect(argv, containsAllInOrder(['--effort', 'low']));
      expect(argv, contains('--disable-slash-commands'));
      expect(argv, contains('--sandbox'));
      expect(argv, isNot(contains('-p')));

      final perms = settingsJson['permissions'] as Map<String, Object?>;
      expect(settingsJson.containsKey('agentMode'), isFalse);
      expect(
        perms['deny'],
        containsAll([
          'command(*)',
          'write_file(*)',
          'mcp(*)',
          'execute_url(*)',
          'unsandboxed(*)',
          'read_file(*)',
        ]),
      );
      expect(perms['deny'], isNot(contains('read_url(*)')));
      expect(perms['allow'], contains('read_url(*)'));

      final sent = jsonDecode(proc.sink.text.toString().trim()) as Map<String, Object?>;
      expect(sent['event'], 'user');
      final msg = sent['message'] as Map<String, Object?>;
      expect(msg['content'], allOf(contains('be exact'), contains('hi')));
    });

    test('default model omits --model and non-web mode denies read_url', () async {
      late List<String> argv;
      late Map<String, Object?> settingsJson;
      final ai = Antigravity(
        grant: grant,
        model: AntigravityModels.standard,
        now: () => at,
        start: (exe, args, {workingDirectory, runInShell = false}) async {
          argv = args;
          final settingsFile = args[args.indexOf('--settings') + 1];
          settingsJson = jsonDecode(File(settingsFile).readAsStringSync()) as Map<String, Object?>;
          return _FakeProcess(
            _lines([
              {
                'event': 'result',
                'result': {'status': 'SUCCESS', 'response': '{"name":"fallback"}'},
              },
            ]),
          );
        },
      );
      final r = await ai.ask(
        system: 's',
        content: [
          {'type': 'text', 'text': 'hello'},
        ],
        schema: object({'name': string()}),
      );
      expect(r.data['name'], 'fallback');
      expect(argv, isNot(contains('--model')));
      final perms = settingsJson['permissions'] as Map<String, Object?>;
      expect(perms['deny'], contains('read_url(*)'));
      expect(perms.containsKey('allow'), isFalse);
    });

    test('writes PDF and image blocks into working directory for view_file', () async {
      late _FakeProcess proc;
      final progress = <String>[];
      final ai = Antigravity(
        grant: grant,
        model: AntigravityModels.standard,
        now: () => at,
        start: (exe, args, {workingDirectory, runInShell = false}) async {
          expect(File('$workingDirectory${Platform.pathSeparator}document-1.pdf').existsSync(), isTrue);
          expect(File('$workingDirectory${Platform.pathSeparator}image-2.png').existsSync(), isTrue);
          return proc = _FakeProcess(
            _lines([
              {
                'event': 'step_update',
                'step_update': {'step_type': 'tool', 'tool_name': 'view_file'},
              },
              {
                'event': 'result',
                'result': {
                  'status': 'SUCCESS',
                  'structured_output': {'name': 'ok'},
                },
              },
            ]),
          );
        },
      );
      await ai.ask(
        system: 's',
        content: [
          {
            'type': 'document',
            'source': {
              'type': 'base64',
              'media_type': 'application/pdf',
              'data': base64Encode([1, 2, 3]),
            },
          },
          {
            'type': 'image',
            'source': {
              'type': 'base64',
              'media_type': 'image/png',
              'data': base64Encode([4, 5, 6]),
            },
          },
        ],
        schema: object({'name': string()}),
        onProgress: progress.add,
      );
      final sent = proc.sink.text.toString();
      expect(sent, allOf(contains('document-1.pdf'), contains('image-2.png'), contains('view_file')));
      expect(progress, contains('Reading the document…'));
    });

    test('refuses after the grant lapses, without starting agy', () {
      final ai = Antigravity(
        grant: grant,
        model: AntigravityModels.standard,
        now: () => at.add(const Duration(hours: 25)),
        start: (exe, args, {workingDirectory, runInShell = false}) => fail('must not start'),
      );
      expect(
        ai.ask(system: 's', content: const [], schema: object({'name': string()})),
        throwsA(
          isA<AiException>().having((e) => e.message, 'message', subscriptionExpired('Google / Gemini')),
        ),
      );
    });

    test('rejects schema violation and reports auth, quota and model errors plainly', () async {
      Antigravity make(String out, {String err = '', int code = 0}) => Antigravity(
        grant: grant,
        model: AntigravityModels.standard,
        now: () => at,
        start: (exe, args, {workingDirectory, runInShell = false}) async =>
            _FakeProcess(out, err: err, code: code),
      );
      final schema = object({'name': string()});

      expect(
        make(
          _lines([
            {
              'event': 'result',
              'result': {
                'status': 'SUCCESS',
                'structured_output': {'name': 42},
              },
            },
          ]),
        ).ask(system: 's', content: const [], schema: schema),
        throwsA(isA<AiException>().having((e) => e.retryable, 'retryable', isTrue)),
      );
      expect(
        make(
          '',
          err: 'authentication required, please login',
          code: 1,
        ).ask(system: 's', content: const [], schema: schema),
        throwsA(isA<AiException>().having((e) => e.message, 'message', contains('not signed in'))),
      );
      expect(
        make(
          _lines([
            {
              'event': 'result',
              'result': {'status': 'ERROR', 'error': 'Quota limit reached (429)'},
            },
          ]),
          code: 1,
        ).ask(system: 's', content: const [], schema: schema),
        throwsA(isA<AiException>().having((e) => e.message, 'message', contains('usage limit is reached'))),
      );
      expect(
        make(
          _lines([
            {
              'event': 'result',
              'result': {'status': 'ERROR', 'error': 'model is not recognized as a known model'},
            },
          ]),
          code: 1,
        ).ask(system: 's', content: const [], schema: schema),
        throwsA(isA<AiException>().having((e) => e.message, 'message', contains('not available'))),
      );
    });

    test('login --status parses Google OAuth, API key and signed out states', () async {
      Future<CliAuth> status(String out, int code) => const AntigravityCli().status(
        '/x/agy',
        start: (exe, args, {workingDirectory, runInShell = false}) async {
          expect(args, ['login', '--status']);
          return _FakeProcess(out, code: code);
        },
      );
      final plan = await status('Signed in as a@example.com (Google OAuth).', 0);
      expect((plan.loggedIn, plan.subscription, plan.account), (true, true, 'a@example.com'));

      final key = await status('Signed in as api-user (API key).', 0);
      expect((key.loggedIn, key.subscription), (true, false));

      final out = await status('Not signed in.', 1);
      expect((out.loggedIn, out.subscription, out.account), (false, false, ''));

      final outZero = await status('Not signed in.', 0);
      expect((outZero.loggedIn, outZero.subscription, outZero.account), (false, false, ''));
    });

    test('normalizes invalid effort and breaks read_file + read_url combination', () async {
      late List<String> argv;
      late Map<String, Object?> settingsJson;
      final ai = Antigravity(
        grant: grant,
        model: '${AntigravityModels.prefix}gemini-4-neon',
        now: () => at,
        start: (exe, args, {workingDirectory, runInShell = false}) async {
          argv = args;
          final settingsFile = args[args.indexOf('--settings') + 1];
          settingsJson = jsonDecode(File(settingsFile).readAsStringSync()) as Map<String, Object?>;
          return _FakeProcess(
            _lines([
              {
                'event': 'result',
                'result': {
                  'status': 'SUCCESS',
                  'structured_output': {'name': 'ok'},
                },
              },
            ]),
          );
        },
      );
      await ai.ask(
        system: 's',
        content: [
          {
            'type': 'document',
            'source': {
              'type': 'base64',
              'media_type': 'application/pdf',
              'data': base64Encode([1, 2, 3]),
            },
          },
        ],
        schema: object({'name': string()}),
        web: true,
        effort: '--dangerously-skip-permissions',
      );
      expect(argv, containsAllInOrder(['--model', 'gemini-4-neon-medium']));
      expect(argv, containsAllInOrder(['--effort', 'medium']));
      expect(argv, isNot(contains('--dangerously-skip-permissions')));
      final perms = settingsJson['permissions'] as Map<String, Object?>;
      expect(perms['deny'], isNot(contains('read_file(*)')));
      expect(perms['deny'], contains('read_url(*)'));
      expect(perms.containsKey('allow'), isFalse);
    });

    test('locate ignores empty LOCALAPPDATA and HOME values', () {
      const cli = AntigravityCli();
      final env = {'LOCALAPPDATA': '', 'HOME': '', 'PATH': ''};
      expect(cli.extraDirs(env), isEmpty);
    });

    test('locate finds agy in platform install directory', () async {
      final tmp = await Directory.systemTemp.createTemp('udyoga-agy-locate-');
      try {
        final sep = Platform.pathSeparator;
        final bin = Platform.isWindows
            ? Directory('${tmp.path}${sep}agy${sep}bin')
            : Directory('${tmp.path}$sep.antigravity${sep}bin');
        await bin.create(recursive: true);
        final exeName = Platform.isWindows ? 'agy.exe' : 'agy';
        final exe = File('${bin.path}$sep$exeName');
        await exe.writeAsString('');
        final env = Platform.isWindows
            ? {'LOCALAPPDATA': tmp.path, 'PATH': ''}
            : {'HOME': tmp.path, 'PATH': ''};
        expect(const AntigravityCli().locate(environment: env), exe.path);
      } finally {
        await tmp.delete(recursive: true);
      }
    });
  });
}
