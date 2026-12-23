/// Which faults somebody is told about, and which they are not told about
/// again. No I/O.
library;

import 'arm_service_models.dart';

/// One run of a fault, from first seen (or seen again after it was resolved)
/// until somebody resolves it. One incident is one alert.
///
/// Read from the issue in the client's own database, where the ingest keeps
/// it. The incident's id is the case that opened it.
final class ArmAlertIssue {
  const ArmAlertIssue({
    required this.issue,
    this.incidentId,
    this.returned = false,
    this.windowCount = 0,
    this.statusUpdatedBy,
    this.errorType,
  });

  final ArmIssueRecord issue;

  /// Null for a fault last opened before alerting existed. Nobody is told it
  /// is new, because it is not.
  final String? incidentId;

  /// The incident is a resolved fault coming back.
  final bool returned;

  /// Occurrences in the current hour-long window.
  final int windowCount;
  final String? statusUpdatedBy;
  final String? errorType;

  String get title {
    final String feature = issue.feature.isEmpty
        ? 'Unknown feature'
        : issue.feature;
    final String operation = issue.operation.isNotEmpty
        ? issue.operation
        : (issue.category.isEmpty ? 'event' : issue.category);
    return '$feature · $operation';
  }

  bool get ended =>
      issue.status == ArmIssueStatus.resolved ||
      issue.status == ArmIssueStatus.closed;

  bool get serious => const <String>{
    'serious',
    'critical',
    'high',
  }.contains(issue.severity.toLowerCase());
}

/// A project's own say over the operator's standing alerts.
final class ArmAlertProjectSettings {
  const ArmAlertProjectSettings({
    this.operatorAlerts = true,
    this.repeatCount = armDefaultRepeatCount,
    this.environments = const <String>['production'],
  });

  /// Whether the operator hears about this project without writing a policy.
  final bool operatorAlerts;

  /// How many times within an hour before a fault is called repeating.
  final int repeatCount;

  /// The environments the standing alerts cover. A capture that names none is
  /// covered: an app that never says is a live app until shown otherwise.
  final List<String> environments;

  Map<String, Object?> toJson() => <String, Object?>{
    'operatorAlerts': operatorAlerts,
    'repeatCount': repeatCount,
    'environments': environments,
  };

  factory ArmAlertProjectSettings.fromJson(Object? value) {
    if (value is! Map<String, Object?>) {
      throw const FormatException('Alert settings must be an object.');
    }
    if (value.keys.any(
      (String key) => !const <String>{
        'operatorAlerts',
        'repeatCount',
        'environments',
      }.contains(key),
    )) {
      throw const FormatException('Alert settings hold an unknown field.');
    }
    final Object on = value['operatorAlerts'] ?? true;
    final Object count = value['repeatCount'] ?? armDefaultRepeatCount;
    final Object environments =
        value['environments'] ?? const <Object?>['production'];
    if (on is! bool ||
        count is! int ||
        count < 2 ||
        count > 100000 ||
        environments is! List<Object?> ||
        environments.isEmpty ||
        environments.any(
          (Object? e) => !const <String>{
            'production',
            'staging',
            'test',
            'dev',
          }.contains(e),
        )) {
      throw const FormatException('Alert settings are invalid.');
    }
    return ArmAlertProjectSettings(
      operatorAlerts: on,
      repeatCount: count,
      environments: List<String>.unmodifiable(
        environments.cast<String>().toSet().toList()..sort(),
      ),
    );
  }
}

const int armDefaultRepeatCount = 20;

/// The window [ArmAlertIssue.windowCount] counts over.
const Duration armRepeatWindow = Duration(hours: 1);

/// Somebody to tell: an address, or a webhook read from its channel when the
/// message is sent (its URL is a credential, and is not copied around).
final class ArmAlertRecipient {
  const ArmAlertRecipient({
    required this.type,
    required this.target,
    this.channelId,
  });

  final ArmChannelType type;

  /// The address or number; for a webhook, its channel's id.
  final String target;

