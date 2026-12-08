import 'dart:convert';
import 'dart:math';
import 'dart:typed_data'; // <-- ADDED for Uint8List
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:geolocator/geolocator.dart';
import 'package:image_picker/image_picker.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:intl/intl.dart';
import 'inventory_data.dart';
import 'session_service.dart';
import 'image_upload_service.dart'; // <-- ADDED IMPORT
import 'delivery_service.dart'; // the `deliveries` collection
import 'delivery_schedule.dart'; // the customer's chosen delivery date/time rules

class DeliveryDashboard extends StatefulWidget {
  const DeliveryDashboard({super.key});

  @override
  State<DeliveryDashboard> createState() => _DeliveryDashboardState();
}

class _DeliveryDashboardState extends State<DeliveryDashboard>
    with SingleTickerProviderStateMixin {
  String? _assignedBranchId;
  String _driverName = 'Driver';
  // The signed-in rider. An order is "mine" when claimedByUid matches this.
  String get _myUid => FirebaseAuth.instance.currentUser?.uid ?? '';
  // Order ids whose CLAIM button was tapped and is waiting for the server.
  final Set<String> _claiming = <String>{};
  // How many released orders wait to be claimed (shown on the CLAIM tab label).
  final ValueNotifier<int> _availableCount = ValueNotifier<int>(0);

  Position? _currentPosition;
  bool _isLocating = false;
  bool _isOptimizing = false;
  late TabController _tabController;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 4, vsync: this);
    _loadDriverInfo();
    _fetchCurrentLocation();
  }

  @override
  void dispose() {
    _tabController.dispose();
    _availableCount.dispose();
    super.dispose();
  }

  Future<void> _loadDriverInfo() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user != null) {
      final userData = await InventoryData.getUserData(user.uid);
      if (mounted) {
        setState(() {
          _assignedBranchId = userData?['branchId'];
          // Built from first / middle / last name (so there is a space
          // between them). The old code used userData['name'], which
          // employee accounts do not have, and fell back to the e-mail
          // prefix ("juandelacruz") -- that is why names had no spaces.
          _driverName = _fullName(userData, user.email);
        });
      }
    }
  }

  Future<void> _fetchCurrentLocation() async {
    setState(() => _isLocating = true);
    try {
      bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        setState(() => _isLocating = false);
        return;
      }
      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
        if (permission == LocationPermission.denied) {
          setState(() => _isLocating = false);
          return;
        }
      }
      if (permission == LocationPermission.deniedForever) {
        setState(() => _isLocating = false);
        return;
      }
      Position pos = await Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.high);
      if (mounted) {
        setState(() {
          _currentPosition = pos;
          _isLocating = false;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _isLocating = false);
    }
  }

  // Multi-stop route optimization by nearest-neighbor distance
  Future<void> _optimizeRoute(List<Map<String, dynamic>> activeOrders) async {
    if (activeOrders.length <= 1) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content:
          Text('At least 2 active stops are required to optimize route.')));
      return;
    }

    setState(() => _isOptimizing = true);

    try {
      // Driver starting coordinate (or default Metro Manila/Meycauayan center if GPS disabled)
      double startLat = _currentPosition?.latitude ?? 14.7410;
      double startLng = _currentPosition?.longitude ?? 120.9634;

      List<Map<String, dynamic>> unvisited = List.from(activeOrders);
      List<Map<String, dynamic>> sortedRoute = [];

      double currLat = startLat;
      double currLng = startLng;

      while (unvisited.isNotEmpty) {
        int nearestIdx = 0;
        double minDistance = double.infinity;

        for (int i = 0; i < unvisited.length; i++) {
          final order = unvisited[i];
          final lat =
          (order['deliveryLat'] ?? order['lat'] ?? 14.7410) as double;
          final lng =
          (order['deliveryLng'] ?? order['lng'] ?? 120.9634) as double;

          double d = _calculateHaversine(currLat, currLng, lat, lng);
          if (d < minDistance) {
            minDistance = d;
            nearestIdx = i;
          }
        }

        final nextStop = unvisited.removeAt(nearestIdx);
        sortedRoute.add(nextStop);

        currLat =
        (nextStop['deliveryLat'] ?? nextStop['lat'] ?? 14.7410) as double;
        currLng =
        (nextStop['deliveryLng'] ?? nextStop['lng'] ?? 120.9634) as double;
      }

      await InventoryData.updateDeliverySequence(sortedRoute);

      if (mounted) {
        setState(() => _isOptimizing = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(
              '✨ Route optimized! Arranged ${sortedRoute.length} stops by shortest driving distance.'),
          backgroundColor: Colors.green[700],
        ));
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isOptimizing = false);
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Error optimizing route: $e')));
      }
    }
  }

  double _calculateHaversine(
      double lat1, double lon1, double lat2, double lon2) {
    const p = 0.017453292519943295; // Math.PI / 180
    final a = 0.5 -
        cos((lat2 - lat1) * p) / 2 +
        cos(lat1 * p) * cos(lat2 * p) * (1 - cos((lon2 - lon1) * p)) / 2;
    return 12742 * asin(sqrt(a)); // 2 * R; R = 6371 km
  }

  void _launchNavigation(String address) async {
    final query = Uri.encodeComponent(address);
    final url =
    Uri.parse('https://www.google.com/maps/search/?api=1&query=$query');
    if (await canLaunchUrl(url)) {
      await launchUrl(url, mode: LaunchMode.externalApplication);
    } else {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Could not launch maps app.')));
      }
    }
  }

  void _callCustomer(String phone) async {
    final url = Uri.parse('tel:$phone');
    if (await canLaunchUrl(url)) {
      await launchUrl(url);
    } else {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Could not place phone call.')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return Scaffold(
      backgroundColor:
      isDark ? const Color(0xFF121212) : const Color(0xFFF9FAFB),
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // FittedBox shrinks the title to fit instead of cutting it off
            // with "..." when the phone screen is narrow.
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                'REAL-TIME DELIVERY ROUTING',
                maxLines: 1,
                style: GoogleFonts.cormorantGaramond(
                  fontWeight: FontWeight.bold,
                  fontSize: 18,
                  letterSpacing: 1.2,
                ),
              ),
            ),
            Text(
              'Driver: $_driverName',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: GoogleFonts.inter(fontSize: 11, color: Colors.white70),
            ),
          ],
        ),
        backgroundColor: isDark ? Colors.black : const Color(0xFF1E293B),
        foregroundColor: Colors.white,
        elevation: 2,
        actions: [
          IconButton(
            icon: Icon(_isLocating ? Icons.gps_fixed : Icons.my_location,
                color: Colors.amber),
            tooltip: 'Update GPS Location',
            onPressed: _fetchCurrentLocation,
          ),
          IconButton(
            icon: const Icon(Icons.logout),
            // Signs out, then rebuilds the app from the login-checker. (The old
            // code popped this screen, which left a black screen when the
            // dashboard was the only one open.)
            onPressed: () => SessionService.logout(context),
          ),
        ],
      ),
      // The tabs live at the BOTTOM of the screen (easier to reach with a thumb).
      bottomNavigationBar: Material(
        color: isDark ? Colors.black : const Color(0xFF1E293B),
        elevation: 8,
        child: SafeArea(
          top: false,
          child: TabBar(
            controller: _tabController,
            indicatorColor: Colors.amber,
            labelColor: Colors.amber,
            unselectedLabelColor: Colors.white60,
            labelStyle: const TextStyle(fontWeight: FontWeight.bold, fontSize: 10),
            labelPadding: const EdgeInsets.symmetric(horizontal: 2),
            tabs: [
              Tab(
                icon: const Icon(Icons.inventory_2_outlined),
                // Live count of orders waiting to be claimed.
                child: ValueListenableBuilder<int>(
                  valueListenable: _availableCount,
                  builder: (_, n, __) => Text(n > 0 ? 'CLAIM ($n)' : 'CLAIM'),
                ),
              ),
              const Tab(icon: Icon(Icons.alt_route), text: 'ACTIVE ROUTE'),
              const Tab(icon: Icon(Icons.task_alt), text: 'DELIVERED'),
              const Tab(icon: Icon(Icons.report_problem_outlined), text: 'FAILED'),
            ],
          ),
        ),
      ),
      body: StreamBuilder<List<Map<String, dynamic>>>(
        stream: InventoryData.deliveryOrdersStream(branchId: _assignedBranchId),
        builder: (context, snapshot) {
          // The delivery records (collection `deliveries`) are read next to the
          // orders. A slow or missing record never blocks the screen: the order
          // itself is the fallback.
          return StreamBuilder<Map<String, Map<String, dynamic>>>(
            stream: DeliveryService.streamById(branchId: _assignedBranchId),
            builder: (context, deliverySnap) {
              final deliveries = deliverySnap.data ?? const <String, Map<String, dynamic>>{};
              return _buildBody(context, snapshot, deliveries,
                  deliverySnap.hasData, isDark);
            },
          );
        },
      ),
    );
  }

  Widget _buildBody(
      BuildContext context,
      AsyncSnapshot<List<Map<String, dynamic>>> snapshot,
      Map<String, Map<String, dynamic>> deliveries,
      bool deliveriesLoaded,
      bool isDark) {
    if (snapshot.connectionState == ConnectionState.waiting) {
      return const Center(
          child: CircularProgressIndicator(color: Colors.amber));
    }

    // Each order gets its delivery record (collection `deliveries`)
    // laid over it, so the tabs below read one merged map per order.
    final rawOrders = snapshot.data ?? [];
    final allOrders = rawOrders
        .map((o) => DeliveryService.overlay(o, deliveries[o['id']?.toString()]))
        .toList();

    // Only orders an admin has released for dispatch appear on the
    // driver's route (see _isReadyForDriver). Pending / processing
    // orders and walk-in orders stay hidden until then.
    final readyOrders = allOrders.where(_isReadyForDriver).toList();

    // CLAIM RULE: a released order ("In Transit") is shown to every rider of
    // the branch as AVAILABLE until one rider claims it. After that it
    // belongs to that rider only and disappears from everybody else's screen.
    final availableOrders = readyOrders.where(_isAvailableToClaim).toList();
    // Newest release on top: sort by the time staff released it (latest first),
    // falling back to the last update time for older orders.
    DateTime stamp(Map<String, dynamic> o) =>
        _asDate(o['releasedAt']) ??
        _asDate(o['updated_at']) ??
        _asDate(o['updatedAt']) ??
        DateTime.fromMillisecondsSinceEpoch(0);
    availableOrders.sort((a, b) => stamp(b).compareTo(stamp(a)));
    // Tell the CLAIM tab label how many are waiting (after this frame is drawn).
    final waiting = availableOrders.length;
    if (_availableCount.value != waiting) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _availableCount.value = waiting;
      });
    }
    final activeOrders = readyOrders.where(_isMine).toList();

    // Sort active orders by stopSequence if present
    activeOrders.sort((a, b) {
      final seqA = a['stopSequence'] ?? 999;
      final seqB = b['stopSequence'] ?? 999;
      return seqA.compareTo(seqB);
    });

    final deliveredOrders = allOrders
        .where((o) =>
    (o['status'] ?? '').toString().toLowerCase() == 'delivered' ||
        (o['delivery_status'] ?? '').toString().toLowerCase() ==
            'delivered')
        .toList();

    // Newest delivery first (latest POD time / delivered time on top).
    deliveredOrders.sort((a, b) {
      final ta = _deliveredTime(a);
      final tb = _deliveredTime(b);
      if (ta == null && tb == null) return 0;
      if (ta == null) return 1; // no time -> bottom
      if (tb == null) return -1;
      return tb.compareTo(ta); // bigger (newer) time first
    });

    // Orders the rider could not hand over (customer not home, refused...).
    final failedOrders = allOrders.where(_isFailed).toList();
    failedOrders.sort((a, b) {
      final ta = _asDate(a['failedAt']);
      final tb = _asDate(b['failedAt']);
      if (ta == null && tb == null) return 0;
      if (ta == null) return 1;
      if (tb == null) return -1;
      return tb.compareTo(ta); // newest failure first
    });

    return TabBarView(
      controller: _tabController,
      children: [
        _buildClaimTab(context, availableOrders, isDark),
        _buildActiveRouteTab(context, activeOrders, isDark),
        _buildPODHistoryTab(context, deliveredOrders, isDark),
        _buildFailedTab(context, failedOrders, isDark),
      ],
    );
  }

  /// The CLAIM tab: released orders nobody has claimed yet, newest first.
  Widget _buildClaimTab(BuildContext context,
      List<Map<String, dynamic>> available, bool isDark) {
    if (available.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.inventory_2_outlined, size: 72, color: Colors.grey[400]),
              const SizedBox(height: 16),
              Text('No orders to claim right now.',
                  textAlign: TextAlign.center,
                  style: GoogleFonts.inter(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                      color: Colors.grey[600])),
              const SizedBox(height: 8),
              const Text(
                  'Orders the shop releases for delivery show up here. Claimed orders move to ACTIVE ROUTE.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.grey)),
            ],
          ),
        ),
      );
    }
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: _availableSection(context, available, isDark),
      ),
    );
  }

  Widget _buildActiveRouteTab(BuildContext context,
      List<Map<String, dynamic>> activeOrders, bool isDark) {
    if (activeOrders.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.local_shipping_outlined,
                size: 72, color: Colors.grey[400]),
            const SizedBox(height: 16),
            Text(
              'No pending deliveries on your route!',
              style: GoogleFonts.inter(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                  color: Colors.grey[600]),
            ),
            const SizedBox(height: 8),
            const Text('All dispatch stops are completed.',
                style: TextStyle(color: Colors.grey)),
          ],
        ),
      );
    }

    final outForDeliveryCount = activeOrders
        .where((o) =>
    (o['status'] ?? '').toString().toLowerCase() == 'out_for_delivery')
        .length;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Route Summary Header Card
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: isDark
                    ? [const Color(0xFF1E293B), const Color(0xFF0F172A)]
                    : [const Color(0xFF0F172A), const Color(0xFF1E293B)],
              ),
              borderRadius: BorderRadius.circular(16),
              boxShadow: const [
                BoxShadow(color: Colors.black12, blurRadius: 10)
              ],
            ),
            child: Column(
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    // Expanded = "take only the space the button leaves free",
                    // so the text can never push the button off the screen.
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('DISPATCH RUN SUMMARY',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: GoogleFonts.inter(
                                  color: Colors.amber,
                                  fontWeight: FontWeight.w900,
                                  fontSize: 11,
                                  letterSpacing: 1.0)),
                          const SizedBox(height: 4),
                          Text('${activeOrders.length} Remaining Stops',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: GoogleFonts.inter(
                                  color: Colors.white,
                                  fontSize: 18,
                                  fontWeight: FontWeight.bold)),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    ElevatedButton.icon(
                      onPressed: _isOptimizing
                          ? null
                          : () => _optimizeRoute(activeOrders),
                      icon: _isOptimizing
                          ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: Colors.black))
                          : const Icon(Icons.auto_awesome, size: 16),
                      label:
                      Text(_isOptimizing ? 'SORTING...' : 'OPTIMIZE'),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.amber,
                        foregroundColor: Colors.black,
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(20)),
                        textStyle: const TextStyle(
                            fontWeight: FontWeight.bold, fontSize: 11),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                const Divider(color: Colors.white24),
                const SizedBox(height: 8),
                Row(
                  children: [
                    _buildRouteMetric('In Transit', '$outForDeliveryCount',
                        Icons.directions_car, Colors.lightBlue),
                    _buildRouteMetric(
                        'Current GPS',
                        _currentPosition != null ? 'Acquired' : 'Searching...',
                        Icons.location_on,
                        Colors.greenAccent),
                    _buildRouteMetric('Sequence', 'Shortest Route',
                        Icons.swap_calls, Colors.amberAccent),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 20),

          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(
                child: Text(
                  'MULTI-STOP SEQUENCE',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: GoogleFonts.inter(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      letterSpacing: 1.0,
                      color: Colors.grey[600]),
                ),
              ),
              Text(
                'Stop 1 to ${activeOrders.length}',
                style: const TextStyle(fontSize: 11, color: Colors.grey),
              ),
            ],
          ),
          const SizedBox(height: 12),

          ListView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: activeOrders.length,
            itemBuilder: (context, index) {
              final order = activeOrders[index];
              return _buildStopCard(
                  context, order, index + 1, activeOrders.length, isDark);
            },
          ),
        ],
      ),
    );
  }

  // ───────────────────────── claiming (new) ─────────────────────────

  /// Released by the shop (In Transit) and nobody owns it yet.
  bool _isAvailableToClaim(Map<String, dynamic> o) =>
      _normStatus(o) == 'in_transit' && (o['claimedByUid'] ?? '').toString().isEmpty;

  /// On MY route: I claimed it, or (older orders without a claim) it is
  /// already out for delivery under my account.
  bool _isMine(Map<String, dynamic> o) {
    final claimed = (o['claimedByUid'] ?? '').toString();
    if (claimed.isNotEmpty) return claimed == _myUid;
    if (_normStatus(o) == 'out_for_delivery') {
      final cu = (o['courierUid'] ?? '').toString();
      return cu.isEmpty || cu == _myUid;
    }
    return false;
  }

  /// "Released for delivery by Maria Santos (Staff) - Nov 09, 8:10 PM".
  String _releasedByText(Map<String, dynamic> o) {
    var name = (o['releasedByName'] ?? '').toString().trim();
    // Older records may hold an e-mail: show only the name part.
    if (name.contains('@')) name = name.split('@').first;
    if (name.isEmpty) return 'Released by: not recorded (older order)';
    final role = (o['releasedByRole'] ?? '').toString().trim();
    final at = _asDate(o['releasedAt']);
    final when = at != null ? ' - ${DateFormat('MMM dd, h:mm a').format(at)}' : '';
    return 'Released by: ${_prettyName(name)}${role.isNotEmpty ? ' ($role)' : ''}$when';
  }

  Future<void> _claimOrder(Map<String, dynamic> order) async {
    final id = order['id'].toString();
    if (_claiming.contains(id)) return;
    setState(() => _claiming.add(id));
    try {
      await DeliveryService.claimOrder(
        orderId: id,
        riderName: _driverName,
        riderBranchId: _assignedBranchId,
      );
      _toast('Order claimed. It is now on your ACTIVE ROUTE.');
      if (mounted) _tabController.animateTo(1);
    } on ClaimException catch (e) {
      _toast(e.message);
    } catch (e) {
      _toast('Could not claim the order: $e');
    } finally {
      if (mounted) setState(() => _claiming.remove(id));
    }
  }

  List<Widget> _availableSection(BuildContext context,
      List<Map<String, dynamic>> available, bool isDark) {
    if (available.isEmpty) return const [];
    return [
      Row(
        children: [
          const Icon(Icons.inventory_2_outlined, size: 16, color: Colors.orange),
          const SizedBox(width: 6),
          Expanded(
            child: Text('AVAILABLE TO CLAIM (${available.length})',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: GoogleFonts.inter(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 1.0,
                    color: Colors.orange[800])),
          ),
        ],
      ),
      const SizedBox(height: 4),
      Text('Released by the shop. The first rider to claim it gets it.',
          style: TextStyle(fontSize: 11, color: Colors.grey[600])),
      const SizedBox(height: 10),
      for (final o in available) _buildClaimCard(context, o, isDark),
      const SizedBox(height: 12),
    ];
  }

  Widget _buildClaimCard(
      BuildContext context, Map<String, dynamic> order, bool isDark) {
    final id = order['id'].toString();
    final busy = _claiming.contains(id);
    final recipient = (order['recipientName'] ??
        order['customerName'] ??
        order['customer_name'] ??
        'Customer')
        .toString();
    final address = (order['deliveryAddress'] ??
        order['delivery_address'] ??
        order['address'] ??
        'No address provided')
        .toString();
    final total = num.tryParse((order['totalAmount'] ??
        order['totalPrice'] ??
        order['total_price'] ??
        order['total_amount'] ??
        0)
        .toString())
        ?.toDouble() ??
        0.0;
    final items = (order['items'] ?? order['flowers'] ?? []) as List<dynamic>;
    final sched = _scheduleOf(order);
    final shortId = id.length > 6 ? id.substring(id.length - 6) : id;

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      elevation: 2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: Colors.orange.withOpacity(0.6), width: 1.2),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text('Order #$shortId',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontWeight: FontWeight.bold, fontSize: 12, color: Colors.orange)),
                ),
                Text('₱${total.toStringAsFixed(2)}',
                    style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
              ],
            ),
            const SizedBox(height: 6),
            Text(recipient,
                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
            _metaLine(Icons.location_on_outlined, address),
            if (items.isNotEmpty)
              _metaLine(
                  Icons.local_florist_outlined,
                  'Items (${items.length}): ' +
                      items
                          .map((i) =>
                      '${i['name'] ?? 'Item'} x${i['qty'] ?? i['quantity'] ?? 1}')
                          .join(', ')),
            if (sched != null)
              _metaLine(
                  sched.asap ? Icons.bolt : Icons.event,
                  sched.asap ? 'Customer chose: ASAP' : 'Customer chose: ${sched.fullText}'),
            // Transparency: WHO released this order, visible BEFORE claiming.
            Container(
              margin: const EdgeInsets.only(top: 8),
              padding: const EdgeInsets.all(10),
              width: double.infinity,
              decoration: BoxDecoration(
                color: Colors.orange.withOpacity(isDark ? 0.18 : 0.08),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(Icons.badge_outlined, size: 16, color: Colors.orange),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(_releasedByText(order),
                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: busy ? null : () => _claimOrder(order),
                icon: busy
                    ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                    : const Icon(Icons.back_hand_outlined, size: 16),
                label: const FittedBox(
                    fit: BoxFit.scaleDown, child: Text('CLAIM THIS ORDER')),
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.orange[700],
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  textStyle: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // One of three equal-width stats. Expanded gives each the same share of
  // the row; FittedBox shrinks the content if the phone is narrow, so
  // nothing can overflow.
  Widget _buildRouteMetric(
      String label, String value, IconData icon, Color color) {
    return Expanded(
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: color, size: 16),
            const SizedBox(width: 6),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label,
                    style: const TextStyle(color: Colors.white54, fontSize: 10)),
                Text(value,
                    style: TextStyle(
                        color: color, fontWeight: FontWeight.bold, fontSize: 12)),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStopCard(BuildContext context, Map<String, dynamic> order,
      int stopIndex, int totalStops, bool isDark) {
    final status = _normStatus(order);
    // Website orders and app orders name the same thing differently, so each
    // line tries every known spelling. (The web checkout saves 'address',
    // 'customer_name' and 'total_price'.)
    final address = (order['deliveryAddress'] ?? order['delivery_address'] ?? order['address'] ?? '')
        .toString()
        .trim()
        .isEmpty
        ? 'No address provided'
        : (order['deliveryAddress'] ?? order['delivery_address'] ?? order['address']).toString();
    final recipient = order['recipientName'] ??
        order['customerName'] ??
        order['customer_name'] ??
        'Customer';
    final phone = order['recipientPhone'] ?? order['phone'] ?? 'N/A';
    // num.tryParse also copes with a price that was saved as text.
    final total = num.tryParse((order['totalAmount'] ??
        order['totalPrice'] ??
        order['total_price'] ??
        order['total_amount'] ??
        0)
        .toString())
        ?.toDouble() ??
        0.0;
    final items = (order['items'] ?? order['flowers'] ?? []) as List<dynamic>;

    Color statusColor;
    String statusLabel;
    switch (status) {
      case 'out_for_delivery':
        statusColor = Colors.indigo;
        statusLabel = 'IN TRANSIT';
        break;
      case 'in_transit':
      // Released by the shop, driver has not started yet.
        statusColor = Colors.orange;
        statusLabel = 'READY TO GO';
        break;
      default:
        statusColor = Colors.blue;
        statusLabel = status.replaceAll('_', ' ').toUpperCase();
    }

    return Card(
      margin: const EdgeInsets.only(bottom: 16),
      elevation: 3,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(
            color: status == 'out_for_delivery'
                ? Colors.indigo
                : Colors.transparent,
            width: 1.5),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Stop header banner
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                // Wrap = "put the next chip on a new line if there's no room".
                Expanded(
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: Colors.amber,
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Text(
                          'STOP #$stopIndex of $totalStops',
                          style: const TextStyle(
                              color: Colors.black,
                              fontWeight: FontWeight.bold,
                              fontSize: 11),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: statusColor.withOpacity(0.15),
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Text(
                          statusLabel,
                          style: TextStyle(
                              color: statusColor,
                              fontSize: 10,
                              fontWeight: FontWeight.bold),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '₱${total.toStringAsFixed(2)}',
                  style: const TextStyle(
                      fontWeight: FontWeight.bold, fontSize: 16),
                ),
              ],
            ),
            const SizedBox(height: 12),

            // When the CUSTOMER wants it: ASAP, or a date + time window.
            _scheduleBanner(order, isDark),
            const SizedBox(height: 12),

            // The delivery's own tracking number (set when the drive starts).
            if ((order['trackingNumber'] ?? '').toString().isNotEmpty) ...[
              _metaLine(Icons.confirmation_number_outlined,
                  'Tracking No: ${order['trackingNumber']}'),
              const SizedBox(height: 8),
            ],

            // Recipient & Contact
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Row(
                    children: [
                      const Icon(Icons.person, size: 18, color: Colors.grey),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          recipient,
                          style: const TextStyle(
                              fontWeight: FontWeight.bold, fontSize: 15),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
                if (phone != 'N/A')
                  IconButton(
                    icon:
                    const Icon(Icons.phone_forwarded, color: Colors.green),
                    tooltip: 'Call Recipient',
                    onPressed: () => _callCustomer(phone),
                  ),
              ],
            ),
            if (phone != 'N/A')
              Padding(
                padding: const EdgeInsets.only(left: 26),
                child: Text('Tel: $phone',
                    style: TextStyle(fontSize: 12, color: Colors.grey[600])),
              ),
            const SizedBox(height: 8),

            // Address & Navigation Link
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: isDark ? Colors.black26 : Colors.grey[100],
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(Icons.location_on, color: Colors.red, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(address,
                            style: const TextStyle(
                                fontSize: 13, fontWeight: FontWeight.w500)),
                        const SizedBox(height: 6),
                        InkWell(
                          onTap: () => _launchNavigation(address),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.navigation,
                                  size: 14, color: Colors.blue),
                              SizedBox(width: 4),
                              Text('Open GPS Navigation',
                                  style: TextStyle(
                                      color: Colors.blue,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 12)),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),

            // A custom AR bouquet: the photo, so the rider knows what to hand over.
            if (order['isCustomBouquet'] == true && order['bouquet'] is Map) ...[
              _bouquetSummary(order,
                  primary: isDark ? Colors.white : Colors.black87,
                  secondary: Colors.grey[600]),
              const SizedBox(height: 12),
            ] else
            // Order Items
              if (items.isNotEmpty) ...[
                Text(
                  'Items (${items.length}): ' +
                      items
                          .map((i) =>
                      '${i['name'] ?? 'Item'} x${i['qty'] ?? i['quantity'] ?? 1}')
                          .join(', '),
                  style: TextStyle(fontSize: 12, color: Colors.grey[600]),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 12),
              ],

            _metaLine(Icons.badge_outlined, _releasedByText(order)),
            const SizedBox(height: 10),

            // Actions
            Row(
              children: [
                if (status != 'out_for_delivery')
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () => _startDrive(order),
                      icon: const Icon(Icons.directions_car, size: 16),
                      // FittedBox shrinks the label instead of wrapping or clipping it.
                      label: const FittedBox(
                          fit: BoxFit.scaleDown, child: Text('START DRIVE')),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12)),
                      ),
                    ),
                  ),
                if (status != 'out_for_delivery') const SizedBox(width: 8),
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: () => _showPODModal(context, order),
                    icon: const Icon(Icons.camera_alt, size: 16),
                    label: const FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text('MARK DELIVERED & PROOF')),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.green,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12)),
                      textStyle: const TextStyle(
                          fontWeight: FontWeight.bold, fontSize: 11),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            // The rider could not hand the order over. Only possible once the
            // drive has started (an order still "ready to go" has no attempt yet).
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: status == 'out_for_delivery'
                    ? () => _showFailedModal(context, order)
                    : null,
                icon: const Icon(Icons.report_problem_outlined, size: 16),
                label: const FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text('DELIVERY FAILED / NOT RECEIVED')),
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.red,
                  side: BorderSide(
                      color: status == 'out_for_delivery'
                          ? Colors.red
                          : Colors.grey.withOpacity(0.4)),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12)),
                  textStyle: const TextStyle(
                      fontWeight: FontWeight.bold, fontSize: 11),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPODHistoryTab(BuildContext context,
      List<Map<String, dynamic>> deliveredOrders, bool isDark) {
    if (deliveredOrders.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.verified, size: 72, color: Colors.grey[400]),
            const SizedBox(height: 16),
            Text(
              'No delivered proof records yet.',
              style: GoogleFonts.inter(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                  color: Colors.grey[600]),
            ),
          ],
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.all(16),
      itemCount: deliveredOrders.length,
      itemBuilder: (context, index) {
        final order = deliveredOrders[index];
        final recipient = order['podRecipient'] ??
            order['recipientName'] ??
            order['customerName'] ??
            'Customer';
        final courier = _prettyName(
            (order['courierName'] ?? order['driverName'] ?? 'Driver').toString());
        final sched = _scheduleOf(order);
        final address = order['deliveryAddress'] ?? 'No address';
        final photo =
        (order['proofOfDeliveryPhoto'] ?? order['podPhotoUrl']) as String?;
        final notes = order['deliveryNotes'] as String?;
        final time = _deliveredTime(order);
        final timestamp = time != null
            ? DateFormat('MMM dd, yyyy - h:mm a').format(time)
            : 'Recently Delivered';

        return Card(
          margin: const EdgeInsets.only(bottom: 16),
          shape:
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Row(
                      children: [
                        Icon(Icons.check_circle, color: Colors.green, size: 20),
                        SizedBox(width: 6),
                        Text('DELIVERED',
                            style: TextStyle(
                                color: Colors.green,
                                fontWeight: FontWeight.bold,
                                fontSize: 13)),
                      ],
                    ),
                    // Flexible: a long date can shrink instead of overflowing.
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(timestamp,
                          textAlign: TextAlign.right,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style:
                          const TextStyle(fontSize: 11, color: Colors.grey)),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(recipient,
                    style: const TextStyle(
                        fontWeight: FontWeight.bold, fontSize: 16)),
                Text(address,
                    style: TextStyle(fontSize: 12, color: Colors.grey[600])),
                const SizedBox(height: 8),
                if ((order['trackingNumber'] ?? '').toString().isNotEmpty)
                  _metaLine(Icons.confirmation_number_outlined,
                      'Tracking No: ${order['trackingNumber']}'),
                _metaLine(Icons.local_shipping_outlined, 'Delivered by $courier'),
                if (sched != null)
                  _metaLine(
                      sched.asap ? Icons.bolt : Icons.event,
                      sched.asap
                          ? 'Customer chose: ASAP'
                          : 'Customer chose: ${sched.fullText}'),
                const SizedBox(height: 8),
                if (photo != null && photo.isNotEmpty) ...[
                  const Text('Proof of Delivery Photo:',
                      style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: Colors.grey)),
                  const SizedBox(height: 6),
                  GestureDetector(
                    onTap: () => _showFullPhotoDialog(context, order),
                    child: Container(
                      height: 150,
                      width: double.infinity,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(12),
                        color: Colors.black,
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            _buildImageFromBase64OrUrl(photo),
                            Positioned(
                              bottom: 8,
                              right: 8,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 10, vertical: 4),
                                decoration: BoxDecoration(
                                    color: Colors.black54,
                                    borderRadius: BorderRadius.circular(20)),
                                child: const Row(
                                  children: [
                                    Icon(Icons.zoom_in,
                                        color: Colors.white, size: 14),
                                    SizedBox(width: 4),
                                    Text('View Photo',
                                        style: TextStyle(
                                            color: Colors.white, fontSize: 10)),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
                if (notes != null && notes.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text('Delivery Note: $notes',
                      style: const TextStyle(
                          fontSize: 12, fontStyle: FontStyle.italic)),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  // ---------- customer's chosen delivery time ----------

  /// The banner on every stop: ASAP, or the date + time window the customer
  /// picked at checkout, with a live "opens in / open now / overdue" chip.
  Widget _scheduleBanner(Map<String, dynamic> order, bool isDark) {
    final sched = _scheduleOf(order);
    if (sched == null) {
      // Older orders (or website orders) saved before scheduling existed.
      return Row(
        children: [
          Icon(Icons.schedule, size: 16, color: Colors.grey[500]),
          const SizedBox(width: 8),
          Expanded(
            child: Text('No delivery time specified by the customer',
                style: TextStyle(fontSize: 12, color: Colors.grey[600])),
          ),
        ],
      );
    }

    final timing = _timingOf(sched);
    final color = sched.asap ? Colors.deepOrange : Colors.indigo;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: color.withOpacity(isDark ? 0.18 : 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withOpacity(0.4)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(sched.asap ? Icons.bolt : Icons.event, color: color, size: 22),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  sched.asap ? 'ASAP - DELIVER AS SOON AS POSSIBLE' : 'SCHEDULED DELIVERY',
                  style: TextStyle(
                      color: color,
                      fontWeight: FontWeight.w800,
                      fontSize: 11,
                      letterSpacing: 0.6),
                ),
                const SizedBox(height: 4),
                if (sched.asap)
                  Text('The customer chose the earliest delivery.',
                      style: TextStyle(fontSize: 12, color: Colors.grey[600]))
                else ...[
                  Text(sched.dateText,
                      style: const TextStyle(
                          fontSize: 14, fontWeight: FontWeight.bold)),
                  if (sched.slotText.isNotEmpty)
                    Text(sched.slotText,
                        style: const TextStyle(
                            fontSize: 13, fontWeight: FontWeight.w600)),
                ],
                if (timing != null) ...[
                  const SizedBox(height: 8),
                  // Wrap: the chip drops to the next line on narrow phones.
                  Wrap(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: timing.color.withOpacity(0.15),
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Text(timing.text,
                            style: TextStyle(
                                color: timing.color,
                                fontWeight: FontWeight.bold,
                                fontSize: 11)),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// One small "icon  text" line (wraps instead of overflowing).
  Widget _metaLine(IconData icon, String text) => Padding(
    padding: const EdgeInsets.only(top: 4),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 14, color: Colors.grey[600]),
        const SizedBox(width: 6),
        Expanded(
          child: Text(text,
              style: TextStyle(fontSize: 12, color: Colors.grey[600])),
        ),
      ],
    ),
  );

  // ---------- FAILED DELIVERY tab ----------

  bool _isFailed(Map<String, dynamic> o) =>
      _normStatus(o) == 'delivery_failed' ||
          (o['delivery_status'] ?? '').toString().toLowerCase() == 'failed';

  Widget _buildFailedTab(BuildContext context,
      List<Map<String, dynamic>> failedOrders, bool isDark) {
    if (failedOrders.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.report_problem_outlined,
                  size: 72, color: Colors.grey[400]),
              const SizedBox(height: 16),
              Text(
                'No failed deliveries.',
                textAlign: TextAlign.center,
                style: GoogleFonts.inter(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: Colors.grey[600]),
              ),
              const SizedBox(height: 8),
              const Text(
                'Orders that could not be handed over (customer not home, refused, wrong address...) show up here.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.grey),
              ),
            ],
          ),
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.all(16),
      itemCount: failedOrders.length,
      itemBuilder: (context, index) {
        final order = failedOrders[index];
        final recipient = (order['recipientName'] ??
            order['customerName'] ??
            order['customer_name'] ??
            'Customer')
            .toString();
        final phone = (order['recipientPhone'] ?? order['phone'] ?? '').toString();
        final address = (order['deliveryAddress'] ??
            order['delivery_address'] ??
            order['address'] ??
            'No address')
            .toString();
        final reason = (order['failedReason'] ?? 'No reason given').toString();
        final notes = (order['failedNotes'] ?? '').toString();
        final photo = (order['failedPhoto'] ?? '').toString();
        final contactProof = (order['failedContactProof'] ?? '').toString();
        final by = _prettyName((order['failedBy'] ?? order['courierName'] ?? 'Driver').toString());
        final when = _asDate(order['failedAt']);
        final whenText = when != null
            ? DateFormat('MMM dd, yyyy - h:mm a').format(when)
            : 'Recently';
        final attempts = (order['deliveryAttemptCount'] is num)
            ? (order['deliveryAttemptCount'] as num).toInt()
            : 1;
        final sched = _scheduleOf(order);

        return Card(
          margin: const EdgeInsets.only(bottom: 16),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: Colors.red.withOpacity(0.5), width: 1.2),
          ),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.report_problem, color: Colors.red, size: 20),
                    const SizedBox(width: 6),
                    const Text('DELIVERY FAILED',
                        style: TextStyle(
                            color: Colors.red,
                            fontWeight: FontWeight.bold,
                            fontSize: 13)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(whenText,
                          textAlign: TextAlign.right,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style:
                          const TextStyle(fontSize: 11, color: Colors.grey)),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(recipient,
                    style: const TextStyle(
                        fontWeight: FontWeight.bold, fontSize: 16)),
                Text(address,
                    style: TextStyle(fontSize: 12, color: Colors.grey[600])),
                const SizedBox(height: 10),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.red.withOpacity(isDark ? 0.18 : 0.07),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('REASON',
                          style: TextStyle(
                              fontSize: 10,
                              letterSpacing: 0.8,
                              fontWeight: FontWeight.w700,
                              color: Colors.red[300])),
                      const SizedBox(height: 2),
                      Text(reason,
                          style: const TextStyle(
                              fontWeight: FontWeight.w600, fontSize: 14)),
                      if (notes.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Text('Note: $notes',
                            style: const TextStyle(
                                fontSize: 12, fontStyle: FontStyle.italic)),
                      ],
                    ],
                  ),
                ),
                if ((order['trackingNumber'] ?? '').toString().isNotEmpty)
                  _metaLine(Icons.confirmation_number_outlined,
                      'Tracking No: ${order['trackingNumber']}'),
                _metaLine(Icons.local_shipping_outlined, 'Reported by $by'),
                _metaLine(Icons.repeat, 'Delivery attempts: $attempts'),
                if (sched != null)
                  _metaLine(
                      sched.asap ? Icons.bolt : Icons.event,
                      sched.asap
                          ? 'Customer chose: ASAP'
                          : 'Customer chose: ${sched.fullText}'),
                if (photo.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  _metaLine(Icons.place_outlined, 'Location proof'),
                  const SizedBox(height: 4),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: Container(
                      height: 140,
                      width: double.infinity,
                      color: Colors.black,
                      child: _buildImageFromBase64OrUrl(photo),
                    ),
                  ),
                ],
                if (contactProof.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  _metaLine(Icons.phone_in_talk_outlined, 'Contact attempt proof'),
                  const SizedBox(height: 4),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: Container(
                      height: 140,
                      width: double.infinity,
                      color: Colors.black,
                      child: _buildImageFromBase64OrUrl(contactProof, fit: BoxFit.contain),
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                Text(
                  'To try again, the shop must release this order for delivery once more (set it back to In Transit).',
                  style: TextStyle(fontSize: 11, color: Colors.grey[600]),
                ),
                if (phone.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      onPressed: () => _callCustomer(phone),
                      icon: const Icon(Icons.phone_forwarded, size: 16),
                      label: const FittedBox(
                          fit: BoxFit.scaleDown, child: Text('CALL RECIPIENT')),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12)),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  void _showFailedModal(BuildContext context, Map<String, dynamic> order) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => _FailedDeliverySheet(
        order: order,
        driverName: _driverName,
        currentPos: _currentPosition,
      ),
    );
  }

  // The only statuses that mean "the shop has released this order to the
  // driver". Admins set 'in transit' on the Orders page (web writes
  // 'in transit', the app writes 'IN TRANSIT'); once the driver taps
  // START DRIVE the order becomes 'out_for_delivery'.
  static const Set<String> _dispatchStatuses = {'in_transit', 'out_for_delivery'};

  /// Reads the moment an order was delivered, whatever type it was saved as
  /// (Firestore Timestamp, DateTime, milliseconds number or text).
  /// Returns null when there is no usable time.
  DateTime? _deliveredTime(Map<String, dynamic> o) {
    final raw = o['podTimestamp'] ?? o['deliveredAt'];
    if (raw == null) return null;
    try {
      if (raw is DateTime) return raw;
      if (raw is num) return DateTime.fromMillisecondsSinceEpoch(raw.toInt());
      if (raw is String) return DateTime.tryParse(raw);
      return (raw as dynamic).toDate() as DateTime; // Firestore Timestamp
    } catch (_) {
      return null;
    }
  }

  /// Any saved time (Firestore Timestamp, DateTime, milliseconds, text) -> DateTime.
  DateTime? _asDate(dynamic raw) {
    if (raw == null) return null;
    try {
      if (raw is DateTime) return raw;
      if (raw is num) return DateTime.fromMillisecondsSinceEpoch(raw.toInt());
      if (raw is String) return DateTime.tryParse(raw);
      return (raw as dynamic).toDate() as DateTime; // Firestore Timestamp
    } catch (_) {
      return null;
    }
  }

  /// Lower-cases a status and turns spaces into underscores, so
  /// 'IN TRANSIT', 'in transit' and 'in_transit' are all the same word.
  String _normStatus(Map<String, dynamic> o) =>
      (o['status'] ?? '').toString().toLowerCase().trim().replaceAll(RegExp(r'\s+'), '_');

  /// True when this order belongs on the driver's active route.
  bool _isReadyForDriver(Map<String, dynamic> o) {
    final status = _normStatus(o);
    final deliveryStatus = (o['delivery_status'] ?? '').toString().toLowerCase();

    // Finished orders belong to the history tab, not the route.
    if (status == 'delivered' || deliveryStatus == 'delivered' || status == 'cancelled') {
      return false;
    }
    // Walk-in (POS) orders are handed over in the shop, never delivered.
    if ((o['type'] ?? 'WEB').toString().toUpperCase() == 'POS') return false;

    return _dispatchStatuses.contains(status);
  }

  Future<bool> _confirm(String title, String body, String yes) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true), child: Text(yes)),
        ],
      ),
    );
    return ok == true;
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  /// START DRIVE: the order becomes 'out_for_delivery' and the delivery
  /// record (collection `deliveries`) is opened with the rider's name.
  Future<void> _startDrive(Map<String, dynamic> order) async {
    try {
      await DeliveryService.startDrive(order: order, driverName: _driverName);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Order status updated to out for delivery')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e is ClaimException ? e.message : 'Error: $e')));
      }
    }
  }

  // --- PROOF OF DELIVERY (POD) PHOTO CAPTURE MODAL ---
  void _showPODModal(BuildContext context, Map<String, dynamic> order) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => _PODCaptureSheet(
        order: order,
        driverName: _driverName,
        currentPos: _currentPosition,
      ),
    );
  }

  Widget _buildImageFromBase64OrUrl(String strData,
      {BoxFit fit = BoxFit.cover}) {
    try {
      if (strData.startsWith('data:image') || strData.contains(';base64,')) {
        final base64Str = strData.split(',').last;
        final bytes = base64Decode(base64Str);
        return Image.memory(bytes, fit: fit);
      } else if (strData.startsWith('http://') ||
          strData.startsWith('https://')) {
        return Image.network(strData,
            fit: fit,
            errorBuilder: (c, e, s) =>
            const Icon(Icons.broken_image, size: 40));
      } else {
        final bytes = base64Decode(strData);
        return Image.memory(bytes, fit: fit);
      }
    } catch (e) {
      return Container(
        color: Colors.grey[800],
        child: const Center(
            child: Icon(Icons.broken_image, color: Colors.white54)),
      );
    }
  }

  void _showFullPhotoDialog(BuildContext context, Map<String, dynamic> order) {
    final photo =
    (order['proofOfDeliveryPhoto'] ?? order['podPhotoUrl']) as String?;
    final notes = order['deliveryNotes'] as String?;
    final recipient = (order['podRecipient'] ??
        order['recipientName'] ??
        order['customerName'] ??
        order['customer_name'])
        ?.toString() ??
        'N/A';
    final courier = _prettyName(
        (order['courierName'] ?? order['driverName'])?.toString() ?? 'N/A');
    final dialogSched = _scheduleOf(order);
    final time = _deliveredTime(order);
    final timestamp = time != null
        ? DateFormat('MMM dd, yyyy - h:mm a').format(time)
        : 'N/A';

    const amber = Color(0xFFF59E0B);

    showDialog(
      context: context,
      builder: (dialogContext) {
        final isDark = Theme.of(dialogContext).brightness == Brightness.dark;
        final bg = isDark ? const Color(0xFF1A1A1A) : const Color(0xFFFFFDF7);
        final textColor = isDark ? Colors.white : const Color(0xFF1F2937);
        final muted = isDark ? Colors.white60 : Colors.black54;
        final screen = MediaQuery.of(dialogContext).size;

        return Dialog(
          backgroundColor: bg,
          // Keeps a comfortable margin from the screen edges on any phone.
          insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: BorderSide(color: amber.withOpacity(0.6), width: 1.5),
          ),
          // The dialog can never be taller than 85% of the screen or wider
          // than 480px (tablets), and its content scrolls if it still does
          // not fit (small phones, landscape).
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: screen.height * 0.85,
              maxWidth: 480,
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(18, 12, 18, 18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.verified, color: amber, size: 20),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text('PROOF OF DELIVERY',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: GoogleFonts.cormorantGaramond(
                                fontWeight: FontWeight.bold,
                                fontSize: 19,
                                letterSpacing: 1.1,
                                color: textColor)),
                      ),
                      IconButton(
                        icon: Icon(Icons.close, color: muted),
                        onPressed: () => Navigator.pop(dialogContext),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  if (photo != null && photo.isNotEmpty)
                    ClipRRect(
                      borderRadius: BorderRadius.circular(16),
                      child: Container(
                        // Photo takes at most 45% of the screen height and
                        // is shown WHOLE (contain), never cropped. Pinch to zoom.
                        constraints:
                        BoxConstraints(maxHeight: screen.height * 0.45),
                        width: double.infinity,
                        color: Colors.black,
                        child: InteractiveViewer(
                          minScale: 1,
                          maxScale: 4,
                          child: _buildImageFromBase64OrUrl(photo,
                              fit: BoxFit.contain),
                        ),
                      ),
                    ),
                  const SizedBox(height: 14),
                  _podInfoRow(Icons.person_outline, 'Received by', recipient,
                      textColor, muted),
                  _podInfoRow(Icons.local_shipping_outlined, 'Delivered by',
                      courier, textColor, muted),
                  if (dialogSched != null)
                    _podInfoRow(
                        dialogSched.asap ? Icons.bolt : Icons.event,
                        'Customer chose',
                        dialogSched.asap ? 'ASAP (as soon as possible)' : dialogSched.fullText,
                        textColor,
                        muted),
                  _podInfoRow(Icons.schedule, 'Delivered on', timestamp,
                      textColor, muted),
                  if (notes != null && notes.isNotEmpty)
                    _podInfoRow(Icons.notes, 'Notes', notes, textColor, muted),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  // One "icon  label / value" line. Expanded + soft wrapping means long
  // names or notes wrap onto the next line instead of overflowing.
  Widget _podInfoRow(IconData icon, String label, String value,
      Color textColor, Color muted) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: const Color(0xFFF59E0B)),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label.toUpperCase(),
                    style: TextStyle(
                        fontSize: 10,
                        letterSpacing: 0.8,
                        fontWeight: FontWeight.w700,
                        color: muted)),
                const SizedBox(height: 2),
                Text(value,
                    style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: textColor)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// Stateful Bottom Sheet for Capturing Proof Photo & Notes
//
// Rules for the rider (enforced by this screen):
//  * Photo can ONLY come from the live camera (no gallery).
//  * "Received By" is the customer's name from the order - read-only.
//  * "Delivered By" is the logged-in rider's own name - read-only.
//  * The rider can only type optional delivery notes.
class _PODCaptureSheet extends StatefulWidget {
  final Map<String, dynamic> order;
  final String driverName;
  final Position? currentPos;

  const _PODCaptureSheet({
    required this.order,
    required this.driverName,
    this.currentPos,
  });

  @override
  State<_PODCaptureSheet> createState() => _PODCaptureSheetState();
}

class _PODCaptureSheetState extends State<_PODCaptureSheet> {
  // Brand colours (same amber as the app theme in main.dart).
  static const Color _amber = Color(0xFFF59E0B);

  Uint8List? _imageBytes; // the captured photo, kept in memory until upload
  bool _isSubmitting = false;
  final _notesController = TextEditingController();
  final ImagePicker _picker = ImagePicker();

  // Locked values - plain Strings (not TextEditingControllers) because
  // nothing on screen is allowed to change them.
  late final String _recipientName;
  late final String _courierName;

  @override
  void initState() {
    super.initState();
    // The website saves 'customer_name', the app saves 'customerName' /
    // 'recipientName', so we try every spelling and take the first one
    // that actually has text in it.
    String pick(List<String> keys, String fallback) {
      for (final k in keys) {
        final v = (widget.order[k] ?? '').toString().trim();
        if (v.isNotEmpty) return v;
      }
      return fallback;
    }

    _recipientName = pick(
        ['recipientName', 'customerName', 'customer_name'], 'Customer');
    // Always the signed-in rider - never a value typed by hand.
    _courierName = widget.driverName;
  }

  @override
  void dispose() {
    _notesController.dispose();
    super.dispose();
  }

  // Opens the phone camera. ImageSource.camera is hard-coded on purpose:
  // there is no way to pick an old photo from the gallery.
  Future<void> _takePhoto() async {
    try {
      final XFile? image = await _picker.pickImage(
        source: ImageSource.camera,
        preferredCameraDevice: CameraDevice.rear,
        maxWidth: 1024,
        imageQuality: 75,
      );
      if (image != null) {
        final bytes = await image.readAsBytes();
        if (mounted) setState(() => _imageBytes = bytes);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Could not open camera: $e')));
      }
    }
  }

  Future<void> _submitDelivery() async {
    if (_imageBytes == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content:
        Text('📸 Please take a Proof of Delivery photo before completing!'),
        backgroundColor: Colors.redAccent,
      ));
      return;
    }

    setState(() => _isSubmitting = true);

    try {
      final result = await ImageUploadService.uploadBytes(
        bytes: _imageBytes!,
        storagePath:
        'pos_proof/${widget.order['branchId'] ?? 'main'}/${widget.order['id']}.jpg',
        cloudinaryFolder: 'bloom/delivery_proof',
      );

      // The service updates the order status AND writes the delivery record
      // (collection `deliveries`).
      await DeliveryService.markDelivered(
        order: widget.order,
        driverName: _courierName, // locked: the signed-in rider
        recipientName: _recipientName, // locked: the order's customer
        notes: _notesController.text.trim(),
        photoUrl: result.url,
        lat: widget.currentPos?.latitude,
        lng: widget.currentPos?.longitude,
      );

      if (mounted) {
        Navigator.pop(context);
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('🎉 Order marked as DELIVERED with Proof of Delivery!'),
          backgroundColor: Colors.green,
        ));
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isSubmitting = false);
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Failed to submit POD: $e')));
      }
    }
  }

  // ---------- small reusable UI pieces ----------

  Widget _sectionLabel(String text, Color textColor) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Text(text,
        style: GoogleFonts.inter(
            fontWeight: FontWeight.w700,
            fontSize: 12,
            letterSpacing: 0.6,
            color: textColor)),
  );

  // A "looks like an input but cannot be edited" row with a lock icon.
  Widget _lockedField({
    required String value,
    required IconData icon,
    required Color fill,
    required Color border,
    required Color textColor,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: border),
      ),
      child: Row(
        children: [
          Icon(icon, size: 18, color: _amber),
          const SizedBox(width: 10),
          Expanded(
            child: Text(value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: GoogleFonts.inter(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: textColor)),
          ),
          Icon(Icons.lock_outline, size: 16, color: textColor.withOpacity(0.4)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    // Same palette family as the rest of the app (amber + warm light /
    // near-black dark).
    final sheetBg = isDark ? const Color(0xFF1A1A1A) : const Color(0xFFFFFDF7);
    final fieldFill =
    isDark ? const Color(0xFF262626) : const Color(0xFFF5F1E6);
    final borderCol = isDark ? Colors.white12 : Colors.black12;
    final textColor = isDark ? Colors.white : const Color(0xFF1F2937);
    final mutedColor = isDark ? Colors.white60 : Colors.black54;

    final media = MediaQuery.of(context);

    return ConstrainedBox(
      // Never taller than 92% of the screen, so the top never gets cut off.
      constraints: BoxConstraints(maxHeight: media.size.height * 0.92),
      child: Container(
        decoration: BoxDecoration(
          color: sheetBg,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
          border: Border(top: BorderSide(color: _amber.withOpacity(0.6), width: 2)),
        ),
        // SafeArea keeps the button above the phone's navigation bar;
        // viewInsets lifts the sheet when the keyboard opens.
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
                20, 12, 20, media.viewInsets.bottom + 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // drag handle
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                        color: mutedColor.withOpacity(0.4),
                        borderRadius: BorderRadius.circular(2)),
                  ),
                ),
                const SizedBox(height: 14),

                // header
                Row(
                  children: [
                    const Icon(Icons.verified, color: _amber, size: 22),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text('PROOF OF DELIVERY',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: GoogleFonts.cormorantGaramond(
                              fontWeight: FontWeight.bold,
                              fontSize: 20,
                              letterSpacing: 1.2,
                              color: textColor)),
                    ),
                    IconButton(
                      icon: Icon(Icons.close, color: mutedColor),
                      onPressed: () => Navigator.pop(context),
                    ),
                  ],
                ),
                const SizedBox(height: 4),

                // 1. PHOTO (camera only)
                _sectionLabel('1. DELIVERY PHOTO (REQUIRED)', mutedColor),
                Container(
                  height: 200,
                  width: double.infinity,
                  decoration: BoxDecoration(
                    color: fieldFill,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: _imageBytes != null ? Colors.green : _amber.withOpacity(0.5),
                      width: _imageBytes != null ? 2 : 1.2,
                    ),
                  ),
                  child: _imageBytes != null
                      ? ClipRRect(
                    borderRadius: BorderRadius.circular(14),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        Image.memory(_imageBytes!, fit: BoxFit.cover),
                        Positioned(
                          top: 8,
                          right: 8,
                          child: CircleAvatar(
                            backgroundColor: Colors.black54,
                            child: IconButton(
                              tooltip: 'Retake photo',
                              icon: const Icon(Icons.refresh,
                                  color: Colors.white, size: 20),
                              // Retake opens the camera straight away.
                              onPressed: _isSubmitting ? null : _takePhoto,
                            ),
                          ),
                        ),
                        Positioned(
                          bottom: 8,
                          left: 8,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 4),
                            decoration: BoxDecoration(
                                color: Colors.green,
                                borderRadius: BorderRadius.circular(12)),
                            child: const Row(
                              children: [
                                Icon(Icons.check,
                                    color: Colors.white, size: 14),
                                SizedBox(width: 4),
                                Text('Photo Attached',
                                    style: TextStyle(
                                        color: Colors.white,
                                        fontWeight: FontWeight.bold,
                                        fontSize: 11)),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  )
                      : Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.add_a_photo_outlined,
                          size: 44, color: _amber.withOpacity(0.8)),
                      const SizedBox(height: 10),
                      Text('Take a photo of the delivered bouquet',
                          style: TextStyle(color: mutedColor, fontSize: 12)),
                      const SizedBox(height: 14),
                      // The ONLY way to add a photo.
                      ElevatedButton.icon(
                        onPressed: _takePhoto,
                        icon: const Icon(Icons.camera_alt, size: 18),
                        label: const Text('OPEN CAMERA'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: _amber,
                          foregroundColor: Colors.black,
                          elevation: 0,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 22, vertical: 12),
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(24)),
                          textStyle: const TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: 12,
                              letterSpacing: 0.8),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 18),

                // 2. RECIPIENT (locked)
                _sectionLabel('2. RECEIVED BY (CUSTOMER)', mutedColor),
                _lockedField(
                  value: _recipientName,
                  icon: Icons.person_outline,
                  fill: fieldFill,
                  border: borderCol,
                  textColor: textColor,
                ),
                const SizedBox(height: 14),

                // 3. RIDER (locked)
                _sectionLabel('3. DELIVERED BY (RIDER)', mutedColor),
                _lockedField(
                  value: _courierName,
                  icon: Icons.local_shipping_outlined,
                  fill: fieldFill,
                  border: borderCol,
                  textColor: textColor,
                ),
                const SizedBox(height: 14),

                // 4. NOTES (the only editable text)
                _sectionLabel('4. DELIVERY NOTES (OPTIONAL)', mutedColor),
                TextField(
                  controller: _notesController,
                  maxLines: 2,
                  style: TextStyle(color: textColor, fontSize: 14),
                  cursorColor: _amber,
                  decoration: InputDecoration(
                    hintText: 'e.g. Handed directly to recipient at main entrance',
                    hintStyle: TextStyle(color: mutedColor, fontSize: 13),
                    filled: true,
                    fillColor: fieldFill,
                    contentPadding: const EdgeInsets.all(14),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide(color: borderCol),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: const BorderSide(color: _amber, width: 1.6),
                    ),
                  ),
                ),
                const SizedBox(height: 22),

                // SUBMIT
                SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: ElevatedButton(
                    onPressed: _isSubmitting ? null : _submitDelivery,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: _amber,
                      foregroundColor: Colors.black,
                      disabledBackgroundColor: _amber.withOpacity(0.5),
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16)),
                    ),
                    child: _isSubmitting
                        ? const SizedBox(
                        width: 22,
                        height: 22,
                        child: CircularProgressIndicator(
                            strokeWidth: 2.5, color: Colors.black))
                    // FittedBox shrinks the label instead of clipping it.
                        : FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.check_circle_outline, size: 20),
                          const SizedBox(width: 8),
                          Text('CONFIRM & COMPLETE DELIVERY',
                              style: GoogleFonts.inter(
                                  fontWeight: FontWeight.w800,
                                  fontSize: 14,
                                  letterSpacing: 0.6)),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}


