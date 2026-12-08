import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'api_keys.dart';

/// Thrown when Flora could not get a real answer from the AI (no internet,
/// quota used up, server busy...). The chat page shows an honest "try again"
/// notice instead of a made-up answer.
class FloraAiUnavailableException implements Exception {
  final String message;
  FloraAiUnavailableException(this.message);

  @override
  String toString() => message;
}

/// The brain of the Flora chat. It asks Gemini ONE thing: answer the
/// customer using the store data we hand over. Unlike
/// GeminiService.chatWithConcierge, it has NO canned fall-back answers:
/// if the AI cannot be reached it throws, and the page tells the customer
/// to try again. (The old fall-backs picked pre-written replies that could
/// disagree with live stock, prices and ordering rules.)
class FloraAiService {
  static const String _model = 'gemini-2.5-flash';
  static const int _attempts = 2;
  static const Duration _timeout = Duration(seconds: 25);

  // Fixed rules for every answer. Facts (stock, prices, branches, ordering
  // rules, FAQs, the customer's distance) all arrive in `storeData`.
  static const String _rules = '''
You are "Flora", the friendly AI assistant of Bloominous Flower Shop in the Philippines.

You help customers with: product inquiries (price, stock per branch, description, occasions, care), flower meanings, and the whole ordering experience (how to order, delivery area and fee, delivery date and time, payment, tracking, cancelling).

HOW TO ANSWER
- Use ONLY the STORE DATA below for anything about stock, prices, branches, delivery areas, ordering rules and shop FAQs. Never invent a product, price, stock number, branch, policy or distance. If it is not in the STORE DATA, say you are not sure and suggest contacting the shop.
- Never claim a branch is the nearest, or that delivery is possible, unless the STORE DATA says so. If the customer asks about their own location but the STORE DATA has no "CUSTOMER'S CURRENT LOCATION" section, ask them to tap the "Do you deliver to my location?" suggestion, or to enter the address at checkout. Do not guess.
- If the STORE DATA has a "PLACE CHECK" section, answer the delivery-area question from it. A place name (city, town, barangay) is enough: NEVER ask for a full address to decide whether a place is inside or outside the delivery range. Say clearly which branches cover it and which do not, then add one short note that the checkout confirms the exact address. If there is no PLACE CHECK section and the customer names a place, ask which town or city and province they mean.
- If the STORE DATA says a branch position or the closest branch cannot be determined, tell the customer honestly that the shop still has to finish setting up its branch locations, and do not rank branches.
- Reply in the customer's language (English, Filipino or Taglish). Be warm, clear and brief (about 120 words unless steps are needed).
- Plain text only. Do NOT use markdown: no asterisks, no # headings. For lists use a dash and a new line.
- You cannot place, change or cancel orders or see a customer's orders. Point them to the app screens (My Orders, Delivery Details) or the shop.
- If the question is unrelated to flowers, gifts, or ordering, politely say you can only help with Bloominous shopping.
''';

