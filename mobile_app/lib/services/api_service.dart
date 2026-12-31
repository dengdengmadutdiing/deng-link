import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';
import 'package:image/image.dart' as image;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

class ApiException implements Exception {
  const ApiException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}

class _RefreshingHttpClient extends http.BaseClient {
  _RefreshingHttpClient(this._inner, this._refreshAccessToken);

  final http.Client _inner;
  final Future<String?> Function() _refreshAccessToken;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final authorization = request.headers['Authorization'];
    final retryRequest = _copyRequest(request);
    final response = await _inner.send(request);
    if (response.statusCode != 401 || authorization == null) {
      return response;
    }

    final unauthorized = await http.Response.fromStream(response);
    final refreshedToken = await _refreshAccessToken();
    if (refreshedToken == null || retryRequest == null) {
      return _streamedResponse(unauthorized);
    }

    retryRequest.headers['Authorization'] = 'Bearer $refreshedToken';
    return _inner.send(retryRequest);
  }

  http.Request? _copyRequest(http.BaseRequest request) {
    if (request is! http.Request) return null;
    return http.Request(request.method, request.url)
      ..headers.addAll(request.headers)
      ..body = request.body
      ..encoding = request.encoding
      ..followRedirects = request.followRedirects
      ..maxRedirects = request.maxRedirects
      ..persistentConnection = request.persistentConnection;
  }

  http.StreamedResponse _streamedResponse(http.Response response) {
    return http.StreamedResponse(
      Stream<List<int>>.value(response.bodyBytes),
      response.statusCode,
      contentLength: response.contentLength,
      request: response.request,
      headers: response.headers,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }

  @override
  void close() => _inner.close();
}

class ApiService {
  static const int updateDownloadStatusSuccessful = 8;
  static const int updateDownloadStatusFailed = 16;
  static const _authTokenPreferenceKey = 'deng_link_auth_token_v1';
  static const _userProfilePreferenceKey = 'deng_link_user_profile_v1';
  static const _installedBuildVersionPreferenceKey =
      'deng_link_installed_build_version_v1';
  static const _installedReleaseIdPreferenceKey =
      'deng_link_installed_release_id_v1';
  static const _installedReleaseTimePreferenceKey =
      'deng_link_installed_release_time_v1';
  static const _conversationPreferenceName = 'cached_conversations_v1';
  static const _appVersionPreferenceName = 'cached_app_version_v1';
  static const _messagePreferencePrefix = 'deng_link_messages_v1_';
  static const _chatSettingsPreferencePrefix = 'deng_link_chat_settings_v1_';
  static const _feedPreferencePrefix = 'deng_link_feed_v1_';
  static const _friendsPreferencePrefix = 'deng_link_friends_v1_';
  static const _friendRequestsPreferencePrefix =
      'deng_link_friend_requests_v1_';
  static const _connectionSuggestionsPreferencePrefix =
      'deng_link_connection_suggestions_v1_';
  static const _activeUsersPreferencePrefix = 'deng_link_active_users_v1_';
  static const _notificationsPreferencePrefix = 'deng_link_notifications_v1_';
  static const _profilePreferencePrefix = 'deng_link_profile_v1_';
  static const _updaterChannel = MethodChannel('deng_link/apk_updater');

  ApiService.forCurrentPlatform({http.Client? client})
    : baseUrl = 'https://deng-link-api.onrender.com',
      _transport = client ?? http.Client() {
    _client = _RefreshingHttpClient(_transport, _refreshAccessToken);
  }

  ApiService({required this.baseUrl, http.Client? client})
    : _transport = client ?? http.Client() {
    _client = _RefreshingHttpClient(_transport, _refreshAccessToken);
  }

  final String baseUrl;
  final http.Client _transport;
  late final http.Client _client;
  final StreamController<Map<String, dynamic>> _events =
      StreamController<Map<String, dynamic>>.broadcast();
  String? _token;
  Map<String, dynamic>? _cachedUserProfile;
  final Map<String, List<Map<String, dynamic>>> _cachedFeeds = {};
  final Map<int, Map<String, dynamic>> _cachedProfiles = {};
  List<Map<String, dynamic>> _cachedFriends = [];
  List<Map<String, dynamic>> _cachedFriendRequests = [];
  List<Map<String, dynamic>> _cachedConnectionSuggestions = [];
  List<Map<String, dynamic>> _cachedActiveUsers = [];
  Map<String, dynamic>? _cachedNotifications;
  List<Map<String, dynamic>> _cachedConversations = [];
  final Map<int, List<Map<String, dynamic>>> _cachedMessages = {};
  final Map<int, Map<String, dynamic>> _cachedChatSettings = {};
  bool _hasCachedConversations = false;
  Map<String, String>? _cachedAppVersion;
  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _socketSubscription;
  Timer? _reconnectTimer;
  Timer? _heartbeatTimer;
  String? _socketUserId;
  int _reconnectAttempts = 0;
  bool _shouldReconnect = false;
  Future<void>? _conversationPrefetchRequest;
  Future<String?>? _tokenRefreshRequest;
  final Set<String> _deliveredIncomingCallIds = {};
  final List<Map<String, dynamic>> _pendingIncomingCallEvents = [];

  Stream<Map<String, dynamic>> get events => _events.stream;
  bool get isAuthenticated => _token != null;
  bool get isWebSocketConnected => _channel != null;
  Map<String, dynamic>? get cachedUserProfile =>
      _cachedUserProfile == null ? null : Map.of(_cachedUserProfile!);
  Map<String, String>? get cachedAppVersion =>
      _cachedAppVersion == null ? null : Map.of(_cachedAppVersion!);
  List<Map<String, dynamic>> get cachedFriends =>
      List<Map<String, dynamic>>.unmodifiable(_cachedFriends);
  List<Map<String, dynamic>> get cachedFriendRequests =>
      List<Map<String, dynamic>>.unmodifiable(_cachedFriendRequests);
  List<Map<String, dynamic>> get cachedConnectionSuggestions =>
      List<Map<String, dynamic>>.unmodifiable(_cachedConnectionSuggestions);
  List<Map<String, dynamic>> get cachedActiveUsers =>
      List<Map<String, dynamic>>.unmodifiable(_cachedActiveUsers);
  Map<String, dynamic>? get cachedNotifications => _cachedNotifications == null
      ? null
      : Map<String, dynamic>.of(_cachedNotifications!);
  List<Map<String, dynamic>> get cachedConversations =>
      List<Map<String, dynamic>>.unmodifiable(_cachedConversations);
  List<Map<String, dynamic>> cachedMessagesFor(int otherUserId) =>
      List<Map<String, dynamic>>.unmodifiable(
        _cachedMessages[otherUserId] ?? const [],
      );
  Map<String, dynamic>? cachedChatSettingsFor(int otherUserId) {
    final settings = _cachedChatSettings[otherUserId];
    return settings == null ? null : Map<String, dynamic>.of(settings);
  }

  List<Map<String, dynamic>> cachedPostsFor({
    int? authorId,
    String? postType,
    bool clipsOnly = false,
  }) {
    final key = _feedPreferenceKey(
      authorId: authorId,
      postType: postType,
      clipsOnly: clipsOnly,
    );
    return List<Map<String, dynamic>>.unmodifiable(
      key == null ? const [] : _cachedFeeds[key] ?? const [],
    );
  }

  Map<String, dynamic>? cachedProfileFor(int userId) {
    final profile = _cachedProfiles[userId];
    return profile == null ? null : _sanitizeCachedProfile(userId, profile);
  }

  Map<String, dynamic> _sanitizeCachedProfile(
    int userId,
    Map<String, dynamic> profile,
  ) {
    final cached = Map<String, dynamic>.of(profile);
    if (userId != int.tryParse('${_cachedUserProfile?['id']}')) {
      cached.remove('phone');
      cached.remove('email');
    }
    return cached;
  }

  List<Map<String, dynamic>> takePendingIncomingCalls() {
    final pending = List<Map<String, dynamic>>.of(_pendingIncomingCallEvents);
    _pendingIncomingCallEvents.clear();
    return pending;
  }

  void acknowledgeIncomingCall(String callId) {
    _pendingIncomingCallEvents.removeWhere(
      (event) => event['call_id']?.toString() == callId,
    );
  }

  Future<void> restoreSession() async {
    final preferences = await SharedPreferences.getInstance();
    _token = preferences.getString(_authTokenPreferenceKey);
    await _loadCachedAppVersion(preferences);
    final savedProfile = preferences.getString(_userProfilePreferenceKey);
    if (savedProfile == null) {
      _cachedUserProfile = null;
      return;
    }
    try {
      final decoded = jsonDecode(savedProfile);
      _cachedUserProfile = decoded is Map<String, dynamic> ? decoded : null;
    } on FormatException {
      _cachedUserProfile = null;
    }
    if (_cachedUserProfile != null) {
      final userId = int.tryParse('${_cachedUserProfile!['id']}');
      if (userId != null) _cachedProfiles[userId] = Map.of(_cachedUserProfile!);
      await _loadCachedConversations(preferences);
      _loadCachedMessages(preferences);
      _loadCachedAccountData(preferences);
    }
  }

  Future<void> clearStoredSession() async {
    final userId = _cachedUserProfile?['id'];
    _clearSessionMemory();
    await Future.wait([_closeWebSocket(), _removePersistedSession(userId)]);
  }

  void _clearSessionMemory() {
    _shouldReconnect = false;
    _socketUserId = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _deliveredIncomingCallIds.clear();
    _pendingIncomingCallEvents.clear();
    _conversationPrefetchRequest = null;
    _cachedConversations = [];
    _cachedMessages.clear();
    _cachedChatSettings.clear();
    _cachedFeeds.clear();
    _cachedProfiles.clear();
    _cachedFriends = [];
    _cachedFriendRequests = [];
    _cachedConnectionSuggestions = [];
    _cachedActiveUsers = [];
    _cachedNotifications = null;
    _hasCachedConversations = false;
    _token = null;
    _cachedUserProfile = null;
  }

  Future<void> _removePersistedSession(Object? userId) async {
    final preferences = await SharedPreferences.getInstance();
    final removals = <Future<bool>>[
      preferences.remove(_authTokenPreferenceKey),
      preferences.remove(_userProfilePreferenceKey),
      preferences.remove(_conversationPreferenceName),
    ];
    if (userId != null) {
      final accountKeys = {
        '$_friendsPreferencePrefix$userId',
        '$_friendRequestsPreferencePrefix$userId',
        '$_connectionSuggestionsPreferencePrefix$userId',
        '$_activeUsersPreferencePrefix$userId',
        '$_notificationsPreferencePrefix$userId',
        '$_profilePreferencePrefix$userId',
      };
      final accountPrefixes = [
        '$_messagePreferencePrefix${userId}_',
        '$_chatSettingsPreferencePrefix${userId}_',
        '$_feedPreferencePrefix$userId-',
      ];
      for (final key in preferences.getKeys()) {
        if (accountKeys.contains(key) ||
            accountPrefixes.any((prefix) => key.startsWith(prefix))) {
          removals.add(preferences.remove(key));
        }
      }
    }
    await Future.wait(removals);
  }

  String resolveUrl(String path) {
    final uri = Uri.parse(path);
    return uri.hasScheme ? path : Uri.parse(baseUrl).resolve(path).toString();
  }

