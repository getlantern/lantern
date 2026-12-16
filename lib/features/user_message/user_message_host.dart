import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:lantern/core/common/app_eum.dart';
import 'package:lantern/core/models/user_message.dart';
import 'package:lantern/features/action_mode/provider/share_notifier.dart';
import 'package:lantern/features/vpn/provider/vpn_notifier.dart';
import 'package:lantern/features/user_message/user_message_action_dispatcher.dart';
import 'package:lantern/features/user_message/user_message_controller.dart';
import 'package:lantern/features/user_message/user_message_image_card.dart';
import 'package:lantern/features/user_message/user_message_route_observer.dart';
import 'package:lantern/features/user_message/user_message_snackbar.dart';
import 'package:loader_overlay/loader_overlay.dart';

final imageCardEligibleProvider = Provider<bool>((ref) {
  final connected = ref.watch(
    vpnProvider.select((s) => s == VPNStatus.connected),
  );
  return connected && ref.watch(shareProvider.select((s) => s.active));
});

typedef UserMessageClock = DateTime Function();
typedef CriticalOverlayCheck = bool Function(BuildContext context);

/// Keeps campaign expiry and dismissal separate from the app's snackbar queue.
/// ScaffoldMessenger can close its queue head, but not an arbitrary queued item.
class UserMessageHost extends ConsumerStatefulWidget {
  const UserMessageHost({
    required this.child,
    required this.routeObserver,
    required this.actionDispatcher,
    required this.enabled,
    this.imageCardEligible = false,
    this.now,
    this.criticalOverlayVisible,
    this.retryInterval = const Duration(milliseconds: 250),
    super.key,
  });

  final Widget child;
  final UserMessageRouteObserver routeObserver;
  final UserMessageActionDispatcher actionDispatcher;
  final bool enabled;
  final bool imageCardEligible;
  final UserMessageClock? now;
  final CriticalOverlayCheck? criticalOverlayVisible;
  final Duration retryInterval;

  @override
  ConsumerState<UserMessageHost> createState() => _UserMessageHostState();
}

