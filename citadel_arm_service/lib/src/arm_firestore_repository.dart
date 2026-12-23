import 'dart:convert';

import 'package:googleapis/firestore/v1.dart' as firestore_api;

import 'arm_private_service.dart';
import 'arm_service_json.dart';
import 'arm_project_router.dart';
import 'arm_retention.dart';
import 'arm_service_models.dart';

const String armIssuesCollectionId = 'armIssues';
const String armCasesCollectionId = 'armCases';

/// Where a project's support tickets live.
///
/// In the client's own boundary, in Manifold's database since 08/09/26: a
/// ticket is the client's conversation with their own customer, about their own
/// fault. The allowlist on it is enforced by this service on every read, never
/// by where the document sits.
///
/// Named `manifoldTickets`, not `armTickets`. The 07/09/26 change that moved
/// the Helpdesk to Manifold kept the old collection id explicitly to avoid
/// migrating live data. That argument stopped applying when the database moved:
/// no project has a ticket in `citadel-arm`, so there is nothing to migrate and
/// carrying ARM's name into Manifold's database would only be the old shape
/// preserved for its own sake — what AGENTS.md rule 11 exists to stop.
const String manifoldTicketsCollectionId = 'manifoldTickets';

/// A ticket as it is stored: one document per ticket in
/// [manifoldTicketsCollectionId]. Shared by the evidence service and the ARM
/// ingest (which opens a ticket an end user sends from an app), so the two
/// writers cannot drift.
Map<String, firestore_api.Value> encodeArmTicketDocumentFields(
  ArmTicketRecord ticket,
) {
  // Round-tripped through the codec before it is written, so a shape the
  // reader would refuse can never reach storage.
  final String payload = jsonEncode(
    encodeArmTicketRecord(
      decodeArmTicketRecord(encodeArmTicketRecord(ticket), r'$'),
    ),
  );
  return <String, firestore_api.Value>{
    'ticketId': firestore_api.Value(stringValue: ticket.ticketId),
    // The whole ticket, as one payload. Its history is the document, and a
    // partial write of a history is a history with a hole in it.
    'ticket': firestore_api.Value(stringValue: payload),
    // Duplicated out of the payload so a listing can be ordered and a status
    // filtered without decoding every ticket in the project.
    'status': firestore_api.Value(stringValue: ticket.status.name),
    'updatedAt': firestore_api.Value(
      timestampValue: ticket.updatedAt.toUtc().toIso8601String(),
    ),
  };
}

/// Where a project's alerting policies and channels live.
///
/// In the registry project rather than the client's, because it decides who
/// Citadel sends messages to.
const String armAlertingCollectionId = 'armAlerting';

/// About how many documents one list request may read from one collection. A
/// page whose filter matches little stops here and hands back a token.
const int armDefaultMaxScanDocuments = 5000;

const int _firestorePageSize = 300;

/// Reads and updates ARM evidence in the customer Firestore boundary.
final class FirestoreArmEvidenceRepository implements ArmEvidenceRepository {
  FirestoreArmEvidenceRepository({
    required firestore_api.FirestoreApi firestoreApi,
    required ArmProjectRouter router,
    required String registryProjectId,
    String registryDatabaseId = '(default)',
    this.maxScanDocuments = armDefaultMaxScanDocuments,
    DateTime Function()? clock,
  }) : _firestoreApi = firestoreApi,
       _router = router,
       _registryDocumentsRoot =
           'projects/$registryProjectId/databases/$registryDatabaseId/documents',
       _clock = clock ?? (() => DateTime.now().toUtc());

  /// Where alerting configuration lives — the registry, never the client's
  /// own database. A client-writable document deciding who Citadel messages
  /// is a way to make Citadel send to anyone.
  final String _registryDocumentsRoot;

  final firestore_api.FirestoreApi _firestoreApi;
  final ArmProjectRouter _router;
  final int maxScanDocuments;
  final DateTime Function() _clock;

  @override
  Future<ArmIssuePageSlice> listIssues({
    required String projectId,
    required ArmIssueQuery query,
  }) async {
    final target = await _router.resolve(projectId);
    final page = await _page<ArmIssueRecord>(
      target: target,
      collectionId: armIssuesCollectionId,
      orderField: 'lastSeenAt',
      since: query.since,
      cursor: query.cursor,
      pageSize: query.pageSize,
      decode: _issueRecord,
      timestampOf: (record) => record.lastSeenAt,
      idOf: (record) => record.issueId,
      // One database holds every environment, so a caller asking for one gets
      // one. A record with no environment recorded is excluded from a filtered
      // read rather than included: it predates the tag and calling it the
      // asked-for environment would be a claim nobody made.
      keep: (record) =>
          query.environment == null || record.environment == query.environment,
    );
    return ArmIssuePageSlice(
      issues: page.items,
      hasMore: page.next != null,
      nextCursor: page.next,
    );
  }

  @override
  Future<ArmCasePageSlice> listCases({
    required String projectId,
    required ArmCaseQuery query,
  }) async {
    final target = await _router.resolve(projectId);
    final page = await _page<ArmCaseRecord>(
      target: target,
      collectionId: armCasesCollectionId,
      orderField: 'createdAt',
      since: query.since,
      cursor: query.cursor,
      pageSize: query.pageSize,
      equals: query.issueId == null
          ? null
          : (field: 'issueId', value: query.issueId!),
      decode: _caseRecord,
      timestampOf: (record) => record.createdAt,
      idOf: (record) => record.caseId,
      keep: (record) =>
          (query.issueId == null || record.issueId == query.issueId) &&
          (query.environment == null ||
              record.environment == query.environment),
    );
    return ArmCasePageSlice(
      cases: page.items,
      hasMore: page.next != null,
      nextCursor: page.next,
    );
  }