// ---------------------------------------------------------------------------
// Rider name + customer's delivery time helpers (file-private)
// ---------------------------------------------------------------------------

/// "First Middle Last" with spaces. Employee accounts store firstName /
/// middleName / lastName (no single `name`), so they are joined here.
String _fullName(Map<String, dynamic>? d, String? email) {
  String t(String k) => (d?[k] ?? '').toString().trim();
  final parts = [t('firstName'), t('middleName'), t('lastName')]
      .where((p) => p.isNotEmpty)
      .toList();
  if (parts.isNotEmpty) return parts.join(' ');
  final full = t('fullName').isNotEmpty ? t('fullName') : t('name');
  if (full.isNotEmpty) return _prettyName(full);
  final prefix = (email ?? '').split('@').first;
  return prefix.isEmpty ? 'Courier Driver' : _prettyName(prefix);
}

/// Makes a stored name readable: "JuanDelaCruz" -> "Juan Dela Cruz",
/// "juan_dela.cruz" -> "Juan Dela Cruz". Names that are already spaced
/// are left as they are. (An all-lowercase run like "juandelacruz" cannot
/// be split by any program -- those old records need to be re-saved.)
String _prettyName(String raw) {
  var s = raw.replaceAll(RegExp(r'[_.]+'), ' ');
  s = s.replaceAllMapped(RegExp(r'([a-z])([A-Z])'), (m) => '${m[1]} ${m[2]}');
  s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  return s
      .split(' ')
      .map((w) => w.isEmpty ? w : '${w[0].toUpperCase()}${w.substring(1)}')
      .join(' ');
}