  /// Null for the operator's standing alerts.
  final String? channelId;

  String get key => '${type.name}:$target';

  Map<String, Object?> toJson() => <String, Object?>{
    'type': type.name,
    'target': target,
    if (channelId != null) 'channelId': channelId,
  };

  factory ArmAlertRecipient.fromJson(Map<String, Object?> json) =>
      ArmAlertRecipient(
        type: ArmChannelType.values.byName(json['type']! as String),
        target: json['target']! as String,
        channelId: json['channelId'] as String?,
      );
}

/// What has already been said about an incident.
final class ArmAlertState {
  const ArmAlertState({
    this.incidentId = '',
    this.sequence = 0,
    this.said = const <String>{},
    this.told = const <ArmAlertRecipient>[],
    this.outbox = const <String>[],
  });

  final String incidentId;

  /// Counts incidents, so that the same fault's second one is not mistaken
  /// for its first when a message is keyed.
  final int sequence;

  /// `opened`, `serious`, `repeating`, and `policy:<id>`.
  final Set<String> said;
  final List<ArmAlertRecipient> told;

  /// Deliveries recorded and perhaps not yet queued.
  final List<String> outbox;

  ArmAlertState copyWith({List<String>? outbox}) => ArmAlertState(
    incidentId: incidentId,
    sequence: sequence,
    said: said,
    told: told,
    outbox: outbox ?? this.outbox,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'incidentId': incidentId,
    'sequence': sequence,
    'said': said.toList(growable: false)..sort(),
    'told': told.map((ArmAlertRecipient r) => r.toJson()).toList(),
    'outbox': outbox,
  };

  factory ArmAlertState.fromJson(Map<String, Object?> json) => ArmAlertState(
    incidentId: json['incidentId'] as String? ?? '',
    sequence: json['sequence'] as int? ?? 0,
    said: <String>{...?(json['said'] as List<Object?>?)?.cast<String>()},
    told: <ArmAlertRecipient>[
      for (final Object? entry
          in json['told'] as List<Object?>? ?? const <Object?>[])
        ArmAlertRecipient.fromJson(entry! as Map<String, Object?>),
    ],
    outbox: <String>[...?(json['outbox'] as List<Object?>?)?.cast<String>()],
  );
}

/// What a message is about.
enum ArmAlertEvent {
  /// A fault nobody has seen before.
  opened('fault.new', 'New fault'),
  returned('fault.returned', 'Resolved fault is back'),
  serious('fault.serious', 'Fault is now serious'),
  repeating('fault.repeating', 'Fault is repeating'),
  matched('fault.matched', 'Fault matched a policy'),
  resolved('fault.resolved', 'Fault resolved'),
  test('channel.test', 'Test message');

  const ArmAlertEvent(this.wireName, this.label);
  final String wireName;
  final String label;
}

final class ArmAlertNotice {
  const ArmAlertNotice({
    required this.recipient,
    required this.event,
    this.policies = const <String>[],
  });

  final ArmAlertRecipient recipient;
  final ArmAlertEvent event;

  /// Display names of the policies that asked for it.
  final List<String> policies;
}

final class ArmAlertDecision {
  const ArmAlertDecision({
    this.state,
    this.notices = const <ArmAlertNotice>[],
    this.tags = const <String>{},
    this.event,
    this.resolves = false,
    this.fires = false,
  });

  /// The state to keep; null when there is nothing to record.
  final ArmAlertState? state;
  final List<ArmAlertNotice> notices;

  /// Tags the matching policies put on the fault.
  final Set<String> tags;

  /// What just happened, when something did.
  final ArmAlertEvent? event;

  /// The alert closes.
  final bool resolves;

  /// The alert fires, for the first time or again.
  final bool fires;
}

