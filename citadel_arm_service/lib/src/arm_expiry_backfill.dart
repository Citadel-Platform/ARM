/// Gives records that were over before expiry existed the field that expires
/// them, once, with a grace period. It deletes nothing: Firestore's TTL does.
///
/// Safe to run twice: a record that already carries an expiry keeps it, so a
/// second run finds nothing to do. It also repairs the one thing that could
/// lose something still open: an open record carrying an expiry, which only a
/// release that predates the field can leave behind, has it taken off.
library;

import 'dart:convert';

import 'package:googleapis/firestore/v1.dart' as firestore_api;

import 'arm_private_service.dart' show ArmServiceException;
import 'arm_project_router.dart';
import 'arm_retention.dart';

/// What was found in one collection of one project.
final class ArmExpiryCount {
  ArmExpiryCount(this.project, this.collection);

  final String project;
  final String collection;
  int read = 0;

  /// Still open, and left alone.
  int open = 0;

  /// Over, and already carrying an expiry.
  int alreadyStamped = 0;

  /// Over, and to be given one.
  int toStamp = 0;

  /// Open, and to have a stale expiry taken off.
  int toClear = 0;

  /// Untouched cases of a fault that is already resolved.
  int openUnderResolvedFault = 0;

  /// Cases naming a stored file. No release has stored one through Citadel;
  /// any found would outlive its case and needs a bucket rule.
  int withStoredFile = 0;
  int written = 0;

  /// Changed by somebody between the read and the write. Run again.
  int skippedAsChanged = 0;
  DateTime? earliest;

  /// When the oldest and the newest record to be stamped ended.
  DateTime? oldestEnded;
  DateTime? newestEnded;

  /// Why the project could not be read, when it could not.
  String? problem;

  @override
  String toString() => problem != null
      ? '$project  $collection  NOT READ: $problem'
      : <String>[
          '$project  $collection ',
          'read=$read',
          'open=$open',
          'already=$alreadyStamped',
          'stamp=$toStamp',
          'clear=$toClear',
          if (collection == 'armCases') ...<String>[
            'open-under-resolved-fault=$openUnderResolvedFault',
            'with-stored-file=$withStoredFile',
          ],
          'written=$written',
          if (skippedAsChanged > 0) 'changed-meanwhile=$skippedAsChanged',
          if (earliest != null)
            'earliest-deletion=${earliest!.toIso8601String()}',
          if (oldestEnded != null)
            'ended=${oldestEnded!.toIso8601String()}'
                '..${newestEnded!.toIso8601String()}',
        ].join(' ');
}

/// A record that is over: when it ended, if it says, and when it is to go.
typedef _Over = ({DateTime? ended, DateTime due});

final class ArmExpiryBackfill {
  ArmExpiryBackfill({
    required firestore_api.FirestoreApi firestoreApi,
    required ArmProjectRouter router,
    required String registryDocumentsRoot,
    this.grace = armBackfillGrace,
    this.pageSize = 300,
    DateTime Function()? clock,
  }) : _api = firestoreApi,
       _router = router,
       _registry = registryDocumentsRoot,
       _clock = clock ?? (() => DateTime.now().toUtc()) {
    if (grace < const Duration(days: 7)) {
      throw ArgumentError('The grace period is at least 7 days.');
    }
  }

  final firestore_api.FirestoreApi _api;
  final ArmProjectRouter _router;
  final String _registry;
  final Duration grace;
  final int pageSize;
  final DateTime Function() _clock;

