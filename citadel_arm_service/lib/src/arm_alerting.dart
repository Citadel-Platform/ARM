/// ARM alerting: evaluate one fault, tell whoever should know, once, and keep
/// trying until they have been told or a deadline passes.
///
/// **What is read where.** The fault is read from the client's own database.
/// What is written to Citadel's is the alert: which fault, how bad, how often,
/// and who was told. Messages, stack traces and context never leave the
/// client's database; the alert links to them.
///
/// **What is written.** The platform's one alert store (Feature 0.8), in the
/// shape its other producers use, so the Dashboard shows ARM's alerts and
/// their deliveries without knowing where they came from. What only alerting
/// needs is beside it, in fields the Platform API's writes leave alone.
library;

import 'dart:convert';
import 'dart:math';

import 'package:googleapis/firestore/v1.dart' as firestore_api;

import 'arm_alert_rules.dart';
import 'arm_alert_settings.dart';
import 'arm_alert_transports.dart';
import 'arm_firestore_repository.dart';
import 'arm_private_service.dart';
import 'arm_project_router.dart';
import 'arm_retention.dart';
import 'arm_service_json.dart';
import 'arm_service_models.dart';

/// Webhook signing secrets, `arm_webhook_secrets/{projectId}:{channelId}` in
/// the registry. Closed to every browser by the registry's rules, as the
/// ingest keys are.
const String armWebhookSecretsCollectionId = 'arm_webhook_secrets';

/// How many alerts one project may announce in an hour. The last one says so;
/// the rest are recorded and shown, not sent. A bad release can throw a
/// hundred different faults at once, and the hundredth message is unread.
const int armAlertsPerProjectPerHour = 20;

final class ArmAlerting {
  ArmAlerting({
    required firestore_api.FirestoreApi firestoreApi,
    required ArmProjectRouter router,
    required String registryDocumentsRoot,
    required ArmAlertSettingsReader settings,
    required ArmAlertTaskQueue queue,
    required ArmAlertEmailSender sendEmail,
    required ArmAlertWebhookSender sendWebhook,
    DateTime Function()? clock,
    Random? random,
  }) : _firestoreApi = firestoreApi,
       _router = router,
       _root = registryDocumentsRoot,
       _settings = settings,
       _queue = queue,
       _sendEmail = sendEmail,
       _sendWebhook = sendWebhook,
       _clock = clock ?? (() => DateTime.now().toUtc()),
       _random = random ?? Random.secure();

  final firestore_api.FirestoreApi _firestoreApi;
  final ArmProjectRouter _router;
  final String _root;
  final ArmAlertSettingsReader _settings;
  final ArmAlertTaskQueue _queue;
  final ArmAlertEmailSender _sendEmail;
  final ArmAlertWebhookSender _sendWebhook;
  final DateTime Function() _clock;
  final Random _random;

  String get _database =>
      _root.substring(0, _root.length - '/documents'.length);

  String _entryName(String projectId, String alertId) =>
      '$_root/platform_alerts/$projectId/entries/$alertId';

  String _deliveryName(String projectId, String deliveryId) =>
      '$_root/platform_alerts/$projectId/deliveries/$deliveryId';

  /// The alert store's id for `(arm, issueId)`: the same digest
  /// `platformAlertId` takes, so both sides name one record.
  static String alertIdFor(String issueId) => armAlertDigest('arm\u0000$issueId\u0000');

  // -------------------------------------------------------------------------
  // Evaluate
  // -------------------------------------------------------------------------

