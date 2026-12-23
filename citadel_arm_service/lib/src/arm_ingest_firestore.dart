import 'package:arm_tooling_core/arm_tooling_core.dart';
import 'package:crypto/crypto.dart';
import 'package:googleapis/firestore/v1.dart' as firestore_api;

import 'arm_alert_rules.dart' show armRepeatWindow;
import 'arm_alert_settings.dart' show ArmAlertTransition;
import 'arm_ingest.dart';
import 'arm_private_service.dart';
import 'arm_project_router.dart';
import 'arm_retention.dart';
import 'arm_firestore_repository.dart'
    show encodeArmTicketDocumentFields, manifoldTicketsCollectionId;
import 'arm_service_models.dart' show ArmServiceErrorCode, ArmTicketRecord;

/// Where a client's ARM ingest key is kept: `arm_projects/{projectId}` in the
/// registry, field `ingestKey`.
///
/// The registry rules' catch-all closes the collection to every browser, the
/// Console included, for the reason Conduit's `conduit_projects` is closed: a
/// reader learns the key, a writer can mint one. The Platform API issues it,
/// under its own account; this service only reads it.
const String armProjectsCollectionId = 'arm_projects';

final class FirestoreArmIngestKeyRegistry implements ArmIngestKeyRegistry {
  FirestoreArmIngestKeyRegistry({
    required firestore_api.FirestoreApi firestoreApi,
    required String registryProjectId,
    String registryDatabaseId = '(default)',
    this.cacheDuration = const Duration(seconds: 60),
    DateTime Function()? clock,
  }) : _firestoreApi = firestoreApi,
       _documentsRoot =
           'projects/$registryProjectId/databases/$registryDatabaseId/documents',
       _clock = clock ?? (() => DateTime.now().toUtc());

  final firestore_api.FirestoreApi _firestoreApi;
  final String _documentsRoot;
  final Duration cacheDuration;
  final DateTime Function() _clock;
  final Map<String, _HeldKeys> _cache = <String, _HeldKeys>{};

  @override
  Future<bool> verify(String clientId, String key) async {
    final _HeldKeys held = await _read(clientId);
    if (held.key case final String current
        when _constantTimeEquals(armIngestKeyHash(current), armIngestKeyHash(key))) {
      return true;
    }
    // The key before a rotation, until the overlap its owner chose runs out or
    // they revoke it. The clock decides, not the cache: an overlap ends on time.
    return held.previousHash != null &&
        held.previousExpiresAt != null &&
        held.previousExpiresAt!.isAfter(_clock()) &&
        _constantTimeEquals(held.previousHash!, armIngestKeyHash(key));
  }

  @override
  Future<Set<String>?> targetsOf(String clientId) async =>
      (await _read(clientId)).targets;

  /// One read of `arm_projects/{clientId}` serves the key and the targets,
  /// cached for a minute either way. A rotated key or a removed target
  /// therefore takes up to a minute to stop working, which is the price of not
  /// reading the registry on every capture.
  Future<_HeldKeys> _read(String clientId) async {
    final DateTime now = _clock();
    final _HeldKeys? cached = _cache[clientId];
    if (cached != null && cached.cachedUntil.isAfter(now)) return cached;
    Map<String, firestore_api.Value> fields =
        const <String, firestore_api.Value>{};
    // A direct read of one document, never a scan of every client's: the
    // client id names it.
    try {
      final firestore_api.Document document = await _firestoreApi
          .projects
          .databases
          .documents
          .get('$_documentsRoot/$armProjectsCollectionId/$clientId');
      fields = document.fields ?? fields;
    } on firestore_api.DetailedApiRequestError catch (error) {
      if (error.status != 404) {
        throw const ArmServiceException(
          code: ArmServiceErrorCode.unavailable,
          message: 'The Citadel registry is unavailable.',
          retryable: true,
        );
      }
    }
    final String? value = fields['ingestKey']?.stringValue?.trim();
    final Map<String, firestore_api.Value>? previous =
        fields['previousKey']?.mapValue?.fields;
    return _cache[clientId] = (
      key: value == null || value.isEmpty ? null : value,
      previousHash: previous?['hash']?.stringValue,
      previousExpiresAt: _storedTime(previous?['expiresAt']),
      targets: fields['targets']?.mapValue?.fields?.keys.toSet(),
      cachedUntil: now.add(cacheDuration),
    );
  }
}

