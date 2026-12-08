import 'dart:math';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'voucher.dart';

/// The Rewards Catalog bottom sheet, shared by the Profile page and the
/// checkout, so both always look and behave the same.

/// What the customer chose in the sheet.
class RewardPick {
  final Voucher? voucher; // null = "remove the applied voucher"
  final String name;
  const RewardPick(this.voucher, this.name);
}

/// "20% Off Voucher": the one place this title is built.
String rewardTitle(int discount) => '$discount% Off Voucher';

/// Opens the catalog. Returns null if the customer just closed it.
///  - atCheckout: also lists vouchers they already own (without codes).
///  - appliedCode: the voucher currently on this order, if any.
///  - orderSubtotal: items total of this checkout (null outside checkout).
Future<RewardPick?> showRewardCatalog(
  BuildContext context, {
  required String customerId,
  bool atCheckout = false,
  String? appliedCode,
  double? orderSubtotal,
}) {
  return showModalBottomSheet<RewardPick>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => _RewardCatalogSheet(
      customerId: customerId,
      atCheckout: atCheckout,
      appliedCode: appliedCode,
      orderSubtotal: orderSubtotal,
    ),
  );
}

/// One redeemable reward, built from a document in the `promos` collection.
/// It deliberately has NO promo_code field, so the code can't be shown.
class _CatalogReward {
  final String id; // the promo document id
  final String name;
  final String desc;
  final int cost;
  final double requiredSpend; // minimum items total in ONE order (0 = none)

  const _CatalogReward({
    required this.id,
    required this.name,
    required this.desc,
    required this.cost,
    required this.requiredSpend,
  });
}

/// Reads a number that may be stored as a number, as text, or not at all.
double _toAmount(dynamic raw) => double.tryParse('${raw ?? ''}') ?? 0;

/// "₱2,000" or "₱1,999.50"
String _peso(double v) {
  final plain = v.toStringAsFixed(v % 1 == 0 ? 0 : 2);
  // Puts a comma before every group of three digits.
  return '₱${plain.replaceAll(RegExp(r'\B(?=(\d{3})+(?!\d))'), ',')}';
}

/// Keeps only promos that have a points cost and have not expired,
/// cheapest first.
List<_CatalogReward> _rewardsFromDocs(List<QueryDocumentSnapshot> docs) {
  final rewards = <_CatalogReward>[];

  for (final doc in docs) {
    final data = doc.data() as Map<String, dynamic>;
    final cost = (data['points_cost'] as num? ?? 0).toInt();
    final discount = (data['discount_percentage'] as num? ?? 0).toInt();

    if (cost <= 0 || discount <= 0) continue; // not meant for the catalog
    if (isPromoExpired(data['expiry_date'])) continue; // already expired

    final expiry = data['expiry_date'];
    rewards.add(_CatalogReward(
      id: doc.id,
      name: rewardTitle(discount),
      desc: expiry is String && expiry.isNotEmpty
          ? 'Get $discount% off your next bouquet purchase. Valid until $expiry.'
          : 'Get $discount% off your next bouquet purchase.',
      cost: cost,
      requiredSpend: _toAmount(data['required_spend']),
    ));
  }

  rewards.sort((a, b) => a.cost.compareTo(b.cost));
  return rewards;
}

/// Random coupon code like BLOOM-K7QM-X2PD. Skips look-alike characters
/// (0/O, 1/I) so staff can read it aloud without mistakes.
String _generateRedemptionCode() {
  const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  final random = Random.secure();
  final part =
      List.generate(8, (_) => chars[random.nextInt(chars.length)]).join();
  return 'BLOOM-${part.substring(0, 4)}-${part.substring(4)}';
}

/// Spends points and creates the voucher in ONE all-or-nothing transaction.
/// Throws an Exception with a customer-friendly message on failure.
Future<Voucher> _redeemPromo(
    String customerId, String promoId, double? orderSubtotal) async {
  final db = FirebaseFirestore.instance;
  final customerRef = db.collection('customers').doc(customerId);
  final promoRef = db.collection('promos').doc(promoId);

  // The coupon code doubles as the redemption document id.
  final code = _generateRedemptionCode();
  final redemptionRef = db.collection('redemptions').doc(code);
  var percent = 0;
  var minSpend = 0.0;

  await db.runTransaction((tx) async {
    // 1. Read the current truth INSIDE the transaction.
    final customerSnap = await tx.get(customerRef);
    final promoSnap = await tx.get(promoRef);

    if (!customerSnap.exists) {
      throw Exception('Your account could not be found. Please try again.');
    }
    if (!promoSnap.exists) {
      throw Exception('This reward is no longer available.');
    }

    final promo = promoSnap.data() as Map<String, dynamic>;
    final cost = (promo['points_cost'] as num? ?? 0).toInt();
    final discount = (promo['discount_percentage'] as num? ?? 0).toInt();

    if (cost <= 0 || discount <= 0) {
      throw Exception('This reward is no longer available.');
    }
    if (isPromoExpired(promo['expiry_date'])) {
      throw Exception('This reward has expired.');
    }
    // Checked again here, in case staff raised the amount a moment ago.
    final requiredSpend = _toAmount(promo['required_spend']);
    if (orderSubtotal != null && orderSubtotal < requiredSpend) {
      throw Exception(
          'Add ${_peso(requiredSpend - orderSubtotal)} more to this order to use this reward.');
    }

    final points =
        ((customerSnap.data() as Map<String, dynamic>)['points'] as num? ?? 0)
            .toInt();
    if (points < cost) {
      throw Exception('Not enough points. You need $cost but have $points.');
    }

    // 2. Take the points...
    tx.update(customerRef, {'points': points - cost});

    // 3. ...and save the voucher. Both writes succeed together or not at all.
    tx.set(redemptionRef, {
      'customerId': customerId,
      'promoId': promoId,
      'rewardName': rewardTitle(discount),
      'costPoints': cost,
      'discountPercentage': discount,
      'code': code,
      'status': 'active',
      'redeemedAt': FieldValue.serverTimestamp(),
      if (promo['expiry_date'] is String) 'validUntil': promo['expiry_date'],
    });
    percent = discount;
    minSpend = requiredSpend;
  });

  return Voucher(
      code: code, discountPercentage: percent, minSpend: minSpend);
}