  /// Looks at one fault and says what should be said. Safe to run any number
  /// of times, in any order, and beside itself.
  Future<Map<String, Object?>> evaluate({
    required String projectId,
    required String issueId,
  }) async {
    final ArmAlertSettings settings = await _settings();
    if (!settings.usable) return _skipped('alerting is off');
    final ArmProjectTarget target;
    try {
      target = await _router.resolve(projectId);
    } on ArmServiceException catch (error) {
      // Not registered, or ARM switched off since: nothing to retry.
      if (error.retryable) rethrow;
      return _skipped(error.message);
    }
    final Map<String, firestore_api.Value>? fields = await _get(
      '${target.documentsRoot}/$armIssuesCollectionId/$issueId',
    );
    if (fields == null) return _skipped('the issue is gone');
    final ArmAlertIssue? subject = await _subject(target, issueId, fields);
    if (subject == null) return _skipped('the issue is not readable');
    final (
      ArmAlertingConfiguration configuration,
      ArmAlertProjectSettings project,
    ) = await _configuration(
      projectId,
    );

    final String alertId = alertIdFor(issueId);
    final String entryName = _entryName(projectId, alertId);
    final String rateName = '$_root/platform_alerts/$projectId/arm/rate';

    for (var attempt = 1; ; attempt += 1) {
      final (
        String transaction,
        Map<String, _Fields> read,
        Map<String, String?> times,
      ) = await _begin(<String>[
        entryName,
        rateName,
      ]);
      final _Fields? entry = read[entryName];
      final Map<String, Object?>? payload = _json(entry?['payload']);
      final ArmAlertState? state = switch (_json(entry?['armState'])) {
        final Map<String, Object?> json => ArmAlertState.fromJson(json),
        null => null,
      };
      // A record gone is a record that was resolved and expired. Nothing has
      // happened since, or it would have fired again; somebody changing the
      // fault's status is not news.
      if (payload == null &&
          _clock().difference(subject.issue.lastSeenAt) >= armAlertRetention) {
        await _commit(transaction, const <firestore_api.Write>[], attempt);
        return _skipped('nothing has happened since its alert expired');
      }
      final DateTime? resolvedAt = payload?['status'] == 'resolved'
          ? DateTime.tryParse('${payload!['resolvedAt']}') ??
                DateTime.tryParse('${payload['lastSeenAt']}')
          : null;
      final ArmAlertDecision decision = decideArmAlert(
        subject: subject,
        state: state,
        alertResolvedAt: resolvedAt,
        configuration: configuration,
        project: project,
        operatorRecipients: settings.operatorRecipients,
      );

      final DateTime now = _clock();
      final List<firestore_api.Write> writes = <firestore_api.Write>[];
      ArmAlertState? next = decision.state;
      final List<String> queued = <String>[...?state?.outbox];
      bool limited = false;
      if (next != null) {
        List<ArmAlertNotice> notices = decision.notices;
        bool last = false;
        if (notices.isNotEmpty && !decision.resolves) {
          final (int count, DateTime since) = _rate(read[rateName], now);
          limited = count >= armAlertsPerProjectPerHour;
          last = count == armAlertsPerProjectPerHour - 1;
          if (limited) {
            notices = const <ArmAlertNotice>[];
          } else {
            writes.add(
              _set(rateName, <String, firestore_api.Value>{
                'count': firestore_api.Value(integerValue: '${count + 1}'),
                'since': _time(since),
              }),
            );
          }
        }
        for (final ArmAlertNotice notice in notices) {
          final _Delivery delivery = _Delivery(
            deliveryId: armAlertDigest(
              '$projectId\u0000$alertId\u0000${next.sequence}\u0000'
              '${notice.event.name}\u0000${notice.policies.join('\u0000')}\u0000'
              '${notice.recipient.key}',
              32,
            ),
            projectId: projectId,
            alertId: alertId,
            ruleId: issueId,
            recipient: notice.recipient,
            event: notice.event,
            createdAt: now,
            target: _shownTarget(notice.recipient, configuration),
            message: _message(
              subject: subject,
              notice: notice,
              projectId: projectId,
              alertId: alertId,
              settings: settings,
              last: last,
            ),
          );
          queued.add(delivery.deliveryId);
          writes.add(
            _set(
              _deliveryName(projectId, delivery.deliveryId),
              delivery.toFields(),
            ),
          );
        }
        next = next.copyWith(outbox: queued.toSet().toList(growable: false));
      }

      final Map<String, Object?>? nextPayload = _nextPayload(
        projectId: projectId,
        alertId: alertId,
        subject: subject,
        current: payload,
        decision: decision,
        now: now,
      );
      if (nextPayload != null) {
        writes.add(
          _set(entryName, <String, firestore_api.Value>{
            'projectId': _text(projectId),
            'service': _text('arm'),
            'status': _text(nextPayload['status']! as String),
            'severity': _text(nextPayload['severity']! as String),
            'lastSeenAt': firestore_api.Value(
              timestampValue: nextPayload['lastSeenAt']! as String,
            ),
            'payload': _text(jsonEncode(nextPayload)),
            if (next != null) 'armState': _text(jsonEncode(next.toJson())),
            // Only a closed alert expires. Firing again takes it off in the
            // same write.
            if (nextPayload['status'] == 'resolved')
              armExpiryField: _time(
                (DateTime.tryParse('${nextPayload['resolvedAt']}') ?? now).add(
                  armAlertRetention,
                ),
              ),
          }, masked: true, cleared: const <String>[armExpiryField]),
        );
      }
      final String? committed = await _commit(transaction, writes, attempt);
      if (committed == null) continue;

      if (decision.tags.isNotEmpty) {
        await _tag(target, issueId, subject.issue.tags, decision.tags);
      }
      await _flush(
        settings: settings,
        projectId: projectId,
        entryName: entryName,
        entryTime: nextPayload == null ? times[entryName] : committed,
        state: next ?? state,
        queued: queued,
      );
      return <String, Object?>{
        'evaluated': true,
        'event': decision.event?.wireName,
        'deliveries': decision.notices.length,
        if (limited) 'limited': true,
      };
    }
  }

