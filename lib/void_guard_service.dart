import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';

/// BLOOMINOUS - Void Guard (employee cancellation anti-fraud, APP side)
///
/// The same four stages the website uses (assets/script/void_guard.js), so an
/// employee is treated identically on both:
///
///   Stage 1  NORMAL    fewer voids than the "Elevated Void Count"  -> nothing extra
///   Stage 2  MEDIUM    reaches the Elevated Void Count             -> flagged in Sales
///                                                                     Anomalies + admin notified
///   Stage 3  CRITICAL  reaches the Severe Void Count               -> flagged; from then on every
///                                                                     further cancel needs an
///                                                                     admin to approve it
///   Stage 4  REVIEW    critical on 3 different days in 30 days     -> a "Repeated Void Review" is
///                                                                     opened for the super admin,
///                                                                     who may pause the employee's
///                                                                     cancel permission (7 days)
///
/// The numbers come from the SAME settings the super admin already edits in
/// Sales Anomalies -> "Voids & Refunds":
///     voidWindowHours   (Void Review Window)
///     voidCountMedium   (Elevated Void Count)
///     voidCountCritical (Severe Void Count)
///
/// DATA CONTRACT (shared with the website - do not rename):
///   voidRefunds/{orderId}   one record per employee cancellation. The document id IS the order
///                           id, and the Firestore rules REQUIRE this record in the same write as
///                           an employee's cancellation, so the count cannot be dodged.
///   salesAnomalies          void_spike (medium / critical) and void_review entries
///   employees/{uid}.cancelPausedUntil   set by the super admin to pause cancelling
///   notifications           bell notifications for admins
///   voidApprovals/{orderId} Stage 3 REMOTE approval. The employee's cancel creates a request
///                           (status 'pending'); ANY admin approves or denies it from Sales
///                           Anomalies on their own phone / computer. Nobody types a password
///                           on the employee's device, and if no admin answers the order simply
///                           stays open until one does.
///       orderId, branchId, requestedByEmail/Uid/Name, reason, amount, customerName, platform,
///       status ('pending' | 'approved' | 'denied'), requestedAt, decidedByEmail/Uid/Name, decidedAt
class VoidGuardException implements Exception {
  final String message;
  VoidGuardException(this.message);
  @override
  String toString() => message;
}

class VoidGuardConfig {
  final int windowHours;
  final int medium;
  final int critical;
  const VoidGuardConfig({required this.windowHours, required this.medium, required this.critical});
}

/// What we learn BEFORE the cancel is done.
class VoidGuardPrecheck {
  final String email;
  final String uid;
  final String name;
  final String branchId;
  final VoidGuardConfig cfg;
  final int priorCount; // voids already made inside the window
  final DateTime? pausedUntil;

  const VoidGuardPrecheck({
    required this.email,
    required this.uid,
    required this.name,
    required this.branchId,
    required this.cfg,
    required this.priorCount,
    required this.pausedUntil,
  });

  bool get paused => pausedUntil != null && pausedUntil!.isAfter(DateTime.now());
  bool get needsApproval => priorCount >= cfg.critical;
}

/// What happened AFTER the cancel.
class VoidGuardOutcome {
  final String? level; // null | 'medium' | 'critical'
  final int count;
  final bool reviewOpened;
  const VoidGuardOutcome({required this.level, required this.count, required this.reviewOpened});
}

class _VoidEntry {
  final DateTime time;
  final String? uid;
  final String? branchId;
  final String? name;
  const _VoidEntry(this.time, this.uid, this.branchId, this.name);
}

class VoidGuardService {
  static final FirebaseFirestore _db = FirebaseFirestore.instance;

  // Stage 4 constants. (Stages 2 and 3 use the super admin's settings.)
  static const int reviewDays = 30; // look-back for stage 4
  static const int reviewCriticalDays = 3; // different days of critical voids that open a review
  static const int pauseDays = 7; // how long a super-admin pause lasts

  /// Everyone except admins is limited.
  static bool isEmployeeRole(String role) => role != 'admin' && role != 'super-admin';

