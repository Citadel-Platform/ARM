import 'dart:convert';
import 'dart:io';

import 'package:citadel_arm_service/citadel_arm_service.dart';
import 'package:googleapis/cloudtasks/v2.dart' as tasks_api;
import 'package:googleapis/firestore/v1.dart' as firestore_api;
import 'package:googleapis/secretmanager/v1.dart' as secrets_api;
import 'package:googleapis_auth/auth_io.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;

/// Private ARM evidence runtime.
///
/// Cloud Run IAM is the first gate: only the Platform API runtime identity holds
/// `roles/run.invoker`. The service then re-verifies the caller's identity token
/// itself so an ingress misconfiguration cannot open the customer boundary.
Future<void> main() async {
  final audience = _required('CITADEL_ARM_SERVICE_AUDIENCE');
  final registryProjectId = _required('CITADEL_REGISTRY_PROJECT_ID');
  // A non-production environment keeps its registry in its own database in the
  // same project (05-07); production's is `(default)`. Without this, staging
  // read production's registry, which its identity is denied: every ARM read
  // answered 503.
  final registryDatabaseId = _registryDatabaseId();
  final allowedCallers = _requiredSet('CITADEL_ARM_ALLOWED_CALLERS');
  final maxScanDocuments =
      int.tryParse(Platform.environment['CITADEL_ARM_MAX_SCAN_DOCUMENTS'] ?? '') ??
      armDefaultMaxScanDocuments;

  final authClient = await clientViaApplicationDefaultCredentials(
    // Cloud Tasks and Secret Manager besides Firestore, for alerting. What the
    // account may do with them is its IAM's to say.
    scopes: <String>[firestore_api.FirestoreApi.cloudPlatformScope],
  );
  final firestoreApi = firestore_api.FirestoreApi(authClient);

  final router = FirestoreArmProjectRouter(
    firestoreApi: firestoreApi,
    registryProjectId: registryProjectId,
    registryDatabaseId: registryDatabaseId,
  );
  final registryDocumentsRoot =
      'projects/$registryProjectId/databases/$registryDatabaseId/documents';
  final alertSettings = createArmAlertSettingsReader(
    firestoreApi: firestoreApi,
    registryDocumentsRoot: registryDocumentsRoot,
  );
  final alertQueue = createCloudTasksArmAlertQueue(
    tasks_api.CloudTasksApi(authClient),
  );
  final secrets = secrets_api.SecretManagerApi(authClient);
  final outbound = http.Client();
  final alerting = ArmAlerting(
    firestoreApi: firestoreApi,
    router: router,
    registryDocumentsRoot: registryDocumentsRoot,
    settings: alertSettings,
    queue: alertQueue,
    sendEmail: createArmAlertEmailSender(
      client: outbound,
      readSecret: (String version) async => utf8.decode(
        base64Decode(
          (await secrets.projects.secrets.versions.access(
            version,
          )).payload!.data!,
        ),
      ),
    ),
    sendWebhook: createArmAlertWebhookSender(client: outbound),
  );

  final service = ArmPrivateService(
    channelSender: alerting.testChannel,
    alerts: ArmAlertSignal(settings: alertSettings, queue: alertQueue),
    keyUse: createFirestoreArmKeyUseReader(
      firestoreApi: firestoreApi,
      router: router,
    ),
    repository: FirestoreArmEvidenceRepository(
      firestoreApi: firestoreApi,
      router: router,
      // Alerting configuration lives in the registry project, never in a
      // client's own database: it decides who Citadel sends messages to.
      registryProjectId: registryProjectId,
      registryDatabaseId: registryDatabaseId,
      maxScanDocuments: maxScanDocuments,
    ),
  );

  final handler = const Pipeline()
      .addMiddleware(logRequests())
      .addHandler(
        createArmPrivateServiceHandler(
          service: service,
          alerting: alerting,
          authorizeAlertTask: createGoogleOidcAlertTaskAuthorizer(
            expectedAudience: audience,
            callerServiceAccount: () async =>
                (await alertSettings()).callerServiceAccount,
          ),
          authorizer: createGoogleOidcArmAuthorizer(
            expectedAudience: audience,
            allowedCallerEmails: allowedCallers,
          ),
        ),
      );

  final port = int.tryParse(Platform.environment['PORT'] ?? '') ?? 8080;
  final server = await shelf_io.serve(handler, InternetAddress.anyIPv4, port);
  stdout.writeln(
    'Citadel ARM evidence service listening on port ${server.port} '
    'for registry $registryProjectId/$registryDatabaseId.',
  );
}

String _required(String name) {
  final value = Platform.environment[name]?.trim();
  if (value == null || value.isEmpty) {
    stderr.writeln('$name is required.');
    exit(78);
  }
  return value;
}

Set<String> _requiredSet(String name) {
  final values = _required(name)
      .split(',')
      .map((value) => value.trim())
      .where((value) => value.isNotEmpty)
      .toSet();
  if (values.isEmpty) {
    stderr.writeln('$name must list at least one value.');
    exit(78);
  }
  return values;
}

String _registryDatabaseId() {
  final value = Platform.environment['CITADEL_REGISTRY_DATABASE_ID']?.trim() ?? '';
  return value.isEmpty ? '(default)' : value;
}
