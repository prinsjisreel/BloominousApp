import 'dart:async';
import 'dart:math' as math;
import 'package:geolocator/geolocator.dart';
import 'branch_locator.dart';
import 'inventory_data.dart';
import 'psgc_service.dart';

/// One branch's delivery circle: the branch position + how far it delivers.
class CoverageCircle {
  final String name;
  final double lat;
  final double lng;
  final double radiusKm;
  const CoverageCircle({required this.name, required this.lat, required this.lng, required this.radiusKm});
}

/// A rectangle around all the delivery circles (used to tell the address
/// search "look only inside this box").
class CoverageBounds {
  final double south, north, west, east;
  const CoverageBounds({required this.south, required this.north, required this.west, required this.east});
}

/// Answers ONE question for the delivery screen: "is this place inside the
/// area our branches deliver to?" The delivery circles (branch position +
/// deliveryRadiusKm) come from the SAME resolved branch positions and the SAME
/// whole-km rule that the order check uses, so the lists a customer can pick
/// from and the final order check never disagree about a circle.
///
/// It only decides what to OFFER. The order check on the delivery screen and
/// on the server (submit_order.php) is still the final judge.
class DeliveryCoverage {
  final bool unlimited; // true = no limit known/set, so nothing is hidden
  final List<CoverageCircle> circles;
  const DeliveryCoverage._(this.unlimited, this.circles);

  /// "Don't filter anything" - used whenever the data is missing or slow.
  static const DeliveryCoverage open = DeliveryCoverage._(true, []);

  static Future<DeliveryCoverage>? _cached;

  /// Loaded once per app session. Never blocks the customer for long: after
  /// 12 seconds the screen simply carries on unfiltered.
  static Future<DeliveryCoverage> load() async {
    _cached ??= _build().catchError((Object e) {
      _cached = null; // try again next time
      return open;
    });
    return _cached!.timeout(const Duration(seconds: 12), onTimeout: () => open);
  }

  static Future<DeliveryCoverage> _build() async {
    final raw = await InventoryData.getBranchesStream().first;
    final branches = await BranchLocator.resolve(raw);
    final circles = <CoverageCircle>[];
    var unlimited = false;
    for (final b in branches) {
      final radius = (b['deliveryRadiusKm'] as num?)?.toDouble();
      if (radius == null || radius <= 0) {
        unlimited = true; // a branch with no limit delivers anywhere
        continue;
      }
      circles.add(CoverageCircle(
        name: (b['name'] ?? 'Branch').toString(),
        lat: (b['latitude'] as num).toDouble(),
        lng: (b['longitude'] as num).toDouble(),
        radiusKm: radius,
      ));
    }
    if (unlimited || circles.isEmpty) return open;
    return DeliveryCoverage._(false, circles);
  }

  /// Inside any delivery circle? Whole km only (35.2 km counts as 35).
  bool covers(double lat, double lng, {double slackKm = 0}) {
    if (unlimited) return true;
    return circles.any((c) =>
        (Geolocator.distanceBetween(c.lat, c.lng, lat, lng) / 1000).floor() <= c.radiusKm + slackKm);
  }

  // ---------------------------------------------------------------------
  // Filtering the PSGC lists
  // ---------------------------------------------------------------------

  /// Provinces are big, so one is kept when its center is within
  /// (radius + a province "half-size") of a branch. Unknown names are kept.
  List<PsgcItem> filterProvinces(List<PsgcItem> provinces) {
    if (unlimited) return provinces;
    return provinces.where((p) {
      final key = p.name.toLowerCase().trim();
      final center = _provinceCenters[key];
      if (center == null) return true; // unknown place: never hide by guessing
      return covers(center[0], center[1], slackKm: _bigProvinceReachKm[key] ?? _provinceReachKm);
    }).toList();
  }

  /// Cities are judged by their center (plus a small slack). A city whose
  /// center we don't know is kept.
  List<PsgcItem> filterCities(List<PsgcItem> cities) {
    if (unlimited) return cities;
    return cities.where((c) {
      final spot = _cityByNormalizedName[_norm(c.name)];
      if (spot == null) return true;
      return covers(spot[0], spot[1], slackKm: _cityCoverageSlackKm);
    }).toList();
  }

  /// A region is offered when at least one of its provinces is.
  Future<Set<String>> allowedRegionCodes(List<PsgcItem> regions) async {
    if (unlimited) return regions.map((r) => r.code).toSet();
    final results = await Future.wait<String?>(regions.map((r) async {
      if (r.code == PsgcService.metroManilaRegionCode) {
        return covers(14.5995, 120.9842, slackKm: 25) ? r.code : null;
      }
      try {
        final res = await PsgcService.getProvincesOrCities(r.code);
        if (res.items.isEmpty) return r.code;
        return filterProvinces(res.items).isNotEmpty ? r.code : null;
      } catch (_) {
        return r.code; // could not check: keep
      }
    }));
    return results.whereType<String>().toSet();
  }

  // ---------------------------------------------------------------------
  // Helpers for the address search and the on-screen note
  // ---------------------------------------------------------------------