  Map<String, Object?> _skipped(String reason) => <String, Object?>{
    'evaluated': false,
    'reason': reason,
  };

  /// Queues what was recorded, then forgets it was waiting. A failure in
  /// between fails the evaluation, whose own retry comes back through here.
  Future<void> _flush({
    required ArmAlertSettings settings,
    required String projectId,
    required String entryName,
    required String? entryTime,
    required ArmAlertState? state,
    required List<String> queued,
  }) async {
    if (queued.isEmpty || state == null) return;
    for (final String deliveryId in queued) {
      await _queue(
        settings: settings,
        route: armAlertDeliverRoute,
        body: <String, Object?>{
          'projectId': projectId,
          'deliveryId': deliveryId,
        },
        name: 'deliver-$deliveryId',
      );
    }
    // A task name is refused for a while after it runs, so an outbox cleared
    // late, or never, sends nothing twice.
    // Only if nobody has written the record since: a later evaluation's
    // record says more than this one's.
    try {
      await _firestoreApi.projects.databases.documents.commit(
        firestore_api.CommitRequest(
          writes: <firestore_api.Write>[
            firestore_api.Write(
              update: firestore_api.Document(
                name: entryName,
                fields: <String, firestore_api.Value>{
                  'armState': _text(
                    jsonEncode(
                      state.copyWith(outbox: const <String>[]).toJson(),
                    ),
                  ),
                },
              ),
              updateMask: firestore_api.DocumentMask(
                fieldPaths: const <String>['armState'],
              ),
              currentDocument: firestore_api.Precondition(
                updateTime: entryTime,
              ),
            ),
          ],
        ),
        _database,
      );
    } on firestore_api.DetailedApiRequestError {
      return;
    }
  }

  /// The record the Dashboard reads, or null when nothing about it changed.
  Map<String, Object?>? _nextPayload({
    required String projectId,
    required String alertId,
    required ArmAlertIssue subject,
    required Map<String, Object?>? current,
    required ArmAlertDecision decision,
    required DateTime now,
  }) {
    final ArmIssueRecord issue = subject.issue;
    if (current == null && decision.state == null) return null;
    final Map<String, Object?> base = <String, Object?>{
      ...?current,
      'alertId': alertId,
      'projectId': projectId,
      'service': 'arm',
      'ruleId': issue.issueId,
      'ruleLabel': _clip(subject.title, 300),
      'severity': _platformSeverity(issue.severity),
      'summary': _summary(subject, decision.event),
      'firstSeenAt':
          current?['firstSeenAt'] ?? _iso(_earlier(issue.firstSeenAt, now)),
      'lastSeenAt': _iso(issue.lastSeenAt),
      'occurrenceCount': max(1, issue.caseCount),
      'deepLink': _link(projectId, issue.issueId),
      'sourceRef': issue.issueId,
    };
    if (decision.resolves) {
      return <String, Object?>{
        ...base,
        'status': 'resolved',
        'resolvedAt': _iso(now),
        'resolvedBy': subject.statusUpdatedBy ?? 'arm',
      };
    }
    if (decision.fires) {
      return <String, Object?>{...base, 'status': 'firing'}
        ..remove('resolvedAt')
        ..remove('resolvedBy')
        ..remove('acknowledgedAt')
        ..remove('acknowledgedBy');
    }
    // Closed, and nothing has happened since.
    if (current == null || current['status'] == 'resolved') return null;
    if (decision.state == null &&
        current['occurrenceCount'] == base['occurrenceCount']) {
      return null;
    }
    return <String, Object?>{
      ...base,
      if (decision.event == null) 'summary': current['summary'],
    };
  }

  Future<ArmAlertIssue?> _subject(
    ArmProjectTarget target,
    String issueId,
    _Fields fields,
  ) async {
    final ArmIssueRecord? issue = decodeArmIssueFields(issueId, fields);
    if (issue == null) return null;
    final DateTime? window = _date(fields['windowStartedAt']);
    final String? lastCaseId = issue.lastCaseId;
    // The exception's type identifies a fault. Its message does not leave.
    final _Fields? lastCase = lastCaseId == null
        ? null
        : await _get(
            '${target.documentsRoot}/$armCasesCollectionId/$lastCaseId',
          );
    return ArmAlertIssue(
      issue: issue,
      incidentId: fields['incidentId']?.stringValue,
      returned: fields['incidentKind']?.stringValue == 'returned',
      windowCount:
          window != null && _clock().difference(window) <= armRepeatWindow * 2
          ? int.tryParse(fields['windowCount']?.integerValue ?? '') ?? 0
          : 0,
      statusUpdatedBy: fields['statusUpdatedBy']?.stringValue,
      errorType: lastCase?['errorType']?.stringValue,
    );
  }

