/// Where ARM alerting is configured, and how work is queued for it.
///
/// Nothing here runs on a clock. A capture that may matter puts one task on a
/// Cloud Tasks queue; the queue calls the evidence service, holds what fails
/// and calls again. Idle, it costs nothing, and a restart loses nothing.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:googleapis/cloudtasks/v2.dart' as tasks_api;
import 'package:googleapis/firestore/v1.dart' as firestore_api;

/// `arm_alert_settings/default` in the registry: one document per environment,
/// written by that environment's Terraform. Absent or `enabled: false`, ARM
/// records evidence as it always has and tells nobody.
///
/// A document rather than environment variables because two services read it
/// and it must be possible to stop alerting without deploying either.
const String armAlertSettingsDocument = 'arm_alert_settings/default';

/// How alert email leaves.
enum ArmAlertEmailTransport {
  resend,

  /// Written to the log as the platform's outbound sink writes it, and
  /// answered as sent. For every environment but production.
  log,
}

final class ArmAlertSettings {
  const ArmAlertSettings({
    this.enabled = false,
    this.queue = '',
    this.serviceUrl = '',
    this.audience = '',
    this.callerServiceAccount = '',
    this.operatorRecipients = const <String>[],
    this.emailTransport = ArmAlertEmailTransport.log,
    this.emailSecretVersion = '',
    this.emailFrom = '',
    this.consoleOrigin = '',
    this.deliveryDeadline = const Duration(hours: 24),
  });

  final bool enabled;

  /// `projects/…/locations/…/queues/…`.
  final String queue;

  /// The evidence service, which evaluates and delivers.
  final String serviceUrl;
  final String audience;

  /// The one identity the queue calls as, and the only one the task routes
  /// answer.
  final String callerServiceAccount;

  /// Who hears about a project that has configured nothing: the operator, and
  /// nobody at the client (decided 23/12/26).
  final List<String> operatorRecipients;
  final ArmAlertEmailTransport emailTransport;
  final String emailSecretVersion;
  final String emailFrom;
  final String consoleOrigin;

  /// How long a delivery is tried before it is recorded as failed.
  final Duration deliveryDeadline;

  bool get usable =>
      enabled &&
      queue.isNotEmpty &&
      serviceUrl.isNotEmpty &&
      callerServiceAccount.isNotEmpty;

  factory ArmAlertSettings.fromFields(Map<String, firestore_api.Value> fields) {
    String text(String name) => fields[name]?.stringValue?.trim() ?? '';
    final int? minutes = int.tryParse(
      fields['deliveryDeadlineMinutes']?.integerValue ?? '',
    );
    return ArmAlertSettings(
      enabled: fields['enabled']?.booleanValue ?? false,
      queue: text('queue'),
      serviceUrl: text('serviceUrl').replaceFirst(RegExp(r'/+$'), ''),
      audience: text('audience'),
      callerServiceAccount: text('callerServiceAccount').toLowerCase(),
      operatorRecipients: <String>[
        for (final firestore_api.Value value
            in fields['operatorRecipients']?.arrayValue?.values ??
                const <firestore_api.Value>[])
          if (value.stringValue?.trim().toLowerCase() case final String email
              when email.contains('@'))
            email,
      ],
      emailTransport: text('emailTransport') == 'resend'
          ? ArmAlertEmailTransport.resend
          : ArmAlertEmailTransport.log,
      emailSecretVersion: text('emailSecretVersion'),
      emailFrom: text('emailFrom'),
      consoleOrigin: text('consoleOrigin').replaceFirst(RegExp(r'/+$'), ''),
      deliveryDeadline: minutes == null || minutes < 1
          ? const Duration(hours: 24)
          : Duration(minutes: minutes),
    );
  }
}

typedef ArmAlertSettingsReader = Future<ArmAlertSettings> Function();

/// Reads the settings at most once a minute per instance.
///
/// Unreadable is not disabled: the last value read is kept, and with none the
/// failure is the caller's to handle.
ArmAlertSettingsReader createArmAlertSettingsReader({
  required firestore_api.FirestoreApi firestoreApi,
  required String registryDocumentsRoot,
  Duration cacheDuration = const Duration(seconds: 60),
  DateTime Function()? clock,
}) {
  final DateTime Function() now = clock ?? (() => DateTime.now().toUtc());
  ArmAlertSettings? held;
  DateTime? expiresAt;
  return () async {
    if (held != null && expiresAt!.isAfter(now())) return held!;
    try {
      final firestore_api.Document document = await firestoreApi
          .projects
          .databases
          .documents
          .get('$registryDocumentsRoot/$armAlertSettingsDocument');
      held = ArmAlertSettings.fromFields(
        document.fields ?? const <String, firestore_api.Value>{},
      );
    } on firestore_api.DetailedApiRequestError catch (error) {
      if (error.status == 404) {
        held = const ArmAlertSettings();
      } else if (held == null) {
        rethrow;
      }
    }
    expiresAt = now().add(cacheDuration);
    return held!;
  };
}

