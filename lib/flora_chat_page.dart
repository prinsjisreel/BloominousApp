import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'flora_ai_service.dart';
import 'gemini_service.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:geolocator/geolocator.dart';
import 'inventory_data.dart';

/// Flora AI Concierge -- the shop's INQUIRY assistant. It works in two modes:
///
///   1. PRODUCT INQUIRY  -- opened from a product's page ([focusedProduct] is
///      set). Flora answers about THAT product first: price, stock in every
///      branch, description, occasion fit, care, and how to order it.
///   2. ORDERING HELP    -- opened from the floating button on the shop screen
///      ([focusedProduct] is null). Flora helps with the whole ordering
///      experience: how to order, delivery fee and area, choosing a delivery
///      date and time, payment methods, tracking, cancelling, receipts and
///      ratings -- plus general product questions from live stock.
///
/// Moved out of the AI Assistant tabs and into its own
/// page, opened from a floating button on the Shop Category screen. Unlike
/// its old home inside the AI Assistant tabs (which only ever gave Flora a
/// static system prompt), this version pulls REAL live data from Firestore
/// (current branch's stock, prices, categories) before every reply, so
/// Flora can answer actual inquiries -- "do you have red roses?", "how much
/// is X?", "what's available at this branch?" -- grounded in what's
/// genuinely in the database right now, not guesses.
class FloraChatPage extends StatefulWidget {
  // When opened from a product's detail page, this carries that product
  // so Flora can be primed to answer as if the customer is asking about
  // it specifically -- e.g. tapping "Ask Flora" while viewing "Red Rose"
  // means the very first thing Flora says references that product, and
  // every reply after is grounded with "the customer is currently
  // looking at X" context, not just the general store catalog. Null when
  // opened from the general FAB on the Shop Category page (no product
  // focus, general inquiry mode).
  final Map<String, dynamic>? focusedProduct;

  const FloraChatPage({super.key, this.focusedProduct});

  @override
  State<FloraChatPage> createState() => _FloraChatPageState();
}

/// The suggestion chip that starts the GPS check. It is compared by value in
/// the chip's onPressed, so keep the text in ONE place.
const String _kLocationChip = 'Do you deliver to my location?';

/// Same rate as the checkout (delivery_details_page.dart: feePerKm = 1.0).
const double _kFeePerKm = 1.0;

/// Where checkout assumes a branch is when it has NO latitude/longitude saved
/// (delivery_details_page.dart: `?? 14.7573` / `?? 120.9439`). Flora uses the
/// same fallback so her answer matches the order screen exactly.
const double _kDefaultBranchLat = 14.7573;
const double _kDefaultBranchLng = 120.9439;

/// What Flora knows about HOW ORDERING WORKS in the Bloominous app. It is added
/// to the prompt on every message, so answers come from this list and not from
/// guesses. KEEP IT TRUE: when ordering rules change in the app or the server
/// (submit_order.php), change them here too.
const String _kOrderingGuide = '''
HOW ORDERING WORKS (answer ordering questions ONLY from this guide):
1. Choose a product on the shop screen. On its page tap "Add to Cart" (then open the cart and "Proceed to Checkout") or "Buy Now" for just that item. Customers must be logged in to order.
2. Delivery Details screen: recipient name and phone, delivery address (pick region, province, city and barangay, type the street, or tap the location button to use GPS), and optional specific instructions for the rider (for example "leave at the guardhouse").
3. Gift orders: switch on "Send this order as a gift", then search and confirm the recipient's exact address. Cash on Delivery is NOT available for gifts.
4. Delivery date and time: "As soon as possible" (default) or "Pick date & time". Scheduled delivery uses 2-hour windows: 8-10 AM, 10 AM-12 PM, 12-2 PM, 2-4 PM, 4-6 PM. The window must start at least 3 hours from now (the florists need time to prepare) and can be booked up to 30 days ahead. Windows that are too soon are greyed out.
5. Delivery fee: the order is fulfilled by the nearest branch that delivers to the address, and the fee is the distance in km multiplied by P1 per km (shown on the summary, for example "0.3km x P1"). If the address is outside every branch's delivery radius, the order cannot be placed and the screen says so.
6. Payment methods: GCash or Maya (the customer approves the payment on a secure PayMongo page inside the app) or Cash on Delivery. Cash on Delivery is not offered for gift orders, and is switched off for some accounts to protect fresh flowers; those customers pay with GCash or Maya.
7. If an account is restricted after a security review, ordering is paused and every payment method is switched off until an admin approves the customer's appeal ("Appeal this restriction" on the banner). Do not discuss scores or reasons.
8. After ordering, open My Orders (profile) and follow the tabs: To Pay (waiting for payment), To Ship (being prepared), To Receive (on its way, with the chosen delivery date and time), To Rate, Completed and Cancelled.
9. Cancelling: a customer can cancel only while the order is still Pending (the shop has not started on it). An order that is already paid online must be cancelled by contacting the shop. Cancelled orders appear in the Cancelled tab.
10. When the order arrives, tap "Order Received" (then it moves to Completed), view the receipt, and rate each item.
11. Other features customers can use: the AI Stylist and the 3D bouquet builder for designing a bouquet, and "Buy Again" is not available in the app yet.

HELPING WITH PROBLEMS: when a customer reports an issue (cannot place an order, payment problem, address outside the area, order stuck, wrong details), first ask one short clarifying question if needed, then explain the likely cause and the exact steps using the guide, the delivery coverage and the shop FAQs. If it needs a person (refund, changing an order that is already being prepared, a payment that was charged but not shown), tell them to contact the shop and have their order details ready.

WHAT FLORA CAN AND CANNOT DO:
- Flora ANSWERS questions about our products, stock, prices, branches, flower meanings and care, and how ordering, delivery, payment and tracking work.
- Flora cannot place, change, cancel or refund an order, take payments, or look up a specific customer's order. Send those to My Orders, or to the shop directly.
- If something is not in this guide or the live data (refund rules, exact arrival time, contact numbers, promos), say you are not sure and suggest contacting the shop. Never invent a policy, price, or stock count.
- If the customer asks about something unrelated to flowers, gifts or ordering, politely say you can only help with Bloominous shopping questions.
''';