  Future<void> _tag(
    ArmProjectTarget target,
    String issueId,
    List<String> current,
    Set<String> tags,
  ) async {
    final Set<String> all = <String>{...current, ...tags};
    if (all.length == current.length) return;
    try {
      await _patch(
        '${target.documentsRoot}/$armIssuesCollectionId/$issueId',
        <String, firestore_api.Value>{
          'tags': firestore_api.Value(
            arrayValue: firestore_api.ArrayValue(
              values: (all.toList()..sort()).map(_text).toList(),
            ),
          ),
          'tagsUpdatedAt': _time(_clock()),
          'tagsUpdatedBy': _text('arm-policy'),
          'tagSource': _text('policy'),
        },
      );
    } on ArmServiceException {
      // Somebody being told matters more than the label. The alert is kept.
      return;
    }
  }

  // -------------------------------------------------------------------------
  // Deliver
  // -------------------------------------------------------------------------

  /// Makes one attempt at one delivery. Throws a retryable failure while there
  /// is time left, which is what makes the queue call again, later each time.
  Future<Map<String, Object?>> deliver({
    required String projectId,
    required String deliveryId,
  }) async {
    final ArmAlertSettings settings = await _settings();
    final String name = _deliveryName(projectId, deliveryId);
    final _Fields? fields = await _get(name);
    final _Delivery? delivery = fields == null
        ? null
        : _Delivery.fromFields(fields);
    if (delivery == null) return <String, Object?>{'outcome': 'gone'};
    if (delivery.settled) {
      return <String, Object?>{'outcome': delivery.outcome};
    }
    final ArmAlertSendResult result = settings.enabled
        ? await _attempt(settings, delivery)
        : (outcome: ArmAlertSendOutcome.refused, detail: 'alerting is off');
    final DateTime now = _clock();
    final DateTime deadline = delivery.createdAt.add(settings.deliveryDeadline);
    final bool again =
        result.outcome == ArmAlertSendOutcome.failed && now.isBefore(deadline);
    await _patch(
      name,
      delivery
          .after(
            outcome: again ? 'retrying' : result.outcome.name,
            at: now,
            detail: result.outcome == ArmAlertSendOutcome.failed && !again
                ? '${result.detail}; gave up after '
                      '${_duration(settings.deliveryDeadline)}'
                : result.detail,
          )
          .toFields(),
    );
    if (again) {
      throw ArmServiceException(
        code: ArmServiceErrorCode.unavailable,
        message: 'Not delivered: ${result.detail}. It will be tried again.',
        retryable: true,
      );
    }
    return <String, Object?>{'outcome': result.outcome.name};
  }

  Future<ArmAlertSendResult> _attempt(
    ArmAlertSettings settings,
    _Delivery delivery,
  ) async {
    ArmAlertSendResult refused(String detail) =>
        (outcome: ArmAlertSendOutcome.refused, detail: detail);
    final ArmAlertRecipient recipient = delivery.recipient;
    String target = recipient.target;
    if (recipient.channelId case final String channelId) {
      // The channel as it is now: one edited or removed since is obeyed.
      final ArmNotificationChannel? channel =
          (await _configuration(delivery.projectId)).$1.channels
              .where((ArmNotificationChannel c) => c.channelId == channelId)
              .firstOrNull;
      if (channel == null || !channel.enabled) {
        return refused('the channel was removed or switched off');
      }
      if (recipient.type == ArmChannelType.webhook) {
        if (channel.recipients.isEmpty) {
          return refused('the channel names no address');
        }
        target = channel.recipients.first;
      } else if (!channel.recipients.contains(target)) {
        return refused('the address was removed from the channel');
      }
    } else if (!settings.operatorRecipients.contains(target)) {
      return refused('the address is no longer the operator\'s');
    }
    return _send(settings, delivery, target);
  }

