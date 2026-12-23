import 'dart:convert';

import 'package:citadel_arm_service/citadel_arm_service.dart';
import 'package:googleapis/firestore/v1.dart' as firestore_api;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'support/fake_firestore.dart';

const String _registryProjectId = 'citadel-platform';
const String _citadelProjectId = 'axis-education';
const String _customerProjectId = 'luminary-axis-dashboard';

void main() {
  test(
    'routes a registered ARM project to its customer Firestore boundary',
    () async {
      final requests = <String>[];
      final router = FirestoreArmProjectRouter(
        firestoreApi: _api(requests, _registryDocuments()),
        registryProjectId: _registryProjectId,
      );

      final target = await router.resolve(_citadelProjectId);

      expect(target.customerProjectId, _customerProjectId);
      // `citadel-arm`, not the client's own default database. See
      // DECISIONS.md 02/09/26.
      expect(
        target.documentsRoot,
        'projects/$_customerProjectId/databases/citadel-arm/documents',
      );

      await router.resolve(_citadelProjectId);
      expect(
        requests.where((path) => path.contains('platform_projects')).length,
        1,
        reason: 'the registry lookup is cached between requests',
      );
    },
  );

  test('fails closed when ARM is not enabled for the project', () async {
    final router = FirestoreArmProjectRouter(
      firestoreApi: _api(<String>[], _registryDocuments(armEnabled: false)),
      registryProjectId: _registryProjectId,
    );

    await expectLater(
      router.resolve(_citadelProjectId),
      throwsA(
        isA<ArmServiceException>()
            .having(
              (error) => error.code,
              'code',
              ArmServiceErrorCode.failedPrecondition,
            )
            .having(
              (error) => error.message,
              'message',
              'ARM is not enabled for this project.',
            ),
      ),
    );
  });

  // The Helpdesk moved to Manifold on 07/09/26 and neither its enablement check
  // nor its storage moved with it. A client with Manifold and no ARM was
  // offered a Helpdesk that answered 412 on every load — found by driving the
  // deployed Console on 07/09/26 against a project with Exigence and Manifold
  // enabled and ARM not. The check moved that day; the storage moved 08/09/26,
  // because underneath the 412 was a client whose `citadel-arm` database does
  // not exist, that database being created only when ARM is provisioned.
  test('a Helpdesk ticket is routed on Manifold, not on ARM', () async {
    final router = FirestoreArmProjectRouter(
      firestoreApi: _api(<String>[], _registryDocuments(armEnabled: false)),
      registryProjectId: _registryProjectId,
    );

    final target = await router.resolve(
      _citadelProjectId,
      offering: ArmRoutedOffering.helpdesk,
    );

    expect(target.customerProjectId, _customerProjectId);
    expect(target.databaseId, 'citadel-manifold');
    expect(target.documentsRoot, contains('/databases/citadel-manifold/'));
  });

  // The other half of the same decision: evidence did not move, and must not be
  // dragged along by the ticket change. Asserted beside it so the pair is read
  // together rather than one of them being "obviously still true".
  test('evidence stays in the ARM database', () async {
    final router = FirestoreArmProjectRouter(
      firestoreApi: _api(<String>[], _registryDocuments()),
      registryProjectId: _registryProjectId,
    );

    final target = await router.resolve(_citadelProjectId);

    expect(target.databaseId, 'citadel-arm');
  });

  // The cache holds the customer project and derives the database per call. It
  // held whole targets until 08/09/26, when the database stopped being the same
  // for both offerings — at which point a warm Helpdesk entry would have served
  // an evidence read out of `citadel-manifold` for five minutes.
  test('a warm cache does not cross the two databases', () async {
    final router = FirestoreArmProjectRouter(
      firestoreApi: _api(<String>[], _registryDocuments()),
      registryProjectId: _registryProjectId,
    );

    final helpdesk = await router.resolve(
      _citadelProjectId,
      offering: ArmRoutedOffering.helpdesk,
    );
    final evidence = await router.resolve(_citadelProjectId);

    expect(helpdesk.databaseId, 'citadel-manifold');
    expect(evidence.databaseId, 'citadel-arm');
  });

  test('a Helpdesk ticket is refused when Manifold is not enabled', () async {
    final router = FirestoreArmProjectRouter(
      firestoreApi: _api(
        <String>[],
        _registryDocuments(manifoldEnabled: false),
      ),
      registryProjectId: _registryProjectId,
    );

    await expectLater(
      router.resolve(_citadelProjectId, offering: ArmRoutedOffering.helpdesk),
      throwsA(
        isA<ArmServiceException>().having(
          (error) => error.message,
          'message',
          'Manifold is not enabled for this project.',
        ),
      ),
    );
  });

  // The cache is keyed by project, so a Helpdesk call that warmed it must not
  // let an evidence call skip the ARM check it never made.
  test('a cached Helpdesk route does not satisfy an evidence read', () async {
    final router = FirestoreArmProjectRouter(
      firestoreApi: _api(<String>[], _registryDocuments(armEnabled: false)),
      registryProjectId: _registryProjectId,
    );

    await router.resolve(
      _citadelProjectId,
      offering: ArmRoutedOffering.helpdesk,
    );

    await expectLater(
      router.resolve(_citadelProjectId),
      throwsA(isA<ArmServiceException>()),
    );
  });

  test(
    'orders mixed timestamp and string evidence newest first across pages',
    () async {
      final service = ArmPrivateService(repository: _repository(<String>[]));

      final first = await service.listIssues(
        projectId: _citadelProjectId,
        query: const ArmIssueQuery(pageSize: 2),
      );

      expect(first.issues.map((issue) => issue.issueId), <String>[
        'issue_string_newest',
        'issue_timestamp_middle',
      ]);
      expect(first.nextPageToken, isNotNull);

      final second = await service.listIssues(
        projectId: _citadelProjectId,
        query: ArmIssueQuery(
          pageSize: 2,
          cursor: decodeArmPageToken(first.nextPageToken!),
        ),
      );

      expect(second.issues.map((issue) => issue.issueId), <String>[
        'issue_string_oldest',
      ]);
      expect(second.nextPageToken, isNull);
    },
  );

  test(
    'skips evidence that cannot be represented instead of failing',
    () async {
      final service = ArmPrivateService(repository: _repository(<String>[]));

      final page = await service.listCases(
        projectId: _citadelProjectId,
        query: const ArmCaseQuery(),
      );

      expect(page.cases.map((item) => item.caseId), <String>[
        'ARM-20260805-ACAA8AD0',
      ]);
      expect(page.cases.single.status, ArmCaseStatus.newCase);
      expect(page.cases.single.severity, 'moderate');
      expect(page.cases.single.context['method'], 'POST');
    },
  );

  group('a collection larger than one request may read', () {
    const root = 'projects/$_customerProjectId/databases/citadel-arm/documents';
    final base = DateTime.utc(2026, 9, 1);

    /// [count] cases a second apart, alternating stored types, every tenth one
    /// belonging to `issue_rare`, and pairs sharing a timestamp.
    FakeFirestore seeded(int count) =>
        FakeFirestore(<String, Map<String, Object?>>{
          ..._registryDocuments(),
          for (var i = 0; i < count; i += 1)
            '$root/armCases/case_${'$i'.padLeft(6, '0')}': <String, Object?>{
              'name': '$root/armCases/case_${'$i'.padLeft(6, '0')}',
              'fields': <String, Object?>{
                'caseId': <String, Object?>{
                  'stringValue': 'case_${'$i'.padLeft(6, '0')}',
                },
                'issueId': <String, Object?>{
                  'stringValue': i % 10 == 0 ? 'issue_rare' : 'issue_common',
                },
                'createdAt': <String, Object?>{
                  (i % 3 == 0 ? 'stringValue' : 'timestampValue'): base
                      .add(Duration(seconds: i ~/ 2))
                      .toIso8601String(),
                },
              },
            },
        });

    ArmPrivateService serviceOver(FakeFirestore fake, {int budget = 5000}) =>
        ArmPrivateService(
          repository: FirestoreArmEvidenceRepository(
            registryProjectId: _registryProjectId,
            firestoreApi: fake.api,
            maxScanDocuments: budget,
            router: FirestoreArmProjectRouter(
              firestoreApi: fake.api,
              registryProjectId: _registryProjectId,
            ),
          ),
        );

    Future<List<String>> readAll(
      ArmPrivateService service, {
      String? issueId,
      DateTime? since,
    }) async {
      final ids = <String>[];
      String? token;
      do {
        final page = await service.listCases(
          projectId: _citadelProjectId,
          query: ArmCaseQuery(
            pageSize: 100,
            issueId: issueId,
            since: since,
            cursor: token == null ? null : decodeArmPageToken(token),
          ),
        );
        ids.addAll(page.cases.map((item) => item.caseId));
        token = page.nextPageToken;
      } while (token != null);
      return ids;
    }

    test('is paged end to end, once each, newest first', () async {
      // Past the limit that used to refuse the list outright.
      final fake = seeded(1201);
      final ids = await readAll(serviceOver(fake, budget: 1000));
      expect(ids, hasLength(1201));
      expect(ids.toSet(), hasLength(1201));
      expect(ids, ids.toList()..sort((a, b) => b.compareTo(a)));
    });

    test('costs a page, not the collection', () async {
      final fake = seeded(1201);
      await serviceOver(fake).listCases(
        projectId: _citadelProjectId,
        query: const ArmCaseQuery(pageSize: 25),
      );
      expect(fake.documentsRead, lessThan(110));
    });

    test('answers one issue with or without its composite index', () async {
      final wanted = <String>[
        for (var i = 590; i >= 0; i -= 10) 'case_${'$i'.padLeft(6, '0')}',
      ];
      for (final missing in <bool>[false, true]) {
        final fake = seeded(600)..missingCompositeIndex = missing;
        // A budget far below the collection: pages stop short and resume.
        final ids = await readAll(
          serviceOver(fake, budget: 100),
          issueId: 'issue_rare',
        );
        expect(ids, wanted, reason: 'missing index: $missing');
      }
    });

    test('honours since exactly, for both stored types', () async {
      final ids = await readAll(
        serviceOver(seeded(400)),
        since: base.add(const Duration(seconds: 150)),
      );
      expect(ids, hasLength(100));
      expect(ids.last, 'case_000300');
    });
  });

  test('writes only the status envelope when a case is resolved', () async {
    final requests = <String>[];
    final service = ArmPrivateService(repository: _repository(requests));

    final updated = await service.updateCaseStatus(
      projectId: _citadelProjectId,
      caseId: 'ARM-20260805-ACAA8AD0',
      status: ArmCaseStatus.resolved,
      principal: const ArmAuthorizedPrincipal(
        actorId: 'firebaseIdToken:uid-1',
        actorEmail: 'Operator@Example.com',
      ),
    );

    expect(updated.status, ArmCaseStatus.resolved);
    expect(
      updated.handled,
      isFalse,
      reason:
          'handled records whether the app caught the error at capture time '
          'and must survive a triage command unchanged',
    );
    final patch = requests.singleWhere((path) => path.startsWith('PATCH'));
    expect(patch, contains('updateMask.fieldPaths=status'));
    expect(patch, contains('currentDocument.exists=true'));
    expect(patch, contains('statusUpdatedBy'));
    expect(
      patch,
      isNot(contains('handled')),
      reason: 'triage must not write the capture-time handled flag',
    );
  });

  test('reports a missing case as not found', () async {
    final service = ArmPrivateService(repository: _repository(<String>[]));

    await expectLater(
      service.updateIssueStatus(
        projectId: _citadelProjectId,
        issueId: 'issue_absent',
        status: ArmIssueStatus.resolved,
        principal: const ArmAuthorizedPrincipal(
          actorId: 'firebaseIdToken:uid-1',
          actorEmail: 'operator@example.com',
        ),
      ),
      throwsA(
        isA<ArmServiceException>().having(
          (error) => error.code,
          'code',
          ArmServiceErrorCode.notFound,
        ),
      ),
    );
  });

  test('one database, four environments, and a filter that means it', () async {
    // A `citadel-arm` database holds every environment's records, tagged,
    // rather than four databases — Citadel compares them, and the same fault
    // in staging and in production is one question. Which only works if a
    // caller asking for one environment gets one. See DECISIONS.md 02/09/26.
    final repository = FirestoreArmEvidenceRepository(
      registryProjectId: 'citadel-platform',
      firestoreApi: _api(<String>[], _allDocuments()),
      router: FirestoreArmProjectRouter(
        firestoreApi: _api(<String>[], _allDocuments()),
        registryProjectId: _registryProjectId,
      ),
    );

    final unfiltered = await repository.listIssues(
      projectId: _citadelProjectId,
      query: const ArmIssueQuery(),
    );
    final staging = await repository.listIssues(
      projectId: _citadelProjectId,
      query: const ArmIssueQuery(environment: 'staging'),
    );

    // The seeded records carry no environment, so a filtered read returns none
    // of them. Excluded rather than included: they predate the tag, and calling
    // them staging would be a claim nobody made.
    expect(unfiltered.issues, isNotEmpty);
    expect(staging.issues, isEmpty);
  });

  test(
    'a client with no Firestore yet is a precondition, not an outage',
    () async {
      // ARM turned on for a client whose Firebase has not been connected is the
      // ordinary state of a client mid-onboarding. Reporting it as unavailable
      // made the Platform API forward a 502 and the Console show a gateway
      // error for a setup step nobody had done yet. See F-024.
      final repository = FirestoreArmEvidenceRepository(
        registryProjectId: 'citadel-platform',
        firestoreApi: firestore_api.FirestoreApi(
          MockClient((http.Request request) async => _notFound()),
        ),
        router: FirestoreArmProjectRouter(
          firestoreApi: _api(<String>[], _allDocuments()),
          registryProjectId: _registryProjectId,
        ),
      );

      await expectLater(
        repository.listIssues(
          projectId: _citadelProjectId,
          query: const ArmIssueQuery(),
        ),
        throwsA(
          isA<ArmServiceException>()
              .having(
                (error) => error.code,
                'code',
                ArmServiceErrorCode.failedPrecondition,
              )
              .having((error) => error.retryable, 'retryable', isFalse)
              .having(
                (error) => error.message,
                'message',
                contains('Firebase project'),
              ),
        ),
      );
    },
  );

  test(
    "a runtime refused at the client's boundary is a precondition too",
    () async {
      // `G4-64`. Whoever asked was authorized by the Platform API before the
      // request reached here, so a 403 from the customer's Firestore is about
      // this service's own grant and never about the caller's roles. Reported
      // as `permissionDenied` it arrived in the Console as "Not permitted.
      // Your access does not cover this in Manifold. Open Palisade → Access…"
      // — shown to an operator holding superdev, pointing at a page where
      // there is nothing to fix, because no Palisade role grants a service
      // account on a customer project.
      final repository = FirestoreArmEvidenceRepository(
        registryProjectId: 'citadel-platform',
        firestoreApi: firestore_api.FirestoreApi(
          MockClient((http.Request request) async => _forbidden()),
        ),
        router: FirestoreArmProjectRouter(
          firestoreApi: _api(<String>[], _allDocuments()),
          registryProjectId: _registryProjectId,
        ),
      );

      await expectLater(
        repository.listIssues(
          projectId: _citadelProjectId,
          query: const ArmIssueQuery(),
        ),
        throwsA(
          isA<ArmServiceException>()
              .having(
                (error) => error.code,
                'code',
                ArmServiceErrorCode.failedPrecondition,
              )
              .having((error) => error.retryable, 'retryable', isFalse)
              // Names the grant and the step that makes it, and says nothing
              // about the caller.
              .having(
                (error) => error.message,
                'message',
                contains('not granted'),
              )
              .having(
                (error) => error.message,
                'message',
                isNot(contains('access')),
              ),
        ),
      );
    },
  );

  test('a page stops at the read budget and says where to carry on', () async {
    final repository = FirestoreArmEvidenceRepository(
      registryProjectId: 'citadel-platform',
      firestoreApi: _api(<String>[], _allDocuments()),
      router: FirestoreArmProjectRouter(
        firestoreApi: _api(<String>[], _allDocuments()),
        registryProjectId: _registryProjectId,
      ),
      maxScanDocuments: 1,
    );

    final page = await repository.listIssues(
      projectId: _citadelProjectId,
      query: const ArmIssueQuery(environment: 'staging'),
    );
    expect(page.issues, isEmpty);
    expect(page.hasMore, isTrue);
    expect(page.nextCursor?.documentId, 'issue_string_newest');
  });

  test(
    'a ticket is stored whole and read back through its own codec',
    () async {
      final requests = <String>[];
      final repository = _repository(requests);
      final ArmTicketRecord ticket = ArmTicketRecord(
        ticketId: 'ticket_a',
        title: 'Checkout will not submit',
        description: 'It spins and then nothing happens.',
        status: ArmTicketStatus.investigating,
        createdAt: DateTime.utc(2026, 8, 31, 3),
        updatedAt: DateTime.utc(2026, 8, 31, 4),
        createdBy: 'citadel_arm_client',
        reporterContact: 'buyer@example.com',
        caseIds: const <String>['ARM-20260831-AB12CD34'],
        issueId: 'issue_checkout',
        allowlist: const <String>['ops@example.com'],
        updates: <ArmTicketUpdate>[
          ArmTicketUpdate(
            updateId: 'update_a',
            authorKind: ArmTicketAuthorKind.endUser,
            authorLabel: 'buyer@example.com',
            body: 'It spins and then nothing happens.',
            createdAt: DateTime.utc(2026, 8, 31, 3),
          ),
        ],
      );

      await repository.writeTicket(
        projectId: _citadelProjectId,
        ticket: ticket,
      );
      final ArmTicketRecord? read = await repository.getTicket(
        projectId: _citadelProjectId,
        ticketId: 'ticket_a',
      );

      // The history is the document: a partial write of one is a history with a
      // hole in it, so the whole ticket goes as a single payload.
      expect(read, ticket);
      // And it is written into the client's own boundary, in Manifold's
      // database and Manifold's collection. Both halves matter: the database
      // is what a Manifold-only client actually has, and the collection is no
      // longer named for the product that stopped owning tickets.
      expect(
        requests.any(
          (String entry) =>
              entry.startsWith('PATCH') &&
              entry.contains('/$_customerProjectId/') &&
              entry.contains('/databases/citadel-manifold/') &&
              entry.contains('manifoldTickets/ticket_a'),
        ),
        isTrue,
      );
    },
  );
}