typedef _HeldKeys = ({
  String? key,

  /// Only its hash is kept once a key has been replaced.
  String? previousHash,
  DateTime? previousExpiresAt,
  Set<String>? targets,
  DateTime cachedUntil,
});

/// Compares digests rather than strings, so the time taken says nothing about
/// how much of a guessed key was right.
bool _constantTimeEquals(String a, String b) {
  final List<int> left = sha256.convert(a.codeUnits).bytes;
  final List<int> right = sha256.convert(b.codeUnits).bytes;
  var difference = 0;
  for (var i = 0; i < left.length; i += 1) {
    difference |= left[i] ^ right[i];
  }
  return difference == 0;
}

/// Where the ingest notes when each key was last used:
/// `armKeyUse/{armIngestKeyId}` in the client's `citadel-arm`.
///
/// The client's database and not the registry, because the ingest is open to
/// the internet and may only read the registry, which holds every grant. The
/// document names a key by [armIngestKeyId] and never holds one.
const String armKeyUseCollectionId = 'armKeyUse';

/// Notes that a key was used, at most once in [every] per key and instance.
/// Never fails and never waits long: a capture matters and this does not.
ArmIngestKeyUseRecorder createFirestoreArmKeyUseRecorder({
  required firestore_api.FirestoreApi firestoreApi,
  Duration every = const Duration(minutes: 10),
  Duration timeout = const Duration(seconds: 2),
}) {
  final Map<String, DateTime> noted = <String, DateTime>{};
  return ({
    required ArmProjectTarget target,
    required String keyId,
    required DateTime at,
  }) async {
    final String name =
        '${target.documentsRoot}/$armKeyUseCollectionId/$keyId';
    final DateTime? last = noted[name];
    if (last != null && at.difference(last) < every) return;
    noted[name] = at;
    try {
      await firestoreApi.projects.databases.documents
          .patch(
            firestore_api.Document(
              fields: encodeArmFields(<String, dynamic>{'lastUsedAt': at}),
            ),
            name,
            updateMask_fieldPaths: const <String>['lastUsedAt'],
          )
          .timeout(timeout);
    } on Object {
      noted.remove(name);
    }
  };
}

ArmKeyUseReader createFirestoreArmKeyUseReader({
  required firestore_api.FirestoreApi firestoreApi,
  required ArmProjectRouter router,
}) => (String projectId) async {
  final ArmProjectTarget target = await router.resolve(projectId);
  try {
    final firestore_api.ListDocumentsResponse listed = await firestoreApi
        .projects
        .databases
        .documents
        .list(target.documentsRoot, armKeyUseCollectionId, pageSize: 300);
    return <String, DateTime>{
      for (final firestore_api.Document document
          in listed.documents ?? const <firestore_api.Document>[])
        document.name!.split('/').last: ?_storedTime(
          document.fields?['lastUsedAt'],
        ),
    };
  } on firestore_api.DetailedApiRequestError {
    throw const ArmServiceException(
      code: ArmServiceErrorCode.unavailable,
      message: 'When the ingest keys were last used could not be read.',
      retryable: true,
    );
  }
};

/// Writes a capture into the client's `citadel-arm` in one transaction.
///
/// The issue upsert is `tooling_core`'s, done here instead of in a browser:
/// read the issue, keep its first-seen time and first case, add one to
/// `caseCount`, and write back **only the capture-owned fields** through an
/// update mask, so an operator's triage — `status`, tags — survives every
/// recurrence. The case is created with `exists: false`, so a redelivered
/// capture finds its case already there and changes nothing.
final class FirestoreArmIngestStore implements ArmIngestStore {
  FirestoreArmIngestStore({
    required firestore_api.FirestoreApi firestoreApi,
    this.maxAttempts = 4,
  }) : _firestoreApi = firestoreApi;

  final firestore_api.FirestoreApi _firestoreApi;
  final int maxAttempts;