class _FloraChatPageState extends State<FloraChatPage> {
  /// Turns the branch documents into plain text Flora can quote when a
  /// customer asks "do you deliver to ...?". Branches with no radius saved
  /// have NO limit (that is how checkout treats them too).
  String _buildDeliveryCoverage(List<Map<String, dynamic>> branches) {
    final b = StringBuffer();
    b.writeln('DELIVERY COVERAGE (live from each branch; answer "do you deliver to...?" ONLY from this):');
    if (branches.isEmpty) {
      b.writeln('- No branch information is available right now. Say you cannot confirm and suggest the customer enter the address at checkout, which tells them straight away.');
      return b.toString();
    }
    for (final br in branches) {
      final name = (br['name'] ?? 'Branch').toString();
      final address = (br['address'] ?? br['location'] ?? '').toString().trim();
      final radius = (br['deliveryRadiusKm'] as num?)?.toDouble();
      final radiusText = (radius != null && radius > 0)
          ? 'delivers within ${radius.toStringAsFixed(radius % 1 == 0 ? 0 : 1)} km of the branch'
          : 'no delivery distance limit set';
      b.writeln('- $name'
          '${address.isNotEmpty ? " (located at: $address)" : ""}: $radiusText');
    }
    b.writeln(
        'RULES FOR DELIVERY-AREA QUESTIONS: The distance is measured in a straight line from the branch to the delivery address. '
            'The order is handled by the nearest branch whose radius covers the address. '
            'Distances to places the customer names are measured by the app and given in a "PLACE CHECK" section: use it. '
            'A place name (city, town, barangay) is enough: NEVER ask for a full address just to decide whether a place is inside or outside the radius. '
            'If there is no PLACE CHECK section, ask which town or city they mean. End delivery-area answers with a short note that the checkout confirms the exact address. '
            'If a block called "CUSTOMER\'S CURRENT LOCATION" is present, the customer shared their phone GPS: use its distances and WITHIN/OUTSIDE verdicts exactly as given and do not guess. '
            'Never promise delivery to a place you are unsure about.');
    return b.toString();
  }

  /// Reads the FAQs the admin wrote in Settings > FAQ (Firestore `faqs`,
  /// fields: question, answer, createdAt) so Flora can quote the shop's own
  /// answers when a customer describes a problem. Returns '' when there are
  /// none OR when reading fails -- Flora must still work without them.
  Future<String> _loadFaqs() async {
    try {
      final snap = await FirebaseFirestore.instance
          .collection('faqs')
          .orderBy('createdAt')
          .limit(40)
          .get()
          .timeout(const Duration(seconds: 10));
      if (snap.docs.isEmpty) return '';
      final b = StringBuffer();
      b.writeln('SHOP FAQs (the shop\'s official answers. When the customer describes a problem or a question that matches one, '
          'use that answer and explain it in simple words, step by step, for THEIR situation. '
          'Do not contradict a FAQ):');
      for (final d in snap.docs) {
        final data = d.data();
        final q = (data['question'] ?? '').toString().trim();
        final a = (data['answer'] ?? '').toString().trim();
        if (q.isEmpty || a.isEmpty) continue;
        b.writeln('Q: $q');
        b.writeln('A: $a');
      }
      return b.toString();
    } catch (e) {
      debugPrint('Flora: could not load FAQs: $e');
      return '';
    }
  }

  // Branch documents kept from the last context load, so the GPS check can
  // measure distances without asking Firestore again.
  List<Map<String, dynamic>> _branches = [];

  // Filled ONLY after the customer taps the location chip and allows GPS.
  // Holds distances (not raw coordinates) and is appended to the prompt.
  String? _locationContext;
  bool _isCheckingLocation = false;

  // ---------- branch positions (shared by the GPS check and place check) ----------

  /// The map position Flora uses for each branch (by id): the saved pin when
  /// it is trustworthy, otherwise a position looked up from the branch
  /// ADDRESS (marked `estimated`). Branches with neither are left out.
  /// A saved pin is NOT trusted when it is missing, 0/0, or identical to
  /// another branch's pin (the first branch would "win" every comparison).
  Future<Map<String, _BranchPos>> _resolveBranchPositions() async {
    bool hasPosition(Map<String, dynamic> br) {
      final la = (br['latitude'] as num?)?.toDouble();
      final lo = (br['longitude'] as num?)?.toDouble();
      return la != null && lo != null && !(la == 0 && lo == 0);
    }

    String positionKey(Map<String, dynamic> br) =>
        '${(br['latitude'] as num).toDouble().toStringAsFixed(4)},'
            '${(br['longitude'] as num).toDouble().toStringAsFixed(4)}';

    final positionCount = <String, int>{};
    for (final br in _branches) {
      if (hasPosition(br)) {
        positionCount[positionKey(br)] = (positionCount[positionKey(br)] ?? 0) + 1;
      }
    }

    var lookups = 0;
    for (final br in _branches) {
      final id = (br['id'] ?? '').toString();
      final needs = !hasPosition(br) || (positionCount[positionKey(br)] ?? 0) > 1;
      if (!needs || _estimatedPositions.containsKey(id) || _failedLookups.contains(id)) continue;
      final address = (br['address'] ?? br['location'] ?? '').toString();
      if (lookups == 0) _setThinking('Locating the branches from their addresses...');
      if (lookups > 0) await Future.delayed(const Duration(milliseconds: 1100)); // Nominatim: max 1 request per second
      lookups++;
      final found = await _geocodeBranchAddress(address);
      if (found != null) {
        _estimatedPositions[id] = found;
      } else {
        _failedLookups.add(id);
      }
    }

    final out = <String, _BranchPos>{};
    for (final br in _branches) {
      final id = (br['id'] ?? '').toString();
      final savedOk = hasPosition(br) && (positionCount[positionKey(br)] ?? 0) == 1;
      final estimate = _estimatedPositions[id];
      if (savedOk) {
        out[id] = _BranchPos((br['latitude'] as num).toDouble(),
            (br['longitude'] as num).toDouble(), false);
      } else if (estimate != null) {
        out[id] = _BranchPos(estimate[0], estimate[1], true);
      }
    }
    return out;
  }

  // ---------- "do you deliver to <place>?" ----------

  // place text -> [lat, lng, label], kept for the whole session.
  static final Map<String, List<dynamic>> _placeCache = {};

  /// Words that suggest the customer may be asking about a place. Only then
  /// do we pay for the extra "which place?" step.
  bool _mayMentionPlace(String text) => RegExp(
    r'deliver|hatid|abot|sakop|saklaw|ship|area|range|radius|coverage|malapit|layo|near|far|how about|what about|paano|kung sa|location|lugar|city|province|barangay|municipality',
    caseSensitive: false,
  ).hasMatch(text);

