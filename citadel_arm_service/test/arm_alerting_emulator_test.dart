@Tags(<String>['emulator'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:citadel_arm_service/citadel_arm_service.dart';
import 'package:googleapis/firestore/v1.dart' as firestore_api;
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

/// Alerting's transactions, preconditions and paging against real Firestore.
/// The rules are `arm_alerting_test.dart`'s, over a fake that says what it is
/// told Firestore says; this is where that is checked.
void main() {
  final String host = Platform.environment['FIRESTORE_EMULATOR_HOST'] ?? '';
  final String? skip = host.isEmpty
      ? 'Set FIRESTORE_EMULATOR_HOST to run this against the emulator.'
      : null;
  const String root = 'projects/demo-citadel-arm/databases/(default)/documents';
  final String client = 'alerts-${DateTime.now().microsecondsSinceEpoch}';

  late firestore_api.FirestoreApi api;
  late ArmIngestService ingest;
  late ArmPrivateService evidence;
  late ArmAlerting alerting;
  final List<({String route, Map<String, Object?> body})> tasks =
      <({String route, Map<String, Object?> body})>[];
  final List<String> sent = <String>[];

  setUp(() async {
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
    final _Router router = _Router();
    final ArmAlertSignal signal = ArmAlertSignal(
      settings: settings,
      queue: queue,
    );
    ingest = ArmIngestService(
      keys: _Keys(),
      router: router,
      store: FirestoreArmIngestStore(firestoreApi: api),
      rateLimiter: ArmIngestRateLimiter(capturesPerMinute: 1000),
      alerts: signal,
    );
    evidence = ArmPrivateService(
      alerts: signal,
      repository: FirestoreArmEvidenceRepository(
        firestoreApi: api,
        router: router,
        registryProjectId: 'demo-citadel-arm',
      ),
    );
    alerting = ArmAlerting(
      firestoreApi: api,
      router: router,
      registryDocumentsRoot: root,
      settings: settings,
      queue: queue,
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

  var captures = 0;
  Future<String> capture() async {
    captures += 1;
    return (await ingest.accept(
      clientId: client,
      key: 'k',
      body: <Object?>[
        <String, Object?>{
          'captureId': 'c$captures',
          'occurredAt': DateTime.now().toUtc().toIso8601String(),
          'source': 'web',
          'severity': 'serious',
          'feature': client,
          'operation': 'pay',
          'errorType': 'E',
          'message': 'm',
          'sessionId': 's',
        },
      ],
    )).single.issueId;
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

  Future<Map<String, Object?>> entry(String issueId, String field) async =>
      jsonDecode(
            (await api.projects.databases.documents.get(
              '$root/platform_alerts/$client/entries/'
              '${ArmAlerting.alertIdFor(issueId)}',
            )).fields![field]!.stringValue!,
          )
          as Map<String, Object?>;

  test('opens, folds, resolves, returns — once each', skip: skip, () async {
    final issueId = await capture();
    await capture();
    // Several evaluations at once, as a queue may run them.
    await Future.wait(<Future<void>>[
      for (var i = 0; i < 4; i += 1)
        alerting.evaluate(projectId: client, issueId: issueId),
    ]);
    await drain();
    expect(sent, hasLength(1));
    expect((await entry(issueId, 'payload'))['status'], 'firing');
    expect((await entry(issueId, 'armState'))['outbox'], isEmpty);

    await evidence.updateIssueStatus(
      projectId: client,
      issueId: issueId,
      status: ArmIssueStatus.resolved,
      principal: const ArmAuthorizedPrincipal(
        actorId: 'u',
        actorEmail: 'operator@e.example',
      ),
    );
    await drain();
    expect((await entry(issueId, 'payload'))['status'], 'resolved');
    expect(sent, hasLength(1));

    await capture();
    await drain();
    await capture();
    await drain();
    expect(sent, hasLength(2));
    expect(sent.last, contains('back'));

    final secret = await alerting.channelSecret(
      projectId: client,
      channelId: 'hook',
    );
    expect(
      await alerting.channelSecret(projectId: client, channelId: 'hook'),
      secret,
    );
  });

  test('pages mixed timestamps in order', skip: skip, () async {
    final base = DateTime.utc(2026, 9, 1);
    final String issue = 'issue-$client';
    await api.projects.databases.documents.commit(
      firestore_api.CommitRequest(
        writes: <firestore_api.Write>[
          for (var i = 0; i < 230; i += 1)
            firestore_api.Write(
              update: firestore_api.Document(
                name: '$root/armCases/$client-${'$i'.padLeft(4, '0')}',
                fields: encodeArmFields(<String, dynamic>{
                  'caseId': '$client-${'$i'.padLeft(4, '0')}',
                  'issueId': issue,
                  'createdAt': i.isEven
                      ? base.add(Duration(seconds: i ~/ 2))
                      : base.add(Duration(seconds: i ~/ 2)).toIso8601String(),
                }),
              ),
            ),
        ],
      ),
      'projects/demo-citadel-arm/databases/(default)',
    );
    final ids = <String>[];
    String? token;
    do {
      final page = await evidence.listCases(
        projectId: client,
        query: ArmCaseQuery(
          pageSize: 40,
          issueId: issue,
          cursor: token == null ? null : decodeArmPageToken(token),
        ),
      );
      ids.addAll(page.cases.map((item) => item.caseId));
      token = page.nextPageToken;
    } while (token != null);
    expect(ids, <String>[
      for (var i = 229; i >= 0; i -= 1) '$client-${'$i'.padLeft(4, '0')}',
    ]);
  });
}

final class _Keys implements ArmIngestKeyRegistry {
  @override
  Future<Set<String>?> targetsOf(String clientId) async => null;
  @override
  Future<bool> verify(String clientId, String key) async => true;
}

final class _Router implements ArmProjectRouter {
  @override
  Future<ArmProjectTarget> resolve(
    String projectId, {
    ArmRoutedOffering offering = ArmRoutedOffering.evidence,
  }) async => ArmProjectTarget(
    projectId: projectId,
    customerProjectId: 'demo-citadel-arm',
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