  @override
  Future<ArmCaseDetail?> getCaseDetail({
    required String projectId,
    required String caseId,
  }) async {
    final target = await _router.resolve(projectId);
    final caseDocument = await _getDocument(
      '${target.documentsRoot}/$armCasesCollectionId/$caseId',
    );
    final caseRecord = caseDocument == null ? null : _caseRecord(caseDocument);
    if (caseRecord == null) {
      return null;
    }
    final issueDocument = await _getDocument(
      '${target.documentsRoot}/$armIssuesCollectionId/${caseRecord.issueId}',
    );
    final issue = issueDocument == null ? null : _issueRecord(issueDocument);
    if (issue == null) {
      throw const ArmServiceException(
        code: ArmServiceErrorCode.notFound,
        message: 'The ARM issue for this case was not found.',
      );
    }
    return ArmCaseDetail(
      projectId: projectId,
      caseRecord: caseRecord,
      issue: issue,
    );
  }

  @override
  Future<ArmIssueRecord?> updateIssueStatus({
    required String projectId,
    required String issueId,
    required ArmIssueStatusMutation mutation,
  }) async {
    final target = await _router.resolve(projectId);
    final name = '${target.documentsRoot}/$armIssuesCollectionId/$issueId';
    final DateTime now = _clock().toUtc();
    final updated = await _patchStatus(
      name: name,
      fields: <String, firestore_api.Value>{
        'status': firestore_api.Value(stringValue: mutation.status.name),
        'statusUpdatedAt': firestore_api.Value(
          timestampValue: now.toIso8601String(),
        ),
        'statusUpdatedBy': firestore_api.Value(stringValue: mutation.updatedBy),
        'statusSource': firestore_api.Value(stringValue: mutation.statusSource),
      },
    );
    if (updated == null) {
      return null;
    }
    final record = _issueRecord(updated);
    if (record == null) {
      throw const ArmServiceException(
        code: ArmServiceErrorCode.internal,
        message: 'The updated ARM issue document is not readable.',
      );
    }
    // After the issue, never before: a capture that lands in between sees the
    // new status and files its case accordingly.
    await _settleCases(target, issueId, mutation, now);
    return record;
  }

  /// Closes a fault's untouched cases with it, or reopens those that were.
  ///
  /// A case nobody picked up has no life apart from its fault: left open, it
  /// would outlive the fault for ever, and a busy client's evidence would never
  /// age out. One somebody acknowledged, is triaging or is monitoring is being
  /// worked on by itself and is left alone.
  ///
  /// Safe to repeat, which is how an interrupted one is finished.
  Future<void> _settleCases(
    ArmProjectTarget target,
    String issueId,
    ArmIssueStatusMutation mutation,
    DateTime now,
  ) async {
    final bool closing = armIssueStatusIsClosed(mutation.status);
    firestore_api.Filter equal(String field, firestore_api.Value value) =>
        firestore_api.Filter(
          fieldFilter: firestore_api.FieldFilter(
            field: firestore_api.FieldReference(fieldPath: field),
            op: 'EQUAL',
            value: value,
          ),
        );
    final firestore_api.Filter ofIssue = equal(
      'issueId',
      firestore_api.Value(stringValue: issueId),
    );
    final Map<String, firestore_api.Value> fields = closing
        ? <String, firestore_api.Value>{
            'status': firestore_api.Value(
              stringValue: ArmCaseStatus.resolved.name,
            ),
            armClosedWithIssueField: firestore_api.Value(booleanValue: true),
            armExpiryField: firestore_api.Value(
              timestampValue: now.add(armClosedCaseRetention).toIso8601String(),
            ),
          }
        : <String, firestore_api.Value>{
            'status': firestore_api.Value(
              stringValue: _caseStatusWireName(ArmCaseStatus.newCase),
            ),
          };
    fields.addAll(<String, firestore_api.Value>{
      'statusUpdatedAt': firestore_api.Value(
        timestampValue: now.toIso8601String(),
      ),
      'statusUpdatedBy': firestore_api.Value(stringValue: mutation.updatedBy),
      'statusSource': firestore_api.Value(stringValue: mutation.statusSource),
    });
    final documents = _firestoreApi.projects.databases.documents;
    try {
      String? after;
      while (true) {
        final List<firestore_api.Document> page =
            <firestore_api.RunQueryResponseElement>[
                  ...await documents.runQuery(
                    firestore_api.RunQueryRequest(
                      structuredQuery: firestore_api.StructuredQuery(
                        select: firestore_api.Projection(
                          fields: <firestore_api.FieldReference>[
                            firestore_api.FieldReference(fieldPath: 'status'),
                          ],
                        ),
                        from: <firestore_api.CollectionSelector>[
                          firestore_api.CollectionSelector(
                            collectionId: armCasesCollectionId,
                          ),
                        ],
                        // Equalities alone need no composite index.
                        where: closing
                            ? ofIssue
                            : firestore_api.Filter(
                                compositeFilter: firestore_api.CompositeFilter(
                                  op: 'AND',
                                  filters: <firestore_api.Filter>[
                                    ofIssue,
                                    equal(
                                      armClosedWithIssueField,
                                      firestore_api.Value(booleanValue: true),
                                    ),
                                  ],
                                ),
                              ),
                        orderBy: <firestore_api.Order>[
                          firestore_api.Order(
                            field: firestore_api.FieldReference(
                              fieldPath: '__name__',
                            ),
                          ),
                        ],
                        startAt: after == null
                            ? null
                            : firestore_api.Cursor(
                                before: false,
                                values: <firestore_api.Value>[
                                  firestore_api.Value(referenceValue: after),
                                ],
                              ),
                        limit: _firestorePageSize,
                      ),
                    ),
                    target.documentsRoot,
                  ),
                ]
                .map((element) => element.document)
                .whereType<firestore_api.Document>()
                .toList(growable: false);
        final List<firestore_api.Write> writes = <firestore_api.Write>[
          for (final firestore_api.Document document in page)
            if (!closing ||
                (_caseStatus(document.fields?['status']) ??
                        ArmCaseStatus.newCase) ==
                    ArmCaseStatus.newCase)
              firestore_api.Write(
                update: firestore_api.Document(
                  name: document.name,
                  fields: fields,
                ),
                // Named and absent is removed, which is what a reopened case
                // needs of its expiry.
                updateMask: firestore_api.DocumentMask(
                  fieldPaths: <String>{
                    ...fields.keys,
                    armClosedWithIssueField,
                    armExpiryField,
                  }.toList(growable: false),
                ),
                currentDocument: firestore_api.Precondition(exists: true),
              ),
        ];
        if (writes.isNotEmpty) {
          await documents.commit(
            firestore_api.CommitRequest(writes: writes),
            'projects/${target.customerProjectId}/databases/${target.databaseId}',
          );
        }
        if (page.length < _firestorePageSize) return;
        after = page.last.name;
      }
    } on firestore_api.DetailedApiRequestError {
      throw ArmServiceException(
        code: ArmServiceErrorCode.unavailable,
        message:
            'The fault was updated, but not all of its cases were '
            '${closing ? 'closed' : 'reopened'} with it. Set the status again '
            'to finish.',
        retryable: true,
      );
    }
  }

