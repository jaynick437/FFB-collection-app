import 'package:flutter_test/flutter_test.dart';
import 'package:fruit_collection/main.dart';
import 'package:postgrest/postgrest.dart';

void main() {
  group('Supabase configuration and auth failure handling', () {
    test('uses bundled project defaults when no dart defines are supplied', () {
      final config = SupabaseConfig.fromEnvironment();

      expect(config.url, 'https://vxvwtnghvcnkqvndhrsa.supabase.co');
      expect(config.anonKey, isNotEmpty);
      expect(config.isConfigured, isTrue);
    });

    test('treats 401 invalid API key as a non-retryable auth/config failure',
        () {
      final failure = SyncFailureClassifier.classify(
        const PostgrestException(
          message: 'Invalid API key',
          code: '401',
          details: 'Unauthorized',
          hint: 'Double check your Supabase anon or service_role API key.',
        ),
      );

      expect(failure.category, 'authentication');
      expect(failure.retryAllowed, isFalse);
      expect(failure.statusCode, 401);
    });
  });
}
