import 'dart:async';
import 'dart:convert';

import 'package:arm_tooling_core/arm_tooling_core.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

/// 00-10 ARM-6.1 and 6.3: a Citadel service's own failure goes into the
/// affected client's ARM, and reporting it never fails the request.
void main() {
  late List<http.Request> sent;
  late DateTime now;

  CitadelServiceArmReporter reporter({
    Future<http.Response> Function(http.Request)? answer,
    Map<String, String?> keys = const <String, String?>{'acme': 'k-acme'},
    int maxPending = 50,
    Duration timeout = const Duration(seconds: 3),
  }) => CitadelServiceArmReporter(
    service: 'platform-api',
    ingestUrl: Uri.parse('https://arm.example/'),
    keyFor: (String projectId) async => keys[projectId],
    httpClient: MockClient((http.Request request) async {
      sent.add(request);
      return answer == null
          ? http.Response('{"captures":[]}', 202)
          : answer(request);
    }),
    maxPending: maxPending,
    timeout: timeout,
    clock: () => now,
    release: 'v0.0.12',
  );

  setUp(() {
    sent = <http.Request>[];
    now = DateTime.utc(2026, 12, 4, 10);
  });

  test('a failure reaches the client\'s ARM as target citadel', () async {
    final CitadelServiceArmReporter arm = reporter();
    expect(
      arm.report(
        projectId: 'acme',
        error: StateError('Firestore refused the write'),
        stackTrace: StackTrace.current,
        operation: 'POST /v1/projects/{id}/baker/releases',
      ),
      isTrue,
    );
    await arm.flush();

    final http.Request request = sent.single;
    expect(request.url.toString(), 'https://arm.example/v1/captures');
    expect(request.headers['x-citadel-client'], 'acme');
    expect(request.headers['x-arm-key'], 'k-acme');
    final Map<String, Object?> capture =
        (jsonDecode(request.body) as List<Object?>).single!
            as Map<String, Object?>;
    expect(capture['target'], 'citadel');
    expect(capture['source'], 'dart');
    expect(capture['feature'], 'platform-api');
    expect(capture['errorType'], 'StateError');
    expect(capture['severity'], 'serious');
    expect(capture['appVersion'], 'v0.0.12');
    expect(capture['tags'], <String, Object?>{
      'citadel.service': 'platform-api',
    });
    expect(capture['message'], contains('Firestore refused the write'));
    expect(arm.sent, 1);
  });

  test('the same failure is sent once per window, then again after', () async {
    final CitadelServiceArmReporter arm = reporter();
    for (int i = 0; i < 5; i++) {
      arm.report(projectId: 'acme', error: StateError('down'), operation: 'op');
    }
    await arm.flush();
    expect(sent, hasLength(1));
    expect(arm.deduplicated, 4);

    // A different client's failure is its own.
    arm.report(projectId: 'beta', error: StateError('down'), operation: 'op');
    now = now.add(const Duration(minutes: 6));
    arm.report(projectId: 'acme', error: StateError('down'), operation: 'op');
    await arm.flush();
    expect(
      sent.map((http.Request r) => r.headers['x-citadel-client']),
      <String?>['acme', 'acme'],
    );
  });

  test('a full queue drops, and nothing blocks the caller', () async {
    final Completer<void> release = Completer<void>();
    final CitadelServiceArmReporter arm = reporter(
      maxPending: 2,
      answer: (_) async {
        await release.future;
        return http.Response('{}', 202);
      },
    );
    // The first is taken off the queue to send and waits; two more fill it.
    for (int i = 0; i < 6; i++) {
      arm.report(projectId: 'acme', error: StateError('e$i'), operation: 'op');
      await Future<void>.delayed(Duration.zero);
    }
    expect(arm.dropped, 3);
    release.complete();
    await arm.flush();
    expect(arm.sent, 3);
  });

  test(
    'an unreachable, slow or refusing ingest is counted, never thrown',
    () async {
      final CitadelServiceArmReporter refusing = reporter(
        answer: (_) async => http.Response('{}', 500),
      );
      refusing.report(projectId: 'acme', error: 'x', operation: 'op');
      await refusing.flush();
      expect(refusing.failed, 1);

      final CitadelServiceArmReporter throwing = reporter(
        answer: (_) async => throw http.ClientException('connection refused'),
      );
      throwing.report(projectId: 'acme', error: 'x', operation: 'op');
      await throwing.flush();
      expect(throwing.failed, 1);

      final CitadelServiceArmReporter slow = reporter(
        timeout: const Duration(milliseconds: 20),
        answer: (_) async {
          await Future<void>.delayed(const Duration(seconds: 1));
          return http.Response('{}', 202);
        },
      );
      slow.report(projectId: 'acme', error: 'x', operation: 'op');
      await slow.flush();
      expect(slow.failed, 1);
      expect(slow.sent, 0);
    },
  );

  test('a client with no ARM key is not sent to', () async {
    final CitadelServiceArmReporter arm = reporter(
      keys: const <String, String?>{'acme': null},
    );
    arm.report(projectId: 'acme', error: 'x', operation: 'op');
    await arm.flush();
    expect(sent, isEmpty);
    expect(arm.failed, 1);
  });

  test('the ingest address joins with or without a trailing slash', () async {
    for (final String base in <String>[
      'https://arm.example',
      'https://arm.example/',
      'https://gw.example/arm',
    ]) {
      sent.clear();
      final CitadelServiceArmReporter arm = CitadelServiceArmReporter(
        service: 's',
        ingestUrl: Uri.parse(base),
        keyFor: (_) async => 'k',
        httpClient: MockClient((http.Request request) async {
          sent.add(request);
          return http.Response('{}', 202);
        }),
      );
      arm.report(projectId: 'acme', error: 'x', operation: 'op');
      await arm.flush();
      expect(
        sent.single.url.toString(),
        base.endsWith('/arm')
            ? 'https://gw.example/arm/v1/captures'
            : 'https://arm.example/v1/captures',
      );
    }
  });
}