  // ---------------------------------------------------------------------
  // small helpers
  // ---------------------------------------------------------------------

  /// Manila calendar day (the shop works in Asia/Manila, UTC+8, no daylight saving).
  static String _dayKey(DateTime t) {
    final m = t.toUtc().add(const Duration(hours: 8));
    return '${m.year}-${m.month.toString().padLeft(2, '0')}-${m.day.toString().padLeft(2, '0')}';
  }

  static int _positive(dynamic v, int fallback) {
    if (v is num && v.isFinite && v > 0) return v.toInt();
    return fallback;
  }

  /// The three numbers from Sales Anomalies settings (with safe fallbacks).
  static Future<VoidGuardConfig> getConfig() async {
    Map<String, dynamic> raw = {};
    try {
      final doc = await _db.collection('settings').doc('anomaly_config').get();
      raw = doc.data() ?? {};
    } catch (_) {
      raw = {};
    }
    return VoidGuardConfig(
      windowHours: _positive(raw['voidWindowHours'], 24),
      medium: _positive(raw['voidCountMedium'], 2),
      critical: _positive(raw['voidCountCritical'], 4),
    );
  }

  /// Every void this email has made.
  static Future<List<_VoidEntry>> _fetchVoids(String email) async {
    // ONE equality filter only (no orderBy / range), so no manual Firestore index is needed.
    final snap = await _db.collection('voidRefunds').where('initiatedByEmail', isEqualTo: email).get();
    final out = <_VoidEntry>[];
    for (final d in snap.docs) {
      final x = d.data();
      final ts = x['timestamp'];
      if (ts is Timestamp) {
        out.add(_VoidEntry(ts.toDate(), x['initiatedByUid']?.toString(), x['branchId']?.toString(), x['initiatedByName']?.toString()));
      }
    }
    return out;
  }

  static int _countInWindow(List<_VoidEntry> voids, int windowHours) {
    final since = DateTime.now().subtract(Duration(hours: windowHours));
    return voids.where((v) => !v.time.isBefore(since)).length;
  }

  /// The days (Manila dates) on which the employee reached the Severe Void Count inside a
  /// rolling window. Worked out from the void records themselves. [after] ignores anything
  /// before a decision the super admin already made.
  static Set<String> _criticalDays(List<_VoidEntry> voids, VoidGuardConfig cfg, DateTime? after) {
    final window = Duration(hours: cfg.windowHours);
    var since = DateTime.now().subtract(const Duration(days: reviewDays));
    if (after != null && after.isAfter(since)) since = after;
    final times = voids.map((v) => v.time).toList()..sort();
    final days = <String>{};
    for (var i = 0; i < times.length; i++) {
      if (times[i].isBefore(since)) continue;
      var count = 0;
      for (var j = 0; j <= i; j++) {
        if (!times[j].isBefore(times[i].subtract(window))) count++;
      }
      if (count >= cfg.critical) days.add(_dayKey(times[i]));
    }
    return days;
  }

  static Future<void> _notifyAdmins(String title, String message, String? branchId) async {
    try {
      await _db.collection('notifications').add({
        'title': title,
        'message': message,
        'type': 'warning',
        'branchId': branchId,
        'created_at': FieldValue.serverTimestamp(),
        'read': false,
      });
    } catch (e) {
      debugPrint('VoidGuard: notification failed: $e');
    }
  }

  // ---------------------------------------------------------------------
  // BEFORE the cancel: is the employee paused? is approval needed?
  // ---------------------------------------------------------------------