  @override
  Future<ArmCaseRecord?> updateCaseStatus({
    required String projectId,
    required String caseId,
    required ArmCaseStatusMutation mutation,
  }) async {
    final target = await _router.resolve(projectId);
    final name = '${target.documentsRoot}/$armCasesCollectionId/$caseId';
    final DateTime now = _clock().toUtc();
    final updated = await _patchStatus(
      name: name,
      // Set by itself, whatever its fault did: reopening the fault later does
      // not touch it. An open case has no expiry to carry.
      cleared: const <String>[armClosedWithIssueField, armExpiryField],
      fields: <String, firestore_api.Value>{
        if (armCaseStatusIsClosed(mutation.status))
          armExpiryField: firestore_api.Value(
            timestampValue: now.add(armClosedCaseRetention).toIso8601String(),
          ),
        'status': firestore_api.Value(
          stringValue: _caseStatusWireName(mutation.status),
        ),
        'statusUpdatedAt': firestore_api.Value(
          timestampValue: now.toIso8601String(),
        ),
        'statusUpdatedBy': firestore_api.Value(stringValue: mutation.updatedBy),
        'statusSource': firestore_api.Value(stringValue: mutation.statusSource),
      },
    );
    if (updated == null) {
      return null;
    }
    final record = _caseRecord(updated);
    if (record == null) {
      throw const ArmServiceException(
        code: ArmServiceErrorCode.internal,
        message: 'The updated ARM case document is not readable.',
      );
    }
    return record;
  }

  @override
  Future<ArmCaseRecord?> updateCaseSeverity({
    required String projectId,
    required String caseId,
    required ArmCaseSeverityMutation mutation,
  }) async {
    final target = await _router.resolve(projectId);
    final name = '${target.documentsRoot}/$armCasesCollectionId/$caseId';
    // Written to `operatorSeverity`, never to `severity`. The captured value
    // is evidence about what the SDK saw; overwriting it would destroy the
    // only record of what the fault looked like when it happened.
    final updated = await _patchStatus(
      name: name,
      fields: <String, firestore_api.Value>{
        'operatorSeverity': firestore_api.Value(
          stringValue: armSeverityWireName(mutation.severity),
        ),
        'severityUpdatedAt': firestore_api.Value(
          timestampValue: _clock().toIso8601String(),
        ),
        'severityUpdatedBy': firestore_api.Value(
          stringValue: mutation.updatedBy,
        ),
        'severitySource': firestore_api.Value(
          stringValue: mutation.severitySource,
        ),
      },
    );
    if (updated == null) {
      return null;
    }
    final record = _caseRecord(updated);
    if (record == null) {
      throw const ArmServiceException(
        code: ArmServiceErrorCode.internal,
        message: 'The updated ARM case document is not readable.',
      );
    }
    return record;
  }

  @override
  Future<ArmIssueRecord?> updateIssueTags({
    required String projectId,
    required String issueId,
    required ArmIssueTagsMutation mutation,
  }) async {
    final target = await _router.resolve(projectId);
    final name = '${target.documentsRoot}/$armIssuesCollectionId/$issueId';
    // The whole array, replaced. Firestore has array-union, and using it here
    // would make a removal impossible to express through the same route.
    final updated = await _patchStatus(
      name: name,
      fields: <String, firestore_api.Value>{
        'tags': firestore_api.Value(
          arrayValue: firestore_api.ArrayValue(
            values: <firestore_api.Value>[
              for (final String tag in mutation.tags)
                firestore_api.Value(stringValue: tag),
            ],
          ),
        ),
        'tagsUpdatedAt': firestore_api.Value(
          timestampValue: _clock().toIso8601String(),
        ),
        'tagsUpdatedBy': firestore_api.Value(stringValue: mutation.updatedBy),
        'tagSource': firestore_api.Value(stringValue: mutation.tagSource),
      },
    );
    if (updated == null) {
      return null;
    }
    final record = _issueRecord(updated);
    if (record == null) {
      throw const ArmServiceException(
        code: ArmServiceErrorCode.internal,
        message: 'The updated ARM issue document is not readable.',
      );
    }
    return record;
  }

