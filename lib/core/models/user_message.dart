import 'dart:convert';
import 'dart:typed_data';

enum UserMessageSurface { snackbar, imageCard }

enum UserMessageActionType { openHttpsUrl, openPlans }

class UserMessageAction {
  final UserMessageActionType type;
  final Uri? url;

  const UserMessageAction({required this.type, this.url});

  static bool isAllowedHttpsUrl(Uri uri) =>
      uri.scheme.toLowerCase() == 'https' &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty;

  static UserMessageAction? fromJson(Object? value) {
    if (value == null) return null;
    if (value is! Map<String, dynamic>) return null;
    switch (value['type']) {
      case 'open_https_url':
        final rawUrl = value['url'];
        final url = rawUrl is String ? Uri.tryParse(rawUrl) : null;
        if (url == null || !isAllowedHttpsUrl(url)) {
          return null;
        }
        return UserMessageAction(
          type: UserMessageActionType.openHttpsUrl,
          url: url,
        );
      case 'open_plans':
        final rawUrl = value['url'];
        if (rawUrl != null && rawUrl != '') {
          return null;
        }
        return const UserMessageAction(type: UserMessageActionType.openPlans);
      default:
        return null;
    }
  }
}

class UserMessageCard {
  const UserMessageCard({
    required this.title,
    this.overline,
    required this.image,
    required this.width,
    required this.height,
  });

  static const _maxImageBytes = 128 * 1024;
  final String title;
  final String? overline;
  final Uint8List image;
  final int width;
  final int height;

  static UserMessageCard? fromJson(Object? value) {
    if (value is! Map<String, dynamic>) return null;
    final title = value['title'];
    final overline = value['overline'];
    final image = value['image'];
    final width = value['width'];
    final height = value['height'];
    if (title is! String ||
        title.trim().isEmpty ||
        overline != null && overline is! String ||
        image is! String ||
        image.isEmpty ||
        image.length > ((_maxImageBytes + 2) ~/ 3) * 4 ||
        width is! int ||
        height is! int ||
        height <= 0 ||
        width > 1600 ||
        width < height ||
        9 * width > 16 * height) {
      return null;
    }
    final bytes = base64Decode(image);
    if (bytes.isEmpty || bytes.length > _maxImageBytes) return null;
    return UserMessageCard(
      title: title,
      overline: overline as String?,
      image: bytes,
      width: width,
      height: height,
    );
  }
}

/// A message Lantern can display. Campaign targeting and authoring stay in
/// Lantern Cloud.
class UserMessage {
  /// The account that owns the local pending message, not cloud response data.
  final String accountId;
  final String displayId;
  final String campaignId;
  final String revisionId;
  final String deliveryId;
  final UserMessageSurface surface;
  final UserMessageCard? card;
  final UserMessage? fallback;
  final String locale;
  final String body;
  final String? buttonLabel;
  final UserMessageAction? action;
  final DateTime expiresAt;

  const UserMessage({
    required this.accountId,
    required this.displayId,
    required this.campaignId,
    required this.revisionId,
    required this.deliveryId,
    required this.surface,
    required this.locale,
    required this.body,
    required this.expiresAt,
    this.buttonLabel,
    this.action,
    this.card,
    this.fallback,
  });

  bool get isExpired => isExpiredAt(DateTime.now().toUtc());

  bool isExpiredAt(DateTime now) => !expiresAt.isAfter(now.toUtc());

  /// Reads common-contract bridge JSON. Unknown surfaces are dropped; unknown
  /// or unsafe actions leave a body-only message.
  static UserMessage? tryParse(String encoded) {
    if (encoded.trim() == 'null') return null;
    try {
      final value = jsonDecode(encoded);
      if (value is! Map<String, dynamic>) return null;
      return _parse(value, _requiredString(value, 'account_id'));
    } on FormatException {
      return null;
    }
  }

  static UserMessage? _parse(Map<String, dynamic> value, String accountId) {
    try {
      final surface = switch (value['surface']) {
        'snackbar' => UserMessageSurface.snackbar,
        'image_card' => UserMessageSurface.imageCard,
        _ => null,
      };
      if (surface == null) return null;
      final card = surface == UserMessageSurface.imageCard
          ? UserMessageCard.fromJson(value['card'])
          : null;
      if (surface == UserMessageSurface.imageCard && card == null) return null;

      final alternative = value['fallback_message'];
      final fallback =
          surface == UserMessageSurface.imageCard &&
              alternative is Map<String, dynamic> &&
              alternative['surface'] == 'snackbar'
          ? _parse(alternative, accountId)
          : null;
      final message = UserMessage(
        accountId: accountId,
        fallback: fallback,
        displayId: _requiredString(value, 'display_id'),
        campaignId: _requiredString(value, 'campaign_id'),
        revisionId: _requiredString(value, 'revision_id'),
        deliveryId: _requiredString(value, 'delivery_id'),
        surface: surface,
        card: card,
        locale: _requiredString(value, 'locale'),
        body: _requiredString(value, 'body'),
        buttonLabel: _optionalString(value, 'button_label'),
        action: UserMessageAction.fromJson(value['action']),
        expiresAt: DateTime.parse(_requiredString(value, 'expires_at')).toUtc(),
      );
      return message.isExpired ? null : message;
    } on FormatException {
      return null;
    }
  }

  static String _requiredString(Map<String, dynamic> json, String key) {
    final value = json[key];
    if (value is! String || value.isEmpty) {
      throw FormatException('Missing $key');
    }
    return value;
  }

  static String? _optionalString(Map<String, dynamic> json, String key) {
    final value = json[key];
    if (value == null) return null;
    if (value is! String || value.isEmpty) {
      throw FormatException('Invalid $key');
    }
    return value;
  }
}