  @override
  Future<ArmIngestOutcome> record({
    required ArmProjectTarget target,
    required String caseId,
    required ArmIngestCapture capture,
    required ArmCaptureRequest request,
    required DateTime receivedAt,
  }) async {
    final String database =
        'projects/${target.customerProjectId}/databases/${target.databaseId}';
    final String issueId = buildArmIssueId(request.fingerprint);
    final String issueName = '${target.documentsRoot}/armIssues/$issueId';
    final String caseName = '${target.documentsRoot}/armCases/$caseId';
    final documents = _firestoreApi.projects.databases.documents;

    for (var attempt = 1; ; attempt += 1) {
      try {
        final String transaction = (await documents.beginTransaction(
          firestore_api.BeginTransactionRequest(),
          database,
        )).transaction!;
        final List<firestore_api.BatchGetDocumentsResponseElement> read =
            await documents.batchGet(
              firestore_api.BatchGetDocumentsRequest(
                documents: <String>[issueName, caseName],
                transaction: transaction,
              ),
              database,
            );
        firestore_api.Document? found(String name) => read
            .map((element) => element.found)
            .whereType<firestore_api.Document>()
            .where((document) => document.name == name)
            .firstOrNull;

        if (found(caseName) != null) {
          await documents.rollback(
            firestore_api.RollbackRequest(transaction: transaction),
            database,
          );
          return ArmIngestOutcome(
            captureId: capture.captureId,
            caseId: caseId,
            issueId: issueId,
            duplicate: true,
            // A redelivery of the capture that opened an incident opens it
            // again: the first send may have died before it was signalled.
            transition:
                found(issueName)?.fields?['incidentId']?.stringValue == caseId
                ? ArmAlertTransition.opened
                : ArmAlertTransition.repeated,
          );
        }

        final Map<String, firestore_api.Value> existing =
            found(issueName)?.fields ?? const <String, firestore_api.Value>{};
        final int count = int.tryParse(existing['caseCount']?.integerValue ?? '') ??
            existing['caseCount']?.doubleValue?.toInt() ??
            0;
        // A beacon can arrive after a later capture of the same fault did —
        // it was sent as the page closed, or buffered offline. The issue's
        // latest occurrence and first occurrence are kept as the extremes,
        // never simply overwritten by whichever capture arrived last.
        final DateTime? seenBefore = DateTime.tryParse(
          existing['lastSeenAt']?.timestampValue ?? '',
        )?.toUtc();
        final DateTime? firstBefore = DateTime.tryParse(
          existing['firstSeenAt']?.timestampValue ?? '',
        )?.toUtc();
        final bool isLatest =
            seenBefore == null || !capture.occurredAt.isBefore(seenBefore);
        final bool isFirst =
            firstBefore == null || capture.occurredAt.isBefore(firstBefore);
        final Map<String, dynamic> issue = buildArmIssueDocumentMap(
          issueId: issueId,
          caseId: caseId,
          request: request,
          firstSeenAt: isFirst ? capture.occurredAt : firstBefore,
          lastSeenAt: isLatest ? capture.occurredAt : seenBefore,
          firstCaseId: isFirst
              ? caseId
              : existing['firstCaseId']?.stringValue ?? caseId,
          caseCount: count + 1,
        );
        if (!isLatest) {
          // The release and environment on an issue describe its latest
          // occurrence; an older capture does not get to overwrite them.
          issue['lastCaseId'] = existing['lastCaseId']?.stringValue ?? caseId;
          for (final String field in const <String>[
            'appVersion',
            'buildNumber',
            'releaseChannel',
            'environment',
            'severity',
          ]) {
            issue.remove(field);
          }
        }
        final String issueStatus = (existing['status']?.stringValue ?? '')
            .toLowerCase();
        final bool ended = issueStatus == 'resolved' || issueStatus == 'closed';
        final bool evidenceExpired =
            !ended &&
            await _evidenceExpired(
              target: target,
              transaction: transaction,
              existing: existing,
              occurredAt: capture.occurredAt,
              receivedAt: receivedAt,
            );
        final ArmAlertTransition transition = _incident(
          evidenceExpired: evidenceExpired,
          ended: ended,
          issue: issue,
          existing: existing,
          caseId: caseId,
          count: count,
          capture: capture,
          severity: request.severity.wireName,
          receivedAt: receivedAt,
        );
        final Map<String, dynamic> caseDocument = <String, dynamic>{
          ...buildArmCaseDocumentMap(
            caseId: caseId,
            issueId: issueId,
            request: request,
            createdAt: capture.occurredAt,
          ),
          // Which kind of client sent it, and when Citadel received it. The
          // reader ignores both; an operator chasing a clock-skewed browser
          // does not.
          'source': capture.source.name,
          'receivedAt': receivedAt,
          // Something from before the fault was resolved, arriving after. The
          // fault stays resolved, so its case is filed as closed with it: left
          // open, nothing would ever close it.
          if (ended && transition != ArmAlertTransition.opened) ...{
            'status': 'resolved',
            'statusUpdatedAt': receivedAt,
            'statusUpdatedBy': 'citadel_arm_ingest',
            'statusSource': 'citadel_arm_ingest',
            armClosedWithIssueField: true,
            armExpiryField: receivedAt.toUtc().add(armClosedCaseRetention),
          },
        };

        await documents.commit(
          firestore_api.CommitRequest(
            transaction: transaction,
            writes: <firestore_api.Write>[
              firestore_api.Write(
                update: firestore_api.Document(
                  name: caseName,
                  fields: encodeArmFields(caseDocument),
                ),
                currentDocument: firestore_api.Precondition(exists: false),
              ),
              firestore_api.Write(
                update: firestore_api.Document(
                  name: issueName,
                  fields: encodeArmFields(issue),
                ),
                updateMask: firestore_api.DocumentMask(
                  fieldPaths: issue.keys.map(_fieldPath).toList(),
                ),
              ),
            ],
          ),
          database,
        );
        return ArmIngestOutcome(
          captureId: capture.captureId,
          caseId: caseId,
          issueId: issueId,
          duplicate: false,
          transition: transition,
        );
      } on firestore_api.DetailedApiRequestError catch (error) {
        // Two captures of one fault racing on its issue. Firestore aborts one;
        // it goes again from the read.
        if (error.status == 409 && attempt < maxAttempts) continue;
        throw _failure(error);
      }
    }
  }

