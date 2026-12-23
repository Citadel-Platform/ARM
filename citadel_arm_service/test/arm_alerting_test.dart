import 'dart:convert';
import 'dart:io';

import 'package:citadel_arm_service/citadel_arm_service.dart';
import 'package:crypto/crypto.dart';
import 'package:googleapis/cloudtasks/v2.dart' as tasks_api;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'support/fake_firestore.dart';

const String _registry =
    'projects/citadel-platform/databases/(default)/documents';
const String _client = 'projects/client-gcp/databases/citadel-arm/documents';
const String _operator = 'operator@citadel.example';

/// The shipped ingest, evidence service and alerting over one in-memory
/// Firestore, with Cloud Tasks played by a list: a task runs when [settle]
/// reaches its time, and again after a failure.
final class _World {
  _World() {
    fake.store['$_registry/platform_projects/shop'] = _document(
      '$_registry/platform_projects/shop',
      <String, Object?>{
        'status': <String, Object?>{'stringValue': 'active'},
        'gcpProjectId': <String, Object?>{'stringValue': 'client-gcp'},
        'offeringScope': <String, Object?>{
          'mapValue': <String, Object?>{
            'fields': <String, Object?>{
              'arm': <String, Object?>{
                'mapValue': <String, Object?>{
                  'fields': <String, Object?>{
                    'enabled': <String, Object?>{'booleanValue': true},
                  },
                },
              },
            },
          },
        },
      },
    );
    final settings = createArmAlertSettingsReader(
      firestoreApi: fake.api,
      registryDocumentsRoot: _registry,
      cacheDuration: Duration.zero,
      clock: () => now,
    );
    enable();
    final router = FirestoreArmProjectRouter(
      firestoreApi: fake.api,
      registryProjectId: 'citadel-platform',
    );
    final signal = ArmAlertSignal(
      settings: settings,
      queue: _enqueue,
      clock: () => now,
    );
    alerting = ArmAlerting(
      firestoreApi: fake.api,
      router: router,
      registryDocumentsRoot: _registry,
      settings: settings,
      queue: _enqueue,
      clock: () => now,
      sendEmail:
          ({
            required ArmAlertSettings settings,
            required String to,
            required String subject,
            required String text,
            required String deliveryId,
          }) async {
            emails.add((to: to, subject: subject, text: text));
            return (outcome: ArmAlertSendOutcome.delivered, detail: null);
          },
      sendWebhook: createArmAlertWebhookSender(
        client: MockClient((http.Request request) async {
          webhookAttempts += 1;
          if (webhookStatus == 200) webhooks.add(request);
          return http.Response('', webhookStatus);
        }),
        lookup: (_) async => <InternetAddress>[InternetAddress('203.0.113.9')],
        clock: () => now,
      ),
    );
    ingest = ArmIngestService(
      keys: const _Keys(),
      router: router,
      store: FirestoreArmIngestStore(firestoreApi: fake.api),
      rateLimiter: ArmIngestRateLimiter(capturesPerMinute: 100000),
      alerts: signal,
      clock: () => now,
    );
    evidence = ArmPrivateService(
      repository: FirestoreArmEvidenceRepository(
        firestoreApi: fake.api,
        router: router,
        registryProjectId: 'citadel-platform',
        clock: () => now,
      ),
      channelSender: alerting.testChannel,
      alerts: signal,
      clock: () => now,
    );
  }

  final FakeFirestore fake = FakeFirestore();
  DateTime now = DateTime.utc(2026, 12, 23, 10);
  late final ArmAlerting alerting;
  late final ArmIngestService ingest;
  late final ArmPrivateService evidence;
  final List<({String to, String subject, String text})> emails =
      <({String to, String subject, String text})>[];
  final List<http.Request> webhooks = <http.Request>[];
  int webhookStatus = 200;
  int webhookAttempts = 0;

  final Set<String> _names = <String>{};
  final List<
    ({DateTime at, String route, Map<String, Object?> body, int tries})
  >
  tasks =
      <({DateTime at, String route, Map<String, Object?> body, int tries})>[];

