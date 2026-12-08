import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:intl/intl.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'dart:math';

import 'inventory_data.dart';
import 'app_sidebar.dart';
import 'invoice_portal_page.dart';
import 'admin_audit_service.dart';
import 'proof_of_order_viewer.dart';
import 'proof_of_order_camera_page.dart';
import 'image_upload_service.dart';
import 'void_guard_service.dart';

class OrdersPage extends StatefulWidget {
  final String role;
  const OrdersPage({super.key, this.role = 'employee'});

  @override
  State<OrdersPage> createState() => _OrdersPageState();
}

class _OrdersPageState extends State<OrdersPage> {
  int _selectedTab = 0;
  final TextEditingController _filterController = TextEditingController();
  String _searchFilter = '';

  String? _selectedBranchId;
  String? _branchName = 'Loading...';

  @override
  void initState() {
    super.initState();
    _initializeBranch();
  }

  Future<void> _initializeBranch() async {
    final user = FirebaseAuth.instance.currentUser;
    final bool isSuperAdmin = widget.role == 'super-admin';

    if (isSuperAdmin) {
      if (mounted) {
        setState(() {
          _selectedBranchId = InventoryData.selectedBranchId;
          _branchName = _selectedBranchId == null ? 'All Branches (Super Admin)' : 'Loading...';
        });
      }
    } else {
      final userData = await InventoryData.getUserData(user?.uid ?? '');
      final bId = userData?['branchId'];
      InventoryData.selectedBranchId = bId;

      if (bId != null) {
        final bDetails = await InventoryData.getBranchDetails(bId);
        if (mounted) {
          setState(() {
            _selectedBranchId = bId;
            _branchName = bDetails?['name'] ?? 'Assigned Branch';
          });
        }
      } else {
        if (mounted) {
          setState(() {
            _branchName = 'No Branch Assigned';
          });
        }
      }
    }
  }

  // Mirrors web's isOnlineOrder(o): (o.type || 'WEB') !== 'POS'.
  bool _isOnlineOrder(Map<String, dynamic> o) {
    final type = (o['type'] ?? 'WEB').toString().toUpperCase();
    return type != 'POS';
  }

  // Statuses that mean "this order is finished". The web writes 'confirmed',
  // the app writes 'COMPLETED' — both must count as final on both sides.
  static const List<String> _finalStatuses = ['COMPLETED', 'CONFIRMED', 'DELIVERED', 'CANCELLED'];

  /// Reads the order fresh from Firestore (not the list on screen, which may
  /// be a second behind) and says whether somebody already finalised it —
  /// for example another employee, or the web page, a moment ago.
  Future<bool> _isAlreadyFinal(String orderId) async {
    try {
      final snap = await FirebaseFirestore.instance.collection('orders').doc(orderId).get();
      final data = snap.data();
      if (data == null) return false;
      final status = (data['status'] ?? '').toString().toUpperCase();
      return data['locked'] == true || _finalStatuses.contains(status);
    } catch (_) {
      // Can't check (offline?) — let the real write decide.
      return false;
    }
  }

