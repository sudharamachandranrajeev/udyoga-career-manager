import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'ai.dart';
import 'json.dart';
import 'schema.dart';
import 'subscription.dart';

const antigravityInstallPage = 'https://antigravity.google/docs/getting-started';

final _shellMeta = RegExp(r'[&|<>^%!"\r\n]');
final _modelSlugRe = RegExp(r'^[a-z0-9._-]+$');

/// The user's own Antigravity CLI (`agy`), Google's terminal agent, which
/// Udyoga runs to use their Google / Gemini subscription.
class AntigravityCli extends SubscriptionCli {
  const AntigravityCli();

  @override
  String get app => 'Antigravity CLI';
  @override
  String get plan => 'Google / Gemini';
  @override
  String get maker => 'Google';
  @override
  String get plans => 'Google AI Pro, Ultra, Workspace or Free (via Antigravity)';
  @override
  String get installPage => antigravityInstallPage;
  @override
  String get command => 'agy';
  @override
  List<String> get signInArgs => const ['login'];

  @override
  List<String> extraDirs(Map<String, String> env) => [
    if (Platform.isWindows) ...[
      if (env['LOCALAPPDATA'] case final local? when local.isNotEmpty) '$local\\agy\\bin',
    ] else ...[
      if (env['HOME'] case final home? when home.isNotEmpty) ...[
        '$home/.antigravity/bin',
        '$home/.local/share/agy/bin',
      ],
    ],
  ];

  /// Runs `agy login --status`, which exits with 0 when signed in and prints
  /// "Signed in as user@example.com (Google OAuth).".
  @override
  Future<CliAuth> status(String exe, {StartProcess start = startProcess}) async {
    if (runsInShell(exe) && _shellMeta.hasMatch(exe)) {
      throw AiException('Antigravity CLI path contains unsupported shell characters.');
    }
    final p = await start(exe, const ['login', '--status'], runInShell: runsInShell(exe));
    p.stdin.close().ignore();
    final out = p.stdout.transform(utf8.decoder).join();
    final err = p.stderr.transform(utf8.decoder).join();
    final code = await p.exitCode.timeout(
      const Duration(seconds: 30),
      onTimeout: () {
        p.kill();
        throw AiException('Antigravity CLI did not answer in time.');
      },
    );
    final said = '${await out}\n${await err}';
    final notSignedIn = RegExp(r'\bnot\s+signed\s+in\b', caseSensitive: false).hasMatch(said);
    final loggedIn =
        code == 0 && !notSignedIn && RegExp(r'\bsigned in\b', caseSensitive: false).hasMatch(said);
    final accountMatch = RegExp(r'\bsigned in as\s+([^\s(]+)', caseSensitive: false).firstMatch(said);
    return (
      loggedIn: loggedIn,
      subscription: loggedIn && !RegExp(r'\bapi ?key\b', caseSensitive: false).hasMatch(said),
      account: accountMatch?.group(1)?.trim() ?? '',
    );
  }
}

/// Asks Gemini through the user's Antigravity CLI (`agy`) using NDJSON
/// streaming on stdin/stdout, so requests count against their Google / Gemini
/// plan. Every answer is JSON checked against the schema. `agy` runs in an
/// empty temp folder with `--sandbox` and temporary deny rules for commands,
/// file writes, MCP servers, browser execution and unsandboxed commands.
class Antigravity implements Ai {
  Antigravity({required this.grant, required this.model, StartProcess? start, DateTime Function()? now})
    : _start = start ?? startProcess,
      _now = now ?? DateTime.now;

  final SubscriptionGrant grant;

  /// With [AntigravityModels.prefix].
  @override
  final String model;
  final StartProcess _start;
  final DateTime Function() _now;

  static const _limit = Duration(minutes: 15);

  /// Normalizes [effort] once so callers cannot inject arbitrary CLI flags.
  static String _safeEffort(String effort) =>
      const {'low', 'medium', 'high'}.contains(effort) ? effort : 'medium';

  /// Resolves the `agy models` slug for [model] and normalized [safeEffort],
  /// or null for [AntigravityModels.standard] (which uses `agy`'s default model).
  String? _modelSlug(String safeEffort) {
    if (model == AntigravityModels.standard) return null;
    final base = model.replaceFirst(AntigravityModels.prefix, '');
    final slug = RegExp(r'-(low|medium|high|xhigh)$').hasMatch(base) ? base : '$base-$safeEffort';
    if (!_modelSlugRe.hasMatch(slug)) {
      throw AiException('Invalid Gemini model name. Choose another in Settings.');
    }
    return slug;
  }

