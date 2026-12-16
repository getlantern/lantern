/// Authorizes removing a device for one sign-in attempt.
class DeviceLimitAuthorization {
  const DeviceLimitAuthorization.password({
    required int this._legacyID,
    required String legacyToken,
  }) : _token = legacyToken;

  const DeviceLimitAuthorization.oauth(this._token) : _legacyID = null;

  final int? _legacyID;
  final String _token;

  Map<String, Object> toJson() => switch (_legacyID) {
    final int id => {'legacyID': id, 'legacyToken': _token},
    null => {'oauthToken': _token},
  };
}
