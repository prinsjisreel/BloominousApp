import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// Works out where each branch REALLY is, so "nearest branch" is measured from
/// the right place.
///
/// A branch document may have a missing pin (no latitude / longitude), a 0/0
/// pin, or the SAME pin as another branch (for example both saved with the
/// default point). Measuring from such a pin makes every branch look equally
/// far, and whichever branch comes first in the list "wins". So:
///
///   1. a saved pin is trusted only when it is present, not 0/0, and not
///      shared with another branch;
///   2. otherwise the branch ADDRESS is looked up on OpenStreetMap (the same
///      service Manage Branches uses), trying simpler versions of the address
///      ("without the business name", then just "town province");
///   3. if that also fails, a suspicious saved pin is used as a last resort
///      (better than blocking the checkout); a branch with no position at all
///      is left out.
///
/// Lookups are cached for the whole app session, so the checkout only waits
/// the first time.
class BranchLocator {
  BranchLocator._();

  // branch id -> [lat, lng] found from the branch address.
  static final Map<String, List<double>> _estimated = {};
  // Branches whose address could not be found (not retried on every call).
  static final Set<String> _failed = {};

  static bool _hasPosition(Map<String, dynamic> b) {
    final la = (b['latitude'] as num?)?.toDouble();
    final lo = (b['longitude'] as num?)?.toDouble();
    return la != null && lo != null && !(la == 0 && lo == 0);
  }

  static String _key(Map<String, dynamic> b) =>
      '${(b['latitude'] as num).toDouble().toStringAsFixed(4)},'
          '${(b['longitude'] as num).toDouble().toStringAsFixed(4)}';

  /// Returns the branches that can be measured, each with a usable
  /// `latitude` / `longitude` (numbers) and `positionEstimated` (true when the
  /// position came from the address instead of the saved pin).
  static Future<List<Map<String, dynamic>>> resolve(
      List<Map<String, dynamic>> branches) async {
    // How many branches share each saved pin.
    final shared = <String, int>{};
    for (final b in branches) {
      if (_hasPosition(b)) shared[_key(b)] = (shared[_key(b)] ?? 0) + 1;
    }

    var lookups = 0;
    for (final b in branches) {
      final id = (b['id'] ?? '').toString();
      final trusted = _hasPosition(b) && (shared[_key(b)] ?? 0) == 1;
      if (trusted || _estimated.containsKey(id) || _failed.contains(id)) continue;
      final address = (b['address'] ?? b['location'] ?? '').toString();
      if (address.trim().isEmpty) {
        _failed.add(id);
        continue;
      }
      if (lookups > 0) {
        await Future.delayed(const Duration(milliseconds: 1100)); // Nominatim: 1 request/second
      }
      lookups++;
      final found = await _geocode(address);
      if (found != null) {
        _estimated[id] = found;
      } else {
        _failed.add(id);
      }
    }

    final out = <Map<String, dynamic>>[];
    for (final b in branches) {
      final id = (b['id'] ?? '').toString();
      final trusted = _hasPosition(b) && (shared[_key(b)] ?? 0) == 1;
      final estimate = _estimated[id];
      if (trusted) {
        out.add({...b, 'positionEstimated': false});
      } else if (estimate != null) {
        out.add({...b, 'latitude': estimate[0], 'longitude': estimate[1], 'positionEstimated': true});
      } else if (_hasPosition(b)) {
        // Address could not be found: keep the saved (suspect) pin as a last resort.
        out.add({...b, 'positionEstimated': false});
      }
      // No position at all: left out, it cannot be measured.
    }
    return out;
  }

  static Future<List<double>?> _geocode(String address) async {
    final variants = _variants(address);
    for (var i = 0; i < variants.length; i++) {
      if (i > 0) await Future.delayed(const Duration(milliseconds: 1100));
      final found = await _search(variants[i]);
      if (found != null) {
        debugPrint('BranchLocator: located "$address" using "${variants[i]}" -> $found');
        return found;
      }
    }
    debugPrint('BranchLocator: could not locate "$address".');
    return null;
  }

  /// The address as written, then simpler versions (a very specific address
  /// often finds nothing). "Sta." / "Sto." are written out first.
  static List<String> _variants(String raw) {
    var clean = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    clean = clean
        .replaceAllMapped(RegExp(r'\bSta\.?(?=\s)', caseSensitive: false), (_) => 'Santa')
        .replaceAllMapped(RegExp(r'\bSto\.?(?=\s)', caseSensitive: false), (_) => 'Santo');
    final out = <String>[clean];

    final parts = clean
        .split(RegExp(r'\s[-–]\s|,'))
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty)
        .toList();
    if (parts.length > 1) out.add(parts.sublist(1).join(', '));

    final words = clean.replaceAll(',', ' ').split(' ').where((w) => w.isNotEmpty).toList();
    if (words.length >= 4) out.add(words.sublist(words.length - 3).join(' '));
    if (words.length >= 3) out.add(words.sublist(words.length - 2).join(' '));

    final seen = <String>{};
    return out.where((v) => v.length >= 5 && seen.add(v.toLowerCase())).take(4).toList();
  }

  static Future<List<double>?> _search(String query) async {
    try {
      final res = await http.get(
        Uri.parse('https://nominatim.openstreetmap.org/search?format=jsonv2&limit=1&countrycodes=ph&q=${Uri.encodeQueryComponent(query)}'),
        headers: {'Accept': 'application/json', 'User-Agent': 'BloominousApp/1.0'},
      ).timeout(const Duration(seconds: 8));
      if (res.statusCode != 200) return null;
      final data = jsonDecode(res.body);
      if (data is! List || data.isEmpty) return null;
      final lat = double.tryParse(data.first['lat'].toString());
      final lng = double.tryParse(data.first['lon'].toString());
      return (lat == null || lng == null) ? null : [lat, lng];
    } catch (e) {
      debugPrint('BranchLocator: lookup failed for "$query": $e');
      return null;
    }
  }
}