  /// The arguments for one request; the prompt comes on stdin as NDJSON.
  List<String> arguments({required String schemaFile, required String settingsFile, required String effort}) {
    final safeEffort = _safeEffort(effort);
    final slug = _modelSlug(safeEffort);
    return [
      '--input-format',
      'stream-json',
      '--output-format',
      'stream-json',
      '--json-schema',
      schemaFile,
      '--settings',
      settingsFile,
      if (slug != null) ...['--model', slug],
      '--effort',
      safeEffort,
      '--disable-slash-commands',
      '--sandbox',
    ];
  }

  @override
  Future<AiResult> ask({
    required String system,
    required List<Json> content,
    required Json schema,
    bool web = false,
    int searches = 8,
    String effort = 'high',
    int maxTokens = 32000,
    void Function(String status)? onProgress,
  }) async {
    if (!grant.activeAt(_now())) throw AiException(subscriptionExpired('Google / Gemini'));
    final dir = await Directory.systemTemp.createTemp('udyoga-agy-');
    Process? proc;
    Future<String>? errFuture;
    var exited = false;
    try {
      final schemaFile = '${dir.path}${Platform.pathSeparator}schema.json';
      final settingsFile = '${dir.path}${Platform.pathSeparator}settings.json';
      final inShell = runsInShell(grant.exe);
      if (inShell &&
          (_shellMeta.hasMatch(grant.exe) ||
              _shellMeta.hasMatch(schemaFile) ||
              _shellMeta.hasMatch(settingsFile))) {
        throw AiException('Antigravity CLI path contains unsupported shell characters.');
      }

      final prompt = StringBuffer();
      var documents = 0;
      for (final b in content) {
        switch (b['type']) {
          case 'text':
            prompt.writeln(str(b['text']));
          case 'document':
            final name = 'document-${++documents}.pdf';
            await File('${dir.path}${Platform.pathSeparator}$name')
                .writeAsBytes(base64Decode(str(obj(b['source'])['data'])));
            prompt.writeln('<document file="$name">Read this PDF with the view_file tool.</document>');
          case 'image':
            final source = obj(b['source']);
            final ext = str(source['media_type']).endsWith('jpeg') ? 'jpg' : 'png';
            final name = 'image-${++documents}.$ext';
            await File('${dir.path}${Platform.pathSeparator}$name')
                .writeAsBytes(base64Decode(str(source['data'])));
            prompt.writeln('<image file="$name">Look at this image with the view_file tool.</image>');
        }
      }

      // Break the local-file-read + URL-exfiltration combination: when files are
      // attached, deny read_url(*); when no files are attached, deny read_file(*).
      final allowWeb = web && documents == 0;
      await File(schemaFile).writeAsString(jsonEncode(schema));
      await File(settingsFile).writeAsString(
        jsonEncode({
          'permissions': {
            'deny': [
              'command(*)',
              'write_file(*)',
              'mcp(*)',
              'execute_url(*)',
              'unsandboxed(*)',
              if (documents == 0) 'read_file(*)',
              if (!allowWeb) 'read_url(*)',
            ],
            if (allowWeb) 'allow': ['read_url(*)'],
          },
        }),
      );

      final wrappedPrompt = StringBuffer()
        ..writeln('<instructions>')
        ..writeln(system)
        ..writeln(
          allowWeb
              ? 'Research with search_web and read_url_content as needed (about $searches searches at most), '
                    'then give your complete answer in the required structured form.'
              : 'Answer from what is given here; do not run commands or browse the web. Give your answer in '
                    'the required structured form.',
        )
        ..writeln('</instructions>')
        ..writeln()
        ..write(prompt);

      final p = await _start(
        grant.exe,
        arguments(schemaFile: schemaFile, settingsFile: settingsFile, effort: effort),
        workingDirectory: dir.path,
        runInShell: inShell,
      );
      proc = p;
      p.stdin.writeln(
        jsonEncode({
          'event': 'user',
          'message': {'content': wrappedPrompt.toString()},
        }),
      );
      await p.stdin.close();
      errFuture = p.stderr.transform(const Utf8Decoder(allowMalformed: true)).join().catchError((_) => '');
      final read = <Source>[];
      Json? result;
      await for (final line
          in p.stdout
              .transform(const Utf8Decoder(allowMalformed: true))
              .transform(const LineSplitter())
              .timeout(
                _limit,
                onTimeout: (sink) {
                  p.kill();
                  sink.addError(AiException('Antigravity CLI took too long. Try again.', retryable: true));
                  sink.close();
                },
              )) {
        final e = decodeObject(line);
        switch (str(e['event'])) {
          case 'step_update':
            final step = obj(e['step_update']);
            switch (str(step['step_type'])) {
              case 'agent_response':
                onProgress?.call('Writing up…');
              case 'tool':
                final info = obj(step['tool_info']);
                final tool = str(step['tool_name']).isNotEmpty ? str(step['tool_name']) : str(info['name']);
                final params = obj(info['parameters']);
                switch (tool) {
                  case 'search_web':
                    final q = str(params['query']);
                    if (q.isNotEmpty) onProgress?.call('Searching: $q');
                  case 'read_url_content':
                    final url = str(params['Url']).isNotEmpty ? str(params['Url']) : str(params['url']);
                    final host = Uri.tryParse(url)?.host ?? '';
                    onProgress?.call('Reading ${host.isEmpty ? 'a page' : host}');
                    if (url.startsWith('http')) read.add((title: host, url: url));
                  case 'view_file':
                    onProgress?.call('Reading the document…');
                }
            }
          case 'result':
            result = obj(e['result']);
        }
      }
      await p.exitCode;
      exited = true;
      return _answer(result, schema, read, await errFuture);
    } finally {
      if (proc != null && !exited) {
        proc.kill();
        await proc.exitCode.timeout(const Duration(seconds: 3), onTimeout: () => -1).catchError((_) => -1);
      }
      if (errFuture != null) {
        await errFuture.timeout(const Duration(seconds: 1), onTimeout: () => '').catchError((_) => '');
      }
      await dir.delete(recursive: true).catchError((_) => dir);
    }
  }