  static Future<VoidGuardPrecheck> precheck({required String branchId}) async {
    final user = FirebaseAuth.instance.currentUser;
    final email = (user?.email ?? '').toLowerCase();
    if (user == null || email.isEmpty) {
      throw VoidGuardException('Please sign in again before cancelling an order.');
    }
    final cfg = await getConfig();

    DateTime? pausedUntil;
    try {
      final emp = await _db.collection('employees').doc(user.uid).get();
      final p = emp.data()?['cancelPausedUntil'];
      if (p is Timestamp && p.toDate().isAfter(DateTime.now())) pausedUntil = p.toDate();
    } catch (_) {
      // The Firestore rules still enforce a pause.
    }

    final voids = await _fetchVoids(email);
    return VoidGuardPrecheck(
      email: email,
      uid: user.uid,
      name: (user.displayName != null && user.displayName!.trim().isNotEmpty) ? user.displayName! : email.split('@').first,
      branchId: branchId,
      cfg: cfg,
      priorCount: _countInWindow(voids, cfg.windowHours),
      pausedUntil: pausedUntil,
    );
  }

  // ---------------------------------------------------------------------
  // Stage 3: REMOTE APPROVAL (replaces typing an admin password)
  // ---------------------------------------------------------------------

  static DocumentReference<Map<String, dynamic>> approvalRef(String orderId) => _db.collection('voidApprovals').doc(orderId);

  /// Makes sure a request exists for this order and returns its current data.
  ///   - nothing yet        -> creates a pending request and notifies the admins
  ///   - pending / approved -> reuses it (so re-opening the cancel never spams the admins)
  ///   - denied             -> the employee may ask again: the same document goes back to pending
  static Future<Map<String, dynamic>> ensureRequest(
    VoidGuardPrecheck pre, {
    required String orderId,
    required String reason,
    required double amount,
    String? customerName,
  }) async {
    final ref = approvalRef(orderId);
    final snap = await ref.get();
    final old = snap.data();
    if (old != null && (old['status'] == 'pending' || old['status'] == 'approved')) return old;

    final data = <String, dynamic>{
      'orderId': orderId,
      'branchId': pre.branchId,
      'requestedByEmail': pre.email,
      'requestedByUid': pre.uid,
      'requestedByName': pre.name,
      'reason': reason,
      'amount': amount,
      'customerName': customerName,
      'platform': 'app',
      'status': 'pending',
      'requestedAt': FieldValue.serverTimestamp(),
    };
    await ref.set(data); // create (first time) or update (after a denial); the rules decide which is allowed

    final short = orderId.length > 6 ? orderId.substring(orderId.length - 6).toUpperCase() : orderId.toUpperCase();
    await _notifyAdmins(
      'Cancellation approval needed',
      '${pre.name} (${pre.email}) wants to cancel order #$short'
      '${customerName != null && customerName.isNotEmpty ? ' for $customerName' : ''} (₱${amount.toStringAsFixed(2)})'
      '${reason.isNotEmpty ? '. Reason: $reason' : ''}. Open Sales Anomalies to approve or deny.',
      pre.branchId,
    );
    return data;
  }

  // ---------------------------------------------------------------------
  // admin side: the pending list + Approve / Deny
  // ---------------------------------------------------------------------

  /// Live list of pending requests (newest first is applied by the caller).
  static Stream<QuerySnapshot<Map<String, dynamic>>> pendingApprovalsStream() {
    return _db.collection('voidApprovals').where('status', isEqualTo: 'pending').snapshots();
  }

  /// decision: 'approved' | 'denied'. Only an admin / super admin can do this (the rules check it).
  static Future<void> decideApproval(String orderId, String decision) async {
    final me = FirebaseAuth.instance.currentUser;
    final email = (me?.email ?? '').toLowerCase();
    if (me == null || email.isEmpty) throw VoidGuardException('Please sign in again.');
    final ref = approvalRef(orderId);
    final snap = await ref.get();
    final req = snap.data();
    if (req == null || req['status'] != 'pending') throw VoidGuardException('This request was already answered.');
    if ((req['requestedByEmail'] ?? '').toString().toLowerCase() == email) {
      throw VoidGuardException('You cannot approve your own cancellation.');
    }

    await ref.update({
      'status': decision,
      'decidedByEmail': email,
      'decidedByUid': me.uid,
      'decidedByName': (me.displayName != null && me.displayName!.trim().isNotEmpty) ? me.displayName : email.split('@').first,
      'decidedAt': FieldValue.serverTimestamp(),
    });
    try {
      final short = orderId.length > 6 ? orderId.substring(orderId.length - 6).toUpperCase() : orderId.toUpperCase();
      await _db.collection('admin_actions').add({
        'actorUid': me.uid,
        'actorEmail': email,
        'actorRole': 'admin',
        'action': decision == 'approved' ? 'void_cancel_approved' : 'void_cancel_denied',
        'targetEmail': req['requestedByEmail'],
        'details': '${decision == 'approved' ? 'Approved' : 'Denied'} cancellation of order #$short requested by ${req['requestedByEmail']}.',
        'timestamp': FieldValue.serverTimestamp(),
      });
    } catch (e) {
      debugPrint('VoidGuard: audit log failed: $e');
    }
  }

