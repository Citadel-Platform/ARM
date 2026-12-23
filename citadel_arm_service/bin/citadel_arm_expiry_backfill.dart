/// Prints what the expiry backfill would do; `--apply` does it.
///
///   GOOGLE_OAUTH_ACCESS_TOKEN=$(gcloud auth print-access-token …) \
///     dart run bin/citadel_arm_expiry_backfill.dart --registry citadel-platform
///
/// Options: --database (default)  --project ID (repeatable)  --grace-days 30
///          --close-with-issue  --apply
///
/// It never deletes. Records it stamps are deleted by Firestore's TTL once
/// their date passes, and that cannot be undone.
library;

import 'dart:io';

import 'package:citadel_arm_service/citadel_arm_service.dart';
import 'package:googleapis/firestore/v1.dart' as firestore_api;
import 'package:googleapis_auth/auth_io.dart';
import 'package:http/http.dart' as http;

Future<void> main(List<String> arguments) async {
  String? registry;
  String database = '(default)';
  int graceDays = armBackfillGrace.inDays;
  final Set<String> projects = <String>{};
  bool apply = false;
  bool closeWithIssue = false;
  Never usage(String why) {
    stderr.writeln(why);
    exit(64);
  }

  for (var i = 0; i < arguments.length; i += 1) {
    String next() => i + 1 < arguments.length
        ? arguments[i += 1]
        : usage('${arguments[i]} needs a value.');
    switch (arguments[i]) {
      case '--registry':
        registry = next();
      case '--database':
        database = next();
      case '--project':
        projects.add(next());
      case '--grace-days':
        graceDays = int.tryParse(next()) ?? usage('--grace-days is a number.');
      case '--close-with-issue':
        closeWithIssue = true;
      case '--apply':
        apply = true;
      default:
        usage('Unknown option ${arguments[i]}.');
    }
  }
  if (registry == null) usage('--registry is required.');
  if (graceDays < 7) usage('--grace-days is at least 7.');

  final String? emulator = Platform.environment['FIRESTORE_EMULATOR_HOST'];
  final String? token = emulator != null
      ? 'owner'
      : Platform.environment['GOOGLE_OAUTH_ACCESS_TOKEN'];
  final http.Client client = token == null
      ? await clientViaApplicationDefaultCredentials(
          scopes: <String>[firestore_api.FirestoreApi.datastoreScope],
        )
      : _BearerClient(token);
  final firestore_api.FirestoreApi api = emulator == null
      ? firestore_api.FirestoreApi(client)
      : firestore_api.FirestoreApi(client, rootUrl: 'http://$emulator/');
  try {
    final List<ArmExpiryCount> counts =
        await ArmExpiryBackfill(
          firestoreApi: api,
          router: FirestoreArmProjectRouter(
            firestoreApi: api,
            registryProjectId: registry,
            registryDatabaseId: database,
          ),
          registryDocumentsRoot:
              'projects/$registry/databases/$database/documents',
          grace: Duration(days: graceDays),
        ).run(
          apply: apply,
          closeWithIssue: closeWithIssue,
          projects: projects.isEmpty ? null : projects,
        );
    stdout.writeln(apply ? 'APPLIED' : 'DRY RUN: nothing was written');
    counts.forEach(stdout.writeln);
    if (counts.any((ArmExpiryCount c) => c.problem != null)) exitCode = 1;
  } finally {
    client.close();
  }
}

final class _BearerClient extends http.BaseClient {
  _BearerClient(this._token);

  final String _token;
  final http.Client _inner = http.Client();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    request.headers['authorization'] = 'Bearer $_token';
    return _inner.send(request);
  }

  @override
  void close() => _inner.close();
}
