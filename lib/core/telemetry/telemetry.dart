import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:lantern/core/services/injection_container.dart';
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

void trackEvent(
  TelemetryEvent event, [
  Map<String, Object?> properties = const {},
]) {
  logTelemetry(event.tag, properties);
  if (event is AppFunnelEvent) {
    _recordAppEvent(event.appEventName, appEventAttributes(properties));
  }
}

void _recordAppEvent(String name, Map<String, String> attributes) {
  // Dropped until the core is up; a telemetry call never throws or blocks.
  if (!sl.isRegistered<LanternService>() || !sl.isReadySync<LanternService>()) {
    return;
  }
  try {
    sl<LanternService>().recordAppEvent(name, attributes).ignore();
  } catch (_) {}
}

/// Radiance's attribute keys, by the property that fills each.
const _appEventKeys = {
  'provider': 'payment.provider',
  'plan': 'payment.plan',
  'reason': 'error.type',
};

final _appEventValue = RegExp(r'^[A-Za-z0-9_.-]{1,32}$');
final _digit = RegExp(r'[0-9]');

/// The properties radiance accepts, under its keys. Radiance rejects a whole
/// event for one bad value, so a value it would refuse is left out here.
@visibleForTesting
Map<String, String> appEventAttributes(Map<String, Object?> properties) {
  final attributes = <String, String>{};
  for (final MapEntry(:key, :value) in _appEventKeys.entries) {
    final property = properties[key];
    if (property is! String) continue;
    if (!_appEventValue.hasMatch(property)) continue;
    if (_digit.allMatches(property).length > 4) continue;
    attributes[value] = property;
  }
  return attributes;
}

/// Writes a structured `telemetry event=... properties=...` line to the app
/// log. These lines stay on the device and travel with issue reports.
void logTelemetry(String event, Map<String, Object?> properties) {
  appLogger.info(telemetryLine(event, properties));
}

@visibleForTesting
String telemetryLine(String event, Map<String, Object?> properties) {
  final sanitized = <String, Object?>{
    for (final entry in properties.entries)
      if (entry.value != null) entry.key: entry.value,
  };
  // Values JSON can't encode are logged as strings, so a telemetry call
  // never throws into the flow it is reporting on.
  final json = jsonEncode(sanitized, toEncodable: (value) => '$value');
  return 'telemetry event=$event properties=$json';
}