  // ---------------------------------------------------------------------
  // the void record (written in the SAME batch as the cancel)
  // ---------------------------------------------------------------------

  static DocumentReference<Map<String, dynamic>> voidRef(String orderId) => _db.collection('voidRefunds').doc(orderId);

  static Map<String, dynamic> voidRecord(
    VoidGuardPrecheck pre, {
    required String orderId,
    required String reason,
    required double amount,
    String? approvedByEmail,
  }) {
    return {
      'initiatedByEmail': pre.email,
      'initiatedByUid': pre.uid,
      'initiatedByName': pre.name,
      'orderId': orderId,
      'reason': reason,
      'amount': amount,
      'branchId': pre.branchId,
      'platform': 'app',
      'approvedByEmail': approvedByEmail,
      'timestamp': FieldValue.serverTimestamp(),
    };
  }

  // ---------------------------------------------------------------------
  // AFTER the cancel: stage 2 / 3 flags, notifications, stage 4 review
  // ---------------------------------------------------------------------

  static Future<VoidGuardOutcome> afterCancel(
    VoidGuardPrecheck pre, {
    required String orderId,
    required String reasonLabel,
    String? approvedByEmail,
  }) async {
    final n = pre.priorCount + 1; // this cancel is the n-th inside the window
    final cfg = pre.cfg;
    final String? level = n >= cfg.critical ? 'critical' : (n >= cfg.medium ? 'medium' : null);
    if (level == null) return VoidGuardOutcome(level: null, count: n, reviewOpened: false);

    final limit = level == 'critical' ? cfg.critical : cfg.medium;
    final detail = '$n voids/cancellations initiated by this account in the last ${cfg.windowHours}h '
        '(${level == 'critical' ? 'critical' : 'review'} limit: $limit).'
        '${approvedByEmail != null ? ' Approved by $approvedByEmail.' : ''}';

    try {
      await _db.collection('salesAnomalies').add({
        'type': 'void_spike',
        'severity': level,
        'detail': detail,
        'branchId': pre.branchId,
        'cashierEmail': pre.email,
        'cashierName': pre.name,
        'employeeUid': pre.uid,
        'orderId': orderId,
        'invoiceId': null,
        'justificationNote': reasonLabel,
        'overriddenBy': approvedByEmail,
        'status': approvedByEmail != null ? 'overridden' : 'logged',
        'voidCount': n,
        'timestamp': FieldValue.serverTimestamp(),
      });
    } catch (e) {
      debugPrint('VoidGuard: could not log the anomaly: $e');
    }

    // Tell the admins when the level is first reached, and whenever an approval was used.
    if (n == cfg.medium || n == cfg.critical || approvedByEmail != null) {
      await _notifyAdmins(
        level == 'critical' ? 'Critical void count: ${pre.name}' : 'Elevated void count: ${pre.name}',
        '${pre.name} (${pre.email}) has cancelled $n order(s) in ${cfg.windowHours}h.'
            '${level == 'critical' ? ' Further cancels now need admin approval.' : ''}',
        pre.branchId,
      );
    }

    var reviewOpened = false;
    if (level == 'critical') {
      try {
        final voids = await _fetchVoids(pre.email);
        reviewOpened = await _ensureReview(pre.email, pre.uid, pre.name, pre.branchId, voids, cfg);
      } catch (e) {
        debugPrint('VoidGuard: review check failed: $e');
      }
    }
    return VoidGuardOutcome(level: level, count: n, reviewOpened: reviewOpened);
  }