  CoverageBounds get bounds {
    var south = 90.0, north = -90.0, west = 180.0, east = -180.0;
    for (final c in circles) {
      final dLat = (c.radiusKm + 1) / 111;
      final dLng = (c.radiusKm + 1) / (111 * math.cos(c.lat * math.pi / 180));
      if (c.lat - dLat < south) south = c.lat - dLat;
      if (c.lat + dLat > north) north = c.lat + dLat;
      if (c.lng - dLng < west) west = c.lng - dLng;
      if (c.lng + dLng > east) east = c.lng + dLng;
    }
    return CoverageBounds(south: south, north: north, west: west, east: east);
  }

  String get note =>
      'Showing only places inside our delivery area: ${circles.map((c) => '${c.name} (${c.radiusKm.toStringAsFixed(c.radiusKm % 1 == 0 ? 0 : 1)} km)').join(', ')}.';

  // "City of Meycauayan" / "Bacoor City" / "Meycauayan" all become the same key.
  static String _norm(String s) => s
      .toLowerCase()
      .trim()
      .replaceFirst(RegExp(r'^city of\s+'), '')
      .replaceFirst(RegExp(r'\s+city$'), '')
      .trim();

  static final Map<String, List<double>> _cityByNormalizedName = {
    for (final e in _cityCenters.entries) _norm(e.key): e.value,
  };

  static const double _provinceReachKm = 60; // default "half-size" of a province
  static const double _cityCoverageSlackKm = 3;
  static const Map<String, double> _bigProvinceReachKm = {
    'quezon': 110, 'isabela': 100, 'palawan': 160, 'cagayan': 100, 'aurora': 80, 'camarines sur': 80,
    'nueva ecija': 65, 'pangasinan': 65, 'nueva vizcaya': 65, 'zambales': 70, 'occidental mindoro': 85,
    'oriental mindoro': 70, 'bukidnon': 100, 'cotabato': 85, 'negros occidental': 90, 'cebu': 80,
    'leyte': 85, 'samar': 95, 'davao del sur': 75,
  };

  // [lat, lng] of city/municipality centers (same numbers as the website).
  static const Map<String, List<double>> _cityCenters = {
    // From the existing checkout tables
    'Meycauayan': [14.7410, 120.9634], 'Malolos': [14.8510, 120.8162], 'Marilao': [14.7584, 120.9575],
    'Bacoor City': [14.4613, 120.9622], 'Imus City': [14.4294, 120.9367], 'Tagaytay City': [14.1153, 120.9621],
    'Baguio City': [16.4164, 120.5930], 'Cebu City': [10.3157, 123.8854], 'Mandaue City': [10.3446, 123.9390],
    'Quezon City': [14.6760, 121.0437], 'Manila': [14.5995, 120.9842], 'Makati City': [14.5547, 121.0244],
    'Taguig City': [14.5176, 121.0509], 'Pasig City': [14.5764, 121.0851], 'Angeles City': [15.1441, 120.5887],
    'Santa Rosa City': [14.3121, 121.0933], 'Calamba City': [14.2128, 121.1649],
    // Bulacan
    'Angat': [14.9347, 121.0306], 'Balagtas': [14.8150, 120.9100], 'Baliuag': [14.9544, 120.8961],
    'Bocaue': [14.7992, 120.9267], 'Bulakan': [14.7930, 120.8786], 'Bustos': [14.9575, 120.9156],
    'Calumpit': [14.9167, 120.7667], 'Doña Remedios Trinidad': [15.0300, 121.1100],
    'Guiguinto': [14.8333, 120.8833], 'Hagonoy': [14.8333, 120.7333], 'Norzagaray': [14.9167, 121.0431],
    'Obando': [14.7092, 120.9367], 'Pandi': [14.8667, 120.9500], 'Paombong': [14.8300, 120.7900],
    'Plaridel': [14.8833, 120.8564], 'Pulilan': [14.8983, 120.8483], 'San Ildefonso': [15.0792, 120.9400],
    'San Jose del Monte': [14.8139, 121.0453], 'San Miguel': [15.1450, 120.9783], 'San Rafael': [14.9764, 120.9367],
    'Santa Maria': [14.8190, 120.9600],
    // Metro Manila
    'Caloocan': [14.6500, 120.9667], 'Las Piñas': [14.4500, 120.9833], 'Malabon': [14.6625, 120.9569],
    'Mandaluyong': [14.5794, 121.0359], 'Marikina': [14.6507, 121.1029], 'Muntinlupa': [14.4081, 121.0415],
    'Navotas': [14.6667, 120.9417], 'Parañaque': [14.4793, 121.0198], 'Pasay': [14.5378, 121.0014],
    'Pateros': [14.5444, 121.0689], 'San Juan': [14.6019, 121.0355], 'Valenzuela': [14.7011, 120.9830],
    // Pampanga / Nueva Ecija
    'San Fernando': [15.0286, 120.6898], 'Mabalacat': [15.2200, 120.5700], 'Apalit': [14.9500, 120.7600],
    'Candaba': [15.0933, 120.8283], 'Guagua': [14.9667, 120.6333], 'Lubao': [14.9400, 120.5900],
    'Macabebe': [14.9100, 120.7000], 'Masantol': [14.8900, 120.7300], 'Mexico': [15.0667, 120.7167],
    'Arayat': [15.1500, 120.7667], 'Cabanatuan': [15.4859, 120.9670], 'Gapan': [15.3069, 120.9461],
    // Rizal
    'Antipolo': [14.5860, 121.1750], 'Cainta': [14.5786, 121.1222], 'Taytay': [14.5694, 121.1325],
    'Rodriguez': [14.7592, 121.1450], 'San Mateo': [14.6969, 121.1219], 'Angono': [14.5269, 121.1536],
    'Binangonan': [14.4650, 121.1925], 'Cardona': [14.4875, 121.2294], 'Morong': [14.5167, 121.2389],
    'Tanay': [14.4986, 121.2858],
    // Cavite / Laguna
    'Dasmariñas': [14.3294, 120.9367], 'Cavite City': [14.4791, 120.8970], 'Kawit': [14.4333, 120.9000],
    'Noveleta': [14.4300, 120.8750], 'General Trias': [14.3869, 120.8814], 'Carmona': [14.3133, 121.0575],
    'San Pedro': [14.3589, 121.0475], 'Biñan': [14.3333, 121.0833], 'Cabuyao': [14.2786, 121.1236],
  };

