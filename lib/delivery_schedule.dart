import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:intl/intl.dart';

/// One 2-hour delivery window.
///
/// SHARED WEB + APP CONTRACT: these five windows, their `value` strings, the
/// 3-hour lead time and the 30-day limit are identical to DELIVERY_SLOTS in
/// templates/checkout.php and BLOOM_DELIVERY_SLOTS in submit_order.php.
/// `value` is what travels to the server; `label` is only for the screen.
class DeliverySlot {
  final String value; // e.g. '08:00-10:00' (the server matches on this exact text)
  final String label; // e.g. '8:00 AM – 10:00 AM'
  final int startHour; // 24-hour clock, Manila time
  final int endHour;

  const DeliverySlot({
    required this.value,
    required this.label,
    required this.startHour,
    required this.endHour,
  });
}

/// What the customer picked: "as soon as possible" (optionally "by" an exact
/// time today) or a date + time window.
class DeliverySchedule {
  final bool isAsap;
  final DateTime? date; // only year / month / day matter (Manila calendar day)
  final DeliverySlot? slot;

  /// ASAP only, optional: "deliver by this time today", as 'HH:mm' on the
  /// 24-hour Manila clock (e.g. '15:30'). null = plain ASAP, no set time.
  final String? asapTime;

  const DeliverySchedule.asap({this.asapTime})
      : isAsap = true,
        date = null,
        slot = null;

  const DeliverySchedule.scheduled({this.date, this.slot})
      : isAsap = false,
        asapTime = null;

  /// The exact JSON object submit_order.php reads as `deliverySchedule`.
  /// ASAP sends the mode (plus `time` when the customer set one).
  Map<String, dynamic> toPayload() {
    if (isAsap || date == null || slot == null) {
      return {
        'mode': 'asap',
        if (isAsap && asapTime != null && asapTime!.isNotEmpty) 'time': asapTime,
      };
    }
    return {
      'mode': 'scheduled',
      'date': DateFormat('yyyy-MM-dd').format(date!),
      'slot': slot!.value,
    };
  }

  /// Short text for the order summary on screen.
  String get summary {
    if (isAsap || date == null || slot == null) {
      return (isAsap && asapTime != null && asapTime!.isNotEmpty)
          ? 'As soon as possible · by ${DeliveryScheduleRules.asapTimeLabel(asapTime!)}'
          : 'Set a delivery time';
    }
    return '${DateFormat('EEE, MMM d, yyyy').format(date!)} · ${slot!.label}';
  }
}

/// All the scheduling rules in one place, so the checkout screen only asks
/// questions ("is this slot allowed?") and never does date math itself.
///
/// TIME ZONE NOTE: the shop works in Asia/Manila, which is always UTC+8 (the
/// Philippines has no daylight saving). So "Manila now" is simply the current
/// UTC time plus 8 hours. The result is stored in a UTC-flagged DateTime purely
/// as a container: its year/month/day/hour fields ARE the Manila wall clock,
/// whatever time zone the phone itself is set to.
class DeliveryScheduleRules {
  static const int leadMinutes = 180; // florists need 3 hours to prepare
  static const int maxDaysAhead = 30;

  // ASAP with a set time ("deliver by 3:30 PM today"). Same numbers on the web
  // (checkout.php) and the server (submit_order.php).
  static const int asapLeadMinutes = 60;        // at least 1 hour from now
  // The shop's opening / closing time as minutes after midnight. They start as
  // 8:00 AM - 6:00 PM and are replaced by loadStoreHours() with whatever the
  // admin saved in Sales Anomalies > Store Hours (Firestore: settings/store_hours).
  static int asapEarliestMinute = 8 * 60; // not before opening time
  static int asapLatestMinute = 18 * 60;  // not after closing time

  /// Bumps every time the hours change, so the checkout card can redraw itself.
  static final ValueNotifier<int> hoursVersion = ValueNotifier<int>(0);
  static bool _hoursRequested = false;