  Future<ArmAlertSendResult> _send(
    ArmAlertSettings settings,
    _Delivery delivery,
    String target,
  ) async {
    switch (delivery.recipient.type) {
      case ArmChannelType.email:
        return _sendEmail(
          settings: settings,
          to: target,
          subject: delivery.message['subject']! as String,
          text: delivery.message['text']! as String,
          deliveryId: delivery.deliveryId,
        );
      case ArmChannelType.webhook:
        return _sendWebhook(
          url: Uri.parse(target),
          secret: await channelSecret(
            projectId: delivery.projectId,
            channelId: delivery.recipient.channelId!,
          ),
          event: delivery.event.wireName,
          body: <String, Object?>{
            ...delivery.message['body']! as Map<String, Object?>,
            'deliveryId': delivery.deliveryId,
          },
          deliveryId: delivery.deliveryId,
        );
      case ArmChannelType.whatsApp:
        return (
          outcome: ArmAlertSendOutcome.refused,
          detail: 'alerts cannot be sent on WhatsApp',
        );
    }
  }

  /// Sends a real message to everybody on a channel, once, now, and records
  /// each like any other delivery.
  Future<ArmChannelTestOutcome> testChannel({
    required String projectId,
    required ArmNotificationChannel channel,
  }) async {
    final ArmAlertSettings settings = await _settings();
    final DateTime now = _clock();
    final String run = '${now.microsecondsSinceEpoch}';
    final List<String> reached = <String>[];
    final List<String> problems = <String>[];
    for (final ArmAlertRecipient recipient in armChannelRecipients(channel)) {
      final String shown = recipient.type == ArmChannelType.webhook
          ? Uri.parse(channel.recipients.first).host
          : recipient.target;
      final String text =
          'This is a test of the "${channel.displayName}" channel on '
          '$projectId, sent from Citadel ARM. Nothing is wrong.';
      final _Delivery delivery = _Delivery(
        deliveryId: armAlertDigest(
          'test\u0000$projectId\u0000$run\u0000${recipient.key}',
          32,
        ),
        projectId: projectId,
        alertId: 'channel-test',
        ruleId: channel.channelId,
        recipient: recipient,
        event: ArmAlertEvent.test,
        createdAt: now,
        target: shown,
        message: <String, Object?>{
          'subject': '[$projectId] Test message from Citadel ARM',
          'text': text,
          'body': <String, Object?>{
            'event': ArmAlertEvent.test.wireName,
            'projectId': projectId,
            'channelId': channel.channelId,
            'text': text,
          },
        },
      );
      final ArmAlertSendResult result = await _send(
        settings,
        delivery,
        recipient.type == ArmChannelType.webhook
            ? channel.recipients.first
            : recipient.target,
      );
      if (result.outcome == ArmAlertSendOutcome.delivered) {
        reached.add(shown);
      } else {
        problems.add('$shown: ${result.detail}');
      }
      await _patch(
        _deliveryName(projectId, delivery.deliveryId),
        delivery
            .after(outcome: result.outcome.name, at: now, detail: result.detail)
            .toFields(),
      );
    }
    return ArmChannelTestOutcome(
      channelId: channel.channelId,
      delivered: problems.isEmpty && reached.isNotEmpty,
      testedAt: now,
      reached: reached,
      reason: problems.isEmpty ? null : _clip(problems.join('; '), 500),
    );
  }

  // -------------------------------------------------------------------------
  // Settings and secrets
  // -------------------------------------------------------------------------

  Future<Map<String, Object?>> readProjectSettings(String projectId) async {
    final ArmAlertSettings settings = await _settings();
    return <String, Object?>{
      'projectId': projectId,
      'sending': settings.usable,
      'operatorRecipients': settings.operatorRecipients,
      ...(await _configuration(projectId)).$2.toJson(),
    };
  }

  Future<Map<String, Object?>> writeProjectSettings({
    required String projectId,
    required ArmAlertProjectSettings value,
    required String updatedBy,
  }) async {
    // Beside `configuration`, not inside it: the previous release refuses a
    // configuration holding a field it does not know.
    await _patch(
      '$_root/$armAlertingCollectionId/$projectId',
      <String, firestore_api.Value>{
        'projectId': _text(projectId),
        'settings': _text(jsonEncode(value.toJson())),
        'settingsUpdatedAt': _time(_clock()),
        'settingsUpdatedBy': _text(updatedBy),
      },
    );
    return readProjectSettings(projectId);
  }