  // [lat, lng] rough center of every province (lower-case PSGC names).
  static const Map<String, List<double>> _provinceCenters = {
    'abra': [17.59, 120.75], 'agusan del norte': [9.00, 125.55], 'agusan del sur': [8.60, 125.95], 'aklan': [11.70, 122.35],
    'albay': [13.18, 123.60], 'antique': [11.10, 122.05], 'apayao': [18.10, 121.15], 'aurora': [15.95, 121.60],
    'basilan': [6.50, 122.05], 'bataan': [14.65, 120.45], 'batanes': [20.45, 121.95], 'batangas': [13.95, 121.05],
    'benguet': [16.55, 120.75], 'biliran': [11.55, 124.45], 'bohol': [9.85, 124.20], 'bukidnon': [8.00, 125.10],
    'bulacan': [14.90, 120.90], 'cagayan': [17.85, 121.80], 'camarines norte': [14.15, 122.65], 'camarines sur': [13.60, 123.30],
    'camiguin': [9.17, 124.72], 'capiz': [11.50, 122.65], 'catanduanes': [13.75, 124.25], 'cavite': [14.30, 120.90],
    'cebu': [10.30, 123.90], 'cotabato': [7.15, 124.85], 'davao de oro': [7.55, 126.15], 'davao del norte': [7.50, 125.70],
    'davao del sur': [6.60, 125.35], 'davao occidental': [6.15, 125.60], 'davao oriental': [7.30, 126.45], 'dinagat islands': [10.20, 125.55],
    'eastern samar': [11.50, 125.50], 'guimaras': [10.60, 122.60], 'ifugao': [16.80, 121.15], 'ilocos norte': [18.15, 120.75],
    'ilocos sur': [17.20, 120.50], 'iloilo': [10.90, 122.55], 'isabela': [16.80, 121.85], 'kalinga': [17.45, 121.35],
    'la union': [16.50, 120.40], 'laguna': [14.25, 121.35], 'lanao del norte': [8.00, 123.90], 'lanao del sur': [7.85, 124.30],
    'leyte': [10.85, 124.90], 'maguindanao del norte': [7.20, 124.35], 'maguindanao del sur': [6.90, 124.45], 'marinduque': [13.40, 122.00],
    'masbate': [12.35, 123.60], 'misamis occidental': [8.40, 123.75], 'misamis oriental': [8.50, 124.60], 'mountain province': [17.05, 121.10],
    'negros occidental': [10.30, 123.00], 'negros oriental': [9.60, 123.15], 'northern samar': [12.40, 124.60], 'nueva ecija': [15.55, 121.00],
    'nueva vizcaya': [16.25, 121.20], 'occidental mindoro': [13.15, 120.85], 'oriental mindoro': [12.95, 121.30], 'palawan': [10.00, 118.75],
    'pampanga': [15.05, 120.65], 'pangasinan': [15.90, 120.30], 'quezon': [14.05, 121.95], 'quirino': [16.50, 121.55],
    'rizal': [14.60, 121.30], 'romblon': [12.55, 122.30], 'samar': [11.95, 125.00], 'sarangani': [5.95, 125.20],
    'siquijor': [9.20, 123.55], 'sorsogon': [12.85, 124.00], 'south cotabato': [6.30, 124.85], 'southern leyte': [10.35, 125.05],
    'sultan kudarat': [6.50, 124.30], 'sulu': [6.00, 121.00], 'surigao del norte': [9.75, 125.60], 'surigao del sur': [8.75, 126.15],
    'tarlac': [15.45, 120.40], 'tawi-tawi': [5.10, 120.00], 'zambales': [15.30, 120.05], 'zamboanga del norte': [8.35, 123.20],
    'zamboanga del sur': [7.85, 123.30], 'zamboanga sibugay': [7.60, 122.75],
  };
}