  /// Subscribes (once) to the shop hours. It is a LIVE listener: whenever the
  /// admin saves new hours in Sales Anomalies, this runs again by itself and the
  /// checkout card redraws - no app restart needed. On any problem the
  /// 8 AM - 6 PM defaults stay.
  static void loadStoreHours() {
    if (_hoursRequested) return;
    _hoursRequested = true;
    FirebaseFirestore.instance.collection('settings').doc('store_hours').snapshots().listen((doc) {
      final data = doc.data();
      if (data == null) return;
      final open = parseAsapTime('${data['storeOpenTime'] ?? ''}');
      final close = parseAsapTime('${data['storeCloseTime'] ?? ''}');
      if (open == null || close == null || open >= close) return;
      asapEarliestMinute = open;
      asapLatestMinute = close;
      hoursVersion.value++;
    }, onError: (e) => debugPrint('store_hours could not be read: $e'));
  }

  /// "8:00 AM to 6:00 PM" - the current shop hours for messages.
  static String storeHoursText() =>
      '${asapTimeLabel(asapTimeValue(asapEarliestMinute))} to ${asapTimeLabel(asapTimeValue(asapLatestMinute))}';

  static const List<DeliverySlot> slots = [
    DeliverySlot(value: '08:00-10:00', label: '8:00 AM – 10:00 AM', startHour: 8, endHour: 10),
    DeliverySlot(value: '10:00-12:00', label: '10:00 AM – 12:00 PM', startHour: 10, endHour: 12),
    DeliverySlot(value: '12:00-14:00', label: '12:00 PM – 2:00 PM', startHour: 12, endHour: 14),
    DeliverySlot(value: '14:00-16:00', label: '2:00 PM – 4:00 PM', startHour: 14, endHour: 16),
    DeliverySlot(value: '16:00-18:00', label: '4:00 PM – 6:00 PM', startHour: 16, endHour: 18),
  ];

  /// The current wall-clock time in Manila (see the note above the class).
  static DateTime manilaNow() => DateTime.now().toUtc().add(const Duration(hours: 8));

  /// Strips any time-of-day and time-zone baggage: only the calendar day remains.
  static DateTime dateOnly(DateTime d) => DateTime.utc(d.year, d.month, d.day);

  /// When a given slot on a given day begins, in the same "Manila wall clock" form.
  static DateTime _slotStart(DateTime date, DeliverySlot slot) =>
      DateTime.utc(date.year, date.month, date.day, slot.startHour);

  /// The very last moment a delivery may still be booked for
  /// (end of today + 30 days) — same formula as submit_order.php.
  static DateTime _lastAllowedMoment(DateTime now) =>
      DateTime.utc(now.year, now.month, now.day, 23, 59, 59).add(const Duration(days: maxDaysAhead));

  /// True when [slot] on [date] starts at least 3 hours from now and is not
  /// beyond the 30-day window.
  static bool isSlotAvailable(DateTime date, DeliverySlot slot, {DateTime? now}) {
    final current = now ?? manilaNow();
    // A 2-hour window must fit completely inside the shop's open hours.
    if (slot.startHour * 60 < asapEarliestMinute || slot.endHour * 60 > asapLatestMinute) return false;
    final start = _slotStart(date, slot);
    if (start.isBefore(current.add(const Duration(minutes: leadMinutes)))) return false;
    if (start.isAfter(_lastAllowedMoment(current))) return false;
    return true;
  }

  /// True when at least one of the five windows on [date] can still be booked.
  static bool isDateSelectable(DateTime date, {DateTime? now}) {
    final current = now ?? manilaNow();
    return slots.any((s) => isSlotAvailable(date, s, now: current));
  }