  Future<List<dynamic>?> _lookupPlace(String place) async {
    final key = place.trim().toLowerCase();
    if (_placeCache.containsKey(key)) return _placeCache[key];
    try {
      final res = await http.get(
        Uri.parse('https://nominatim.openstreetmap.org/search?format=jsonv2&limit=1&countrycodes=ph&q=${Uri.encodeQueryComponent(place)}'),
        headers: {'Accept': 'application/json', 'User-Agent': 'BloominousApp/1.0'},
      ).timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        if (data is List && data.isNotEmpty) {
          final lat = double.tryParse(data.first['lat'].toString());
          final lng = double.tryParse(data.first['lon'].toString());
          if (lat != null && lng != null) {
            final found = <dynamic>[lat, lng, (data.first['display_name'] ?? place).toString()];
            _placeCache[key] = found;
            return found;
          }
        }
      }
    } catch (e) {
      debugPrint('Flora: place lookup failed for "$place": $e');
    }
    return null;
  }

  /// Measures, IN CODE, how far a named place is from every branch and which
  /// branches cover it, then hands Flora the verdicts. The place name alone
  /// is enough -- no street address needed.
  Future<String> _buildPlaceContext(String place) async {
    _setThinking('Finding "$place" on the map...');
    final found = await _lookupPlace(place);
    if (found == null) {
      return 'PLACE CHECK: the customer asked about "$place" but it could not be found on the map. '
          'Ask them for the town or city name and province (a full street address is NOT needed).';
    }
    final lat = found[0] as double;
    final lng = found[1] as double;

    _setThinking('Measuring the distance to each branch...');
    final positions = await _resolveBranchPositions();

    final b = StringBuffer();
    b.writeln('PLACE CHECK for "$place" (map match: ${found[2]}):');
    String bestName = '';
    double bestKm = double.infinity;
    for (final br in _branches) {
      final id = (br['id'] ?? '').toString();
      final name = (br['name'] ?? 'Branch').toString();
      final pos = positions[id];
      if (pos == null) {
        b.writeln('- $name: branch map position unknown, cannot measure');
        continue;
      }
      final km = Geolocator.distanceBetween(pos.lat, pos.lng, lat, lng) / 1000;
      final radius = (br['deliveryRadiusKm'] as num?)?.toDouble();
      final hasLimit = radius != null && radius > 0;
      final within = !hasLimit || km <= radius;
      final borderline = hasLimit && (km - radius).abs() <= 3;
      b.writeln('- $name: ${km.toStringAsFixed(1)} km from $place, '
          '${hasLimit ? "delivers within ${radius.toStringAsFixed(radius % 1 == 0 ? 0 : 1)} km" : "no distance limit"} -> '
          '${within ? "WITHIN delivery range" : "OUTSIDE delivery range"}'
          '${borderline ? " (borderline: within 3 km of the edge, so the exact address decides)" : ""}');
      if (within && km < bestKm) {
        bestKm = km;
        bestName = name;
      }
    }
    if (bestName.isNotEmpty) {
      b.writeln('VERDICT: yes, $place is inside the delivery range of $bestName (about ${bestKm.toStringAsFixed(1)} km; '
          'estimated fee about P${(bestKm * _kFeePerKm).toStringAsFixed(0)} at P${_kFeePerKm.toStringAsFixed(0)} per km).');
    } else {
      b.writeln('VERDICT: no, $place is OUTSIDE the delivery range of every branch we could measure.');
    }
    b.writeln('Answer from this check. The place name is enough: do NOT ask for a full address. '
        'A place name is measured from its centre, so finish by saying the checkout confirms the exact address.');
    return b.toString();
  }

  /// Looks a branch ADDRESS up on OpenStreetMap (the same service the web
  /// checkout and Manage Branches use). Returns [lat, lng] or null.
  Future<List<double>?> _geocodeBranchAddress(String address) async {
    final variants = _addressVariants(address);
    for (var i = 0; i < variants.length; i++) {
      // Nominatim allows 1 request per second.
      if (i > 0) await Future.delayed(const Duration(milliseconds: 1100));
      final found = await _nominatimSearch(variants[i]);
      if (found != null) {
        debugPrint('Flora: located "$address" using "${variants[i]}" -> $found');
        return found;
      }
    }
    debugPrint('Flora: could not locate "$address" (tried ${variants.length} versions).');
    return null;
  }

  /// A very specific address ("Paragon Fuel - Pulong Buhangin Sta Maria
  /// Bulacan") often finds nothing on the map. So we also try simpler
  /// versions: without the business name, then just the town and province.
  /// Abbreviations ("Sta.", "Sto.") are written out first. The first version
  /// that is found wins, so a precise address is never replaced by a vague one.
  List<String> _addressVariants(String raw) {
    var clean = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    clean = clean
        .replaceAllMapped(RegExp(r'\bSta\.?(?=\s)', caseSensitive: false), (_) => 'Santa')
        .replaceAllMapped(RegExp(r'\bSto\.?(?=\s)', caseSensitive: false), (_) => 'Santo');
    final out = <String>[clean];

    // Without the first piece (usually the business or street name).
    final parts = clean
        .split(RegExp(r'\s[-–]\s|,'))
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty)
        .toList();
    if (parts.length > 1) out.add(parts.sublist(1).join(', '));

    // Just the last words: usually "town province".
    final words = clean.replaceAll(',', ' ').split(' ').where((w) => w.isNotEmpty).toList();
    if (words.length >= 4) out.add(words.sublist(words.length - 3).join(' '));
    if (words.length >= 3) out.add(words.sublist(words.length - 2).join(' '));

    final seen = <String>{};
    return out.where((v) => v.length >= 5 && seen.add(v.toLowerCase())).take(4).toList();
  }

  Future<List<double>?> _nominatimSearch(String query) async {
    try {
      final res = await http.get(
        Uri.parse('https://nominatim.openstreetmap.org/search?format=jsonv2&limit=1&countrycodes=ph&q=${Uri.encodeQueryComponent(query)}'),
        headers: {
          'Accept': 'application/json',
          // Nominatim asks every client to identify itself.
          'User-Agent': 'BloominousApp/1.0',
        },
      ).timeout(const Duration(seconds: 8));
      if (res.statusCode != 200) {
        debugPrint('Flora: address lookup HTTP ${res.statusCode} for "$query"');
        return null;
      }
      final data = jsonDecode(res.body);
      if (data is! List || data.isEmpty) return null;
      final lat = double.tryParse(data.first['lat'].toString());
      final lng = double.tryParse(data.first['lon'].toString());
      return (lat == null || lng == null) ? null : [lat, lng];
    } catch (e) {
      debugPrint('Flora: address lookup failed for "$query": $e');
      return null;
    }
  }

  /// Asks for GPS, measures the distance to every branch IN CODE (the same
  /// Geolocator.distanceBetween the checkout uses) and stores the verdicts as
  /// text for Flora. Returns true when it worked, false otherwise (denied,
  /// GPS off, timeout...) -- in that case Flora just answers from the
  /// branch addresses and radii instead.
  Future<bool> _fetchMyLocation() async {
    if (_isCheckingLocation) return false;
    setState(() => _isCheckingLocation = true);
    try {
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        _locationFailed(permission == LocationPermission.deniedForever
            ? 'Location is blocked for this app. Allow it in the phone settings (Settings > Apps > Bloominous > Permissions > Location).'
            : 'Location permission was not allowed.');
        return false;
      }

      if (!await Geolocator.isLocationServiceEnabled()) {
        _locationFailed('The phone\'s location (GPS) is turned off. Turn it on, then try again.');
        return false;
      }

      // Indoors a precise GPS fix can take a long time, so try in steps:
      // precise -> approximate -> the phone's last known position.
      Position? position;
      try {
        position = await Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.high,
          timeLimit: const Duration(seconds: 12),
        );
      } catch (_) {
        try {
          position = await Geolocator.getCurrentPosition(
            desiredAccuracy: LocationAccuracy.medium,
            timeLimit: const Duration(seconds: 8),
          );
        } catch (_) {
          position = await Geolocator.getLastKnownPosition();
        }
      }
      if (position == null) {
        _locationFailed('The phone could not find your position (weak GPS signal). Try again near a window or outdoors.');
        return false;
      }

      final lines = StringBuffer();
      lines.writeln('CUSTOMER\'S CURRENT LOCATION (from the phone GPS the customer just allowed; exact coordinates are not shared with you; GPS accuracy about ${position.accuracy.round()} m):');
      lines.writeln('List EVERY branch below when explaining, and say which branch is the closest and which is the nearest one that can deliver.');

      // Saved pin when it is trustworthy, otherwise a position looked up from
      // the branch address (see _resolveBranchPositions).
      final positions = await _resolveBranchPositions();

      String bestName = '';
      double bestKm = double.infinity;
      // The branch physically CLOSEST to the customer, whether or not it
      // delivers to them. Stock and price questions are answered for this one.
      String closestId = '';
      String closestName = '';
      double closestKm = double.infinity;
      bool closestDelivers = false;
      // branch id -> km, so product stock can be listed nearest-first.
      final kmByBranch = <String, double>{};
      final unusable = <String>[];

      for (final br in _branches) {
        final name = (br['name'] ?? 'Branch').toString();
        final id = (br['id'] ?? '').toString();

        final pos = positions[id];
        if (pos == null) {
          unusable.add(name);
          lines.writeln('- $name: map position missing or duplicated and the address could not be located, so its distance is unknown (left out of the closest-branch ranking)');
          debugPrint('Flora GPS: branch "$name" has no usable position.');
          continue;
        }
        final lat = pos.lat;
        final lng = pos.lng;
        final estimated = pos.estimated;
        final km = Geolocator.distanceBetween(
            lat, lng, position.latitude, position.longitude) /
            1000;
        final radius = (br['deliveryRadiusKm'] as num?)?.toDouble();
        final hasLimit = radius != null && radius > 0;
        final within = !hasLimit || km <= radius;
        kmByBranch[id] = km;
        if (km < closestKm) {
          closestKm = km;
          closestId = id;
          closestName = name;
          closestDelivers = within;
        }
        final radiusText = hasLimit
            ? 'delivers within ${radius.toStringAsFixed(radius % 1 == 0 ? 0 : 1)} km'
            : 'no distance limit';
        lines.writeln('- $name: ${km.toStringAsFixed(1)} km away'
            '${estimated ? " (position estimated from the branch address)" : ""}, $radiusText -> '
            '${within ? "WITHIN delivery range" : "OUTSIDE delivery range"}');
        // Visible in the Flutter debug console so a wrong answer can be traced
        // to wrong branch coordinates or a wrong phone GPS fix.
        debugPrint('Flora GPS: phone=(${position.latitude.toStringAsFixed(5)}, ${position.longitude.toStringAsFixed(5)}) '
            'accuracy=${position.accuracy.toStringAsFixed(0)}m | branch "$name" '
            '${estimated ? "ESTIMATED from address" : "saved"}=($lat, $lng) -> ${km.toStringAsFixed(1)} km');
        if (within && km < bestKm) {
          bestKm = km;
          bestName = name;
        }
      }

      // ---- Closest branch = the branch to use for every inquiry ----
      if (closestName.isNotEmpty) {
        lines.writeln('CLOSEST BRANCH TO THE CUSTOMER: $closestName, ${closestKm.toStringAsFixed(1)} km away '
            '(${closestDelivers ? "it delivers to the customer" : "it does NOT deliver this far"}).');
        lines.writeln('INQUIRY RULE: answer every stock, price and availability question for $closestName FIRST, '
            'using the store data. Only if the item is out of stock there, mention the next closest branch that has it '
            'and how far it is. Say the branch name every time.');
        if (unusable.isNotEmpty) {
          lines.writeln('NOTE: ${unusable.join(", ")} could not be ranked because their map position is missing or duplicated; '
              'mention that the shop still needs to fix it if the customer asks about those branches.');
        }

        // The focused product (product mode): its stock in each branch, nearest first.
        final focus = widget.focusedProduct;
        if (focus != null) {
          final focusName = (focus['name'] ?? '').toString().trim().toLowerCase();
          final rows = _inventoryItems
              .where((i) => (i['name'] ?? '').toString().trim().toLowerCase() == focusName)
              .toList()
            ..sort((a, b) => (kmByBranch[(a['branchId'] ?? '').toString()] ?? double.infinity)
                .compareTo(kmByBranch[(b['branchId'] ?? '').toString()] ?? double.infinity));
          if (rows.isNotEmpty) {
            lines.writeln('STOCK OF "${focus['name']}" BY DISTANCE FROM THE CUSTOMER (nearest first):');
            for (final r in rows) {
              final id = (r['branchId'] ?? '').toString();
              final branchName = _branches
                  .firstWhere((b) => (b['id'] ?? '').toString() == id,
                  orElse: () => <String, dynamic>{'name': 'Branch'})['name']
                  .toString();
              final stock = (r['stock'] ?? 0) as num;
              final km = kmByBranch[id];
              lines.writeln('- $branchName${km != null ? " (${km.toStringAsFixed(1)} km)" : " (distance unknown)"}: '
                  '${stock > 0 ? "$stock in stock" : "OUT OF STOCK"}'
                  '${id == closestId ? "  <- closest branch" : ""}');
            }
          }
        }
        if (bestName.isNotEmpty) {
          lines.writeln('Nearest branch that can deliver here: $bestName, about ${bestKm.toStringAsFixed(1)} km '
              '(estimated delivery fee about P${(bestKm * _kFeePerKm).toStringAsFixed(0)} at P${_kFeePerKm.toStringAsFixed(0)} per km).');
        } else {
          lines.writeln('No ranked branch can deliver to the customer\'s current location.');
        }
      } else {
        lines.writeln('CLOSEST BRANCH: CANNOT BE DETERMINED. No branch has a usable map position (see the list above). '
            'Do NOT say any branch is the nearest and do NOT promise delivery. Tell the customer honestly that the shop '
            'still has to finish setting up its branch locations, answer stock questions per branch without ranking them, '
            'and say the checkout checks the delivery address.');
      }
      lines.writeln('This is where the phone is right now. A gift or another address is checked at checkout when that address is entered, and the checkout has the final say.');

      if (mounted) setState(() => _locationContext = lines.toString());
      return true;
    } catch (e) {
      debugPrint('Flora: could not read location: $e');
      _locationFailed('Could not get the location ($e).');
      return false;
    } finally {
      if (mounted) setState(() => _isCheckingLocation = false);
    }
  }

  /// The location step failed. Tell the customer (snackbar) AND tell Flora why,
  /// so her answer explains the real reason instead of a generic "check at
  /// checkout".
  void _locationFailed(String reason) {
    debugPrint('Flora location failed: $reason');
    if (mounted) {
      setState(() => _locationContext =
      'CUSTOMER LOCATION: NOT AVAILABLE. The customer tapped the location button but it failed: $reason '
          'Tell the customer exactly this reason and how to fix it, and ask them to tap "Do you deliver to my location?" again. '
          'Do NOT guess any distance or nearest branch.');
    }
  }

  void _showLocationNote(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// What the location chip does: ask for GPS first, then ask Flora, so her
  /// answer already has the distances in her prompt.
  Future<void> _askAboutMyLocation() async {
    if (_isChatLoading || _isCheckingLocation) return;
    const question = 'Do you deliver to my current location?';

    // The question appears RIGHT AWAY; GPS and distances are worked out while
    // the "analyzing" bubble is on screen.
    setState(() {
      _messages.add({'role': 'User', 'content': question});
      _messagePhotos.add([]);
      _isChatLoading = true;
      _thinking = 'Detecting your location...';
    });
    _scrollToBottom();

    await _fetchMyLocation();
    if (!mounted) return;
    await _answer(question, restoreInput: false, gpsQuestion: true);
  }

  /// Turns **bold** into real bold text and "* item" bullets into "• item",
  /// so stray markdown never shows as raw asterisks.
  TextSpan _formatMessage(String text, TextStyle base) {
    final cleaned = text.replaceAllMapped(
        RegExp(r'^\s*\*\s+', multiLine: true), (_) => '• ');
    final parts = cleaned.split('**');
    final spans = <InlineSpan>[];
    for (var i = 0; i < parts.length; i++) {
      if (parts[i].isEmpty) continue;
      spans.add(TextSpan(
        text: parts[i],
        // Odd pieces sit between a pair of ** markers.
        style: i.isOdd ? base.copyWith(fontWeight: FontWeight.bold) : base,
      ));
    }
    return TextSpan(style: base, children: spans);
  }

  final TextEditingController _chatController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  bool _isChatLoading = false;
  // What Flora is doing right now; shown in the "analyzing" bubble.
  String _thinking = 'Reading your question...';

  void _setThinking(String label) {
    if (!mounted) return;
    setState(() => _thinking = label);
    _scrollToBottom();
  }

  // Snapshot of live store data, fetched once when this page opens and
  // reused for every message in the conversation. Refreshed with the
  // refresh button in the app bar if stock changes mid-conversation.
  String? _inventoryContext;
  bool _isLoadingInventory = true;

  // Raw (unformatted) inventory items -- kept separately from
  // _inventoryContext above. That string is for the primary Gemini
  // prompt; this raw list is what gets passed to chatWithConcierge's
  // embedding-based semantic fallback, which needs actual structured
  // fields (name/price/stock/description) to embed and search, not
  // pre-formatted display text.
  List<Map<String, dynamic>> _inventoryItems = [];

  late final List<Map<String, String>> _messages;

  // Real Pexels photos attached to each message, kept in lock-step with
  // _messages by index (empty list = no photos for that message). This
  // replaces the old _getChatFlowerImage(), which mapped a few keywords
  // straight to a handful of hardcoded Unsplash URLs -- the SAME photo
  // every single time "rose" appeared in a reply, regardless of what
  // Flora actually said. Real search means the photo genuinely reflects
  // what's being discussed.
  final List<List<String>> _messagePhotos = [];

  @override
  void initState() {
    super.initState();

    final product = widget.focusedProduct;
    _messages = [
      {
        'role': 'Flora',
        'content': product != null
            ? 'Hello! I see you\'re looking at ${product['name'] ?? 'this product'} '
            '(₱${((product['price'] ?? 0) as num).toStringAsFixed(2)}). Ask me anything about '
            'it -- is it in stock at your branch, what occasions it suits, how to care for it, '
            'or how to order it and when it can be delivered.'
            : 'Hello! I am Flora, your Bloominous assistant. Ask me how to place an order, '
            'about delivery fees and choosing a delivery date and time, GCash / Maya / Cash on '
            'Delivery, tracking or cancelling an order -- or about what\'s in stock, prices '
            'and flower care. How can I help you today?'
      }
    ];
    _messagePhotos.add([]); // filled in below if a product photo exists

    if (product != null) {
      _loadFocusedProductPhoto(product);
    }
    _contextFuture = _loadInventoryContext();
  }

  @override
  void dispose() {
    _chatController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  /// Pulls a compact, real snapshot of what the store actually has right
  /// now -- branches, categories, and a capped list of in-stock items with
  /// their real prices -- and formats it into plain text that gets fed
  /// into Gemini's prompt on every message. Capped at 60 items so the
  /// prompt stays a reasonable size; if you carry more SKUs than that
  /// regularly, consider filtering to the customer's selected branch only
  /// instead of "all branches" here.
  // ---------- shared memory (lives while the app is open) ----------
  // Reopening Flora within a few minutes is instant: the last branches, stock
  // and FAQs are reused instead of being read from the server again.
  static List<Map<String, dynamic>>? _cacheBranches;
  static List<Map<String, dynamic>>? _cacheInventory;
  static String? _cacheFaqs;
  static DateTime? _cacheAt;
  static const Duration _cacheTtl = Duration(minutes: 5);

  // branch id -> [lat, lng] looked up from the branch ADDRESS, used only when
  // a branch has no usable saved pin. Kept for the whole session.
  static final Map<String, List<double>> _estimatedPositions = {};
  // Branches whose address could not be found; not retried on every tap
  // (the refresh button clears this list).
  static final Set<String> _failedLookups = {};

  String _faqText = '';
  bool _stockLoaded = false;
  Future<void> _contextFuture = Future.value();

  /// Builds the text Flora receives from whatever has been loaded SO FAR
  /// (mode, ordering guide, delivery coverage, FAQs, stock). It can be built
  /// early with only the branches, then rebuilt when stock and FAQs arrive.
  String _composeContext() {
    final branchNames = <String, String>{
      for (final b in _branches)
        (b['id'] ?? '').toString(): (b['name'] ?? 'Branch').toString()
    };
    final inventory = _inventoryItems;
    final buffer = StringBuffer();

    // The mode note goes FIRST, so it's the most prominent thing Gemini sees:
    // it keeps Flora anchored to the product (or to ordering help) even three
    // messages into the conversation.
    final product = widget.focusedProduct;
    if (product != null) {
      buffer.writeln('MODE: PRODUCT INQUIRY. Flora is here to answer inquiries about ONE selected product.');
      buffer.writeln(
          'The customer opened this chat from the product page for '
              '"${product['name'] ?? 'a product'}" '
              '(price: ₱${((product['price'] ?? 0) as num).toStringAsFixed(2)}'
              '${product['category'] != null ? ", category: ${product['category']}" : ""}'
              '${(product['description'] ?? '').toString().isNotEmpty ? ", description: ${product['description']}" : ""}).');
      buffer.writeln(
          'Answer about THIS product first: price, availability in each branch, '
              'description, which occasions it suits, how to care for it, and how to '
              'order it (use the ordering guide). Do not push other products unless '
              'they ask, or this one is out of stock. If they ask something general '
              'about ordering or delivery, answer that too.');

      if (!_stockLoaded) {
        buffer.writeln('LIVE STOCK OF THIS PRODUCT: still loading. Say stock is still being checked and ask the customer to send the question again in a moment.');
      } else {
        // Each branch keeps its own inventory row for the same product,
        // so rows are matched by name.
        final focusName = (product['name'] ?? '').toString().trim().toLowerCase();
        final rows = inventory
            .where((i) => (i['name'] ?? '').toString().trim().toLowerCase() == focusName)
            .toList();
        buffer.writeln('LIVE STOCK OF THIS PRODUCT, branch by branch:');
        if (rows.isEmpty) {
          buffer.writeln('- No branch row was found for it right now. Say you could not confirm its stock and suggest checking the product page.');
        } else {
          for (final r in rows) {
            final stock = (r['stock'] ?? 0) as num;
            final branch = branchNames[r['branchId']] ?? 'Branch';
            buffer.writeln(
                '- $branch: ₱${(r['price'] ?? product['price'] ?? 0)}, '
                    '${stock > 0 ? "$stock in stock" : "OUT OF STOCK"}');
          }
        }
      }
    } else {
      buffer.writeln('MODE: ORDERING HELP. No specific product is selected.');
      buffer.writeln(
          'Flora is here to help the customer with the OVERALL ordering experience '
              '(how to order, delivery fee and area, choosing a delivery date and time, '
              'payment methods, tracking, cancelling, receipts and ratings) and to answer '
              'product questions from the live stock list. When they ask about a product, '
              'give its price and which branch has it, then offer to explain how to order it.');
    }
    buffer.writeln();
    buffer.writeln(_kOrderingGuide);

    // ---- DELIVERY COVERAGE: every branch, its address and its radius ----
    buffer.writeln();
    buffer.writeln(_buildDeliveryCoverage(_branches));

    // ---- FAQs written by the shop admin (Settings > FAQ) ----
    if (_faqText.isNotEmpty) {
      buffer.writeln();
      buffer.writeln(_faqText);
    }

    // ---- Stock ----
    buffer.writeln();
    if (!_stockLoaded) {
      buffer.writeln('LIVE STOCK LIST: still loading. For stock or price questions, say stock is still being checked and ask the customer to send the question again in a moment.');
    } else if (inventory.isEmpty) {
      buffer.writeln('No live inventory data is currently available -- answer generally and suggest the customer check the Shop page.');
    } else {
      final inStock = inventory.where((item) => (item['stock'] ?? 0) > 0).toList();
      buffer.writeln('Branches: ${branchNames.values.join(", ")}');
      buffer.writeln('Current in-stock items (name | price | stock | branch):');
      for (final item in inStock.take(60)) {
        final name = item['name'] ?? 'Unnamed';
        final price = item['price'] ?? 0;
        final stock = item['stock'] ?? 0;
        final branch = branchNames[item['branchId']] ?? 'Branch';
        buffer.writeln('- $name | ₱$price | $stock in stock | $branch');
      }
      if (inStock.length > 60) {
        buffer.writeln('...and ${inStock.length - 60} more items not listed here for brevity.');
      }
    }
    return buffer.toString();
  }

  /// Loads what Flora needs in TWO quick stages so the chat never waits on
  /// the slow part:
  ///   stage 1: the branches (a tiny read) -> Flora can already answer about
  ///            ordering, delivery area and fees.
  ///   stage 2: stock + FAQs, read at the same time, each with its own time
  ///            limit so one slow read cannot hold the other back.
  /// [force] skips the shared memory (the refresh button uses it).
  Future<void> _loadInventoryContext({bool force = false}) async {
    if (!mounted) return;
    if (force) _failedLookups.clear();
    setState(() => _isLoadingInventory = true);
    try {
      final fresh = !force &&
          _cacheAt != null &&
          _cacheBranches != null &&
          _cacheInventory != null &&
          DateTime.now().difference(_cacheAt!) < _cacheTtl;
      if (fresh) {
        _branches = _cacheBranches!;
        _inventoryItems = _cacheInventory!;
        _faqText = _cacheFaqs ?? '';
        _stockLoaded = true;
        _inventoryContext = _composeContext();
        return;
      }

      // Stage 2 starts NOW, in parallel with stage 1.
      final inventoryFuture = InventoryData.inventoryStream(branchId: 'all')
          .first
          .timeout(const Duration(seconds: 20));
      final faqFuture = _loadFaqs();
      // If stage 1 fails first, this keeps the unused stock read from raising
      // an "unhandled error" later.
      inventoryFuture.then((_) {}, onError: (_) {});

      // Stage 1: branches.
      _branches = await InventoryData.getBranches().timeout(const Duration(seconds: 10));
      _stockLoaded = false;
      _inventoryContext = _composeContext();
      if (mounted) setState(() {});

      // Stage 2: stock + FAQs.
      try {
        _inventoryItems = await inventoryFuture;
        _stockLoaded = true;
      } catch (e) {
        debugPrint('Flora: stock did not load in time: $e');
        _inventoryItems = [];
        _stockLoaded = false;
      }
      _faqText = await faqFuture;
      _inventoryContext = _composeContext();

      if (_stockLoaded) {
        _cacheBranches = _branches;
        _cacheInventory = _inventoryItems;
        _cacheFaqs = _faqText;
        _cacheAt = DateTime.now();
      }
    } catch (e) {
      debugPrint('Error building Flora inventory context: $e');
      _inventoryContext =
      'Live store data is temporarily unavailable -- answer generally and suggest the customer check the Shop page directly.';
      _inventoryItems = [];
    } finally {
      if (mounted) setState(() => _isLoadingInventory = false);
    }
  }

  /// Fetches a real photo of the product the chat opened focused on, so
  /// the greeting message isn't just text -- shown alongside the "Hello!
  /// I see you're looking at X" message.
  Future<void> _loadFocusedProductPhoto(Map<String, dynamic> product) async {
    final name = product['name']?.toString();
    if (name == null || name.isEmpty) return;
    try {
      final photos = await GeminiService.searchFlowerPhotos(name, perPage: 3);
      if (mounted && _messagePhotos.isNotEmpty) {
        setState(() => _messagePhotos[0] = photos);
      }
    } catch (e) {
      debugPrint('Error loading focused product photo: $e');
    }
  }

  /// Pulls a plain flower/topic keyword out of Flora's own reply text so
  /// we know what to search Pexels for -- e.g. if she mentions "roses" in
  /// her answer, the photo strip shows real roses, not a generic default.
  /// Returns null (no photo search) if nothing recognizable is mentioned.
  String? _extractPhotoQuery(String content) {
    final lower = content.toLowerCase();
    if (lower.contains('sunflower')) return 'sunflowers';
    if (lower.contains('rose')) return 'red roses';
    if (lower.contains('tulip')) return 'tulips';
    if (lower.contains('lily') || lower.contains('lilies')) {
      return 'white lilies';
    }
    if (lower.contains('carnation')) return 'pink carnations';
    if (lower.contains('hydrangea')) return 'blue hydrangeas';
    if (lower.contains('orchid')) return 'orchids';
    if (lower.contains('gerbera')) return 'gerbera daisies';
    return null;
  }

  Future<void> _sendChatMessage([String? predefined]) async {
    final text = predefined ?? _chatController.text.trim();
    if (text.isEmpty || _isChatLoading) return;

    if (predefined == null) {
      _chatController.clear();
    }

    // Step 1: the customer's message shows immediately, with the
    // "analyzing" bubble under it.
    setState(() {
      _messages.add({'role': 'User', 'content': text});
      _messagePhotos.add([]); // user messages never carry a photo strip
      _isChatLoading = true;
      _thinking = 'Reading your question...';
    });
    _scrollToBottom();

    await _answer(text, restoreInput: predefined == null);
  }

  /// Everything that happens AFTER the customer's message is on screen:
  /// wait for store data, (if they named a place) measure it against the
  /// branches, ask the AI, show the answer, then load photos.
  /// [restoreInput]: when the AI is unreachable, put the typed text back in
  /// the input box. [gpsQuestion]: the GPS block already answers "where am I".
  Future<void> _answer(String text,
      {required bool restoreInput, bool gpsQuestion = false}) async {
    Timer? slowTimer;
    try {
      // If the store data is still arriving, give it a few seconds so the
      // answer can use it; after that Flora answers with what she has and
      // says stock is still loading.
      if (_isLoadingInventory) _setThinking('Checking branches and stock...');
      try {
        await _contextFuture.timeout(const Duration(seconds: 6));
      } on TimeoutException {
        debugPrint('Flora: store data still loading, answering with what is ready.');
      } catch (_) {}

      // If the customer named a place ("how about Baguio City?"), find it on
      // the map and measure it against every branch radius, in code.
      String? placeBlock;
      if (!gpsQuestion && _mayMentionPlace(text)) {
        _setThinking('Reading your question...');
        final recent = _messages.length > 4
            ? _messages.sublist(_messages.length - 4)
            : List<Map<String, String>>.from(_messages);
        final place = await FloraAiService.extractPlace(userQuery: text, history: recent);
        if (place != null && mounted) {
          placeBlock = await _buildPlaceContext(place);
        }
      }
      if (!mounted) return;

      // Every answer comes from the live AI using the store data -- there are
      // no pre-written replies, even for the suggestion chips.
      _setThinking('Thinking...');
      slowTimer = Timer(const Duration(seconds: 4), () => _setThinking('Writing the answer...'));

      var storeData = _inventoryContext ?? 'No live store data is available right now.';
      if (_locationContext != null) storeData = '$storeData\n\n$_locationContext';
      if (placeBlock != null) storeData = '$storeData\n\n$placeBlock';

      String response;
      try {
        response = await FloraAiService.ask(
          userQuery: text,
          // The LAST 10 messages. (take(10) kept the FIRST 10, so after ten
          // messages Flora stopped seeing what had just been said.)
          history: _messages.length > 10
              ? _messages.sublist(_messages.length - 10)
              : List<Map<String, String>>.from(_messages),
          storeData: storeData,
        );
      } on FloraAiUnavailableException catch (e) {
        // No made-up answer: undo this turn, give the text back, and say so.
        debugPrint('Flora unavailable: $e');
        if (mounted) {
          setState(() {
            _messages.removeLast();
            _messagePhotos.removeLast();
            _isChatLoading = false;
          });
          if (restoreInput) _chatController.text = text;
          _showLocationNote('Flora could not reach the AI right now. Please check your connection and try again.');
        }
        return;
      }

      // The answer is shown IMMEDIATELY; the photo search runs afterwards and
      // the strip pops in when it is ready.
      if (!mounted) return;
      setState(() {
        _messages.add({'role': 'Flora', 'content': response});
        _messagePhotos.add([]);
        _isChatLoading = false;
      });
      _scrollToBottom();

      final query = _extractPhotoQuery(response);
      if (query != null) {
        final replyIndex = _messages.length - 1; // where this answer lives
        try {
          final photos = await GeminiService.searchFlowerPhotos(query, perPage: 3);
          if (mounted &&
              replyIndex < _messagePhotos.length &&
              _messages[replyIndex]['content'] == response &&
              photos.isNotEmpty) {
            setState(() => _messagePhotos[replyIndex] = photos);
          }
        } catch (e) {
          debugPrint('Error fetching Flora reply photos: $e');
        }
      }
    } finally {
      slowTimer?.cancel();
      // Safety net: never leave the "analyzing" bubble stuck on screen.
      // (_isChatLoading is already false on every normal path; this only
      // fires if something unexpected threw above.)
      if (mounted && _isChatLoading) setState(() => _isChatLoading = false);
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOut,
        );
      }
    });
  }

  /// Flora's "analyzing" bubble: animated dots plus what she is doing now.
  Widget _buildThinkingBubble(BuildContext context, bool isDark) {
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        constraints:
        BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.78),
        decoration: BoxDecoration(
          color: isDark ? const Color(0xFF262626) : const Color(0xFFF3F4F6),
          borderRadius: const BorderRadius.only(
            topLeft: Radius.circular(16),
            topRight: Radius.circular(16),
            bottomLeft: Radius.circular(4),
            bottomRight: Radius.circular(16),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'Flora AI',
              style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 11,
                  color: Color(0xFFF59E0B)),
            ),
            const SizedBox(height: 6),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const _TypingDots(),
                const SizedBox(width: 10),
                Flexible(
                  child: Text(
                    _thinking,
                    style: TextStyle(
                        fontSize: 12,
                        fontStyle: FontStyle.italic,
                        color: isDark ? Colors.white60 : Colors.black54),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    final product = widget.focusedProduct;
    final suggestedQuestions = product != null
        ? [
      'Is ${product['name']} available right now?',
      'Which branch has ${product['name']}?',
      'How do I order ${product['name']}?',
      _kLocationChip,
      'Can I choose the delivery date and time?',
      'What occasions suit ${product['name']}?',
      'How do I keep it fresh?',
    ]
        : [
      'How do I place an order?',
      _kLocationChip,
      'How much is the delivery fee?',
      'Can I choose a delivery date and time?',
      'What payment methods do you accept?',
      'How do I track or cancel my order?',
      'What flowers do you have in stock right now?',
    ];

    return Scaffold(
      appBar: AppBar(
        elevation: 0,
        backgroundColor: isDark ? const Color(0xFF1E1E1E) : Colors.white,
        foregroundColor: isDark ? Colors.white : Colors.black,
        title: Row(
          children: [
            const CircleAvatar(
              backgroundColor: Color(0xFFF59E0B),
              radius: 16,
              child: Icon(Icons.support_agent, color: Colors.white, size: 18),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('Flora AI Concierge',
                      style:
                      TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                  Text(
                    product != null
                        ? 'Product inquiry: ${product['name']}'
                        : 'Ordering & product help',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.normal,
                        color: isDark ? Colors.grey[400] : Colors.grey[600]),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: _isLoadingInventory
                ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(
                  strokeWidth: 2, color: Color(0xFFF59E0B)),
            )
                : const Icon(Icons.refresh, color: Color(0xFFF59E0B)),
            tooltip: 'Refresh live stock data',
            onPressed: _isLoadingInventory
                ? null
                : () => _contextFuture = _loadInventoryContext(force: true),
          ),
        ],
      ),
      body: Column(
        children: [
          // Small status strip so it's clear whether Flora currently has
          // real stock data to work with -- avoids the confusing situation
          // of Flora answering stock questions before the fetch finishes.
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            color: isDark ? const Color(0xFF262626) : const Color(0xFFFFF7ED),
            child: Row(
              children: [
                Icon(
                  _isLoadingInventory
                      ? Icons.sync
                      : Icons.check_circle_outline,
                  size: 12,
                  color: _isLoadingInventory
                      ? Colors.grey
                      : const Color(0xFF10B981),
                ),
                const SizedBox(width: 6),
                Text(
                  _isLoadingInventory
                      ? 'Loading live stock...'
                      : 'Connected to live stock & pricing',
                  style: TextStyle(
                      fontSize: 10,
                      color: isDark ? Colors.grey[400] : Colors.grey[600]),
                ),
              ],
            ),
          ),

          // Quick Suggestion Chips
          SizedBox(
            height: 44,
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              itemCount: suggestedQuestions.length,
              itemBuilder: (context, index) {
                final q = suggestedQuestions[index];
                return Padding(
                  padding: const EdgeInsets.only(right: 8.0),
                  child: ActionChip(
                    label: Text(q, style: const TextStyle(fontSize: 11)),
                    backgroundColor:
                    isDark ? const Color(0xFF2A2A2A) : Colors.white,
                    side: BorderSide(
                        color: const Color(0xFFF59E0B).withValues(alpha: 0.4)),
                    avatar: q == _kLocationChip
                        ? (_isCheckingLocation
                        ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.my_location,
                        size: 14, color: Color(0xFFF59E0B)))
                        : null,
                    onPressed: () => q == _kLocationChip
                        ? _askAboutMyLocation()
                        : _sendChatMessage(q),
                  ),
                );
              },
            ),
          ),

          // Messages List
          Expanded(
            child: ListView.builder(
              controller: _scrollController,
              padding: const EdgeInsets.all(16),
              itemCount: _messages.length + (_isChatLoading ? 1 : 0),
              itemBuilder: (context, index) {
                // The extra last row is Flora's "analyzing" bubble.
                if (index >= _messages.length) {
                  return _buildThinkingBubble(context, isDark);
                }
                final msg = _messages[index];
                final isUser = msg['role'] == 'User';

                return Align(
                  alignment:
                  isUser ? Alignment.centerRight : Alignment.centerLeft,
                  child: Container(
                    margin: const EdgeInsets.only(bottom: 12),
                    padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 12),
                    constraints: BoxConstraints(
                        maxWidth: MediaQuery.of(context).size.width * 0.78),
                    decoration: BoxDecoration(
                      color: isUser
                          ? const Color(0xFFF59E0B)
                          : (isDark
                          ? const Color(0xFF262626)
                          : const Color(0xFFF3F4F6)),
                      borderRadius: BorderRadius.only(
                        topLeft: const Radius.circular(16),
                        topRight: const Radius.circular(16),
                        bottomLeft: isUser
                            ? const Radius.circular(16)
                            : const Radius.circular(4),
                        bottomRight: isUser
                            ? const Radius.circular(4)
                            : const Radius.circular(16),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          isUser ? 'You' : 'Flora AI',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 11,
                            color: isUser
                                ? Colors.white70
                                : const Color(0xFFF59E0B),
                          ),
                        ),
                        const SizedBox(height: 4),
                        // Flora is told not to use markdown, but if a **bold**
                        // slips through it is shown as bold, not as asterisks.
                        Text.rich(
                          _formatMessage(
                            msg['content'] ?? '',
                            TextStyle(
                              fontSize: 14,
                              color: isUser
                                  ? Colors.white
                                  : (isDark
                                  ? Colors.white
                                  : const Color(0xFF121212)),
                              height: 1.4,
                            ),
                          ),
                        ),
                        if (!isUser &&
                            index < _messagePhotos.length &&
                            _messagePhotos[index].isNotEmpty) ...[
                          Padding(
                            padding: const EdgeInsets.only(top: 8.0),
                            child: SizedBox(
                              height: 90,
                              child: ListView.builder(
                                scrollDirection: Axis.horizontal,
                                itemCount: _messagePhotos[index].length,
                                itemBuilder: (context, photoIndex) {
                                  return Padding(
                                    padding:
                                    const EdgeInsets.only(right: 6.0),
                                    child: ClipRRect(
                                      borderRadius: BorderRadius.circular(10),
                                      child: Image.network(
                                        _messagePhotos[index][photoIndex],
                                        width: 90,
                                        height: 90,
                                        fit: BoxFit.cover,
                                        errorBuilder: (_, __, ___) =>
                                        const SizedBox.shrink(),
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                );
              },
            ),
          ),

          // Input Field
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: isDark ? const Color(0xFF1E1E1E) : Colors.white,
              boxShadow: [
                BoxShadow(
                    color: Colors.black.withValues(alpha: 0.05),
                    blurRadius: 8,
                    offset: const Offset(0, -2))
              ],
            ),
            child: SafeArea(
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _chatController,
                      decoration: InputDecoration(
                        hintText: product != null
                            ? 'Ask about ${product['name']}...'
                            : 'Ask about ordering, delivery, payment or stock...',
                        filled: true,
                        fillColor: isDark
                            ? const Color(0xFF2A2A2A)
                            : const Color(0xFFF9FAFB),
                        contentPadding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 12),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(24),
                          borderSide: BorderSide.none,
                        ),
                      ),
                      onSubmitted: (_) => _sendChatMessage(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  CircleAvatar(
                    backgroundColor: const Color(0xFFF59E0B),
                    child: IconButton(
                      icon: const Icon(Icons.send,
                          color: Colors.white, size: 20),
                      onPressed: () => _sendChatMessage(),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// A branch's usable map position. `estimated` = looked up from the branch
/// address because its saved pin was missing or duplicated.
class _BranchPos {
  final double lat;
  final double lng;
  final bool estimated;
  const _BranchPos(this.lat, this.lng, this.estimated);
}

/// Three softly pulsing dots (the "Flora is typing" animation).
class _TypingDots extends StatefulWidget {
  const _TypingDots();

  @override
  State<_TypingDots> createState() => _TypingDotsState();
}

class _TypingDotsState extends State<_TypingDots>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  )..repeat();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: List.generate(3, (i) {
            // Each dot is a little behind the one before it.
            final t = (_controller.value - i * 0.2) % 1.0;
            final strength = 0.35 + 0.65 * (t < 0.5 ? t * 2 : (1 - t) * 2);
            return Padding(
              padding: EdgeInsets.only(right: i < 2 ? 4 : 0),
              child: Opacity(
                opacity: strength,
                child: Container(
                  width: 7,
                  height: 7,
                  decoration: const BoxDecoration(
                    color: Color(0xFFF59E0B),
                    shape: BoxShape.circle,
                  ),
                ),
              ),
            );
          }),
        );
      },
    );
  }
}