FirestoreArmEvidenceRepository _repository(List<String> requests) {
  final api = _api(requests, _allDocuments());
  return FirestoreArmEvidenceRepository(
    registryProjectId: 'citadel-platform',
    firestoreApi: api,
    router: FirestoreArmProjectRouter(
      firestoreApi: api,
      registryProjectId: _registryProjectId,
    ),
    clock: () => DateTime.utc(2026, 8, 6, 12),
  );
}

/// Serves canned Firestore REST payloads so the repository is exercised through
/// the same client the deployed runtime uses.
firestore_api.FirestoreApi _api(
  List<String> requests,
  Map<String, Map<String, Object?>> documents,
) {
  return FakeFirestore(documents, requests).api;
}

http.Response _forbidden() => http.Response(
  jsonEncode(<String, Object?>{
    'error': <String, Object?>{'code': 403, 'message': 'permission denied'},
  }),
  403,
  headers: const <String, String>{'content-type': 'application/json'},
);

http.Response _notFound() => http.Response(
  jsonEncode(<String, Object?>{
    'error': <String, Object?>{'code': 404, 'message': 'not found'},
  }),
  404,
  headers: const <String, String>{'content-type': 'application/json'},
);

Map<String, Map<String, Object?>> _registryDocuments({
  bool armEnabled = true,
  bool manifoldEnabled = true,
}) {
  final name =
      'projects/$_registryProjectId/databases/(default)/documents'
      '/platform_projects/$_citadelProjectId';
  return <String, Map<String, Object?>>{
    name: <String, Object?>{
      'name': name,
      'fields': <String, Object?>{
        'status': <String, Object?>{'stringValue': 'active'},
        'firebaseProjectId': <String, Object?>{
          'stringValue': _customerProjectId,
        },
        'offeringScope': <String, Object?>{
          'mapValue': <String, Object?>{
            'fields': <String, Object?>{
              'arm': <String, Object?>{
                'mapValue': <String, Object?>{
                  'fields': <String, Object?>{
                    'enabled': <String, Object?>{'booleanValue': armEnabled},
                  },
                },
              },
              'manifold': <String, Object?>{
                'mapValue': <String, Object?>{
                  'fields': <String, Object?>{
                    'enabled': <String, Object?>{
                      'booleanValue': manifoldEnabled,
                    },
                  },
                },
              },
            },
          },
        },
      },
    },
  };
}

