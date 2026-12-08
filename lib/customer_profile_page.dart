import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';
import 'inventory_data.dart';
import 'order_tracking_page.dart';
import 'product_catalog_page.dart';
import 'reward_catalog.dart';
import 'voucher.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';

class CustomerProfilePage extends StatefulWidget {
  final String email;
  final String customerId;

  const CustomerProfilePage({
    super.key,
    required this.email,
    required this.customerId,
  });

  @override
  State<CustomerProfilePage> createState() => _CustomerProfilePageState();
}

class _CustomerProfilePageState extends State<CustomerProfilePage> {
  bool _isRecovering = false;

  @override
  void initState() {
    super.initState();
    _checkAndRecoverPoints();
  }

  Future<void> _checkAndRecoverPoints() async {
    final firestore = FirebaseFirestore.instance;
    if (mounted) setState(() => _isRecovering = true);

    try {
      // SPEED: start every lookup together instead of one after another.
      final docFuture = firestore.collection('customers').doc(widget.customerId).get();
      bool foundSomething = false;
      int recoveredPoints = 0;

      final emailLower = widget.email.toLowerCase();
      final emailOriginal = widget.email.trim();
      final List<String> searchEmails = {emailLower, emailOriginal}.toList();

      // Order: [customers for email 1, loyalty for email 1, customers for email 2, ...]
      final lookups = await Future.wait([
        for (final email in searchEmails) ...[
          firestore.collection('customers').where('email', isEqualTo: email).get(),
          firestore.collection('loyalty_points').where('email', isEqualTo: email).get(),
        ],
      ]);
      final doc = await docFuture;

      // Two lookups can find the same old record, so remember which ones were handled.
      final handledCustomerIds = <String>{};
      final handledLoyaltyIds = <String>{};
      for (var i = 0; i < lookups.length; i++) {
        final isCustomers = i.isEven;
        final handled = isCustomers ? handledCustomerIds : handledLoyaltyIds;
        final collectionName = isCustomers ? 'customers' : 'loyalty_points';
        for (final oldDoc in lookups[i].docs) {
          if (oldDoc.id == widget.customerId || !handled.add(oldDoc.id)) continue;
          recoveredPoints += (oldDoc.data()['points'] as num? ?? 0).toInt();
          foundSomething = true;
          await firestore.collection(collectionName).doc(oldDoc.id).delete();
        }
      }

      if (doc.exists) {
        if (foundSomething && recoveredPoints > 0) {
          await firestore
              .collection('customers')
              .doc(widget.customerId)
              .update({
            'points': FieldValue.increment(recoveredPoints),
            'lastRecovery': FieldValue.serverTimestamp(),
          });
        }
      } else {
        await firestore.collection('customers').doc(widget.customerId).set({
          'name': 'Floral Enthusiast',
          'email': widget.email,
          'points': recoveredPoints,
          'createdAt': FieldValue.serverTimestamp(),
          'lastLogin': FieldValue.serverTimestamp(),
          'lastRecovery': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
        foundSomething = true;
      }

      if (mounted) {
        String msg = foundSomething
            ? (recoveredPoints > 0
            ? 'Success! $recoveredPoints points synchronized.'
            : 'Account synchronized successfully.')
            : 'Your account is already up to date.';

        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(msg),
            backgroundColor: foundSomething ? Colors.green : Colors.black87,
            duration: const Duration(seconds: 3),
          ),
        );
      }
    } catch (e) {
      debugPrint('Recovery error: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Recovery failed: $e'),
            backgroundColor: Colors.redAccent,
            duration: const Duration(seconds: 4),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isRecovering = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return Scaffold(
      backgroundColor: theme.scaffoldBackgroundColor,
      body: StreamBuilder<Map<String, dynamic>?>(
        stream: InventoryData.getCustomerLoyaltyDocStream(widget.customerId),
        builder: (context, snapshot) {
          // The page no longer waits for the background account sync (_isRecovering):
          // it shows as soon as the profile arrives, and points update live when the sync finishes.
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Center(
                child: CircularProgressIndicator(color: Color(0xFFF4B400)));
          }

          final data = snapshot.data;
          final bool isRegistered = data != null;
          final firstName = data?['firstName'] ?? '';
          final lastName = data?['lastName'] ?? '';
          final middleName = data?['middleName'] ?? '';
          final name = (firstName.isNotEmpty || lastName.isNotEmpty)
              ? "$firstName $middleName $lastName".trim()
              : (data?['name'] ?? 'Floral Enthusiast');
          // Always a whole number, even if Firestore stored 100.0
          final int points = (data?['points'] as num? ?? 0).toInt();
          final phone = data?['phone'] ?? 'Update phone number';
          final membership = _getMembershipTier(points);

          return CustomScrollView(
            physics: const BouncingScrollPhysics(),
            slivers: [
              SliverAppBar(
                expandedHeight: 140.0,
                floating: false,
                pinned: true,
                elevation: 0,
                backgroundColor: isDark ? Colors.black : Colors.white,
                leading: IconButton(
                  icon: Icon(Icons.arrow_back_ios_new_rounded,
                      color: isDark ? Colors.white : Colors.black, size: 20),
                  onPressed: () => Navigator.pop(context),
                ),
                actions: [
                  IconButton(
                    icon: Icon(Icons.settings_outlined,
                        color: isDark ? Colors.white : Colors.black, size: 24),
                    onPressed: () {},
                  ),
                ],
                flexibleSpace: FlexibleSpaceBar(
                  expandedTitleScale: 1.2,
                  centerTitle: false,
                  titlePadding: const EdgeInsets.only(left: 24, bottom: 16),
                  title: Column(
                    mainAxisAlignment: MainAxisAlignment.end,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Hello,',
                        style: GoogleFonts.inter(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: isDark ? Colors.grey[400] : Colors.grey[600],
                          letterSpacing: 0.5,
                        ),
                      ),
                      Text(
                        name,
                        style: GoogleFonts.cormorantGaramond(
                          fontWeight: FontWeight.w900,
                          fontSize: 24,
                          color: isDark ? Colors.white : Colors.black,
                          height: 1.0,
                        ),
                      ),
                    ],
                  ),
                ),
              ),

              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.all(24.0),
                  child: Column(
                    children: [
                      if (!isRegistered) ...[
                        Container(
                          padding: const EdgeInsets.all(16),
                          margin: const EdgeInsets.only(bottom: 16),
                          decoration: BoxDecoration(
                            color: Colors.redAccent.withOpacity(0.1),
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                                color: Colors.redAccent.withOpacity(0.3)),
                          ),
                          child: Column(
                            children: [
                              Row(
                                children: [
                                  const Icon(Icons.error_outline,
                                      color: Colors.redAccent),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Text(
                                      'Account sync error. Your points may not display correctly.',
                                      style: const TextStyle(
                                          color: Colors.redAccent,
                                          fontSize: 13,
                                          fontWeight: FontWeight.w600),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 12),
                              ElevatedButton(
                                onPressed: _checkAndRecoverPoints,
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: Colors.redAccent,
                                  foregroundColor: Colors.white,
                                  elevation: 0,
                                ),
                                child: const Text('RECOVER MY POINTS'),
                              ),
                            ],
                          ),
                        ),
                      ],
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(32),
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            colors: membership['colors'],
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                          ),
                          borderRadius: BorderRadius.circular(32),
                          boxShadow: [
                            BoxShadow(
                              color: (membership['colors'][0] as Color)
                                  .withOpacity(0.3),
                              blurRadius: 20,
                              offset: const Offset(0, 10),
                            ),
                          ],
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                const Icon(Icons.local_florist,
                                    color: Colors.white, size: 32),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 12, vertical: 6),
                                  decoration: BoxDecoration(
                                    color: Colors.white.withOpacity(0.2),
                                    borderRadius: BorderRadius.circular(20),
                                  ),
                                  child: Text(
                                    membership['name'].toUpperCase(),
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.w900,
                                      letterSpacing: 1.5,
                                      fontSize: 10,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 32),
                            const Text(
                              'BLOOM POINTS',
                              style: TextStyle(
                                  color: Colors.white70,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  letterSpacing: 1.2),
                            ),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                Text(
                                  isRegistered ? '$points' : '---',
                                  style: GoogleFonts.inter(
                                    color: Colors.white,
                                    fontSize: 52,
                                    fontWeight: FontWeight.w900,
                                    letterSpacing: -1,
                                  ),
                                ),
                                Column(
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: [
                                    IconButton(
                                      icon: const Icon(Icons.qr_code_2_rounded,
                                          color: Colors.white, size: 32),
                                      onPressed: () =>
                                          _showMyQR(context, widget.customerId),
                                      tooltip: 'Show Membership QR',
                                    ),
                                    const Text('MY QR',
                                        style: TextStyle(
                                            color: Colors.white70,
                                            fontSize: 9,
                                            fontWeight: FontWeight.w900)),
                                  ],
                                ),
                              ],
                            ),
                            const SizedBox(height: 24),
                            Text(
                              name.toUpperCase(),
                              style: GoogleFonts.cormorantGaramond(
                                color: Colors.white,
                                fontSize: 22,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            Text(
                              widget.email.toLowerCase(),
                              style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 12,
                                  fontFamily: 'Inter'),
                            ),
                          ],
                        ),
                      ),