/// Decides what, if anything, to say now.
///
/// [alertResolvedAt] is when the alert was closed, if it is: by the fault
/// being resolved in ARM, or by a person on the Dashboard. A fault that is
/// still happening after the second is told again, as the alert store does
/// for every producer.
ArmAlertDecision decideArmAlert({
  required ArmAlertIssue subject,
  required ArmAlertState? state,
  required DateTime? alertResolvedAt,
  required ArmAlertingConfiguration configuration,
  required ArmAlertProjectSettings project,
  required List<String> operatorRecipients,
}) {
  final ArmIssueRecord issue = subject.issue;
  if (subject.ended) {
    if (state == null || alertResolvedAt != null) {
      return const ArmAlertDecision();
    }
    final String? by = subject.statusUpdatedBy?.toLowerCase();
    return ArmAlertDecision(
      state: state,
      resolves: true,
      event: ArmAlertEvent.resolved,
      notices: <ArmAlertNotice>[
        for (final ArmAlertRecipient recipient in state.told)
          // Not to the person who has just pressed Resolve.
          if (recipient.target.toLowerCase() != by)
            ArmAlertNotice(recipient: recipient, event: ArmAlertEvent.resolved),
      ],
    );
  }

  final String incident = subject.incidentId ?? '';
  final bool sameIncident = state != null && state.incidentId == incident;
  final bool stillHappening =
      alertResolvedAt != null && issue.lastSeenAt.isAfter(alertResolvedAt);
  if (sameIncident && alertResolvedAt != null && !stillHappening) {
    return const ArmAlertDecision();
  }
  final bool fresh = !sameIncident || stillHappening;
  final bool isReturn = (fresh && sameIncident) || subject.returned;
  final Set<String> said = <String>{if (!fresh) ...state.said};
  final int before = said.length;

  ArmAlertEvent? event;
  final Map<String, ArmAlertNotice> notices = <String, ArmAlertNotice>{};

  final bool covered =
      issue.environment == null ||
      project.environments.contains(
        issue.environment!.toLowerCase() == 'prod'
            ? 'production'
            : issue.environment!.toLowerCase(),
      );
  final bool opensNow =
      fresh && (subject.incidentId != null || (sameIncident && isReturn));
  final ArmAlertEvent opening = isReturn
      ? ArmAlertEvent.returned
      : ArmAlertEvent.opened;

  if (project.operatorAlerts && covered) {
    if (opensNow) {
      said.add('opened');
      event = opening;
    }
    if (subject.serious && said.add('serious')) {
      event ??= ArmAlertEvent.serious;
    }
    if (subject.windowCount >= project.repeatCount && said.add('repeating')) {
      event ??= ArmAlertEvent.repeating;
    }
    if (event != null) {
      for (final String email in operatorRecipients) {
        final ArmAlertRecipient recipient = ArmAlertRecipient(
          type: ArmChannelType.email,
          target: email,
        );
        notices[recipient.key] = ArmAlertNotice(
          recipient: recipient,
          event: event,
        );
      }
    }
  }

  final Set<String> tags = <String>{};
  final Map<String, ArmNotificationChannel> channels =
      <String, ArmNotificationChannel>{
        for (final ArmNotificationChannel channel in configuration.channels)
          if (channel.enabled) channel.channelId: channel,
      };
  for (final ArmPolicyRecord policy in configuration.policies) {
    if (!policy.enabled || !armPolicyMatches(policy, subject)) continue;
    if (!said.add('policy:${policy.policyId}')) continue;
    tags.addAll(policy.tags);
    final ArmAlertEvent reason = opensNow ? opening : ArmAlertEvent.matched;
    event ??= reason;
    for (final String channelId in policy.channelIds) {
      final ArmNotificationChannel? channel = channels[channelId];
      if (channel == null) continue;
      for (final ArmAlertRecipient recipient in armChannelRecipients(channel)) {
        // One message a person, however many reasons there are for it.
        final ArmAlertNotice? already = notices[recipient.key];
        notices[recipient.key] = ArmAlertNotice(
          recipient: already?.recipient ?? recipient,
          event: already?.event ?? reason,
          policies: <String>[...?already?.policies, policy.displayName],
        );
      }
    }
  }

  if (said.length == before && !fresh) return const ArmAlertDecision();
  if (said.isEmpty) return const ArmAlertDecision();
  final Map<String, ArmAlertRecipient> told = <String, ArmAlertRecipient>{
    if (!fresh)
      for (final ArmAlertRecipient recipient in state.told)
        recipient.key: recipient,
    for (final ArmAlertNotice notice in notices.values)
      notice.recipient.key: notice.recipient,
  };
  return ArmAlertDecision(
    fires: fresh,
    event: event,
    tags: tags,
    notices: notices.values.toList(growable: false),
    state: ArmAlertState(
      incidentId: incident,
      sequence: fresh ? (state?.sequence ?? 0) + 1 : state.sequence,
      said: said,
      told: told.values.toList(growable: false),
      outbox: state?.outbox ?? const <String>[],
    ),
  );
}