/// What the customer chose at checkout (order field `deliverySchedule`).
/// `start` / `end` are Manila wall-clock times (same container trick as
/// DeliveryScheduleRules), so they compare directly with manilaNow().
class _Sched {
  final bool asap;
  final DateTime? start;
  final DateTime? end;
  final String dateText;
  final String slotText;

  const _Sched({
    required this.asap,
    this.start,
    this.end,
    this.dateText = '',
    this.slotText = '',
  });

  String get fullText => asap
      ? 'As soon as possible'
      : (slotText.isEmpty ? dateText : '$dateText, $slotText');
}

/// null = the order has no schedule saved at all (older / website orders).
_Sched? _scheduleOf(Map<String, dynamic> order) {
  final s = order['deliverySchedule'];
  if (s is! Map) return null;
  if ((s['mode'] ?? '').toString() != 'scheduled') {
    return const _Sched(asap: true);
  }

  final date = DateTime.tryParse((s['date'] ?? '').toString());
  final slot = (s['slot'] ?? '').toString();
  if (date == null) {
    return const _Sched(asap: false, dateText: 'Scheduled (date not recorded)');
  }

  DateTime? at(String hhmm) {
    final p = hhmm.split(':');
    if (p.length < 2) return null;
    final h = int.tryParse(p[0]);
    final m = int.tryParse(p[1]);
    if (h == null || m == null) return null;
    return DateTime.utc(date.year, date.month, date.day, h, m);
  }

  final parts = slot.split('-');
  var label = slot;
  for (final known in DeliveryScheduleRules.slots) {
    if (known.value == slot) label = known.label;
  }

  return _Sched(
    asap: false,
    start: parts.length == 2 ? at(parts[0]) : null,
    end: parts.length == 2 ? at(parts[1]) : null,
    dateText: DateFormat('EEE, MMM d, yyyy').format(date),
    slotText: label,
  );
}