/// Why an issue should be looked at.
enum ArmAlertTransition {
  /// Seen for the first time, or again after somebody resolved it.
  opened,

  /// The same fault, now captured as serious.
  escalated,

  /// Another occurrence.
  repeated,

  /// Somebody changed its status.
  statusChanged,
}

/// Queues one piece of alerting work.
///
/// [name] makes it once-only: Cloud Tasks refuses a name it already holds or
/// recently ran, and that refusal is success here.
typedef ArmAlertTaskQueue =
    Future<void> Function({
      required ArmAlertSettings settings,
      required String route,
      required Map<String, Object?> body,
      required String name,
      DateTime? at,
    });

/// The queue said no, and would again: a missing queue or grant. The
/// deployment's to fix, and never a reason to turn evidence away.
final class ArmAlertQueueRefused implements Exception {
  const ArmAlertQueueRefused(this.message);
  final String message;
  @override
  String toString() => 'the alert queue refused: $message';
}

const String armAlertEvaluateRoute = 'evaluate';
const String armAlertDeliverRoute = 'deliver';

ArmAlertTaskQueue createCloudTasksArmAlertQueue(
  tasks_api.CloudTasksApi api, {
  int maxAttempts = 3,
  Future<void> Function(Duration)? sleep,
}) =>
    ({
      required ArmAlertSettings settings,
      required String route,
      required Map<String, Object?> body,
      required String name,
      DateTime? at,
    }) async {
      final tasks_api.CreateTaskRequest request = tasks_api.CreateTaskRequest(
        task: tasks_api.Task(
          name: '${settings.queue}/tasks/$name',
          scheduleTime: at?.toUtc().toIso8601String(),
          httpRequest: tasks_api.HttpRequest(
            httpMethod: 'POST',
            url: '${settings.serviceUrl}/v1/internal/arm-alerts/$route',
            headers: const <String, String>{'content-type': 'application/json'},
            body: base64Encode(utf8.encode(jsonEncode(body))),
            oidcToken: tasks_api.OidcToken(
              serviceAccountEmail: settings.callerServiceAccount,
              audience: settings.audience,
            ),
          ),
        ),
      );
      for (var attempt = 1; ; attempt += 1) {
        try {
          await api.projects.locations.queues.tasks.create(
            request,
            settings.queue,
          );
          return;
        } on tasks_api.DetailedApiRequestError catch (error) {
          if (error.status == 409) return;
          final int status = error.status ?? 500;
          if (status < 500 && status != 429) {
            throw ArmAlertQueueRefused('$status ${error.message}');
          }
          if (attempt >= maxAttempts) rethrow;
        }
        await (sleep ?? Future<void>.delayed)(
          Duration(milliseconds: 100 * attempt * attempt),
        );
      }
    };

/// Tells alerting that an issue changed.
final class ArmAlertSignal {
  ArmAlertSignal({
    required ArmAlertSettingsReader settings,
    required ArmAlertTaskQueue queue,
    DateTime Function()? clock,
  }) : _settings = settings,
       _queue = queue,
       _clock = clock ?? (() => DateTime.now().toUtc());

  final ArmAlertSettingsReader _settings;
  final ArmAlertTaskQueue _queue;
  final DateTime Function() _clock;

  /// Repeats already queued by this instance, by issue.
  final Map<String, int> _queuedMinute = <String, int>{};

  /// [version] says which change this is, so the same one is queued once.
  Future<void> send({
    required String projectId,
    required String issueId,
    required ArmAlertTransition transition,
    required String version,
  }) async {
    final ArmAlertSettings settings = await _settings();
    if (!settings.usable) return;
    DateTime? at;
    String unique = '${transition.name}\u0000$version';
    if (transition == ArmAlertTransition.repeated) {
      // One look a minute however fast a fault repeats, at the end of the
      // minute so that it sees all of it.
      final int minute = _clock().millisecondsSinceEpoch ~/ 60000;
      final String key = '$projectId/$issueId';
      if (_queuedMinute[key] == minute) return;
      if (_queuedMinute.length > 5000) _queuedMinute.clear();
      _queuedMinute[key] = minute;
      at = DateTime.fromMillisecondsSinceEpoch(
        (minute + 1) * 60000,
        isUtc: true,
      );
      unique = 'repeated\u0000$minute';
    }
    try {
      await _queue(
        settings: settings,
        route: armAlertEvaluateRoute,
        body: <String, Object?>{'projectId': projectId, 'issueId': issueId},
        name: armAlertDigest('$projectId\u0000$issueId\u0000$unique'),
        at: at,
      );
    } on Object {
      _queuedMinute.remove('$projectId/$issueId');
      rethrow;
    }
  }
}

String armAlertDigest(String value, [int length = 40]) =>
    sha256.convert(utf8.encode(value)).toString().substring(0, length);