  /// The secret a channel's webhook is signed with, made the first time it is
  /// wanted.
  Future<String> channelSecret({
    required String projectId,
    required String channelId,
    bool rotate = false,
  }) async {
    final String name =
        '$_root/$armWebhookSecretsCollectionId/$projectId:$channelId';
    if (!rotate) {
      final String? held = (await _get(name))?['secret']?.stringValue;
      if (held != null && held.isNotEmpty) return held;
    }
    final String secret =
        'whsec_${base64Url.encode(List<int>.generate(32, (_) => _random.nextInt(256))).replaceAll('=', '')}';
    try {
      await _firestoreApi.projects.databases.documents.commit(
        firestore_api.CommitRequest(
          writes: <firestore_api.Write>[
            firestore_api.Write(
              update: firestore_api.Document(
                name: name,
                fields: <String, firestore_api.Value>{
                  'secret': _text(secret),
                  'createdAt': _time(_clock()),
                },
              ),
              currentDocument: rotate
                  ? null
                  : firestore_api.Precondition(exists: false),
            ),
          ],
        ),
        _database,
      );
      return secret;
    } on firestore_api.DetailedApiRequestError catch (error) {
      // Another delivery made it first.
      if (error.status == 409 && !rotate) {
        return channelSecret(projectId: projectId, channelId: channelId);
      }
      throw _registryFailure();
    }
  }

  Future<(ArmAlertingConfiguration, ArmAlertProjectSettings)> _configuration(
    String projectId,
  ) async {
    final _Fields? fields = await _get(
      '$_root/$armAlertingCollectionId/$projectId',
    );
    final Map<String, Object?>? configuration = _json(fields?['configuration']);
    final Map<String, Object?>? settings = _json(fields?['settings']);
    try {
      return (
        configuration == null
            ? ArmAlertingConfiguration(projectId: projectId)
            : decodeArmAlertingConfiguration(configuration),
        settings == null
            ? const ArmAlertProjectSettings()
            : ArmAlertProjectSettings.fromJson(settings),
      );
    } on FormatException {
      throw const ArmServiceException(
        code: ArmServiceErrorCode.internal,
        message: 'The stored ARM alerting configuration is not readable.',
      );
    }
  }

  // -------------------------------------------------------------------------
  // Wording
  // -------------------------------------------------------------------------

  Map<String, Object?> _message({
    required ArmAlertIssue subject,
    required ArmAlertNotice notice,
    required String projectId,
    required String alertId,
    required ArmAlertSettings settings,
    required bool last,
  }) {
    final ArmIssueRecord issue = subject.issue;
    final String url =
        '${settings.consoleOrigin}${_link(projectId, issue.issueId)}';
    final String headline = '${notice.event.label}: ${subject.title}';
    final String text = <String>[
      _summary(subject, notice.event),
      '',
      'Project: $projectId',
      'Severity: ${issue.severity}',
      if (subject.errorType != null) 'Error: ${subject.errorType}',
      if (issue.environment != null) 'Environment: ${issue.environment}',
      if (issue.appVersion != null) 'Release: ${issue.appVersion}',
      'Occurrences: ${issue.caseCount}',
      'First seen: ${_iso(issue.firstSeenAt)}',
      'Last seen: ${_iso(issue.lastSeenAt)}',
      if (notice.policies.isNotEmpty) 'Policy: ${notice.policies.join(', ')}',
      '',
      url,
      if (last) ...<String>[
        '',
        'This project has reached $armAlertsPerProjectPerHour alerts this '
            'hour. Further ones are on the Dashboard and are not sent.',
      ],
    ].join('\n');
    return <String, Object?>{
      'subject': _clip('[$projectId] $headline', 200),
      'text': text,
      'body': <String, Object?>{
        'event': notice.event.wireName,
        'projectId': projectId,
        'alertId': alertId,
        // A Slack incoming webhook shows this and ignores the rest.
        'text': '[$projectId] $headline\n$url',
        'url': url,
        'fault': <String, Object?>{
          'issueId': issue.issueId,
          'title': subject.title,
          'severity': issue.severity,
          'errorType': subject.errorType,
          'environment': issue.environment,
          'release': issue.appVersion,
          'occurrences': issue.caseCount,
          'firstSeenAt': _iso(issue.firstSeenAt),
          'lastSeenAt': _iso(issue.lastSeenAt),
        },
        'policies': notice.policies,
      },
    };
  }

  String _summary(ArmAlertIssue subject, ArmAlertEvent? event) {
    final ArmIssueRecord issue = subject.issue;
    final String error = subject.errorType?.isNotEmpty == true
        ? ' (${subject.errorType})'
        : '';
    final String count = issue.caseCount == 1
        ? 'once'
        : '${issue.caseCount} times';
    return _clip(switch (event) {
      ArmAlertEvent.returned =>
        '${subject.title}$error was resolved and has happened again.',
      ArmAlertEvent.repeating =>
        '${subject.title}$error happened ${subject.windowCount} times within '
            'an hour.',
      ArmAlertEvent.serious =>
        '${subject.title}$error is now being captured as ${issue.severity}.',
      ArmAlertEvent.resolved => '${subject.title}$error was resolved.',
      _ => '${subject.title}$error has happened $count.',
    }, 2000);
  }