class _UserMessageHostState extends ConsumerState<UserMessageHost>
    with WidgetsBindingObserver {
  AppLifecycleState _lifecycleState = AppLifecycleState.resumed;
  bool _attemptScheduled = false;
  bool _checkingCurrent = false;
  bool _active = true;
  Timer? _retryTimer;
  _UserMessagePresentation? _presentation;
  late final UserMessageController _controller;

  DateTime get _now => (widget.now?.call() ?? DateTime.now()).toUtc();

  @override
  void initState() {
    super.initState();
    _lifecycleState =
        WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed;
    _controller = ref.read(userMessageControllerProvider.notifier);
    if (_lifecycleState != AppLifecycleState.resumed) {
      Future.microtask(_controller.onBackgrounded);
    }
    WidgetsBinding.instance.addObserver(this);
    widget.routeObserver.changes.addListener(_scheduleAttempt);
  }

  @override
  void didUpdateWidget(UserMessageHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.routeObserver != widget.routeObserver) {
      oldWidget.routeObserver.changes.removeListener(_scheduleAttempt);
      widget.routeObserver.changes.addListener(_scheduleAttempt);
    }
    final eligibilityChanged =
        oldWidget.imageCardEligible != widget.imageCardEligible;
    if (eligibilityChanged &&
        widget.enabled &&
        _lifecycleState == AppLifecycleState.resumed) {
      // Radiance may now choose a different message from its local snapshot.
      unawaited(Future.microtask(_controller.loadCurrent));
    }
    if (oldWidget.enabled != widget.enabled || eligibilityChanged) {
      _scheduleAttempt();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updateDismissalTimer();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lifecycleState = state;
    if (state == AppLifecycleState.resumed) {
      unawaited(_controller.onForegrounded());
      _scheduleAttempt();
    } else {
      unawaited(_controller.onBackgrounded());
      _dismissForUnsafeState();
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(userMessageControllerProvider);
    _scheduleAttempt();
    final presentation = _presentation;
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.child,
        if (presentation?.message.surface == UserMessageSurface.snackbar)
          _snackbar(presentation!),
      ],
    );
  }

  void _scheduleAttempt() {
    if (!mounted || !_active || _attemptScheduled) return;
    _attemptScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _attemptScheduled = false;
      if (!mounted || !_active) return;
      final presentation = _presentation;
      if (presentation != null) {
        if (!_isSafeToPresent() || !_eligible(presentation.message)) {
          _dismissForUnsafeState();
        }
        return;
      }
      _attemptPresentation();
    });
  }

  bool _eligible(UserMessage message) =>
      message.surface != UserMessageSurface.imageCard ||
      widget.imageCardEligible;

  bool _isSafeToPresent() {
    if (!_active ||
        !widget.enabled ||
        _lifecycleState != AppLifecycleState.resumed) {
      return false;
    }
    if (!widget.routeObserver.canPresentUnder(_presentation?.sheet)) {
      return false;
    }
    final overlayVisible =
        widget.criticalOverlayVisible?.call(context) ??
        context.loaderOverlay.visible;
    if (overlayVisible) return false;
    return true;
  }

  Future<void> _attemptPresentation() async {
    if (_presentation != null || _checkingCurrent) return;
    final state = ref.read(userMessageControllerProvider);
    if (state.displayedThisSession || state.pending == null) {
      _retryTimer?.cancel();
      _retryTimer = null;
      return;
    }
    if (!_eligible(state.pending!) && state.pending!.fallback == null) return;
    if (!_isSafeToPresent()) {
      if (widget.enabled &&
          _lifecycleState == AppLifecycleState.resumed &&
          widget.routeObserver.isReadyForMessages) {
        _retryTimer ??= Timer(widget.retryInterval, () {
          _retryTimer = null;
          _scheduleAttempt();
        });
      } else {
        _retryTimer?.cancel();
        _retryTimer = null;
      }
      return;
    }

    _checkingCurrent = true;
    // The account or locale may have changed while a dialog kept us waiting.
    await _controller.loadCurrent();
    _checkingCurrent = false;
    if (!mounted || !_active || _presentation != null) return;
    if (!_isSafeToPresent()) {
      _scheduleAttempt();
      return;
    }
    final message = _controller.claimForPresentation(
      _now,
      imageCardEligible: widget.imageCardEligible,
    );
    if (message == null) return;
    final presentation = _UserMessagePresentation(message);
    setState(() => _presentation = presentation);

    final untilExpiration = message.expiresAt.difference(_now);
    if (untilExpiration <= Duration.zero) {
      _closePresentation(presentation);
      return;
    }
    presentation.expirationTimer = Timer(
      untilExpiration,
      () => _closePresentation(presentation),
    );
    if (message.surface == UserMessageSurface.imageCard) {
      _showImageCard(presentation);
    } else {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _onVisible(presentation),
      );
    }
  }

  Widget _snackbar(_UserMessagePresentation presentation) =>
      UserMessageSnackbar(
        message: presentation.message,
        onAction: (action) => _takeAction(presentation, action),
        onDismiss: () => _closePresentation(presentation),
      );

  void _showImageCard(_UserMessagePresentation presentation) {
    final navigator = widget.routeObserver.navigator!;
    final sheet = ModalBottomSheetRoute<void>(
      isScrollControlled: false,
      scrollControlDisabledMaxHeightRatio: .9,
      useSafeArea: true,
      clipBehavior: Clip.antiAlias,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      builder: (context) {
        return UserMessageImageCard(
          message: presentation.message,
          onDismiss: () {
            if (presentation.sheet?.isCurrent == true) {
              Navigator.of(context).pop();
            }
          },
          onAction: (action) => _takeAction(presentation, action),
        );
      },
    );
    presentation.sheet = sheet;
    unawaited(
      navigator
          .push(sheet)
          .then((_) => _closePresentation(presentation, byUser: true)),
    );
    // The sheet is still offscreen on its first frame.
    final animation = sheet.animation!;
    void onStatus(AnimationStatus status) {
      if (status != AnimationStatus.completed) return;
      animation.removeStatusListener(onStatus);
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _onVisible(presentation),
      );
    }

    animation.addStatusListener(onStatus);
    onStatus(animation.status);
  }

  bool _canPresent(_UserMessagePresentation presentation) =>
      mounted &&
      identical(_presentation, presentation) &&
      _eligible(presentation.message) &&
      !presentation.message.isExpiredAt(_now) &&
      _isSafeToPresent();

  void _takeAction(
    _UserMessagePresentation presentation,
    UserMessageAction action,
  ) {
    final canDispatch = _canPresent(presentation);
    _closePresentation(presentation, byUser: canDispatch);
    if (canDispatch) unawaited(_dispatchAction(action));
  }

  Future<void> _dispatchAction(UserMessageAction action) async {
    try {
      await widget.actionDispatcher.dispatch(action);
    } on Exception {
      // The message is already gone, so do not let a launcher or router failure
      // escape this callback.
    }
  }

  void _onVisible(_UserMessagePresentation presentation) {
    if (presentation.visible) return;
    if (!_canPresent(presentation)) {
      _closePresentation(presentation);
      return;
    }
    presentation.visible = true;
    _updateDismissalTimer();
    unawaited(_controller.markPresented(presentation.message.displayId));
  }

  void _updateDismissalTimer() {
    final presentation = _presentation;
    if (presentation == null ||
        !presentation.visible ||
        presentation.sheet != null) {
      return;
    }
    presentation.dismissalTimer?.cancel();
    if (!MediaQuery.accessibleNavigationOf(context)) {
      presentation.dismissalTimer = Timer(
        const Duration(seconds: 10),
        () => _closePresentation(presentation),
      );
    }
  }

  void _closePresentation(
    _UserMessagePresentation presentation, {
    bool byUser = false,
  }) {
    if (!mounted || !identical(_presentation, presentation)) return;
    presentation.expirationTimer?.cancel();
    presentation.dismissalTimer?.cancel();
    setState(() => _presentation = null);
    presentation.removeSheet();
    if (!presentation.visible) {
      // Back or a tap during entrance is intentional. An interrupted sheet can retry.
      if (byUser) {
        unawaited(_controller.markPresented(presentation.message.displayId));
      } else {
        _controller.releaseClaim(presentation.message.displayId, _now);
      }
    }
    _scheduleAttempt();
  }

  void _dismissForUnsafeState() {
    _retryTimer?.cancel();
    _retryTimer = null;
    final presentation = _presentation;
    if (presentation == null) return;
    _closePresentation(presentation);
  }

  @override
  void deactivate() {
    _active = false;
    _retryTimer?.cancel();
    _retryTimer = null;
    final presentation = _presentation;
    _presentation = null;
    if (presentation != null) {
      presentation.expirationTimer?.cancel();
      presentation.dismissalTimer?.cancel();
      if (presentation.sheet != null) {
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => presentation.removeSheet(),
        );
      }
      final shouldReleaseClaim = !presentation.visible;
      final releaseAt = _now;
      Future.microtask(() {
        if (shouldReleaseClaim) {
          _controller.releaseClaim(presentation.message.displayId, releaseAt);
        }
      });
    }
    super.deactivate();
  }

  @override
  void activate() {
    super.activate();
    _active = true;
    _scheduleAttempt();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.routeObserver.changes.removeListener(_scheduleAttempt);
    _retryTimer?.cancel();
    _presentation?.expirationTimer?.cancel();
    _presentation?.dismissalTimer?.cancel();
    super.dispose();
  }
}

class _UserMessagePresentation {
  _UserMessagePresentation(this.message);

  final UserMessage message;
  Timer? expirationTimer;
  Timer? dismissalTimer;
  bool visible = false;
  ModalBottomSheetRoute<void>? sheet;

  void removeSheet() {
    final route = sheet;
    if (route != null && route.isActive) route.navigator?.removeRoute(route);
  }
}