  /// Counts, and writes only when [apply] is set.
  ///
  /// [closeWithIssue] also closes the untouched cases of faults that were
  /// resolved before a resolved fault closed its cases. It changes what the
  /// Console shows, so it is asked for by itself.
  Future<List<ArmExpiryCount>> run({
    bool apply = false,
    bool closeWithIssue = false,
    Set<String>? projects,
  }) async {
    final List<ArmExpiryCount> counts = <ArmExpiryCount>[];
    bool wanted(String id) => projects == null || projects.contains(id);
    for (final String project in await _ids(_registry, 'platform_projects')) {
      if (wanted(project)) {
        counts.add(await _cases(project, apply, closeWithIssue));
      }
    }
    for (final String project in await _ids(_registry, 'platform_alerts')) {
      if (!wanted(project)) continue;
      final String root = '$_registry/platform_alerts/$project';
      counts
        ..add(
          await _collection(
            ArmExpiryCount(project, 'entries'),
            root,
            const <String>['status', 'lastSeenAt', 'payload', armExpiryField],
            apply,
            (Map<String, firestore_api.Value> fields, _) =>
                fields['status']?.stringValue == 'resolved'
                ? _ended(_resolvedAt(fields), armAlertRetention)
                : null,
          ),
        )
        ..add(
          await _collection(
            ArmExpiryCount(project, 'deliveries'),
            root,
            const <String>['attemptedAt', armExpiryField],
            apply,
            (Map<String, firestore_api.Value> fields, _) =>
                _ended(_time(fields['attemptedAt']), armDeliveryRetention),
          ),
        );
    }
    return counts;
  }

  Future<ArmExpiryCount> _cases(
    String project,
    bool apply,
    bool closeWithIssue,
  ) async {
    final ArmExpiryCount count = ArmExpiryCount(project, 'armCases');
    try {
      final ArmProjectTarget target = await _router.resolve(project);
      final Map<String, DateTime?> resolved = <String, DateTime?>{};
      await for (final firestore_api.Document issue in _documents(
        target.documentsRoot,
        'armIssues',
        const <String>['status', 'statusUpdatedAt'],
      )) {
        if (_closed(issue.fields?['status'])) {
          resolved[_id(issue)] = _time(issue.fields?['statusUpdatedAt']);
        }
      }
      return await _collection(
        count,
        target.documentsRoot,
        const <String>[
          'status',
          'statusUpdatedAt',
          'createdAt',
          'issueId',
          'screenshot.path',
          armExpiryField,
        ],
        apply,
        (
          Map<String, firestore_api.Value> fields,
          Map<String, firestore_api.Value> also,
        ) {
          if (fields['screenshot'] != null) count.withStoredFile += 1;
          if (_closed(fields['status'])) {
            return _ended(
              _time(fields['statusUpdatedAt']) ?? _time(fields['createdAt']),
              armClosedCaseRetention,
            );
          }
          final String status =
              fields['status']?.stringValue?.toLowerCase() ?? 'new';
          final String? issueId = fields['issueId']?.stringValue;
          if (status != 'new' || !resolved.containsKey(issueId)) return null;
          count.openUnderResolvedFault += 1;
          if (!closeWithIssue) return null;
          final DateTime now = _clock();
          also.addAll(<String, firestore_api.Value>{
            'status': firestore_api.Value(stringValue: 'resolved'),
            'statusUpdatedAt': _value(resolved[issueId] ?? now),
            'statusUpdatedBy': firestore_api.Value(
              stringValue: 'expiry-backfill',
            ),
            'statusSource': firestore_api.Value(stringValue: 'expiry-backfill'),
            armClosedWithIssueField: firestore_api.Value(booleanValue: true),
          });
          return _ended(resolved[issueId], armClosedCaseRetention);
        },
      );
    } on ArmServiceException catch (error) {
      return count..problem = error.message;
    } on firestore_api.DetailedApiRequestError catch (error) {
      return count..problem = 'Firestore answered ${error.status}';
    }
  }