  String _shownTarget(
    ArmAlertRecipient recipient,
    ArmAlertingConfiguration configuration,
  ) {
    if (recipient.type != ArmChannelType.webhook) return recipient.target;
    // The host alone: a webhook URL is often its own credential.
    final String? url = configuration.channels
        .where((ArmNotificationChannel c) => c.channelId == recipient.channelId)
        .firstOrNull
        ?.recipients
        .firstOrNull;
    return Uri.tryParse(url ?? '')?.host ?? 'webhook';
  }

  static String _link(String projectId, String issueId) =>
      '/arm/issues/$issueId?project=$projectId';

  static String _platformSeverity(String severity) =>
      switch (severity.toLowerCase()) {
        'critical' => 'critical',
        'serious' || 'high' => 'high',
        'moderate' || 'medium' => 'warning',
        _ => 'info',
      };

  // -------------------------------------------------------------------------
  // Firestore
  // -------------------------------------------------------------------------

  (int, DateTime) _rate(_Fields? fields, DateTime now) {
    final DateTime? since = _date(fields?['since']);
    if (since == null || now.difference(since) >= const Duration(hours: 1)) {
      return (0, now);
    }
    return (int.tryParse(fields?['count']?.integerValue ?? '') ?? 0, since);
  }

  Future<(String, Map<String, _Fields>, Map<String, String?>)> _begin(
    List<String> names,
  ) async {
    try {
      final documents = _firestoreApi.projects.databases.documents;
      final String transaction = (await documents.beginTransaction(
        firestore_api.BeginTransactionRequest(),
        _database,
      )).transaction!;
      final List<firestore_api.BatchGetDocumentsResponseElement> read =
          await documents.batchGet(
            firestore_api.BatchGetDocumentsRequest(
              documents: names,
              transaction: transaction,
            ),
            _database,
          );
      return (
        transaction,
        <String, _Fields>{
          for (final firestore_api.BatchGetDocumentsResponseElement element
              in read)
            if (element.found case final firestore_api.Document document)
              document.name!:
                  document.fields ?? <String, firestore_api.Value>{},
        },
        <String, String?>{
          for (final firestore_api.BatchGetDocumentsResponseElement element
              in read)
            if (element.found case final firestore_api.Document document)
              document.name!: document.updateTime,
        },
      );
    } on firestore_api.DetailedApiRequestError {
      throw _registryFailure();
    }
  }

  /// When it was committed, or null when another evaluation of the same fault
  /// won and this one should look again.
  Future<String?> _commit(
    String transaction,
    List<firestore_api.Write> writes,
    int attempt,
  ) async {
    try {
      if (writes.isEmpty) {
        await _firestoreApi.projects.databases.documents.rollback(
          firestore_api.RollbackRequest(transaction: transaction),
          _database,
        );
        return '';
      }
      final firestore_api.CommitResponse response = await _firestoreApi
          .projects
          .databases
          .documents
          .commit(
            firestore_api.CommitRequest(
              transaction: transaction,
              writes: writes,
            ),
            _database,
          );
      return response.writeResults?.lastOrNull?.updateTime ??
          response.commitTime ??
          '';
    } on firestore_api.DetailedApiRequestError catch (error) {
      if (error.status == 409 && attempt < 5) return null;
      throw _registryFailure();
    }
  }

  firestore_api.Write _set(
    String name,
    Map<String, firestore_api.Value> fields, {
    bool masked = false,
    List<String> cleared = const <String>[],
  }) => firestore_api.Write(
    update: firestore_api.Document(name: name, fields: fields),
    updateMask: masked
        ? firestore_api.DocumentMask(
            fieldPaths: <String>{...fields.keys, ...cleared}.toList(),
          )
        : null,
  );

  Future<_Fields?> _get(String name) async {
    try {
      return (await _firestoreApi.projects.databases.documents.get(
            name,
          )).fields ??
          <String, firestore_api.Value>{};
    } on firestore_api.DetailedApiRequestError catch (error) {
      if (error.status == 404) return null;
      throw _registryFailure();
    }
  }

  Future<void> _patch(
    String name,
    Map<String, firestore_api.Value> fields,
  ) async {
    try {
      await _firestoreApi.projects.databases.documents.patch(
        firestore_api.Document(name: name, fields: fields),
        name,
        updateMask_fieldPaths: fields.keys.toList(growable: false),
      );
    } on firestore_api.DetailedApiRequestError {
      throw _registryFailure();
    }
  }