  @override
  Future<ArmTicketPageSlice> listTickets({
    required String projectId,
    required ArmTicketQuery query,
  }) async {
    // Manifold, not ARM: a ticket is somebody writing in, and the Helpdesk is
    // offered to every project with Manifold whether or not it bought ARM.
    final target = await _router.resolve(
      projectId,
      offering: ArmRoutedOffering.helpdesk,
    );
    final page = await _page<ArmTicketRecord>(
      target: target,
      collectionId: manifoldTicketsCollectionId,
      orderField: 'updatedAt',
      cursor: query.cursor,
      pageSize: query.pageSize,
      decode: _ticketRecord,
      timestampOf: (record) => record.updatedAt,
      idOf: (record) => record.ticketId,
      keep: (record) =>
          (query.status == null || record.status == query.status) &&
          (query.issueId == null || record.issueId == query.issueId),
    );
    return ArmTicketPageSlice(
      tickets: page.items,
      hasMore: page.next != null,
      nextCursor: page.next,
    );
  }

  @override
  Future<ArmTicketRecord?> getTicket({
    required String projectId,
    required String ticketId,
  }) async {
    final target = await _router.resolve(
      projectId,
      offering: ArmRoutedOffering.helpdesk,
    );
    final document = await _getDocument(
      '${target.documentsRoot}/$manifoldTicketsCollectionId/$ticketId',
    );
    if (document == null) return null;
    final record = _ticketRecord(document);
    if (record == null) {
      throw const ArmServiceException(
        code: ArmServiceErrorCode.internal,
        message: 'The stored ARM ticket is not readable.',
      );
    }
    return record;
  }

  @override
  Future<ArmTicketRecord> writeTicket({
    required String projectId,
    required ArmTicketRecord ticket,
  }) async {
    final target = await _router.resolve(
      projectId,
      offering: ArmRoutedOffering.helpdesk,
    );
    final name =
        '${target.documentsRoot}/$manifoldTicketsCollectionId/${ticket.ticketId}';
    try {
      await _firestoreApi.projects.databases.documents.patch(
        firestore_api.Document(
          name: name,
          fields: encodeArmTicketDocumentFields(ticket),
        ),
        name,
        updateMask_fieldPaths: const <String>[
          'ticketId',
          'ticket',
          'status',
          'updatedAt',
        ],
      );
    } on firestore_api.DetailedApiRequestError catch (error) {
      throw _upstreamFailure(error);
    }
    return ticket;
  }

  ArmTicketRecord? _ticketRecord(firestore_api.Document document) {
    final fields = document.fields ?? const <String, firestore_api.Value>{};
    final String? payload = fields['ticket']?.stringValue;
    if (payload == null || payload.isEmpty) return null;
    try {
      return decodeArmTicketRecord(jsonDecode(payload), r'$');
    } on Object {
      // One unreadable ticket does not take the listing down with it: the rest
      // of the project's tickets are still answerable, and a page that failed
      // outright would hide them behind one bad document.
      return null;
    }
  }

  /// A project's alerting configuration, as one document.
  ///
  /// One document rather than two collections, because policies name channels
  /// by id and are edited together: a read that returned policies without the
  /// channels they reference would render a policy notifying nothing.
  ///
  /// **In the registry project, not the client's.** A notification channel
  /// holds the addresses Citadel will send to, and a policy decides when. A
  /// client-writable document deciding who Citadel messages is a way to make
  /// Citadel send to anyone.
  @override
  Future<ArmAlertingConfiguration> readAlerting({
    required String projectId,
  }) async {
    final name = '$_registryDocumentsRoot/$armAlertingCollectionId/$projectId';
    firestore_api.Document? document;
    try {
      document = await _firestoreApi.projects.databases.documents.get(name);
    } on firestore_api.DetailedApiRequestError catch (error) {
      // A project that has configured nothing has no document, which is an
      // empty configuration and not a failure.
      if (error.status != 404) rethrow;
    }
    if (document == null) {
      return ArmAlertingConfiguration(projectId: projectId);
    }
    final fields = document.fields ?? const <String, firestore_api.Value>{};
    final String? payload = fields['configuration']?.stringValue;
    if (payload == null || payload.isEmpty) {
      return ArmAlertingConfiguration(projectId: projectId);
    }
    try {
      return decodeArmAlertingConfiguration(jsonDecode(payload));
    } on Object {
      throw const ArmServiceException(
        code: ArmServiceErrorCode.internal,
        message: 'The stored ARM alerting configuration is not readable.',
      );
    }
  }

