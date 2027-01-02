import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:visibility_detector/visibility_detector.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'app_version.dart';
import 'services/api_service.dart';
import 'screens/auth_screen.dart';
import 'screens/home_screen.dart';
import 'l10n/deng_link_strings.dart';
import 'widgets/responsive_app_frame.dart';
import 'widgets/feed_video_route_observer.dart';
import 'utils/apk_download_visibility.dart';
import 'utils/call_tone.dart';
import 'utils/media_session.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    VisibilityDetectorController.instance.updateInterval = const Duration(
      milliseconds: 100,
    );
  } on Object catch (error) {
    debugPrint('Could not configure visibility detection: $error');
  }
  runApp(
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android
        ? const AndroidSiteApp()
        : const DengLinkApp(),
  );
}

class AndroidSiteApp extends StatefulWidget {
  const AndroidSiteApp({super.key});

  @override
  State<AndroidSiteApp> createState() => _AndroidSiteAppState();
}

class _AndroidSiteAppState extends State<AndroidSiteApp> {
  late final WebViewController _controller;
  bool _ready = false;
  bool _failed = false;
  static const MethodChannel _webPermissionsChannel = MethodChannel(
    'deng_link/webview_permissions',
  );

  @override
  void initState() {
    super.initState();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    _controller = WebViewController();
    unawaited(_configureAndLoad());
  }

  Future<void> _configureAndLoad() async {
    try {
      await _controller.setJavaScriptMode(JavaScriptMode.unrestricted);
      await _controller.setNavigationDelegate(
        NavigationDelegate(
          onPageFinished: (_) {
            if (mounted) setState(() => _ready = true);
          },
        ),
      );
      final platformController = _controller.platform;
      if (platformController is AndroidWebViewController) {
        await platformController.setMediaPlaybackRequiresUserGesture(false);
        await platformController.setOnShowFileSelector(_selectFiles);
        await platformController.setOnPlatformPermissionRequest((request) {
          if (request is AndroidWebViewPermissionRequest) {
            unawaited(_handleWebPermissionRequest(request));
          } else {
            unawaited(request.deny());
          }
        });
      }
      await _controller.loadRequest(Uri.parse('https://deng-link.pages.dev'));
    } on Object {
      if (mounted) setState(() => _failed = true);
    }
  }

  Future<List<String>> _selectFiles(FileSelectorParams params) async {
    final result = await FilePicker.platform.pickFiles(
      allowMultiple: params.mode == FileSelectorMode.openMultiple,
    );
    return result?.files
            .where((file) => file.path != null)
            .map((file) => Uri.file(file.path!).toString())
            .toList() ??
        const [];
  }

  Future<void> _handleWebPermissionRequest(
    AndroidWebViewPermissionRequest request,
  ) async {
    const mediaResources = {
      'android.webkit.resource.AUDIO_CAPTURE',
      'android.webkit.resource.VIDEO_CAPTURE',
    };
    final requestedResources = request.types.map((type) => type.name).toSet();
    if (requestedResources.isEmpty ||
        !mediaResources.containsAll(requestedResources)) {
      await request.deny();
      return;
    }

    try {
      final granted =
          await _webPermissionsChannel.invokeMethod<bool>(
            'requestMediaPermissions',
            {
              'camera': requestedResources.contains(
                'android.webkit.resource.VIDEO_CAPTURE',
              ),
              'microphone': requestedResources.contains(
                'android.webkit.resource.AUDIO_CAPTURE',
              ),
            },
          ) ??
          false;
      if (granted) {
        await request.grant();
      } else {
        await request.deny();
      }
    } on Object catch (error) {
      debugPrint('WebView media permission request failed: $error');
      await request.deny();
    }
  }

