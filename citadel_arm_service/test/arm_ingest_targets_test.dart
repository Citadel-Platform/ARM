import 'dart:convert';

import 'package:arm_tooling_core/arm_tooling_core.dart'
    show ArmCaptureRequest, CitadelServiceArmReporter, buildArmIssueId;
import 'package:citadel_arm_service/citadel_arm_service.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

/// ARM targets (00-10 ARM-1) and the SDK config route (ARM-4.1).
///
/// Pinned: a capture is attributed to exactly one target — the one it names,
/// or `default`; a target the project never declared is refused by name; the
/// `citadel` target is always open to Citadel's own services; `/v1/config`
/// checks the key, writes nothing and says whether tickets are on.
final DateTime _now = DateTime.utc(2026, 12, 4, 9);

Map<String, Object?> _capture({
  String id = 'cap-1',
  String? target,
  Map<String, Object?> tags = const {},
}) => <String, Object?>{
  'captureId': id,
  'occurredAt': _now.toIso8601String(),
  'source': 'web',
  'feature': 'checkout',
  'operation': 'pay',
  'errorType': 'TypeError',
  'message': 'x is undefined',
  'sessionId': 's-1',
  'tags': tags,
  'target': ?target,
};

final class _Keys implements ArmIngestKeyRegistry {
  _Keys(this.targets);
  final Set<String>? targets;
  @override
  Future<bool> verify(String clientId, String key) async =>
      clientId == 'client-a' && key == 'key-a';
  @override
  Future<Set<String>?> targetsOf(String clientId) async => targets;
}

final class _Router implements ArmProjectRouter {
  _Router({this.evidenceOff = false, this.helpdeskOff = false});
  final bool evidenceOff;
  final bool helpdeskOff;
  @override
  Future<ArmProjectTarget> resolve(
    String projectId, {
    ArmRoutedOffering offering = ArmRoutedOffering.evidence,
  }) async {
    if ((offering == ArmRoutedOffering.evidence && evidenceOff) ||
        (offering == ArmRoutedOffering.helpdesk && helpdeskOff)) {
      throw ArmServiceException(
        code: ArmServiceErrorCode.failedPrecondition,
        message: '${offering.label} is not set up for this client yet.',
      );
    }
    return ArmProjectTarget(
      projectId: projectId,
      customerProjectId: 'cp',
      databaseId: offering.databaseId,
    );
  }
}

final class _Store implements ArmIngestStore {
  final List<ArmCaptureRequest> requests = <ArmCaptureRequest>[];
  @override
  Future<bool> openTicket({
    required ArmProjectTarget target,
    required ArmTicketRecord ticket,
  }) async => false;
  @override
  Future<ArmIngestOutcome> record({
    required ArmProjectTarget target,
    required String caseId,
    required ArmIngestCapture capture,
    required ArmCaptureRequest request,
    required DateTime receivedAt,
  }) async {
    requests.add(request);
    return ArmIngestOutcome(
      captureId: capture.captureId,
      caseId: caseId,
      issueId: buildArmIssueId(request.fingerprint),
      duplicate: false,
    );
  }
}

ArmIngestService _service(
  _Store store, {
  Set<String>? targets,
  _Router? router,
}) => ArmIngestService(
  keys: _Keys(targets),
  router: router ?? _Router(),
  store: store,
  rateLimiter: ArmIngestRateLimiter(capturesPerMinute: 100, clock: () => _now),
  clock: () => _now,
);

