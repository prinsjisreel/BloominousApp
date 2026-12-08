import 'dart:convert';
import 'package:http/http.dart' as http;

/// The answer to "what do we know about this email?" - two yes/no facts, never a profile.
class EmailStatus {
  /// true when the server answered. false means "could not check" (offline, server hiccup):
  /// callers should then carry on and let Firebase Auth itself accept or reject the attempt.
  final bool checked;

  /// A Firebase Auth account with this email exists.
  final bool exists;

  /// That account is an employee / admin / delivery account.
  final bool isStaff;

  /// The staff role (only filled when [isStaff] is true).
  final String? role;

  const EmailStatus({
    required this.checked,
    this.exists = false,
    this.isStaff = false,
    this.role,
  });
}

/// Calls check_email_status.php. It REPLACES the sign-up / login screens' old direct reads of
/// the `users` and `customers` collections while signed out, which is what let firestore.rules
/// lock those two collections down.
class EmailCheckService {
  static const String _endpoint =
      'https://honeydew-duck-132160.hostingersite.com/check_email_status.php';

  static Future<EmailStatus> check(String email) async {
    try {
      final response = await http
          .post(
            Uri.parse(_endpoint),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'email': email.trim().toLowerCase()}),
          )
          .timeout(const Duration(seconds: 10));

      final data = jsonDecode(response.body) as Map<String, dynamic>;
      if (data['success'] != true) return const EmailStatus(checked: false);

      return EmailStatus(
        checked: true,
        exists: data['exists'] == true,
        isStaff: data['isStaff'] == true,
        role: data['role'] as String?,
      );
    } catch (_) {
      return const EmailStatus(checked: false);
    }
  }
}
