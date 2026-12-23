/// How long ARM keeps what is over (A3, 23/12/26).
///
/// A record that is over carries [armExpiryField]; a Firestore TTL policy on
/// that field deletes it, normally within a day of the time in it. A record
/// that is not over carries no such field, and TTL never touches a document
/// without one. So "open cases never expire" is not a check a job makes: there
/// is nothing on an open case for the policy to act on.
///
/// Every writer that can reopen a record must therefore remove the field in
/// the same write. A release that does not know the field leaves it behind;
/// see the rollback order in `_dev/PRODUCTION_PUSH_AND_TEST.md` "A3".
library;

import 'arm_service_models.dart';

/// The field the TTL policies read. Conduit's records use the same name.
const String armExpiryField = 'expireAt';

/// On a case that was closed because its fault was, and not by itself.
/// Reopening the fault reopens these and no others.
const String armClosedWithIssueField = 'closedWithIssue';

/// A closed case is kept this long after it was closed (the operator's
/// decision, 23/12/26). Issues are never deleted.
const Duration armClosedCaseRetention = Duration(days: 90);

/// A resolved alert is kept this long after it was resolved. The Platform
/// API's `platformAlertRetention` is the same number; a test holds them equal.
const Duration armAlertRetention = Duration(days: 90);

/// A delivery record is kept this long after its last attempt.
const Duration armDeliveryRetention = Duration(days: 90);

/// The least a record that was already over is kept once the backfill has
/// stamped it, however long ago it ended.
const Duration armBackfillGrace = Duration(days: 30);

bool armCaseStatusIsClosed(ArmCaseStatus? status) =>
    status == ArmCaseStatus.resolved || status == ArmCaseStatus.closed;

bool armIssueStatusIsClosed(ArmIssueStatus? status) =>
    status == ArmIssueStatus.resolved || status == ArmIssueStatus.closed;

/// Why a case somebody followed a link to may not be there.
const String armExpiredCaseNote =
    'A closed case is deleted 90 days after it was closed.';
