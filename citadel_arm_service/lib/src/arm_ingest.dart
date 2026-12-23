import 'dart:convert';
import 'dart:io' show stderr;

import 'package:arm_tooling_core/arm_tooling_core.dart';
import 'package:crypto/crypto.dart';

import 'arm_alert_settings.dart';
import 'arm_private_service.dart';
import 'arm_project_router.dart';
import 'arm_service_models.dart'
    show
        ArmServiceErrorCode,
        ArmTicketAuthorKind,
        ArmTicketRecord,
        ArmTicketStatus,
        ArmTicketUpdate;

/// ARM's public ingest: evidence from a client's browser or server, into that
/// client's own `citadel-arm`.
///
/// Decided 23/09/26. One service in `citadel-platform`, shared by every client
/// — the shape Conduit's ingest already has — called with a **client ID** (the
/// Citadel project id) and an **ARM ingest key**. Nothing a client runs ever
/// writes Firestore itself: the rules on `armIssues` and `armCases` stay
/// `if false`, and this service writes under its own identity, granted on
/// `citadel-arm` and no other database.
///
/// **The fingerprint is computed here, not by the client.** Every client sends
/// what it saw — feature, operation, error type, message, stack — and this
/// service groups it with `tooling_core`, the reference. Clients can therefore
/// never disagree about what one fault is, however many languages they are
/// written in. The conformance set in `arm/contract` still holds each client's
/// own copy to the reference, for the client-side repeat suppression they do
/// before sending.
///
/// **Write-only.** The key ships in a web page and anyone can read it, so it
/// unlocks nothing that returns a client's evidence. Operator reads stay on the
/// private evidence service, behind the Platform API.

/// Where a capture came from. Recorded on the case; drives the stack
/// normalisation below.
enum ArmCaptureSource { web, node, php, dart, flutter, otlp }

/// A capture as a client sent it, validated.
final class ArmIngestCapture {
  const ArmIngestCapture({
    required this.captureId,
    required this.occurredAt,
    required this.source,
    required this.severity,
    required this.category,
    required this.feature,
    required this.operation,
    required this.message,
    required this.errorType,
    required this.stackTrace,
    required this.sessionId,
    required this.handled,
    required this.context,
    required this.tags,
    required this.breadcrumbs,
    this.errorName,
    this.errorData,
    this.recoverySnapshot,
    this.appVersion,
    this.buildNumber,
    this.releaseChannel,
    this.environment,
    this.target = armDefaultTarget,
  });

  /// Which of the project's ARM targets (an app, a site, a server) sent it.
  /// A capture that names none belongs to the project's `default` target,
  /// which setup creates — so every capture is attributed to one target.
  final String target;

  /// The client's own id for this capture. A retry sends the same one, and
  /// the case id is derived from it, so a batch delivered twice records once.
  final String captureId;
  final DateTime occurredAt;
  final ArmCaptureSource source;
  final ArmSeverity severity;
  final String category;
  final String feature;
  final String operation;
  final String message;
  final String errorType;
  final String stackTrace;
  final String sessionId;
  final bool handled;
  final Map<String, dynamic> context;
  final Map<String, dynamic> tags;
  final List<ArmBreadcrumb> breadcrumbs;
  final String? errorName;
  final Map<String, dynamic>? errorData;

  /// What the app could reconstruct its state from — the Flutter SDK's
  /// recovery snapshot, sanitised like every other map.
  final Map<String, dynamic>? recoverySnapshot;
  final String? appVersion;
  final String? buildNumber;
  final String? releaseChannel;
  final String? environment;
}

/// The answer to `GET /v1/config`.
final class ArmIngestClientConfig {
  const ArmIngestClientConfig({
    required this.evidenceReady,
    required this.tickets,
    required this.target,
    required this.targetKnown,
    this.evidenceRefusal,
  });

  final bool evidenceReady;
  final String? evidenceRefusal;
  final bool tickets;
  final String target;
  final bool targetKnown;

  Map<String, Object?> toJson() => <String, Object?>{
    'evidence': evidenceReady ? 'ready' : 'notSetUp',
    if (evidenceRefusal != null) 'evidenceReason': evidenceRefusal,
    'tickets': tickets,
    'target': target,
    'targetKnown': targetKnown,
  };
}

/// Why a batch was refused, with the HTTP status the handler answers.
final class ArmIngestRejection implements Exception {
  const ArmIngestRejection(this.status, this.code, this.message);

  final int status;
  final String code;
  final String message;