  AiResult _answer(Json? result, Json schema, List<Source> read, String stderr) {
    if (result == null) {
      final why = lastLine(stderr);
      if (RegExp(r'log ?in|sign ?in|auth|401', caseSensitive: false).hasMatch(why)) {
        throw AiException(
          'Antigravity CLI is not signed in. Reconnect your Google / Gemini subscription in Settings.',
        );
      }
      throw AiException(
        why.isEmpty
            ? 'Antigravity CLI stopped without an answer. Try again.'
            : 'Antigravity CLI stopped: $why',
        retryable: true,
      );
    }
    if (str(result['status']) != 'SUCCESS') {
      final said = str(result['error']).isNotEmpty ? str(result['error']) : str(result['status']);
      if (RegExp(r'log ?in|sign ?in|auth|401', caseSensitive: false).hasMatch(said)) {
        throw AiException(
          'Antigravity CLI is not signed in. Reconnect your Google / Gemini subscription in Settings.',
        );
      }
      if (RegExp(r'quota|limit|429', caseSensitive: false).hasMatch(said)) {
        throw AiException('Your Google / Gemini plan\'s usage limit is reached for now. $said'.trim());
      }
      if (RegExp(r'invalid model|not recognized as a known model', caseSensitive: false).hasMatch(said)) {
        throw AiException(
          'That Gemini model is not available on your Antigravity plan. Choose another in Settings.',
        );
      }
      throw AiException('Antigravity CLI could not finish: $said', retryable: true);
    }
    final raw = result['structured_output'];
    final data = raw is Map ? raw.cast<String, Object?>() : _json(str(result['response']));
    if (data == null || violation(schema, data) != null) {
      throw AiException('Gemini answered in an unexpected form. Try again.', retryable: true);
    }
    return AiResult(data, sources: mergeSources(data, read));
  }

  static Json? _json(String text) {
    final start = text.indexOf('{'), end = text.lastIndexOf('}');
    if (start < 0 || end < start) return null;
    try {
      final v = jsonDecode(text.substring(start, end + 1));
      return v is Map ? v.cast<String, Object?>() : null;
    } on FormatException {
      return null;
    }
  }
}