  /// Stage 4. Opens ONE "void_review" for the super admin when the employee reached the Severe
  /// Void Count on [reviewCriticalDays] different days in the last [reviewDays] days. After the
  /// super admin decides, only critical days AFTER that decision count again.
  static Future<bool> _ensureReview(
    String email,
    String? uid,
    String? name,
    String? branchId,
    List<_VoidEntry> voids,
    VoidGuardConfig cfg,
  ) async {
    final snap = await _db.collection('salesAnomalies').where('cashierEmail', isEqualTo: email).get();
    DateTime? lastDecision;
    var open = false;
    for (final d in snap.docs) {
      final x = d.data();
      if (x['type'] != 'void_review') continue;
      final status = x['status'];
      if (status == 'pending_review') open = true;
      final pausedUntil = x['pausedUntil'];
      if (status == 'paused' && pausedUntil is Timestamp && pausedUntil.toDate().isAfter(DateTime.now())) open = true;
      final decided = x['decidedAt'];
      if (decided is Timestamp && (lastDecision == null || decided.toDate().isAfter(lastDecision))) {
        lastDecision = decided.toDate();
      }
    }
    if (open) return false;

    final days = _criticalDays(voids, cfg, lastDecision);
    if (days.length < reviewCriticalDays) return false;

    final list = days.toList()..sort();
    final label = (name != null && name.isNotEmpty) ? name : email;
    await _db.collection('salesAnomalies').add({
      'type': 'void_review',
      'severity': 'critical',
      'detail': 'Repeated critical voids: the severe count (${cfg.critical} in ${cfg.windowHours}h) was reached on '
          '${days.length} different days in the last $reviewDays days (${list.join(', ')}). Super admin review needed.',
      'branchId': branchId,
      'cashierEmail': email,
      'cashierName': name,
      'employeeUid': uid,
      'criticalDays': list,
      'status': 'pending_review',
      'timestamp': FieldValue.serverTimestamp(),
    });
    await _notifyAdmins(
      'Repeated void review: $label',
      '$label reached the critical void count on ${days.length} different days in $reviewDays days. Open Sales Anomalies to review.',
      branchId,
    );
    return true;
  }

  /// Backstop for the admin side: when an admin opens Sales Anomalies, look at all voids of the
  /// last 30 days and open any review that is due. It reads the mandatory void records.
  static Future<void> sweep() async {
    final cfg = await getConfig();
    final since = Timestamp.fromDate(DateTime.now().subtract(const Duration(days: reviewDays)));
    final snap = await _db.collection('voidRefunds').where('timestamp', isGreaterThanOrEqualTo: since).get();
    final byEmail = <String, List<_VoidEntry>>{};
    for (final d in snap.docs) {
      final x = d.data();
      final email = (x['initiatedByEmail'] ?? '').toString().toLowerCase();
      final ts = x['timestamp'];
      if (email.isEmpty || ts is! Timestamp) continue;
      byEmail.putIfAbsent(email, () => []).add(_VoidEntry(ts.toDate(), x['initiatedByUid']?.toString(), x['branchId']?.toString(), x['initiatedByName']?.toString()));
    }
    for (final entry in byEmail.entries) {
      final first = entry.value.first;
      try {
        await _ensureReview(entry.key, first.uid, first.name, first.branchId, entry.value, cfg);
      } catch (e) {
        debugPrint('VoidGuard sweep failed for ${entry.key}: $e');
      }
    }
  }

  // ---------------------------------------------------------------------
  // super admin decisions on a void_review card
  // ---------------------------------------------------------------------