  void _showAlreadyFinalMessage() {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('This order is already final and can no longer be changed.'),
        backgroundColor: Colors.orange,
      ),
    );
  }

  /// Turns a Firestore error into a sentence an employee can act on.
  String _friendlyError(Object e) {
    if (e is FirebaseException && e.code == 'permission-denied') {
      return 'You are not allowed to change this order (it may be final already, '
          'or it belongs to another branch).';
    }
    return '$e';
  }

  /// When Firestore says "permission denied", this reads the order and the
  /// signed-in user's profile and shows EXACTLY which rule condition does
  /// not match (role, branch, order type, status, lock) - instead of a
  /// vague message. Reading both documents is allowed for staff.
  Future<void> _showPermissionDiagnosis(String orderId, {required bool cancelling}) async {
    final user = FirebaseAuth.instance.currentUser;
    final problems = <String>[];
    final facts = <String>[];

    try {
      final orderSnap = await FirebaseFirestore.instance.collection('orders').doc(orderId).get();
      final userSnap = await FirebaseFirestore.instance.collection('users').doc(user?.uid ?? '-').get();
      // The branch may live on the employees profile instead of users.
      Map<String, dynamic> emp = <String, dynamic>{};
      try {
        final empSnap = await FirebaseFirestore.instance.collection('employees').doc(user?.uid ?? '-').get();
        emp = empSnap.data() ?? <String, dynamic>{};
      } catch (_) {}
      final o = orderSnap.data() ?? <String, dynamic>{};
      final u = userSnap.data() ?? <String, dynamic>{};

      final role = (u['role'] ?? '(missing)').toString();
      final usersBranch = (u['branchId'] ?? '').toString();
      final empBranch = (emp['branchId'] ?? '').toString();
      // Same order the Firestore rules use: users first, then employees.
      final myBranch = usersBranch.isNotEmpty ? usersBranch : (empBranch.isNotEmpty ? empBranch : '(missing)');
      final orderBranch = (o['branchId'] ?? '(missing)').toString();
      final type = (o['type'] ?? 'WEB').toString();
      final status = (o['status'] ?? '(missing)').toString();
      final locked = o['locked'] == true;
      final isAdminRole = role == 'admin' || role == 'super-admin';

      facts.addAll([
        'Your role: $role',
        'Your branch: $myBranch',
        '  - on users profile: ${usersBranch.isEmpty ? '(missing)' : usersBranch}',
        '  - on employees profile: ${empBranch.isEmpty ? '(missing)' : empBranch}',
        'Order branch: $orderBranch',
        'Order type: $type',
        'Order status: $status',
        'Order locked: $locked',
      ]);

      if (!isAdminRole && role != 'employee' && role != 'staff') {
        problems.add('Your role is "$role". It must be exactly "employee" or "staff" in your users document.');
      }
      if (!isAdminRole && myBranch != orderBranch) {
        problems.add('Your branch ("$myBranch") is not the same as the order\'s branch ("$orderBranch").');
      }
      if (locked) problems.add('The order is locked (already final).');
      final st = status.toLowerCase();
      if (['cancelled', 'completed', 'confirmed', 'delivered'].contains(st)) {
        problems.add('The order is already "$status".');
      }
      if (!isAdminRole && cancelling && _isOnlineOrder(o)) {
        problems.add('Only an admin can cancel an online order. Employees can cancel walk-in orders only.');
      }
    } catch (e) {
      problems.add('Could not read the order or your profile to check: $e');
    }

    if (problems.isEmpty) {
      problems.add('Everything above matches the rules, so the rules published in Firebase '
          'are probably still the OLD version. Publish the latest firestore.rules '
          '(Firebase console > Firestore > Rules > Publish), wait a minute, then try again.');
    }

    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(cancelling ? 'Could not cancel this order' : 'Could not update this order'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('Why:', style: TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 4),
              for (final p in problems) Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Text('• $p', style: const TextStyle(color: Colors.redAccent, fontSize: 13)),
              ),
              const SizedBox(height: 10),
              const Text('Details:', style: TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 4),
              SelectableText(facts.join('\n'), style: const TextStyle(fontSize: 12)),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('OK')),
        ],
      ),
    );
  }

  Future<void> _updateOrderStatus(String orderId, String newStatus, {bool lock = false, Map<String, dynamic>? extra}) async {
    // Same "touch move" check as confirm/cancel: don't edit a finished order.
    if (await _isAlreadyFinal(orderId)) {
      _showAlreadyFinalMessage();
      return;
    }
    try {
      await FirebaseFirestore.instance.collection('orders').doc(orderId).set({
        'status': newStatus,
        'updatedAt': FieldValue.serverTimestamp(),
        // lock = true freezes the order ("touch move"). The web page and the
        // Firestore rules both look at this flag.
        if (lock) 'locked': true,
        // Extra fields saved in the same write (e.g. the proof-of-order photo).
        if (extra != null) ...extra,
      }, SetOptions(merge: true));

      // General accountability logging: every routine status change
      // (confirms, online status updates, cancellations) leaves a record,
      // so nothing is invisible to a review.
      await AdminAuditService.logAction(
        action: 'order_status_change',
        targetUid: orderId,
        targetEmail: null,
        details: 'Order status changed to "$newStatus".',
      );

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Order status updated to "$newStatus"'),
            backgroundColor: Colors.green,
            duration: const Duration(seconds: 2),
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      if (e is FirebaseException && e.code == 'permission-denied') {
        await _showPermissionDiagnosis(orderId, cancelling: false);
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to update status: ${_friendlyError(e)}')),
        );
      }
    }
  }

  /// Walk-in CONFIRM button (Prepared -> Confirmed).
  ///
  /// The proof-of-order photo is taken HERE, right before confirming, so the employee checks the
  /// finished order first (it used to be taken at the POS scanner). Steps:
  ///   1. Re-check nobody else finalised the order.
  ///   2. If the order has no proof photo yet, open the camera (the photo has the date/time burned in).
  ///      No photo = no confirmation.
  ///   3. Ask once ("this is final").
  ///   4. Upload the photo, then save status COMPLETED + locked + the proof fields in ONE write.
  Future<void> _handleConfirmWalkIn(String orderId) async {
    if (await _isAlreadyFinal(orderId)) {
      _showAlreadyFinalMessage();
      return;
    }

    // Read the order: does it already carry a proof photo, and which branch is it from?
    Map<String, dynamic> order = {};
    try {
      final snap = await FirebaseFirestore.instance.collection('orders').doc(orderId).get();
      order = snap.data() ?? {};
    } catch (_) {
      // Offline? Treat as "no photo yet" - the camera step below is the safe default.
    }
    final bool alreadyHasProof = proofOfOrderUrl(order) != null;
    final String staffLabel = FirebaseAuth.instance.currentUser?.email ?? 'Staff';

    ProofOfOrderPhoto? proof;
    if (!alreadyHasProof) {
      if (!mounted) return;
      proof = await Navigator.push<ProofOfOrderPhoto>(
        context,
        MaterialPageRoute(
          fullscreenDialog: true,
          builder: (_) => ProofOfOrderCameraPage(orderId: orderId, staffLabel: staffLabel),
        ),
      );
      if (proof == null) {
        _showSnack('Order not confirmed - a proof-of-order photo is required.', color: Colors.orange);
        return;
      }
    }

    final confirmed = await _showSimpleConfirm(
      title: 'Confirm this order?',
      message: alreadyHasProof
          ? 'Once confirmed, this order is final and cannot be changed again.'
          : 'Proof photo taken. Once confirmed, this order is final and cannot be changed again.',
      keepLabel: 'NOT YET',
      okLabel: 'CONFIRM ORDER',
      okColor: Colors.green,
    );
    if (!confirmed) return; // the photo is simply discarded - nothing was uploaded yet

    final Map<String, dynamic> extra = {};
    if (proof != null) {
      setState(() => _busyOrderIds.add(orderId));
      try {
        final branchId = (order['branchId'] ?? InventoryData.selectedBranchId ?? 'main_branch').toString();
        // Firebase Storage first, Cloudinary as the fallback (same service the POS used before).
        final result = await ImageUploadService.uploadBytes(
          bytes: proof.bytes,
          storagePath: 'pos_proof/$branchId/$orderId.jpg',
          cloudinaryFolder: 'bloom/pos_proof/$branchId',
        );
        extra['proofPhotoUrl'] = result.url;
        if (result.firebasePath != null) extra['proofPhotoPath'] = result.firebasePath;
        extra['proofProvider'] = result.isCloudinary ? 'cloudinary' : 'firebase_storage';
        extra['proofCapturedAt'] = Timestamp.fromDate(proof.capturedAt);
        extra['proofUploadedAt'] = FieldValue.serverTimestamp();
        extra['proofCapturedBy'] = staffLabel;
      } catch (e) {
        if (mounted) setState(() => _busyOrderIds.remove(orderId));
        _showSnack('Could not upload the proof photo. The order was NOT confirmed. Please try again.',
            color: Colors.redAccent);
        return;
      }
      if (mounted) setState(() => _busyOrderIds.remove(orderId));
    }

    await _updateOrderStatus(orderId, 'COMPLETED', lock: true, extra: extra);
  }

  // ---------------------------------------------------------------------------
  // STATUS STEPS (same flow and same wording as order_management.php on the web)
  // ---------------------------------------------------------------------------
  // The position in each list is the step number. The "next step" button only
  // ever moves an order ONE position forward, so a stage can never be skipped.
  //   Online  : Pending -> Processing -> Prepared -> In Transit -> Confirmed
  //             (Confirmed is set by the driver's proof of delivery, not here)
  //   Walk-in : Pending -> Processing -> Prepared -> Confirmed
  //             (+ an admin-only Cancel button any time before Confirmed)
  static const List<String> _onlineFlow = ['PENDING', 'PROCESSING', 'PREPARED', 'IN TRANSIT', 'CONFIRMED'];
  static const List<String> _walkInFlow = ['PENDING', 'PROCESSING', 'PREPARED', 'CONFIRMED'];

  static const Map<String, String> _statusLabels = {
    'PENDING': 'Pending',
    'PROCESSING': 'Processing',
    'PREPARED': 'Prepared',
    'IN TRANSIT': 'In Transit',
    'CONFIRMED': 'Confirmed',
  };

  // Pill colours - the same palette the website uses.
  static const Map<String, Color> _statusColors = {
    'PENDING': Color(0xFFF59E0B),
    'PROCESSING': Color(0xFF8B89F5),
    'PREPARED': Color(0xFF00C4C7),
    'IN TRANSIT': Color(0xFF4DA3FF),
    'CONFIRMED': Color(0xFF2ECC71),
  };

  // What the button SAYS for the stage it moves to (a verb, so staff know what a tap does).
  static const Map<String, String> _nextActionText = {
    'PROCESSING': 'Start Processing',
    'PREPARED': 'Mark Prepared',
    'IN TRANSIT': 'Send Out',
    'CONFIRMED': 'Confirm',
  };
  // The walk-in Confirm button opens the camera first, so it says so.
  static const String _walkInConfirmText = 'Take Proof & Confirm';
  static const Map<String, IconData> _nextActionIcon = {
    'PROCESSING': Icons.settings_outlined,
    'PREPARED': Icons.inventory_2_outlined,
    'IN TRANSIT': Icons.local_shipping_outlined,
    'CONFIRMED': Icons.check_circle_outline,
  };

  // Orders whose button was just tapped. While an id is in here its button is
  // disabled, so a double-tap cannot send the same step twice.
  final Set<String> _busyOrderIds = {};

  /// Turns whatever is stored (any casing, older names) into one of this
  /// channel's stages. Same job as normalizeStatus() on the website.
  String _normalizeStatus(dynamic raw, bool online) {
    final s = (raw ?? 'pending').toString().toUpperCase().trim().replaceAll('_', ' ');
    final flow = online ? _onlineFlow : _walkInFlow;
    if (flow.contains(s)) return s;
    if (s == 'COMPLETED' || s == 'DELIVERED') return 'CONFIRMED';
    if (online && (s == 'SHIPPED' || s == 'OUT FOR DELIVERY' || s == 'ON DELIVERY')) return 'IN TRANSIT';
    return 'PENDING'; // includes 'PAID' and any unknown value
  }

  /// The one stage after [status], or null when there is no button to show.
  String? _nextStatusFor(String status, bool online) {
    final flow = online ? _onlineFlow : _walkInFlow;
    final index = flow.indexOf(status);
    if (index == -1 || index == flow.length - 1) return null;
    final next = flow[index + 1];
    // An online order becomes Confirmed only when the driver uploads the
    // proof of delivery (Delivery Dashboard), never from this list.
    if (online && next == 'CONFIRMED') return null;
    return next;
  }

  void _showSnack(String message, {Color? color}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: color, duration: const Duration(seconds: 3)),
    );
  }

  /// A tap on a row's "next step" button. Moves the order exactly ONE stage forward.
  Future<void> _advanceOrder(String orderId, bool online, String from) async {
    final next = _nextStatusFor(from, online);
    if (next == null || _busyOrderIds.contains(orderId)) return;

    // A finished walk-in sale locks the order for good, so it asks first
    // (and saves as COMPLETED + locked, exactly as before).
    if (!online && next == 'CONFIRMED') {
      await _handleConfirmWalkIn(orderId);
      return;
    }

    setState(() => _busyOrderIds.add(orderId));
    try {
      // Read the order fresh: another phone or the website may have moved it already.
      try {
        final snap = await FirebaseFirestore.instance.collection('orders').doc(orderId).get();
        if (snap.exists) {
          final live = _normalizeStatus(snap.data()?['status'], online);
          if (live != from) {
            _showSnack('This order is already "${_statusLabels[live]}". The list has refreshed - please check it again.',
                color: Colors.orange);
            return;
          }
        }
      } catch (_) {
        // Cannot check (offline?) - let the real write decide.
      }
      // Releasing an online order for delivery ("In Transit"): record WHO did
      // it so the rider can see the staff member before claiming, and clear any
      // old claim (a re-released order goes back to the pool).
      Map<String, dynamic>? releaseExtra;
      if (online && next == 'IN TRANSIT') {
        final u = FirebaseAuth.instance.currentUser;
        // The staff member's real NAME (never the e-mail address).
        String name = '';
        String role = '';
        try {
          // Read the SAME place the web "My Profile" page saves the name:
          // users/{uid}.firstName / middleName / lastName. (getUserData merges the
          // employees profile on top, and that can overwrite the name with blanks.)
          // The NAME follows the `employees` profile (same as the web My Profile page);
          // `users` is the backup, and supplies the role.
          final db = FirebaseFirestore.instance;
          final userDoc = await db.collection('users').doc(u?.uid ?? '_').get();
          final empDoc = await db.collection('employees').doc(u?.uid ?? '_').get();
          final uData = userDoc.data();
          final eData = empDoc.data();
          // Name fields come from employees when filled in, otherwise from users.
          final ud = <String, dynamic>{
            ...?uData,
            for (final k in ['firstName', 'middleName', 'lastName', 'fullName', 'name', 'displayName'])
              if ((eData?[k] ?? '').toString().trim().isNotEmpty) k: eData![k],
          };
          String t(String k) => (ud[k] ?? '').toString().trim();
          final parts = [t('firstName'), t('middleName'), t('lastName')]
              .where((e) => e.isNotEmpty)
              .toList();
          if (parts.isNotEmpty) {
            name = parts.join(' ');
          } else if (t('fullName').isNotEmpty) {
            name = t('fullName');
          } else if (t('name').isNotEmpty) {
            name = t('name');
          } else if (t('displayName').isNotEmpty) {
            name = t('displayName');
          } else if ((u?.displayName ?? '').trim().isNotEmpty) {
            name = u!.displayName!.trim();
          }
          role = t('role');
        } catch (_) {
          // fall through to the e-mail prefix below
        }
        if (name.isEmpty || name.contains('@')) {
          // Last resort: the part of the e-mail before the @ (still not the address).
          final raw = (name.isNotEmpty ? name : (u?.email ?? 'Staff'));
          name = raw.split('@').first;
        }
        releaseExtra = {
          'releasedByUid': u?.uid,
          'releasedByName': name,
          'releasedByRole': role,
          'releasedAt': FieldValue.serverTimestamp(),
          'claimedByUid': FieldValue.delete(),
          'claimedByName': FieldValue.delete(),
          'claimedAt': FieldValue.delete(),
        };
      }
      await _updateOrderStatus(orderId, next, extra: releaseExtra);
    } finally {
      if (mounted) setState(() => _busyOrderIds.remove(orderId));
    }
  }

  /// Why a walk-in order can be cancelled. The keys are saved on the order and in the
  /// Admin Activity Log; the web page (order_management.php) uses the exact same keys.
  static const Map<String, String> _cancelReasons = {
    'customer_changed_mind': 'Customer changed their mind',
    'wrong_order': 'Wrong item / order encoded by mistake',
    'duplicate': 'Duplicate order',
    'out_of_stock': 'Item unavailable / out of stock',
    'payment_issue': 'Customer could not pay',
    'other': 'Other',
  };

  /// Entry point for the walk-in "CANCEL" button and the "CANCEL ORDER"
  /// choice in the online status dropdown.
  ///
  ///   - WALK-IN orders: admins AND employees may cancel, but only after choosing a
  ///     reason (and a note, which is required when the reason is "Other"). The reason
  ///     is saved on the order and in the Admin Activity Log.
  ///   - ONLINE orders: admins only (the order may already be paid online).
  /// There is no daily limit and no override code any more.
  /// (The Firestore rules must allow the same thing, so a modified app cannot skip this check.)
  Future<void> _handleCancelOrder(
      String orderId,
      Map<String, dynamic> order,
      ) async {
    final bool isAdminRole = widget.role == 'admin' || widget.role == 'super-admin';
    final bool online = _isOnlineOrder(order);

    if (!isAdminRole && online) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Only an admin can cancel an online order.'),
            backgroundColor: Colors.orange,
          ),
        );
      }
      return;
    }

    // Don't cancel an order somebody else already finalised.
    if (await _isAlreadyFinal(orderId)) {
      _showAlreadyFinalMessage();
      return;
    }

    if (online) {
      final confirmed = await _showSimpleConfirm(
        title: 'Cancel this order?',
        message: 'Once cancelled, this order is final. This cannot be undone.',
        keepLabel: 'KEEP ORDER',
        okLabel: 'CANCEL ORDER',
        okColor: Colors.red,
      );
      if (confirmed) await _finalizeCancellation(orderId, isOnline: true);
      return;
    }

    // ---- EMPLOYEE VOID GUARD (admins are not limited) ----
    // Stage 4: a paused employee cannot cancel. Stage 3: after the severe void count an admin
    // must approve. Every employee cancel also writes a voidRefunds record (see void_guard_service.dart).
    VoidGuardPrecheck? guard;
    String? approvedBy;
    if (!isAdminRole) {
      try {
        guard = await VoidGuardService.precheck(branchId: _selectedBranchId ?? '');
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Could not check your cancellation limit: $e'), backgroundColor: Colors.orange),
          );
        }
        return;
      }
      final checked = guard;
      if (checked.paused) {
        if (mounted) await VoidGuardService.showPausedDialog(context, checked);
        return;
      }
    }

    // Walk-in: ask WHY first. null = the staff member changed their mind.
    final answer = await _askCancelReason('${_orderCustomerName(order)} · ₱${_orderAmount(order).toStringAsFixed(2)}\n'
        'Order #${_shortOrderId(orderId)}');
    if (answer == null) return;

    if (guard != null && guard.needsApproval) {
      if (!mounted) return;
      // Stage 3: ask the admins remotely (they approve from Sales Anomalies on their own device).
      // The order stays open while we wait; the dialog closes itself when an admin answers.
      final reasonKey = answer['reason'] ?? '';
      final noteText = (answer['note'] ?? '').trim();
      final reasonText = (_cancelReasons[reasonKey] ?? reasonKey) + (noteText.isNotEmpty ? ' - $noteText' : '');
      approvedBy = await VoidGuardService.showApprovalDialog(
        context,
        guard,
        orderId: orderId,
        reason: reasonText,
        amount: _orderAmount(order),
        customerName: _orderCustomerName(order),
      );
      if (approvedBy == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Not cancelled yet: waiting for an admin to approve. The order stays open - tap Cancel again later to check.'),
              backgroundColor: Colors.orange,
            ),
          );
        }
        return;
      }
    }

    await _finalizeCancellation(
      orderId,
      isOnline: false,
      order: order,
      reasonKey: answer['reason'],
      note: answer['note'],
      guard: guard,
      approvedBy: approvedBy,
    );
  }

  String _shortOrderId(String id) => (id.length > 6 ? id.substring(id.length - 6) : id).toUpperCase();

  String _orderCustomerName(Map<String, dynamic> order) {
    final name = (order['customer_name'] ?? order['customerName'] ?? '').toString().trim();
    return name.isEmpty ? 'Walk-in Customer' : name;
  }

  /// Same fallback chain the list uses: whichever total field the order has.
  double _orderAmount(Map<String, dynamic> order) {
    for (final key in ['totalAmount', 'total_amount', 'total_price']) {
      final v = order[key];
      if (v is num) return v.toDouble();
      if (v is String) {
        final parsed = double.tryParse(v);
        if (parsed != null) return parsed;
      }
    }
    return 0.0;
  }

  /// The "why are you cancelling?" dialog. Returns {'reason': key, 'note': text}
  /// or null when the staff member backs out.
  Future<Map<String, String>?> _askCancelReason(String summary) async {
    String? reason;
    String? error;
    final noteController = TextEditingController();

    return showDialog<Map<String, String>>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('Cancel walk-in order?'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(summary, style: const TextStyle(fontWeight: FontWeight.bold)),
                const SizedBox(height: 6),
                const Text(
                  'This voids the sale and locks it. The reason is saved and shown in the Admin Activity Log.',
                  style: TextStyle(fontSize: 12),
                ),
                const SizedBox(height: 14),
                DropdownButtonFormField<String>(
                  value: reason,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'Reason for cancellation',
                    border: OutlineInputBorder(),
                  ),
                  items: [
                    for (final e in _cancelReasons.entries)
                      DropdownMenuItem<String>(value: e.key, child: Text(e.value)),
                  ],
                  onChanged: (v) => setDialogState(() {
                    reason = v;
                    error = null;
                  }),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: noteController,
                  maxLength: 300,
                  maxLines: 3,
                  decoration: InputDecoration(
                    labelText: reason == 'other' ? 'Note (required)' : 'Note (optional)',
                    border: const OutlineInputBorder(),
                  ),
                ),
                if (error != null)
                  Text(
                    error!,
                    style: const TextStyle(color: Colors.redAccent, fontSize: 12, fontWeight: FontWeight.bold),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('KEEP ORDER'),
            ),
            ElevatedButton(
              onPressed: () {
                final note = noteController.text.trim();
                if (reason == null) {
                  setDialogState(() => error = 'Please choose a reason for the cancellation.');
                  return;
                }
                if (reason == 'other' && note.length < 3) {
                  setDialogState(() => error = 'Please write a short note explaining why.');
                  return;
                }
                Navigator.pop(dialogContext, {'reason': reason!, 'note': note});
              },
              style: ElevatedButton.styleFrom(backgroundColor: Colors.red, foregroundColor: Colors.white),
              child: const Text('CANCEL ORDER'),
            ),
          ],
        ),
      ),
    );
  }

  /// Returns true when the order was really cancelled, false when the
  /// database refused (the error message is shown here already).
  Future<bool> _finalizeCancellation(
    String orderId, {
    bool isOnline = false,
    Map<String, dynamic>? order,
    String? reasonKey,
    String? note,
    VoidGuardPrecheck? guard,
    String? approvedBy,
  }) async {
    try {
      final orderRef = FirebaseFirestore.instance.collection('orders').doc(orderId);
      final cancelData = <String, dynamic>{
        'status': 'CANCELLED',
        'updatedAt': FieldValue.serverTimestamp(),
        // cancelledAt is kept separate from updatedAt, which any later
        // edit would overwrite.
        'cancelledAt': FieldValue.serverTimestamp(),
        // Same fields the web page writes, so both sides agree the order is
        // finished and nobody can reopen it.
        'locked': true,
        // Walk-in (POS) payments are voided on the spot. An ONLINE order may
        // already be paid by GCash / Maya, so its payment status is left
        // alone for the refund process to handle.
        if (!isOnline) 'paymentStatus': 'Voided',
        // Who cancelled it (a customer's own cancellation never has this).
        'cancelledBy': FirebaseAuth.instance.currentUser?.email ?? 'Staff',
        // Why it was cancelled (walk-in only). Same field names as the web page.
        if (reasonKey != null) 'cancelReason': reasonKey,
        if (reasonKey != null) 'cancelNote': note ?? '',
        if (approvedBy != null) 'cancelApprovedBy': approvedBy,
      };

      if (guard != null) {
        // Employee: the cancellation and its void record are ONE write, so they succeed or
        // fail together (the Firestore rules require both).
        final batch = FirebaseFirestore.instance.batch();
        batch.set(orderRef, cancelData, SetOptions(merge: true));
        batch.set(
          VoidGuardService.voidRef(orderId),
          VoidGuardService.voidRecord(
            guard,
            orderId: orderId,
            reason: reasonKey ?? 'other',
            amount: order == null ? 0.0 : _orderAmount(order),
            approvedByEmail: approvedBy,
          ),
        );
        await batch.commit();
      } else {
        await orderRef.set(cancelData, SetOptions(merge: true));
      }

      // Stages 2-4: flag, notify admins, maybe open a super-admin review.
      // The cancellation already succeeded, so a failure here must not look like a failed cancel.
      if (guard != null) {
        try {
          final out = await VoidGuardService.afterCancel(
            guard,
            orderId: orderId,
            reasonLabel: _cancelReasons[reasonKey] ?? (reasonKey ?? ''),
            approvedByEmail: approvedBy,
          );
          if (out.level != null && mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text('Heads-up: this is cancellation #${out.count} in ${guard.cfg.windowHours}h. '
                    'It was flagged for admin review'
                    '${out.level == 'critical' ? ', and further cancels now need admin approval.' : '.'}'),
                backgroundColor: Colors.orange,
                duration: const Duration(seconds: 6),
              ),
            );
          }
        } catch (e) {
          debugPrint('Void guard follow-up failed: $e');
        }
      }

      // Same general order_status_change record as _updateOrderStatus.
      // The cancellation itself already succeeded above, so a failure to
      // write the audit record must not make it look like the cancel failed.
      try {
        if (reasonKey != null && order != null) {
          // Walk-in cancellation with a reason: one clear entry, same wording as the web page.
          final label = _cancelReasons[reasonKey] ?? reasonKey;
          final noteText = (note ?? '').trim();
          await AdminAuditService.logAction(
            action: 'walkin_order_cancelled',
            targetUid: orderId,
            targetEmail: null,
            details: 'Walk-in order #${_shortOrderId(orderId)} (${_orderCustomerName(order)}, '
                '₱${_orderAmount(order).toStringAsFixed(2)}) cancelled. Reason: $label.'
                '${noteText.isEmpty ? '' : ' Note: $noteText'}',
          );
        } else {
          await AdminAuditService.logAction(
            action: 'order_status_change',
            targetUid: orderId,
            targetEmail: null,
            details: 'Order status changed to "CANCELLED".',
          );
        }
      } catch (e) {
        debugPrint('Audit log write failed after cancel: $e');
      }
      return true;
    } catch (e) {
      if (mounted) {
        if (e is FirebaseException && e.code == 'permission-denied') {
          await _showPermissionDiagnosis(orderId, cancelling: true);
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Failed to cancel order: ${_friendlyError(e)}')),
          );
        }
      }
      return false;
    }
  }

  Future<bool> _showSimpleConfirm({
    required String title,
    required String message,
    String keepLabel = 'KEEP ORDER',
    String okLabel = 'CANCEL ORDER',
    Color okColor = Colors.red,
  }) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: Text(keepLabel)),
          ElevatedButton(
            onPressed: () => Navigator.pop(context, true),
            style: ElevatedButton.styleFrom(backgroundColor: okColor, foregroundColor: Colors.white),
            child: Text(okLabel),
          ),
        ],
      ),
    );
    return result ?? false;
  }

  @override
  Widget build(BuildContext context) {
    final user = FirebaseAuth.instance.currentUser;
    final bool isSuperAdmin = widget.role == 'super-admin';
    final effectiveRole = widget.role;
    final isAdmin = effectiveRole == 'admin' || effectiveRole == 'super-admin';

    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    final bgColor = isDark ? const Color(0xFF121212) : const Color(0xFFF8F9FA);
    final cardColor = isDark ? const Color(0xFF1A1A1A) : Colors.white;
    final borderColor = isDark ? const Color(0xFF2A2A2A) : Colors.grey.withValues(alpha: 0.2);
    final textColor = isDark ? Colors.white : const Color(0xFF1E293B);
    final subTextColor = isDark ? Colors.grey[400]! : Colors.grey[600]!;

    final isDesktop = MediaQuery.of(context).size.width >= 850;

    return Scaffold(
      backgroundColor: bgColor,
      drawer: isDesktop ? null : Drawer(
        child: AppSidebar(role: effectiveRole, currentPage: 'orders'),
      ),
      body: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (isDesktop) AppSidebar(role: effectiveRole, currentPage: 'orders'),

          Expanded(
            child: StreamBuilder<List<Map<String, dynamic>>>(
              stream: InventoryData.ordersStream(),
              builder: (context, snapshot) {
                if (snapshot.hasError) {
                  return Center(
                    child: Text('Error loading orders: ${snapshot.error}', style: TextStyle(color: textColor)),
                  );
                }
                if (snapshot.connectionState == ConnectionState.waiting) {
                  return const Center(
                    child: CircularProgressIndicator(color: Color(0xFFF59E0B)),
                  );
                }

                // BRANCH FILTER. The stream above delivers every order of the
                // shop. Employees (and branch admins) must only see - and be
                // able to cancel - the orders of THEIR assigned branch.
                //   - employee / admin: only orders whose branchId matches
                //     their assigned branch (no branch assigned = no orders)
                //   - super-admin: all branches, or the one picked in the
                //     branch dropdown at the top
                // This one list feeds the tabs, the counters, the search and
                // the daily cancellation count, so they all agree.
                final rawOrders = snapshot.data ?? [];

                // Employee's branch is still being looked up: wait, so a
                // wrong/empty list doesn't flash on screen.
                if (!isSuperAdmin && _selectedBranchId == null && _branchName == 'Loading...') {
                  return const Center(
                    child: CircularProgressIndicator(color: Color(0xFFF59E0B)),
                  );
                }

                final allOrders = rawOrders.where((o) {
                  final orderBranch = (o['branchId'] ?? o['branch_id'] ?? '').toString();
                  if (isSuperAdmin) {
                    return _selectedBranchId == null || orderBranch == _selectedBranchId;
                  }
                  return _selectedBranchId != null && orderBranch == _selectedBranchId;
                }).toList();

                final onlineOrders = allOrders.where(_isOnlineOrder).toList();
                final walkInOrders = allOrders.where((o) => !_isOnlineOrder(o)).toList();

                final currentList = _selectedTab == 0 ? onlineOrders : walkInOrders;

                final filteredList = currentList.where((o) {
                  if (_searchFilter.trim().isEmpty) return true;
                  final q = _searchFilter.toLowerCase();
                  final customer = (o['recipientName'] ?? o['customerName'] ?? o['customer_name'] ?? '').toString().toLowerCase();
                  final payload = (o['items'] ?? o['flowers'] ?? []).toString().toLowerCase();
                  final id = (o['id'] ?? o['orderId'] ?? '').toString().toLowerCase();
                  return customer.contains(q) || payload.contains(q) || id.contains(q);
                }).toList();

                int commerceVolume = currentList.length;
                int pendingResolution = currentList.where((o) {
                  final st = (o['status'] ?? 'pending').toString().toLowerCase();
                  return st.contains('pending') || st.contains('processing');
                }).length;

                double liquidityPipeline = 0.0;
                for (var o in currentList) {
                  liquidityPipeline += (o['totalAmount'] ?? o['totalPrice'] ?? o['total_amount'] ?? o['total_price'] ?? 0.0).toDouble();
                }

                return CustomScrollView(
                  slivers: [
                    if (!isDesktop)
                      SliverAppBar(
                        backgroundColor: cardColor,
                        iconTheme: IconThemeData(color: textColor),
                        elevation: 0,
                        pinned: true,
                        title: Text(
                          'Orders',
                          style: GoogleFonts.cormorantGaramond(
                            color: textColor,
                            fontWeight: FontWeight.bold,
                            fontSize: 24,
                          ),
                        ),
                        actions: [
                          IconButton(
                            icon: const Icon(Icons.receipt_long_rounded),
                            tooltip: 'Invoice Portal',
                            onPressed: () {
                              Navigator.push(
                                context,
                                MaterialPageRoute(
                                  builder: (context) => InvoicePortalPage(role: widget.role),
                                ),
                              );
                            },
                          ),
                        ],
                      ),

                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 24, 20, 0),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _buildTopBar(cardColor, textColor, subTextColor, borderColor, isDark, isSuperAdmin, user, effectiveRole, isAdmin),
                            const SizedBox(height: 32),

                            if (isDesktop)
                              Row(
                                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                children: [
                                  Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        'Orders',
                                        style: GoogleFonts.cormorantGaramond(
                                          fontSize: 32,
                                          fontWeight: FontWeight.bold,
                                          color: textColor,
                                        ),
                                      ),
                                      const SizedBox(height: 4),
                                      Text(
                                        'Track and manage customer orders.',
                                        style: TextStyle(
                                          fontSize: 13,
                                          color: subTextColor,
                                        ),
                                      ),
                                    ],
                                  ),
                                  Row(
                                    children: [
                                      SizedBox(
                                        width: 260,
                                        height: 42,
                                        child: TextField(
                                          controller: _filterController,
                                          onChanged: (val) => setState(() => _searchFilter = val),
                                          style: TextStyle(fontSize: 13, color: textColor),
                                          decoration: InputDecoration(
                                            hintText: 'Filter Manifests...',
                                            hintStyle: TextStyle(fontSize: 12, color: subTextColor),
                                            prefixIcon: Icon(Icons.search, size: 18, color: subTextColor),
                                            contentPadding: EdgeInsets.zero,
                                            filled: true,
                                            fillColor: isDark ? const Color(0xFF222222) : const Color(0xFFF1F5F9),
                                            border: OutlineInputBorder(
                                              borderRadius: BorderRadius.circular(12),
                                              borderSide: BorderSide(color: borderColor),
                                            ),
                                            enabledBorder: OutlineInputBorder(
                                              borderRadius: BorderRadius.circular(12),
                                              borderSide: BorderSide(color: borderColor),
                                            ),
                                            focusedBorder: OutlineInputBorder(
                                              borderRadius: BorderRadius.circular(12),
                                              borderSide: const BorderSide(color: Color(0xFFF59E0B)),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),

                            const SizedBox(height: 24),

                            SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              physics: const BouncingScrollPhysics(),
                              child: Row(
                                children: [
                                  _buildTabBtn(
                                    index: 0,
                                    label: 'Online Orders',
                                    count: onlineOrders.length,
                                    icon: Icons.language,
                                    isDark: isDark,
                                    textColor: textColor,
                                    borderColor: borderColor,
                                    cardColor: cardColor,
                                  ),
                                  const SizedBox(width: 12),
                                  _buildTabBtn(
                                    index: 1,
                                    label: 'Walk-in Orders',
                                    count: walkInOrders.length,
                                    icon: Icons.storefront,
                                    isDark: isDark,
                                    textColor: textColor,
                                    borderColor: borderColor,
                                    cardColor: cardColor,
                                  ),
                                ],
                              ),
                            ),

                            const SizedBox(height: 20),

                            Row(
                              children: [
                                _buildMetricBox(
                                  'COMMERCE VOLUME',
                                  '$commerceVolume',
                                  Icons.shopping_bag_outlined,
                                  isDark,
                                  cardColor,
                                  borderColor,
                                  textColor,
                                  subTextColor,
                                ),
                                const SizedBox(width: 16),
                                _buildMetricBox(
                                  'PENDING RESOLUTION',
                                  '$pendingResolution',
                                  Icons.history,
                                  isDark,
                                  cardColor,
                                  borderColor,
                                  textColor,
                                  subTextColor,
                                ),
                                const SizedBox(width: 16),
                                _buildMetricBox(
                                  'LIQUIDITY PIPELINE',
                                  '₱${liquidityPipeline.toStringAsFixed(2)}',
                                  Icons.show_chart,
                                  isDark,
                                  cardColor,
                                  borderColor,
                                  textColor,
                                  subTextColor,
                                ),
                              ],
                            ),
                            const SizedBox(height: 24),

                            Container(
                              decoration: BoxDecoration(
                                color: cardColor,
                                borderRadius: BorderRadius.circular(20),
                                border: Border.all(color: borderColor, width: 1.5),
                                boxShadow: [
                                  if (!isDark)
                                    BoxShadow(
                                      color: Colors.black.withValues(alpha: 0.02),
                                      blurRadius: 10,
                                      offset: const Offset(0, 4),
                                    ),
                                ],
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Padding(
                                    padding: const EdgeInsets.all(24),
                                    child: Text(
                                      _selectedTab == 0 ? 'Online Orders Log' : 'Walk-in Orders Log',
                                      style: GoogleFonts.cormorantGaramond(
                                        fontSize: 22,
                                        fontWeight: FontWeight.bold,
                                        color: textColor,
                                      ),
                                    ),
                                  ),
                                  Divider(height: 1, color: borderColor),

                                  // Employees get 2-column cards (no side scrolling).
                                  // Admins and super-admins keep the table below.
                                  if (!isAdmin)
                                    _buildOrderCardGrid(
                                      orders: filteredList,
                                      isDark: isDark,
                                      textColor: textColor,
                                      subTextColor: subTextColor,
                                      borderColor: borderColor,
                                    )
                                  else
                                  LayoutBuilder(
                                    builder: (context, constraints) {
                                      return SingleChildScrollView(
                                        scrollDirection: Axis.horizontal,
                                        physics: const BouncingScrollPhysics(),
                                        child: SizedBox(
                                          width: max(constraints.maxWidth, 900),
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.stretch,
                                            children: [
                                              Container(
                                                padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
                                                color: isDark ? const Color(0xFF222222) : const Color(0xFFF8FAFC),
                                                child: Row(
                                                  children: [
                                                    Expanded(
                                                      flex: 3,
                                                      child: Text(
                                                        'CLIENTELE',
                                                        style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: subTextColor, letterSpacing: 1.0),
                                                      ),
                                                    ),
                                                    Expanded(
                                                      flex: 4,
                                                      child: Text(
                                                        'PAYLOAD SUMMARY',
                                                        style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: subTextColor, letterSpacing: 1.0),
                                                      ),
                                                    ),
                                                    Expanded(
                                                      flex: 2,
                                                      child: Text(
                                                        'VALUATION',
                                                        style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: subTextColor, letterSpacing: 1.0),
                                                      ),
                                                    ),
                                                    Expanded(
                                                      flex: 2,
                                                      child: Text(
                                                        'TIMELINE',
                                                        style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: subTextColor, letterSpacing: 1.0),
                                                      ),
                                                    ),
                                                    Expanded(
                                                      flex: 3,
                                                      child: Text(
                                                        'FULFILLMENT STEP',
                                                        style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: subTextColor, letterSpacing: 1.0),
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                              Divider(height: 1, color: borderColor),

                                              if (filteredList.isEmpty)
                                                Container(
                                                  height: 160,
                                                  alignment: Alignment.center,
                                                  child: Text(
                                                    'No manifests found in this section.',
                                                    style: TextStyle(color: subTextColor, fontSize: 13, fontStyle: FontStyle.italic),
                                                  ),
                                                )
                                              else
                                                ListView.separated(
                                                  shrinkWrap: true,
                                                  physics: const NeverScrollableScrollPhysics(),
                                                  itemCount: filteredList.length,
                                                  separatorBuilder: (context, index) => Divider(
                                                    height: 1,
                                                    color: borderColor,
                                                  ),
                                                  itemBuilder: (context, index) {
                                                    final order = filteredList[index];
                                                    final orderId = (order['id'] ?? order['orderId'] ?? '').toString();
                                                    final customerName = (order['recipientName'] ?? order['customerName'] ?? order['customer_name'] ?? 'Walk-in Customer').toString();

                                                    final rawItems = order['items'] ?? order['flowers'] ?? [];
                                                    List<String> itemSummaries = [];
                                                    if (rawItems is List) {
                                                      for (var item in rawItems) {
                                                        if (item is Map) {
                                                          final name = item['name'] ?? 'Item';
                                                          final qty = item['qty'] ?? item['quantity'] ?? 1;
                                                          itemSummaries.add('$name ($qty)');
                                                        }
                                                      }
                                                    }
                                                    final payloadSummary = itemSummaries.isNotEmpty
                                                        ? itemSummaries.join(', ')
                                                        : (order['occasion'] ?? 'Custom Order Bouquet');

                                                    final totalValuation = (order['totalAmount'] ?? order['totalPrice'] ?? order['total_amount'] ?? order['total_price'] ?? 0.0).toDouble();

                                                    final rawDate = order['createdAt'] ?? order['timestamp'];
                                                    DateTime date = DateTime.now();
                                                    if (rawDate is Timestamp) {
                                                      date = rawDate.toDate();
                                                    } else if (rawDate is String) {
                                                      date = DateTime.tryParse(rawDate) ?? DateTime.now();
                                                    }
                                                    final timelineStr = DateFormat('M/d/yyyy').format(date);

                                                    final currentStatus = (order['status'] ?? 'PENDING').toString().toUpperCase();
                                                    // "Touch move": once confirmed / cancelled / locked, no buttons.
                                                    // 'CONFIRMED' is what the web page writes, 'COMPLETED' what the app writes.
                                                    final bool isCancelled = currentStatus == 'CANCELLED';
                                                    final bool isConfirmed = currentStatus == 'COMPLETED' ||
                                                        currentStatus == 'CONFIRMED' ||
                                                        currentStatus == 'DELIVERED';
                                                    final bool isLockedOther = order['locked'] == true && !isCancelled && !isConfirmed;

                                                    // The order photo: the POS proof photo, or the AR bouquet
                                                    // photo (the reference for making it). Null when neither exists.
                                                    final proofUrl = orderPhotoUrl(order);
                                                    final isBouquetPhoto = orderPhotoIsBouquet(order);

                                                    return Padding(
                                                      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
                                                      child: Row(
                                                        children: [
                                                          Expanded(
                                                            flex: 3,
                                                            child: Row(
                                                              children: [
                                                                CircleAvatar(
                                                                  radius: 16,
                                                                  backgroundColor: const Color(0xFFF59E0B).withValues(alpha: 0.15),
                                                                  child: Text(
                                                                    customerName.isNotEmpty ? customerName[0].toUpperCase() : 'C',
                                                                    style: const TextStyle(
                                                                      fontSize: 12,
                                                                      fontWeight: FontWeight.bold,
                                                                      color: Color(0xFFF59E0B),
                                                                    ),
                                                                  ),
                                                                ),
                                                                const SizedBox(width: 12),
                                                                Expanded(
                                                                  child: Text(
                                                                    customerName,
                                                                    style: TextStyle(
                                                                      fontWeight: FontWeight.bold,
                                                                      fontSize: 13,
                                                                      color: textColor,
                                                                    ),
                                                                    overflow: TextOverflow.ellipsis,
                                                                  ),
                                                                ),
                                                                if (proofUrl != null)
                                                                  IconButton(
                                                                    tooltip: isBouquetPhoto ? 'View bouquet photo' : 'View proof of order',
                                                                    visualDensity: VisualDensity.compact,
                                                                    icon: Icon(
                                                                        isBouquetPhoto ? Icons.local_florist : Icons.photo_camera_outlined,
                                                                        size: 18,
                                                                        color: const Color(0xFFF59E0B)),
                                                                    onPressed: () => showProofOfOrderViewer(
                                                                      context,
                                                                      url: proofUrl,
                                                                      caption: isBouquetPhoto
                                                                          ? 'Custom AR Bouquet (make it like this) • ${customerName}'
                                                                          : 'Proof of order • ${customerName}',
                                                                    ),
                                                                  ),
                                                              ],
                                                            ),
                                                          ),
                                                          Expanded(
                                                            flex: 4,
                                                            child: Padding(
                                                              padding: const EdgeInsets.only(right: 12.0),
                                                              child: Text(
                                                                payloadSummary,
                                                                style: TextStyle(
                                                                  fontSize: 12,
                                                                  color: subTextColor,
                                                                ),
                                                                overflow: TextOverflow.ellipsis,
                                                                maxLines: 2,
                                                              ),
                                                            ),
                                                          ),
                                                          Expanded(
                                                            flex: 2,
                                                            child: Text(
                                                              '₱${totalValuation.toStringAsFixed(2)}',
                                                              style: TextStyle(
                                                                fontWeight: FontWeight.bold,
                                                                fontSize: 13,
                                                                color: textColor,
                                                              ),
                                                            ),
                                                          ),
                                                          Expanded(
                                                            flex: 2,
                                                            child: Text(
                                                              timelineStr,
                                                              style: TextStyle(
                                                                fontSize: 12,
                                                                color: subTextColor,
                                                              ),
                                                            ),
                                                          ),
                                                          Expanded(
                                                            flex: 3,
                                                            // FINAL orders (cancelled / confirmed / locked) show a
                                                            // badge on BOTH tabs: "touch move", nothing to press.
                                                            // Open orders show the step pill + ONE button for the
                                                            // next step, like the website's Fulfillment Step column.
                                                            child: (isCancelled || isConfirmed || isLockedOther)
                                                                ? Row(children: [_buildFinalBadge(isCancelled, isConfirmed)])
                                                                : _buildStatusCell(
                                                                    orderId: orderId,
                                                                    order: order,
                                                                    rawStatus: currentStatus,
                                                                    online: _selectedTab == 0,
                                                                    // Admins can cancel any open order; employees only WALK-IN ones (tab 1).
                                                                    canCancel: isAdmin || _selectedTab != 0,
                                                                    subTextColor: subTextColor,
                                                                  ),
                                                          ),
                                                        ],
                                                      ),
                                                    );
                                                  },
                                                ),
                                            ],
                                          ),
                                        ),
                                      );
                                    },
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 40),
                          ],
                        ),
                      ),
                    ),

                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 40.0),
                        child: Center(
                          child: Text(
                            '© 2026 BloomyPro Inventory System',
                            style: TextStyle(color: subTextColor, fontSize: 10),
                          ),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  /// Employee view of the order list: cards laid out 2 per row.
  Widget _buildOrderCardGrid({
    required List<Map<String, dynamic>> orders,
    required bool isDark,
    required Color textColor,
    required Color subTextColor,
    required Color borderColor,
  }) {
    if (orders.isEmpty) {
      return Container(
        height: 160,
        alignment: Alignment.center,
        child: Text(
          'No manifests found in this section.',
          style: TextStyle(color: subTextColor, fontSize: 13, fontStyle: FontStyle.italic),
        ),
      );
    }

    // One card for the order at [index].
    Widget cardAt(int index) => _buildOrderCard(
          order: orders[index],
          isDark: isDark,
          textColor: textColor,
          subTextColor: subTextColor,
          borderColor: borderColor,
        );

    return ListView.separated(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      padding: const EdgeInsets.all(10),
      itemCount: (orders.length + 1) ~/ 2, // number of ROWS, rounded up
      separatorBuilder: (context, row) => const SizedBox(height: 10),
      itemBuilder: (context, row) {
        final left = row * 2;
        final right = left + 1;
        // IntrinsicHeight makes both cards in a row as tall as the taller one.
        return IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: cardAt(left)),
              const SizedBox(width: 8),
              // An odd last order leaves an empty half, so it doesn't stretch.
              Expanded(child: right < orders.length ? cardAt(right) : const SizedBox()),
            ],
          ),
        );
      },
    );
  }

  /// A single order card: customer, items, total, date, then the status controls.
  Widget _buildOrderCard({
    required Map<String, dynamic> order,
    required bool isDark,
    required Color textColor,
    required Color subTextColor,
    required Color borderColor,
  }) {
    final orderId = (order['id'] ?? order['orderId'] ?? '').toString();
    final customerName = (order['recipientName'] ?? order['customerName'] ?? order['customer_name'] ?? 'Walk-in Customer').toString();

    final rawItems = order['items'] ?? order['flowers'] ?? [];
    final List<String> itemSummaries = [];
    if (rawItems is List) {
      for (var item in rawItems) {
        if (item is Map) {
          itemSummaries.add('${item['name'] ?? 'Item'} (${item['qty'] ?? item['quantity'] ?? 1})');
        }
      }
    }
    final payloadSummary = itemSummaries.isNotEmpty
        ? itemSummaries.join(', ')
        : (order['occasion'] ?? 'Custom Order Bouquet').toString();

    final total = (order['totalAmount'] ?? order['totalPrice'] ?? order['total_amount'] ?? order['total_price'] ?? 0.0).toDouble();

    final rawDate = order['createdAt'] ?? order['timestamp'];
    DateTime date = DateTime.now();
    if (rawDate is Timestamp) {
      date = rawDate.toDate();
    } else if (rawDate is String) {
      date = DateTime.tryParse(rawDate) ?? DateTime.now();
    }

    final currentStatus = (order['status'] ?? 'PENDING').toString().toUpperCase();
    // Same "touch move" rule as the table: final orders get a badge, no buttons.
    final bool isCancelled = currentStatus == 'CANCELLED';
    final bool isConfirmed = currentStatus == 'COMPLETED' || currentStatus == 'CONFIRMED' || currentStatus == 'DELIVERED';
    final bool isLockedOther = order['locked'] == true && !isCancelled && !isConfirmed;

    final proofUrl = orderPhotoUrl(order);
    final isBouquetPhoto = orderPhotoIsBouquet(order);

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF222222) : const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              CircleAvatar(
                radius: 13,
                backgroundColor: const Color(0xFFF59E0B).withValues(alpha: 0.15),
                child: Text(
                  customerName.isNotEmpty ? customerName[0].toUpperCase() : 'C',
                  style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Color(0xFFF59E0B)),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  customerName,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: textColor),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            payloadSummary,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: subTextColor),
          ),
          const SizedBox(height: 8),
          Text(
            '₱${total.toStringAsFixed(2)}',
            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: textColor),
          ),
          Text(
            DateFormat('M/d/yyyy').format(date),
            style: TextStyle(fontSize: 10, color: subTextColor),
          ),
          if (proofUrl != null)
            TextButton.icon(
              onPressed: () => showProofOfOrderViewer(
                context,
                url: proofUrl,
                caption: isBouquetPhoto
                    ? 'Custom AR Bouquet (make it like this) • $customerName'
                    : 'Proof of order • $customerName',
              ),
              icon: Icon(isBouquetPhoto ? Icons.local_florist : Icons.photo_camera_outlined, size: 14),
              label: const Text('View photo', style: TextStyle(fontSize: 11)),
              style: TextButton.styleFrom(
                foregroundColor: const Color(0xFFF59E0B),
                padding: const EdgeInsets.symmetric(vertical: 6),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
            ),
          // Spacer pushes the status controls to the bottom of the card.
          const Spacer(),
          Divider(height: 18, color: borderColor),
          if (isCancelled || isConfirmed || isLockedOther)
            _buildFinalBadge(isCancelled, isConfirmed)
          else
            _buildStatusCell(
              orderId: orderId,
              order: order,
              rawStatus: currentStatus,
              online: _selectedTab == 0,
              // This view is employee-only: they may cancel WALK-IN orders (tab 1).
              canCancel: _selectedTab != 0,
              subTextColor: subTextColor,
            ),
        ],
      ),
    );
  }

  /// The green / red badge shown once an order is final.
  Widget _buildFinalBadge(bool isCancelled, bool isConfirmed) {
    final Color color = isCancelled ? Colors.red : Colors.green;
    final String label = isCancelled ? 'CANCELLED' : (isConfirmed ? 'CONFIRMED' : 'LOCKED');
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!isCancelled) ...[
            Icon(Icons.lock, size: 11, color: color),
            const SizedBox(width: 4),
          ],
          Text(
            label,
            style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: color),
          ),
        ],
      ),
    );
  }

  /// The "Fulfillment Step" cell of an OPEN order (same idea as buildStatusCell() on
  /// the website): a coloured status pill, small progress dots, and ONE button for
  /// the next step. There is no dropdown any more, so a stage can never be skipped.
  ///   - Online order at "In Transit": no button, the driver's proof of delivery confirms it.
  ///   - CANCEL: admins see it on every open order, employees only on walk-in orders.
  Widget _buildStatusCell({
    required String orderId,
    required Map<String, dynamic> order,
    required String rawStatus,
    required bool online,
    required bool canCancel,
    required Color subTextColor,
  }) {
    final flow = online ? _onlineFlow : _walkInFlow;
    final status = _normalizeStatus(rawStatus, online);
    final reachedIndex = flow.indexOf(status);
    final next = _nextStatusFor(status, online);
    final bool busy = _busyOrderIds.contains(orderId);
    final bool awaitingDriver = online && status == 'IN TRANSIT';
    final Color pillColor = _statusColors[status] ?? Colors.grey;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        // Pill + progress dots (one dot per stage; filled up to the current one).
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 6,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: pillColor.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Text(
                (_statusLabels[status] ?? status).toUpperCase(),
                style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, letterSpacing: 0.8, color: pillColor),
              ),
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (int i = 0; i < flow.length; i++)
                  Container(
                    width: 6,
                    height: 6,
                    margin: const EdgeInsets.only(right: 3),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: i <= reachedIndex ? const Color(0xFFF59E0B) : subTextColor.withValues(alpha: 0.35),
                    ),
                  ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 8),

        // The one button for the next step.
        if (next != null)
          ElevatedButton.icon(
            onPressed: busy ? null : () => _advanceOrder(orderId, online, status),
            icon: busy
                ? const SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                  )
                : Icon(_nextActionIcon[next] ?? Icons.arrow_forward, size: 14),
            label: Text(
              busy ? 'SAVING...' : ((!online && next == 'CONFIRMED') ? _walkInConfirmText : (_nextActionText[next] ?? 'NEXT')).toUpperCase(),
              style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold, letterSpacing: 0.5),
            ),
            style: ElevatedButton.styleFrom(
              backgroundColor: !online && next == 'CONFIRMED' ? Colors.green[600] : const Color(0xFFF59E0B),
              foregroundColor: Colors.white,
              disabledBackgroundColor: const Color(0xFFF59E0B).withValues(alpha: 0.5),
              disabledForegroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              elevation: 0,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
          )
        else if (awaitingDriver)
          Text(
            "Waiting for the driver's proof of delivery",
            style: TextStyle(fontSize: 10, fontStyle: FontStyle.italic, color: subTextColor),
          ),

        // Cancel (before the order is final). Admins: any order. Employees: walk-in orders only.
        if (canCancel) ...[
          const SizedBox(height: 6),
          OutlinedButton.icon(
            onPressed: busy ? null : () => _handleCancelOrder(orderId, order),
            icon: const Icon(Icons.block, size: 13),
            label: const Text('CANCEL', style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold)),
            style: OutlinedButton.styleFrom(
              foregroundColor: Colors.redAccent,
              side: const BorderSide(color: Colors.redAccent),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildTopBar(Color cardColor, Color textColor, Color subTextColor, Color borderColor, bool isDark, bool isSuperAdmin, User? user, String role, bool isAdmin) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: borderColor, width: 1.5),
        boxShadow: [
          if (!isDark)
            BoxShadow(color: Colors.black.withValues(alpha: 0.02), blurRadius: 10, offset: const Offset(0, 4))
        ],
      ),
      child: Row(
        children: [
          Expanded(
            flex: 3,
            child: isSuperAdmin
                ? StreamBuilder<List<Map<String, dynamic>>>(
              stream: InventoryData.getBranchesStream(),
              builder: (context, snapshot) {
                final branches = snapshot.data ?? [];

                final bool selectedExists =
                    _selectedBranchId != null &&
                        branches.any((b) => b['id'] == _selectedBranchId);
                final String? safeValue = selectedExists ? _selectedBranchId : null;

                return DropdownButtonHideUnderline(
                  child: DropdownButton<String?>(
                    value: safeValue,
                    isExpanded: true,
                    hint: Text(
                      _branchName ?? 'All Branches',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: textColor),
                      overflow: TextOverflow.ellipsis,
                    ),
                    icon: const Icon(Icons.keyboard_arrow_down, color: Color(0xFFF59E0B)),
                    dropdownColor: cardColor,
                    onChanged: (branchId) {
                      setState(() {
                        _selectedBranchId = branchId;
                        InventoryData.selectedBranchId = branchId;
                        if (branchId == null) {
                          _branchName = 'All Branches (Super Admin)';
                        } else {
                          final branch = branches.firstWhere((b) => b['id'] == branchId);
                          _branchName = branch['name'];
                        }
                      });
                    },
                    items: [
                      const DropdownMenuItem(value: null, child: Text('All Branches')),
                      ...branches.map((b) => DropdownMenuItem(
                        value: b['id'] as String,
                        child: Text(b['name'] as String),
                      )),
                    ],
                  ),
                );
              },
            )
                : Text(
              _branchName ?? '',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: textColor),
              overflow: TextOverflow.ellipsis,
            ),
          ),

          const SizedBox(width: 12),
          Icon(Icons.notifications_none_rounded, color: subTextColor, size: 20),
          const SizedBox(width: 12),
          Container(height: 20, width: 1, color: borderColor),
          const SizedBox(width: 12),

          StreamBuilder<DocumentSnapshot>(
            stream: user != null
                ? FirebaseFirestore.instance.collection('users').doc(user.uid).snapshots()
                : null,
            builder: (context, snapshot) {
              final userData = snapshot.data?.data() as Map<String, dynamic>?;
              final firstName = (userData?['firstName'] ?? '').toString();
              final displayName = firstName.isNotEmpty
                  ? firstName
                  : (user?.email?.split('@')[0] ?? (isAdmin ? 'Admin' : 'Staff'));
              final photoUrl = (userData?['photoUrl'] ?? '').toString();
              final avatarLetter = displayName.isNotEmpty ? displayName[0].toUpperCase() : 'A';

              return Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(
                          displayName,
                          style: GoogleFonts.inter(
                            color: textColor,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        Text(
                          role.toUpperCase(),
                          style: TextStyle(
                            fontSize: 9,
                            letterSpacing: 1.0,
                            fontWeight: FontWeight.w600,
                            color: subTextColor,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  CircleAvatar(
                    backgroundColor: const Color(0xFFF59E0B).withValues(alpha: 0.15),
                    radius: 16,
                    backgroundImage: photoUrl.isNotEmpty ? NetworkImage(photoUrl) : null,
                    child: photoUrl.isEmpty
                        ? Text(avatarLetter, style: const TextStyle(color: Color(0xFFF59E0B), fontWeight: FontWeight.bold, fontSize: 12))
                        : null,
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _buildMetricBox(
      String label,
      String value,
      IconData icon,
      bool isDark,
      Color cardColor,
      Color borderColor,
      Color textColor,
      Color subTextColor,
      ) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          color: cardColor,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: borderColor, width: 1.5),
          boxShadow: [
            if (!isDark)
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.02),
                blurRadius: 10,
                offset: const Offset(0, 4),
              ),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 9,
                fontWeight: FontWeight.bold,
                color: subTextColor,
                letterSpacing: 0.5,
              ),
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      value,
                      maxLines: 1,
                      style: GoogleFonts.plusJakartaSans(
                        fontSize: 24,
                        fontWeight: FontWeight.bold,
                        color: textColor,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF59E0B).withValues(alpha: 0.1),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(icon, color: const Color(0xFFF59E0B), size: 18),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTabBtn({
    required int index,
    required String label,
    required int count,
    required IconData icon,
    required bool isDark,
    required Color textColor,
    required Color borderColor,
    required Color cardColor,
  }) {
    final bool isSelected = _selectedTab == index;
    return GestureDetector(
      onTap: () => setState(() => _selectedTab = index),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: BoxDecoration(
          color: isSelected ? const Color(0xFFF59E0B).withValues(alpha: 0.1) : cardColor,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: isSelected ? const Color(0xFFF59E0B) : borderColor,
            width: isSelected ? 1.5 : 1.5,
          ),
        ),
        child: Row(
          children: [
            Icon(icon, size: 16, color: isSelected ? const Color(0xFFF59E0B) : Colors.grey),
            const SizedBox(width: 8),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                color: isSelected ? const Color(0xFFF59E0B) : textColor,
              ),
            ),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: isSelected ? const Color(0xFFF59E0B) : Colors.grey.withValues(alpha: 0.2),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                '$count',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.bold,
                  color: isSelected ? Colors.white : textColor,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