  @override
  String toString() => 'ArmIngestRejection($status $code): $message';
}

const int armIngestMaxBatch = 20;

/// The target a capture that names none belongs to. Created with the key.
const String armDefaultTarget = 'default';

/// The target Citadel's own services report a client's failures under
/// (ARM-6). Always accepted: it is not declared by the operator.
const String armCitadelTarget = 'citadel';

/// A target id: lower-case letters, digits and `-`, 3–40 long.
final RegExp armTargetIdPattern = RegExp(r'^[a-z0-9][a-z0-9-]{2,39}$');
const int armIngestMaxBodyBytes = 512 * 1024;
const int _maxStackLength = 16000;
const int _maxMessageLength = 4000;
const int _maxBreadcrumbs = 50;

/// Parses a batch body: a JSON array of captures.
List<ArmIngestCapture> parseArmIngestBatch(Object? decoded, {DateTime? now}) {
  if (decoded is! List) {
    throw const ArmIngestRejection(
      400,
      'invalidArgument',
      'The body must be a JSON array of captures.',
    );
  }
  if (decoded.isEmpty) {
    throw const ArmIngestRejection(400, 'invalidArgument', 'The batch is empty.');
  }
  if (decoded.length > armIngestMaxBatch) {
    throw const ArmIngestRejection(
      413,
      'payloadTooLarge',
      'At most $armIngestMaxBatch captures per batch.',
    );
  }
  final DateTime received = (now ?? DateTime.now()).toUtc();
  return <ArmIngestCapture>[
    for (var i = 0; i < decoded.length; i += 1)
      _parseCapture(decoded[i], 'captures[$i]', received),
  ];
}

ArmIngestCapture _parseCapture(Object? raw, String at, DateTime received) {
  if (raw is! Map) {
    throw ArmIngestRejection(400, 'invalidArgument', '$at must be an object.');
  }
  final map = Map<String, Object?>.from(raw);

  String required(String key, {int max = 200}) {
    final Object? value = map[key];
    if (value is! String || value.trim().isEmpty) {
      throw ArmIngestRejection(400, 'invalidArgument', '$at.$key is required.');
    }
    final String text = value.trim();
    return text.length <= max ? text : text.substring(0, max);
  }

  String? optional(String key, {int max = 200}) {
    final Object? value = map[key];
    if (value == null) return null;
    if (value is! String) {
      throw ArmIngestRejection(400, 'invalidArgument', '$at.$key must be a string.');
    }
    final String text = value.trim();
    if (text.isEmpty) return null;
    return text.length <= max ? text : text.substring(0, max);
  }

  Map<String, dynamic>? object(String key) {
    final Object? value = map[key];
    if (value == null) return null;
    if (value is! Map) {
      throw ArmIngestRejection(400, 'invalidArgument', '$at.$key must be an object.');
    }
    return sanitizeArmMap(Map<String, dynamic>.from(value));
  }

  final String captureId = required('captureId', max: 64);
  if (!RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(captureId)) {
    throw ArmIngestRejection(
      400,
      'invalidArgument',
      '$at.captureId must be 1–64 letters, digits, "-" or "_".',
    );
  }

  final DateTime? parsedAt = DateTime.tryParse(required('occurredAt', max: 40));
  if (parsedAt == null) {
    throw ArmIngestRejection(400, 'invalidArgument', '$at.occurredAt must be ISO 8601.');
  }
  // A client clock can be anything. Kept when plausible, otherwise the time it
  // arrived: a case dated next year sorts above every real incident.
  final DateTime occurredAt = parsedAt.toUtc().isAfter(
        received.add(const Duration(minutes: 5)),
      ) ||
      parsedAt.toUtc().isBefore(received.subtract(const Duration(days: 7)))
      ? received
      : parsedAt.toUtc();

  final String sourceName = optional('source', max: 20) ?? 'web';
  final ArmCaptureSource source = ArmCaptureSource.values.firstWhere(
    (ArmCaptureSource s) => s.name == sourceName,
    orElse: () => throw ArmIngestRejection(
      400,
      'invalidArgument',
      '$at.source must be one of ${ArmCaptureSource.values.map((s) => s.name).join(', ')}.',
    ),
  );

  final String severityName = optional('severity', max: 20) ?? 'low';
  final ArmSeverity severity = ArmSeverity.values.firstWhere(
    (ArmSeverity s) => s.wireName == severityName,
    orElse: () => throw ArmIngestRejection(
      400,
      'invalidArgument',
      '$at.severity must be one of ${ArmSeverity.values.map((s) => s.wireName).join(', ')}.',
    ),
  );

  final Object? handled = map['handled'];
  if (handled != null && handled is! bool) {
    throw ArmIngestRejection(400, 'invalidArgument', '$at.handled must be a boolean.');
  }

  final Object? rawCrumbs = map['breadcrumbs'];
  if (rawCrumbs != null && rawCrumbs is! List) {
    throw ArmIngestRejection(400, 'invalidArgument', '$at.breadcrumbs must be an array.');
  }
  final List<ArmBreadcrumb> breadcrumbs = <ArmBreadcrumb>[
    for (final Object? crumb in (rawCrumbs as List? ?? const <Object?>[])
        .reversed
        .take(_maxBreadcrumbs)
        .toList()
        .reversed)
      if (_breadcrumb(crumb) case final ArmBreadcrumb parsed) parsed,
  ];

  final Object? rawStack = map['stackTrace'];
  final String stackTrace = rawStack is String
      ? (rawStack.length <= _maxStackLength
            ? rawStack
            : rawStack.substring(0, _maxStackLength))
      : '';
  final Object? rawMessage = map['message'];
  final String message = rawMessage is String
      ? (rawMessage.length <= _maxMessageLength
            ? rawMessage
            : rawMessage.substring(0, _maxMessageLength))
      : '';

  return ArmIngestCapture(
    captureId: captureId,
    occurredAt: occurredAt,
    source: source,
    severity: severity,
    category: optional('category', max: 60) ?? 'exception',
    feature: required('feature', max: 120),
    operation: required('operation', max: 120),
    message: message,
    errorType: required('errorType', max: 200),
    stackTrace: stackTrace,
    sessionId: required('sessionId', max: 128),
    handled: handled as bool? ?? false,
    context: object('context') ?? <String, dynamic>{},
    tags: object('tags') ?? <String, dynamic>{},
    breadcrumbs: breadcrumbs,
    errorName: optional('errorName', max: 200),
    errorData: object('errorData'),
    recoverySnapshot: object('recoverySnapshot'),
    appVersion: optional('appVersion', max: 60),
    buildNumber: optional('buildNumber', max: 60),
    releaseChannel: optional('releaseChannel', max: 60),
    environment: optional('environment', max: 60),
    target: _target(optional('target', max: 40), at),
  );
}