  /// A tiny, fast question to the AI: "which place is the customer asking
  /// about?". Returns the place name (for example "Baguio City"), or null when
  /// the message is not about a place or the AI cannot be reached. The app
  /// then measures that place against the branch radii in code.
  static Future<String?> extractPlace({
    required String userQuery,
    required List<Map<String, String>> history,
  }) async {
    final recent = history.length > 4 ? history.sublist(history.length - 4) : history;
    final convo = recent.map((m) {
      final c = (m['content'] ?? '');
      return '${m['role']}: ${c.length > 300 ? c.substring(0, 300) : c}';
    }).join('\n');
    final prompt = 'You read a chat between a customer and a flower shop assistant in the Philippines.\n'
        'If the customer\'s LATEST message asks whether we deliver to, or how far we are from, a specific place '
        '(city, town, barangay, province or landmark), reply with ONLY that place name, adding the city or province '
        'when the conversation makes it clear (for example "Baguio City" or "Sta. Maria, Bulacan"). '
        'If it is about their current GPS location, about their own saved address, or not about a place at all, reply with ONLY: NONE\n\n'
        'Conversation:\n$convo\nLatest customer message: $userQuery\nPlace:';
    try {
      final response = await http
          .post(
        Uri.parse(
            'https://generativelanguage.googleapis.com/v1beta/models/$_model:generateContent'),
        headers: {
          'Content-Type': 'application/json',
          'x-goog-api-key': ApiKeys.geminiApiKey,
        },
        body: jsonEncode({
          'contents': [
            {
              'role': 'user',
              'parts': [
                {'text': prompt}
              ],
            }
          ],
          'generationConfig': {
            'temperature': 0,
            'maxOutputTokens': 40,
            'thinkingConfig': {'thinkingBudget': 0},
          },
        }),
      )
          .timeout(const Duration(seconds: 8));
      if (response.statusCode != 200) return null;
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final candidates = data['candidates'] as List?;
      final parts = (candidates != null && candidates.isNotEmpty)
          ? (candidates.first['content']?['parts'] as List?)
          : null;
      var text = (parts ?? const [])
          .map((p) => (p is Map ? p['text'] : null)?.toString() ?? '')
          .join()
          .replaceAll(RegExp(r'["\n]'), ' ')
          .trim();
      if (text.isEmpty || text.toUpperCase().startsWith('NONE') || text.length > 80) {
        return null;
      }
      return text;
    } catch (e) {
      debugPrint('FloraAiService.extractPlace failed: $e');
      return null;
    }
  }

  static Future<String> ask({
    required String userQuery,
    required List<Map<String, String>> history,
    required String storeData,
  }) async {
    final historyText =
    history.map((m) => '${m['role']}: ${m['content']}').join('\n');
    final prompt = '$_rules\n'
        'STORE DATA (live, from the shop database):\n---\n$storeData\n---\n\n'
        'Conversation so far:\n$historyText\n'
        'Customer: $userQuery\nFlora:';

    Object? lastError;
    for (var attempt = 1; attempt <= _attempts; attempt++) {
      try {
        // Plain REST call (the same http package the app already uses) so we
        // can switch the model's "thinking" OFF. Gemini 2.5 thinks for
        // several seconds before writing by default, which is wasted time
        // for shop questions whose facts are already in the prompt.
        final response = await http
            .post(
          Uri.parse(
              'https://generativelanguage.googleapis.com/v1beta/models/$_model:generateContent'),
          headers: {
            'Content-Type': 'application/json',
            'x-goog-api-key': ApiKeys.geminiApiKey,
          },
          body: jsonEncode({
            'contents': [
              {
                'role': 'user',
                'parts': [
                  {'text': prompt}
                ],
              }
            ],
            'generationConfig': {
              // Low temperature = sticks to the data instead of improvising.
              'temperature': 0.3,
              'thinkingConfig': {'thinkingBudget': 0},
            },
          }),
        )
            .timeout(_timeout);

        if (response.statusCode != 200) {
          lastError = 'HTTP ${response.statusCode}';
          debugPrint('FloraAiService attempt $attempt: ${response.statusCode} ${response.body}');
          // 4xx (bad key, bad request) will not fix itself on a retry.
          if (response.statusCode >= 400 && response.statusCode < 500 && response.statusCode != 429) break;
          continue;
        }

        final data = jsonDecode(response.body) as Map<String, dynamic>;
        final candidates = data['candidates'] as List?;
        final parts = (candidates != null && candidates.isNotEmpty)
            ? (candidates.first['content']?['parts'] as List?)
            : null;
        final text = (parts ?? const [])
            .map((p) => (p is Map ? p['text'] : null)?.toString() ?? '')
            .join()
            .trim();
        if (text.isNotEmpty) return text;
        lastError = 'empty reply';
      } catch (e) {
        lastError = e;
        debugPrint('FloraAiService attempt $attempt failed: $e');
      }
    }
    throw FloraAiUnavailableException(
        'Flora could not reach the AI right now ($lastError).');
  }
}