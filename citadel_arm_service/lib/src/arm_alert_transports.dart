/// How an ARM alert leaves Citadel: Resend, or a signed webhook.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import 'arm_alert_settings.dart';

/// What one attempt came to. The names are the platform's delivery outcomes,
/// so the Console reads ARM's records and Conduit's the same way.
enum ArmAlertSendOutcome {
  delivered,

  /// Said no; the same request would be refused again.
  refused,

  /// Could not be tried or did not answer; worth trying again.
  failed,
}

typedef ArmAlertSendResult = ({ArmAlertSendOutcome outcome, String? detail});

const ArmAlertSendResult _delivered = (
  outcome: ArmAlertSendOutcome.delivered,
  detail: null,
);

ArmAlertSendResult _refused(String detail) =>
    (outcome: ArmAlertSendOutcome.refused, detail: detail);

ArmAlertSendResult _failed(String detail) =>
    (outcome: ArmAlertSendOutcome.failed, detail: detail);

typedef ArmAlertEmailSender =
    Future<ArmAlertSendResult> Function({
      required ArmAlertSettings settings,
      required String to,
      required String subject,
      required String text,
      required String deliveryId,
    });

typedef ArmAlertWebhookSender =
    Future<ArmAlertSendResult> Function({
      required Uri url,
      required String secret,
      required String event,
      required Map<String, Object?> body,
      required String deliveryId,
    });

/// Resend, the transport the Platform API already sends through, with the same
/// key and the same address. The delivery id is Resend's idempotency key, so an
/// attempt whose answer was lost is not a second email.
ArmAlertEmailSender createArmAlertEmailSender({
  required http.Client client,
  required Future<String> Function(String secretVersion) readSecret,
  void Function(String line)? log,
  DateTime Function()? clock,
  Duration timeout = const Duration(seconds: 10),
}) {
  final Map<String, String> keys = <String, String>{};
  return ({
    required ArmAlertSettings settings,
    required String to,
    required String subject,
    required String text,
    required String deliveryId,
  }) async {
    if (settings.emailTransport == ArmAlertEmailTransport.log) {
      (log ?? stdout.writeln)(
        jsonEncode(<String, Object?>{
          'citadelOutboundSink': <String, Object?>{
            'at': (clock ?? DateTime.now)().toUtc().toIso8601String(),
            'kind': 'email',
            'to': to,
            'subject': subject,
          },
        }),
      );
      return _delivered;
    }
    if (settings.emailFrom.isEmpty || settings.emailSecretVersion.isEmpty) {
      return _failed('no email transport is configured');
    }
    final http.Response response;
    try {
      final String key = keys[settings.emailSecretVersion] ??=
          (await readSecret(settings.emailSecretVersion)).trim();
      response = await client
          .post(
            Uri.parse('https://api.resend.com/emails'),
            headers: <String, String>{
              'authorization': 'Bearer $key',
              'content-type': 'application/json',
              'idempotency-key': 'arm-$deliveryId',
            },
            body: jsonEncode(<String, Object?>{
              'from': settings.emailFrom,
              'to': <String>[to],
              'subject': subject,
              'text': text,
            }),
          )
          .timeout(timeout);
    } on Object {
      return _failed('the email transport was unavailable');
    }
    final int status = response.statusCode;
    if (status >= 200 && status < 300) return _delivered;
    // A revoked key and a rate limit are the transport's state, not this
    // message's: both pass.
    if (status == 401 || status == 403 || status == 429 || status >= 500) {
      if (status == 401 || status == 403) {
        keys.remove(settings.emailSecretVersion);
      }
      return _failed('the email transport answered $status');
    }
    // Resend answers 409 while an earlier attempt with this key is in flight.
    if (status == 409) return _failed('an earlier attempt is still in flight');
    return _refused('the email transport refused the message ($status)');
  };
}

