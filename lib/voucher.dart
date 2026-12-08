import 'package:cloud_firestore/cloud_firestore.dart';

/// True when a promo/voucher date ("yyyy-MM-dd" from the web form) is in the
/// past. It stays valid through the END of that day. A missing or unreadable
/// date counts as "not expired".
bool isPromoExpired(dynamic rawExpiry) {
  if (rawExpiry is! String) return false;
  final parsed = DateTime.tryParse(rawExpiry);
  if (parsed == null) return false;
  final endOfDay = DateTime(parsed.year, parsed.month, parsed.day, 23, 59, 59);
  return DateTime.now().isAfter(endOfDay);
}

/// A reward the customer already paid for with points and has not used yet
/// (a document in `redemptions`).
class Voucher {
  /// Master switch for using vouchers at checkout.
  /// KEEP THIS false until submit_order.php applies the discount too,
  /// otherwise the app would show a lower total than the customer is charged.
  static final bool checkoutEnabled = true;

  /// The voucher just redeemed from the Profile page. Checkout applies it by
  /// itself. Kept only while the app is open; cleared after an order.
  static String? pendingCode;

  final String code; // also the redemption document id
  final int discountPercentage;

  /// Smallest items total ONE order needs before this voucher works (0 = none).
  final double minSpend;

  const Voucher({
    required this.code,
    required this.discountPercentage,
    this.minSpend = 0,
  });

  /// True when an order with this items total may use the voucher.
  bool allows(double itemsSubtotal) => itemsSubtotal >= minSpend;

  /// Reads the minimum from the promo the voucher came from. If it can't be
  /// read, returns 0: the server still checks it when the order is placed.
  static Future<double> _minSpendFor(dynamic promoId) async {
    if (promoId is! String || promoId.isEmpty) return 0;
    try {
      final promo = await FirebaseFirestore.instance
          .collection('promos')
          .doc(promoId)
          .get();
      return double.tryParse('${promo.data()?['required_spend'] ?? ''}') ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// Peso amount taken off [subtotal], rounded to centavos.
  /// The delivery fee is never discounted.
  double discountFor(double subtotal) =>
      (subtotal * discountPercentage).round() / 100;

  /// Live list of this customer's usable vouchers, biggest discount first.
  static Stream<List<Voucher>> watchActive(String customerId) {
    return FirebaseFirestore.instance
        .collection('redemptions')
        .where('customerId', isEqualTo: customerId)
        .where('status', isEqualTo: 'active')
        .snapshots()
        .asyncMap((snapshot) async {
      final vouchers = <Voucher>[];
      for (final doc in snapshot.docs) {
        final data = doc.data();
        final percent = (data['discountPercentage'] as num? ?? 0).toInt();
        if (percent <= 0 || percent > 100) continue; // unusable value
        if (isPromoExpired(data['validUntil'])) continue;
        vouchers.add(Voucher(
          code: doc.id,
          discountPercentage: percent,
          minSpend: await _minSpendFor(data['promoId']),
        ));
      }
      vouchers.sort(
          (a, b) => b.discountPercentage.compareTo(a.discountPercentage));
      return vouchers;
    });
  }
}