  /// decision: 'pause' | 'dismiss' | 'lift'. [anomaly] is the salesAnomalies map including 'id'.
  static Future<void> decide(Map<String, dynamic> anomaly, String decision) async {
    final me = FirebaseAuth.instance.currentUser;
    final ref = _db.collection('salesAnomalies').doc(anomaly['id'].toString());
    final decidedBy = me?.email;
    final employeeUid = anomaly['employeeUid']?.toString();
    final email = anomaly['cashierEmail']?.toString() ?? 'this employee';
    final base = {'decidedBy': decidedBy, 'decidedAt': FieldValue.serverTimestamp()};
    String action;
    String details;

    if (decision == 'pause') {
      if (employeeUid == null || employeeUid.isEmpty) {
        throw VoidGuardException('This review has no employee id, so the pause cannot be applied.');
      }
      final until = Timestamp.fromDate(DateTime.now().add(const Duration(days: pauseDays)));
      await _db.collection('employees').doc(employeeUid).update({
        'cancelPausedUntil': until,
        'cancelPauseReason': 'Repeated critical void counts',
        'cancelPausedBy': decidedBy,
      });
      await ref.update({'status': 'paused', 'pausedUntil': until, ...base});
      action = 'void_cancel_paused';
      details = 'Cancel permission paused for $pauseDays days for $email (repeated critical voids).';
    } else if (decision == 'lift') {
      if (employeeUid != null && employeeUid.isNotEmpty) {
        await _db.collection('employees').doc(employeeUid).update({
          'cancelPausedUntil': FieldValue.delete(),
          'cancelPauseReason': FieldValue.delete(),
          'cancelPausedBy': FieldValue.delete(),
        });
      }
      await ref.update({'status': 'lifted', ...base});
      action = 'void_cancel_pause_lifted';
      details = 'Cancel pause lifted for $email.';
    } else {
      await ref.update({'status': 'dismissed', ...base});
      action = 'void_review_dismissed';
      details = 'Repeated void review dismissed for $email.';
    }

    try {
      await _db.collection('admin_actions').add({
        'actorUid': me?.uid,
        'actorEmail': decidedBy,
        'actorRole': 'super-admin',
        'action': action,
        'targetUid': employeeUid,
        'targetEmail': anomaly['cashierEmail'],
        'details': details,
        'timestamp': FieldValue.serverTimestamp(),
      });
    } catch (e) {
      debugPrint('VoidGuard: audit log failed: $e');
    }
  }

  // ---------------------------------------------------------------------
  // dialogs
  // ---------------------------------------------------------------------

  /// Stage 3 dialog: sends the request, then WAITS (live) for an admin on their own device.
  /// Returns the approving admin's email, or null when it was denied or the employee chose
  /// "keep order". Keeping the order does NOT withdraw the request: it stays pending and the
  /// order stays open, so a later tap on Cancel picks the answer up.
  static Future<String?> showApprovalDialog(
    BuildContext context,
    VoidGuardPrecheck pre, {
    required String orderId,
    required String reason,
    required double amount,
    String? customerName,
  }) async {
    try {
      final req = await ensureRequest(pre, orderId: orderId, reason: reason, amount: amount, customerName: customerName);
      if (req['status'] == 'approved' && (req['decidedByEmail'] ?? '').toString().isNotEmpty) {
        return req['decidedByEmail'].toString();
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not send the approval request: $e'), backgroundColor: Colors.redAccent),
        );
      }
      return null;
    }
    if (!context.mounted) return null;
    return showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _ApprovalWaitDialog(pre: pre, orderId: orderId),
    );
  }

  /// Stage 4 dialog: cancelling is paused; the employee may send an explanation.
  static Future<void> showPausedDialog(BuildContext context, VoidGuardPrecheck pre) {
    final noteCtrl = TextEditingController();
    String? message;
    var ok = false;
    var sending = false;
    final until = pre.pausedUntil;

    return showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: const Text('Cancelling is paused for your account'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'The super admin paused order cancellation for your account'
                  '${until != null ? ' until ${until.month}/${until.day}/${until.year} ${until.hour.toString().padLeft(2, '0')}:${until.minute.toString().padLeft(2, '0')}' : ''}'
                  ' after repeated critical void counts. You can still take and prepare orders. '
                  'If you think this is a mistake, write your side below and it will be sent to the super admin.',
                  style: const TextStyle(fontSize: 12),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: noteCtrl,
                  maxLength: 500,
                  maxLines: 3,
                  decoration: const InputDecoration(labelText: 'Your explanation (optional)', border: OutlineInputBorder()),
                ),
                if (message != null)
                  Text(message!, style: TextStyle(color: ok ? Colors.green : Colors.redAccent, fontSize: 12, fontWeight: FontWeight.bold)),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('CLOSE')),
            ElevatedButton(
              onPressed: sending
                  ? null
                  : () async {
                      final text = noteCtrl.text.trim();
                      if (text.length < 5) {
                        setState(() {
                          ok = false;
                          message = 'Please write a few words first.';
                        });
                        return;
                      }
                      setState(() => sending = true);
                      await _notifyAdmins('Void review: explanation from ${pre.name}', '${pre.name} (${pre.email}): $text', pre.branchId);
                      setState(() {
                        ok = true;
                        message = 'Sent to the super admin.';
                      });
                    },
              child: const Text('SEND EXPLANATION'),
            ),
          ],
        ),
      ),
    );
  }
}