  @override
  Future<ArmAlertingConfiguration> writeAlerting({
    required String projectId,
    required ArmAlertingConfiguration configuration,
    required String updatedBy,
  }) async {
    final stored = configuration.copyWith(projectId: projectId);
    // Round-tripped through the codec before it is written, so a shape the
    // reader would refuse can never reach storage.
    final String payload = jsonEncode(
      encodeArmAlertingConfiguration(
        decodeArmAlertingConfiguration(encodeArmAlertingConfiguration(stored)),
      ),
    );
    final name = '$_registryDocumentsRoot/$armAlertingCollectionId/$projectId';
    await _firestoreApi.projects.databases.documents.patch(
      firestore_api.Document(
        name: name,
        fields: <String, firestore_api.Value>{
          'projectId': firestore_api.Value(stringValue: projectId),
          'configuration': firestore_api.Value(stringValue: payload),
          'updatedAt': firestore_api.Value(
            timestampValue: _clock().toIso8601String(),
          ),
          'updatedBy': firestore_api.Value(stringValue: updatedBy),
        },
      ),
      name,
      updateMask_fieldPaths: const <String>[
        'projectId',
        'configuration',
        'updatedAt',
        'updatedBy',
      ],
    );
    return stored;
  }

  Future<firestore_api.Document?> _patchStatus({
    required String name,
    required Map<String, firestore_api.Value> fields,

    /// Removed from the document unless [fields] sets them.
    List<String> cleared = const <String>[],
  }) async {
    try {
      return await _firestoreApi.projects.databases.documents.patch(
        firestore_api.Document(name: name, fields: fields),
        name,
        updateMask_fieldPaths: <String>{
          ...fields.keys,
          ...cleared,
        }.toList(growable: false),
        currentDocument_exists: true,
      );
    } on firestore_api.DetailedApiRequestError catch (error) {
      if (error.status == 404 || error.status == 400) {
        return null;
      }
      throw _upstreamFailure(error);
    }
  }

  Future<firestore_api.Document?> _getDocument(String name) async {
    try {
      return await _firestoreApi.projects.databases.documents.get(name);
    } on firestore_api.DetailedApiRequestError catch (error) {
      if (error.status == 404) {
        return null;
      }
      throw _upstreamFailure(error);
    }
  }

  /// One page of a collection, newest first, reading only what the page needs.
  ///
  /// This used to read the whole collection for every page, and refused once
  /// it passed [maxScanDocuments]. Firestore now does the ordering, in two
  /// queries merged here: ARM writers have stored the ordering field both as a
  /// timestamp and as an ISO-8601 string, and Firestore sorts the two types
  /// apart. A range filter selects one type, so each query is one type's
  /// records in order, on the single-field index every database has.
  ///
  /// Filters Firestore is not asked to apply are applied here, so a sparse one
  /// can read far for few records. Past [maxScanDocuments] reads the page
  /// stops short and says where to carry on, rather than failing: a caller
  /// may see a page with fewer records than it asked for, or none, and a
  /// token. Only a page without a token is the end.
  Future<_Page<T>> _page<T>({
    required ArmProjectTarget target,
    required String collectionId,
    required String orderField,
    required ArmPageCursor? cursor,
    required int pageSize,
    required T? Function(firestore_api.Document) decode,
    required DateTime Function(T) timestampOf,
    required String Function(T) idOf,
    required bool Function(T) keep,
    DateTime? since,
    ({String field, String value})? equals,
  }) async {
    // An equality beside the ordering needs a composite index. A client whose
    // data plane predates it has none: the filter is then applied here.
    final String indexKey = '${target.documentsRoot}/$collectionId';
    var pushed = equals != null && !_withoutIndex.contains(indexKey)
        ? equals
        : null;
    while (true) {
      try {
        return await _readPage<T>(
          target: target,
          collectionId: collectionId,
          orderField: orderField,
          cursor: cursor,
          pageSize: pageSize,
          decode: decode,
          timestampOf: timestampOf,
          idOf: idOf,
          keep: keep,
          since: since,
          equals: pushed,
        );
      } on firestore_api.DetailedApiRequestError catch (error) {
        if (pushed != null && error.status == 400) {
          _withoutIndex.add(indexKey);
          pushed = null;
          continue;
        }
        throw _upstreamFailure(error);
      }
    }
  }

  /// Collections seen to lack the composite index, for this instance's life.
  final Set<String> _withoutIndex = <String>{};

  Future<_Page<T>> _readPage<T>({
    required ArmProjectTarget target,
    required String collectionId,
    required String orderField,
    required ArmPageCursor? cursor,
    required int pageSize,
    required T? Function(firestore_api.Document) decode,
    required DateTime Function(T) timestampOf,
    required String Function(T) idOf,
    required bool Function(T) keep,
    required DateTime? since,
    required ({String field, String value})? equals,
  }) async {
    final streams = <_OrderedDocuments>[
      for (final bool asText in const <bool>[false, true])
        _OrderedDocuments(
          firestoreApi: _firestoreApi,
          parent: target.documentsRoot,
          collectionId: collectionId,
          orderField: orderField,
          asText: asText,
          since: since,
          until: cursor?.timestamp,
          equals: equals,
          batch: pageSize + 1,
        ),
    ];
    final heads = <({firestore_api.Document document, T record})?>[null, null];
    final items = <T>[];
    ArmPageCursor? position = cursor;

    Future<void> advance(int index) async {
      heads[index] = null;
      firestore_api.Document? document;
      while ((document = await streams[index].next()) != null) {
        final T? record = decode(document!);
        if (record == null) continue;
        // The bounds sent to Firestore are inclusive and, for text, only as
        // fine as a second; the exact ones are applied here.
        if (cursor != null &&
            _compare(
                  timestampOf(record),
                  idOf(record),
                  cursor.timestamp,
                  cursor.documentId,
                ) >=
                0) {
          continue;
        }
        if (since != null && timestampOf(record).isBefore(since)) continue;
        heads[index] = (document: document, record: record);
        return;
      }
    }

    await Future.wait(<Future<void>>[advance(0), advance(1)]);
    while (heads.any((head) => head != null)) {
      final int newest;
      if (heads[0] == null) {
        newest = 1;
      } else if (heads[1] == null) {
        newest = 0;
      } else {
        newest =
            _compare(
                  timestampOf(heads[0]!.record),
                  idOf(heads[0]!.record),
                  timestampOf(heads[1]!.record),
                  idOf(heads[1]!.record),
                ) >=
                0
            ? 0
            : 1;
      }
      final T record = heads[newest]!.record;
      if (keep(record)) {
        if (items.length == pageSize) {
          // There is at least one more, so the page ends at its last record.
          return _Page<T>(items: items, next: position);
        }
        items.add(record);
      }
      final int read = streams[0].read + streams[1].read;
      // Everything up to this record has been answered or filtered out.
      position = ArmPageCursor(
        timestamp: timestampOf(record),
        documentId: idOf(record),
      );
      if (read >= maxScanDocuments) {
        return _Page<T>(items: items, next: position);
      }
      await advance(newest);
    }
    return _Page<T>(items: items);
  }