class _Timing {
  final String text;
  final Color color;
  const _Timing(this.text, this.color);
}

/// Where "now" sits against the customer's window: not yet / open / overdue.
/// null for ASAP orders (no window to compare with).
_Timing? _timingOf(_Sched s) {
  if (s.asap || s.start == null || s.end == null) return null;
  final now = DeliveryScheduleRules.manilaNow();
  if (now.isBefore(s.start!)) {
    return _Timing('Window opens in ${_fmtDuration(s.start!.difference(now))}',
        Colors.orange);
  }
  if (now.isBefore(s.end!)) {
    return _Timing(
        'Window open now - deliver before ${DateFormat('h:mm a').format(s.end!)}',
        Colors.green);
  }
  return _Timing('OVERDUE by ${_fmtDuration(now.difference(s.end!))}', Colors.red);
}

String _fmtDuration(Duration d) {
  if (d.inMinutes < 60) return '${d.inMinutes < 1 ? 1 : d.inMinutes} min';
  if (d.inHours < 24) {
    final m = d.inMinutes % 60;
    return m == 0 ? '${d.inHours} h' : '${d.inHours} h $m min';
  }
  final days = d.inDays;
  return '$days day${days == 1 ? '' : 's'}';
}

// ---------------------------------------------------------------------------
// FAILED DELIVERY sheet
//
// The rider records WHY the order could not be handed over. The order moves to
// status `delivery_failed` (it leaves the active route) and the details
// (reason, notes, photo, place, attempt history) go to the `deliveries`
// collection through DeliveryService.markFailed.
// ---------------------------------------------------------------------------
class _FailedDeliverySheet extends StatefulWidget {
  final Map<String, dynamic> order;
  final String driverName;
  final Position? currentPos;