  /// Whether a fault that is still marked open has nothing left behind it: its
  /// latest case was closed and has expired. What happens now is then a return
  /// and is announced, not one more of something already being looked at.
  ///
  /// A case expires no sooner than [armClosedCaseRetention] after it happened,
  /// so only a fault that has been quiet that long costs the extra read.
  Future<bool> _evidenceExpired({
    required ArmProjectTarget target,
    required String transaction,
    required Map<String, firestore_api.Value> existing,
    required DateTime occurredAt,
    required DateTime receivedAt,
  }) async {
    final DateTime? last = _storedTime(existing['lastSeenAt']);
    final String? caseId = existing['lastCaseId']?.stringValue;
    if (last == null ||
        caseId == null ||
        !occurredAt.isAfter(last) ||
        receivedAt.difference(last) < armClosedCaseRetention) {
      return false;
    }
    final read = await _firestoreApi.projects.databases.documents.batchGet(
      firestore_api.BatchGetDocumentsRequest(
        documents: <String>['${target.documentsRoot}/armCases/$caseId'],
        transaction: transaction,
      ),
      'projects/${target.customerProjectId}/databases/${target.databaseId}',
    );
    final firestore_api.Document? document = read
        .map((element) => element.found)
        .whereType<firestore_api.Document>()
        .firstOrNull;
    if (document == null) return true;
    // Past its time and not yet deleted, which takes up to a day.
    final DateTime? expiry = _storedTime(document.fields?[armExpiryField]);
    return expiry != null && !expiry.isAfter(receivedAt);
  }

  /// Keeps the issue's incident: one run of the fault, from its first capture
  /// until somebody resolves it.
  ///
  /// A capture of a resolved fault, of something that happened after it was
  /// resolved, opens a new incident and the issue with it. That is the one
  /// triage field the ingest writes: left as it was, a fault happening now
  /// would sit among the ones that are over.
  ArmAlertTransition _incident({
    required Map<String, dynamic> issue,
    required Map<String, firestore_api.Value> existing,
    required String caseId,
    required int count,
    required ArmIngestCapture capture,
    required String severity,
    required DateTime receivedAt,
    required bool ended,
    required bool evidenceExpired,
  }) {
    DateTime? time(String field) => _storedTime(existing[field]);

    final DateTime? window = time('windowStartedAt');
    final bool sameWindow =
        window != null && receivedAt.difference(window) < armRepeatWindow;
    issue['windowStartedAt'] = sameWindow ? window : receivedAt;
    issue['windowCount'] = sameWindow
        ? (int.tryParse(existing['windowCount']?.integerValue ?? '') ?? 0) + 1
        : 1;

    final DateTime? endedAt = time('statusUpdatedAt');
    final bool reopened =
        ended && (endedAt == null || capture.occurredAt.isAfter(endedAt));
    final bool returned = reopened || evidenceExpired;
    if (count == 0 || returned) {
      issue['incidentId'] = caseId;
      issue['incidentKind'] = returned ? 'returned' : 'new';
      issue['incidentStartedAt'] = receivedAt;
      if (reopened) {
        issue['status'] = 'open';
        issue['statusUpdatedAt'] = receivedAt;
        issue['statusUpdatedBy'] = 'citadel_arm_ingest';
        issue['statusSource'] = 'citadel_arm_ingest';
      }
      return ArmAlertTransition.opened;
    }
    const Set<String> serious = <String>{'serious', 'critical'};
    return serious.contains(severity) &&
            !serious.contains(existing['severity']?.stringValue)
        ? ArmAlertTransition.escalated
        : ArmAlertTransition.repeated;
  }

