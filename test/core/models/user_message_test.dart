import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lantern/core/models/user_message.dart';

import '../../features/user_message/user_message_test_fakes.dart'
    show testCardPng;

void main() {
  Map<String, Object?> message({
    String surface = 'snackbar',
    Object? action = const {
      'type': 'open_https_url',
      'url': 'https://getlantern.org/plans',
    },
  }) => {
    'account_id': '12345',
    'display_id': 'campaign-1:generation-2',
    'campaign_id': 'campaign-1',
    'revision_id': 'revision-3',
    'delivery_id': 'delivery-4',
    'surface': surface,
    'locale': 'en-US',
    'body': 'A localized message',
    'button_label': 'View plans',
    'action': action,
    'expires_at': DateTime.now()
        .toUtc()
        .add(const Duration(hours: 1))
        .toIso8601String(),
  };

  test('image cards require bounded raster data, a valid aspect ratio, and a title', () {
    final card = <String, Object?>{
      'title': 'Weekly impact',
      'image': testCardPng,
      'width': 16,
      'height': 9,
    };
    UserMessage? parse(Object? payload) => UserMessage.tryParse(
      jsonEncode({...message(surface: 'image_card'), 'card': payload}),
    );
    final parsed = parse(card)!;
    expect(parsed.surface, UserMessageSurface.imageCard);
    expect(parsed.card!.image, base64Decode(testCardPng));
    expect(parsed.action!.type, UserMessageActionType.openHttpsUrl);
    final withFallback = UserMessage.tryParse(
      jsonEncode({
        ...message(surface: 'image_card'),
        'card': card,
        'fallback_message': message()..remove('account_id'),
      }),
    );
    expect(withFallback?.fallback?.accountId, '12345');
    expect(withFallback?.fallback?.surface, UserMessageSurface.snackbar);
    for (final invalid in [
      null,
      {...card, 'image': '!'},
      {...card, 'width': 17},
      {...card, 'height': 17},
      {...card, 'height': 0},
      {...card, 'title': ' '},
      {...card, 'overline': 42},
      {...card, 'width': 1601, 'height': 1601},
      {...card, 'image': 'A' * 180000},
    ]) {
      expect(parse(invalid), isNull);
    }
  });

  test('parses common v1 content with its local account scope', () {
    final parsed = UserMessage.tryParse(jsonEncode(message()));

    expect(parsed, isNotNull);
    expect(parsed!.surface, UserMessageSurface.snackbar);
    expect(parsed.accountId, '12345');
    expect(parsed.action!.type, UserMessageActionType.openHttpsUrl);
    expect(parsed.action!.url, Uri.parse('https://getlantern.org/plans'));
  });

  test('supports actionless messages and open-plans actions', () {
    expect(
      UserMessage.tryParse(jsonEncode(message(action: null)))!.action,
      isNull,
    );

    final parsed = UserMessage.tryParse(
      jsonEncode(message(action: const {'type': 'open_plans'})),
    );
    expect(parsed!.action!.type, UserMessageActionType.openPlans);
  });

  test('drops unknown surfaces and degrades unsupported actions', () {
    expect(UserMessage.tryParse(jsonEncode(message(surface: 'modal'))), isNull);
    final unsafe = UserMessage.tryParse(
      jsonEncode(
        message(
          action: const {'type': 'open_https_url', 'url': 'lantern://internal'},
        ),
      ),
    );
    expect(unsafe, isNotNull);
    expect(unsafe!.action, isNull);

    final unknown = UserMessage.tryParse(
      jsonEncode(message(action: const {'type': 'future_action'})),
    );
    expect(unknown, isNotNull);
    expect(unknown!.action, isNull);
  });

  test('rejects credential-bearing HTTPS actions', () {
    final parsed = UserMessage.tryParse(
      jsonEncode(
        message(
          action: const {
            'type': 'open_https_url',
            'url': 'https://user:secret@example.com/path',
          },
        ),
      ),
    );
    expect(parsed, isNotNull);
    expect(parsed!.action, isNull);
  });

  test('returns null for empty, malformed, and expired content', () {
    expect(UserMessage.tryParse('null'), isNull);
    expect(UserMessage.tryParse('{'), isNull);
    final expired = message();
    expired['expires_at'] = DateTime.now()
        .toUtc()
        .subtract(const Duration(seconds: 1))
        .toIso8601String();
    expect(UserMessage.tryParse(jsonEncode(expired)), isNull);
  });

  test('rejects bridge content without an account scope', () {
    final unscoped = message()..remove('account_id');
    expect(UserMessage.tryParse(jsonEncode(unscoped)), isNull);
  });
}