  /// Refuses this many enqueues before accepting any.
  int queueFailures = 0;
  Object queueError = const SocketException('queue away');

  void enable({bool enabled = true}) =>
      fake.store['$_registry/arm_alert_settings/default'] = _document(
        '$_registry/arm_alert_settings/default',
        <String, Object?>{
          'enabled': <String, Object?>{'booleanValue': enabled},
          'queue': _string('projects/p/locations/l/queues/q'),
          'serviceUrl': _string('https://evidence.example'),
          'callerServiceAccount': _string('queue@citadel.example'),
          'consoleOrigin': _string('https://console.example'),
          'operatorRecipients': <String, Object?>{
            'arrayValue': <String, Object?>{
              'values': <Object?>[_string(_operator)],
            },
          },
        },
      );

  Future<void> _enqueue({
    required ArmAlertSettings settings,
    required String route,
    required Map<String, Object?> body,
    required String name,
    DateTime? at,
  }) async {
    if (queueFailures > 0) {
      queueFailures -= 1;
      throw queueError;
    }
    if (!_names.add(name)) return;
    tasks.add((at: at ?? now, route: route, body: body, tries: 0));
  }

  /// Runs what is due within [span], moving the clock to each task.
  Future<void> settle([Duration span = const Duration(minutes: 2)]) async {
    final DateTime end = now.add(span);
    while (true) {
      tasks.sort((a, b) => a.at.compareTo(b.at));
      if (tasks.isEmpty || tasks.first.at.isAfter(end)) break;
      final task = tasks.removeAt(0);
      if (task.at.isAfter(now)) now = task.at;
      try {
        task.route == armAlertEvaluateRoute
            ? await alerting.evaluate(
                projectId: task.body['projectId']! as String,
                issueId: task.body['issueId']! as String,
              )
            : await alerting.deliver(
                projectId: task.body['projectId']! as String,
                deliveryId: task.body['deliveryId']! as String,
              );
      } on ArmServiceException catch (error) {
        expect(error.retryable, isTrue, reason: error.message);
        final int seconds = 10 * (1 << (task.tries > 9 ? 9 : task.tries));
        tasks.add((
          at: now.add(Duration(seconds: seconds > 3600 ? 3600 : seconds)),
          route: task.route,
          body: task.body,
          tries: task.tries + 1,
        ));
      }
    }
    now = end;
  }

  int _captures = 0;

  Future<String> capture({
    String operation = 'pay',
    String severity = 'serious',
    String? environment = 'production',
    String errorType = 'TypeError',
    DateTime? occurredAt,
  }) async {
    _captures += 1;
    return _send(<String, Object?>{
      'captureId': 'capture-$_captures',
      'occurredAt': (occurredAt ?? now).toIso8601String(),
      'source': 'web',
      'severity': severity,
      'feature': 'checkout',
      'operation': operation,
      'errorType': errorType,
      'message': 'card 4242 declined for ada@example.com',
      'stackTrace': '$errorType: x\n    at pay (https://x.example/a.js:1:2)',
      'sessionId': 'session-1',
      'environment': ?environment,
      'appVersion': '2.0.0',
    });
  }

  Future<String> _send(Map<String, Object?> body) async => (await ingest.accept(
    clientId: 'shop',
    key: 'k',
    body: <Object?>[body],
  )).single.issueId;

  Future<void> resolve(String issueId, {String by = 'dev@shop.example'}) =>
      evidence.updateIssueStatus(
        projectId: 'shop',
        issueId: issueId,
        status: ArmIssueStatus.resolved,
        principal: ArmAuthorizedPrincipal(actorId: 'u', actorEmail: by),
      );

  static const ArmAuthorizedPrincipal _admin = ArmAuthorizedPrincipal(
    actorId: 'u',
    actorEmail: 'admin@citadel.example',
  );

  Future<void> channel(
    String id,
    ArmChannelType type,
    List<String> recipients,
  ) => evidence.writeChannel(
    projectId: 'shop',
    channel: ArmNotificationChannel(
      channelId: id,
      displayName: id,
      type: type,
      recipients: recipients,
    ),
    principal: _admin,
  );