  const _FailedDeliverySheet({
    required this.order,
    required this.driverName,
    this.currentPos,
  });

  @override
  State<_FailedDeliverySheet> createState() => _FailedDeliverySheetState();
}

class _FailedDeliverySheetState extends State<_FailedDeliverySheet> {
  static const Color _red = Color(0xFFDC2626);

  static const String _other = 'Other';
  static const List<String> _reasons = [
    'Customer not home / nobody to receive it',
    'Customer cannot be reached (no answer)',
    'Customer refused the order',
    'Wrong or incomplete address',
    'Address cannot be reached by the rider',
    'Customer asked to reschedule',
    _other,
  ];

  String? _reason;
  Uint8List? _photo; // REQUIRED location proof photo (camera only)
  Uint8List? _contactProof; // REQUIRED screenshot of the call / text attempt
  bool _isSubmitting = false;
  final _notesController = TextEditingController();
  final ImagePicker _picker = ImagePicker();

  @override
  void dispose() {
    _notesController.dispose();
    super.dispose();
  }

  // Camera only, same rule as the proof-of-delivery photo.
  Future<void> _takePhoto() async {
    try {
      final XFile? image = await _picker.pickImage(
        source: ImageSource.camera,
        preferredCameraDevice: CameraDevice.rear,
        maxWidth: 1024,
        imageQuality: 75,
      );
      if (image != null) {
        final bytes = await image.readAsBytes();
        if (mounted) setState(() => _photo = bytes);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Could not open camera: $e')));
      }
    }
  }