List<ArmAlertRecipient> armChannelRecipients(ArmNotificationChannel channel) =>
    <ArmAlertRecipient>[
      if (channel.type == ArmChannelType.webhook) ...<ArmAlertRecipient>[
        if (channel.recipients.isNotEmpty)
          ArmAlertRecipient(
            type: channel.type,
            target: channel.channelId,
            channelId: channel.channelId,
          ),
      ] else
        for (final String target in channel.recipients)
          ArmAlertRecipient(
            type: channel.type,
            target: target,
            channelId: channel.channelId,
          ),
    ];

/// Whether a fault meets a policy's rules, joined left to right.
bool armPolicyMatches(ArmPolicyRecord policy, ArmAlertIssue subject) {
  bool? result;
  for (final ArmPolicyRule rule in policy.rules) {
    final bool holds = _ruleHolds(rule, subject);
    result = switch ((result, rule.join)) {
      (null, _) => holds,
      (final bool so, ArmPolicyJoin.and) => so && holds,
      (final bool so, ArmPolicyJoin.or) => so || holds,
    };
  }
  return result ?? false;
}

bool _ruleHolds(ArmPolicyRule rule, ArmAlertIssue subject) {
  final ArmIssueRecord issue = subject.issue;
  final String wanted = rule.value.trim().toLowerCase();
  if (rule.field == ArmPolicyField.caseCount) {
    final num? number = num.tryParse(wanted);
    if (number == null) return false;
    return switch (rule.operator) {
      ArmPolicyOperator.atLeast => issue.caseCount >= number,
      ArmPolicyOperator.equals => issue.caseCount == number,
      ArmPolicyOperator.notEquals => issue.caseCount != number,
      _ => false,
    };
  }
  if (rule.field == ArmPolicyField.severity &&
      rule.operator == ArmPolicyOperator.atLeast) {
    final int floor = _severityRank(wanted);
    return floor >= 0 && _severityRank(issue.severity.toLowerCase()) >= floor;
  }
  final String actual = switch (rule.field) {
    ArmPolicyField.title => subject.title,
    ArmPolicyField.severity => issue.severity,
    ArmPolicyField.errorType => subject.errorType ?? '',
    ArmPolicyField.status => issue.status?.name ?? 'open',
    ArmPolicyField.releaseVersion => issue.appVersion ?? '',
    ArmPolicyField.caseCount => '',
  }.toLowerCase();
  return switch (rule.operator) {
    ArmPolicyOperator.contains => actual.contains(wanted),
    ArmPolicyOperator.notContains => !actual.contains(wanted),
    ArmPolicyOperator.equals => actual == wanted,
    ArmPolicyOperator.notEquals => actual != wanted,
    ArmPolicyOperator.startsWith => actual.startsWith(wanted),
    // Ordering text would call 1.10 older than 1.9.
    ArmPolicyOperator.atLeast => false,
  };
}

/// The capture scale (`info … critical`) and the operator's (`low … critical`)
/// on one line.
int _severityRank(String value) => switch (value) {
  'info' => 0,
  'low' => 1,
  'moderate' || 'medium' => 2,
  'serious' || 'high' => 3,
  'critical' => 4,
  _ => -1,
};