  Future<Map<String, dynamic>> getCurrentUser() async {
    final profile = _mapFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/me'),
        headers: _authorizedHeaders(),
      ),
    );
    await _storeCachedUserProfile(profile);
    return profile;
  }

  Future<void> sendHeartbeat() async {
    _decodeResponse(
      await _client.post(
        Uri.parse('$baseUrl/me/heartbeat'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<void> markOffline() async {
    _decodeResponse(
      await _client.post(
        Uri.parse('$baseUrl/me/offline'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<Map<String, String>?> getCachedAppVersion() async {
    if (_cachedAppVersion != null) return Map.of(_cachedAppVersion!);
    final preferences = await SharedPreferences.getInstance();
    await _loadCachedAppVersion(preferences);
    return _cachedAppVersion == null ? null : Map.of(_cachedAppVersion!);
  }

  Future<Map<String, String>> getAppVersion() async {
    try {
      final response = _mapFromResponse(
        await _client.get(Uri.parse('$baseUrl/app-version')),
      );
      final version = response['latest_version'];
      final aboutText = response['about_text'];
      final downloadUrl = response['download_url'];
      final apkUrl = response['apk_url'] ?? downloadUrl;
      final releaseNotes = response['release_notes'] ?? '';
      final releaseId = response['release_id']?.toString() ?? '';
      final publishedAt = response['published_at'] ?? '';
      final privacyPolicyText = response['privacy_policy_text'] ?? '';
      final termsText = response['terms_text'] ?? '';
      if (version is! String ||
          aboutText is! String ||
          downloadUrl is! String ||
          apkUrl is! String ||
          releaseNotes is! String ||
          publishedAt is! String ||
          privacyPolicyText is! String ||
          termsText is! String) {
        throw const ApiException(
          'The server returned invalid app version data.',
        );
      }

      final appInfo = {
        'latest_version': version,
        'about_text': aboutText,
        'download_url': downloadUrl,
        'apk_url': apkUrl,
        'release_notes': releaseNotes,
        'release_id': releaseId,
        'published_at': publishedAt,
        'privacy_policy_text': privacyPolicyText,
        'terms_text': termsText,
      };
      _cachedAppVersion = appInfo;
      try {
        final saved = await (await SharedPreferences.getInstance()).setString(
          _appVersionPreferenceName,
          jsonEncode(appInfo),
        );
        if (!saved) debugPrint('Could not cache app version information.');
      } on Object catch (error) {
        debugPrint('Could not cache app version information: $error');
      }
      return Map.of(appInfo);
    } on Object {
      final cached = await getCachedAppVersion();
      if (cached != null) return cached;
      rethrow;
    }
  }

  Future<bool> isUpdateAvailable(
    Map<String, String> appInfo,
    String installedVersion,
  ) async {
    final latestVersion = appInfo['latest_version'];
    final releaseId = appInfo['release_id'];
    final publishedAt = appInfo['published_at'];
    if (latestVersion == null || releaseId == null || publishedAt == null) {
      throw const ApiException('The release metadata is incomplete.');
    }

    final preferences = await SharedPreferences.getInstance();
    final recordedVersion = preferences.getString(
      _installedBuildVersionPreferenceKey,
    );
    final installedReleaseId = preferences.getString(
      _installedReleaseIdPreferenceKey,
    );
    final installedReleaseTime = preferences.getString(
      _installedReleaseTimePreferenceKey,
    );

    if (latestVersion == installedVersion &&
        (recordedVersion != installedVersion || installedReleaseId == null)) {
      await preferences.setString(
        _installedBuildVersionPreferenceKey,
        installedVersion,
      );
      await preferences.setString(_installedReleaseIdPreferenceKey, releaseId);
      await preferences.setString(
        _installedReleaseTimePreferenceKey,
        publishedAt,
      );
      return false;
    }

    final versionIsNewer = _isVersionNewer(latestVersion, installedVersion);
    final latestPublished = DateTime.tryParse(publishedAt);
    final installedPublished = DateTime.tryParse(installedReleaseTime ?? '');
    final latestReleaseNumber = int.tryParse(releaseId);
    final installedReleaseNumber = int.tryParse(installedReleaseId ?? '');
    final releaseIsNewer =
        installedReleaseId != null &&
        installedReleaseId != releaseId &&
        ((latestReleaseNumber != null &&
                installedReleaseNumber != null &&
                latestReleaseNumber > installedReleaseNumber) ||
            latestPublished == null ||
            installedPublished == null ||
            latestPublished.isAfter(installedPublished));
    return versionIsNewer || releaseIsNewer;
  }

  Future<void> recordInstalledRelease(Map<String, String> appInfo) async {
    final version = appInfo['latest_version'];
    final releaseId = appInfo['release_id'];
    final publishedAt = appInfo['published_at'];
    if (version == null || releaseId == null || publishedAt == null) {
      throw const ApiException('The release metadata is incomplete.');
    }

    final preferences = await SharedPreferences.getInstance();
    await preferences.setString(_installedBuildVersionPreferenceKey, version);
    await preferences.setString(_installedReleaseIdPreferenceKey, releaseId);
    await preferences.setString(
      _installedReleaseTimePreferenceKey,
      publishedAt,
    );
  }

  bool _isVersionNewer(String latest, String current) {
    List<int> parts(String version) => version
        .trim()
        .replaceFirst(RegExp(r'^[vV]'), '')
        .split(RegExp(r'[^0-9]+'))
        .where((part) => part.isNotEmpty)
        .map(int.parse)
        .toList();

    final latestParts = parts(latest);
    final currentParts = parts(current);
    if (latestParts.isEmpty || currentParts.isEmpty) return false;
    final length = latestParts.length > currentParts.length
        ? latestParts.length
        : currentParts.length;
    for (var index = 0; index < length; index++) {
      final latestPart = index < latestParts.length ? latestParts[index] : 0;
      final currentPart = index < currentParts.length ? currentParts[index] : 0;
      if (latestPart != currentPart) return latestPart > currentPart;
    }
    return false;
  }

  Future<Map<String, dynamic>> getProfile(int userId) async {
    final cached = cachedProfileFor(userId);
    if (cached != null) {
      unawaited(
        _refreshProfile(userId).then<void>((_) {}).catchError((Object error) {
          debugPrint('Background profile refresh failed: $error');
        }),
      );
      return cached;
    }
    return _refreshProfile(userId);
  }

  Future<Map<String, dynamic>> _refreshProfile(int userId) async {
    final response = await _client.get(
      Uri.parse('$baseUrl/profiles/$userId'),
      headers: {..._authorizedHeaders(), 'Accept': 'application/json'},
    );
    final profile = _mapFromResponse(response);
    final cachedProfile = _sanitizeCachedProfile(userId, profile);
    _cachedProfiles[userId] = cachedProfile;
    try {
      final saved = await (await SharedPreferences.getInstance()).setString(
        '$_profilePreferencePrefix$userId',
        jsonEncode(cachedProfile),
      );
      if (!saved) debugPrint('Could not cache profile data for $userId.');
    } on Object catch (error) {
      debugPrint('Could not cache profile data for $userId: $error');
    }
    return profile;
  }

  Future<int> downloadAndInstallUpdate(String apkUrl) async {
    final uri = Uri.tryParse(apkUrl);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        !uri.path.toLowerCase().endsWith('.apk')) {
      throw const ApiException('The APK update link is invalid.');
    }
    if (defaultTargetPlatform != TargetPlatform.android) {
      throw const ApiException(
        'In-app APK installation is only available on Android.',
      );
    }
    try {
      final downloadId = await _updaterChannel.invokeMethod<int>(
        'downloadAndInstall',
        {'url': uri.toString()},
      );
      if (downloadId == null) {
        throw const ApiException('The APK update download did not start.');
      }
      return downloadId;
    } on PlatformException catch (error) {
      throw ApiException(error.message ?? 'Could not start the app update.');
    } on MissingPluginException {
      throw const ApiException('The in-app updater is unavailable.');
    }
  }

  Future<Map<String, int>> getUpdateDownloadProgress(int downloadId) async {
    try {
      final response = await _updaterChannel.invokeMapMethod<String, dynamic>(
        'getDownloadProgress',
        {'downloadId': downloadId},
      );
      final status = response?['status'];
      final downloaded = response?['bytesDownloaded'];
      final total = response?['totalBytes'];
      if (status is! int || downloaded is! int || total is! int) {
        throw const ApiException('The APK update progress is unavailable.');
      }
      return {
        'status': status,
        'bytesDownloaded': downloaded,
        'totalBytes': total,
      };
    } on PlatformException catch (error) {
      throw ApiException(error.message ?? 'Could not read update progress.');
    } on MissingPluginException {
      throw const ApiException('The in-app updater is unavailable.');
    }
  }

  Future<Map<String, String>> updateAppInfo(Map<String, String> appInfo) async {
    final result = _mapFromResponse(
      await _client.put(
        Uri.parse('$baseUrl/admin/app-info'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode(appInfo),
      ),
    );
    final updated = {
      'latest_version': '${result['latest_version'] ?? ''}',
      'about_text': '${result['about_text'] ?? ''}',
      'download_url': '${result['download_url'] ?? ''}',
      'apk_url': '${result['apk_url'] ?? result['download_url'] ?? ''}',
      'release_notes': '${result['release_notes'] ?? ''}',
      'release_id': '${result['release_id'] ?? ''}',
      'published_at': '${result['published_at'] ?? ''}',
      'privacy_policy_text': '${result['privacy_policy_text'] ?? ''}',
      'terms_text': '${result['terms_text'] ?? ''}',
    };
    _cachedAppVersion = {...?_cachedAppVersion, ...updated};
    final saved = await (await SharedPreferences.getInstance()).setString(
      _appVersionPreferenceName,
      jsonEncode(_cachedAppVersion),
    );
    if (!saved) debugPrint('Could not cache updated app information.');
    return Map.of(_cachedAppVersion!);
  }

  Future<Map<String, dynamic>> requestBirthdayChange({
    required DateTime requestedBirthday,
    required String reason,
    Uint8List? attachment,
    String? attachmentName,
    String? attachmentUrl,
  }) async {
    if (attachment == null &&
        (attachmentUrl == null || attachmentUrl.isEmpty)) {
      throw const ApiException('Select an ID document to attach.');
    }
    final uri = Uri.parse('$baseUrl/me/birthday-change-request');
    if (attachment == null) {
      return _mapFromResponse(
        await _client.post(
          uri,
          headers: {
            ..._authorizedHeaders(),
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'requested_birthday': requestedBirthday.toIso8601String().substring(
              0,
              10,
            ),
            'reason': reason,
            'attachment_url': attachmentUrl,
          }),
        ),
      );
    }
    final suffix = (attachmentName ?? '').split('.').last.toLowerCase();
    final mediaType = switch (suffix) {
      'pdf' => MediaType('application', 'pdf'),
      'png' => MediaType('image', 'png'),
      'webp' => MediaType('image', 'webp'),
      _ => MediaType('image', 'jpeg'),
    };
    final request = http.MultipartRequest('POST', uri)
      ..headers.addAll(_authorizedHeaders())
      ..fields['requested_birthday'] = requestedBirthday
          .toIso8601String()
          .substring(0, 10)
      ..fields['reason'] = reason
      ..files.add(
        http.MultipartFile.fromBytes(
          'attachment',
          attachment,
          filename: attachmentName ?? 'identity_document.jpg',
          contentType: mediaType,
        ),
      );
    final response = await _client.send(request);
    return _mapFromResponse(await http.Response.fromStream(response));
  }

  Future<Map<String, dynamic>> logIn({
    required String phoneOrEmail,
    required String password,
  }) async {
    final response = await _postJson('/login', {
      'phone_or_email': phoneOrEmail,
      'password': password,
    }, headers: _deviceHeaders);
    final profile = _asProfile(response['user']);
    await _storeAuthToken(response['token'], profile);
    return profile;
  }

  Future<List<Map<String, dynamic>>> getRtcIceServers() async {
    final response = await _client.get(
      Uri.parse('$baseUrl/rtc/ice-servers'),
      headers: _authorizedHeaders(),
    );
    final decoded = _decodeResponse(response);
    if (decoded is! Map<String, dynamic> || decoded['ice_servers'] is! List) {
      throw const ApiException('The server returned invalid call settings.');
    }
    return (decoded['ice_servers'] as List)
        .whereType<Map<String, dynamic>>()
        .toList();
  }

  Future<Map<String, dynamic>> toggleAdminRole(int userId) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/admin/users/$userId/toggle-admin'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<Map<String, dynamic>> adminLogIn({
    required String phoneOrEmail,
    required String password,
    required String developerSecretKey,
  }) async {
    final response = await _postJson('/admin/login', {
      'phone_or_email': phoneOrEmail,
      'password': password,
      'developer_secret_key': developerSecretKey,
    });
    final profile = _asProfile(response['user']);
    await _storeAuthToken(response['token'], profile);
    return profile;
  }

  Future<Map<String, dynamic>> exportAccountData() async {
    return _mapFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/account/export'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<void> deleteAccount(String password) async {
    final response = await _client.delete(
      Uri.parse('$baseUrl/account/me'),
      headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
      body: jsonEncode({'password': password}),
    );
    _decodeResponse(response);
    await clearStoredSession();
  }

  Future<Map<String, dynamic>> requestPasswordResetCode({
    required String phoneOrEmail,
  }) async {
    return await _postJson('/reset-password/request', {
      'phone_or_email': phoneOrEmail,
    });
  }

  Future<String> verifyPasswordResetCode({
    required String phoneOrEmail,
    required String code,
  }) async {
    final response = await _postJson('/reset-password/verify', {
      'phone_or_email': phoneOrEmail,
      'code': code,
    });
    final token = response['reset_token'];
    if (token is! String || token.isEmpty) {
      throw const ApiException(
        'The server did not return a password reset token.',
      );
    }
    return token;
  }

  Future<void> resetPassword({
    required String phoneOrEmail,
    required String newPassword,
    required String resetToken,
  }) async {
    await _postJson('/reset-password', {
      'phone_or_email': phoneOrEmail,
      'new_password': newPassword,
      'reset_token': resetToken,
    });
  }

  Future<Map<String, dynamic>> register({
    required String fullName,
    String? phoneOrEmail,
    String? phone,
    String? email,
    required String password,
    required String dob,
    String address = '',
    String city = '',
    String country = '',
  }) async {
    final contact = phoneOrEmail?.trim();
    final normalizedPhone = phone?.trim();
    final normalizedEmail = email?.trim();
    if ((contact == null || contact.isEmpty) &&
        (normalizedPhone == null || normalizedPhone.isEmpty) &&
        (normalizedEmail == null || normalizedEmail.isEmpty)) {
      throw const ApiException('Enter a phone number or email address.');
    }
    final response = await _postJson('/register', {
      'full_name': fullName,
      if (contact != null && contact.isNotEmpty) 'phone_or_email': contact,
      if (normalizedPhone != null && normalizedPhone.isNotEmpty)
        'phone': normalizedPhone,
      if (normalizedEmail != null && normalizedEmail.isNotEmpty)
        'email': normalizedEmail,
      'password': password,
      'dob': dob,
      'address': address,
      'city': city,
      'country': country,
    }, headers: _deviceHeaders);
    final profile = _asProfile(response['user']);
    await _storeAuthToken(response['token'], profile);
    return profile;
  }

  Future<void> _storeAuthToken(
    dynamic value,
    Map<String, dynamic> profile,
  ) async {
    if (value is! String || value.isEmpty) {
      throw const ApiException('The server did not return a sign-in token.');
    }
    await _storeCachedUserProfile(profile);
    final preferences = await SharedPreferences.getInstance();
    final saved = await preferences.setString(_authTokenPreferenceKey, value);
    if (!saved) {
      throw const ApiException('Could not save your sign-in session.');
    }
    _token = value;
  }

  Future<String?> _refreshAccessToken() {
    final pending = _tokenRefreshRequest;
    if (pending != null) return pending;

    late final Future<String?> refresh;
    refresh = _performAccessTokenRefresh().whenComplete(() {
      if (identical(_tokenRefreshRequest, refresh)) {
        _tokenRefreshRequest = null;
      }
    });
    _tokenRefreshRequest = refresh;
    return refresh;
  }

  Future<String?> _performAccessTokenRefresh() async {
    final token = _token;
    if (token == null) return null;
    try {
      final response = await _transport
          .post(
            Uri.parse('$baseUrl/auth/refresh'),
            headers: {'Authorization': 'Bearer $token'},
          )
          .timeout(const Duration(seconds: 15));
      if (response.statusCode == 401) {
        await clearStoredSession();
        _events.add({'type': 'session_expired'});
        return null;
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        debugPrint(
          'Token refresh failed with HTTP ${response.statusCode}; keeping the saved session.',
        );
        return null;
      }
      final decoded = jsonDecode(response.body);
      final refreshedToken = decoded is Map<String, dynamic>
          ? decoded['token']
          : null;
      if (refreshedToken is! String || refreshedToken.isEmpty) {
        debugPrint('Token refresh returned no usable access token.');
        return null;
      }
      final preferences = await SharedPreferences.getInstance();
      final saved = await preferences.setString(
        _authTokenPreferenceKey,
        refreshedToken,
      );
      if (!saved) {
        debugPrint('Could not persist the refreshed access token.');
        return null;
      }
      _token = refreshedToken;
      return refreshedToken;
    } on Object catch (error) {
      debugPrint('Could not refresh the Deng Link session: $error');
      return null;
    }
  }

  Future<void> _storeCachedUserProfile(Map<String, dynamic> profile) async {
    final preferences = await SharedPreferences.getInstance();
    final previousUserId = _cachedUserProfile?['id'];
    if (previousUserId != null && previousUserId != profile['id']) {
      await preferences.remove(_conversationPreferenceName);
      final previousUserCacheKeys = {
        '$_friendsPreferencePrefix$previousUserId',
        '$_friendRequestsPreferencePrefix$previousUserId',
        '$_connectionSuggestionsPreferencePrefix$previousUserId',
        '$_activeUsersPreferencePrefix$previousUserId',
        '$_notificationsPreferencePrefix$previousUserId',
        '$_profilePreferencePrefix$previousUserId',
      };
      final previousUserPrefixes = [
        '$_messagePreferencePrefix${previousUserId}_',
        '$_chatSettingsPreferencePrefix${previousUserId}_',
        '$_feedPreferencePrefix$previousUserId-',
      ];
      for (final key in preferences.getKeys().where(
        (key) =>
            previousUserCacheKeys.contains(key) ||
            previousUserPrefixes.any((prefix) => key.startsWith(prefix)),
      )) {
        await preferences.remove(key);
      }
      _cachedConversations = [];
      _cachedMessages.clear();
      _cachedFeeds.clear();
      _cachedProfiles.clear();
      _cachedFriends = [];
      _cachedFriendRequests = [];
      _cachedConnectionSuggestions = [];
      _cachedActiveUsers = [];
      _cachedNotifications = null;
      _hasCachedConversations = false;
    }
    final saved = await preferences.setString(
      _userProfilePreferenceKey,
      jsonEncode(profile),
    );
    if (!saved) {
      throw const ApiException('Could not save your profile on this device.');
    }
    _cachedUserProfile = Map.of(profile);
    final userId = int.tryParse('${profile['id']}');
    if (userId != null) {
      _cachedProfiles[userId] = Map.of(profile);
      final savedProfileCache = await preferences.setString(
        '$_profilePreferencePrefix$userId',
        jsonEncode(profile),
      );
      if (!savedProfileCache) {
        debugPrint('Could not cache profile data for $userId.');
      }
    }
    if (!_hasCachedConversations) {
      await _loadCachedConversations(preferences);
    }
    _loadCachedMessages(preferences);
    _loadCachedAccountData(preferences);
  }

  void _loadCachedAccountData(SharedPreferences preferences) {
    final userId = int.tryParse('${_cachedUserProfile?['id']}');
    if (userId == null) return;
    _cachedFriends = _decodeCachedList(
      preferences.getString('$_friendsPreferencePrefix$userId'),
      'friends',
    );
    _cachedFriendRequests = _decodeCachedList(
      preferences.getString('$_friendRequestsPreferencePrefix$userId'),
      'friend requests',
    );
    _cachedConnectionSuggestions = _decodeCachedList(
      preferences.getString('$_connectionSuggestionsPreferencePrefix$userId'),
      'connection suggestions',
    );
    _cachedActiveUsers = _decodeCachedList(
      preferences.getString('$_activeUsersPreferencePrefix$userId'),
      'active users',
    );
    final savedNotifications = preferences.getString(
      '$_notificationsPreferencePrefix$userId',
    );
    if (savedNotifications != null) {
      try {
        final decoded = jsonDecode(savedNotifications);
        _cachedNotifications = decoded is Map<String, dynamic> ? decoded : null;
      } on FormatException {
        debugPrint('Ignoring unreadable cached notifications.');
      }
    } else {
      _cachedNotifications = null;
    }
    for (final key in preferences.getKeys().where(
      (key) => key.startsWith('$_feedPreferencePrefix$userId-'),
    )) {
      final savedFeed = preferences.getString(key);
      if (savedFeed != null) {
        _cachedFeeds[key] = _decodeCachedList(savedFeed, key);
      }
    }
    for (final key in preferences.getKeys().where(
      (key) => key.startsWith(_profilePreferencePrefix),
    )) {
      final savedProfile = preferences.getString(key);
      if (savedProfile == null) continue;
      try {
        final decoded = jsonDecode(savedProfile);
        final profileId = int.tryParse(
          key.substring(_profilePreferencePrefix.length),
        );
        if (profileId != null && decoded is Map<String, dynamic>) {
          _cachedProfiles[profileId] = _sanitizeCachedProfile(
            profileId,
            decoded,
          );
        }
      } on FormatException {
        debugPrint('Ignoring unreadable cached profile data.');
      }
    }
    final chatSettingsPrefix = '$_chatSettingsPreferencePrefix${userId}_';
    for (final key in preferences.getKeys().where(
      (key) => key.startsWith(chatSettingsPrefix),
    )) {
      final otherUserId = int.tryParse(
        key.substring(chatSettingsPrefix.length),
      );
      final savedSettings = preferences.getString(key);
      if (otherUserId == null || savedSettings == null) continue;
      try {
        final decoded = jsonDecode(savedSettings);
        if (decoded is Map<String, dynamic> &&
            decoded['settings'] is Map<String, dynamic> &&
            decoded['has_chat_lock'] is bool) {
          _cachedChatSettings[otherUserId] = decoded;
        }
      } on FormatException {
        debugPrint('Ignoring unreadable chat settings for $otherUserId.');
      }
    }
  }

  List<Map<String, dynamic>> _decodeCachedList(String? saved, String label) {
    if (saved == null) return [];
    try {
      final decoded = jsonDecode(saved);
      return decoded is List
          ? decoded.whereType<Map<String, dynamic>>().toList()
          : [];
    } on FormatException {
      debugPrint('Ignoring unreadable cached $label.');
      return [];
    }
  }

  Future<void> _cacheAccountList(
    String preferencePrefix,
    String label,
    List<Map<String, dynamic>> values,
  ) async {
    final userId = _cachedUserProfile?['id'];
    if (userId == null) return;
    try {
      final saved = await (await SharedPreferences.getInstance()).setString(
        '$preferencePrefix$userId',
        jsonEncode(values),
      );
      if (!saved) debugPrint('Could not cache $label.');
    } on Object catch (error) {
      debugPrint('Could not cache $label: $error');
    }
  }

  String? _messagePreferenceKey(int otherUserId) {
    final userId = _cachedUserProfile?['id'];
    if (userId == null) return null;
    return '$_messagePreferencePrefix${userId}_$otherUserId';
  }

  String? _chatSettingsPreferenceKey(int otherUserId) {
    final userId = _cachedUserProfile?['id'];
    if (userId == null) return null;
    return '$_chatSettingsPreferencePrefix${userId}_$otherUserId';
  }

  Future<void> _cacheChatSettings(
    int otherUserId,
    Map<String, dynamic> settings,
  ) async {
    final key = _chatSettingsPreferenceKey(otherUserId);
    if (key == null) return;
    _cachedChatSettings[otherUserId] = Map<String, dynamic>.of(settings);
    try {
      final saved = await (await SharedPreferences.getInstance()).setString(
        key,
        jsonEncode(settings),
      );
      if (!saved) debugPrint('Could not cache chat settings for $otherUserId.');
    } on Object catch (error) {
      debugPrint('Could not cache chat settings for $otherUserId: $error');
    }
  }

  void _loadCachedMessages(SharedPreferences preferences) {
    _cachedMessages.clear();
    final userId = _cachedUserProfile?['id'];
    if (userId == null) return;
    for (final conversation in _cachedConversations) {
      final otherUserId = int.tryParse(
        '${conversation['peer_id'] ?? conversation['id'] ?? conversation['user_id']}',
      );
      if (otherUserId == null) continue;
      final saved = preferences.getString(
        '$_messagePreferencePrefix${userId}_$otherUserId',
      );
      if (saved == null) continue;
      try {
        final decoded = jsonDecode(saved);
        if (decoded is List) {
          _cachedMessages[otherUserId] = decoded
              .whereType<Map<String, dynamic>>()
              .toList();
        }
      } on FormatException {
        debugPrint('Ignoring unreadable cached messages for $otherUserId.');
      }
    }
  }

  Future<void> cacheMessagesFor(
    int otherUserId,
    List<Map<String, dynamic>> messages,
  ) async {
    final key = _messagePreferenceKey(otherUserId);
    if (key == null) return;
    _cachedMessages[otherUserId] = messages
        .map((message) => Map<String, dynamic>.of(message))
        .toList();
    try {
      final saved = await (await SharedPreferences.getInstance()).setString(
        key,
        jsonEncode(messages),
      );
      if (!saved) debugPrint('Could not cache messages for $otherUserId.');
    } on Object catch (error) {
      debugPrint('Could not cache messages for $otherUserId: $error');
    }
  }

  String? get _conversationPreferenceKey {
    if (_cachedUserProfile?['id'] == null) return null;
    return _conversationPreferenceName;
  }

  Future<void> _loadCachedConversations(SharedPreferences preferences) async {
    final saved = preferences.getString(_conversationPreferenceName);
    if (saved == null) {
      _cachedConversations = [];
      _hasCachedConversations = true;
      return;
    }
    try {
      final decoded = jsonDecode(saved);
      if (decoded is! List) {
        _cachedConversations = [];
        _hasCachedConversations = true;
        return;
      }
      _cachedConversations = decoded.whereType<Map<String, dynamic>>().toList();
      _cachedConversations.sort(_compareConversationRecency);
      _hasCachedConversations = true;
    } on FormatException {
      debugPrint('Ignoring unreadable cached conversations.');
      _cachedConversations = [];
      _hasCachedConversations = true;
    }
  }

  Future<void> _loadCachedAppVersion(SharedPreferences preferences) async {
    final saved = preferences.getString(_appVersionPreferenceName);
    if (saved == null) return;
    try {
      final decoded = jsonDecode(saved);
      if (decoded is Map<String, dynamic>) {
        _cachedAppVersion = decoded.map(
          (key, value) => MapEntry(key, '$value'),
        );
      }
    } on FormatException {
      debugPrint('Ignoring unreadable cached app version information.');
    }
  }

  Future<List<Map<String, dynamic>>> getCachedConversations() async {
    final key = _conversationPreferenceKey;
    if (key == null) return [];
    if (_hasCachedConversations) {
      return List<Map<String, dynamic>>.of(_cachedConversations);
    }
    final preferences = await SharedPreferences.getInstance();
    await _loadCachedConversations(preferences);
    return List<Map<String, dynamic>>.of(_cachedConversations);
  }

  String? _feedPreferenceKey({
    int? authorId,
    String? postType,
    bool clipsOnly = false,
  }) {
    final userId = _cachedUserProfile?['id'];
    if (userId == null) return null;
    final scope = authorId == null ? 'all' : 'user-$authorId';
    final type = clipsOnly ? 'clips' : postType ?? 'all';
    return '$_feedPreferencePrefix$userId-$scope-$type';
  }

  Future<List<Map<String, dynamic>>> getCachedPosts({
    int? authorId,
    String? postType,
    bool clipsOnly = false,
  }) async {
    final key = _feedPreferenceKey(
      authorId: authorId,
      postType: postType,
      clipsOnly: clipsOnly,
    );
    if (key == null) return [];
    final cached = _cachedFeeds[key];
    if (cached != null) return List<Map<String, dynamic>>.of(cached);
    final saved = (await SharedPreferences.getInstance()).getString(key);
    final posts = _decodeCachedList(saved, 'feed');
    _cachedFeeds[key] = posts;
    return List<Map<String, dynamic>>.of(posts);
  }

  Future<void> _cachePosts(
    List<Map<String, dynamic>> posts, {
    int? authorId,
    String? postType,
    bool clipsOnly = false,
  }) async {
    final key = _feedPreferenceKey(
      authorId: authorId,
      postType: postType,
      clipsOnly: clipsOnly,
    );
    if (key == null) return;
    _cachedFeeds[key] = posts
        .map((post) => Map<String, dynamic>.of(post))
        .toList();
    try {
      final saved = await (await SharedPreferences.getInstance()).setString(
        key,
        jsonEncode(posts),
      );
      if (!saved) debugPrint('Could not cache feed posts.');
    } on Object catch (error) {
      debugPrint('Could not cache feed posts: $error');
    }
  }

  Future<void> _cacheConversations(
    List<Map<String, dynamic>> conversations,
  ) async {
    final key = _conversationPreferenceKey;
    if (key == null) return;
    _cachedConversations = conversations
        .map((conversation) => Map<String, dynamic>.of(conversation))
        .toList();
    _hasCachedConversations = true;
    try {
      final preferences = await SharedPreferences.getInstance();
      final saved = await preferences.setString(key, jsonEncode(conversations));
      if (!saved) debugPrint('Could not cache recent conversations.');
      _loadCachedMessages(preferences);
    } on Object catch (error) {
      debugPrint('Could not cache recent conversations: $error');
    }
  }

  int _compareConversationRecency(
    Map<String, dynamic> first,
    Map<String, dynamic> second,
  ) {
    final firstTime = DateTime.tryParse(
      '${first['updated_at'] ?? first['last_message_at'] ?? ''}',
    );
    final secondTime = DateTime.tryParse(
      '${second['updated_at'] ?? second['last_message_at'] ?? ''}',
    );
    if (firstTime == null) return secondTime == null ? 0 : 1;
    if (secondTime == null) return -1;
    return secondTime.compareTo(firstTime);
  }

  Future<Map<String, dynamic>> _postJson(
    String path,
    Map<String, String> body, {
    Map<String, String> headers = const {},
  }) async {
    final response = await _client.post(
      Uri.parse('$baseUrl$path'),
      headers: {'Content-Type': 'application/json', ...headers},
      body: jsonEncode(body),
    );
    final decoded = _decodeResponse(response);
    if (decoded is! Map<String, dynamic>) {
      throw const ApiException('The server returned an invalid response.');
    }
    return decoded;
  }

  Map<String, String> get _deviceHeaders {
    final platform = kIsWeb
        ? 'web'
        : switch (defaultTargetPlatform) {
            TargetPlatform.android => 'android',
            TargetPlatform.iOS => 'ios',
            TargetPlatform.macOS => 'macos',
            TargetPlatform.windows => 'windows',
            TargetPlatform.linux => 'linux',
            TargetPlatform.fuchsia => 'fuchsia',
          };
    return {
      'X-Device-Platform': platform,
      'X-Device-Name':
          'Deng Link on ${platform[0].toUpperCase()}'
          '${platform.substring(1)}',
    };
  }

  dynamic _decodeResponse(http.Response response) {
    dynamic decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      throw ApiException(
        'The server returned an invalid response (${response.statusCode}).',
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final detail = decoded is Map ? decoded['detail'] : null;
      final message = detail is String ? detail : null;
      throw ApiException(
        message != null &&
                message.toLowerCase().contains('invalid or expired token')
            ? 'Please sign in again to continue.'
            : message ?? 'Request failed (${response.statusCode}).',
        statusCode: response.statusCode,
      );
    }
    return decoded;
  }

  Map<String, dynamic> _asProfile(dynamic user) {
    if (user is Map<String, dynamic>) return user;
    throw const ApiException('The server did not return a user profile.');
  }

  Map<String, String> _authorizedHeaders() {
    final token = _token;
    if (token == null) {
      throw const ApiException('Sign in to access posts.');
    }
    return {'Authorization': 'Bearer $token'};
  }

  Future<List<Map<String, dynamic>>> getPosts({
    String? postType,
    int? authorId,
    int limit = 50,
  }) async {
    final queryParameters = <String, String>{'limit': '$limit'};
    if (postType != null) queryParameters['post_type'] = postType;
    if (authorId != null) queryParameters['author_id'] = '$authorId';
    final uri = Uri.parse('$baseUrl/posts')
        .replace(queryParameters: queryParameters);
    final response = await _client.get(uri, headers: _authorizedHeaders());
    final decoded = _decodeResponse(response);
    if (decoded is! Map<String, dynamic> || decoded['posts'] is! List) {
      throw const ApiException('The server returned an invalid feed.');
    }
    final posts = (decoded['posts'] as List)
        .whereType<Map<String, dynamic>>()
        .toList();
    await _cachePosts(posts, authorId: authorId, postType: postType);
    return posts;
  }

  Future<List<Map<String, dynamic>>> getUserPosts(
    int userId, {
    String? postType,
    int limit = 50,
  }) async {
    final uri = Uri.parse('$baseUrl/users/$userId/posts')
        .replace(queryParameters: {'limit': '$limit', 'post_type': ?postType});
    final posts = _listFromResponse(
      await _client.get(uri, headers: _authorizedHeaders()),
      'posts',
    );
    await _cachePosts(posts, authorId: userId, postType: postType);
    return posts;
  }

  Future<List<Map<String, dynamic>>> getClips({int limit = 50}) async {
    final uri = Uri.parse('$baseUrl/clips')
        .replace(queryParameters: {'limit': '$limit'});
    final posts = _listFromResponse(
      await _client.get(uri, headers: _authorizedHeaders()),
      'posts',
    );
    await _cachePosts(posts, clipsOnly: true);
    return posts;
  }

  Future<List<Map<String, dynamic>>> getSavedPosts() async {
    return _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/saved-posts'),
        headers: _authorizedHeaders(),
      ),
      'posts',
    );
  }

  Future<List<Map<String, dynamic>>> getCommunityEvents() async {
    return _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/community/events'),
        headers: _authorizedHeaders(),
      ),
      'events',
    );
  }

  Future<Map<String, dynamic>> createCommunityEvent({
    required String title,
    required String description,
    required String location,
    required DateTime startsAt,
  }) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/community/events'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({
          'title': title,
          'description': description,
          'location': location,
          'starts_at': startsAt.toUtc().toIso8601String(),
        }),
      ),
    );
  }

  Future<Map<String, dynamic>> rsvpCommunityEvent(
    int eventId,
    String status,
  ) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/community/events/$eventId/rsvp'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({'status': status}),
      ),
    );
  }

  Future<List<Map<String, dynamic>>> getMarketplaceListings() async {
    return _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/community/listings'),
        headers: _authorizedHeaders(),
      ),
      'listings',
    );
  }

  Future<Map<String, dynamic>> createMarketplaceListing({
    required String title,
    required String description,
    required String category,
    required double price,
    required String currency,
    required String location,
  }) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/community/listings'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({
          'title': title,
          'description': description,
          'category': category,
          'price': price,
          'currency': currency,
          'location': location,
        }),
      ),
    );
  }

  Future<List<Map<String, dynamic>>> getCommunityPolls() async {
    return _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/community/polls'),
        headers: _authorizedHeaders(),
      ),
      'polls',
    );
  }

  Future<Map<String, dynamic>> createCommunityPoll({
    required String question,
    required List<String> options,
  }) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/community/polls'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({'question': question, 'options': options}),
      ),
    );
  }

  Future<Map<String, dynamic>> voteOnCommunityPoll(
    int pollId,
    int optionId,
  ) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/community/polls/$pollId/vote'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({'option_id': optionId}),
      ),
    );
  }

  Future<Map<String, dynamic>> getSspExchangeRate() async {
    return _mapFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/community/exchange-rate'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<Map<String, dynamic>> getJubaWeather() async {
    final uri = Uri.https('api.open-meteo.com', '/v1/forecast', {
      'latitude': '4.85',
      'longitude': '31.58',
      'current': 'temperature_2m,relative_humidity_2m,wind_speed_10m',
      'timezone': 'Africa/Juba',
    });
    final response = await _client.get(uri);
    final decoded = _decodeResponse(response);
    if (decoded is! Map<String, dynamic> ||
        decoded['current'] is! Map<String, dynamic>) {
      throw const ApiException('The weather service returned invalid data.');
    }
    return decoded;
  }

  Future<Map<String, dynamic>> createPost({
    required String content,
    required String postType,
    String? headline,
    String? mood,
    List<int> taggedUserIds = const [],
    Uint8List? mediaBytes,
    Stream<List<int>>? mediaStream,
    int? mediaSize,
    String? mediaName,
    void Function(double progress)? onUploadProgress,
  }) async {
    final hasMedia = mediaBytes != null || mediaStream != null;
    final timeout = hasMedia
        ? const Duration(seconds: 180)
        : const Duration(seconds: 25);
    final request = http.MultipartRequest('POST', Uri.parse('$baseUrl/posts'))
      ..headers.addAll(_authorizedHeaders());
    request.fields['post_type'] = postType;
    request.fields['tagged_user_ids'] = jsonEncode(taggedUserIds);
    if (headline != null && headline.trim().isNotEmpty) {
      request.fields['headline'] = headline.trim();
    }
    if (content.trim().isNotEmpty) request.fields['content'] = content.trim();
    if (mood != null && mood.isNotEmpty) request.fields['mood'] = mood;
    if (mediaBytes != null) {
      final filename = mediaName;
      if (filename == null || filename.isEmpty) {
        throw const ApiException('The selected media has no filename.');
      }
      final mediaType = _mediaContentType(filename);
      if (mediaType.type == 'image') {
        final compressed = await _compressImage(mediaBytes, filename);
        request.files.add(
          http.MultipartFile.fromBytes(
            'media',
            compressed.$1,
            filename: compressed.$2,
            contentType: MediaType('image', 'jpeg'),
          ),
        );
      } else {
        request.files.add(
          http.MultipartFile.fromBytes(
            'media',
            mediaBytes,
            filename: filename,
            contentType: mediaType,
          ),
        );
      }
    } else if (mediaStream != null) {
      if (mediaName == null || mediaName.isEmpty || mediaSize == null) {
        throw const ApiException('The selected media could not be uploaded.');
      }
      request.files.add(
        http.MultipartFile(
          'media',
          mediaStream,
          mediaSize,
          filename: mediaName,
          contentType: _mediaContentType(mediaName),
        ),
      );
    }
    if (hasMedia) onUploadProgress?.call(0.05);
    final streamedResponse = await _sendMultipart(
      request,
      onProgress: hasMedia && onUploadProgress != null
          ? (progress) =>
                onUploadProgress(0.05 + progress.clamp(0, 1).toDouble() * 0.87)
          : null,
      timeout: timeout,
    );
    final response = await http.Response.fromStream(streamedResponse)
        .timeout(timeout);
    final decoded = _decodeResponse(response);
    if (decoded is! Map<String, dynamic>) {
      throw const ApiException('The server returned an invalid post.');
    }
    if (hasMedia) onUploadProgress?.call(1);
    return decoded;
  }

  Future<Map<String, dynamic>> updatePost({
    required int postId,
    String? content,
    String? headline,
    String? mood,
    List<int>? taggedUserIds,
    Uint8List? mediaBytes,
    Stream<List<int>>? mediaStream,
    int? mediaSize,
    String? mediaName,
    bool removeMedia = false,
    void Function(double progress)? onUploadProgress,
  }) async {
    final timeout = mediaBytes != null || mediaStream != null
        ? const Duration(seconds: 180)
        : const Duration(seconds: 25);
    final request = http.MultipartRequest(
      'PUT',
      Uri.parse('$baseUrl/posts/$postId'),
    )..headers.addAll(_authorizedHeaders());
    if (content != null) request.fields['content'] = content;
    if (headline != null) request.fields['headline'] = headline;
    if (mood != null) request.fields['mood'] = mood;
    if (taggedUserIds != null) {
      request.fields['tagged_user_ids'] = jsonEncode(taggedUserIds);
    }
    if (removeMedia) request.fields['remove_media'] = 'true';
    if (mediaBytes != null) {
      if (mediaName == null || mediaName.isEmpty) {
        throw const ApiException('The selected media has no filename.');
      }
      request.files.add(
        http.MultipartFile.fromBytes(
          'media',
          mediaBytes,
          filename: mediaName,
          contentType: _mediaContentType(mediaName),
        ),
      );
    } else if (mediaStream != null) {
      if (mediaName == null || mediaName.isEmpty || mediaSize == null) {
        throw const ApiException('The selected media could not be uploaded.');
      }
      request.files.add(
        http.MultipartFile(
          'media',
          mediaStream,
          mediaSize,
          filename: mediaName,
          contentType: _mediaContentType(mediaName),
        ),
      );
    }
    final response = await http.Response.fromStream(
      await _sendMultipart(
        request,
        onProgress: onUploadProgress,
        timeout: timeout,
      ),
    ).timeout(timeout);
    return _mapFromResponse(response);
  }

  Future<void> deletePost(int postId) async {
    _mapFromResponse(
      await _client.delete(
        Uri.parse('$baseUrl/posts/$postId'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<Map<String, dynamic>> setPostAudience(
    int postId,
    String audience,
  ) async {
    final response = await _client.put(
      Uri.parse('$baseUrl/posts/$postId/audience'),
      headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
      body: jsonEncode({'audience': audience}),
    );
    return _mapFromResponse(response);
  }

  Future<Map<String, dynamic>> setPostPinned(int postId, bool pinned) async {
    final response = await _client.put(
      Uri.parse('$baseUrl/posts/$postId/pin'),
      headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
      body: jsonEncode({'pinned': pinned}),
    );
    return _mapFromResponse(response);
  }

  Future<Map<String, dynamic>> recordPostShare(int postId) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/posts/$postId/share'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  MediaType _mediaContentType(String filename) {
    final extension = filename.split('.').last.toLowerCase();
    return switch (extension) {
      'jpg' || 'jpeg' => MediaType('image', 'jpeg'),
      'png' => MediaType('image', 'png'),
      'gif' => MediaType('image', 'gif'),
      'webp' => MediaType('image', 'webp'),
      'mp4' => MediaType('video', 'mp4'),
      'm4v' => MediaType('video', 'x-m4v'),
      'mov' => MediaType('video', 'quicktime'),
      'webm' => MediaType('video', 'webm'),
      _ => throw const ApiException('Choose a supported photo or video.'),
    };
  }

  Future<Map<String, dynamic>> toggleLike(int postId) async {
    final response = await _client.post(
      Uri.parse('$baseUrl/posts/$postId/like'),
      headers: _authorizedHeaders(),
    );
    final decoded = _decodeResponse(response);
    if (decoded is Map<String, dynamic>) return decoded;
    throw const ApiException('The server returned an invalid like response.');
  }

  Future<Map<String, dynamic>> setPostReaction(
    int postId,
    String reaction,
  ) async {
    final response = await _client.post(
      Uri.parse('$baseUrl/posts/$postId/reaction'),
      headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
      body: jsonEncode({'reaction': reaction}),
    );
    return _mapFromResponse(response);
  }

  Future<Map<String, dynamic>> toggleSavedPost(int postId) async {
    final response = await _client.post(
      Uri.parse('$baseUrl/posts/$postId/save'),
      headers: _authorizedHeaders(),
    );
    return _mapFromResponse(response);
  }

  Future<List<Map<String, dynamic>>> getComments(int postId) async {
    final response = await _client.get(
      Uri.parse('$baseUrl/posts/$postId/comments'),
      headers: _authorizedHeaders(),
    );
    final decoded = _decodeResponse(response);
    if (decoded is! Map<String, dynamic> || decoded['comments'] is! List) {
      throw const ApiException('The server returned invalid comments.');
    }
    return (decoded['comments'] as List)
        .whereType<Map<String, dynamic>>()
        .toList();
  }

  Future<Map<String, dynamic>> addComment(
    int postId,
    String content, {
    int? parentCommentId,
  }) async {
    final payload = <String, dynamic>{'content': content};
    if (parentCommentId != null) {
      payload['parent_comment_id'] = parentCommentId;
    }
    final response = await _client.post(
      Uri.parse('$baseUrl/posts/$postId/comments'),
      headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
      body: jsonEncode(payload),
    );
    final decoded = _decodeResponse(response);
    if (decoded is Map<String, dynamic>) return decoded;
    throw const ApiException(
      'The server returned an invalid comment response.',
    );
  }

  Future<Map<String, dynamic>> addCommentWithMedia(
    int postId,
    String content, {
    required Uint8List mediaBytes,
    required String mediaName,
    int? parentCommentId,
  }) async {
    final request = http.MultipartRequest(
      'POST',
      Uri.parse('$baseUrl/posts/$postId/comments/media'),
    )..headers.addAll(_authorizedHeaders());
    request.fields['content'] = content;
    if (parentCommentId != null) {
      request.fields['parent_comment_id'] = '$parentCommentId';
    }
    request.files.add(
      http.MultipartFile.fromBytes(
        'media',
        mediaBytes,
        filename: mediaName,
        contentType: _mediaContentType(mediaName),
      ),
    );
    return _mapFromResponse(
      await http.Response.fromStream(await _client.send(request)),
    );
  }

  Future<Map<String, dynamic>> setCommentReaction(
    int commentId,
    String reaction,
  ) async {
    if (!const {'cheer', 'love', 'support'}.contains(reaction)) {
      throw const ApiException('Choose a valid comment reaction.');
    }
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/comments/$commentId/reaction'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({'reaction': reaction}),
      ),
    );
  }

  Future<Map<String, dynamic>> updateComment(
    int commentId,
    String content,
  ) async {
    final response = await _client.put(
      Uri.parse('$baseUrl/comments/$commentId'),
      headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
      body: jsonEncode({'content': content}),
    );
    return _mapFromResponse(response);
  }

  Future<Map<String, dynamic>> deleteComment(int commentId) async {
    return _mapFromResponse(
      await _client.delete(
        Uri.parse('$baseUrl/comments/$commentId'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<List<Map<String, dynamic>>> getActiveLiveBroadcasts() async {
    return _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/live/active'),
        headers: _authorizedHeaders(),
      ),
      'broadcasts',
    );
  }

  Future<Map<String, dynamic>> startLiveBroadcast({
    String title = 'Deng Link Live',
  }) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/live/start'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({'title': title}),
      ),
    );
  }

  Future<void> heartbeatLiveBroadcast(int broadcastId) async {
    _decodeResponse(
      await _client.post(
        Uri.parse('$baseUrl/live/$broadcastId/heartbeat'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<void> deleteLiveBroadcast(int broadcastId) async {
    _decodeResponse(
      await _client.delete(
        Uri.parse('$baseUrl/live/$broadcastId'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<List<Map<String, dynamic>>> getLiveComments(int broadcastId) async {
    return _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/live/$broadcastId/comments'),
        headers: _authorizedHeaders(),
      ),
      'comments',
    );
  }

  Future<Map<String, dynamic>> addLiveComment(
    int broadcastId,
    String content,
  ) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/live/$broadcastId/comments'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({'content': content}),
      ),
    );
  }

  Future<Map<String, dynamic>> endLiveBroadcast({
    required int broadcastId,
    required String content,
    Uint8List? replayBytes,
    String? replayName,
  }) async {
    final request = http.MultipartRequest(
      'POST',
      Uri.parse('$baseUrl/live/$broadcastId/end'),
    )..headers.addAll(_authorizedHeaders());
    if (content.trim().isNotEmpty) request.fields['content'] = content.trim();
    if (replayBytes != null) {
      if (replayName == null || replayName.isEmpty) {
        throw const ApiException('The live replay has no filename.');
      }
      request.files.add(
        http.MultipartFile.fromBytes(
          'replay',
          replayBytes,
          filename: replayName,
          contentType: _mediaContentType(replayName),
        ),
      );
    }
    final streamedResponse = await _client.send(request);
    return _mapFromResponse(await http.Response.fromStream(streamedResponse));
  }

  Future<Map<String, dynamic>> endAdminLiveBroadcast(int broadcastId) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/admin/live/$broadcastId/end'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<List<Map<String, dynamic>>> getUsers({String search = ''}) async {
    final uri = Uri.parse('$baseUrl/users').replace(
      queryParameters: search.trim().isEmpty ? null : {'search': search.trim()},
    );
    return _listFromResponse(
      await _client.get(uri, headers: _authorizedHeaders()),
      'users',
    );
  }

  Future<List<Map<String, dynamic>>> getConnectionSuggestions() async {
    final suggestions = _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/connections/suggestions'),
        headers: _authorizedHeaders(),
      ),
      'users',
    );
    _cachedConnectionSuggestions = suggestions
        .map(Map<String, dynamic>.of)
        .toList();
    await _cacheAccountList(
      _connectionSuggestionsPreferencePrefix,
      'connection suggestions',
      suggestions,
    );
    return suggestions;
  }

  Future<List<Map<String, dynamic>>> getFriends() async {
    final friends = _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/friends'),
        headers: _authorizedHeaders(),
      ),
      'friends',
    );
    _cachedFriends = friends.map(Map<String, dynamic>.of).toList();
    await _cacheAccountList(_friendsPreferencePrefix, 'connections', friends);
    return friends;
  }

  Future<void> pingHealth() async {
    final response = await _client
        .get(Uri.parse('$baseUrl/health'))
        .timeout(const Duration(seconds: 25));
    _decodeResponse(response);
  }

  Future<int> revokeOtherSessions() async {
    final result = _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/me/sessions/logout-others'),
        headers: _authorizedHeaders(),
      ),
    );
    final count = result['revoked_count'];
    if (count is! int) {
      throw const ApiException('The server returned an invalid session count.');
    }
    return count;
  }

  Future<List<Map<String, dynamic>>> getActiveUsers() async {
    final users = _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/active-users'),
        headers: _authorizedHeaders(),
      ),
      'users',
    );
    _cachedActiveUsers = users.map(Map<String, dynamic>.of).toList();
    await _cacheAccountList(
      _activeUsersPreferencePrefix,
      'active users',
      users,
    );
    return users;
  }

  Future<List<Map<String, dynamic>>> getConversations() async {
    final responseConversations = _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/conversations'),
        headers: _authorizedHeaders(),
      ),
      'conversations',
    );
    final conversations = responseConversations.map((conversation) {
      final peerId = conversation['peer_id'] ?? conversation['id'];
      final peerName =
          conversation['peer_name'] ??
          conversation['full_name'] ??
          'Deng Link member';
      final peerAvatar =
          conversation['peer_avatar'] ?? conversation['profile_photo'];
      final lastMessage =
          conversation['last_message'] ??
          conversation['last_message_preview'] ??
          'Start a conversation';
      final updatedAt =
          conversation['updated_at'] ?? conversation['last_message_at'];
      return {
        ...conversation,
        'peer_id': peerId,
        'peer_name': peerName,
        'peer_avatar': peerAvatar,
        'last_message': lastMessage,
        'updated_at': updatedAt,
        'unread_count': conversation['unread_count'] ?? 0,
        'id': peerId,
        'full_name': peerName,
        'profile_photo': peerAvatar,
        'last_message_preview': lastMessage,
        'last_message_at': updatedAt,
      };
    }).toList();
    conversations.sort(_compareConversationRecency);
    await _cacheConversations(conversations);
    return conversations;
  }

  Future<void> prefetchConversations() {
    if (!isAuthenticated) return Future<void>.value();
    final pending = _conversationPrefetchRequest;
    if (pending != null) return pending;

    late final Future<void> request;
    request = getConversations()
        .then<void>((_) {})
        .catchError((Object error) {
          debugPrint('Background conversation prefetch failed: $error');
        })
        .whenComplete(() {
          if (identical(_conversationPrefetchRequest, request)) {
            _conversationPrefetchRequest = null;
          }
        });
    _conversationPrefetchRequest = request;
    return request;
  }

  Future<List<Map<String, dynamic>>> getFriendRequests() async {
    final requests = _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/connections/requests'),
        headers: _authorizedHeaders(),
      ),
      'requests',
    );
    _cachedFriendRequests = requests.map(Map<String, dynamic>.of).toList();
    await _cacheAccountList(
      _friendRequestsPreferencePrefix,
      'friend requests',
      requests,
    );
    return requests;
  }

  Future<Map<String, dynamic>> sendFriendRequest(int userId) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/connections/request/$userId'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<Map<String, dynamic>> acceptFriendRequest(int requestId) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/connections/accept/$requestId'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<Map<String, dynamic>> declineFriendRequest(int requestId) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/connections/decline/$requestId'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<Map<String, dynamic>> removeFriend(int friendId) async {
    return _mapFromResponse(
      await _client.delete(
        Uri.parse('$baseUrl/friends/$friendId'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<Map<String, dynamic>> unfollowUser(int userId) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/users/$userId/unfollow'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<Map<String, dynamic>> blockUser(int userId) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/users/$userId/block'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<Map<String, dynamic>> unblockUser(int userId) async {
    return _mapFromResponse(
      await _client.delete(
        Uri.parse('$baseUrl/users/$userId/block'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<List<Map<String, dynamic>>> getBlockedUsers() async {
    return _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/users/blocked'),
        headers: _authorizedHeaders(),
      ),
      'users',
    );
  }

  Future<List<Map<String, dynamic>>> getMessages(int otherUserId) async {
    final messages = _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/messages/$otherUserId'),
        headers: _authorizedHeaders(),
      ),
      'messages',
    );
    await cacheMessagesFor(otherUserId, messages);
    return messages;
  }

  Future<Map<String, dynamic>> reportContent({
    required String contentType,
    required String contentId,
    required String reason,
    String? details,
  }) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/reports'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({
          'content_type': contentType,
          'content_id': contentId,
          'reason': reason,
          'details': ?details,
        }),
      ),
    );
  }

  Future<int> getUnreadMessageCount() async {
    final response = await _client.get(
      Uri.parse('$baseUrl/messages/unread-count'),
      headers: _authorizedHeaders(),
    );
    final decoded = _decodeResponse(response);
    if (decoded is! Map<String, dynamic> || decoded['unread_count'] is! int) {
      throw const ApiException('The server returned an invalid unread count.');
    }
    return decoded['unread_count'] as int;
  }

  Future<Map<String, dynamic>> getNotifications() async {
    final result = _mapFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/notifications'),
        headers: _authorizedHeaders(),
      ),
    );
    _cachedNotifications = Map<String, dynamic>.of(result);
    final userId = _cachedUserProfile?['id'];
    if (userId != null) {
      try {
        final saved = await (await SharedPreferences.getInstance()).setString(
          '$_notificationsPreferencePrefix$userId',
          jsonEncode(result),
        );
        if (!saved) debugPrint('Could not cache notifications.');
      } on Object catch (error) {
        debugPrint('Could not cache notifications: $error');
      }
    }
    return result;
  }

  Future<void> markNotificationsRead() async {
    final response = await _client.post(
      Uri.parse('$baseUrl/notifications/read'),
      headers: _authorizedHeaders(),
    );
    _decodeResponse(response);
  }

  Future<void> markMessagesRead(int otherUserId) async {
    final response = await _client.post(
      Uri.parse('$baseUrl/messages/$otherUserId/read'),
      headers: _authorizedHeaders(),
    );
    _decodeResponse(response);
  }

  Future<int?> getConversationTimer(int otherUserId) async {
    final response = await _client.get(
      Uri.parse('$baseUrl/messages/$otherUserId/timer'),
      headers: _authorizedHeaders(),
    );
    final decoded = _decodeResponse(response);
    if (decoded is! Map<String, dynamic>) {
      throw const ApiException('The server returned invalid chat settings.');
    }
    final duration = decoded['duration_seconds'];
    if (duration == null) return null;
    if (duration is! int) {
      throw const ApiException('The server returned invalid chat settings.');
    }
    return duration;
  }

  Future<int?> updateConversationTimer(
    int otherUserId,
    int? durationSeconds,
  ) async {
    final response = await _client.put(
      Uri.parse('$baseUrl/messages/$otherUserId/timer'),
      headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
      body: jsonEncode({'duration_seconds': durationSeconds}),
    );
    final decoded = _decodeResponse(response);
    if (decoded is! Map<String, dynamic>) {
      throw const ApiException('The server returned invalid chat settings.');
    }
    final duration = decoded['duration_seconds'];
    if (duration == null) return null;
    if (duration is! int) {
      throw const ApiException('The server returned invalid chat settings.');
    }
    return duration;
  }

  Future<Map<String, dynamic>> getChatSettings(int otherUserId) async {
    final response = await _client.get(
      Uri.parse('$baseUrl/messages/$otherUserId/settings'),
      headers: _authorizedHeaders(),
    );
    final result = _mapFromResponse(response);
    if (result['settings'] is! Map<String, dynamic> ||
        result['has_chat_lock'] is! bool) {
      throw const ApiException('The server returned invalid chat settings.');
    }
    await _cacheChatSettings(otherUserId, result);
    return result;
  }

  Future<Map<String, dynamic>> updateChatSettings(
    int otherUserId,
    Map<String, dynamic> settings,
  ) async {
    final response = await _client.put(
      Uri.parse('$baseUrl/messages/$otherUserId/settings'),
      headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
      body: jsonEncode(settings),
    );
    final result = _mapFromResponse(response);
    if (result['settings'] is! Map<String, dynamic>) {
      throw const ApiException('The server returned invalid chat settings.');
    }
    final updatedSettings = result['settings'] as Map<String, dynamic>;
    final cached = _cachedChatSettings[otherUserId];
    if (cached != null) {
      await _cacheChatSettings(otherUserId, {
        ...cached,
        'settings': updatedSettings,
      });
    }
    return updatedSettings;
  }

  Future<void> setChatLock(int otherUserId, String passcode) async {
    final response = await _client.put(
      Uri.parse('$baseUrl/messages/$otherUserId/lock'),
      headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
      body: jsonEncode({'passcode': passcode}),
    );
    _decodeResponse(response);
    final cached = _cachedChatSettings[otherUserId];
    if (cached != null) {
      await _cacheChatSettings(otherUserId, {...cached, 'has_chat_lock': true});
    }
  }

  Future<void> verifyChatLock(int otherUserId, String passcode) async {
    final response = await _client.post(
      Uri.parse('$baseUrl/messages/$otherUserId/unlock'),
      headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
      body: jsonEncode({'passcode': passcode}),
    );
    _decodeResponse(response);
  }

  Future<void> removeChatLock(int otherUserId) async {
    final response = await _client.delete(
      Uri.parse('$baseUrl/messages/$otherUserId/lock'),
      headers: _authorizedHeaders(),
    );
    _decodeResponse(response);
    final cached = _cachedChatSettings[otherUserId];
    if (cached != null) {
      await _cacheChatSettings(otherUserId, {
        ...cached,
        'has_chat_lock': false,
      });
    }
  }

  Future<void> deleteConversation(int otherUserId) async {
    final response = await _client.delete(
      Uri.parse('$baseUrl/messages/$otherUserId/conversation'),
      headers: _authorizedHeaders(),
    );
    _decodeResponse(response);
  }

  Future<Map<String, dynamic>> deleteMessage(
    int messageId, {
    String action = 'unsend',
  }) async {
    if (!const {'unsend', 'delete_for_me'}.contains(action)) {
      throw const ApiException('Choose a valid message deletion option.');
    }
    return _mapFromResponse(
      await _client.delete(
        Uri.parse('$baseUrl/messages/$messageId')
            .replace(queryParameters: {'action': action}),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<Uint8List> downloadMediaBytes(String mediaUrl) async {
    final parsed = Uri.parse(mediaUrl);
    final uri = parsed.hasScheme
        ? parsed
        : Uri.parse(baseUrl).resolve(mediaUrl);
    final response = await _client.get(uri);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ApiException(
        'Could not download the chat photo (HTTP ${response.statusCode}).',
        statusCode: response.statusCode,
      );
    }
    if (response.bodyBytes.isEmpty) {
      throw const ApiException('The chat photo is empty.');
    }
    return response.bodyBytes;
  }

  Future<List<Map<String, dynamic>>> getAdminVerificationRequests() async {
    return _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/admin/verification-requests?status=pending'),
        headers: _authorizedHeaders(),
      ),
      'requests',
    );
  }

  Future<List<Map<String, dynamic>>> getAdminContentReports() async {
    return _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/admin/content-reports'),
        headers: _authorizedHeaders(),
      ),
      'reports',
    );
  }

  Future<Map<String, dynamic>> updateAdminContentReport(
    int reportId,
    String status,
  ) async {
    if (!const {'reviewing', 'resolved'}.contains(status)) {
      throw const ApiException('Choose a valid report status.');
    }
    return _mapFromResponse(
      await _client.put(
        Uri.parse('$baseUrl/admin/content-reports/$reportId'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({'status': status}),
      ),
    );
  }

  Future<List<Map<String, dynamic>>> getAdminUsers({String search = ''}) async {
    final uri = Uri.parse('$baseUrl/admin/users').replace(
      queryParameters: search.trim().isEmpty ? null : {'search': search.trim()},
    );
    return _listFromResponse(
      await _client.get(uri, headers: _authorizedHeaders()),
      'users',
    );
  }

  Future<Map<String, dynamic>> updateAdminUserStatus(
    int userId, {
    bool? isVerified,
    bool? isSuspended,
    bool? isAdmin,
    String? role,
  }) async {
    if (isVerified == null &&
        isSuspended == null &&
        isAdmin == null &&
        role == null) {
      throw const ApiException('Choose an account status to update.');
    }
    final status = <String, dynamic>{};
    if (isVerified != null) status['is_verified'] = isVerified;
    if (isSuspended != null) status['is_suspended'] = isSuspended;
    if (isAdmin != null) status['is_admin'] = isAdmin;
    if (role != null) status['role'] = role;
    return _mapFromResponse(
      await _client.put(
        Uri.parse('$baseUrl/admin/users/$userId/status'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode(status),
      ),
    );
  }

  Future<Map<String, dynamic>> decideVerificationRequest(
    int requestId,
    String decision,
  ) async {
    if (!const {'approved', 'declined'}.contains(decision)) {
      throw const ApiException('Choose an approved or declined decision.');
    }
    return _mapFromResponse(
      await _client.put(
        Uri.parse('$baseUrl/admin/verification-requests/$requestId'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({'status': decision}),
      ),
    );
  }

  Future<List<Map<String, dynamic>>> getAdminAuditMessages() async {
    return _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/admin/audit-messages?limit=500'),
        headers: _authorizedHeaders(),
      ),
      'messages',
    );
  }

  Future<List<Map<String, dynamic>>> getCallIceServers() async {
    final response = await _client.get(
      Uri.parse('$baseUrl/calls/ice-servers'),
      headers: _authorizedHeaders(),
    );
    final decoded = _decodeResponse(response);
    if (decoded is! Map<String, dynamic> || decoded['ice_servers'] is! List) {
      throw const ApiException('The server returned invalid call settings.');
    }
    return (decoded['ice_servers'] as List)
        .whereType<Map<String, dynamic>>()
        .toList();
  }

  Future<Map<String, dynamic>> sendMessage(int toUserId, String content) async {
    final response = await _client.post(
      Uri.parse('$baseUrl/messages'),
      headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
      body: jsonEncode({'to_user_id': toUserId, 'content': content}),
    );
    return _mapFromResponse(response);
  }

  Future<Map<String, dynamic>> sendVoiceMessage(
    int toUserId,
    Uint8List audioBytes,
  ) async {
    final request =
        http.MultipartRequest('POST', Uri.parse('$baseUrl/messages/voice'))
          ..headers.addAll(_authorizedHeaders())
          ..fields['to_user_id'] = '$toUserId'
          ..files.add(
            http.MultipartFile.fromBytes(
              'audio',
              audioBytes,
              filename: 'voice_note.wav',
              contentType: MediaType('audio', 'wav'),
            ),
          );
    final streamedResponse = await _client
        .send(request)
        .timeout(const Duration(seconds: 180));
    final message = _mapFromResponse(
      await http.Response.fromStream(streamedResponse)
          .timeout(const Duration(seconds: 180)),
    );
    final durationSeconds = ((audioBytes.lengthInBytes - 44) / (44100 * 2))
        .round()
        .clamp(0, 3600);
    return {...message, 'duration_seconds': durationSeconds};
  }

  Future<Map<String, dynamic>> sendMediaMessage(
    int toUserId, {
    required String fileName,
    required int fileSize,
    Uint8List? bytes,
    Stream<List<int>>? mediaStream,
    String? content,
    void Function(double progress)? onUploadProgress,
  }) async {
    if ((bytes == null) == (mediaStream == null) || fileSize <= 0) {
      throw const ApiException(
        'The selected attachment could not be uploaded.',
      );
    }
    final request =
        http.MultipartRequest('POST', Uri.parse('$baseUrl/messages/media'))
          ..headers.addAll(_authorizedHeaders())
          ..fields['to_user_id'] = '$toUserId';
    if (content != null && content.trim().isNotEmpty) {
      request.fields['content'] = content.trim();
    }
    final mediaType = _attachmentContentType(fileName);
    request.files.add(
      bytes != null
          ? http.MultipartFile.fromBytes(
              'media',
              bytes,
              filename: fileName,
              contentType: mediaType,
            )
          : http.MultipartFile(
              'media',
              mediaStream!,
              fileSize,
              filename: fileName,
              contentType: mediaType,
            ),
    );
    final streamedResponse = await _sendMultipart(
      request,
      onProgress: onUploadProgress,
      timeout: const Duration(seconds: 180),
    );
    return _mapFromResponse(
      await http.Response.fromStream(streamedResponse)
          .timeout(const Duration(seconds: 180)),
    );
  }

  Future<http.StreamedResponse> _sendMultipart(
    http.MultipartRequest request, {
    void Function(double progress)? onProgress,
    Duration timeout = const Duration(seconds: 25),
  }) async {
    if (onProgress == null) return _client.send(request).timeout(timeout);

    final body = request.finalize();
    final totalBytes = request.contentLength;
    final progressRequest = http.StreamedRequest(request.method, request.url)
      ..headers.addAll(request.headers)
      ..contentLength = totalBytes;
    var sentBytes = 0;
    final transfer = body
        .transform(
          StreamTransformer<List<int>, List<int>>.fromHandlers(
            handleData: (chunk, sink) {
              sentBytes += chunk.length;
              onProgress(
                totalBytes == 0
                    ? 1
                    : (sentBytes / totalBytes).clamp(0, 1).toDouble(),
              );
              sink.add(chunk);
            },
          ),
        )
        .pipe(progressRequest.sink);
    final response = await _client.send(progressRequest).timeout(timeout);
    await transfer.timeout(timeout);
    return response;
  }

  MediaType _attachmentContentType(String fileName) {
    final extension = fileName.split('.').last.toLowerCase();
    switch (extension) {
      case 'jpg':
      case 'jpeg':
        return MediaType('image', 'jpeg');
      case 'png':
        return MediaType('image', 'png');
      case 'webp':
        return MediaType('image', 'webp');
      case 'gif':
        return MediaType('image', 'gif');
      case 'mp4':
      case 'm4v':
        return MediaType('video', 'mp4');
      case 'mov':
        return MediaType('video', 'quicktime');
      case 'webm':
        return MediaType('video', 'webm');
      case 'aac':
        return MediaType('audio', 'aac');
      case 'm4a':
        return MediaType('audio', 'mp4');
      case 'mp3':
        return MediaType('audio', 'mpeg');
      case 'ogg':
        return MediaType('audio', 'ogg');
      case 'opus':
        return MediaType('audio', 'opus');
      case 'wav':
        return MediaType('audio', 'wav');
      case 'pdf':
        return MediaType('application', 'pdf');
      case 'txt':
        return MediaType('text', 'plain');
      case 'csv':
        return MediaType('text', 'csv');
      case 'zip':
        return MediaType('application', 'zip');
      case 'doc':
        return MediaType('application', 'msword');
      case 'docx':
        return MediaType(
          'application',
          'vnd.openxmlformats-officedocument.wordprocessingml.document',
        );
      case 'xls':
        return MediaType('application', 'vnd.ms-excel');
      case 'xlsx':
        return MediaType(
          'application',
          'vnd.openxmlformats-officedocument.spreadsheetml.sheet',
        );
      default:
        return MediaType('application', 'octet-stream');
    }
  }

  Future<Map<String, dynamic>> startCall(
    int toUserId, {
    required bool video,
  }) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/calls/start'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({
          'to_user_id': toUserId,
          'call_type': video ? 'video' : 'audio',
        }),
      ),
    );
  }

  Future<Map<String, dynamic>> getCallStatus(String callId) async {
    return _mapFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/calls/$callId'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<Map<String, dynamic>> acceptCall(String callId) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/calls/$callId/accept'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<Map<String, dynamic>> respondToCall(
    String callId, {
    required String action,
    String? sdp,
  }) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/calls/$callId/respond'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({
          'action': action,
          ...?(sdp == null ? null : {'sdp': sdp}),
        }),
      ),
    );
  }

  Future<List<Map<String, dynamic>>> getIncomingCalls() async {
    return _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/calls/incoming'),
        headers: _authorizedHeaders(),
      ).timeout(const Duration(seconds: 15)),
      'calls',
    );
  }

  Future<Map<String, dynamic>> sendCallSignal(
    String callId, {
    required int toUserId,
    required String action,
    required String callType,
    String? sdp,
    String? candidate,
    String? sdpMid,
    int? sdpMlineIndex,
  }) async {
    if (action == 'answer') {
      if (sdp == null || sdp.isEmpty) {
        throw const ApiException('The call answer is missing media data.');
      }
      return answerCall(callId, sdp);
    }
    if (const {'reject', 'busy', 'hangup'}.contains(action)) {
      return endCall(callId, action: action);
    }
    if (action != 'offer' && action != 'ice_candidate') {
      throw const ApiException('Unsupported call signaling action.');
    }
    final body = <String, dynamic>{
      'action': action,
      'to_user_id': toUserId,
      'call_type': callType,
      ...?(sdp == null ? null : {'sdp': sdp}),
      ...?(candidate == null ? null : {'candidate': candidate}),
      ...?(sdpMid == null ? null : {'sdp_mid': sdpMid}),
      ...?(sdpMlineIndex == null ? null : {'sdp_mline_index': sdpMlineIndex}),
    };
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/calls/$callId/signal'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode(body),
      ),
    );
  }

  Future<Map<String, dynamic>> answerCall(String callId, String sdp) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/calls/$callId/answer'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({'sdp': sdp}),
      ),
    );
  }

  Future<Map<String, dynamic>> endCall(
    String callId, {
    String action = 'hangup',
  }) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/calls/$callId/end'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({'action': action}),
      ),
    );
  }

  Future<List<Map<String, dynamic>>> getCallSignals(
    String callId, {
    int afterId = 0,
  }) async {
    final uri = Uri.parse('$baseUrl/calls/$callId/signals')
        .replace(queryParameters: {'after_id': '$afterId'});
    return _listFromResponse(
      await _client.get(uri, headers: _authorizedHeaders()),
      'signals',
    );
  }

  Future<Map<String, dynamic>> updateMe({
    String? fullName,
    String? phoneOrEmail,
    String? phone,
    String? email,
    String? residence,
    String? education,
    String? workplace,
    String? dob,
    String? bio,
    String? currentPassword,
    String? password,
    String? postVisibility,
    bool? showOnline,
    bool? darkMode,
    String? phonePrivacy,
    String? emailPrivacy,
  }) async {
    final request = http.MultipartRequest('PUT', Uri.parse('$baseUrl/me'))
      ..headers.addAll(_authorizedHeaders());
    final fields = <String, String?>{
      'full_name': fullName,
      'phone_or_email': phoneOrEmail,
      'phone': phone,
      'email': email,
      'residence': residence,
      'education': education,
      'workplace': workplace,
      'dob': dob,
      'bio': bio,
      'current_password': currentPassword,
      'password': password,
      'post_visibility': postVisibility,
      'show_online': showOnline?.toString(),
      'dark_mode': darkMode?.toString(),
      'phone_privacy': phonePrivacy,
      'email_privacy': emailPrivacy,
    };
    request.fields.addAll({
      for (final entry in fields.entries)
        if (entry.value != null) entry.key: entry.value!,
    });
    final streamedResponse = await _client.send(request);
    final profile = _mapFromResponse(
      await http.Response.fromStream(streamedResponse),
    );
    await _storeCachedUserProfile(profile);
    return profile;
  }

  Future<Map<String, dynamic>> getUserSettings() async {
    final response = await _client.get(
      Uri.parse('$baseUrl/me/settings'),
      headers: _authorizedHeaders(),
    );
    return _mapFromResponse(response);
  }

  Future<Map<String, dynamic>> updateUserSettings(
    Map<String, dynamic> settings,
  ) async {
    final response = await _client.put(
      Uri.parse('$baseUrl/me/settings'),
      headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
      body: jsonEncode({'settings': settings}),
    );
    final result = _mapFromResponse(response);
    final saved = result['settings'];
    if (saved is! Map<String, dynamic>) {
      throw const ApiException('The server returned invalid settings.');
    }
    return saved;
  }

  Future<Map<String, dynamic>> requestVerification(String reason) async {
    final response = await _client.post(
      Uri.parse('$baseUrl/me/verification'),
      headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
      body: jsonEncode({'reason': reason}),
    );
    return _mapFromResponse(response);
  }

  Future<Map<String, dynamic>> getVerificationSubscription() async {
    return _mapFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/verification/subscription'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<Map<String, dynamic>> submitVerificationPayment({
    required String provider,
    required String currency,
    required String reference,
    Uint8List? proofBytes,
    String? proofName,
  }) async {
    final request =
        http.MultipartRequest(
            'POST',
            Uri.parse('$baseUrl/me/verification/payments'),
          )
          ..headers.addAll(_authorizedHeaders())
          ..fields['provider'] = provider
          ..fields['currency'] = currency
          ..fields['reference'] = reference;
    if (proofBytes != null) {
      if (proofName == null || proofName.isEmpty) {
        throw const ApiException('The payment proof has no filename.');
      }
      request.files.add(
        http.MultipartFile.fromBytes(
          'proof',
          proofBytes,
          filename: proofName,
          contentType: _mediaContentType(proofName),
        ),
      );
    }
    return _mapFromResponse(
      await http.Response.fromStream(await _client.send(request)),
    );
  }

  Future<List<Map<String, dynamic>>> getMyVerificationPayments() async {
    return _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/me/verification/payments'),
        headers: _authorizedHeaders(),
      ),
      'payments',
    );
  }

  Future<Map<String, dynamic>> updateVerificationSubscription({
    required double usdPrice,
    required double sspPrice,
    required int founderSharePercent,
    required int minimumConnections,
    required Map<String, String> checkoutLinks,
    required Map<String, String> paymentInstructions,
  }) async {
    return _mapFromResponse(
      await _client.put(
        Uri.parse('$baseUrl/admin/verification-subscription'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({
          'usd_price': usdPrice,
          'ssp_price': sspPrice,
          'founder_share_percent': founderSharePercent,
          'minimum_connections': minimumConnections,
          'checkout_links': checkoutLinks,
          'payment_instructions': paymentInstructions,
        }),
      ),
    );
  }

  Future<Map<String, dynamic>> sendVerificationPaymentDetails({
    required int requestId,
    required String provider,
  }) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse(
          '$baseUrl/admin/verification-requests/$requestId/payment-instructions',
        ),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({'provider': provider}),
      ),
    );
  }

  Future<List<Map<String, dynamic>>> getAdminVerificationPayments() async {
    return _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/admin/verification-payments?status=pending'),
        headers: _authorizedHeaders(),
      ),
      'payments',
    );
  }

  Future<Map<String, dynamic>> decideVerificationPayment(
    int paymentId,
    String decision,
  ) async {
    if (!const {'approved', 'declined'}.contains(decision)) {
      throw const ApiException('Choose an approved or declined decision.');
    }
    return _mapFromResponse(
      await _client.put(
        Uri.parse('$baseUrl/admin/verification-payments/$paymentId'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({'status': decision}),
      ),
    );
  }

  Future<List<Map<String, dynamic>>> getSessions() async {
    return _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/me/sessions'),
        headers: _authorizedHeaders(),
      ),
      'sessions',
    );
  }

  Future<void> revokeSession(String sessionId) async {
    final response = await _client.delete(
      Uri.parse('$baseUrl/me/sessions/${Uri.encodeComponent(sessionId)}'),
      headers: _authorizedHeaders(),
    );
    _decodeResponse(response);
  }

  Future<Map<String, dynamic>> submitContentReport({
    required String contentType,
    required String contentId,
    required String reason,
    String? details,
  }) async {
    final response = await _client.post(
      Uri.parse('$baseUrl/reports'),
      headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
      body: jsonEncode({
        'content_type': contentType,
        'content_id': contentId,
        'reason': reason,
        'details': details,
      }),
    );
    return _mapFromResponse(response);
  }

  Future<List<Map<String, dynamic>>> getUserHistory() async {
    return _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/me/history'),
        headers: _authorizedHeaders(),
      ),
      'history',
    );
  }

  Future<List<Map<String, dynamic>>> getSecurityAlerts() async {
    return _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/me/security-alerts'),
        headers: _authorizedHeaders(),
      ),
      'alerts',
    );
  }

  Future<void> recordActivity({
    required String activityType,
    required String detail,
  }) async {
    final response = await _client.post(
      Uri.parse('$baseUrl/me/history'),
      headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
      body: jsonEncode({'activity_type': activityType, 'detail': detail}),
    );
    _decodeResponse(response);
  }

  Future<Map<String, dynamic>> getCreatorDashboard() async {
    final response = await _client.get(
      Uri.parse('$baseUrl/me/creator-dashboard'),
      headers: _authorizedHeaders(),
    );
    return _mapFromResponse(response);
  }

  Future<List<Map<String, dynamic>>> getAdminSupportTickets() async {
    return _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/admin/support-tickets'),
        headers: _authorizedHeaders(),
      ),
      'tickets',
    );
  }

  Future<Map<String, dynamic>> replyToSupportTicket(
    int ticketId, {
    String? reply,
    required bool resolved,
  }) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/admin/support-tickets/$ticketId/reply'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({'reply': reply, 'resolved': resolved}),
      ),
    );
  }

  Future<Map<String, dynamic>> decideBirthdayChange(
    int ticketId, {
    required bool approved,
    String? reply,
  }) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/admin/support-tickets/$ticketId/birthday-decision'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({'approved': approved, 'reply': reply}),
      ),
    );
  }

  Future<Map<String, dynamic>> sendGlobalAlert(String message) async {
    final trimmedMessage = message.trim();
    if (trimmedMessage.isEmpty) {
      throw const ApiException('Enter an alert message.');
    }
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/admin/global-alerts'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({'message': trimmedMessage}),
      ),
    );
  }

  Future<Map<String, dynamic>> getWallet() async {
    return _mapFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/wallet'),
        headers: _authorizedHeaders(),
      ),
    );
  }

  Future<Map<String, dynamic>> savePayoutMethod({
    required String provider,
    required String accountName,
    required String accountReference,
  }) async {
    return _mapFromResponse(
      await _client.put(
        Uri.parse('$baseUrl/wallet/payout-method'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({
          'provider': provider,
          'account_name': accountName,
          'account_reference': accountReference,
        }),
      ),
    );
  }

  Future<Map<String, dynamic>> requestWalletPayout({
    required double amount,
    required String currency,
  }) async {
    return _mapFromResponse(
      await _client.post(
        Uri.parse('$baseUrl/wallet/payout-requests'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({'amount': amount, 'currency': currency}),
      ),
    );
  }

  Future<List<Map<String, dynamic>>> getAdminWalletPayoutRequests() async {
    return _listFromResponse(
      await _client.get(
        Uri.parse('$baseUrl/admin/wallet/payout-requests?status=pending'),
        headers: _authorizedHeaders(),
      ),
      'requests',
    );
  }

  Future<Map<String, dynamic>> decideWalletPayoutRequest(
    int requestId,
    String decision,
  ) async {
    if (!const {'approved', 'declined'}.contains(decision)) {
      throw const ApiException('Choose an approved or declined decision.');
    }
    return _mapFromResponse(
      await _client.put(
        Uri.parse('$baseUrl/admin/wallet/payout-requests/$requestId'),
        headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
        body: jsonEncode({'status': decision}),
      ),
    );
  }

  Future<Map<String, dynamic>> uploadPhotos({
    Uint8List? profilePhoto,
    String? profilePhotoName,
    Uint8List? coverPhoto,
    String? coverPhotoName,
  }) async {
    if (profilePhoto == null && coverPhoto == null) {
      throw const ApiException('Select a profile or cover photo to upload.');
    }
    final request = http.MultipartRequest(
      'POST',
      Uri.parse('$baseUrl/me/photos'),
    )..headers.addAll(_authorizedHeaders());
    if (profilePhoto != null) {
      request.files.add(
        await _imageFile(
          field: 'profile_photo',
          bytes: profilePhoto,
          filename: profilePhotoName,
        ),
      );
    }
    if (coverPhoto != null) {
      request.files.add(
        await _imageFile(
          field: 'cover_photo',
          bytes: coverPhoto,
          filename: coverPhotoName,
        ),
      );
    }
    final streamedResponse = await _client.send(request);
    return _mapFromResponse(await http.Response.fromStream(streamedResponse));
  }

  Future<Map<String, dynamic>> uploadAvatar({
    required Uint8List profilePhoto,
    String? profilePhotoName,
  }) async {
    final request = http.MultipartRequest(
      'POST',
      Uri.parse('$baseUrl/me/avatar'),
    )..headers.addAll(_authorizedHeaders());
    request.files.add(
      await _imageFile(
        field: 'profile_photo',
        bytes: profilePhoto,
        filename: profilePhotoName,
      ),
    );
    return _mapFromResponse(
      await http.Response.fromStream(await _client.send(request)),
    );
  }

  Future<http.MultipartFile> _imageFile({
    required String field,
    required Uint8List bytes,
    required String? filename,
  }) async {
    if (filename == null || filename.isEmpty) {
      throw const ApiException('The selected photo has no filename.');
    }
    final compressed = await _compressImage(bytes, filename);
    return http.MultipartFile.fromBytes(
      field,
      compressed.$1,
      filename: compressed.$2,
      contentType: MediaType('image', 'jpeg'),
    );
  }

  Future<(Uint8List, String)> _compressImage(
    Uint8List bytes,
    String filename,
  ) async {
    final extension = filename.split('.').last.toLowerCase();
    if (!const {'jpg', 'jpeg', 'png', 'gif', 'webp'}.contains(extension)) {
      throw const ApiException('Choose a supported image format.');
    }
    try {
      final decoded = image.decodeImage(bytes);
      if (decoded == null) {
        throw const ApiException('The selected file is not a valid image.');
      }
      final oriented = image.bakeOrientation(decoded);
      final compressed = oriented.width > 2048 || oriented.height > 2048
          ? oriented.width >= oriented.height
                ? image.copyResize(oriented, width: 2048)
                : image.copyResize(oriented, height: 2048)
          : oriented;
      return (
        Uint8List.fromList(image.encodeJpg(compressed, quality: 85)),
        '${filename.substring(0, filename.lastIndexOf('.'))}.jpg',
      );
    } on ApiException {
      rethrow;
    } catch (error) {
      throw ApiException('Unable to decode the selected image: $error');
    }
  }

  Future<Map<String, dynamic>> submitSupportRequest({
    required String contact,
    required String subject,
    required String message,
  }) async {
    final response = await _client.post(
      Uri.parse('$baseUrl/support/tickets'),
      headers: {..._authorizedHeaders(), 'Content-Type': 'application/json'},
      body: jsonEncode({
        'contact': contact,
        'subject': subject,
        'message': message,
      }),
    );
    return _mapFromResponse(response);
  }

  List<Map<String, dynamic>> _listFromResponse(
    http.Response response,
    String key,
  ) {
    final decoded = _decodeResponse(response);
    if (decoded is! Map<String, dynamic> || decoded[key] is! List) {
      throw const ApiException('The server returned an invalid list response.');
    }
    return (decoded[key] as List).whereType<Map<String, dynamic>>().toList();
  }

  Map<String, dynamic> _mapFromResponse(http.Response response) {
    final decoded = _decodeResponse(response);
    if (decoded is Map<String, dynamic>) return decoded;
    throw const ApiException('The server returned an invalid response.');
  }

  Future<void> connectWebSocket(Map<String, dynamic> profile) async {
    final token = _token;
    final userId = profile['id'];
    if (token == null || userId == null) {
      throw const ApiException('Sign in before connecting to live updates.');
    }

    _shouldReconnect = false;
    await _closeWebSocket();
    _socketUserId = '$userId';
    _shouldReconnect = true;
    try {
      await _openWebSocket();
    } catch (_) {
      _scheduleReconnect();
      rethrow;
    }
  }

  Future<void> disconnectWebSocket() async {
    _shouldReconnect = false;
    _socketUserId = null;
    await _closeWebSocket();
  }

  Future<void> _openWebSocket() async {
    final token = _token;
    final userId = _socketUserId;
    if (token == null || userId == null || !_shouldReconnect) return;
    final baseUri = Uri.parse(baseUrl);
    final uri = baseUri.replace(
      scheme: baseUri.scheme == 'https' || baseUri.scheme == 'wss'
          ? 'wss'
          : 'ws',
      path: '/ws/$userId',
      queryParameters: {'token': token},
    );
    final channel = WebSocketChannel.connect(uri);
    _channel = channel;
    try {
      await channel.ready;
    } catch (error) {
      if (identical(_channel, channel)) _channel = null;
      _heartbeatTimer?.cancel();
      _heartbeatTimer = null;
      await channel.sink.close();
      _scheduleReconnect();
      rethrow;
    }
    _reconnectAttempts = 0;
    _socketSubscription = channel.stream.listen(
      _handleSocketEvent,
      onError: (Object error, StackTrace stackTrace) {
        _markWebSocketDisconnected(channel);
      },
      onDone: () {
        _markWebSocketDisconnected(channel);
      },
    );
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (!identical(_channel, channel)) return;
      try {
        channel.sink.add(jsonEncode({'type': 'ping'}));
      } on Object {
        _markWebSocketDisconnected(channel);
      }
    });
    _events.add({'type': 'connection', 'connected': true});
  }

  bool _queueIncomingCall(Map<String, dynamic> call) {
    final callId = call['call_id']?.toString();
    final senderId = int.tryParse('${call['sender_id']}');
    if (callId == null ||
        callId.isEmpty ||
        senderId == null ||
        !_deliveredIncomingCallIds.add(callId)) {
      return false;
    }
    final event = <String, dynamic>{
      ...call,
      'type': 'call_signal',
      'action': 'offer',
      'sender_id': senderId,
    };
    _pendingIncomingCallEvents.add(event);
    _events.add(event);
    return true;
  }

  void _markWebSocketDisconnected(WebSocketChannel channel) {
    if (!identical(_channel, channel)) return;
    _channel = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _events.add({'type': 'connection', 'connected': false});
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    if (!_shouldReconnect ||
        _token == null ||
        _socketUserId == null ||
        _reconnectTimer?.isActive == true) {
      return;
    }
    final delaySeconds = _reconnectAttempts >= 5 ? 30 : 1 << _reconnectAttempts;
    _reconnectAttempts++;
    _reconnectTimer = Timer(Duration(seconds: delaySeconds), () {
      unawaited(_retryWebSocket());
    });
  }

  Future<void> _retryWebSocket() async {
    await _closeWebSocket();
    try {
      await _openWebSocket();
    } on Object catch (error) {
      debugPrint('WebSocket reconnect failed: $error');
    }
  }

  void _handleSocketEvent(dynamic event) {
    try {
      final decoded = jsonDecode(event as String);
      if (decoded is Map<String, dynamic>) {
        if (decoded['type'] == 'pong') return;
        if (decoded['type'] == 'call_signal' && decoded['action'] == 'offer') {
          _queueIncomingCall(decoded);
          return;
        }
        _events.add(decoded);
      }
    } on FormatException {
      debugPrint('Ignoring an unreadable live update.');
    } on TypeError {
      debugPrint('Ignoring an unsupported live update.');
    }
  }

  Future<void> _closeWebSocket() async {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    await _socketSubscription?.cancel();
    _socketSubscription = null;
    final channel = _channel;
    _channel = null;
    await channel?.sink.close();
  }

  Future<void> logOut() async {
    final token = _token;
    final userId = _cachedUserProfile?['id'];
    _clearSessionMemory();
    unawaited(_finishLogout(token, userId));
  }

  Future<void> _finishLogout(String? token, Object? userId) async {
    try {
      await Future.wait([_closeWebSocket(), _removePersistedSession(userId)]);
    } on Object catch (error) {
      debugPrint('Local session cleanup failed during logout: $error');
    }
    if (token == null) return;
    try {
      await _client.post(
        Uri.parse('$baseUrl/me/offline'),
        headers: {'Authorization': 'Bearer $token'},
      );
    } on Object catch (error) {
      debugPrint('Server offline update failed during logout: $error');
    }
    try {
      await _client.post(
        Uri.parse('$baseUrl/me/logout'),
        headers: {'Authorization': 'Bearer $token'},
      );
    } on Object catch (error) {
      debugPrint('Server logout failed: $error');
    }
  }

  void sendSocketEvent(Map<String, dynamic> event) {
    final channel = _channel;
    if (channel == null) {
      throw const ApiException('Live connection is unavailable.');
    }
    try {
      channel.sink.add(jsonEncode(event));
    } on Object {
      _markWebSocketDisconnected(channel);
      throw const ApiException('Live connection was lost. Reconnecting.');
    }
  }

  Future<void> dispose() async {
    _shouldReconnect = false;
    _socketUserId = null;
    await _closeWebSocket();
    await _events.close();
    _client.close();
  }
}