  /// [expiry] answers when a record is to expire, or null while it is open.
  Future<ArmExpiryCount> _collection(
    ArmExpiryCount count,
    String parent,
    List<String> fields,
    bool apply,
    _Over? Function(
      Map<String, firestore_api.Value> fields,
      Map<String, firestore_api.Value> also,
    )
    expiry,
  ) async {
    final List<firestore_api.Write> writes = <firestore_api.Write>[];
    Future<void> flush() async {
      if (writes.isEmpty) return;
      // Each on its own, only if nobody has touched the record since it was
      // read: a case reopened in between must not be given an expiry.
      final firestore_api.BatchWriteResponse response = await _api
          .projects
          .databases
          .documents
          .batchWrite(
            firestore_api.BatchWriteRequest(writes: writes),
            parent.substring(0, parent.indexOf('/documents')),
          );
      for (final firestore_api.Status status
          in response.status ?? const <firestore_api.Status>[]) {
        if ((status.code ?? 0) == 0) {
          count.written += 1;
        } else {
          count.skippedAsChanged += 1;
        }
      }
      writes.clear();
    }

    await for (final firestore_api.Document document in _documents(
      parent,
      count.collection,
      fields,
    )) {
      count.read += 1;
      final Map<String, firestore_api.Value> held =
          document.fields ?? const <String, firestore_api.Value>{};
      final Map<String, firestore_api.Value> change =
          <String, firestore_api.Value>{};
      final _Over? over = expiry(held, change);
      final bool stamped = held[armExpiryField]?.timestampValue != null;
      if (over == null) {
        count.open += 1;
        if (!stamped) continue;
        count.toClear += 1;
      } else if (stamped && change.isEmpty) {
        count.alreadyStamped += 1;
        continue;
      } else {
        count.toStamp += 1;
        change[armExpiryField] = _value(over.due);
        if (count.earliest?.isAfter(over.due) ?? true) {
          count.earliest = over.due;
        }
        if (over.ended case final DateTime ended) {
          if (count.oldestEnded?.isAfter(ended) ?? true) {
            count.oldestEnded = ended;
          }
          if (count.newestEnded?.isBefore(ended) ?? true) {
            count.newestEnded = ended;
          }
        }
      }
      if (!apply) continue;
      writes.add(
        firestore_api.Write(
          update: firestore_api.Document(name: document.name, fields: change),
          updateMask: firestore_api.DocumentMask(
            fieldPaths: <String>{
              ...change.keys,
              armExpiryField,
            }.toList(growable: false),
          ),
          currentDocument: firestore_api.Precondition(
            updateTime: document.updateTime,
          ),
        ),
      );
      if (writes.length == pageSize) await flush();
    }
    await flush();
    return count;
  }

  /// The full period from when it ended, and never less than the grace period
  /// from now.
  _Over _ended(DateTime? at, Duration retention) {
    final DateTime now = _clock();
    final DateTime earliest = now.add(grace);
    final DateTime due = (at ?? now).add(retention);
    return (ended: at, due: due.isAfter(earliest) ? due : earliest);
  }

  Stream<firestore_api.Document> _documents(
    String parent,
    String collection,
    List<String> fields,
  ) async* {
    String? token;
    do {
      final firestore_api.ListDocumentsResponse page = await _api
          .projects
          .databases
          .documents
          .list(
            parent,
            collection,
            pageSize: pageSize,
            pageToken: token,
            mask_fieldPaths: fields,
          );
      yield* Stream<firestore_api.Document>.fromIterable(
        page.documents ?? const <firestore_api.Document>[],
      );
      token = page.nextPageToken;
    } while (token != null && token.isNotEmpty);
  }

  /// Ids in a collection, including those that only have records under them.
  Future<List<String>> _ids(String parent, String collection) async {
    final List<String> ids = <String>[];
    String? token;
    do {
      final firestore_api.ListDocumentsResponse page = await _api
          .projects
          .databases
          .documents
          .list(
            parent,
            collection,
            pageSize: pageSize,
            pageToken: token,
            showMissing: true,
            mask_fieldPaths: const <String>['projectId'],
          );
      ids.addAll((page.documents ?? const <firestore_api.Document>[]).map(_id));
      token = page.nextPageToken;
    } while (token != null && token.isNotEmpty);
    return ids..sort();
  }

  static String _id(firestore_api.Document document) =>
      document.name!.split('/').last;

  static bool _closed(firestore_api.Value? status) => const <String>{
    'resolved',
    'closed',
  }.contains(status?.stringValue?.trim().toLowerCase());

  static DateTime? _resolvedAt(Map<String, firestore_api.Value> fields) {
    try {
      final Object? payload = jsonDecode(fields['payload']?.stringValue ?? '');
      if (payload is Map<String, Object?>) {
        final DateTime? at = DateTime.tryParse('${payload['resolvedAt']}');
        if (at != null) return at.toUtc();
      }
    } on FormatException {
      // Falls back to when it was last seen.
    }
    return _time(fields['lastSeenAt']);
  }

  static DateTime? _time(firestore_api.Value? value) => DateTime.tryParse(
    value?.timestampValue ?? value?.stringValue ?? '',
  )?.toUtc();

  static firestore_api.Value _value(DateTime at) =>
      firestore_api.Value(timestampValue: at.toUtc().toIso8601String());
}