                      const SizedBox(height: 32),

                      _buildOrderTrackingRow(context, widget.customerId),

                      const SizedBox(height: 32),

                      _buildOptionTile(
                        context,
                        icon: Icons.phone_outlined,
                        label: 'Phone Number',
                        value: phone,
                        onTap: () => _showUpdatePhoneDialog(context, phone),
                      ),
                      const SizedBox(height: 16),
                      // "Order History" tile removed: the MY ORDERS card above
                      // (To Pay / To Ship / To Deliver / To Rate) already
                      // covers it.
                      _buildOptionTile(
                        context,
                        icon: Icons.card_giftcard_rounded,
                        label: 'Rewards Catalog',
                        value: 'Redeem your points here',
                        onTap: _showRewardsCatalog,
                      ),

                      const SizedBox(height: 48),

                      TextButton.icon(
                        onPressed: () async {
                          await FirebaseAuth.instance.signOut();
                          if (context.mounted) {
                            Navigator.of(context)
                                .popUntil((route) => route.isFirst);
                          }
                        },
                        icon: const Icon(Icons.logout_rounded,
                            color: Colors.redAccent, size: 18),
                        label: const Text(
                          'SIGN OUT OF PROFILE',
                          style: TextStyle(
                            color: Colors.redAccent,
                            fontWeight: FontWeight.w900,
                            letterSpacing: 1.5,
                            fontSize: 12,
                          ),
                        ),
                      ),
                      const SizedBox(height: 40),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildOrderTrackingRow(BuildContext context, String customerId) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return StreamBuilder<QuerySnapshot>(
      stream: FirebaseFirestore.instance
          .collection('orders')
          .where('user_id', isEqualTo: customerId)
          .snapshots(),
      builder: (context, snapshot) {
        int toPay = 0, toShip = 0, toDeliver = 0, toRate = 0;

        if (snapshot.hasData) {
          for (final doc in snapshot.data!.docs) {
            final data = doc.data() as Map<String, dynamic>;

            // Same decision the tracking tabs use (orderBucketFor lives in
            // order_tracking_page.dart), so a badge always matches its tab.
            final bucket = orderBucketFor(data);
            if (bucket == null) continue; // cancelled orders are not counted

            final items = (data['items'] as List?) ?? [];
            final itemCount = items.fold<int>(0, (sum, item) {
              if (item is! Map) return sum + 1;
              final qty = item['qty'] ?? item['quantity'] ?? 1;
              final parsedQty = (qty is num) ? qty.toInt() : 1;
              return sum + parsedQty;
            });

            switch (bucket) {
              case OrderBucket.toPay:
                toPay += itemCount;
                break;
              case OrderBucket.toShip:
                toShip += itemCount;
                break;
              case OrderBucket.toDeliver:
                toDeliver += itemCount;
                break;
              case OrderBucket.toRate:
                toRate += itemCount;
                break;
            }
          }
        }

        return Container(
          padding: const EdgeInsets.symmetric(vertical: 16),
          decoration: BoxDecoration(
            color: isDark ? const Color(0xFF1E1E1E) : Colors.white,
            borderRadius: BorderRadius.circular(24),
            border: Border.all(
              color: isDark
                  ? Colors.white.withOpacity(0.05)
                  : Colors.black.withOpacity(0.05),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      'MY ORDERS',
                      style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w900,
                          letterSpacing: 1.0,
                          color: Colors.grey),
                    ),
                    GestureDetector(
                      onTap: () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) =>
                              OrderTrackingPage(customerId: customerId),
                        ),
                      ),
                      child: const Text('View All',
                          style: TextStyle(
                              fontSize: 11,
                              color: Color(0xFFF4B400),
                              fontWeight: FontWeight.bold)),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  // To Pay first, then To Ship. The last number is the tab
                  // OrderTrackingPage opens on (0 = To Pay, 1 = To Ship).
                  Expanded(
                      child: _trackingIcon(context, customerId,
                          Icons.payments_outlined, 'To Pay', toPay, 0)),
                  Expanded(
                      child: _trackingIcon(context, customerId,
                          Icons.inventory_2_outlined, 'To Ship', toShip, 1)),
                  Expanded(
                      child: _trackingIcon(
                          context,
                          customerId,
                          Icons.local_shipping_outlined,
                          'To Deliver',
                          toDeliver,
                          2)),
                  Expanded(
                      child: _trackingIcon(context, customerId,
                          Icons.star_border_rounded, 'To Rate', toRate, 3)),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _trackingIcon(BuildContext context, String customerId, IconData icon,
      String label, int count, int tabIndex) {
    return InkWell(
      onTap: () => Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => OrderTrackingPage(
              customerId: customerId, initialTabIndex: tabIndex),
        ),
      ),
      child: Column(
        children: [
          Stack(
            clipBehavior: Clip.none,
            children: [
              // Gold accent instead of a light/dark toggle — reads
              // clearly against both a white card and a near-black one,
              // rather than depending on guessing the exact background
              // shade correctly.
              Icon(icon, size: 26, color: const Color(0xFFF4B400)),
              if (count > 0)
                Positioned(
                  right: -6,
                  top: -6,
                  child: Container(
                    padding: const EdgeInsets.all(3),
                    decoration: const BoxDecoration(
                        color: Colors.red, shape: BoxShape.circle),
                    constraints:
                    const BoxConstraints(minWidth: 16, minHeight: 16),
                    child: Text('$count',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 9,
                            fontWeight: FontWeight.bold)),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(label,
              style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }

  Widget _buildOptionTile(BuildContext context,
      {required IconData icon,
        required String label,
        required String value,
        required VoidCallback onTap}) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(24),
      child: Container(
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: isDark ? const Color(0xFF1E1E1E) : Colors.white,
          borderRadius: BorderRadius.circular(24),
          border: Border.all(
              color: isDark
                  ? Colors.white.withOpacity(0.05)
                  : Colors.black.withOpacity(0.05)),
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFFF4B400).withOpacity(0.1),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(icon, color: const Color(0xFFF4B400), size: 20),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label.toUpperCase(),
                    style: const TextStyle(
                        fontSize: 9,
                        color: Colors.grey,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 1.0),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    value,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: isDark ? Colors.white : Colors.black87,
                      fontFamily: 'Inter',
                    ),
                  ),
                ],
              ),
            ),
            Icon(Icons.chevron_right_rounded,
                color: Colors.grey[400], size: 20),
          ],
        ),
      ),
    );
  }

  void _showMyQR(BuildContext context, String uid) {
    final String qrData = "BLOOM-CUST-$uid";
    final String qrUrl =
        "https://api.qrserver.com/v1/create-qr-code/?size=250x250&data=$qrData";

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(30)),
        title: const Text('MY MEMBERSHIP QR',
            textAlign: TextAlign.center,
            style: TextStyle(fontWeight: FontWeight.w900, letterSpacing: 1.2)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Present this to the florist to earn Bloom Points',
                textAlign: TextAlign.center,
                style: TextStyle(
                    fontSize: 12, color: Colors.grey, fontFamily: 'Inter')),
            const SizedBox(height: 24),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: Colors.grey.withOpacity(0.1)),
              ),
              child: Image.network(
                qrUrl,
                width: 200,
                height: 200,
                loadingBuilder: (context, child, progress) => progress == null
                    ? child
                    : const CircularProgressIndicator(color: Color(0xFFF4B400)),
              ),
            ),
            const SizedBox(height: 16),
            Text(uid,
                style: const TextStyle(
                    fontSize: 8, color: Colors.grey, fontFamily: 'monospace')),
          ],
        ),
        actions: [
          Center(
            child: TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('CLOSE',
                  style: TextStyle(
                      color: Color(0xFF121212), fontWeight: FontWeight.w900)),
            ),
          ),
        ],
      ),
    );
  }

  Map<String, dynamic> _getMembershipTier(int points) {
    if (points >= 5000) {
      return {
        'name': 'Platinum Member',
        'colors': [const Color(0xFFE5E4E2), const Color(0xFFB4B4B4)],
      };
    } else if (points >= 2000) {
      return {
        'name': 'Diamond Member',
        'colors': [const Color(0xFFB9F2FF), const Color(0xFF00B4D8)],
      };
    } else if (points >= 1000) {
      return {
        'name': 'Gold Member',
        'colors': [const Color(0xFFD4AF37), const Color(0xFF996515)],
      };
    } else if (points >= 500) {
      return {
        'name': 'Silver Member',
        'colors': [const Color(0xFFC0C0C0), const Color(0xFF808080)],
      };
    } else {
      return {
        'name': 'Bronze Member',
        'colors': [const Color(0xFFCD7F32), const Color(0xFF8B4513)],
      };
    }
  }

  void _showUpdatePhoneDialog(BuildContext context, String currentPhone) {
    final controller = TextEditingController(
        text: currentPhone == 'Update phone number' ? '' : currentPhone);
    showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('Update Phone Number'),
          content: TextField(
            controller: controller,
            keyboardType: TextInputType.phone,
            decoration: const InputDecoration(
              labelText: 'Phone Number',
              hintText: 'e.g., +639123456789',
              border: OutlineInputBorder(),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('CANCEL'),
            ),
            ElevatedButton(
              onPressed: () async {
                final newPhone = controller.text.trim();
                if (newPhone.isNotEmpty) {
                  await FirebaseFirestore.instance
                      .collection('customers')
                      .doc(widget.customerId)
                      .set({'phone': newPhone}, SetOptions(merge: true));
                  if (context.mounted) {
                    Navigator.pop(context);
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                          content: Text('Phone number updated successfully!')),
                    );
                  }
                }
              },
              style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFFF59E0B)),
              child: const Text('SAVE', style: TextStyle(color: Colors.white)),
            ),
          ],
        );
      },
    );
  }

  /// Opens the shared catalog. After a redeem, remembers the voucher so the
  /// checkout applies it, then shows the success popup.
  Future<void> _showRewardsCatalog() async {
    final pick =
    await showRewardCatalog(context, customerId: widget.customerId);
    final voucher = pick?.voucher;
    if (voucher == null) return; // closed without redeeming

    Voucher.pendingCode = voucher.code;
    if (!mounted) return;
    _showRedemptionSuccessDialog(context, pick!.name, voucher.code);
  }

  void _showRedemptionSuccessDialog(
      BuildContext context, String rewardName, String couponCode) {
    bool copied = false; // turns the hint into "COPIED" after a tap

    showDialog(
      context: context,
      // Only the button closes it, so the customer is always taken to shop.
      barrierDismissible: false,
      builder: (context) {
        // Every color comes from the active theme, so light mode, dark mode
        // and "follow the phone" all look right.
        final scheme = Theme.of(context).colorScheme;
        final isDark = Theme.of(context).brightness == Brightness.dark;
        // Bright amber reads well on dark; light mode needs a deeper amber.
        final accent = isDark ? scheme.primary : const Color(0xFFB45309);

        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              backgroundColor: isDark ? const Color(0xFF1E1E1E) : Colors.white,
              surfaceTintColor: Colors.transparent,
              // Small phones / large font sizes scroll instead of overflowing.
              scrollable: true,
              insetPadding:
              const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(20)),
              title: Row(
                children: [
                  const Icon(Icons.check_circle_outline,
                      color: Colors.green, size: 28),
                  const SizedBox(width: 10),
                  // Expanded = "use only the space that is left, then wrap".
                  Expanded(
                    child: Text(
                      'Redemption Successful!',
                      style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                          color: scheme.onSurface),
                    ),
                  ),
                ],
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'You have successfully redeemed:',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        color: scheme.onSurface.withOpacity(0.65),
                        fontSize: 13),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    rewardName,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 16,
                        color: scheme.onSurface),
                  ),
                  const SizedBox(height: 20),
                  // The coupon box. Tapping it copies the code.
                  InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () async {
                      await Clipboard.setData(ClipboardData(text: couponCode));
                      if (context.mounted) {
                        setDialogState(() => copied = true);
                      }
                    },
                    child: Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: scheme.primary.withOpacity(isDark ? 0.12 : 0.08),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                            color: scheme.primary.withOpacity(0.35)),
                      ),
                      child: Column(
                        children: [
                          Text(
                            'YOUR REWARD COUPON CODE',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                                color: scheme.onSurface.withOpacity(0.6)),
                          ),
                          const SizedBox(height: 8),
                          // Shrinks the code to fit, so it stays on ONE line.
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              couponCode,
                              maxLines: 1,
                              style: TextStyle(
                                  fontSize: 20,
                                  fontWeight: FontWeight.bold,
                                  color: accent,
                                  letterSpacing: 1.2,
                                  fontFamily: 'JetBrains Mono'),
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            copied ? 'COPIED' : 'Tap to copy',
                            style: TextStyle(fontSize: 11, color: accent),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    'Your discount will be applied automatically when you check out.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        color: scheme.onSurface.withOpacity(0.6), fontSize: 11),
                  ),
                ],
              ),
              actions: [
                ElevatedButton(
                  onPressed: () {
                    Navigator.pop(context); // close the popup
                    if (!mounted) return;
                    // Swap the Profile page for the Product Catalog.
                    Navigator.pushReplacement(
                      this.context,
                      MaterialPageRoute(
                          builder: (_) => const ProductCatalogPage()),
                    );
                  },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: scheme.primary,
                    foregroundColor: const Color(0xFF121212),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12)),
                  ),
                  child: const Text('SHOP NOW',
                      style: TextStyle(fontWeight: FontWeight.bold)),
                ),
              ],
            );
          },
        );
      },
    );
  }
}
