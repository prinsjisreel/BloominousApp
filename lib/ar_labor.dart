import 'package:cloud_firestore/cloud_firestore.dart';

/// What the labor rule decided for one bouquet.
class ArLaborResult {
  final double laborCost; // 0 when no labor is charged
  final String? season; // the season's name, or null on regular days

  const ArLaborResult(this.laborCost, this.season);
  static const ArLaborResult none = ArLaborResult(0, null);
}

/// AR bouquet labor cost, set by the owner on the website (labor_settings.php)
/// and stored in ONE Firestore document: settings/labor_config.
///
/// SHARED WEB + APP CONTRACT: the same formula runs on the server in
/// includes/ar_labor.php, which is the one that really charges the order.
/// This copy only SHOWS the labor in the builder, so the customer sees the
/// same total the server will charge.
///
///   1. Find the season that contains today's date (Manila). None -> use the
///      default row (defaultLaborCost / defaultMinOrder).
///   2. Flowers subtotal below that row's minOrder -> no labor.
///   3. Otherwise labor = that row's laborCost.
///
/// Field names: defaultLaborCost, defaultMinOrder,
/// seasons[{name, start 'yyyy-MM-dd', end, yearly, laborCost, minOrder}].
class ArLabor {
  /// Live stream of the owner's rules: the builder redraws by itself when the
  /// owner saves new ones. A missing document or an error just means "no rules".
  static Stream<Map<String, dynamic>?> watch() {
    return FirebaseFirestore.instance
        .collection('settings')
        .doc('labor_config')
        .snapshots()
        .map<Map<String, dynamic>?>((doc) => doc.data())
        .handleError((_) {});
  }

  /// Manila "today" as 'yyyy-MM-dd' (the Philippines is always UTC+8).
  static String manilaToday([DateTime? now]) {
    final m = (now ?? DateTime.now()).toUtc().add(const Duration(hours: 8));
    return '${m.year.toString().padLeft(4, '0')}-${m.month.toString().padLeft(2, '0')}-${m.day.toString().padLeft(2, '0')}';
  }

  static double _num(dynamic v) => v is num ? v.toDouble() : (double.tryParse('$v') ?? 0);

  static bool _validDate(String s) => RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(s);

  // Is 'MM-DD' inside start..end? Also works for ranges that wrap past New Year.
  static bool _yearlyContains(String mmdd, String start, String end) {
    if (start.compareTo(end) <= 0) {
      return mmdd.compareTo(start) >= 0 && mmdd.compareTo(end) <= 0;
    }
    return mmdd.compareTo(start) >= 0 || mmdd.compareTo(end) <= 0;
  }

  static bool _seasonMatches(Map season, String today) {
    final start = '${season['start'] ?? ''}';
    final end = '${season['end'] ?? ''}';
    if (!_validDate(start) || !_validDate(end)) return false;
    if (season['yearly'] == true) {
      return _yearlyContains(today.substring(5), start.substring(5), end.substring(5));
    }
    return today.compareTo(start) >= 0 && today.compareTo(end) <= 0;
  }

  /// The labor for a bouquet whose FLOWERS cost [flowersSubtotal].
  static ArLaborResult compute(Map<String, dynamic>? config, double flowersSubtotal, {DateTime? now}) {
    if (config == null) return ArLaborResult.none;

    var laborCost = _num(config['defaultLaborCost']);
    var minOrder = _num(config['defaultMinOrder']);
    String? seasonName;

    final seasons = config['seasons'];
    if (seasons is List) {
      final today = manilaToday(now);
      for (final s in seasons) {
        if (s is Map && _seasonMatches(s, today)) {
          laborCost = _num(s['laborCost']);
          minOrder = _num(s['minOrder']);
          final name = '${s['name'] ?? ''}'.trim();
          seasonName = name.isEmpty ? 'Season' : name;
          break; // the first matching season wins
        }
      }
    }

    if (laborCost <= 0 || flowersSubtotal + 0.009 < minOrder) {
      return ArLaborResult(0, seasonName);
    }
    return ArLaborResult(double.parse(laborCost.toStringAsFixed(2)), seasonName);
  }
}