  ArmServiceException _upstreamFailure(
    firestore_api.DetailedApiRequestError error,
  ) {
    // A project that has no Firestore at all, as opposed to one that is
    // failing.
    //
    // ARM turned on for a client whose Firebase has not been connected yet is
    // the ordinary state of a client mid-onboarding, and Firestore answers it
    // with a 404 naming the database. Reporting that as "unavailable" made the
    // Platform API forward a 502 and the Console show a gateway error, so a
    // setup step nobody had done yet read as an outage. It is a precondition,
    // it is not retryable, and it names what to do. See F-024.
    if (error.status == 404) {
      return const ArmServiceException(
        code: ArmServiceErrorCode.failedPrecondition,
        message:
            'This client has no Firestore database yet. Connect the client\'s '
            'Firebase project before ARM can read their records.',
      );
    }
    // This runtime's own grant, not the caller's roles.
    //
    // Whoever asked was authorized by the Platform API before the request was
    // proxied here, so a refusal at the customer boundary is never a statement
    // about them — it is the binding that lets this service read that client's
    // database, missing. Reported as `permissionDenied` it reached the Console
    // as 403 and was rendered "Not permitted. Your access does not cover this
    // in Manifold. Open Palisade → Access…" to an operator holding superdev,
    // with the real sentence one disclosure away. There is no role in Palisade
    // that grants a service account on a customer project.
    //
    // A precondition, like the 404 above and for the same reason: the product
    // is on, the caller is allowed, and the client's side of it is not
    // finished. 412 is what the Console already translates into "not set up
    // yet — run the setup for this product", which is now the step that makes
    // the grant. See `G4-64`, and F-024 for the same shape one refusal up.
    if (error.status == 403 || error.status == 401) {
      return const ArmServiceException(
        code: ArmServiceErrorCode.failedPrecondition,
        message:
            'This runtime is not granted on the client\'s Firestore database '
            'yet. Run the product\'s setup for this project, which creates '
            'the database and the binding together.',
      );
    }
    return const ArmServiceException(
      code: ArmServiceErrorCode.unavailable,
      message: 'The customer Firestore boundary is unavailable.',
      retryable: true,
    );
  }

  ArmIssueRecord? _issueRecord(firestore_api.Document document) =>
      decodeArmIssueFields(
        _documentId(document),
        document.fields ?? const <String, firestore_api.Value>{},
      );
  ArmCaseRecord? _caseRecord(firestore_api.Document document) {
    final fields = document.fields ?? const <String, firestore_api.Value>{};
    final caseId = _resourceId(fields['caseId']) ?? _documentId(document);
    final issueId = _resourceId(fields['issueId']);
    final createdAt = _timestamp(fields['createdAt']);
    if (caseId == null || issueId == null || createdAt == null) {
      return null;
    }
    return ArmCaseRecord(
      caseId: caseId,
      issueId: issueId,
      // The issue ID is derived from the capture fingerprint, so it is the
      // truthful stand-in when a legacy document omits the field.
      fingerprint: _text(fields['fingerprint'], fallback: issueId),
      severity: _text(fields['severity'], fallback: 'unknown'),
      category: _text(fields['category']),
      feature: _text(fields['feature']),
      operation: _text(fields['operation']),
      message: _text(fields['message']),
      errorType: _text(fields['errorType']),
      stackTrace: _text(fields['stackTrace']),
      sessionId: _text(fields['sessionId']),
      handled: fields['handled']?.booleanValue ?? false,
      createdAt: createdAt,
      context: _jsonMap(fields['context']),
      tags: _jsonMap(fields['tags']),
      breadcrumbs: _jsonMapList(fields['breadcrumbs']),
      errorName: _optionalText(fields['errorName']),
      errorData: _optionalJsonMap(fields['errorData']),
      recoverySnapshot: _optionalJsonMap(fields['recoverySnapshot']),
      screenshot: _optionalJsonMap(fields['screenshot']),
      status: _caseStatus(fields['status']),
      appVersion: _optionalText(fields['appVersion']),
      buildNumber: _optionalText(fields['buildNumber']),
      releaseChannel: _optionalText(fields['releaseChannel']),
      environment: _optionalText(fields['environment']),
      source: _optionalText(fields['source']),
      operatorSeverity: _optionalText(fields['operatorSeverity']),
      severityUpdatedBy: _optionalText(fields['severityUpdatedBy']),
      severityUpdatedAt: _timestamp(fields['severityUpdatedAt']),
    );
  }
}