/// Signs as Citadel's inbound webhooks are signed (Part 27): the header is
/// `v1=` and the hex HMAC-SHA256 of `<timestamp>.<raw body>`.
Map<String, String> armWebhookHeaders({
  required String secret,
  required String body,
  required DateTime at,
  required String event,
  required String deliveryId,
}) {
  final String timestamp = '${at.millisecondsSinceEpoch ~/ 1000}';
  final String signature = Hmac(
    sha256,
    utf8.encode(secret),
  ).convert(utf8.encode('$timestamp.$body')).toString();
  return <String, String>{
    'content-type': 'application/json',
    'user-agent': 'Citadel-ARM/1.0',
    'x-citadel-webhook-timestamp': timestamp,
    'x-citadel-webhook-signature': 'v1=$signature',
    'x-citadel-event': event,
    'x-citadel-delivery': deliveryId,
  };
}

ArmAlertWebhookSender createArmAlertWebhookSender({
  required http.Client client,
  Future<List<InternetAddress>> Function(String host)? lookup,
  DateTime Function()? clock,
  Duration timeout = const Duration(seconds: 10),
}) =>
    ({
      required Uri url,
      required String secret,
      required String event,
      required Map<String, Object?> body,
      required String deliveryId,
    }) async {
      if (url.scheme != 'https' || url.host.isEmpty) {
        return _refused('a webhook must be an https URL');
      }
      final List<InternetAddress> addresses;
      try {
        final InternetAddress? literal = InternetAddress.tryParse(url.host);
        addresses = literal != null
            ? <InternetAddress>[literal]
            : await (lookup ?? InternetAddress.lookup)(
                url.host,
              ).timeout(timeout);
      } on Object {
        return _failed('the webhook host could not be found');
      }
      // This service sits beside Google's metadata server and can read every
      // client's evidence; a URL somebody typed must not point it inwards.
      if (addresses.isEmpty || addresses.any(armIsInternalAddress)) {
        return _refused('the webhook host is not a public address');
      }
      final String raw = jsonEncode(body);
      final http.Request request = http.Request('POST', url)
        ..followRedirects = false
        ..headers.addAll(
          armWebhookHeaders(
            secret: secret,
            body: raw,
            at: (clock ?? DateTime.now)(),
            event: event,
            deliveryId: deliveryId,
          ),
        )
        ..bodyBytes = utf8.encode(raw);
      final int status;
      try {
        final http.StreamedResponse response = await client
            .send(request)
            .timeout(timeout);
        status = response.statusCode;
        unawaited(response.stream.drain<void>().catchError((Object _) {}));
      } on TimeoutException {
        return _failed('the webhook did not answer in time');
      } on Object {
        return _failed('the webhook could not be reached');
      }
      if (status >= 200 && status < 300) return _delivered;
      if (status == 408 || status == 425 || status == 429 || status >= 500) {
        return _failed('the webhook answered $status');
      }
      return _refused('the webhook answered $status');
    };

bool armIsInternalAddress(InternetAddress address) {
  if (address.isLoopback || address.isLinkLocal || address.isMulticast) {
    return true;
  }
  List<int> raw = address.rawAddress;
  if (raw.length == 16) {
    final bool mapped =
        raw.take(10).every((int b) => b == 0) &&
        raw[10] == 0xff &&
        raw[11] == 0xff;
    if (!mapped) {
      // Unspecified, and fc00::/7.
      return raw.every((int b) => b == 0) || (raw[0] & 0xfe) == 0xfc;
    }
    raw = raw.sublist(12);
  }
  return switch (raw) {
    [0 || 10 || 127, _, _, _] => true,
    [169, 254, _, _] => true,
    [172, final int b, _, _] when b >= 16 && b < 32 => true,
    [192, 168, _, _] => true,
    [100, final int b, _, _] when b >= 64 && b < 128 => true,
    [final int a, _, _, _] => a >= 224,
    _ => false,
  };
}
