import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

/// The target every Citadel service reports a client's failures under. The
/// ingest accepts it without the operator declaring it (00-10 ARM-6).
const String citadelServiceArmTarget = 'citadel';

/// Reads a client project's ARM ingest key, or null when it has none — a
/// project without ARM is not reported into, which is not an error.
typedef CitadelArmKeyReader = Future<String?> Function(String projectId);

/// Sends a Citadel service's own failure into the **affected client's** ARM,
/// through the same public ingest a client's own servers use (00-10 ARM-6).
///
/// The client is told when the platform it pays for failed on its behalf,
/// in the same place as its own application's failures, under target
/// `citadel` and tag `citadel.service`. A failure that belongs to no client
/// is not reported here: Citadel is not a client of itself, and those stay in
/// Cloud Logging / Error Reporting.
///
/// The reporter never fails the request it reports on:
/// - [report] queues and returns at once; it never throws and never awaits
///   the network.
/// - The queue is bounded ([maxPending]); when full, a report is dropped and
///   counted rather than held.
/// - Each send is bounded by [timeout].
/// - The same failure (project, operation, error type, first line of the
///   message) is sent once per [dedupeWindow]; repeats are counted, not sent.
class CitadelServiceArmReporter {
  CitadelServiceArmReporter({
    required this.service,
    required this.ingestUrl,
    required CitadelArmKeyReader keyFor,
    http.Client? httpClient,
    this.environment = 'production',
    this.release,
    this.timeout = const Duration(seconds: 3),
    this.maxPending = 50,
    this.dedupeWindow = const Duration(minutes: 5),
    this.keyCacheDuration = const Duration(minutes: 5),
    DateTime Function()? clock,
    void Function(String line)? log,
    Random? random,
  }) : _keyFor = keyFor,
       _http = httpClient ?? http.Client(),
       _clock = clock ?? (() => DateTime.now().toUtc()),
       _log = log ?? ((String _) {}),
       _random = random ?? Random.secure();

  /// The Citadel service reporting, e.g. `platform-api`, `conduit-ingest`.
  final String service;

  /// The ARM ingest's base address, e.g. `https://arm-ingest-….run.app`.
  final Uri ingestUrl;
  final String environment;
  final String? release;
  final Duration timeout;
  final int maxPending;
  final Duration dedupeWindow;
  final Duration keyCacheDuration;

  final CitadelArmKeyReader _keyFor;
  final http.Client _http;
  final DateTime Function() _clock;
  final void Function(String line) _log;
  final Random _random;

  final Queue<_Pending> _queue = Queue<_Pending>();
  final Map<String, DateTime> _lastSent = <String, DateTime>{};
  final Map<String, ({String? key, DateTime expiresAt})> _keys =
      <String, ({String? key, DateTime expiresAt})>{};
  Future<void>? _draining;

  int _sent = 0;
  int _dropped = 0;
  int _deduplicated = 0;
  int _failed = 0;

  /// Captures accepted by the ingest.
  int get sent => _sent;

  /// Reports dropped because the queue was full.
  int get dropped => _dropped;

  /// Reports not sent because the same failure was sent within the window.
  int get deduplicated => _deduplicated;

  /// Sends that failed, timed out, or were refused; and projects with no key.
  int get failed => _failed;

  /// Queues a report of [error] for [projectId]. Returns whether it was
  /// queued. Never throws.
  bool report({
    required String projectId,
    required Object error,
    StackTrace? stackTrace,
    required String operation,
    String? message,
    String severity = 'serious',
    Map<String, String> tags = const <String, String>{},
  }) {
    try {
      final String errorType = _errorType(error);
      final String text = (message ?? '$error').trim();
      final String firstLine = text.split('\n').first;
      final String dedupeKey = '$projectId|$operation|$errorType|$firstLine';
      final DateTime now = _clock();
      _lastSent.removeWhere(
        (_, DateTime at) => now.difference(at) >= dedupeWindow,
      );
      if (_lastSent.containsKey(dedupeKey)) {
        _deduplicated++;
        return false;
      }
      if (_queue.length >= maxPending) {
        _dropped++;
        return false;
      }
      _lastSent[dedupeKey] = now;
      _queue.add(
        _Pending(
          projectId: projectId,
          occurredAt: now,
          body: <String, Object?>{
            'target': citadelServiceArmTarget,
            'captureId': _captureId(),
            'occurredAt': now.toIso8601String(),
            'source': 'dart',
            'severity': severity,
            'category': 'exception',
            'feature': service,
            'operation': _bounded(operation, 120),
            'message': _bounded(text, 4000),
            'errorType': _bounded(errorType, 200),
            'stackTrace': _bounded('${stackTrace ?? ''}', 16000),
            'sessionId': 'citadel-$service',
            'handled': true,
            'context': <String, Object?>{'service': service},
            'tags': <String, String>{...tags, 'citadel.service': service},
            'breadcrumbs': const <Object?>[],
            'environment': environment,
            'appVersion': ?release,
          },
        ),
      );
      _draining ??= _drain().whenComplete(() => _draining = null);
      return true;
    } on Object catch (failure) {
      _log('ARM report for $projectId could not be queued: $failure');
      return false;
    }
  }

  /// Completes when everything queued so far has been sent or given up on.
  Future<void> flush() async {
    while (_draining != null) {
      await _draining;
    }
  }

  /// Closes the HTTP client this reporter created or was given.
  void close() => _http.close();

  Future<void> _drain() async {
    while (_queue.isNotEmpty) {
      final _Pending next = _queue.removeFirst();
      try {
        await _send(next).timeout(timeout);
      } on Object catch (failure) {
        _failed++;
        _log('ARM report for ${next.projectId} was not delivered: $failure');
      }
    }
  }

  Future<void> _send(_Pending pending) async {
    final String? key = await _key(pending.projectId);
    if (key == null) {
      // A client without ARM: nowhere to say it. Not retried.
      _failed++;
      return;
    }
    final http.Response response = await _http.post(
      ingestUrl.replace(
        path: '${ingestUrl.path.replaceAll(RegExp(r'/+$'), '')}/v1/captures',
      ),
      headers: <String, String>{
        'content-type': 'application/json',
        'x-citadel-client': pending.projectId,
        'x-arm-key': key,
      },
      body: jsonEncode(<Object?>[pending.body]),
    );
    if (response.statusCode >= 200 && response.statusCode < 300) {
      _sent++;
      return;
    }
    if (response.statusCode == 401 || response.statusCode == 403) {
      // A rotated key: read it again next time rather than in an hour.
      _keys.remove(pending.projectId);
    }
    throw StateError('the ARM ingest answered ${response.statusCode}');
  }

  Future<String?> _key(String projectId) async {
    final DateTime now = _clock();
    final cached = _keys[projectId];
    if (cached != null && cached.expiresAt.isAfter(now)) return cached.key;
    final String? key = (await _keyFor(projectId))?.trim();
    final String? usable = key == null || key.isEmpty ? null : key;
    _keys[projectId] = (key: usable, expiresAt: now.add(keyCacheDuration));
    return usable;
  }

  String _captureId() => List<String>.generate(
    24,
    (_) => _random.nextInt(16).toRadixString(16),
  ).join();
}

class _Pending {
  const _Pending({
    required this.projectId,
    required this.occurredAt,
    required this.body,
  });

  final String projectId;
  final DateTime occurredAt;
  final Map<String, Object?> body;
}

String _errorType(Object error) {
  final String type = error.runtimeType.toString();
  return type.startsWith('_') ? type.substring(1) : type;
}

String _bounded(String value, int max) =>
    value.length <= max ? value : value.substring(0, max);