String _target(String? raw, String at) {
  if (raw == null) return armDefaultTarget;
  if (!armTargetIdPattern.hasMatch(raw)) {
    throw ArmIngestRejection(
      400,
      'invalidArgument',
      '$at.target must be 3–40 lower-case letters, digits or "-".',
    );
  }
  return raw;
}

/// A breadcrumb that does not parse is dropped, not refused: the capture it
/// travels with is the evidence, and one malformed crumb is not a reason to
/// lose it.
ArmBreadcrumb? _breadcrumb(Object? raw) {
  if (raw is! Map) return null;
  final Object? message = raw['message'];
  final DateTime? at = raw['timestamp'] is String
      ? DateTime.tryParse(raw['timestamp'] as String)
      : null;
  if (message is! String || message.isEmpty || at == null) return null;
  final Object? level = raw['level'];
  final Object? category = raw['category'];
  final Object? data = raw['data'];
  return ArmBreadcrumb(
    message: message.length <= 500 ? message : message.substring(0, 500),
    level: level is String && level.isNotEmpty ? level : 'info',
    timestamp: at.toUtc(),
    category: category is String && category.isNotEmpty ? category : null,
    data: data is Map ? sanitizeArmMap(Map<String, dynamic>.from(data)) : null,
  );
}

/// The stack as the fingerprint sees it.
///
/// `tooling_core`'s normaliser was written for Dart stacks. A browser stack
/// defeats it in two ways that would split one fault into many issues, so a
/// web capture is prepared first — for grouping only; the case keeps the stack
/// exactly as sent:
///
/// - V8 opens a stack with `TypeError: <message>`. The message is normalised
///   (numbers become `<n>`) but this copy of it is not, so "order 9817" and
///   "order 1042" would be two issues. The line is dropped.
/// - A frame's URL can carry the page's query string; it is dropped.
/// - Bundlers put a content hash in chunk names (`page-3f9a1c.js`,
///   `main.8e2a1b4c.js`), which changes on every deploy. The hash is dropped,
///   so a fault survives a release as the same issue — which is what release
///   health needs to say whether a release fixed it.
String armFingerprintStack(ArmIngestCapture capture) {
  if (capture.source == ArmCaptureSource.php) {
    // PHP names a frame `src/Booking.php(118): App\Booking->confirm()`. The
    // reference strips a Dart or V8 `:line:column` but not PHP's `(line)`,
    // so any edit above the fault would make it a new issue — and every
    // deploy is an edit. The line goes, for grouping only.
    //
    // A frame's call arguments go too: `getTraceAsString()` prints them where
    // `zend.exception_ignore_args` is off, so `confirm(4412)` and
    // `confirm(4413)` would be two issues. `arm-php` never sends them; an
    // older or hand-written sender might.
    return capture.stackTrace
        .replaceAllMapped(
          RegExp(r'(\.(?:php|phtml|inc))\(\d+\)'),
          (Match m) => m[1]!,
        )
        .replaceAllMapped(
          RegExp(r'^(#\d+ .*?(?:->|::)?[A-Za-z_\x80-\uffff][\w\x80-\uffff]*)\(.*\)$', multiLine: true),
          (Match m) => '${m[1]}()',
        );
  }
  if (capture.source == ArmCaptureSource.otlp) {
    // Whatever language exported it. Line numbers go in each runtime's own
    // spelling — Python's `line 42,`, Java's `(Order.java:42)`, Go's
    // `order.go:42` — for the reason PHP's do above.
    //
    // And any line that repeats the message: a Python traceback ends with
    // `CardDeclined: Card declined for invoice 881`, and Java's first line is
    // `Exception: <message>` — the message normalised for grouping, this copy
    // of it not, so every invoice number would be its own issue. Seen in
    // production, 23/09/26.
    final String message = capture.message.trim();
    return capture.stackTrace
        .split('\n')
        .where((String line) => message.length < 4 || !line.contains(message))
        .join('\n')
        .replaceAllMapped(RegExp(r', line \d+'), (_) => '')
        .replaceAllMapped(
          RegExp(r'(\.(?:java|kt|scala|cs|go|py|rb|php|js|ts|mjs|cjs)):\d+(?::\d+)?'),
          (Match m) => m[1]!,
        )
        .replaceAllMapped(RegExp(r'\+0x[0-9a-f]+'), (_) => '');
  }
  if (capture.source != ArmCaptureSource.web &&
      capture.source != ArmCaptureSource.node) {
    return capture.stackTrace;
  }
  final List<String> lines = capture.stackTrace.split('\n');
  if (lines.isNotEmpty) {
    final String first = lines.first.trim();
    if (first == capture.errorType ||
        first.startsWith('${capture.errorType}:') ||
        (capture.errorName != null && first.startsWith('${capture.errorName}:'))) {
      lines.removeAt(0);
    }
  }
  return lines
      .map(
        (String line) => line
            // A frame's URL with its query: the page an inline script ran
            // on, carrying whatever that visitor's address carried. `arm-web`
            // strips it before sending; this keeps an older or hand-written
            // sender from splitting one fault by query string.
            .replaceAllMapped(
              RegExp(r'(\b(?:https?|file)://[^\s?#()]+)[?#][^\s()]*?(:\d+:\d+|:\d+)?(?=[\s)]|$)'),
              (Match m) => '${m[1]}${m[2] ?? ''}',
            )
            .replaceAllMapped(
              RegExp(r'([-.])[0-9a-f]{6,}(\.m?js)', caseSensitive: false),
              (Match m) => m[2]!,
            ),
      )
      .join('\n');
}