/// An issue from its stored fields, or null when they do not describe one.
ArmIssueRecord? decodeArmIssueFields(
  String? documentId,
  Map<String, firestore_api.Value> fields,
) {
  final issueId = _resourceId(fields['issueId']) ?? documentId;
  final lastSeenAt = _timestamp(fields['lastSeenAt']);
  if (issueId == null || lastSeenAt == null) {
    return null;
  }
  return ArmIssueRecord(
    issueId: issueId,
    severity: _text(fields['severity'], fallback: 'unknown'),
    category: _text(fields['category']),
    feature: _text(fields['feature']),
    operation: _text(fields['operation']),
    firstSeenAt: _timestamp(fields['firstSeenAt']) ?? lastSeenAt,
    lastSeenAt: lastSeenAt,
    caseCount: _integer(fields['caseCount']),
    firstCaseId: _resourceId(fields['firstCaseId']),
    lastCaseId: _resourceId(fields['lastCaseId']),
    status: _issueStatus(fields['status']),
    appVersion: _optionalText(fields['appVersion']),
    buildNumber: _optionalText(fields['buildNumber']),
    releaseChannel: _optionalText(fields['releaseChannel']),
    environment: _optionalText(fields['environment']),
    tags: _tagList(fields['tags']),
  );
}

/// A fingerprint's tags, from whatever is stored.
///
/// Tolerant of a missing or wrongly typed field and strict about the values:
/// a document written by an older build has no `tags`, which is untagged and
/// not an error, while a malformed entry is dropped rather than surfaced —
/// a tag nobody can read is not worth failing a whole listing over.
List<String> _tagList(firestore_api.Value? value) {
  final List<firestore_api.Value>? values = value?.arrayValue?.values;
  if (values == null) return const <String>[];
  final Set<String> tags = <String>{};
  for (final firestore_api.Value entry in values) {
    final String? tag = entry.stringValue?.trim().toLowerCase();
    if (tag == null || tag.isEmpty) continue;
    tags.add(tag);
  }
  final List<String> ordered = tags.toList()..sort();
  return List<String>.unmodifiable(ordered);
}

class _Page<T> {
  const _Page({required this.items, this.next});

  final List<T> items;

  /// Where the next page starts; null at the end.
  final ArmPageCursor? next;
}

/// One collection's documents whose [orderField] is of one type, newest first,
/// fetched in batches as they are asked for.
class _OrderedDocuments {
  _OrderedDocuments({
    required this.firestoreApi,
    required this.parent,
    required this.collectionId,
    required this.orderField,
    required this.asText,
    required this.since,
    required this.until,
    required this.equals,
    required this.batch,
  });

  final firestore_api.FirestoreApi firestoreApi;
  final String parent;
  final String collectionId;
  final String orderField;
  final bool asText;
  final DateTime? since;
  final DateTime? until;
  final ({String field, String value})? equals;
  final int batch;

  /// Documents read so far, which is what Firestore bills.
  int read = 0;

  final List<firestore_api.Document> _buffer = <firestore_api.Document>[];
  var _index = 0;
  var _finished = false;
  firestore_api.Document? _last;

  Future<firestore_api.Document?> next() async {
    if (_index >= _buffer.length && !_finished) await _fetch();
    return _index < _buffer.length ? _buffer[_index++] : null;
  }

  Future<void> _fetch() async {
    // Later batches grow: a caller still asking is filtering most of it out.
    final int limit = read == 0
        ? batch
        : (read * 2 > _firestorePageSize ? _firestorePageSize : read * 2);
    final response = await firestoreApi.projects.databases.documents.runQuery(
      firestore_api.RunQueryRequest(
        structuredQuery: firestore_api.StructuredQuery(
          from: <firestore_api.CollectionSelector>[
            firestore_api.CollectionSelector(collectionId: collectionId),
          ],
          where: firestore_api.Filter(
            compositeFilter: firestore_api.CompositeFilter(
              op: 'AND',
              filters: <firestore_api.Filter>[
                if (equals case final wanted?)
                  _filter(
                    wanted.field,
                    'EQUAL',
                    firestore_api.Value(stringValue: wanted.value),
                  ),
                _filter(orderField, 'GREATER_THAN_OR_EQUAL', _lower()),
                if (until != null)
                  _filter(orderField, 'LESS_THAN_OR_EQUAL', _upper(until!)),
              ],
            ),
          ),
          orderBy: <firestore_api.Order>[
            firestore_api.Order(
              field: firestore_api.FieldReference(fieldPath: orderField),
              direction: 'DESCENDING',
            ),
            firestore_api.Order(
              field: firestore_api.FieldReference(fieldPath: '__name__'),
              direction: 'DESCENDING',
            ),
          ],
          startAt: _last == null
              ? null
              : firestore_api.Cursor(
                  values: <firestore_api.Value>[
                    _last!.fields![orderField]!,
                    firestore_api.Value(referenceValue: _last!.name),
                  ],
                  before: false,
                ),
          limit: limit,
        ),
      ),
      parent,
    );
    _buffer.clear();
    _index = 0;
    for (final element in response) {
      if (element.document case final document?) _buffer.add(document);
    }
    read += _buffer.length;
    if (_buffer.isNotEmpty) _last = _buffer.last;
    if (_buffer.length < limit) _finished = true;
  }