  @override
  void dispose() {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        body: Stack(
          fit: StackFit.expand,
          children: [
            WebViewWidget(controller: _controller),
            if (!_ready && !_failed)
              const Center(child: CircularProgressIndicator()),
            if (_failed)
              Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text(
                      'Could not load Deng Link. Check your connection and try again.',
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 12),
                    FilledButton(
                      onPressed: () {
                        setState(() {
                          _failed = false;
                          _ready = false;
                        });
                        unawaited(_configureAndLoad());
                      },
                      child: const Text('Retry'),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class DengLinkApp extends StatefulWidget {
  const DengLinkApp({this.api, super.key});

  final ApiService? api;

  @override
  State<DengLinkApp> createState() => _DengLinkAppState();
}

class _DengLinkAppState extends State<DengLinkApp> with WidgetsBindingObserver {
  late final ApiService _api = widget.api ?? ApiService.forCurrentPlatform();
  final GlobalKey<ScaffoldMessengerState> _messengerKey =
      GlobalKey<ScaffoldMessengerState>();
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  Map<String, dynamic>? _profile;
  ThemeMode _themeMode = ThemeMode.light;
  String? _connectionError;
  bool _isApplyingUpdate = false;
  String _language = 'English';
  bool _isRestoringSession = true;
  String? _sessionRestoreError;
  Timer? _heartbeatTimer;
  Future<void>? _heartbeatRequest;
  Timer? _healthPingTimer;
  Future<void>? _healthPingRequest;
  StreamSubscription<Map<String, dynamic>>? _apiEventSubscription;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _apiEventSubscription = _api.events.listen(_handleApiEvent);
    if (kIsWeb) {
      try {
        clearBrowserMediaSession();
      } on Object catch (error) {
        debugPrint('Could not clear the browser media session: $error');
      }
    }
    if (kIsWeb) {
      try {
        hideIosStandaloneApkDownload();
      } on Object catch (error) {
        debugPrint('Could not update the web APK download visibility: $error');
      }
    }
    _startHealthPings();
    unawaited(_restoreSession());
    unawaited(_checkAppVersion());
  }

  void _handleApiEvent(Map<String, dynamic> event) {
    if (event['type'] != 'session_expired' || !mounted) return;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    setState(() {
      _profile = null;
      _connectionError = null;
      _sessionRestoreError = null;
      _isRestoringSession = false;
    });
  }

  void _registerFirstUserGesture() {
    final alreadyRegistered = FeedVideoPlayback.hasUserGesture;
    FeedVideoPlayback.registerUserGesture();
    if (!alreadyRegistered) CallTonePlayer.prepareFromUserGesture();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _startHealthPings();
      if (_profile != null) {
        _startForegroundHeartbeat();
        unawaited(_reconnectLiveStatus());
      }
    } else if ((state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached)) {
      _healthPingTimer?.cancel();
      _healthPingTimer = null;
      if (_profile != null) unawaited(_markOffline());
    }
  }

  void _startHealthPings() {
    _healthPingTimer?.cancel();
    unawaited(_pingBackend());
    _healthPingTimer = Timer.periodic(
      const Duration(minutes: 4),
      (_) => unawaited(_pingBackend()),
    );
  }

  Future<void> _pingBackend() {
    final pending = _healthPingRequest;
    if (pending != null) return pending;
    late final Future<void> request;
    request = _api
        .pingHealth()
        .catchError((Object error) {
          debugPrint('Background server wake-up failed: $error');
        })
        .whenComplete(() {
          if (identical(_healthPingRequest, request)) {
            _healthPingRequest = null;
          }
        });
    _healthPingRequest = request;
    return request;
  }

  void _startForegroundHeartbeat() {
    _heartbeatTimer?.cancel();
    if (!_api.isAuthenticated) return;
    unawaited(_sendHeartbeat());
    _heartbeatTimer = Timer.periodic(
      const Duration(seconds: 20),
      (_) => unawaited(_sendHeartbeat()),
    );
  }

  Future<void> _sendHeartbeat() {
    if (!_api.isAuthenticated) return Future<void>.value();
    final pending = _heartbeatRequest;
    if (pending != null) return pending;

    late final Future<void> request;
    request = _api
        .sendHeartbeat()
        .catchError((Object error) {
          debugPrint('Online heartbeat failed: $error');
        })
        .whenComplete(() {
          if (identical(_heartbeatRequest, request)) {
            _heartbeatRequest = null;
          }
        });
    _heartbeatRequest = request;
    return request;
  }

  Future<void> _markOffline() async {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    final pending = _heartbeatRequest;
    if (pending != null) await pending;
    if (!_api.isAuthenticated) return;
    try {
      await _api.markOffline();
    } catch (error) {
      debugPrint('Could not mark the user offline: $error');
    }
    try {
      await _api.disconnectWebSocket();
    } catch (error) {
      debugPrint('Could not disconnect live status: $error');
    }
  }

  Future<void> _reconnectLiveStatus() async {
    final profile = _profile;
    if (profile == null || !_api.isAuthenticated) return;
    try {
      await _api.connectWebSocket(profile);
    } on Object {
      debugPrint('Live status reconnect will continue in the background.');
    }
  }

  Future<void> _restoreSession() async {
    if (mounted) {
      setState(() {
        _isRestoringSession = true;
        _sessionRestoreError = null;
      });
    }
    try {
      await _api.restoreSession();
      if (_api.isAuthenticated) {
        final cachedProfile = _api.cachedUserProfile;
        if (cachedProfile != null) {
          if (mounted) {
            setState(() => _profile = cachedProfile);
            _startForegroundHeartbeat();
          }
          unawaited(_refreshCachedSession());
        } else {
          final profile = await _api.getCurrentUser();
          await _handleAuthenticated(profile);
        }
      }
    } catch (error) {
      _sessionRestoreError = error is ApiException ? error.message : 'Could not restore your session. Check your connection and try again.';
    } finally {
      if (mounted) setState(() => _isRestoringSession = false);
    }
  }

  Future<void> _refreshCachedSession() async {
    try {
      final profile = await _api.getCurrentUser();
      await _handleAuthenticated(profile);
    } on Object catch (error) {
      debugPrint('Could not refresh the cached Deng Link session: $error');
    }
  }

  Future<void> _checkAppVersion() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      final appInfo = await _api.getAppVersion().timeout(
        const Duration(seconds: 25),
      );
      if (!mounted) return;
      if (!await _api.isUpdateAvailable(appInfo, currentAppVersion)) {
        return;
      }
      await _applyAvailableUpdate(appInfo);
    } catch (error) {
      debugPrint('Deng Link update check is unavailable: $error');
    }
  }

  Future<void> _applyAvailableUpdate(Map<String, String> appInfo) async {
    if (!mounted || _isApplyingUpdate) return;
    setState(() => _isApplyingUpdate = true);
    try {
      final downloadId = await _api.downloadAndInstallUpdate(
        appInfo['apk_url']!,
      );
      while (mounted) {
        final progress = await _api.getUpdateDownloadProgress(downloadId);
        final status = progress['status']!;
        if (status == ApiService.updateDownloadStatusFailed) {
          throw const ApiException('The APK update download failed.');
        }
        if (status == ApiService.updateDownloadStatusSuccessful) return;
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    } catch (error) {
      debugPrint('Deng Link automatic update failed: $error');
    } finally {
      if (mounted) setState(() => _isApplyingUpdate = false);
    }
  }

  Future<void> _handleAuthenticated(Map<String, dynamic> profile) async {
    _startForegroundHeartbeat();
    unawaited(_api.prefetchConversations());
    var language = _language;
    try {
      await _api.connectWebSocket(profile);
    } on Object {
      debugPrint('Live status reconnect will continue in the background.');
    }
    if (_api.isAuthenticated) {
      try {
        final settings = await _api.getUserSettings();
        final savedLanguage = settings['language'];
        const legacyLanguages = {
          'Arabic': 'Arabic (العربية)',
          'Bari': 'Bari (Kutuk na Bari)',
          'Dinka': 'Dinka (Thuɔŋjäŋ / Thong Muonyjang)',
          'Dinka (Thuɔŋjäŋ)': 'Dinka (Thuɔŋjäŋ / Thong Muonyjang)',
          'Nuer': 'Nuer (Thok Naath)',
          'Swahili': 'Kiswahili',
        };
        final normalizedLanguage =
            legacyLanguages[savedLanguage] ??
            (savedLanguage is String ? savedLanguage : null);
        if (normalizedLanguage != null &&
            DengLinkLanguages.all.contains(normalizedLanguage)) {
          language = normalizedLanguage;
          if (language != savedLanguage) {
            await _api.updateUserSettings({'language': language});
          }
        } else {
          await _api.updateUserSettings({'language': language});
        }
      } catch (error) {
        _messengerKey.currentState?.showSnackBar(
          SnackBar(
            content: Text(
              error is ApiException
                  ? error.message
                  : 'Could not load your language preference.',
            ),
          ),
        );
      }
    }
    if (!mounted) return;
    setState(() {
      _profile = profile;
      _language = language;
      _themeMode = profile['dark_mode'] == true
          ? ThemeMode.dark
          : ThemeMode.light;
      _connectionError = null;
    });
  }

  void _applyLanguage(String language) {
    if (!DengLinkLanguages.all.contains(language)) return;
    setState(() => _language = language);
  }

  Future<void> _logOut() async {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    unawaited(
      _api.logOut().catchError((Object error) {
        debugPrint('Local logout initialization failed: $error');
      }),
    );
    if (!mounted) return;
    setState(() {
      _profile = null;
      _connectionError = null;
      _sessionRestoreError = null;
    });
  }

  Future<void> _logOutFromRestoreError() async {
    await _logOut();
  }

  Widget _buildSessionRestoreView() {
    final error = _sessionRestoreError;
    return ResponsiveAppFrame(
      child: Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: error == null
                ? const Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      CircularProgressIndicator(),
                      SizedBox(height: 16),
                      Text('Restoring your Deng Link session…'),
                    ],
                  )
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text(
                        'Could not restore your session. Check your connection and try again.',
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        error,
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                      const SizedBox(height: 20),
                      FilledButton(
                        onPressed: () => unawaited(_restoreSession()),
                        child: const Text('Retry'),
                      ),
                      TextButton(
                        onPressed: _logOutFromRestoreError,
                        child: const Text('Log Out'),
                      ),
                    ],
                  ),
          ),
        ),
      ),
    );
  }

  void _toggleDarkMode() {
    final darkMode = _themeMode != ThemeMode.dark;
    setState(() {
      _themeMode = darkMode ? ThemeMode.dark : ThemeMode.light;
    });
    if (_api.isAuthenticated) unawaited(_saveDarkMode(darkMode));
  }

  Future<void> _saveDarkMode(bool darkMode) async {
    try {
      final profile = await _api.updateMe(darkMode: darkMode);
      if (mounted) setState(() => _profile?.addAll(profile));
    } catch (error) {
      _messengerKey.currentState?.showSnackBar(
        SnackBar(
          content: Text(
            error is ApiException
                ? error.message
                : 'Could not save your appearance settings.',
          ),
        ),
      );
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_apiEventSubscription?.cancel());
    _heartbeatTimer?.cancel();
    _healthPingTimer?.cancel();
    unawaited(_api.dispose());
    super.dispose();
  }

  ThemeData _theme(Brightness brightness) {
    final appBarForeground = brightness == Brightness.light
        ? const Color(0xFF0D47A1)
        : const Color(0xFFF9FAFB);
    final scheme =
        ColorScheme.fromSeed(
          seedColor: const Color(0xFF0D47A1),
          brightness: brightness,
        ).copyWith(
          primary: const Color(0xFF0D47A1),
          secondary: const Color(0xFFF59E0B),
          onSecondary: const Color(0xFF1F2937),
        );
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      badgeTheme: BadgeThemeData(
        backgroundColor: scheme.secondary,
        textColor: scheme.onSecondary,
      ),
      cardTheme: CardThemeData(
        elevation: 1,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: brightness == Brightness.light
            ? const Color(0xFFF0F2F5)
            : const Color(0xFF101318),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        foregroundColor: appBarForeground,
        systemOverlayStyle: SystemUiOverlayStyle(
          statusBarColor: brightness == Brightness.light
              ? const Color(0xFFF0F2F5)
              : const Color(0xFF101318),
          statusBarIconBrightness: brightness == Brightness.light
              ? Brightness.dark
              : Brightness.light,
          statusBarBrightness: brightness,
        ),
        titleTextStyle: TextStyle(
          color: appBarForeground,
          fontSize: 20,
          fontWeight: FontWeight.w700,
        ),
      ),
      navigationBarTheme: NavigationBarThemeData(
        indicatorColor: scheme.secondary.withValues(alpha: 0.24),
        labelTextStyle: WidgetStateProperty.resolveWith(
          (states) => const TextStyle(fontSize: 8.5, letterSpacing: -0.35),
        ),
        iconTheme: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return IconThemeData(color: scheme.primary);
          }
          return IconThemeData(color: scheme.onSurfaceVariant);
        }),
      ),
      scaffoldBackgroundColor: brightness == Brightness.light
          ? const Color(0xFFF0F2F5)
          : const Color(0xFF101318),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: brightness == Brightness.light
            ? const Color(0xFFF0F2F5)
            : const Color(0xFF252A33),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: scheme.primary, width: 1.5),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: _navigatorKey,
      navigatorObservers: [feedVideoRouteObserver],
      title: 'Deng Link',
      debugShowCheckedModeBanner: false,
      scaffoldMessengerKey: _messengerKey,
      theme: _theme(Brightness.light),
      darkTheme: _theme(Brightness.dark),
      themeMode: _themeMode,
      builder: (context, child) {
        final isRtl = DengLinkLanguages.isRtl(_language);
        return DengLinkLocale(
          language: _language,
          child: Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: (_) => _registerFirstUserGesture(),
            child: Directionality(
              textDirection: isRtl ? TextDirection.rtl : TextDirection.ltr,
              child: child!,
            ),
          ),
        );
      },
      home: _isRestoringSession
          ? _buildSessionRestoreView()
          : _sessionRestoreError != null
          ? _buildSessionRestoreView()
          : _profile == null
          ? AuthScreen(api: _api, onAuthenticated: _handleAuthenticated)
          : HomeScreen(
              api: _api,
              profile: _profile!,
              isDarkMode: _themeMode == ThemeMode.dark,
              connectionError: _connectionError,
              onToggleDarkMode: _toggleDarkMode,
              onLogOut: _logOut,
              onLanguageChanged: _applyLanguage,
            ),
    );
  }
}