class _RewardCatalogSheet extends StatefulWidget {
  final String customerId;
  final bool atCheckout;
  final String? appliedCode;
  final double? orderSubtotal;

  const _RewardCatalogSheet({
    required this.customerId,
    required this.atCheckout,
    required this.appliedCode,
    required this.orderSubtotal,
  });

  @override
  State<_RewardCatalogSheet> createState() => _RewardCatalogSheetState();
}

class _RewardCatalogSheetState extends State<_RewardCatalogSheet> {
  static const Color _amber = Color(0xFFF59E0B);

  // Created once, so rebuilding the sheet doesn't reconnect to Firestore.
  late final Stream<DocumentSnapshot<Map<String, dynamic>>> _customer;
  late final Stream<QuerySnapshot> _promos;
  late final Stream<List<Voucher>> _owned;

  String? _redeemingId; // reward being redeemed right now
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    final db = FirebaseFirestore.instance;
    _customer = db.collection('customers').doc(widget.customerId).snapshots();
    _promos = db
        .collection('promos')
        .where('points_cost', isGreaterThan: 0)
        .snapshots();
    _owned = widget.atCheckout
        ? Voucher.watchActive(widget.customerId)
        : Stream.value(const <Voucher>[]);
  }

  Future<void> _onRedeem(_CatalogReward reward) async {
    // Spending points can't be undone, so confirm first.
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text('Confirm Redemption'),
        content: Text(widget.atCheckout
            ? 'Spend ${reward.cost} points on "${reward.name}" and apply it to this order? If you don\'t finish the order, the voucher stays saved for later.'
            : 'Spend ${reward.cost} points on "${reward.name}"?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('CANCEL'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            style: ElevatedButton.styleFrom(backgroundColor: _amber),
            child: const Text('REDEEM', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _redeemingId = reward.id;
      _errorMessage = null;
    });

    try {
      final voucher = await _redeemPromo(
          widget.customerId, reward.id, widget.orderSubtotal);
      // Close the sheet and hand the new voucher back to whoever opened it.
      if (mounted) Navigator.pop(context, RewardPick(voucher, reward.name));
    } catch (e) {
      debugPrint('Redeem failed: $e');
      if (mounted) {
        setState(() {
          _redeemingId = null;
          _errorMessage = e.toString().replaceFirst('Exception: ', '');
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Container(
      height: MediaQuery.of(context).size.height * 0.75,
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF1E1E1E) : Colors.white,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
      child: StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
        stream: _customer,
        builder: (context, customerSnap) {
          // Live points: the badge drops as soon as points are spent.
          final points =
              (customerSnap.data?.data()?['points'] as num? ?? 0).toInt();

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.grey[400],
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 20),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'REWARDS CATALOG',
                      style: GoogleFonts.inter(
                        fontSize: 18,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 1.0,
                        color: _amber,
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 6),
                    decoration: BoxDecoration(
                      color: _amber.withOpacity(0.1),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      '$points Points',
                      style: const TextStyle(
                          color: _amber,
                          fontWeight: FontWeight.bold,
                          fontSize: 13),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                widget.atCheckout
                    ? 'Choose one reward for this order.'
                    : 'Redeem your accumulated Bloom Points for discount vouchers on your next bouquet.',
                style: const TextStyle(color: Colors.grey, fontSize: 13),
              ),
              const SizedBox(height: 16),

              // Red message box when a redemption fails
              if (_errorMessage != null)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 12),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.redAccent.withOpacity(0.1),
                    borderRadius: BorderRadius.circular(12),
                    border:
                        Border.all(color: Colors.redAccent.withOpacity(0.3)),
                  ),
                  child: Text(
                    _errorMessage!,
                    style: const TextStyle(
                        color: Colors.redAccent,
                        fontSize: 12,
                        fontWeight: FontWeight.w600),
                  ),
                ),

              Expanded(child: _buildList(points)),
            ],
          );
        },
      ),
    );
  }

  Widget _buildList(int points) {
    return StreamBuilder<List<Voucher>>(
      stream: _owned,
      builder: (context, ownedSnap) {
        final owned = ownedSnap.data ?? const <Voucher>[];

        // Live list: when staff add, edit, or delete a promo on the web,
        // this list updates by itself.
        return StreamBuilder<QuerySnapshot>(
          stream: _promos,
          builder: (context, snapshot) {
            if (snapshot.connectionState == ConnectionState.waiting &&
                !snapshot.hasData) {
              return const Center(
                  child: CircularProgressIndicator(color: _amber));
            }
            if (snapshot.hasError) {
              return Center(
                child: Text(
                  'Could not load rewards.\n${snapshot.error}',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.grey, fontSize: 12),
                ),
              );
            }

            final rewards = _rewardsFromDocs(snapshot.data?.docs ?? []);

            if (rewards.isEmpty && owned.isEmpty) {
              return const Center(
                child: Text(
                  'No rewards available right now.\nCheck back soon!',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.grey),
                ),
              );
            }

            return ListView(
              children: [
                // Vouchers already paid for. No codes are shown.
                for (final v in owned)
                  _card(
                    title: rewardTitle(v.discountPercentage),
                    desc: 'Already redeemed. No points needed.',
                    footer: v.code == widget.appliedCode
                        ? 'Applied to this order'
                        : _meetsMinimum(v.minSpend)
                            ? 'Ready to use'
                            : _shortfall(v.minSpend),
                    enabled: _meetsMinimum(v.minSpend) && _redeemingId == null,
                    buttonLabel:
                        v.code == widget.appliedCode ? 'REMOVE' : 'USE',
                    onPressed: () => Navigator.pop(
                      context,
                      v.code == widget.appliedCode
                          ? const RewardPick(null, '')
                          : RewardPick(v, rewardTitle(v.discountPercentage)),
                    ),
                  ),
                // Rewards that cost points (some also need a minimum order).
                for (final r in rewards)
                  _card(
                    title: r.name,
                    desc: r.desc,
                    footer: _footerFor(r),
                    enabled: points >= r.cost &&
                        _meetsMinimum(r.requiredSpend) &&
                        _redeemingId == null,
                    buttonLabel:
                        _meetsMinimum(r.requiredSpend) ? 'REDEEM' : 'LOCKED',
                    busy: _redeemingId == r.id,
                    onPressed: () => _onRedeem(r),
                  ),
              ],
            );
          },
        );
      },
    );
  }

  /// True when this order is big enough. Outside checkout there is no order
  /// yet, so nothing is locked: the minimum is checked at checkout.
  bool _meetsMinimum(double minSpend) {
    final subtotal = widget.orderSubtotal;
    return minSpend <= 0 || subtotal == null || subtotal >= minSpend;
  }

  String _shortfall(double minSpend) =>
      'Add ${_peso(minSpend - (widget.orderSubtotal ?? 0))} more to use this';

  /// The lines at the bottom of a reward card: points, then the minimum
  /// order (if any) and whether this checkout reaches it.
  String _footerFor(_CatalogReward r) {
    final points = '${r.cost} Points Required';
    if (r.requiredSpend <= 0) return points;
    final lines = '$points\nMin spend: ${_peso(r.requiredSpend)}';
    if (widget.orderSubtotal == null) return lines;
    return _meetsMinimum(r.requiredSpend)
        ? '$lines\nThis order qualifies'
        : '$lines\n${_shortfall(r.requiredSpend)}';
  }

  Widget _card({
    required String title,
    required String desc,
    required String footer,
    required bool enabled,
    required String buttonLabel,
    required VoidCallback onPressed,
    bool busy = false,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(
            color: isDark ? Colors.grey[800]! : Colors.grey[200]!, width: 1),
      ),
      color: isDark ? const Color(0xFF2A2A2A) : Colors.grey[50]!,
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: enabled
                    ? _amber.withOpacity(0.1)
                    : Colors.grey.withOpacity(0.1),
                shape: BoxShape.circle,
              ),
              child: Icon(Icons.local_activity_outlined,
                  color: enabled ? _amber : Colors.grey, size: 24),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 14,
                      color: isDark ? Colors.white : Colors.black87,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(desc,
                      style: TextStyle(fontSize: 11, color: Colors.grey[600])),
                  const SizedBox(height: 8),
                  Text(
                    footer,
                    style: TextStyle(
                      fontSize: 12,
                      color: enabled ? const Color(0xFF7B79F2) : Colors.grey,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            ElevatedButton(
              onPressed: enabled ? onPressed : null,
              style: ElevatedButton.styleFrom(
                backgroundColor: _amber,
                disabledBackgroundColor: Colors.grey[300],
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12)),
                elevation: 0,
              ),
              child: busy
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: Colors.white))
                  : Text(
                      buttonLabel,
                      style: TextStyle(
                        color: enabled ? Colors.white : Colors.grey[600],
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