  @override
  Future<bool> openTicket({
    required ArmProjectTarget target,
    required ArmTicketRecord ticket,
  }) async {
    final String database =
        'projects/${target.customerProjectId}/databases/${target.databaseId}';
    try {
      await _firestoreApi.projects.databases.documents.commit(
        firestore_api.CommitRequest(
          writes: <firestore_api.Write>[
            firestore_api.Write(
              update: firestore_api.Document(
                name:
                    '${target.documentsRoot}/$manifoldTicketsCollectionId/${ticket.ticketId}',
                fields: encodeArmTicketDocumentFields(ticket),
              ),
              currentDocument: firestore_api.Precondition(exists: false),
            ),
          ],
        ),
        database,
      );
      return false;
    } on firestore_api.DetailedApiRequestError catch (error) {
      // ALREADY_EXISTS: this send was delivered before.
      if (error.status == 409) return true;
      throw _failure(error);
    }
  }

  ArmServiceException _failure(firestore_api.DetailedApiRequestError error) {
    // No database, or no grant on it: the client's setup is unfinished, which
    // is the operator's to fix and not the caller's. Same reading as the
    // evidence service's (F-024, `G4-64`).
    if (error.status == 404 || error.status == 403 || error.status == 401) {
      return const ArmServiceException(
        code: ArmServiceErrorCode.failedPrecondition,
        message:
            'ARM is not set up to receive evidence for this client yet. The '
            'operator finishes this in the Console: ARM → Set up ARM.',
      );
    }
    return const ArmServiceException(
      code: ArmServiceErrorCode.unavailable,
      message: 'The client\'s ARM database is unavailable. Retry later.',
      retryable: true,
    );
  }
}

DateTime? _storedTime(firestore_api.Value? value) => DateTime.tryParse(
  value?.timestampValue ?? value?.stringValue ?? '',
)?.toUtc();

/// A field name as an update-mask path. Plain identifiers go bare; anything
/// else is backquoted, as Firestore requires.
String _fieldPath(String name) =>
    RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(name) ? name : '`$name`';

/// Dart values as Firestore fields, the types the evidence service reads back:
/// `DateTime` as a timestamp, whole numbers as integers.
Map<String, firestore_api.Value> encodeArmFields(Map<String, dynamic> map) =>
    <String, firestore_api.Value>{
      for (final MapEntry<String, dynamic> entry in map.entries)
        entry.key: encodeArmValue(entry.value),
    };

firestore_api.Value encodeArmValue(Object? value) {
  if (value is firestore_api.Value) return value;
  if (value == null) return firestore_api.Value(nullValue: 'NULL_VALUE');
  if (value is bool) return firestore_api.Value(booleanValue: value);
  if (value is int) return firestore_api.Value(integerValue: '$value');
  if (value is double) return firestore_api.Value(doubleValue: value);
  if (value is DateTime) {
    return firestore_api.Value(timestampValue: value.toUtc().toIso8601String());
  }
  if (value is String) return firestore_api.Value(stringValue: value);
  if (value is Map) {
    return firestore_api.Value(
      mapValue: firestore_api.MapValue(
        fields: encodeArmFields(Map<String, dynamic>.from(value)),
      ),
    );
  }
  if (value is Iterable) {
    return firestore_api.Value(
      arrayValue: firestore_api.ArrayValue(
        values: value.map(encodeArmValue).toList(),
      ),
    );
  }
  return firestore_api.Value(stringValue: value.toString());
}
