import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:lantern/core/services/logger_service.dart';
import 'package:lantern/lantern/lantern_service.dart';

export 'package:lantern/core/telemetry/telemetry_events.dart';

/// A named telemetry event. The event enums live in telemetry_events.dart.
abstract interface class TelemetryEvent {
  String get tag;
}

/// An event that is also reported, anonymously, to radiance.
abstract interface class AppFunnelEvent implements TelemetryEvent {
  /// Lowercase dotted words without digits, e.g. "checkout.started".
  String get appEventName;
}

/// The app's telemetry. Call [init] once at startup, then [track] anywhere.
abstract final class Telemetry {
  static LanternService? _service;

  /// Sends [AppFunnelEvent]s to radiance; earlier ones are only logged.
  static void init(LanternService service) {
    if (_service != null) {
      appLogger.warning('[Telemetry] init called again; replacing the service');
    }
    _service = service;
    appLogger.info('[Telemetry] Initialized; funnel events go to radiance');
  }

  /// Added to every [AppFunnelEvent] until replaced.
  static Map<String, Object?> commonProperties = const {};

  @visibleForTesting
  static void reset() {
    _service = null;
    commonProperties = const {};
  }

  /// Records [event]. Never throws into the flow it is reporting on.
  static void track(
    TelemetryEvent event, [
    Map<String, Object?> properties = const {},
  ]) {
    try {
      if (event is AppFunnelEvent) {
        properties = {
          ...commonProperties,
          // A null must not erase a value the visit already knows.
          for (final entry in properties.entries)
            if (entry.value != null) entry.key: entry.value,
        };
      }
      // The log line stays on the device and travels with issue reports.
      appLogger.info(_telemetryLine(event.tag, properties));
      if (event is! AppFunnelEvent) return;
      final service = _service;
      if (service == null) {
        appLogger.debug(
          '[Telemetry] ${event.appEventName} not sent: not initialized yet',
        );
        return;
      }
      final attributes = appEventAttributes(properties);
      appLogger.debug(
        '[Telemetry] Sending ${event.appEventName} $attributes to radiance',
      );
      // The service logs a failed send itself.
      service.recordAppEvent(event.appEventName, attributes).ignore();
    } catch (e) {
      appLogger.warning('[Telemetry] Could not track ${event.tag}: $e');
    }
  }
}

String _telemetryLine(String event, Map<String, Object?> properties) {
  final sanitized = <String, Object?>{
    for (final entry in properties.entries)
      if (entry.value != null) entry.key: entry.value,
  };
  // Values JSON can't encode are logged as strings.
  final json = jsonEncode(sanitized, toEncodable: (value) => '$value');
  return 'telemetry event=$event properties=$json';
}

/// Radiance's attribute keys for the properties that have a standard name.
const _attributeKeys = {
  'provider': 'payment.provider',
  'plan': 'payment.plan',
  'reason': 'error.type',
};

/// Every non-null property as a string attribute; radiance exports them as is.
@visibleForTesting
Map<String, String> appEventAttributes(Map<String, Object?> properties) {
  return {
    for (final MapEntry(:key, :value) in properties.entries)
      if (value != null)
        _attributeKeys[key] ?? key: value is Iterable
            ? value.join(',')
            : '$value',
  };
}
