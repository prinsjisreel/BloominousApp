import 'dart:async';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'inventory_data.dart';

/// The delivery records: ONE document per order in the Firestore collection
/// `deliveries`, with the SAME id as the order (deliveries/{orderId}).
///
///   trackingNumber                         BLM-yyMMdd-XXXXXX, the delivery's own number
///   orderId, branchId, customerId          who / where it belongs
///   recipientName, recipientPhone,
///   deliveryAddress, deliverySchedule      snapshot of the order at dispatch
///   status                                 'out_for_delivery' | 'delivered' | 'failed'
///   courierUid, courierName, startedAt     the rider and when the drive began
///   deliveredAt, receivedBy, notes,
///   proofPhoto, deliveredLat/Lng           proof of delivery
///   failedAt, failedReason, failedNotes,
///   failedPhoto (= failedLocationProof),
///   failedContactProof, failedByUid,
///   failedLat/Lng                          why it could not be handed over
///   (the ORDER also carries claimedByUid / claimedByName / claimedAt)
///   attemptCount, attempts[]               every attempt
///   migratedFromOrder                      true when copied from an old order
///   createdAt, updatedAt
///
/// The `orders` document keeps ONLY: status, delivery_status, trackingNumber,
/// deliveredAt / podTimestamp (the time), paymentStatus and locked. Notes,
/// photos, GPS and names now live here, not in `orders`.
/// A friendly, user-facing reason why a claim / failed report was refused.
class ClaimException implements Exception {
  final String message;
  ClaimException(this.message);
  @override
  String toString() => message;
}

class DeliveryService {
  DeliveryService._();

  static const String collectionName = 'deliveries';

  static CollectionReference<Map<String, dynamic>> get _col =>
      FirebaseFirestore.instance.collection(collectionName);

  // ───────────────────────── tracking number ─────────────────────────

  /// BLM-yyMMdd-XXXXXX. The date is the day (Manila time) the delivery record
  /// is created; XXXXXX is the last 6 letters/digits of the order id, so the
  /// number is unique (order ids are unique) and never needs a counter.
  static String trackingNumberFor(String orderId, {DateTime? when}) {
    final d = (when ?? DateTime.now()).toUtc().add(const Duration(hours: 8));
    String two(int n) => n.toString().padLeft(2, '0');
    final day = '${two(d.year % 100)}${two(d.month)}${two(d.day)}';
    final clean = orderId.replaceAll(RegExp(r'[^A-Za-z0-9]'), '').toUpperCase();
    final tail = clean.length >= 6
        ? clean.substring(clean.length - 6)
        : clean.padLeft(6, '0');
    return 'BLM-$day-$tail';
  }

  // ───────────────────────────── reading ─────────────────────────────

  /// All delivery records keyed by order id (optionally one branch only).
  /// On a stream error (rule not deployed yet) it yields nothing and the
  /// screens fall back to the order itself.
  static Stream<Map<String, Map<String, dynamic>>> streamById({String? branchId}) {
    return _col.snapshots().handleError((Object e) {
      debugPrint('DeliveryService stream error: $e');
    }).map((snap) {
      final out = <String, Map<String, dynamic>>{};
      for (final doc in snap.docs) {
        final data = doc.data();
        final b = (data['branchId'] ?? '').toString();
        if (branchId != null && branchId.isNotEmpty && b.isNotEmpty && b != branchId) {
          continue;
        }
        out[doc.id] = {...data, 'id': doc.id};
      }
      return out;
    });
  }

  /// One order's delivery record (null when there is none yet).
  static Stream<Map<String, dynamic>?> streamOne(String orderId) {
    return _col.doc(orderId).snapshots().handleError((Object e) {
      debugPrint('DeliveryService.streamOne error: $e');
    }).map((s) => s.exists ? s.data() : null);
  }

