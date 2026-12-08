/// The delivery fee rule the owner sets on the website ("Labor & Delivery Fee"
/// page). It lives in the SAME Firestore document as the AR labor rules,
/// settings/labor_config, and applies to EVERY delivery order.
///
/// SHARED WEB + APP CONTRACT (the website's checkout.php computeDeliveryFee()
/// uses the same formula):
///   rate = deliveryFeeMin   (the "Minimum Fee" is charged PER KILOMETRE;
///                            if it is 0, deliveryFeePerKm is the rate instead)
///   fee  = max(km, 1) x rate   (a trip is billed at least 1 km)
///   never above deliveryFeeMax   (0 = no maximum)
///
/// When nothing is saved yet the rule is the old one: PHP 1 per km, no minimum,
/// no maximum.
class DeliveryFeeRule {
  final double perKm;
  final double min;
  final double max; // 0 = no maximum

  const DeliveryFeeRule({this.perKm = 1.0, this.min = 0, this.max = 0});

  static const DeliveryFeeRule standard = DeliveryFeeRule();

  static double _num(dynamic v, double fallback) {
    if (v is num) return v.toDouble();
    return double.tryParse('$v') ?? fallback;
  }

  /// Builds the rule from the saved document (null / missing fields = defaults).
  factory DeliveryFeeRule.fromConfig(Map<String, dynamic>? config) {
    if (config == null) return standard;
    final perKm = _num(config['deliveryFeePerKm'], 1.0);
    final min = _num(config['deliveryFeeMin'], 0).clamp(0, double.infinity).toDouble();
    var max = _num(config['deliveryFeeMax'], 0).clamp(0, double.infinity).toDouble();
    // A broken rule (max below min) can never charge less than the minimum.
    if (max > 0 && max < min) max = min;
    return DeliveryFeeRule(perKm: perKm < 0 ? 1.0 : perKm, min: min, max: max);
  }

  /// The fee for a trip of [km] kilometres, rounded to centavos.
  double feeFor(double km) {
    // The minimum fee doubles as the price per designated km (min 1 km billed).
    final rate = min > 0 ? min : perKm;
    final billableKm = min > 0 && km < 1 ? 1.0 : km;
    var fee = billableKm * rate;
    if (max > 0 && fee > max) fee = max;
    return double.parse(fee.toStringAsFixed(2));
  }

  /// "1" or "1.50": the per-km price as shown in the order summary.
  String get perKmText => perKm == perKm.roundToDouble() ? perKm.toStringAsFixed(0) : perKm.toStringAsFixed(2);
}