  firestore_api.Filter _filter(
    String field,
    String op,
    firestore_api.Value value,
  ) => firestore_api.Filter(
    fieldFilter: firestore_api.FieldFilter(
      field: firestore_api.FieldReference(fieldPath: field),
      op: op,
      value: value,
    ),
  );

  // Always present: a range filter also restricts the query to its own type.
  firestore_api.Value _lower() => asText
      ? firestore_api.Value(stringValue: since == null ? '' : _second(since!))
      : firestore_api.Value(
          timestampValue: (since ?? DateTime.utc(1)).toUtc().toIso8601String(),
        );

  firestore_api.Value _upper(DateTime value) => asText
      ? firestore_api.Value(stringValue: '${_second(value)}\uf8ff')
      : firestore_api.Value(timestampValue: value.toUtc().toIso8601String());

  /// `2026-12-23T10:00:00`: writers differ in how many fraction digits follow.
  static String _second(DateTime value) =>
      value.toUtc().toIso8601String().substring(0, 19);
}

int _compare(
  DateTime leftTimestamp,
  String leftId,
  DateTime rightTimestamp,
  String rightId,
) {
  final byTimestamp = leftTimestamp.compareTo(rightTimestamp);
  return byTimestamp != 0 ? byTimestamp : leftId.compareTo(rightId);
}

String _caseStatusWireName(ArmCaseStatus status) =>
    status == ArmCaseStatus.newCase ? 'new' : status.name;

String? _documentId(firestore_api.Document document) {
  final name = document.name;
  if (name == null) return null;
  final id = name.split('/').last;
  return _isResourceId(id) ? id : null;
}

bool _isResourceId(String value) =>
    RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$').hasMatch(value);

String? _resourceId(firestore_api.Value? value) {
  final text = value?.stringValue?.trim();
  if (text == null || !_isResourceId(text)) return null;
  return text;
}

String _text(firestore_api.Value? value, {String fallback = ''}) {
  final text = value?.stringValue;
  return text == null || text.isEmpty ? fallback : text;
}

String? _optionalText(firestore_api.Value? value) {
  final text = value?.stringValue;
  return text == null || text.isEmpty ? null : text;
}

int _integer(firestore_api.Value? value) {
  final raw = value?.integerValue;
  if (raw != null) return int.tryParse(raw) ?? 0;
  return value?.doubleValue?.toInt() ?? 0;
}

/// ARM writers have emitted both real Firestore timestamps and ISO-8601
/// strings, so both are accepted and normalised to UTC here.
DateTime? _timestamp(firestore_api.Value? value) {
  final raw = value?.timestampValue ?? value?.stringValue;
  if (raw == null) return null;
  final parsed = DateTime.tryParse(raw);
  return parsed?.toUtc();
}

ArmIssueStatus? _issueStatus(firestore_api.Value? value) {
  final text = value?.stringValue?.trim().toLowerCase().replaceAll(' ', '_');
  if (text == null || text.isEmpty) return null;
  for (final status in ArmIssueStatus.values) {
    if (status.name == text) return status;
  }
  return null;
}

ArmCaseStatus? _caseStatus(firestore_api.Value? value) {
  final text = value?.stringValue?.trim().toLowerCase().replaceAll(' ', '_');
  if (text == null || text.isEmpty) return null;
  if (text == 'new') return ArmCaseStatus.newCase;
  for (final status in ArmCaseStatus.values) {
    if (status.name == text) return status;
  }
  return null;
}

Map<String, Object?> _jsonMap(firestore_api.Value? value) =>
    _optionalJsonMap(value) ?? const <String, Object?>{};

Map<String, Object?>? _optionalJsonMap(firestore_api.Value? value) {
  final fields = value?.mapValue?.fields;
  if (fields == null) return null;
  return <String, Object?>{
    for (final entry in fields.entries) entry.key: _jsonValue(entry.value),
  };
}

List<Map<String, Object?>> _jsonMapList(firestore_api.Value? value) {
  final values = value?.arrayValue?.values;
  if (values == null) return const <Map<String, Object?>>[];
  return <Map<String, Object?>>[
    for (final item in values) _optionalJsonMap(item) ?? <String, Object?>{},
  ];
}

Object? _jsonValue(firestore_api.Value value) {
  if (value.nullValue != null) return null;
  if (value.booleanValue != null) return value.booleanValue;
  if (value.integerValue != null) {
    return int.tryParse(value.integerValue!) ?? value.integerValue;
  }
  if (value.doubleValue != null) return value.doubleValue;
  if (value.timestampValue != null) return value.timestampValue;
  if (value.stringValue != null) return value.stringValue;
  if (value.bytesValue != null) return value.bytesValue;
  if (value.referenceValue != null) return value.referenceValue;
  if (value.geoPointValue != null) {
    return <String, Object?>{
      'latitude': value.geoPointValue!.latitude,
      'longitude': value.geoPointValue!.longitude,
    };
  }
  if (value.arrayValue != null) {
    return <Object?>[
      for (final item
          in value.arrayValue!.values ?? const <firestore_api.Value>[])
        _jsonValue(item),
    ];
  }
  if (value.mapValue != null) {
    return <String, Object?>{
      for (final entry
          in (value.mapValue!.fields ?? const <String, firestore_api.Value>{})
              .entries)
        entry.key: _jsonValue(entry.value),
    };
  }
  return null;
}
