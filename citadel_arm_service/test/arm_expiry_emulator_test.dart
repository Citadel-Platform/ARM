@Tags(<String>['emulator'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:citadel_arm_service/citadel_arm_service.dart';
import 'package:googleapis/firestore/v1.dart' as firestore_api;
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

/// What expires, what never does, and what a fault that comes back after its
/// evidence has gone is called (A3), against real Firestore. The emulator runs
/// no TTL, so [ttl] deletes exactly what a policy on `expireAt` would.
void main() {
  final String host = Platform.environment['FIRESTORE_EMULATOR_HOST'] ?? '';
  final String? skip = host.isEmpty
      ? 'Set FIRESTORE_EMULATOR_HOST to run this against the emulator.'
      : null;

  late String gcp;
  late String root;
  late String client;
  late DateTime now;
  late firestore_api.FirestoreApi api;
  late ArmIngestService ingest;
  late ArmPrivateService evidence;
  late ArmAlerting alerting;
  late List<({String route, Map<String, Object?> body})> tasks;
  late List<String> sent;
  var run = 0;

  const ArmAuthorizedPrincipal operator = ArmAuthorizedPrincipal(
    actorId: 'u',
    actorEmail: 'somebody@e.example',
  );

  setUp(() {
    run += 1;
    client = 'expiry-${DateTime.now().microsecondsSinceEpoch}-$run';
    // A Firestore of its own, so the backfill sees one test's records.
    gcp = 'demo-$client';
    root = 'projects/$gcp/databases/(default)/documents';
    now = DateTime.utc(2027, 1, 10, 9);
    tasks = <({String route, Map<String, Object?> body})>[];
    sent = <String>[];
    api = firestore_api.FirestoreApi(_Admin(), rootUrl: 'http://$host/');
    Future<ArmAlertSettings> settings() async => const ArmAlertSettings(
      enabled: true,
      queue: 'q',
      serviceUrl: 'https://e.example',
      callerServiceAccount: 'q@e.example',
      operatorRecipients: <String>['operator@e.example'],
    );
    Future<void> queue({
      required ArmAlertSettings settings,
      required String route,
      required Map<String, Object?> body,
      required String name,
      DateTime? at,
    }) async => tasks.add((route: route, body: body));
    final _Router router = _Router(gcp);
    final ArmAlertSignal signal = ArmAlertSignal(
      settings: settings,
      queue: queue,
    );
    ingest = ArmIngestService(
      keys: FirestoreArmIngestKeyRegistry(
        firestoreApi: api,
        registryProjectId: gcp,
        clock: () => now,
      ),
      router: router,
      store: FirestoreArmIngestStore(firestoreApi: api),
      rateLimiter: ArmIngestRateLimiter(capturesPerMinute: 1000),
      alerts: signal,
      keyUse: createFirestoreArmKeyUseRecorder(firestoreApi: api),
      clock: () => now,
    );
    evidence = ArmPrivateService(
      alerts: signal,
      clock: () => now,
      keyUse: createFirestoreArmKeyUseReader(firestoreApi: api, router: router),
      repository: FirestoreArmEvidenceRepository(
        firestoreApi: api,
        router: router,
        registryProjectId: gcp,
        clock: () => now,
      ),
    );
    alerting = ArmAlerting(
      firestoreApi: api,
      router: router,
      registryDocumentsRoot: root,
      settings: settings,
      queue: queue,
      clock: () => now,
      sendEmail:
          ({
            required ArmAlertSettings settings,
            required String to,
            required String subject,
            required String text,
            required String deliveryId,
          }) async {
            sent.add(subject);
            return (outcome: ArmAlertSendOutcome.delivered, detail: null);
          },
      sendWebhook:
          ({
            required Uri url,
            required String secret,
            required String event,
            required Map<String, Object?> body,
            required String deliveryId,
          }) async => (outcome: ArmAlertSendOutcome.delivered, detail: null),
    );
  });

  Future<void> put(String path, Map<String, dynamic> fields) =>
      api.projects.databases.documents.patch(
        firestore_api.Document(fields: encodeArmFields(fields)),
        '$root/$path',
      );

  Future<Map<String, firestore_api.Value>?> get(String path) async {
    try {
      return (await api.projects.databases.documents.get(
            '$root/$path',
          )).fields ??
          const <String, firestore_api.Value>{};
    } on firestore_api.DetailedApiRequestError catch (error) {
      if (error.status == 404) return null;
      rethrow;
    }
  }

  DateTime? expiry(Map<String, firestore_api.Value>? fields) =>
      DateTime.tryParse(fields?[armExpiryField]?.timestampValue ?? '')?.toUtc();

  Future<void> issueKey(String key) =>
      put('arm_projects/$client', {'projectId': client, 'ingestKey': key});

  var captures = 0;
  Future<ArmIngestOutcome> capture({
    DateTime? occurredAt,
    String key = 'k',
  }) async {
    captures += 1;
    return (await ingest.accept(
      clientId: client,
      key: key,
      body: <Object?>[
        <String, Object?>{
          'captureId': 'c$captures',
          'occurredAt': (occurredAt ?? now).toIso8601String(),
          'source': 'web',
          'severity': 'moderate',
          'feature': client,
          'operation': 'pay',
          'errorType': 'E',
          'message': 'm',
          'sessionId': 's',
        },
      ],
    )).single;
  }

  Future<void> drain() async {
    while (tasks.isNotEmpty) {
      final task = tasks.removeAt(0);
      task.route == armAlertEvaluateRoute
          ? await alerting.evaluate(
              projectId: client,
              issueId: task.body['issueId']! as String,
            )
          : await alerting.deliver(
              projectId: client,
              deliveryId: task.body['deliveryId']! as String,
            );
    }
  }

  Future<void> setCase(String caseId, ArmCaseStatus status) =>
      evidence.updateCaseStatus(
        projectId: client,
        caseId: caseId,
        status: status,
        principal: operator,
      );

  Future<void> setIssue(String issueId, ArmIssueStatus status) =>
      evidence.updateIssueStatus(
        projectId: client,
        issueId: issueId,
        status: status,
        principal: operator,
      );

  Future<int> ttl() async {
    var deleted = 0;
    for (final (String parent, String collection) in <(String, String)>[
      (root, 'armCases'),
      (root, 'armIssues'),
      ('$root/platform_alerts/$client', 'entries'),
      ('$root/platform_alerts/$client', 'deliveries'),
    ]) {
      String? token;
      do {
        final listed = await api.projects.databases.documents.list(
          parent,
          collection,
          pageSize: 300,
          pageToken: token,
        );
        for (final document
            in listed.documents ?? const <firestore_api.Document>[]) {
          if (expiry(document.fields)?.isBefore(now) ?? false) {
            await api.projects.databases.documents.delete(document.name!);
            deleted += 1;
          }
        }
        token = listed.nextPageToken;
      } while (token != null && token.isNotEmpty);
    }
    return deleted;
  }

  String alertPath(String issueId) =>
      'platform_alerts/$client/entries/${ArmAlerting.alertIdFor(issueId)}';

  test('close, reopen, close again; open never expires', skip: skip, () async {
    await issueKey('k');
    final opened = await capture();
    final String path = 'armCases/${opened.caseId}';
    expect(expiry(await get(path)), isNull);
    for (final ArmCaseStatus status in <ArmCaseStatus>[
      ArmCaseStatus.acknowledged,
      ArmCaseStatus.triaging,
      ArmCaseStatus.monitoring,
      ArmCaseStatus.newCase,
    ]) {
      await setCase(opened.caseId, status);
      expect(expiry(await get(path)), isNull, reason: status.name);
    }
    await setCase(opened.caseId, ArmCaseStatus.closed);
    expect(expiry(await get(path)), now.add(const Duration(days: 90)));

    now = now.add(const Duration(days: 60));
    await setCase(opened.caseId, ArmCaseStatus.newCase);
    expect(expiry(await get(path)), isNull);
    now = now.add(const Duration(days: 400));
    expect(await ttl(), greaterThanOrEqualTo(0));
    expect(await get(path), isNotNull, reason: 'open for over a year');

    await setCase(opened.caseId, ArmCaseStatus.resolved);
    expect(expiry(await get(path)), now.add(const Duration(days: 90)));
    now = now.add(const Duration(days: 89));
    await ttl();
    expect(await get(path), isNotNull);
    now = now.add(const Duration(days: 2));
    await ttl();
    expect(await get(path), isNull);
    expect(await get('armIssues/${opened.issueId}'), isNotNull);
    await expectLater(
      evidence.getCaseDetail(projectId: client, caseId: opened.caseId),
      throwsA(
        isA<ArmServiceException>().having(
          (e) => e.message,
          'message',
          contains('90 days'),
        ),
      ),
    );
  });

  test('a fault takes its untouched cases with it', skip: skip, () async {
    await issueKey('k');
    final first = await capture();
    now = now.add(const Duration(minutes: 1));
    final working = await capture();
    now = now.add(const Duration(minutes: 1));
    final byHand = await capture();
    await setCase(working.caseId, ArmCaseStatus.triaging);
    await setCase(byHand.caseId, ArmCaseStatus.closed);
    final DateTime? own = expiry(await get('armCases/${byHand.caseId}'));

    now = now.add(const Duration(minutes: 5));
    await setIssue(first.issueId, ArmIssueStatus.resolved);
    final closed = await get('armCases/${first.caseId}');
    expect(closed!['status']!.stringValue, 'resolved');
    expect(expiry(closed), now.add(const Duration(days: 90)));
    expect(expiry(await get('armCases/${working.caseId}')), isNull);
    expect(expiry(await get('armCases/${byHand.caseId}')), own);

    // From before it was resolved, arriving after: filed with the others.
    final DateTime before = now.subtract(const Duration(minutes: 1));
    now = now.add(const Duration(minutes: 5));
    final late = await capture(occurredAt: before);
    expect(late.transition, ArmAlertTransition.repeated);
    expect(expiry(await get('armCases/${late.caseId}')), isNotNull);

    await setIssue(first.issueId, ArmIssueStatus.open);
    for (final String id in <String>[first.caseId, late.caseId]) {
      final reopened = await get('armCases/$id');
      expect(reopened!['status']!.stringValue, 'new');
      expect(expiry(reopened), isNull);
    }
    expect(expiry(await get('armCases/${byHand.caseId}')), own);
  });

  test('more cases than one page close together', skip: skip, () async {
    await issueKey('k');
    final opened = await capture();
    await api.projects.databases.documents.commit(
      firestore_api.CommitRequest(
        writes: <firestore_api.Write>[
          for (var i = 0; i < 450; i += 1)
            firestore_api.Write(
              update: firestore_api.Document(
                name: '$root/armCases/bulk-$i',
                fields: encodeArmFields(<String, dynamic>{
                  'caseId': 'bulk-$i',
                  'issueId': opened.issueId,
                  'createdAt': now,
                }),
              ),
            ),
        ],
      ),
      'projects/$gcp/databases/(default)',
    );
    await setIssue(opened.issueId, ArmIssueStatus.closed);
    var stamped = 0;
    for (var i = 0; i < 450; i += 1) {
      if (expiry(await get('armCases/bulk-$i')) != null) stamped += 1;
    }
    expect(stamped, 450);
    now = now.add(const Duration(days: 91));
    expect(await ttl(), greaterThanOrEqualTo(451));
  });

  test('a returned fault after expiry alerts once', skip: skip, () async {
    await issueKey('k');
    // Resolved in ARM: the issue remembers, though everything else is gone.
    final first = await capture();
    await drain();
    expect(sent, hasLength(1));
    await setIssue(first.issueId, ArmIssueStatus.resolved);
    await drain();
    sent.clear();
    expect(expiry(await get(alertPath(first.issueId))), isNotNull);
    now = now.add(const Duration(days: 92));
    await ttl();
    expect(await get('armCases/${first.caseId}'), isNull);
    expect(await get(alertPath(first.issueId)), isNull);

    // Touching an old fault is not the fault coming back.
    await setIssue(first.issueId, ArmIssueStatus.monitoring);
    await drain();
    expect(sent, isEmpty);
    await setIssue(first.issueId, ArmIssueStatus.resolved);
    await drain();

    now = now.add(const Duration(hours: 1));
    expect((await capture()).transition, ArmAlertTransition.opened);
    now = now.add(const Duration(minutes: 1));
    expect((await capture()).transition, ArmAlertTransition.repeated);
    await drain();
    expect(sent, hasLength(1));
    expect(sent.single, contains('back'));
    expect(
      expiry(await get(alertPath(first.issueId))),
      isNull,
      reason: 'a firing alert never expires',
    );
  });

  test(
    'an open fault whose cases were closed and expired returns once',
    skip: skip,
    () async {
      await issueKey('k');
      final first = await capture();
      await drain();
      await setCase(first.caseId, ArmCaseStatus.closed);
      sent.clear();
      // Due, but TTL has not got to it: the same answer.
      now = now.add(const Duration(days: 90, hours: 1));
      expect((await capture()).transition, ArmAlertTransition.opened);
      now = now.add(const Duration(minutes: 1));
      expect((await capture()).transition, ArmAlertTransition.repeated);
      await drain();
      expect(sent, hasLength(1));
      expect(sent.single, contains('back'));
    },
  );

  test('an open case keeps a quiet fault known', skip: skip, () async {
    await issueKey('k');
    await capture();
    await drain();
    sent.clear();
    now = now.add(const Duration(days: 200));
    expect((await capture()).transition, ArmAlertTransition.repeated);
    await drain();
    expect(sent, isEmpty);
  });

  test('a refired alert loses its expiry', skip: skip, () async {
    await issueKey('k');
    final first = await capture();
    await drain();
    await setIssue(first.issueId, ArmIssueStatus.resolved);
    await drain();
    expect(expiry(await get(alertPath(first.issueId))), isNotNull);
    now = now.add(const Duration(days: 89));
    await capture();
    await drain();
    expect(expiry(await get(alertPath(first.issueId))), isNull);
    now = now.add(const Duration(days: 300));
    await ttl();
    expect(await get(alertPath(first.issueId)), isNotNull);
  });

  test(
    'the old key works until its overlap ends or it is revoked',
    skip: skip,
    () async {
      Future<void> rotated(DateTime until) => put('arm_projects/$client', {
        'ingestKey': 'new',
        'previousKey': <String, dynamic>{
          'hash': armIngestKeyHash('old'),
          'expiresAt': until,
        },
      });
      Matcher refused() => throwsA(
        isA<ArmIngestRejection>().having((e) => e.status, 'status', 401),
      );

      await rotated(now.add(const Duration(days: 7)));
      await capture(key: 'old');
      await capture(key: 'new');
      await expectLater(capture(key: 'other'), refused());
      final Map<String, DateTime> uses = await evidence.keyUse(client);
      expect(uses.keys.toSet(), <String>{
        armIngestKeyId('old'),
        armIngestKeyId('new'),
      });
      expect(uses.values.toSet(), <DateTime>{now});

      now = now.add(const Duration(days: 6));
      await capture(key: 'old');
      now = now.add(const Duration(days: 1));
      await expectLater(capture(key: 'old'), refused());
      await capture(key: 'new');

      // Revoked early: refused once the minute's cache has passed.
      await rotated(now.add(const Duration(days: 7)));
      now = now.add(const Duration(minutes: 2));
      await capture(key: 'old');
      await put('arm_projects/$client', {'ingestKey': 'new'});
      now = now.add(const Duration(seconds: 61));
      await expectLater(capture(key: 'old'), refused());
      await capture(key: 'new');
    },
  );

  test('backfill: dry run, apply, repeat', skip: skip, () async {
    DateTime ago(int days) => now.subtract(Duration(days: days));
    await put('platform_projects/$client', {'projectId': client});
    await put('armIssues/over', {
      'status': 'resolved',
      'statusUpdatedAt': ago(5),
    });
    await put('armIssues/live', {'status': 'open'});
    Future<void> armCase(String id, Map<String, dynamic> fields) => put(
      'armCases/$id',
      {'caseId': id, 'issueId': 'live', 'createdAt': ago(300), ...fields},
    );
    await armCase('open', {});
    await armCase('working', {'status': 'triaging', 'issueId': 'over'});
    await armCase('untouched', {'issueId': 'over'});
    await armCase('old', {'status': 'closed', 'statusUpdatedAt': ago(200)});
    // As an older writer stored it.
    await armCase('recent', {
      'status': 'resolved',
      'statusUpdatedAt': ago(10).toIso8601String(),
    });
    await armCase('stale', {'status': 'new', armExpiryField: ago(1)});
    await armCase('done', {'status': 'closed', armExpiryField: now});
    final String alerts = 'platform_alerts/$client';
    await put('$alerts/entries/firing', {
      'status': 'firing',
      'lastSeenAt': ago(400),
    });
    await put('$alerts/entries/seen', {
      'status': 'acknowledged',
      'lastSeenAt': ago(400),
    });
    await put('$alerts/entries/over', {
      'status': 'resolved',
      'lastSeenAt': ago(400),
      'payload': jsonEncode({'resolvedAt': ago(20).toIso8601String()}),
    });
    await put('$alerts/deliveries/d', {'attemptedAt': ago(400)});

    final ArmExpiryBackfill backfill = ArmExpiryBackfill(
      firestoreApi: api,
      router: _Router(gcp),
      registryDocumentsRoot: root,
      pageSize: 3,
      clock: () => now,
    );
    Map<String, ArmExpiryCount> by(List<ArmExpiryCount> counts) => {
      for (final ArmExpiryCount count in counts) count.collection: count,
    };

    final dry = by(await backfill.run());
    expect(dry['armCases']!.read, 7);
    expect(dry['armCases']!.toStamp, 2);
    expect(dry['armCases']!.toClear, 1);
    expect(dry['armCases']!.alreadyStamped, 1);
    expect(dry['armCases']!.openUnderResolvedFault, 1);
    expect(dry['entries']!.toStamp, 1);
    expect(dry['deliveries']!.toStamp, 1);
    expect(dry.values.map((c) => c.written), everyElement(0));
    expect(expiry(await get('armCases/old')), isNull);
    expect(expiry(await get('armCases/stale')), ago(1));

    final applied = by(await backfill.run(apply: true));
    expect(applied['armCases']!.written, 3);
    expect(applied['entries']!.written, 1);
    expect(applied['deliveries']!.written, 1);
    final DateTime grace = now.add(const Duration(days: 30));
    expect(expiry(await get('armCases/old')), grace);
    expect(
      expiry(await get('armCases/recent')),
      now.add(const Duration(days: 80)),
    );
    expect(expiry(await get('$alerts/deliveries/d')), grace);
    expect(
      expiry(await get('$alerts/entries/over')),
      now.add(const Duration(days: 70)),
    );
    for (final String open in <String>[
      'armCases/open',
      'armCases/working',
      'armCases/untouched',
      'armCases/stale',
      '$alerts/entries/firing',
      '$alerts/entries/seen',
    ]) {
      final held = await get(open);
      expect(held, isNotNull, reason: open);
      expect(expiry(held), isNull, reason: open);
    }

    now = now.add(const Duration(days: 3));
    final again = by(await backfill.run(apply: true));
    expect(again.values.map((c) => c.written), everyElement(0));
    expect(expiry(await get('armCases/old')), grace, reason: 'not pushed back');

    final cascade = by(await backfill.run(apply: true, closeWithIssue: true));
    expect(cascade['armCases']!.written, 1);
    expect(
      (await get('armCases/untouched'))!['status']!.stringValue,
      'resolved',
    );
    expect(expiry(await get('armCases/working')), isNull);
    expect(
      by(
        await backfill.run(apply: true, closeWithIssue: true),
      ).values.map((c) => c.written),
      everyElement(0),
    );
  });

  test('a grace period under a week is refused', () {
    expect(
      () => ArmExpiryBackfill(
        firestoreApi: api,
        router: _Router(gcp),
        registryDocumentsRoot: root,
        grace: const Duration(days: 1),
      ),
      throwsArgumentError,
    );
  });
}

final class _Router implements ArmProjectRouter {
  const _Router(this.gcp);
  final String gcp;
  @override
  Future<ArmProjectTarget> resolve(
    String projectId, {
    ArmRoutedOffering offering = ArmRoutedOffering.evidence,
  }) async => ArmProjectTarget(
    projectId: projectId,
    customerProjectId: gcp,
    databaseId: '(default)',
  );
}

final class _Admin extends http.BaseClient {
  final http.Client _inner = http.Client();
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    request.headers['Authorization'] = 'Bearer owner';
    return _inner.send(request);
  }
}