/// `ARM-yyyymmdd-XXXXXXXX`, the format `tooling_core` issues, derived from the
/// client and its capture id so a redelivered capture lands on the same case.
String armIngestCaseId(String clientId, ArmIngestCapture capture) {
  final DateTime day = capture.occurredAt.toUtc();
  final String date =
      '${day.year.toString().padLeft(4, '0')}'
      '${day.month.toString().padLeft(2, '0')}'
      '${day.day.toString().padLeft(2, '0')}';
  final String suffix = sha1
      .convert(utf8.encode('$clientId\n${capture.captureId}'))
      .toString()
      .substring(0, 8)
      .toUpperCase();
  return 'ARM-$date-$suffix';
}

/// A capture turned into what `tooling_core` builds documents from.
ArmCaptureRequest armCaptureRequestFor(ArmIngestCapture capture) {
  final String fingerprint = buildArmFingerprint(
    feature: capture.feature,
    operation: capture.operation,
    errorType: capture.errorType,
    message: capture.message,
    stackTrace: StackTrace.fromString(armFingerprintStack(capture)),
  );
  return ArmCaptureRequest(
    severity: capture.severity,
    category: capture.category,
    feature: capture.feature,
    operation: capture.operation,
    message: capture.message,
    errorType: capture.errorType,
    stackTrace: capture.stackTrace,
    fingerprint: fingerprint,
    sessionId: capture.sessionId,
    breadcrumbs: capture.breadcrumbs,
    context: capture.context,
    // The target travels as a tag so the case, the issue's filters and every
    // reader that already shows tags carry it without a schema change.
    tags: <String, dynamic>{...capture.tags, 'arm.target': capture.target},
    errorName: capture.errorName,
    errorData: capture.errorData,
    recoverySnapshot: capture.recoverySnapshot,
    appVersion: capture.appVersion,
    buildNumber: capture.buildNumber,
    releaseChannel: capture.releaseChannel,
    environment: capture.environment,
    handled: capture.handled,
  );
}

