import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:flutter/foundation.dart';
import 'api_keys.dart';

class GoogleMapsService {
  // The key lives in api_keys.dart (git-ignored, like the other keys).
  // A key given at build time with --dart-define=GOOGLE_MAPS_PLATFORM_KEY=... still wins.
  static const String _apiKey =
      String.fromEnvironment('GOOGLE_MAPS_PLATFORM_KEY', defaultValue: ApiKeys.googleMapsApiKey);

  /// False until a real key is pasted in api_keys.dart.
  static bool get hasKey => _apiKey.isNotEmpty && !_apiKey.startsWith('PASTE_');

  // ---------------------------------------------------------------------
  // Map pictures (tiles) from Google's Map Tiles API.
  // Step 1: ask Google for a "session" (a pass that lets us download tiles).
  // Step 2: every tile URL carries that session + the key.
  // If anything fails (no key, API not enabled, offline) this returns null and the
  // screen keeps using OpenStreetMap, so the map never goes blank.
  // ---------------------------------------------------------------------
  static String? _tileSession;
  /// Why Google tiles are not in use (shown under the map while it falls back to OpenStreetMap).
  static String? lastTileError;
  static Future<String?>? _tileSessionFuture;

  /// Set to true the first time a Google service (Routes or Map Tiles) fails.
  /// From then on the whole app skips Google and relies on OpenStreetMap only
  /// (OSM tiles for the map, OSRM for the road distance).
  static bool googleDown = false;

  static void _markGoogleDown(String reason) {
    googleDown = true;
    _tileSession = null; // map tiles go back to OpenStreetMap too
    lastTileError ??= reason;
  }

  static Future<String?> createTileSession() {
    if (!hasKey || googleDown) return Future.value(null);
    return _tileSessionFuture ??= _createTileSession();
  }

  static Future<String?> _createTileSession() async {
    try {
      final res = await http
          .post(
            Uri.parse('https://tile.googleapis.com/v1/createSession?key=$_apiKey'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'mapType': 'roadmap', 'language': 'en-US', 'region': 'PH'}),
          )
          .timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) {
        final session = jsonDecode(res.body)['session'];
        if (session is String && session.isNotEmpty) {
          _tileSession = session;
          return session;
        }
      }
      debugPrint('Map Tiles session failed: ${res.statusCode} ${res.body}');
      String reason = '';
      try {
        reason = (jsonDecode(res.body)['error']?['message'] ?? '').toString();
      } catch (_) {}
      lastTileError = 'HTTP ${res.statusCode}${reason.isEmpty ? '' : ': $reason'}';
      _markGoogleDown(lastTileError!);
    } catch (e) {
      debugPrint('Map Tiles session error: $e');
      lastTileError = e.toString();
      _markGoogleDown(lastTileError!);
    }
    _tileSessionFuture = null; // allow a retry next time
    return null;
  }

  /// The tile URL for flutter_map, or null while there is no Google session.
  static String? get tileUrlTemplate => (googleDown || _tileSession == null)
      ? null
      : 'https://tile.googleapis.com/v1/2dtiles/{z}/{x}/{y}?session=$_tileSession&key=$_apiKey';

  /// Road distance between two points.
  /// 1) Google Routes while Google is healthy.
  /// 2) If Google has no key / is down / fails, OpenStreetMap (OSRM) instead,
  ///    and Google is switched off for the rest of the session.
  /// Throws only if BOTH fail (the caller then uses its straight-line estimate).
  static Future<Map<String, dynamic>> calculateRoute({
    required double originLat,
    required double originLng,
    required double destLat,
    required double destLng,
  }) async {
    if (hasKey && !googleDown) {
      try {
        final r = await _googleRoute(originLat, originLng, destLat, destLng);
        r['source'] = 'google';
        return r;
      } catch (e) {
        debugPrint('Google Routes failed, switching to OpenStreetMap: $e');
        _markGoogleDown('Routes: $e');
      }
    }
    final r = await _osmRoute(originLat, originLng, destLat, destLng);
    r['source'] = 'osm';
    return r;
  }

  /// OpenStreetMap road distance from the public OSRM server (no key needed).
  static Future<Map<String, dynamic>> _osmRoute(
      double originLat, double originLng, double destLat, double destLng) async {
    final url = Uri.parse(
        'https://router.project-osrm.org/route/v1/driving/$originLng,$originLat;$destLng,$destLat?overview=false');
    final response = await http.get(url).timeout(const Duration(seconds: 10));
    if (response.statusCode != 200) {
      throw 'OSRM failed: ${response.statusCode}';
    }
    final data = jsonDecode(response.body);
    final routes = data['routes'];
    if (data['code'] == 'Ok' && routes is List && routes.isNotEmpty) {
      final meters = (routes[0]['distance'] as num).toDouble();
      final seconds = (routes[0]['duration'] as num?)?.toDouble() ?? 0;
      return {
        'distanceKm': meters / 1000.0,
        'duration': '${seconds.round()}s',
        'polyline': '',
      };
    }
    throw 'OSRM found no route';
  }

  static Future<Map<String, dynamic>> _googleRoute(
      double originLat, double originLng, double destLat, double destLng) async {

    final url = Uri.parse('https://routes.googleapis.com/directions/v2:computeRoutes');

    final body = {
      "origin": {
        "location": {
          "latLng": {
            "latitude": originLat,
            "longitude": originLng,
          }
        }
      },
      "destination": {
        "location": {
          "latLng": {
            "latitude": destLat,
            "longitude": destLng,
          }
        }
      },
      "travelMode": "DRIVING",
      "routingPreference": "TRAFFIC_AWARE",
      "computeAlternativeRoutes": false,
      "routeModifiers": {
        "avoidTolls": true,
        "avoidHighways": false,
        "avoidFerries": false
      },
      "languageCode": "en-US",
      "units": "METRIC"
    };

    final response = await http.post(
      url,
      headers: {
        'Content-Type': 'application/json',
        'X-Goog-Api-Key': _apiKey,
        'X-Goog-FieldMask':
            'routes.distanceMeters,routes.duration,routes.polyline.encodedPolyline',
      },
      body: jsonEncode(body),
    ).timeout(const Duration(seconds: 8));

    if (response.statusCode == 200) {
      final data = jsonDecode(response.body);
      if (data['routes'] != null && (data['routes'] as List).isNotEmpty) {
        final route = data['routes'][0];
        final distanceMeters = route['distanceMeters'] as int;
        return {
          'distanceKm': distanceMeters / 1000.0,
          'duration': route['duration'],
          'polyline': route['polyline']['encodedPolyline'],
        };
      }
      throw 'No routes found';
    } else {
      debugPrint('Routes API Error: ${response.body}');
      throw 'Failed to calculate route: ${response.statusCode}';
    }
  }
}
