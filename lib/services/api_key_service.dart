import '../core/config_store.dart';

/// Validated Telegram API credentials pair (`api_id` and `api_hash`).
class ApiCredentials {
  final String apiId;
  final String apiHash;

  const ApiCredentials({
    required this.apiId,
    required this.apiHash,
  });

  int get numericApiId => int.parse(apiId);
}

/// Manages user-supplied Telegram `api_id` and `api_hash` credentials.
///
/// Public builds ship with zero embedded API keys. Users register their own
/// free credentials at `https://my.telegram.org` and store them locally
/// protected by Windows DPAPI.
class ApiKeyService {
  static final RegExp _apiIdPattern = RegExp(r'^\d{5,12}$');
  static final RegExp _apiHashPattern = RegExp(r'^[0-9a-f]{32}$');

  final ConfigStore configStore;

  ApiKeyService(this.configStore);

  /// Validates and normalizes `api_id` and `api_hash`. Throws [ArgumentError] if invalid.
  static ApiCredentials validate(String rawApiId, String rawApiHash) {
    final id = rawApiId.trim();
    final hash = rawApiHash.trim().toLowerCase();

    if (!_apiIdPattern.hasMatch(id)) {
      throw ArgumentError('api_id must be 5 to 12 digits.');
    }
    if (!_apiHashPattern.hasMatch(hash)) {
      throw ArgumentError(
        'api_hash must be exactly 32 hexadecimal characters (0-9, a-f).',
      );
    }
    return ApiCredentials(apiId: id, apiHash: hash);
  }

  /// Returns stored credentials if both `api_id` and `api_hash` are present and valid.
  ApiCredentials? getCredentials() {
    final id = configStore.apiId;
    final hash = configStore.apiHash;
    if (id.isEmpty || hash.isEmpty) return null;
    try {
      return validate(id, hash);
    } catch (_) {
      return null;
    }
  }

  bool get hasCredentials => getCredentials() != null;

  /// Saves validated credentials to [ConfigStore] (DPAPI protects `apiHash`).
  /// Returns `true` if the credentials changed from the previously stored values.
  bool saveCredentials(String rawApiId, String rawApiHash) {
    final creds = validate(rawApiId, rawApiHash);
    final changed = configStore.apiId != creds.apiId ||
        configStore.apiHash != creds.apiHash;
    configStore.data['apiId'] = creds.apiId;
    configStore.data['apiHash'] = creds.apiHash;
    configStore.save();
    return changed;
  }

  /// Clears stored user credentials.
  void clearCredentials() {
    configStore.data.remove('apiId');
    configStore.data.remove('apiHash');
    configStore.save();
  }
}
