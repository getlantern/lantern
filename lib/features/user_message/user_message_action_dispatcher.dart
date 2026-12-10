import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:lantern/core/common/common.dart' show UrlUtils, appRouter;
import 'package:lantern/core/models/user_message.dart';
import 'package:lantern/core/router/router.gr.dart';
import 'package:url_launcher/url_launcher.dart';

typedef OpenUserMessageURL = Future<void> Function(Uri uri);
typedef OpenUserMessagePlans = Future<void> Function();

class UserMessageActionDispatcher {
  const UserMessageActionDispatcher({
    required OpenUserMessageURL openHttpsUrl,
    required OpenUserMessagePlans openPlans,
  }) : _openHttpsUrl = openHttpsUrl,
       _openPlans = openPlans;

  factory UserMessageActionDispatcher.application({
    Future<bool> Function(Uri) launchExternal = _launchExternal,
    Future<bool> Function(Uri) canLaunch = canLaunchUrl,
  }) {
    return UserMessageActionDispatcher(
      openHttpsUrl: (uri) async {
        if (await UrlUtils.showLinkOnTv(null, uri.toString())) return;
        final appLink = _whatsAppLink(uri);
        if (appLink != null) {
          try {
            // Windows can show an app picker for an unregistered scheme.
            final hasHandler =
                defaultTargetPlatform != TargetPlatform.windows ||
                await canLaunch(appLink);
            if (hasHandler && await launchExternal(appLink)) return;
          } on Exception {
            // Some platforms throw when the app is missing.
          }
        }
        await launchExternal(uri);
      },
      openPlans: () async {
        await appRouter.push(Plans());
      },
    );
  }

  final OpenUserMessageURL _openHttpsUrl;
  final OpenUserMessagePlans _openPlans;

  static Future<bool> _launchExternal(Uri uri) =>
      launchUrl(uri, mode: LaunchMode.externalApplication);

  static final _groupInvite = RegExp(
    r'^https://chat\.whatsapp\.com/([A-Za-z0-9]+)(?:\?mode=[A-Za-z0-9_-]+)?$',
  );
  static final _channel = RegExp(
    r'^https://(?:www\.)?whatsapp\.com/channel/([A-Za-z0-9]+)$',
  );
  static final _directChat = RegExp(
    r"^https://wa\.me/([1-9][0-9]{1,14})(?:\?text=((?:[A-Za-z0-9._~!$'()*+,;=:@/?-]|%[0-9A-Fa-f]{2})+))?$",
  );

  // The campaign carries only the HTTPS fallback. Build native links locally
  // so a message cannot supply an arbitrary app scheme or command.
  static Uri? _whatsAppLink(Uri uri) {
    final url = uri.toString();
    final group = _groupInvite.firstMatch(url);
    if (group != null) return Uri.parse('whatsapp://chat/?code=${group[1]}');
    final channel = _channel.firstMatch(url);
    if (channel != null) return Uri.parse('whatsapp://channel/${channel[1]}');

    final chat = _directChat.firstMatch(url);
    if (chat == null) return null;
    final appUrl = 'whatsapp://send/?phone=${chat[1]}';
    final text = chat[2];
    if (text == null) return Uri.parse(appUrl);
    try {
      final encoded = Uri.encodeComponent(Uri.decodeQueryComponent(text));
      return Uri.parse('$appUrl&text=$encoded');
    } on FormatException {
      return null;
    }
  }

  Future<void> dispatch(UserMessageAction action) async {
    switch (action.type) {
      case UserMessageActionType.openHttpsUrl:
        final uri = action.url;
        if (uri == null || !UserMessageAction.isAllowedHttpsUrl(uri)) return;
        await _openHttpsUrl(uri);
        return;
      case UserMessageActionType.openPlans:
        await _openPlans();
        return;
    }
  }
}