  Future<void> policy(
    String id,
    List<ArmPolicyRule> rules, {
    List<String> channels = const <String>[],
    List<String> tags = const <String>[],
  }) => evidence.writePolicy(
    projectId: 'shop',
    policy: ArmPolicyRecord(
      policyId: id,
      displayName: id,
      rules: rules,
      channelIds: channels,
      tags: tags,
    ),
    principal: _admin,
  );

  Future<void> webhookOnSerious() async {
    await channel('hook', ArmChannelType.webhook, <String>[
      'https://hooks.example/secret-path',
    ]);
    await policy('serious', _seriousRule, channels: <String>['hook']);
  }

  Map<String, Object?> alert(String issueId) => _payload(
    '$_registry/platform_alerts/shop/entries/${ArmAlerting.alertIdFor(issueId)}',
  );

  List<Map<String, Object?>> get deliveries => <Map<String, Object?>>[
    for (final String name in fake.store.keys)
      if (name.startsWith('$_registry/platform_alerts/shop/deliveries/'))
        _payload(name),
  ];

  Map<String, Object?> _payload(String name) =>
      jsonDecode(
            (fake.fields(name)!['payload']!
                    as Map<String, Object?>)['stringValue']!
                as String,
          )
          as Map<String, Object?>;
}

const List<ArmPolicyRule> _seriousRule = <ArmPolicyRule>[
  ArmPolicyRule(
    field: ArmPolicyField.severity,
    operator: ArmPolicyOperator.equals,
    value: 'serious',
  ),
];

Map<String, Object?> _string(String value) => <String, Object?>{
  'stringValue': value,
};

Map<String, Object?> _document(String name, Map<String, Object?> fields) =>
    <String, Object?>{'name': name, 'fields': fields};

final class _Keys implements ArmIngestKeyRegistry {
  const _Keys();
  @override
  Future<Set<String>?> targetsOf(String clientId) async => null;
  @override
  Future<bool> verify(String clientId, String key) async => true;
}