  // Contact proof is a SCREENSHOT that already lives in the gallery
  // (call log or chat), so it is picked from the gallery.
  Future<void> _pickContactProof() async {
    try {
      final XFile? image = await _picker.pickImage(
        source: ImageSource.gallery,
        maxWidth: 1280,
        imageQuality: 80,
      );
      if (image != null) {
        final bytes = await image.readAsBytes();
        if (mounted) setState(() => _contactProof = bytes);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Could not open gallery: $e')));
      }
    }
  }

  Future<void> _submit() async {
    final notes = _notesController.text.trim();
    if (_reason == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Please choose why the delivery failed.'),
        backgroundColor: Colors.redAccent,
      ));
      return;
    }
    if (notes.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Please explain what happened in the notes.'),
        backgroundColor: Colors.redAccent,
      ));
      return;
    }

    // The photo is the rider's evidence that the attempt really happened
    // (e.g. the locked gate), so a failed delivery cannot be saved without it.
    final photo = _photo;
    if (photo == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('📸 Location proof is required: take a photo at the delivery location.'),
        backgroundColor: Colors.redAccent,
      ));
      return;
    }
    final contactProof = _contactProof;
    if (contactProof == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('📱 Contact attempt proof is required: add a screenshot of your call or text.'),
        backgroundColor: Colors.redAccent,
      ));
      return;
    }

    setState(() => _isSubmitting = true);
    try {
      final id = widget.order['id'].toString();

      final result = await ImageUploadService.uploadBytes(
        bytes: photo,
        storagePath:
        'pos_proof/${widget.order['branchId'] ?? 'main'}/${id}_failed_${DateTime.now().millisecondsSinceEpoch}.jpg',
        cloudinaryFolder: 'bloom/delivery_failed',
      );
      final String photoUrl = result.url;

      // Second proof: the call / text screenshot.
      final contactResult = await ImageUploadService.uploadBytes(
        bytes: contactProof,
        storagePath:
        'pos_proof/${widget.order['branchId'] ?? 'main'}/${id}_contact_${DateTime.now().millisecondsSinceEpoch}.jpg',
        cloudinaryFolder: 'bloom/delivery_contact_proof',
      );
      final String contactUrl = contactResult.url;

      // One batch: the order becomes `delivery_failed` AND the delivery record
      // (collection `deliveries`) gets the reason, notes, photo, place and
      // attempt history. The shop is notified inside the service.
      await DeliveryService.markFailed(
        order: widget.order,
        reason: _reason!, // never null here: checked at the top of _submit
        driverName: widget.driverName,
        notes: notes,
        photoUrl: photoUrl,
        contactProofUrl: contactUrl,
        lat: widget.currentPos?.latitude,
        lng: widget.currentPos?.longitude,
      );

      if (mounted) {
        Navigator.pop(context);
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Delivery marked as FAILED. The shop has been notified.'),
          backgroundColor: Colors.orange,
        ));
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isSubmitting = false);
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Could not save the failed delivery: $e')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final sheetBg = isDark ? const Color(0xFF1A1A1A) : const Color(0xFFFFFDF7);
    final fieldFill = isDark ? const Color(0xFF262626) : const Color(0xFFF5F1E6);
    final borderCol = isDark ? Colors.white12 : Colors.black12;
    final textColor = isDark ? Colors.white : const Color(0xFF1F2937);
    final mutedColor = isDark ? Colors.white60 : Colors.black54;
    final media = MediaQuery.of(context);
    final recipient = (widget.order['recipientName'] ??
        widget.order['customerName'] ??
        widget.order['customer_name'] ??
        'Customer')
        .toString();

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: media.size.height * 0.92),
      child: Container(
        decoration: BoxDecoration(
          color: sheetBg,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
          border: Border(top: BorderSide(color: _red.withOpacity(0.7), width: 2)),
        ),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(20, 12, 20, media.viewInsets.bottom + 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                        color: mutedColor.withOpacity(0.4),
                        borderRadius: BorderRadius.circular(2)),
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    const Icon(Icons.report_problem, color: _red, size: 22),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text('DELIVERY FAILED',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: GoogleFonts.cormorantGaramond(
                              fontWeight: FontWeight.bold,
                              fontSize: 20,
                              letterSpacing: 1.2,
                              color: textColor)),
                    ),
                    IconButton(
                      icon: Icon(Icons.close, color: mutedColor),
                      onPressed: _isSubmitting ? null : () => Navigator.pop(context),
                    ),
                  ],
                ),
                Text('Order for $recipient could not be handed over.',
                    style: TextStyle(fontSize: 12, color: mutedColor)),
                const SizedBox(height: 16),

                Text('1. WHAT HAPPENED? (REQUIRED)',
                    style: GoogleFonts.inter(
                        fontWeight: FontWeight.w700,
                        fontSize: 12,
                        letterSpacing: 0.6,
                        color: mutedColor)),
                const SizedBox(height: 8),
                // isExpanded: the long reasons wrap inside the box instead of overflowing.
                DropdownButtonFormField<String>(
                  value: _reason,
                  isExpanded: true,
                  hint: const Text('Choose a reason'),
                  items: [
                    for (final r in _reasons)
                      DropdownMenuItem(
                        value: r,
                        child: Text(r, maxLines: 2, overflow: TextOverflow.ellipsis),
                      ),
                  ],
                  onChanged: _isSubmitting ? null : (v) => setState(() => _reason = v),
                  decoration: InputDecoration(
                    filled: true,
                    fillColor: fieldFill,
                    contentPadding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide(color: borderCol),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: const BorderSide(color: _red, width: 1.6),
                    ),
                  ),
                ),
                const SizedBox(height: 16),

                Text('2. NOTES (REQUIRED)',
                    style: GoogleFonts.inter(
                        fontWeight: FontWeight.w700,
                        fontSize: 12,
                        letterSpacing: 0.6,
                        color: mutedColor)),
                const SizedBox(height: 8),
                TextField(
                  controller: _notesController,
                  maxLines: 3,
                  maxLength: 300,
                  enabled: !_isSubmitting,
                  style: TextStyle(color: textColor, fontSize: 14),
                  cursorColor: _red,
                  decoration: InputDecoration(
                    hintText: 'e.g. Called twice, no answer. Waited 10 minutes at the gate.',
                    hintStyle: TextStyle(color: mutedColor, fontSize: 13),
                    filled: true,
                    fillColor: fieldFill,
                    contentPadding: const EdgeInsets.all(14),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide(color: borderCol),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: const BorderSide(color: _red, width: 1.6),
                    ),
                  ),
                ),
                const SizedBox(height: 12),

                Text('3. LOCATION PROOF (REQUIRED)',
                    style: GoogleFonts.inter(
                        fontWeight: FontWeight.w700,
                        fontSize: 12,
                        letterSpacing: 0.6,
                        color: mutedColor)),
                const SizedBox(height: 8),
                if (_photo != null)
                  ClipRRect(
                    borderRadius: BorderRadius.circular(14),
                    child: SizedBox(
                      height: 160,
                      width: double.infinity,
                      child: Image.memory(_photo!, fit: BoxFit.cover),
                    ),
                  ),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: _isSubmitting ? null : _takePhoto,
                    icon: const Icon(Icons.camera_alt, size: 18),
                    label: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(_photo == null ? 'OPEN CAMERA' : 'RETAKE PHOTO'),
                    ),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14)),
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  widget.currentPos != null
                      ? 'GPS location will be saved with this report.'
                      : 'GPS not available - the photo is your location proof.',
                  style: TextStyle(fontSize: 11, color: mutedColor),
                ),
                const SizedBox(height: 16),

                Text('4. CONTACT ATTEMPT PROOF (REQUIRED)',
                    style: GoogleFonts.inter(
                        fontWeight: FontWeight.w700,
                        fontSize: 12,
                        letterSpacing: 0.6,
                        color: mutedColor)),
                const SizedBox(height: 4),
                Text('Screenshot of your call log or text message to the customer.',
                    style: TextStyle(fontSize: 11, color: mutedColor)),
                const SizedBox(height: 8),
                if (_contactProof != null)
                  ClipRRect(
                    borderRadius: BorderRadius.circular(14),
                    child: SizedBox(
                      height: 160,
                      width: double.infinity,
                      child: Image.memory(_contactProof!, fit: BoxFit.contain),
                    ),
                  ),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: _isSubmitting ? null : _pickContactProof,
                    icon: const Icon(Icons.photo_library_outlined, size: 18),
                    label: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(_contactProof == null
                          ? 'ADD SCREENSHOT'
                          : 'CHANGE SCREENSHOT'),
                    ),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14)),
                    ),
                  ),
                ),
                const SizedBox(height: 20),

                SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: ElevatedButton(
                    onPressed: _isSubmitting ? null : _submit,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: _red,
                      foregroundColor: Colors.white,
                      disabledBackgroundColor: _red.withOpacity(0.5),
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16)),
                    ),
                    child: _isSubmitting
                        ? const SizedBox(
                        width: 22,
                        height: 22,
                        child: CircularProgressIndicator(
                            strokeWidth: 2.5, color: Colors.white))
                        : FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text('REPORT FAILED DELIVERY',
                          style: GoogleFonts.inter(
                              fontWeight: FontWeight.w800,
                              fontSize: 14,
                              letterSpacing: 0.6)),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// CUSTOM AR BOUQUET
