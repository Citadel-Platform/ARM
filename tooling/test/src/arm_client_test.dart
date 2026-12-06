import 'package:arm_tooling/arm_tooling.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('buildArmFingerprint', () {
    test('stays stable across numeric and hex variations', () {
      final StackTrace stackTraceA = StackTrace.fromString(
        '#0      submitPayment (package:citadel/app.dart:10:2)\n'
        '#1      <asynchronous suspension>\n'
        '#2      checkout (package:citadel/checkout.dart:30:8)\n',
      );
      final StackTrace stackTraceB = StackTrace.fromString(
        '#0      submitPayment (package:citadel/app.dart:88:4)\n'
        '#1      <asynchronous suspension>\n'
        '#2      checkout (package:citadel/checkout.dart:91:9)\n',
      );

      final String fingerprintA = buildArmFingerprint(
        feature: 'checkout',
        operation: 'submit_payment',
        errorType: 'StateError',
        message: 'Payment failed for order 9817 at pointer 0xAABBCCDD',
        stackTrace: stackTraceA,
      );
      final String fingerprintB = buildArmFingerprint(
        feature: 'checkout',
        operation: 'submit_payment',
        errorType: 'StateError',
        message: 'Payment failed for order 1042 at pointer 0x00112233',
        stackTrace: stackTraceB,
      );

      expect(fingerprintA, fingerprintB);
      expect(fingerprintA, isNot(contains('9817')));
      expect(fingerprintA, isNot(contains('0xAABBCCDD')));
    });
  });

  group('ArmClient', () {
    test(
      'reports under the session id the application provides, read at every capture',
      () async {
        final _FakeArmSink sink = _FakeArmSink();
        String? conduitSession = 'c0ffee00-0000-4000-8000-000000000001';
        final ArmClient client = ArmClient(
          sink: sink,
          appId: 'demo-web',
          environment: 'test',
          sessionIdProvider: () => conduitSession,
        );

        await client.captureException(
          error: StateError('first'),
          stackTrace: StackTrace.current,
          feature: 'demo',
          operation: 'one',
        );
        conduitSession = 'c0ffee00-0000-4000-8000-000000000002';
        await client.captureException(
          error: StateError('second'),
          stackTrace: StackTrace.current,
          feature: 'demo',
          operation: 'two',
        );
        conduitSession = null;
        await client.captureException(
          error: StateError('third'),
          stackTrace: StackTrace.current,
          feature: 'demo',
          operation: 'three',
        );

        final List<Object?> ids = <Object?>[
          for (final ArmCaptureRequest request in sink.requests)
            request.context['sessionId'],
        ];
        expect(ids[0], 'c0ffee00-0000-4000-8000-000000000001');
        expect(ids[1], 'c0ffee00-0000-4000-8000-000000000002');
        expect(ids[2], startsWith('session-'));
        expect(
          (sink.requests[1].context['session'] as Map<String, dynamic>)['id'],
          ids[1],
        );
      },
    );

    test('exposes case ids only from moderate severity upward', () async {
      final _FakeArmSink sink = _FakeArmSink();
      final ArmClient client = ArmClient(
        sink: sink,
        appId: 'citadel-platform',
        environment: 'test',
      );

      final ArmCaptureResult lowResult = await client.captureException(
        error: StateError('low severity'),
        stackTrace: StackTrace.current,
        feature: 'overview',
        operation: 'refresh',
        severity: ArmSeverity.low,
      );
      final ArmCaptureResult moderateResult = await client.captureException(
        error: StateError('moderate severity'),
        stackTrace: StackTrace.current,
        feature: 'overview',
        operation: 'refresh',
        severity: ArmSeverity.moderate,
      );

      expect(lowResult.caseIdExposed, isFalse);
      expect(moderateResult.caseIdExposed, isTrue);
    });

    test(
      'sanitizes large and deep context values before sending them to the sink',
      () async {
        final _FakeArmSink sink = _FakeArmSink();
        final ArmClient client = ArmClient(
          sink: sink,
          appId: 'citadel-platform',
          environment: 'test',
          contextBuilder: () => <String, dynamic>{
            'route': '/arm/issues',
            'nested': <String, dynamic>{
              'list': List<int>.generate(30, (int index) => index),
            },
          },
        );

        await client.captureException(
          error: StateError('context test'),
          stackTrace: StackTrace.current,
          feature: 'console',
          operation: 'save_filters',
          tags: <String, dynamic>{
            'oversized': 'x' * 2505,
            'list': List<int>.generate(25, (int index) => index),
            'custom': _CustomValue('serialized'),
            'deep': <String, dynamic>{
              'a': <String, dynamic>{
                'b': <String, dynamic>{
                  'c': <String, dynamic>{
                    'd': <String, dynamic>{
                      'e': <String, dynamic>{'f': 'too-deep'},
                    },
                  },
                },
              },
            },
          },
        );

        final ArmCaptureRequest request = sink.requests.single;
        expect((request.tags['oversized'] as String).length, 2000);
        expect((request.tags['list'] as List<dynamic>).length, 20);
        expect(request.tags['custom'], 'custom:serialized');
        expect(
          (((request.tags['deep'] as Map<String, dynamic>)['a']
                  as Map<String, dynamic>)['b']
              as Map<String, dynamic>)['c'],
          isA<Map<String, dynamic>>(),
        );
        expect(
          ((((request.tags['deep'] as Map<String, dynamic>)['a']
                      as Map<String, dynamic>)['b']
                  as Map<String, dynamic>)['c']
              as Map<String, dynamic>)['d'],
          isA<Map<String, dynamic>>(),
        );
        expect(
          (((((request.tags['deep'] as Map<String, dynamic>)['a']
                          as Map<String, dynamic>)['b']
                      as Map<String, dynamic>)['c']
                  as Map<String, dynamic>)['d']
              as Map<String, dynamic>)['e'],
          '{f: too-deep}',
        );
        expect(
          ((request.context['nested'] as Map<String, dynamic>)['list']
                  as List<dynamic>)
              .length,
          20,
        );
      },
    );

    test(
      'captures session context including current user identity and keeps SDK-owned keys authoritative',
      () async {
        final _FakeArmSink sink = _FakeArmSink();
        final ArmClient client = ArmClient(
          sink: sink,
          appId: 'citadel-platform',
          environment: 'test',
          appVersion: ' 2.4.0 ',
          buildNumber: ' 187 ',
          releaseChannel: ' stable ',
          userIdProvider: () => ' uid-42 ',
          userEmailProvider: () => ' ops@citadel.internal ',
          routeProvider: () => ' /arm/issues ',
          contextBuilder: () => <String, dynamic>{
            'sessionId': 'host-session',
            'userId': 'host-user',
            'userEmail': 'host@example.com',
            'route': '/wrong-route',
            'screen': 'issue-detail',
          },
        );

        await client.captureException(
          error: StateError('session context'),
          stackTrace: StackTrace.current,
          feature: 'console',
          operation: 'open_issue',
        );

        final ArmCaptureRequest request = sink.requests.single;
        expect(request.context['appId'], 'citadel-platform');
        expect(request.context['environment'], 'test');
        expect(request.context['sessionId'], startsWith('session-'));
        expect(request.context['userId'], 'uid-42');
        expect(request.context['userEmail'], 'ops@citadel.internal');
        expect(request.context['route'], '/arm/issues');
        expect(request.context['screen'], 'issue-detail');
        expect(request.appVersion, '2.4.0');
        expect(request.buildNumber, '187');
        expect(request.releaseChannel, 'stable');
        expect(request.context['appVersion'], '2.4.0');

        final Map<String, dynamic> session =
            request.context['session'] as Map<String, dynamic>;
        expect(session['id'], request.context['sessionId']);
        expect(session['appId'], 'citadel-platform');
        expect(session['environment'], 'test');
        expect(session['userId'], 'uid-42');
        expect(session['userEmail'], 'ops@citadel.internal');
        expect(session['route'], '/arm/issues');
        expect(session['appVersion'], '2.4.0');
      },
    );

    test(
      'runTracked records handled exceptions and invokes onReported',
      () async {
        final _FakeArmSink sink = _FakeArmSink();
        final ArmClient client = ArmClient(
          sink: sink,
          appId: 'citadel-platform',
          environment: 'test',
        );

        ArmCaptureResult? callbackResult;

        await expectLater(
          () => client.runTracked<void>(
            feature: 'settings',
            operation: 'save_profile',
            severity: ArmSeverity.serious,
            action: () async {
              throw StateError('boom');
            },
            onReported: (ArmCaptureResult result) {
              callbackResult = result;
            },
          ),
          throwsA(isA<StateError>()),
        );

        expect(sink.requests.single.handled, isTrue);
        expect(callbackResult, isNotNull);
        expect(callbackResult!.severity, ArmSeverity.serious);
      },
    );
  });

  group('build tags and environment (00-10 ARM-5)', () {
    test('every capture carries the client tags and its environment', () async {
      final _FakeArmSink sink = _FakeArmSink();
      final ArmClient client = ArmClient(
        sink: sink,
        appId: 'acme-crm',
        environment: 'production',
        appVersion: 'v1.4.2',
        tags: const <String, String>{
          'baker.deploymentId': 'production-20261204T101500Z-abc1234',
          'baker.releaseTag': 'v1.4.2',
          'baker.target': 'acme-web',
        },
      );

      await client.captureException(
        error: StateError('build tags'),
        stackTrace: StackTrace.current,
        feature: 'orders',
        operation: 'load',
        tags: <String, dynamic>{'screen': 'orders'},
      );

      final ArmCaptureRequest request = sink.requests.single;
      expect(request.environment, 'production');
      expect(request.appVersion, 'v1.4.2');
      expect(
        request.tags['baker.deploymentId'],
        'production-20261204T101500Z-abc1234',
      );
      expect(request.tags['baker.releaseTag'], 'v1.4.2');
      expect(request.tags['baker.target'], 'acme-web');
      expect(request.tags['screen'], 'orders');
    });

    test(
      'a capture\'s own tag wins over the build tag of the same name',
      () async {
        final _FakeArmSink sink = _FakeArmSink();
        final ArmClient client = ArmClient(
          sink: sink,
          appId: 'acme-crm',
          environment: 'staging',
          tags: const <String, String>{'area': 'build'},
        );

        await client.captureException(
          error: StateError('override'),
          stackTrace: StackTrace.current,
          feature: 'orders',
          operation: 'load',
          tags: <String, dynamic>{'area': 'checkout'},
        );

        expect(sink.requests.single.tags['area'], 'checkout');
      },
    );
  });

  group('duplicate suppression', () {
    test(
      'one fingerprint is reported once and the repeats are counted',
      () async {
        final _FakeArmSink sink = _FakeArmSink();
        DateTime now = DateTime.utc(2026, 8, 31, 3);
        final ArmClient client = ArmClient(
          sink: sink,
          appId: 'citadel-platform',
          environment: 'test',
          clock: () => now,
        );
        final StackTrace stackTrace = StackTrace.fromString(
          '#0      submit (package:citadel/checkout.dart:10:2)\n',
        );

        Future<ArmCaptureResult> capture() => client.captureException(
          error: StateError('the same fault'),
          stackTrace: stackTrace,
          feature: 'checkout',
          operation: 'submit',
        );

        final ArmCaptureResult first = await capture();
        for (int repeat = 0; repeat < 5; repeat += 1) {
          now = now.add(const Duration(seconds: 2));
          final ArmCaptureResult again = await capture();
          // The dialog still has a case to name: reporting no case id on the
          // second occurrence would look like the SDK had stopped working.
          expect(again.caseId, first.caseId);
        }

        // One write, not six.
        expect(sink.requests.length, 1);
        expect(client.suppressedCountFor(first.fingerprint), 5);

        // And once the window is past, the count travels with the next report.
        now = now.add(const Duration(minutes: 6));
        await capture();
        expect(sink.requests.length, 2);
        expect(sink.requests.last.tags['suppressedSinceLastReport'], 5);
        expect(client.suppressedCountFor(first.fingerprint), 0);
      },
    );

    test('a capture somebody asked for is never suppressed', () async {
      final _FakeArmSink sink = _FakeArmSink();
      final ArmClient client = ArmClient(
        sink: sink,
        appId: 'citadel-platform',
        environment: 'test',
        clock: () => DateTime.utc(2026, 8, 31, 3),
      );
      final StackTrace stackTrace = StackTrace.fromString(
        '#0      submit (package:citadel/checkout.dart:10:2)\n',
      );

      Future<ArmCaptureResult> capture({required bool deduplicate}) =>
          client.captureException(
            error: StateError('the same fault'),
            stackTrace: stackTrace,
            feature: 'checkout',
            operation: 'submit',
            deduplicate: deduplicate,
          );

      await capture(deduplicate: true);
      await capture(deduplicate: true);
      expect(sink.requests.length, 1);

      // The one a person attaches to a ticket is evidence they chose to send:
      // answering it with an earlier case id would attach the ticket to a case
      // log nobody meant to point at.
      await capture(deduplicate: false);
      expect(sink.requests.length, 2);
    });

    test('a different fault is never suppressed by another one', () async {
      final _FakeArmSink sink = _FakeArmSink();
      final ArmClient client = ArmClient(
        sink: sink,
        appId: 'citadel-platform',
        environment: 'test',
        clock: () => DateTime.utc(2026, 8, 31, 3),
      );

      await client.captureException(
        error: StateError('one fault'),
        stackTrace: StackTrace.fromString('#0 a (package:x/a.dart:1:1)\n'),
        feature: 'checkout',
        operation: 'submit',
      );
      await client.captureException(
        error: ArgumentError('another fault'),
        stackTrace: StackTrace.fromString('#0 b (package:x/b.dart:1:1)\n'),
        feature: 'checkout',
        operation: 'submit',
      );

      expect(sink.requests.length, 2);
    });
  });

  group('support tickets', () {
    test('a ticket names the case log and the session it came from', () async {
      final _FakeArmSink sink = _FakeArmSink();
      final _FakeTicketSink tickets = _FakeTicketSink();
      final ArmClient client = ArmClient(
        sink: sink,
        ticketSink: tickets,
        appId: 'citadel-platform',
        environment: 'test',
      );
      final ArmCaptureResult capture = await client.captureException(
        error: StateError('checkout failed'),
        stackTrace: StackTrace.current,
        feature: 'checkout',
        operation: 'submit',
      );

      final String ticketId = await client.openSupportTicket(
        title: 'Checkout will not submit',
        description: 'It spins and then nothing happens.',
        contact: 'buyer@example.com',
        capture: capture,
      );

      expect(ticketId, isNotEmpty);
      final ArmTicketRequest request = tickets.requests.single;
      // This is what pegs a fault nobody could name to a person waiting.
      expect(request.caseId, capture.caseId);
      expect(request.issueId, capture.issueId);
      expect(request.sessionId, client.sessionId);
      expect(request.contact, 'buyer@example.com');
    });

    test(
      'an application with no ticket sink refuses instead of discarding',
      () async {
        final ArmClient client = ArmClient(
          sink: _FakeArmSink(),
          appId: 'citadel-platform',
          environment: 'test',
        );

        await expectLater(
          client.openSupportTicket(title: 'A', description: 'B'),
          throwsA(isA<StateError>()),
        );
      },
    );
  });
}

class _FakeTicketSink implements ArmTicketSink {
  final List<ArmTicketRequest> requests = <ArmTicketRequest>[];

  @override
  Future<String> open(ArmTicketRequest request) async {
    requests.add(request);
    return buildArmTicketId();
  }
}

class _FakeArmSink implements ArmSink {
  final List<ArmCaptureRequest> requests = <ArmCaptureRequest>[];

  @override
  Future<ArmCaptureResult> record(ArmCaptureRequest request) async {
    requests.add(request);
    return ArmCaptureResult(
      caseId: 'ARM-TEST-0001',
      issueId: 'issue_test',
      fingerprint: request.fingerprint,
      severity: request.severity,
      caseIdExposed: request.severity.exposesCaseId,
    );
  }
}

class _CustomValue {
  const _CustomValue(this.value);

  final String value;

  @override
  String toString() => 'custom:$value';
}