void main() {
  test('a new fault is one email to the operator and one signed webhook, and '
      'its repeats are neither', () async {
    final world = _World();
    await world.webhookOnSerious();
    final issueId = await world.capture();
    await world.settle(Duration.zero);

    expect(world.emails, hasLength(1));
    expect(world.emails.single.to, _operator);
    expect(world.emails.single.subject, contains('New fault: checkout · pay'));
    expect(
      world.emails.single.text,
      contains('https://console.example/arm/issues/$issueId?project=shop'),
    );
    final hook = world.webhooks.single;
    final secret = await world.alerting.channelSecret(
      projectId: 'shop',
      channelId: 'hook',
    );
    final signed =
        '${hook.headers['x-citadel-webhook-timestamp']}.${hook.body}';
    expect(
      hook.headers['x-citadel-webhook-signature'],
      'v1=${Hmac(sha256, utf8.encode(secret)).convert(utf8.encode(signed))}',
    );
    expect((jsonDecode(hook.body) as Map)['event'], 'fault.new');

    for (var i = 0; i < 15; i += 1) {
      world.now = world.now.add(const Duration(seconds: 20));
      await world.capture();
    }
    await world.settle();
    expect(world.emails, hasLength(1));
    expect(world.webhooks, hasLength(1));
    expect(world.alert(issueId)['status'], 'firing');
    expect(world.alert(issueId)['occurrenceCount'], 16);
    expect(
      jsonEncode(
        world.fake.fields(
          '$_registry/platform_alerts/shop/entries/'
          '${ArmAlerting.alertIdFor(issueId)}',
        )!['armState'],
      ),
      contains(r'\"outbox\":[]'),
    );
  });

  test('nothing of the fault beyond what names it reaches the registry or a '
      'message', () async {
    final world = _World();
    await world.webhookOnSerious();
    await world.capture();
    await world.settle();
    final written = jsonEncode(<String, Object?>{
      for (final entry in world.fake.store.entries)
        if (entry.key.startsWith(_registry)) entry.key: entry.value,
    });
    for (final text in <String>[
      written,
      world.emails.single.text,
      world.webhooks.single.body,
    ]) {
      expect(text, isNot(contains('4242')));
      expect(text, isNot(contains('ada@example.com')));
      expect(text, isNot(contains('a.js')));
    }
    expect(written, isNot(contains(_client)));
  });

  test('a fault passing the hourly count is said once more', () async {
    final world = _World();
    for (var i = 0; i < 60; i += 1) {
      await world.capture(severity: 'low');
      await world.settle(const Duration(seconds: 30));
    }
    await world.settle();
    expect(world.emails.map((e) => e.subject), <Matcher>[
      contains('New fault'),
      contains('Fault is repeating'),
    ]);
  });

  test('a burst before the first look is one message, not two', () async {
    final world = _World();
    for (var i = 0; i < 40; i += 1) {
      await world.capture();
    }
    await world.settle();
    expect(world.emails, hasLength(1));
  });

  test('a fault that turns serious is said once more', () async {
    final world = _World();
    await world.capture(severity: 'low');
    await world.settle();
    await world.capture(severity: 'serious');
    await world.settle();
    await world.capture(severity: 'serious');
    await world.settle();
    expect(world.emails, hasLength(2));
    expect(world.emails.last.subject, contains('now serious'));
  });

  test('a resolved fault closes its alert, and says so to others', () async {
    final world = _World();
    await world.webhookOnSerious();
    final issueId = await world.capture();
    await world.settle();
    await world.resolve(issueId, by: _operator);
    await world.settle();
    expect(world.alert(issueId)['status'], 'resolved');
    expect(world.alert(issueId)['resolvedBy'], _operator);
    expect(world.emails, hasLength(1), reason: 'they pressed the button');
    expect(world.webhooks, hasLength(2));
    expect(
      (jsonDecode(world.webhooks.last.body) as Map)['event'],
      'fault.resolved',
    );
  });

  test('a resolved fault that returns reopens and is told again', () async {
    final world = _World();
    await world.webhookOnSerious();
    final issueId = await world.capture();
    await world.settle();
    for (var round = 1; round <= 2; round += 1) {
      await world.resolve(issueId, by: _operator);
      await world.settle();
      await world.capture();
      await world.settle();
      expect(world.emails, hasLength(1 + round));
      expect(world.emails.last.subject, contains('Resolved fault is back'));
      expect(world.webhooks, hasLength(1 + 2 * round));
      expect(world.alert(issueId)['status'], 'firing');
      expect(world.alert(issueId).containsKey('resolvedAt'), isFalse);
    }
    final issue = (await world.evidence.listIssues(
      projectId: 'shop',
      query: const ArmIssueQuery(),
    )).issues.single;
    expect(issue.status, ArmIssueStatus.open);
  });

  test('a capture from before the resolution does not reopen it', () async {
    final world = _World();
    final issueId = await world.capture();
    await world.settle();
    final before = world.now.subtract(const Duration(seconds: 30));
    await world.resolve(issueId);
    await world.settle();
    await world.capture(occurredAt: before);
    await world.settle();
    expect(world.emails.where((e) => e.subject.contains('back')), isEmpty);
    expect(world.alert(issueId)['status'], 'resolved');
  });

  test(
    'an alert closed on the Dashboard fires again if the fault goes on',
    () async {
      final world = _World();
      final issueId = await world.capture();
      await world.settle();
      final name =
          '$_registry/platform_alerts/shop/entries/${ArmAlerting.alertIdFor(issueId)}';
      // As the Platform API writes it: the payload, and nothing beside it.
      (world.fake.fields(name)!['payload']!
              as Map<String, Object?>)['stringValue'] =
          jsonEncode(<String, Object?>{
            ...world.alert(issueId),
            'status': 'resolved',
            'resolvedAt': world.now.toIso8601String(),
            'resolvedBy': 'somebody',
          });
      world.now = world.now.add(const Duration(minutes: 5));
      await world.capture();
      await world.settle();
      await world.capture();
      await world.settle();
      expect(world.emails, hasLength(2));
      expect(world.alert(issueId)['status'], 'firing');
    },
  );

  test('a failing webhook is retried until it is taken', () async {
    final world = _World();
    await world.webhookOnSerious();
    world.webhookStatus = 503;
    await world.capture();
    await world.settle(const Duration(minutes: 20));
    expect(world.webhooks, isEmpty);
    expect(world.webhookAttempts, greaterThan(4));
    Map<String, Object?> hook() =>
        world.deliveries.singleWhere((d) => d['channel'] == 'webhook');
    expect(hook()['outcome'], 'retrying');
    expect(hook()['detail'], 'the webhook answered 503');
    expect(hook()['target'], 'hooks.example');

    world.webhookStatus = 200;
    await world.settle(const Duration(hours: 1));
    expect(world.webhooks, hasLength(1));
    expect(hook()['outcome'], 'delivered');
    expect(world.emails, hasLength(1), reason: 'the email was not held up');
  });

  test('past the deadline it is recorded as failed', () async {
    final world = _World();
    await world.webhookOnSerious();
    world.webhookStatus = 500;
    await world.capture();
    await world.settle(const Duration(hours: 26));
    final hook = world.deliveries.singleWhere((d) => d['channel'] == 'webhook');
    expect(hook['outcome'], 'failed');
    expect(hook['detail'], contains('gave up after 24 hours'));
    expect(world.tasks, isEmpty);
  });

  test('a refusal is final and visible', () async {
    final world = _World();
    await world.webhookOnSerious();
    world.webhookStatus = 410;
    await world.capture();
    await world.settle();
    final hook = world.deliveries.singleWhere((d) => d['channel'] == 'webhook');
    expect(hook['outcome'], 'refused');
    expect(world.webhookAttempts, 1);
  });

  test(
    'work lost between recording and queueing is found by the retry',
    () async {
      final world = _World();
      final issueId = await world.capture();
      // The evaluation's own task is queued; the delivery's is refused once.
      world.queueFailures = 1;
      await expectLater(
        world.alerting.evaluate(projectId: 'shop', issueId: issueId),
        throwsA(isA<SocketException>()),
      );
      await world.settle();
      expect(world.emails, hasLength(1));
    },
  );

  test('evaluations racing on one fault say it once', () async {
    final world = _World();
    final issueId = await world.capture();
    world.fake.abortCommits = 2;
    await Future.wait(<Future<void>>[
      for (var i = 0; i < 2; i += 1)
        world.alerting.evaluate(projectId: 'shop', issueId: issueId),
    ]);
    await world.settle();
    expect(world.emails, hasLength(1));
  });

  test(
    'a fault opened while the queue is away is signalled by the resend',
    () async {
      final world = _World()..queueFailures = 1;
      final body = <String, Object?>{
        'captureId': 'capture-x',
        'occurredAt': world.now.toIso8601String(),
        'source': 'web',
        'severity': 'serious',
        'feature': 'checkout',
        'operation': 'pay',
        'errorType': 'E',
        'message': 'm',
        'sessionId': 's',
      };
      await expectLater(
        world._send(body),
        throwsA(
          isA<ArmIngestRejection>().having((e) => e.status, 'status', 503),
        ),
      );
      await world._send(body);
      await world.settle();
      expect(world.emails, hasLength(1));
    },
  );

  test('a queue that refuses does not turn evidence away', () async {
    final world = _World()
      ..queueFailures = 1
      ..queueError = const ArmAlertQueueRefused('403');
    await world.capture();
    expect(world.emails, isEmpty);
  });

  test('switched off, evidence is stored and nothing is queued', () async {
    final world = _World()..enable(enabled: false);
    await world.capture();
    expect(world.tasks, isEmpty);
  });

  test(
    'the standing alerts cover production, and a policy covers all',
    () async {
      final world = _World();
      await world.capture(operation: 'a', environment: 'staging');
      await world.capture(operation: 'b', environment: null);
      await world.settle();
      expect(world.emails.single.subject, contains('checkout · b'));
      await world.channel('team', ArmChannelType.email, <String>[
        'team@shop.example',
      ]);
      await world.policy('all', _seriousRule, channels: <String>['team']);
      await world.capture(operation: 'c', environment: 'staging');
      await world.settle();
      expect(world.emails.last.to, 'team@shop.example');
    },
  );

  test('one person named twice hears once', () async {
    final world = _World();
    await world.channel('me', ArmChannelType.email, <String>[_operator]);
    await world.policy('one', _seriousRule, channels: <String>['me']);
    await world.policy('two', _seriousRule, channels: <String>['me']);
    await world.capture();
    await world.settle();
    expect(world.emails, hasLength(1));
    expect(world.emails.single.text, contains('Policy: one, two'));
  });

  test('a policy tags what it matches, once an incident', () async {
    final world = _World();
    await world.policy(
      'count',
      const <ArmPolicyRule>[
        ArmPolicyRule(
          field: ArmPolicyField.caseCount,
          operator: ArmPolicyOperator.atLeast,
          value: '3',
        ),
      ],
      tags: <String>['noisy'],
    );
    Future<List<String>> tags() async => (await world.evidence.listIssues(
      projectId: 'shop',
      query: const ArmIssueQuery(),
    )).issues.single.tags;
    await world.capture();
    await world.settle();
    expect(await tags(), isEmpty);
    await world.capture();
    await world.settle();
    await world.capture();
    await world.settle();
    expect(await tags(), <String>['noisy']);
  });

  test('a project turned down says less', () async {
    final world = _World();
    await world.alerting.writeProjectSettings(
      projectId: 'shop',
      value: const ArmAlertProjectSettings(operatorAlerts: false),
      updatedBy: 'admin@citadel.example',
    );
    await world.capture();
    await world.settle();
    expect(world.emails, isEmpty);
    // The release before this one still reads the document.
    expect(
      (await world.evidence.readAlerting(projectId: 'shop')).policies,
      isEmpty,
    );
  });

  test(
    'a storm of different faults stops at the hourly cap and says so',
    () async {
      final world = _World();
      for (var i = 0; i < armAlertsPerProjectPerHour + 10; i += 1) {
        await world.capture(operation: 'op$i', errorType: 'E$i');
      }
      await world.settle();
      expect(world.emails, hasLength(armAlertsPerProjectPerHour));
      expect(
        world.emails.last.text,
        contains('Further ones are on the Dashboard'),
      );
      expect(
        world.fake.store.keys.where((k) => k.contains('/shop/entries/')),
        hasLength(armAlertsPerProjectPerHour + 10),
      );
    },
  );

  test('a removed channel is not sent to', () async {
    final world = _World();
    await world.webhookOnSerious();
    world.webhookStatus = 503;
    await world.capture();
    await world.settle();
    world.webhookStatus = 200;
    await world.policy('serious', _seriousRule);
    await world.evidence.deleteChannel(
      projectId: 'shop',
      channelId: 'hook',
      principal: _World._admin,
    );
    await world.settle(const Duration(hours: 1));
    expect(world.webhooks, isEmpty);
    expect(
      world.deliveries.singleWhere((d) => d['channel'] == 'webhook')['outcome'],
      'refused',
    );
  });

  test('Test channel sends for real and records it', () async {
    final world = _World();
    await world.webhookOnSerious();
    var outcome = await world.evidence.testChannel(
      projectId: 'shop',
      channelId: 'hook',
      principal: _World._admin,
    );
    expect(outcome.delivered, isTrue);
    expect(outcome.reached, <String>['hooks.example']);
    expect(
      (jsonDecode(world.webhooks.single.body) as Map)['event'],
      'channel.test',
    );
    world.webhookStatus = 404;
    world.now = world.now.add(const Duration(seconds: 1));
    outcome = await world.evidence.testChannel(
      projectId: 'shop',
      channelId: 'hook',
      principal: _World._admin,
    );
    expect(outcome.delivered, isFalse);
    expect(outcome.reason, contains('404'));
    expect(world.deliveries.map((d) => d['outcome']), <String>[
      'delivered',
      'refused',
    ]);
  });

  group('webhooks', () {
    Future<ArmAlertSendResult> send(
      String url, {
      String resolvesTo = '203.0.113.9',
    }) =>
        createArmAlertWebhookSender(
          client: MockClient((_) async => http.Response('', 302)),
          lookup: (_) async => <InternetAddress>[InternetAddress(resolvesTo)],
        )(
          url: Uri.parse(url),
          secret: 's',
          event: 'e',
          body: const <String, Object?>{},
          deliveryId: 'd',
        );

    test('never reach inwards', () async {
      for (final address in <String>[
        '127.0.0.1',
        '10.1.2.3',
        '172.20.0.1',
        '192.168.1.1',
        '169.254.169.254',
        '100.64.0.1',
        '0.0.0.0',
        '::1',
        'fd00::1',
        'fe80::1',
        '::ffff:10.0.0.1',
      ]) {
        final result = await send('https://x.example', resolvesTo: address);
        expect(
          result.detail,
          contains('not a public address'),
          reason: address,
        );
      }
      expect(
        (await send('https://169.254.169.254/')).detail,
        contains('public'),
      );
      expect(
        (await send('http://x.example')).outcome,
        ArmAlertSendOutcome.refused,
      );
    });

    test('are not followed elsewhere', () async {
      expect(
        (await send('https://x.example')).detail,
        'the webhook answered 302',
      );
    });
  });

  test('email outside production goes to the log', () async {
    final lines = <String>[];
    final sender = createArmAlertEmailSender(
      client: MockClient((_) async => fail('nothing may be sent')),
      readSecret: (_) async => fail('no key may be read'),
      log: lines.add,
    );
    final result = await sender(
      settings: const ArmAlertSettings(),
      to: 'a@b.example',
      subject: 's',
      text: 't',
      deliveryId: 'd',
    );
    expect(result.outcome, ArmAlertSendOutcome.delivered);
    expect(lines.single, contains('citadelOutboundSink'));
  });

  test(
    'email carries its delivery id, and tells a bad address from a bad day',
    () async {
      late http.Request seen;
      var status = 200;
      final sender = createArmAlertEmailSender(
        client: MockClient((http.Request request) async {
          seen = request;
          return http.Response('{}', status);
        }),
        readSecret: (_) async => 'key\n',
      );
      Future<ArmAlertSendOutcome> send() async => (await sender(
        settings: const ArmAlertSettings(
          emailTransport: ArmAlertEmailTransport.resend,
          emailFrom: 'arm@citadel.example',
          emailSecretVersion: 'v',
        ),
        to: 'a@b.example',
        subject: 's',
        text: 't',
        deliveryId: 'd1',
      )).outcome;
      expect(await send(), ArmAlertSendOutcome.delivered);
      expect(seen.headers['idempotency-key'], 'arm-d1');
      expect(seen.headers['authorization'], 'Bearer key');
      for (final MapEntry(key: code, value: outcome)
          in <int, ArmAlertSendOutcome>{
            422: ArmAlertSendOutcome.refused,
            429: ArmAlertSendOutcome.failed,
            500: ArmAlertSendOutcome.failed,
            403: ArmAlertSendOutcome.failed,
          }.entries) {
        status = code;
        expect(await send(), outcome, reason: '$code');
      }
    },
  );

  test(
    'a task is queued once, retried when the queue is away, and refused loudly',
    () async {
      final answers = <int>[503, 200, 409, 403];
      final bodies = <Map<String, Object?>>[];
      final queue = createCloudTasksArmAlertQueue(
        tasks_api.CloudTasksApi(
          MockClient((http.Request request) async {
            bodies.add(jsonDecode(request.body) as Map<String, Object?>);
            return http.Response(
              '{}',
              answers.removeAt(0),
              headers: <String, String>{'content-type': 'application/json'},
            );
          }),
        ),
        sleep: (_) async {},
      );
      Future<void> send() => queue(
        settings: const ArmAlertSettings(
          queue: 'projects/p/locations/l/queues/q',
          serviceUrl: 'https://evidence.example',
          audience: 'aud',
          callerServiceAccount: 'queue@citadel.example',
        ),
        route: armAlertEvaluateRoute,
        body: const <String, Object?>{'projectId': 'shop'},
        name: 'n',
      );
      await send();
      await send();
      await expectLater(send(), throwsA(isA<ArmAlertQueueRefused>()));
      final request =
          (bodies.first['task']! as Map<String, Object?>)['httpRequest']!
              as Map<String, Object?>;
      expect(
        request['url'],
        'https://evidence.example/v1/internal/arm-alerts/evaluate',
      );
      expect(request['oidcToken'], <String, Object?>{
        'serviceAccountEmail': 'queue@citadel.example',
        'audience': 'aud',
      });
    },
  );

  test('the task routes answer the queue and nobody else', () async {
    final world = _World();
    final issueId = await world.capture();
    final handler = createArmPrivateServiceHandler(
      service: world.evidence,
      alerting: world.alerting,
      authorizer: (ArmAuthorizationRequest request) async =>
          const ArmAuthorizedPrincipal(actorId: 'api'),
      authorizeAlertTask: createGoogleOidcAlertTaskAuthorizer(
        expectedAudience: 'aud',
        callerServiceAccount: () async => 'queue@citadel.example',
        clock: () => world.now,
        httpClient: MockClient(
          (http.Request request) async => http.Response(
            jsonEncode(<String, Object?>{
              'email': request.url.queryParameters['id_token'],
              'email_verified': 'true',
              'aud': 'aud',
              'iss': 'https://accounts.google.com',
              'exp':
                  '${world.now.add(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000}',
            }),
            200,
          ),
        ),
      ),
    );
    Future<int> post(String token) async => (await handler(
      Request(
        'POST',
        Uri.parse('https://evidence.example/v1/internal/arm-alerts/evaluate'),
        headers: <String, String>{
          'authorization': token,
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{
          'projectId': 'shop',
          'issueId': issueId,
        }),
      ),
    )).statusCode;
    expect(await post(''), 401);
    expect(await post('Bearer platform-api@citadel.example'), 403);
    expect(await post('Bearer queue@citadel.example'), 200);
    // And the queue's token opens nothing else: every other route goes to the
    // evidence authorizer, which does not know it.
  });

  test('settings and secrets are served, and only a named operator changes '
      'them', () async {
    final world = _World();
    await world.webhookOnSerious();
    final handler = createArmPrivateServiceHandler(
      service: world.evidence,
      alerting: world.alerting,
      authorizer: (ArmAuthorizationRequest request) async =>
          const ArmAuthorizedPrincipal(
            actorId: 'u',
            actorEmail: 'admin@citadel.example',
          ),
    );
    Future<Map<String, Object?>> call(
      String method,
      String path, [
      Object? body,
    ]) async {
      final response = await handler(
        Request(
          method,
          Uri.parse('https://e.example/v1/projects/shop/arm/alerting/$path'),
          headers: const <String, String>{
            'authorization': 'Bearer x',
            'content-type': 'application/json',
          },
          body: body == null ? null : jsonEncode(body),
        ),
      );
      return <String, Object?>{
        'status': response.statusCode,
        ...jsonDecode(await response.readAsString()) as Map<String, Object?>,
      };
    }

    final read = await call('GET', 'settings');
    expect(read['sending'], isTrue);
    expect(read['operatorRecipients'], <String>[_operator]);
    expect(read['repeatCount'], 20);
    final written = await call('PUT', 'settings', <String, Object?>{
      'operatorAlerts': true,
      'repeatCount': 5,
      'environments': <String>['production', 'staging'],
    });
    expect(written['repeatCount'], 5);
    expect(
      (await call('PUT', 'settings', <String, Object?>{
        'repeatCount': 0,
      }))['status'],
      400,
    );
    final secret = await call('POST', 'channels/hook/secret');
    expect(
      (await call('POST', 'channels/hook/secret'))['secret'],
      secret['secret'],
    );
    expect(
      (await call('POST', 'channels/hook/rotate-secret'))['secret'],
      isNot(secret['secret']),
    );
    expect((await call('POST', 'channels/none/secret'))['status'], 404);
  });
}