void main() {
  // ARM-6: what a Citadel service's reporter sends is what this ingest takes,
  // through the real handler, not a hand-written copy of the body.
  test(
    'a Citadel service reporter\'s capture is accepted under citadel',
    () async {
      final _Store store = _Store();
      final Handler ingest = createArmIngestHandler(
        service: _service(store, targets: <String>{'default'}),
      );
      final List<int> statuses = <int>[];
      final CitadelServiceArmReporter reporter = CitadelServiceArmReporter(
        service: 'conduit-ingest',
        ingestUrl: Uri.parse('http://ingest/'),
        keyFor: (_) async => 'key-a',
        clock: () => _now,
        httpClient: MockClient((http.Request request) async {
          final Response response = await ingest(
            Request(
              request.method,
              request.url,
              headers: request.headers,
              body: request.body,
            ),
          );
          statuses.add(response.statusCode);
          return http.Response(
            await response.readAsString(),
            response.statusCode,
          );
        }),
      );
      reporter.report(
        projectId: 'client-a',
        error: StateError('BigQuery refused the query'),
        stackTrace: StackTrace.current,
        operation: 'POST /v1/events',
      );
      await reporter.flush();
      expect(statuses, <int>[202]);
      expect(reporter.sent, 1);
      final ArmCaptureRequest recorded = store.requests.single;
      expect(recorded.tags['arm.target'], 'citadel');
      expect(recorded.tags['citadel.service'], 'conduit-ingest');
      expect(recorded.feature, 'conduit-ingest');
    },
  );

  group('targets', () {
    test(
      'a capture with no target belongs to default, carried as a tag',
      () async {
        final _Store store = _Store();
        await _service(store).accept(
          clientId: 'client-a',
          key: 'key-a',
          body: <Object?>[_capture()],
        );
        expect(store.requests.single.tags['arm.target'], 'default');
      },
    );

    test(
      'a declared target is kept; other tags (Baker release data) travel with it',
      () async {
        final _Store store = _Store();
        await _service(store, targets: <String>{'default', 'shop-web'}).accept(
          clientId: 'client-a',
          key: 'key-a',
          body: <Object?>[
            _capture(
              target: 'shop-web',
              tags: <String, Object?>{
                'baker.releaseTag': 'v1.4.0',
                'baker.deploymentId': 'dep-9',
              },
            ),
          ],
        );
        expect(store.requests.single.tags, <String, Object?>{
          'baker.releaseTag': 'v1.4.0',
          'baker.deploymentId': 'dep-9',
          'arm.target': 'shop-web',
        });
      },
    );

    test(
      'an undeclared target refuses the whole batch by name, before anything is written',
      () async {
        final _Store store = _Store();
        await expectLater(
          _service(store, targets: <String>{'default'}).accept(
            clientId: 'client-a',
            key: 'key-a',
            body: <Object?>[
              _capture(id: 'a'),
              _capture(id: 'b', target: 'mobile-app'),
            ],
          ),
          throwsA(
            isA<ArmIngestRejection>()
                .having((r) => r.status, 'status', 400)
                .having((r) => r.code, 'code', 'unknownTarget')
                .having((r) => r.message, 'message', contains('mobile-app')),
          ),
        );
        expect(store.requests, isEmpty);
      },
    );

    test('a key issued before targets existed accepts only default', () async {
      final _Store store = _Store();
      await expectLater(
        _service(store).accept(
          clientId: 'client-a',
          key: 'key-a',
          body: <Object?>[_capture(target: 'shop-web')],
        ),
        throwsA(
          isA<ArmIngestRejection>().having(
            (r) => r.code,
            'code',
            'unknownTarget',
          ),
        ),
      );
    });

    test('the citadel target is always open to Citadel services', () async {
      final _Store store = _Store();
      await _service(store, targets: <String>{'default'}).accept(
        clientId: 'client-a',
        key: 'key-a',
        body: <Object?>[_capture(target: 'citadel')],
      );
      expect(store.requests.single.tags['arm.target'], 'citadel');
    });

    test('a malformed target is a 400 naming the field', () {
      expect(
        () => parseArmIngestBatch(<Object?>[
          _capture(target: 'Bad Target!'),
        ], now: _now),
        throwsA(
          isA<ArmIngestRejection>().having(
            (r) => r.message,
            'message',
            contains('target'),
          ),
        ),
      );
    });
  });

  group('config', () {
    Future<Response> get(ArmIngestService service, String query) async =>
        await createArmIngestHandler(service: service)(
          Request('GET', Uri.parse('http://x/v1/config?$query')),
        );

    test('a wrong key is 401 and nothing else is said', () async {
      final Response r = await get(
        _service(_Store()),
        'client=client-a&key=nope',
      );
      expect(r.statusCode, 401);
    });

    test('ready, tickets on, target known', () async {
      final Response r = await get(
        _service(_Store(), targets: <String>{'default', 'site'}),
        'client=client-a&key=key-a&target=site',
      );
      expect(r.statusCode, 200);
      expect(r.headers['cache-control'], 'no-store');
      final Map<String, Object?> body =
          jsonDecode(await r.readAsString()) as Map<String, Object?>;
      expect(body['evidence'], 'ready');
      expect(body['tickets'], isTrue);
      expect(body['targetKnown'], isTrue);
    });

    test(
      'Manifold off: tickets false; data plane unbuilt: notSetUp with the reason',
      () async {
        final _Store store = _Store();
        final Response r = await get(
          _service(
            store,
            router: _Router(evidenceOff: true, helpdeskOff: true),
          ),
          'client=client-a&key=key-a&target=other',
        );
        final Map<String, Object?> body =
            jsonDecode(await r.readAsString()) as Map<String, Object?>;
        expect(body['evidence'], 'notSetUp');
        expect(body['evidenceReason'], contains('ARM'));
        expect(body['tickets'], isFalse);
        expect(body['targetKnown'], isFalse);
        expect(store.requests, isEmpty);
      },
    );
  });
}