/// The ingest key a client presents, checked against the registry.
abstract interface class ArmIngestKeyRegistry {
  /// True when [key] is the current ARM ingest key of [clientId].
  Future<bool> verify(String clientId, String key);

  /// The target ids the project has declared, or null when it declares none
  /// (a key issued before targets existed), which means only `default`.
  Future<Set<String>?> targetsOf(String clientId);
}

/// A key as it is compared and, once replaced, stored.
String armIngestKeyHash(String key) =>
    sha256.convert(utf8.encode(key)).toString();

/// Names a key without being any use as one. The Platform API derives the
/// same id, so a last use is matched to the key it was of.
String armIngestKeyId(String key) => armIngestKeyHash(key).substring(0, 16);

/// Notes that a client's key was just used to send something.
typedef ArmIngestKeyUseRecorder =
    Future<void> Function({
      required ArmProjectTarget target,
      required String keyId,
      required DateTime at,
    });

/// What one capture came to.
final class ArmIngestOutcome {
  const ArmIngestOutcome({
    required this.captureId,
    required this.caseId,
    required this.issueId,
    required this.duplicate,
    this.transition = ArmAlertTransition.repeated,
  });

  final String captureId;
  final String caseId;
  final String issueId;

  /// The case already existed: a redelivery, recorded once.
  final bool duplicate;

  /// What this capture meant for its issue, for alerting. Not told to the
  /// sender.
  final ArmAlertTransition transition;

  Map<String, Object?> toJson() => <String, Object?>{
    'captureId': captureId,
    'caseId': caseId,
    'issueId': issueId,
    'duplicate': duplicate,
  };
}

/// Writes one capture's case and issue into a client's `citadel-arm`.
abstract interface class ArmIngestStore {
  Future<ArmIngestOutcome> record({
    required ArmProjectTarget target,
    required String caseId,
    required ArmIngestCapture capture,
    required ArmCaptureRequest request,
    required DateTime receivedAt,
  });

  /// Writes [ticket] into the Helpdesk's collection unless a ticket with its
  /// id exists. Returns whether one did — a redelivery, recorded once.
  Future<bool> openTicket({
    required ArmProjectTarget target,
    required ArmTicketRecord ticket,
  });
}