  /// Lays a delivery record over its order using the key names the screens
  /// already read (podPhotoUrl, courierName, podRecipient, failedReason...).
  /// A value in the record wins; an order with no record is returned untouched.
  static Map<String, dynamic> overlay(Map<String, dynamic> order, Map<String, dynamic>? d) {
    if (d == null) return order;
    final m = Map<String, dynamic>.from(order);
    void put(List<String> keys, dynamic v) {
      if (v == null) return;
      if (v is String && v.trim().isEmpty) return;
      for (final k in keys) {
        m[k] = v;
      }
    }
    put(['trackingNumber'], d['trackingNumber']);
    put(['courierName', 'driverName'], d['courierName']);
    put(['podRecipient'], d['receivedBy']);
    put(['deliveryNotes'], d['notes']);
    put(['proofOfDeliveryPhoto', 'podPhotoUrl'], d['proofPhoto']);
    put(['deliveredAt'], d['deliveredAt']);
    put(['deliveredLat'], d['deliveredLat']);
    put(['deliveredLng'], d['deliveredLng']);
    put(['failedReason'], d['failedReason']);
    put(['failedNotes'], d['failedNotes']);
    put(['failedPhoto'], d['failedPhoto']);
    put(['failedContactProof'], d['failedContactProof']);
    put(['courierUid'], d['courierUid']);
    put(['failedBy'], d['courierName']);
    put(['failedAt'], d['failedAt']);
    put(['deliveryAttemptCount'], d['attemptCount']);
    return m;
  }

  // ───────────────────────────── helpers ─────────────────────────────

  static String _first(Map<String, dynamic> d, List<String> keys, [String fallback = '']) {
    for (final k in keys) {
      final v = (d[k] ?? '').toString().trim();
      if (v.isNotEmpty && v.toLowerCase() != 'null') return v;
    }
    return fallback;
  }

  static Map<String, dynamic> _snapshotOf(Map<String, dynamic> order) => {
    'orderId': order['id'],
    'branchId': order['branchId'],
    'customerId': order['user_id'] ?? order['customer_id'],
    'recipientName': _first(order, ['recipientName', 'customerName', 'customer_name'], 'Customer'),
    'recipientPhone': _first(order, ['recipientPhone', 'phone']),
    'deliveryAddress': _first(order, ['deliveryAddress', 'delivery_address', 'address']),
    'deliverySchedule': order['deliverySchedule'],
  };

  /// On the FIRST write for an order: adds createdAt + the tracking number.
  /// Later writes keep the number the order already has.
  static Future<Map<String, dynamic>> _withIdentity(
      DocumentReference<Map<String, dynamic>> ref,
      String orderId,
      Map<String, dynamic> data) async {
    final snap = await ref.get();
    if (!snap.exists) {
      data['createdAt'] = FieldValue.serverTimestamp();
      data['trackingNumber'] = trackingNumberFor(orderId);
    } else if ((snap.data()?['trackingNumber'] ?? '').toString().isEmpty) {
      data['trackingNumber'] = trackingNumberFor(orderId);
    }
    return data;
  }

  // ───────────────────────────── claiming ─────────────────────────────

  /// 'in transit' / 'IN TRANSIT' / 'in_transit' -> 'in_transit'.
  static String _norm(dynamic v) =>
      (v ?? '').toString().toLowerCase().trim().replaceAll(RegExp(r'\s+'), '_');