  /// The first day that still has a bookable window (usually today or tomorrow).
  static DateTime? earliestSelectableDate({DateTime? now}) {
    final current = now ?? manilaNow();
    final today = dateOnly(current);
    for (int i = 0; i <= maxDaysAhead; i++) {
      final candidate = today.add(Duration(days: i));
      if (isDateSelectable(candidate, now: current)) return candidate;
    }
    return null;
  }

  /// The last calendar day the customer may pick.
  static DateTime lastSelectableDate({DateTime? now}) {
    final current = now ?? manilaNow();
    return dateOnly(current).add(const Duration(days: maxDaysAhead));
  }

  /// The earliest "deliver by" time still possible TODAY, as minutes after
  /// midnight (rounded up to a quarter hour), or null when it is too late today.
  static int? earliestAsapMinute({DateTime? now}) {
    final c = now ?? manilaNow();
    var m = c.hour * 60 + c.minute + asapLeadMinutes;
    m = ((m + 14) ~/ 15) * 15;
    if (m < asapEarliestMinute) m = asapEarliestMinute;
    return m > asapLatestMinute ? null : m;
  }

  /// 'HH:mm' text for a minute-of-day number (what travels to the server).
  static String asapTimeValue(int minuteOfDay) =>
      '${(minuteOfDay ~/ 60).toString().padLeft(2, '0')}:${(minuteOfDay % 60).toString().padLeft(2, '0')}';

  /// Minute-of-day from 'HH:mm', or null when it is not a real time.
  static int? parseAsapTime(String hhmm) {
    final m = RegExp(r'^([01]\d|2[0-3]):([0-5]\d)$').firstMatch(hhmm);
    if (m == null) return null;
    return int.parse(m.group(1)!) * 60 + int.parse(m.group(2)!);
  }

  /// '15:30' -> '3:30 PM' (for the screen).
  static String asapTimeLabel(String hhmm) {
    final minute = parseAsapTime(hhmm);
    if (minute == null) return hhmm;
    final h = minute ~/ 60;
    final mm = (minute % 60).toString().padLeft(2, '0');
    final h12 = h % 12 == 0 ? 12 : h % 12;
    return '$h12:$mm ${h < 12 ? 'AM' : 'PM'}';
  }

  /// Returns a friendly error message, or null when the choice is fine.
  /// Runs before ordering (so the customer gets instant feedback) — the server
  /// repeats the very same checks, so a tampered app cannot skip them.
  static String? validate(DeliverySchedule schedule, {DateTime? now}) {
    if (schedule.isAsap) {
      final t = schedule.asapTime;
      final current = now ?? manilaNow();
      // The time is REQUIRED for "as soon as possible".
      if (t == null || t.isEmpty) {
        if (earliestAsapMinute(now: current) == null) {
          return 'Same-day delivery times are closed for today. Please pick a date and time instead.';
        }
        return 'Please set the time you want your flowers delivered today.';
      }
      final minute = parseAsapTime(t);
      if (minute == null) return 'Please choose a valid delivery time.';
      if (minute < asapEarliestMinute || minute > asapLatestMinute) {
        return 'We deliver from ${storeHoursText()}. Please choose a time in that range.';
      }
      if (minute < current.hour * 60 + current.minute + asapLeadMinutes) {
        return 'That time is too soon. Please choose a time at least $asapLeadMinutes minutes from now.';
      }
      return null;
    }
    if (schedule.date == null) return 'Please choose a delivery date.';
    if (schedule.slot == null) return 'Please choose a delivery time window.';

    final current = now ?? manilaNow();
    final start = _slotStart(schedule.date!, schedule.slot!);

    if (start.isBefore(current.add(const Duration(minutes: leadMinutes)))) {
      return 'That delivery time is too soon. Our florists need at least '
          '${leadMinutes ~/ 60} hours to prepare your order. Please choose a later time.';
    }
    if (start.isAfter(_lastAllowedMoment(current))) {
      return 'Deliveries can be scheduled up to $maxDaysAhead days ahead. Please choose an earlier date.';
    }
    return null;
  }
}