/// The waiting dialog: listens to voidApprovals/{orderId} and closes itself when an admin answers.
class _ApprovalWaitDialog extends StatefulWidget {
  final VoidGuardPrecheck pre;
  final String orderId;
  const _ApprovalWaitDialog({required this.pre, required this.orderId});

  @override
  State<_ApprovalWaitDialog> createState() => _ApprovalWaitDialogState();
}

class _ApprovalWaitDialogState extends State<_ApprovalWaitDialog> {
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _sub;
  String _status = 'pending';
  String? _decidedBy;
  String? _error;

  @override
  void initState() {
    super.initState();
    _sub = VoidGuardService.approvalRef(widget.orderId).snapshots().listen((snap) {
      final d = snap.data();
      if (d == null || !mounted) return;
      final status = (d['status'] ?? 'pending').toString();
      final by = d['decidedByEmail']?.toString();
      setState(() {
        _status = status;
        _decidedBy = by;
      });
      if (status == 'approved' && by != null && by.isNotEmpty) {
        _sub?.cancel();
        Future.delayed(const Duration(milliseconds: 600), () {
          if (mounted) Navigator.pop(context, by);
        });
      } else if (status == 'denied') {
        _sub?.cancel(); // keep the message up until the employee closes it
      }
    }, onError: (e) {
      if (mounted) setState(() => _error = e.toString());
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pre = widget.pre;
    String text;
    Color color;
    if (_error != null) {
      text = 'Could not follow the request: $_error';
      color = Colors.redAccent;
    } else if (_status == 'approved') {
      text = 'Approved by ${_decidedBy ?? 'an admin'}. Cancelling...';
      color = Colors.green;
    } else if (_status == 'denied') {
      text = 'An admin denied this cancellation${_decidedBy != null ? ' ($_decidedBy)' : ''}. The order stays open.';
      color = Colors.redAccent;
    } else {
      text = 'Pending... the order stays open until an admin decides.';
      color = Colors.orange.shade800;
    }
    final answered = _status == 'denied' || _error != null;

    return AlertDialog(
      title: const Text('Waiting for admin approval'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'You have already cancelled ${pre.priorCount} order(s) in the last ${pre.cfg.windowHours} hours '
            '(severe limit: ${pre.cfg.critical}). Your request was sent to the admins. '
            'This screen updates by itself as soon as an admin answers.',
            style: const TextStyle(fontSize: 12),
          ),
          const SizedBox(height: 14),
          Text(text, style: TextStyle(color: color, fontSize: 13, fontWeight: FontWeight.bold)),
          if (_status == 'pending' && _error == null)
            const Padding(padding: EdgeInsets.only(top: 12), child: LinearProgressIndicator()),
        ],
      ),
      actions: [
        if (_status != 'approved')
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(answered ? 'CLOSE' : 'KEEP ORDER & CHECK LATER'),
          ),
      ],
    );
  }
}