  /// CLAIM an order released by the shop (status In Transit / "To Delivered").
  ///
  /// This runs as a Firestore TRANSACTION: the app reads the order, checks it is
  /// still unclaimed, and writes the claim - and Firestore refuses the write
  /// (and retries the check) if somebody else changed the order in between.
  /// So when two riders tap CLAIM at the same moment, exactly one wins and the
  /// other gets a friendly "already claimed" message.
  static Future<void> claimOrder({
    required String orderId,
    required String riderName,
    String? riderBranchId,
  }) async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) throw ClaimException('Please sign in again.');
    final ref = FirebaseFirestore.instance.collection('orders').doc(orderId);

    await FirebaseFirestore.instance.runTransaction((tx) async {
      final snap = await tx.get(ref);
      if (!snap.exists) throw ClaimException('This order no longer exists.');
      final o = snap.data() ?? <String, dynamic>{};

      // Branch filter: a rider only claims orders of their own branch.
      final oBranch = (o['branchId'] ?? '').toString();
      if (riderBranchId != null &&
          riderBranchId.isNotEmpty &&
          oBranch.isNotEmpty &&
          oBranch != riderBranchId) {
        throw ClaimException('This order belongs to another branch.');
      }
      // Only released orders can be claimed.
      if (_norm(o['status']) != 'in_transit') {
        throw ClaimException('This order is not available for claiming anymore.');
      }
      final owner = (o['claimedByUid'] ?? '').toString();
      if (owner.isNotEmpty && owner != uid) {
        final who = (o['claimedByName'] ?? 'another rider').toString();
        throw ClaimException('Already claimed by $who.');
      }
      if (owner == uid) return; // already mine, nothing to write

      tx.update(ref, {
        'claimedByUid': uid,
        'claimedByName': riderName,
        'claimedAt': FieldValue.serverTimestamp(),
        'updated_at': FieldValue.serverTimestamp(),
      });
    });
  }

  /// Throws unless this order is free or already belongs to the signed-in rider.
  static void _requireMine(Map<String, dynamic> order) {
    final uid = FirebaseAuth.instance.currentUser?.uid ?? '';
    final owner = (order['claimedByUid'] ?? '').toString();
    if (owner.isNotEmpty && owner != uid) {
      throw ClaimException('This order was claimed by another rider.');
    }
  }

  // ───────────────────────────── writing ─────────────────────────────

  /// START DRIVE.
  static Future<void> startDrive({
    required Map<String, dynamic> order,
    required String driverName,
  }) async {
    final id = order['id'].toString();
    _requireMine(order); // never start somebody else's claimed order

    // 1) order status (also notifies the shop).
    await InventoryData.updateDeliveryStatus(id, 'out_for_delivery');

    // 2) delivery record + the tracking number (also copied onto the order so
    //    the customer's screens can show it).
    try {
      final ref = _col.doc(id);
      final data = await _withIdentity(ref, id, {
        ..._snapshotOf(order),
        'status': 'out_for_delivery',
        'courierUid': FirebaseAuth.instance.currentUser?.uid,
        'courierName': driverName,
        'startedAt': FieldValue.serverTimestamp(),
        'updatedAt': FieldValue.serverTimestamp(),
      });
      final batch = FirebaseFirestore.instance.batch();
      batch.set(ref, data, SetOptions(merge: true));
      batch.update(FirebaseFirestore.instance.collection('orders').doc(id),
          {'trackingNumber': data['trackingNumber'] ?? trackingNumberFor(id)});
      await batch.commit();
    } catch (e) {
      debugPrint('DeliveryService.startDrive: record not saved: $e');
    }
  }

  /// Proof of delivery. The ORDER only gets the status change (no notes, photo,
  /// GPS or names any more); everything else goes to the delivery record.
  /// Returns false when only the order was saved.
  static Future<bool> markDelivered({
    required Map<String, dynamic> order,
    required String driverName,
    required String recipientName,
    String notes = '',
    String photoUrl = '',
    double? lat,
    double? lng,
  }) async {
    final id = order['id'].toString();

    // 1) order: status, delivered time, Paid + locked (no detail fields).
    await InventoryData.updateDeliveryStatus(id, 'delivered');

    // 2) the delivery record.
    try {
      final ref = _col.doc(id);
      final data = await _withIdentity(ref, id, {
        ..._snapshotOf(order),
        'status': 'delivered',
        'courierUid': FirebaseAuth.instance.currentUser?.uid,
        'courierName': driverName,
        'deliveredAt': FieldValue.serverTimestamp(),
        'receivedBy': recipientName,
        'notes': notes,
        'proofPhoto': photoUrl,
        if (lat != null) 'deliveredLat': lat,
        if (lng != null) 'deliveredLng': lng,
        'attemptCount': FieldValue.increment(1),
        'attempts': FieldValue.arrayUnion([
          {
            'result': 'delivered',
            'notes': notes,
            'by': driverName,
            'at': Timestamp.now(),
          }
        ]),
        'updatedAt': FieldValue.serverTimestamp(),
      });
      final batch = FirebaseFirestore.instance.batch();
      batch.set(ref, data, SetOptions(merge: true));
      batch.update(FirebaseFirestore.instance.collection('orders').doc(id),
          {'trackingNumber': data['trackingNumber'] ?? trackingNumberFor(id)});
      await batch.commit();
      return true;
    } catch (e) {
      debugPrint('DeliveryService.markDelivered: record not saved: $e');
      return false;
    }
  }

  /// Failed delivery: order status + delivery record saved together (one batch).
  static Future<void> markFailed({
    required Map<String, dynamic> order,
    required String reason,
    required String driverName,
    String notes = '',
    String photoUrl = '', // LOCATION PROOF photo (required)
    String contactProofUrl = '', // CONTACT ATTEMPT screenshot (required)
    double? lat,
    double? lng,
  }) async {
    final id = order['id'].toString();
    _requireMine(order);
    // Both proofs are mandatory - the screen checks too, but this makes it
    // impossible to save a failed delivery without them.
    if (photoUrl.trim().isEmpty || contactProofUrl.trim().isEmpty) {
      throw ClaimException(
          'A failed delivery needs the location proof AND the contact attempt proof.');
    }
    final db = FirebaseFirestore.instance;
    final orderRef = db.collection('orders').doc(id);
    final ref = _col.doc(id);

    final record = await _withIdentity(ref, id, {
      ..._snapshotOf(order),
      'status': 'failed',
      'courierUid': FirebaseAuth.instance.currentUser?.uid,
      'courierName': driverName,
      'failedAt': FieldValue.serverTimestamp(),
      'failedReason': reason,
      'failedNotes': notes,
      'failedPhoto': photoUrl,
      'failedLocationProof': photoUrl,
      'failedContactProof': contactProofUrl,
      'failedByUid': FirebaseAuth.instance.currentUser?.uid,
      if (lat != null) 'failedLat': lat,
      if (lng != null) 'failedLng': lng,
      'attemptCount': FieldValue.increment(1),
      // A server timestamp is not allowed inside an array.
      'attempts': FieldValue.arrayUnion([
        {
          'result': 'failed',
          'reason': reason,
          'notes': notes,
          'photo': photoUrl,
          'contactProof': contactProofUrl,
          'byUid': FirebaseAuth.instance.currentUser?.uid,
          'by': driverName,
          'at': Timestamp.now(),
        }
      ]),
      'updatedAt': FieldValue.serverTimestamp(),
    });

    final batch = db.batch();
    batch.update(orderRef, {
      'status': 'delivery_failed',
      'delivery_status': 'Failed',
      'failedReason': reason,
      'failedAt': FieldValue.serverTimestamp(),
      'trackingNumber': record['trackingNumber'] ?? trackingNumberFor(id),
      'updated_at': FieldValue.serverTimestamp(),
    });
    batch.set(ref, record, SetOptions(merge: true));
    await batch.commit();

    try {
      final shortId = id.length > 6 ? id.substring(id.length - 6) : id;
      await InventoryData.createNotification(
        title: 'Delivery Failed',
        message: 'Order #$shortId could not be delivered: $reason.',
        type: 'warning',
        branchId: order['branchId']?.toString(),
      );
    } catch (e) {
      debugPrint('Failed-delivery notification not sent: $e');
    }
  }

  // ─────────────────── moving the OLD records over ───────────────────
  // Run by hand from the dashboard menu ("Move old deliveries"), and reversible
  // with "Undo move". The move only COPIES: the old fields stay on the order,
  // so undoing it is just deleting the copies.

  static bool _isDeliveredOrder(Map<String, dynamic> o) =>
      (o['status'] ?? '').toString().toLowerCase() == 'delivered' ||
          (o['delivery_status'] ?? '').toString().toLowerCase() == 'delivered';

  static bool _isFailedOrder(Map<String, dynamic> o) =>
      (o['status'] ?? '').toString().toLowerCase() == 'delivery_failed' ||
          (o['delivery_status'] ?? '').toString().toLowerCase() == 'failed';

  /// How many orders are waiting to be moved (delivered / failed, no record yet).
  static int pendingMoveCount(List<Map<String, dynamic>> orders, Set<String> haveRecord) =>
      orders.where((o) {
        final id = o['id']?.toString() ?? '';
        return id.isNotEmpty &&
            !haveRecord.contains(id) &&
            (_isDeliveredOrder(o) || _isFailedOrder(o));
      }).length;

  /// Copies the delivery details that older deliveries left on the ORDER into
  /// their own `deliveries` record, with a tracking number. Returns how many
  /// records were created. Orders that already have a record are skipped, so
  /// pressing it twice does no harm.
  static Future<int> moveToDeliveries(
      List<Map<String, dynamic>> orders,
      Set<String> haveRecord,
      ) async {
    final db = FirebaseFirestore.instance;
    int moved = 0;
    for (final o in orders) {
      final id = o['id']?.toString() ?? '';
      if (id.isEmpty || haveRecord.contains(id)) continue;
      final delivered = _isDeliveredOrder(o);
      if (!delivered && !_isFailedOrder(o)) continue;

      final ref = _col.doc(id);
      if ((await ref.get()).exists) continue;

      final courier = _first(o, ['courierName', 'driverName']);
      final attempts = o['deliveryAttempts'] is List
          ? List<dynamic>.from(o['deliveryAttempts'] as List)
          : <dynamic>[];
      final data = <String, dynamic>{
        ..._snapshotOf(o),
        'status': delivered ? 'delivered' : 'failed',
        'trackingNumber': trackingNumberFor(id),
        'migratedFromOrder': true,
        if (courier.isNotEmpty) 'courierName': courier,
        'attemptCount': (o['deliveryAttemptCount'] is num)
            ? (o['deliveryAttemptCount'] as num).toInt()
            : 1,
        if (attempts.isNotEmpty) 'attempts': attempts,
        'createdAt': FieldValue.serverTimestamp(),
        'updatedAt': FieldValue.serverTimestamp(),
      };
      if (delivered) {
        final at = o['podTimestamp'] ?? o['deliveredAt'];
        if (at != null) data['deliveredAt'] = at;
        data['receivedBy'] = _first(o, ['podRecipient', 'recipientName']);
        data['notes'] = _first(o, ['deliveryNotes']);
        data['proofPhoto'] = _first(o, ['proofOfDeliveryPhoto', 'podPhotoUrl', 'deliveryPhoto']);
        if (o['deliveredLat'] != null) data['deliveredLat'] = o['deliveredLat'];
        if (o['deliveredLng'] != null) data['deliveredLng'] = o['deliveredLng'];
      } else {
        if (o['failedAt'] != null) data['failedAt'] = o['failedAt'];
        data['failedReason'] = _first(o, ['failedReason']);
        data['failedNotes'] = _first(o, ['failedNotes']);
        data['failedPhoto'] = _first(o, ['failedPhoto']);
        if (o['failedLat'] != null) data['failedLat'] = o['failedLat'];
        if (o['failedLng'] != null) data['failedLng'] = o['failedLng'];
      }

      // Record + the order's tracking number together: both or neither.
      final batch = db.batch();
      batch.set(ref, data);
      batch.update(db.collection('orders').doc(id),
          {'trackingNumber': data['trackingNumber']});
      await batch.commit();
      moved++;
    }
    return moved;
  }

  /// UNDO: deletes every record created by [moveToDeliveries]
  /// (`migratedFromOrder == true`) and removes the tracking number the move put
  /// on those orders. Deliveries the riders made themselves are NOT touched.
  /// Returns how many records were removed.
  static Future<int> undoMove() async {
    final db = FirebaseFirestore.instance;
    final snap = await _col.where('migratedFromOrder', isEqualTo: true).get();
    int removed = 0;
    for (final doc in snap.docs) {
      final batch = db.batch();
      batch.delete(doc.reference);
      batch.update(db.collection('orders').doc(doc.id),
          {'trackingNumber': FieldValue.delete()});
      try {
        await batch.commit();
        removed++;
      } catch (e) {
        // e.g. the order was deleted meanwhile: remove just the record.
        try {
          await doc.reference.delete();
          removed++;
        } catch (e2) {
          debugPrint('DeliveryService.undoMove ${doc.id}: $e2');
        }
      }
    }
    return removed;
  }
}