// An order made in the AR builder carries `isCustomBouquet: true` and a
// `bouquet` map {name, imageUrl, wrapper, flowerCount, flowers[]}. It is shown
// as ONE bouquet (photo + name + what is inside) instead of loose flowers. The
// order's items are still the individual flowers, which is what the price and
// the stock are based on.
// ---------------------------------------------------------------------------
bool _isBouquetOrder(Map order) =>
    order['isCustomBouquet'] == true && order['bouquet'] is Map;

Widget _bouquetSummary(Map order, {required Color primary, required Color? secondary}) {
  final b = Map<String, dynamic>.from(order['bouquet'] as Map);
  final img = (b['imageUrl'] ?? '').toString();
  final flowers = (b['flowers'] is List) ? (b['flowers'] as List).whereType<Map>().toList() : <Map>[];
  final inside = flowers.map((f) => '${f['qty'] ?? 1}x ${f['name'] ?? 'Flower'}').join(', ');
  final wrapper = (b['wrapper'] ?? '').toString();
  return Padding(
    padding: const EdgeInsets.only(bottom: 4),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: img.isEmpty
              ? Container(
            width: 72,
            height: 72,
            color: const Color(0xFFFCE4EC),
            child: const Icon(Icons.local_florist, color: Color(0xFFD9708A)),
          )
              : Image.network(img,
              width: 72,
              height: 72,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => Container(
                width: 72,
                height: 72,
                color: const Color(0xFFFCE4EC),
                child: const Icon(Icons.local_florist, color: Color(0xFFD9708A)),
              )),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text((b['name'] ?? 'Custom AR Bouquet').toString(),
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: primary)),
              const SizedBox(height: 2),
              Text('${b['flowerCount'] ?? flowers.length} flower(s)'
                  '${wrapper.isNotEmpty && wrapper != 'None' ? ' - $wrapper wrapper' : ''}',
                  style: TextStyle(fontSize: 12, color: secondary)),
              if (inside.isNotEmpty)
                Text(inside,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: secondary)),
            ],
          ),
        ),
      ],
    ),
  );
}