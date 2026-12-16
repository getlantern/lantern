import 'package:lantern/core/models/available_servers.dart';

/// Probe latency below this shows a green dot; at or above it, yellow.
const fastLatencyThresholdMs = 100;

/// What a server list row shows for one server, or for the best of a group.
sealed class LatencyStatus {
  const LatencyStatus();

  factory LatencyStatus.of(Server server) {
    if (server.lastProbeSucceeded) {
      return LatencyMeasured(server.selectionHistory!.lastSuccessDelayMs);
    }
    if (server.isProbedUnreachable) return const LatencyUnreachable();
    if (server.lastProbeFailed) return const LatencyCheckFailed();
    return const LatencyUntested();
  }

  /// Prefer a current measurement, then an untested server, then a failed
  /// check. A group is unreachable once every server is unreachable.
  factory LatencyStatus.best(Iterable<Server> servers) {
    LatencyStatus best = const LatencyUnreachable();
    for (final status in servers.map(LatencyStatus.of)) {
      best = switch ((best, status)) {
        (LatencyMeasured(:final ms), LatencyMeasured(ms: final other)) =>
          other < ms ? status : best,
        (LatencyMeasured(), _) => best,
        (_, LatencyMeasured()) => status,
        (_, LatencyUntested()) => status,
        (LatencyUnreachable(), LatencyCheckFailed()) => status,
        _ => best,
      };
    }
    return best;
  }
}

class LatencyMeasured extends LatencyStatus {
  final int ms;

  const LatencyMeasured(this.ms);

  bool get isFast => ms < fastLatencyThresholdMs;
}

class LatencyUntested extends LatencyStatus {
  const LatencyUntested();
}

class LatencyCheckFailed extends LatencyStatus {
  const LatencyCheckFailed();
}

class LatencyUnreachable extends LatencyStatus {
  const LatencyUnreachable();
}