Map<String, Map<String, Object?>> _allDocuments() {
  // The client's Citadel database, not their own default one.
  const root = 'projects/$_customerProjectId/databases/citadel-arm/documents';
  return <String, Map<String, Object?>>{
    ..._registryDocuments(),
    // Written by the current server sink as an ISO-8601 string.
    '$root/armIssues/issue_string_newest': _issue(
      root: root,
      issueId: 'issue_string_newest',
      lastSeenAt: <String, Object?>{'stringValue': '2026-08-05T08:02:20.297Z'},
    ),
    // Written by the retired browser sink as a real Firestore timestamp.
    '$root/armIssues/issue_timestamp_middle': _issue(
      root: root,
      issueId: 'issue_timestamp_middle',
      lastSeenAt: <String, Object?>{
        'timestampValue': '2026-07-07T02:42:50.813Z',
      },
    ),
    '$root/armIssues/issue_string_oldest': _issue(
      root: root,
      issueId: 'issue_string_oldest',
      lastSeenAt: <String, Object?>{'stringValue': '2026-06-24T13:01:12.300Z'},
    ),
    '$root/armCases/ARM-20260805-ACAA8AD0': <String, Object?>{
      'name': '$root/armCases/ARM-20260805-ACAA8AD0',
      'fields': <String, Object?>{
        'caseId': <String, Object?>{'stringValue': 'ARM-20260805-ACAA8AD0'},
        'issueId': <String, Object?>{'stringValue': 'issue_string_newest'},
        'severity': <String, Object?>{'stringValue': 'moderate'},
        'status': <String, Object?>{'stringValue': 'New'},
        'handled': <String, Object?>{'booleanValue': false},
        'createdAt': <String, Object?>{
          'stringValue': '2026-08-05T08:02:20.297Z',
        },
        'context': <String, Object?>{
          'mapValue': <String, Object?>{
            'fields': <String, Object?>{
              'method': <String, Object?>{'stringValue': 'POST'},
            },
          },
        },
      },
    },
    // No issueId, so it cannot be represented and must be skipped.
    '$root/armCases/ARM-20260101-BROKEN0': <String, Object?>{
      'name': '$root/armCases/ARM-20260101-BROKEN0',
      'fields': <String, Object?>{
        'severity': <String, Object?>{'stringValue': 'moderate'},
        'createdAt': <String, Object?>{
          'stringValue': '2026-01-01T00:00:00.000Z',
        },
      },
    },
  };
}

Map<String, Object?> _issue({
  required String root,
  required String issueId,
  required Map<String, Object?> lastSeenAt,
}) {
  return <String, Object?>{
    'name': '$root/armIssues/$issueId',
    'fields': <String, Object?>{
      'issueId': <String, Object?>{'stringValue': issueId},
      'severity': <String, Object?>{'stringValue': 'serious'},
      'category': <String, Object?>{'stringValue': 'runtime'},
      'feature': <String, Object?>{'stringValue': 'flutter'},
      'operation': <String, Object?>{'stringValue': 'framework_error'},
      'caseCount': <String, Object?>{'integerValue': '1'},
      'firstSeenAt': lastSeenAt,
      'lastSeenAt': lastSeenAt,
    },
  };
}