/// A fixed one-minute window per client, per instance.
///
/// Per instance rather than global because the service scales to zero and has
/// no shared store to count in; the ceiling is therefore this times the
/// instance cap, which is the same arrangement Conduit's ingest makes.
final class ArmIngestRateLimiter {
  ArmIngestRateLimiter({required this.capturesPerMinute, DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final int capturesPerMinute;
  final DateTime Function() _clock;
  final Map<String, ({int minute, int count})> _windows =
      <String, ({int minute, int count})>{};

  bool admit(String clientId, int cost) {
    final int minute = _clock().millisecondsSinceEpoch ~/ 60000;
    final current = _windows[clientId];
    final int count = current == null || current.minute != minute ? 0 : current.count;
    if (count + cost > capturesPerMinute) return false;
    _windows[clientId] = (minute: minute, count: count + cost);
    if (_windows.length > 10000) {
      _windows.removeWhere((_, w) => w.minute != minute);
    }
    return true;
  }
}

/// The ingest, independent of HTTP.
final class ArmIngestService {
  ArmIngestService({
    required ArmIngestKeyRegistry keys,
    required ArmProjectRouter router,
    required ArmIngestStore store,
    required ArmIngestRateLimiter rateLimiter,
    ArmAlertSignal? alerts,
    ArmIngestKeyUseRecorder? keyUse,
    DateTime Function()? clock,
  }) : _alerts = alerts,
       _keyUse = keyUse,
       _keys = keys,
       _router = router,
       _store = store,
       _rateLimiter = rateLimiter,
       _clock = clock ?? (() => DateTime.now().toUtc());

  /// Absent where nobody is to be told: the local ingest, and tests.
  final ArmAlertSignal? _alerts;
  final ArmIngestKeyUseRecorder? _keyUse;
  final ArmIngestKeyRegistry _keys;
  final ArmProjectRouter _router;
  final ArmIngestStore _store;
  final ArmIngestRateLimiter _rateLimiter;
  final DateTime Function() _clock;

  Future<List<ArmIngestOutcome>> accept({
    required String? clientId,
    required String? key,
    required Object? body,
  }) async {
    final String client = clientId?.trim() ?? '';
    final String presented = key?.trim() ?? '';
    // One answer for an unknown client and a wrong key, so the endpoint cannot
    // be used to learn which client ids exist.
    const ArmIngestRejection unauthenticated = ArmIngestRejection(
      401,
      'unauthenticated',
      'The client ID and ARM ingest key do not match a client.',
    );
    if (!RegExp(r'^[a-z0-9][a-z0-9-]{1,62}$').hasMatch(client) || presented.isEmpty) {
      throw unauthenticated;
    }
    final DateTime now = _clock();
    final List<ArmIngestCapture> captures = parseArmIngestBatch(body, now: now);
    if (!await _keys.verify(client, presented)) {
      throw unauthenticated;
    }
    if (!_rateLimiter.admit(client, captures.length)) {
      throw const ArmIngestRejection(
        429,
        'resourceExhausted',
        'Too many captures for this client this minute. Retry later.',
      );
    }

    final Set<String> known = await _knownTargets(client);
    for (final ArmIngestCapture capture in captures) {
      if (!known.contains(capture.target)) {
        throw ArmIngestRejection(
          400,
          'unknownTarget',
          'This project has no ARM target "${capture.target}". Add it under '
          'ARM → Targets, or send without a target.',
        );
      }
    }

    final ArmProjectTarget target;
    try {
      target = await _router.resolve(client, offering: ArmRoutedOffering.evidence);
    } on ArmServiceException catch (error) {
      throw _rejectionFor(error);
    }

    final List<ArmIngestOutcome> outcomes = <ArmIngestOutcome>[];
    for (final ArmIngestCapture capture in captures) {
      try {
        outcomes.add(
          await _store.record(
            target: target,
            caseId: armIngestCaseId(client, capture),
            capture: capture,
            request: armCaptureRequestFor(capture),
            receivedAt: now,
          ),
        );
      } on ArmServiceException catch (error) {
        throw _rejectionFor(error);
      }
    }
    await Future.wait(<Future<void>>[
      _signal(client, outcomes),
      ?_keyUse?.call(target: target, keyId: armIngestKeyId(presented), at: now),
    ]);
    return outcomes;
  }

  /// A key used for something other than a capture: a ticket, or an exporter
  /// with nothing to report. A site whose only traffic is that still stops
  /// working when its key is revoked.
  Future<void> _noteKeyUse(String client, String key) async {
    final ArmIngestKeyUseRecorder? note = _keyUse;
    if (note == null) return;
    try {
      await note(
        target: await _router.resolve(client),
        keyId: armIngestKeyId(key),
        at: _clock(),
      );
    } on ArmServiceException {
      return;
    }
  }

  /// Queues a look at each fault these captures touched, once all of them are
  /// stored.
  ///
  /// A queue that is briefly away fails the request when a fault has just
  /// opened: the sender retries, the captures are found already stored, and
  /// the signal is sent then. A queue that refuses is a deployment fault, and
  /// a client's evidence is not turned away for it; neither is a repeat, which
  /// the next repeat makes good.
  Future<void> _signal(String client, List<ArmIngestOutcome> outcomes) async {
    final ArmAlertSignal? alerts = _alerts;
    if (alerts == null) return;
    final Map<String, ArmIngestOutcome> latest = <String, ArmIngestOutcome>{};
    for (final ArmIngestOutcome outcome in outcomes) {
      final ArmIngestOutcome? held = latest[outcome.issueId];
      if (held == null || outcome.transition.index < held.transition.index) {
        latest[outcome.issueId] = outcome;
      }
    }
    for (final ArmIngestOutcome outcome in latest.values) {
      try {
        await alerts.send(
          projectId: client,
          issueId: outcome.issueId,
          transition: outcome.transition,
          version: outcome.caseId,
        );
      } on Object catch (error) {
        stderr.writeln(
          jsonEncode(<String, Object?>{
            'severity': 'ERROR',
            'message': 'ARM alert not queued for $client/${outcome.issueId}: $error',
          }),
        );
        if (error is! ArmAlertQueueRefused &&
            outcome.transition != ArmAlertTransition.repeated) {
          throw const ArmIngestRejection(
            503,
            'unavailable',
            'Stored, but alerting is briefly unavailable. Send it again.',
          );
        }
      }
    }
  }

  // `default` and `citadel` always exist: an install that names no target is
  // the project's default, and Citadel's own failures land under `citadel`.
  Future<Set<String>> _knownTargets(String client) async => <String>{
    armDefaultTarget,
    armCitadelTarget,
    ...?await _keys.targetsOf(client),
  };

  /// What an installed SDK may know about its project before sending: whether
  /// evidence would be accepted, whether one-click tickets are on (Manifold's
  /// helpdesk enabled and built) and whether [target] is declared.
  ///
  /// The same key check as a capture, so a wrong key hears 401 here first. It
  /// writes nothing: the Platform API's readiness check calls it rather than
  /// sending a synthetic capture that would become a case in the client's ARM.
  Future<ArmIngestClientConfig> config({
    required String? clientId,
    required String? key,
    String? target,
  }) async {
    final String client = clientId?.trim() ?? '';
    final String presented = key?.trim() ?? '';
    if (!RegExp(r'^[a-z0-9][a-z0-9-]{1,62}$').hasMatch(client) ||
        presented.isEmpty ||
        !await _keys.verify(client, presented)) {
      throw const ArmIngestRejection(
        401,
        'unauthenticated',
        'The client ID and ARM ingest key do not match a client.',
      );
    }
    Future<String?> refusal(ArmRoutedOffering offering) async {
      try {
        await _router.resolve(client, offering: offering);
        return null;
      } on ArmServiceException catch (error) {
        return error.message;
      }
    }

    final String? evidence = await refusal(ArmRoutedOffering.evidence);
    final String? helpdesk = await refusal(ArmRoutedOffering.helpdesk);
    final String asked = (target ?? '').trim().isEmpty ? armDefaultTarget : target!.trim();
    return ArmIngestClientConfig(
      evidenceReady: evidence == null,
      evidenceRefusal: evidence,
      tickets: helpdesk == null,
      target: asked,
      targetKnown: (await _knownTargets(client)).contains(asked),
    );
  }

  /// Opens a Helpdesk ticket an end user sent from an app's error dialog.
  ///
  /// Through the ingest because the app holds nothing else: the key that
  /// sends its errors is the key that sends its customer's ticket. The ticket
  /// id is derived from the client and the app's own request id, so a retried
  /// send opens one ticket; it is written only if no ticket has that id, so a
  /// sender who guessed an id could not overwrite anybody's conversation.
  Future<({String ticketId, bool duplicate})> openTicket({
    required String? clientId,
    required String? key,
    required Object? body,
  }) async {
    final String client = clientId?.trim() ?? '';
    final String presented = key?.trim() ?? '';
    const ArmIngestRejection unauthenticated = ArmIngestRejection(
      401,
      'unauthenticated',
      'The client ID and ARM ingest key do not match a client.',
    );
    if (!RegExp(r'^[a-z0-9][a-z0-9-]{1,62}$').hasMatch(client) || presented.isEmpty) {
      throw unauthenticated;
    }
    final ArmTicketRecord draft = parseArmIngestTicket(body, clientId: client, now: _clock());
    if (!await _keys.verify(client, presented)) throw unauthenticated;
    if (!_rateLimiter.admit(client, 1)) {
      throw const ArmIngestRejection(
        429,
        'resourceExhausted',
        'Too many requests for this client this minute. Retry later.',
      );
    }
    final ArmProjectTarget target;
    try {
      target = await _router.resolve(client, offering: ArmRoutedOffering.helpdesk);
    } on ArmServiceException catch (error) {
      throw _rejectionFor(error);
    }
    try {
      final bool duplicate = await _store.openTicket(target: target, ticket: draft);
      await _noteKeyUse(client, presented);
      return (ticketId: draft.ticketId, duplicate: duplicate);
    } on ArmServiceException catch (error) {
      throw _rejectionFor(error);
    }
  }

  /// Accepts captures already converted from an OpenTelemetry export
  /// (`arm_otlp.dart`), in batches of the size [accept] takes. An export with
  /// nothing wrong in it still has its key checked, so a misconfigured
  /// exporter hears 401 on its first quiet batch rather than on its first
  /// error.
  Future<int> acceptConverted({
    required String? clientId,
    required String? key,
    required List<Map<String, Object?>> captures,
  }) async {
    if (captures.isEmpty) {
      final String client = clientId?.trim() ?? '';
      final String presented = key?.trim() ?? '';
      if (!RegExp(r'^[a-z0-9][a-z0-9-]{1,62}$').hasMatch(client) ||
          presented.isEmpty ||
          !await _keys.verify(client, presented)) {
        throw const ArmIngestRejection(
          401,
          'unauthenticated',
          'The client ID and ARM ingest key do not match a client.',
        );
      }
      await _noteKeyUse(client, presented);
      return 0;
    }
    var accepted = 0;
    for (var i = 0; i < captures.length; i += armIngestMaxBatch) {
      final List<Map<String, Object?>> chunk = captures.sublist(
        i,
        i + armIngestMaxBatch > captures.length ? captures.length : i + armIngestMaxBatch,
      );
      accepted += (await accept(clientId: clientId, key: key, body: chunk)).length;
    }
    return accepted;
  }

  ArmIngestRejection _rejectionFor(ArmServiceException error) =>
      switch (error.code) {
        // ARM off, the project archived, or its data plane unbuilt or ungranted.
        // The client's code is fine; the operator has a step to finish. 409, as
        // every other product answers a switched-off offering.
        ArmServiceErrorCode.failedPrecondition ||
        ArmServiceErrorCode.notFound => ArmIngestRejection(
          409,
          'failedPrecondition',
          error.message,
        ),
        _ => ArmIngestRejection(503, 'unavailable', error.message),
      };
}

/// A ticket as an app sends it:
///
///     {"requestId": "...", "title": "...", "description": "...",
///      "contact": "...", "caseId": "...", "issueId": "...", "sessionId": "..."}
///
/// `requestId` is the app's own id for this send, 8–64 of `[A-Za-z0-9_-]`.
ArmTicketRecord parseArmIngestTicket(
  Object? raw, {
  required String clientId,
  required DateTime now,
}) {
  if (raw is! Map) {
    throw const ArmIngestRejection(400, 'invalidArgument', 'The body must be a JSON object.');
  }
  final Map<String, Object?> map = Map<String, Object?>.from(raw);
  String? text(String key, int max, {bool required = false}) {
    final Object? value = map[key];
    if (value == null || (value is String && value.trim().isEmpty)) {
      if (required) {
        throw ArmIngestRejection(400, 'invalidArgument', '$key is required.');
      }
      return null;
    }
    if (value is! String) {
      throw ArmIngestRejection(400, 'invalidArgument', '$key must be a string.');
    }
    final String trimmed = value.trim();
    if (trimmed.length > max) {
      throw ArmIngestRejection(400, 'invalidArgument', '$key is longer than $max characters.');
    }
    return trimmed;
  }

  final String requestId = text('requestId', 64, required: true)!;
  if (!RegExp(r'^[A-Za-z0-9_-]{8,64}$').hasMatch(requestId)) {
    throw const ArmIngestRejection(
      400,
      'invalidArgument',
      'requestId must be 8–64 letters, digits, "-" or "_".',
    );
  }
  final String title = text('title', 200, required: true)!;
  final String description = text('description', 10000, required: true)!;
  final String? contact = text('contact', 200);
  final String? caseId = text('caseId', 64);
  final String? issueId = text('issueId', 64);
  final String? sessionId = text('sessionId', 128);
  final DateTime at = now.toUtc();
  final String ticketId =
      'ticket_${sha1.convert(utf8.encode('$clientId\n$requestId')).toString().substring(0, 24)}';
  return ArmTicketRecord(
    ticketId: ticketId,
    title: title,
    description: description,
    status: ArmTicketStatus.open,
    createdAt: at,
    updatedAt: at,
    createdBy: 'citadel_arm_client',
    reporterContact: contact,
    caseIds: <String>[?caseId],
    issueId: issueId,
    sessionId: sessionId,
    updates: <ArmTicketUpdate>[
      ArmTicketUpdate(
        updateId: '${ticketId}_1',
        authorKind: ArmTicketAuthorKind.endUser,
        authorLabel: contact ?? 'Customer',
        body: description,
        createdAt: at,
      ),
    ],
  );
}