  static ArmServiceException _registryFailure() => const ArmServiceException(
    code: ArmServiceErrorCode.unavailable,
    message: 'ARM alerting could not reach its records.',
    retryable: true,
  );
}

typedef _Fields = Map<String, firestore_api.Value>;

firestore_api.Value _text(String value) =>
    firestore_api.Value(stringValue: value);

firestore_api.Value _time(DateTime value) =>
    firestore_api.Value(timestampValue: _iso(value));

String _iso(DateTime value) => value.toUtc().toIso8601String();

DateTime? _date(firestore_api.Value? value) => DateTime.tryParse(
  value?.timestampValue ?? value?.stringValue ?? '',
)?.toUtc();

DateTime _earlier(DateTime a, DateTime b) => a.isBefore(b) ? a : b;

String _clip(String value, int length) =>
    value.length <= length ? value : '${value.substring(0, length - 1)}…';

String _duration(Duration value) => value.inHours >= 1
    ? '${value.inHours} hours'
    : '${value.inMinutes} minutes';

Map<String, Object?>? _json(firestore_api.Value? value) {
  final String? text = value?.stringValue;
  if (text == null || text.isEmpty) return null;
  final Object? decoded = jsonDecode(text);
  return decoded is Map<String, Object?> ? decoded : null;
}

/// One message to one recipient, and how it is going.
///
/// `payload` is the platform's delivery record. `pending` and `retrying` are
/// outcomes the reader before this release does not know, and it skips them.
final class _Delivery {
  const _Delivery({
    required this.deliveryId,
    required this.projectId,
    required this.alertId,
    required this.ruleId,
    required this.recipient,
    required this.event,
    required this.createdAt,
    required this.target,
    required this.message,
    this.outcome = 'pending',
    this.attempts = 0,
    this.attemptedAt,
    this.detail,
  });

  final String deliveryId;
  final String projectId;
  final String alertId;
  final String ruleId;
  final ArmAlertRecipient recipient;
  final ArmAlertEvent event;
  final DateTime createdAt;

  /// The target as it may be shown.
  final String target;
  final Map<String, Object?> message;
  final String outcome;
  final int attempts;
  final DateTime? attemptedAt;
  final String? detail;

  bool get settled => outcome != 'pending' && outcome != 'retrying';

  _Delivery after({
    required String outcome,
    required DateTime at,
    String? detail,
  }) => _Delivery(
    deliveryId: deliveryId,
    projectId: projectId,
    alertId: alertId,
    ruleId: ruleId,
    recipient: recipient,
    event: event,
    createdAt: createdAt,
    target: target,
    message: message,
    outcome: outcome,
    attempts: attempts + 1,
    attemptedAt: at,
    detail: detail,
  );

  Map<String, firestore_api.Value> toFields() => <String, firestore_api.Value>{
    'alertId': _text(alertId),
    'outcome': _text(outcome),
    'attemptedAt': _time(attemptedAt ?? createdAt),
    armExpiryField: _time((attemptedAt ?? createdAt).add(armDeliveryRetention)),
    'payload': _text(
      jsonEncode(<String, Object?>{
        'deliveryId': deliveryId,
        'projectId': projectId,
        'alertId': alertId,
        'ruleId': ruleId,
        'channel': recipient.type.name,
        'target': target,
        'outcome': outcome,
        'attempts': attempts,
        'attemptedAt': _iso(attemptedAt ?? createdAt),
        'createdAt': _iso(createdAt),
        'service': 'arm',
        'event': event.wireName,
        'detail': ?detail,
      }),
    ),
    'armJob': _text(
      jsonEncode(<String, Object?>{
        'recipient': recipient.toJson(),
        'event': event.name,
        'message': message,
      }),
    ),
  };

  static _Delivery? fromFields(_Fields fields) {
    final Map<String, Object?>? payload = _json(fields['payload']);
    final Map<String, Object?>? job = _json(fields['armJob']);
    if (payload == null || job == null) return null;
    return _Delivery(
      deliveryId: payload['deliveryId']! as String,
      projectId: payload['projectId']! as String,
      alertId: payload['alertId']! as String,
      ruleId: payload['ruleId']! as String,
      recipient: ArmAlertRecipient.fromJson(
        job['recipient']! as Map<String, Object?>,
      ),
      event: ArmAlertEvent.values.byName(job['event']! as String),
      createdAt: DateTime.parse(payload['createdAt']! as String),
      target: payload['target']! as String,
      message: job['message']! as Map<String, Object?>,
      outcome: payload['outcome']! as String,
      attempts: payload['attempts']! as int,
      detail: payload['detail'] as String?,
    );
  }
}
