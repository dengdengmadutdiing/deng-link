import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import 'app_version.dart';
import 'services/api_service.dart';
import 'screens/auth_screen.dart';
import 'screens/home_screen.dart';
import 'l10n/deng_link_strings.dart';
import 'widgets/responsive_app_frame.dart';

void main() {
  runApp(const DengLinkApp());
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
  Map<String, String>? _availableUpdate;
  bool _updatePromptShown = false;
  String _language = 'English';
  bool _isRestoringSession = true;
  String? _sessionRestoreError;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_restoreSession());
    unawaited(_checkAppVersion());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _profile != null) {
      unawaited(_reconnectLiveStatus());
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
          if (mounted) setState(() => _profile = cachedProfile);
          unawaited(_refreshCachedSession());
        } else {
          final profile = await _api.getCurrentUser();
          await _handleAuthenticated(profile);
        }
      }
    } catch (error) {
      _sessionRestoreError = '$error';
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
    try {
      final appInfo = await _api.getAppVersion();
      if (!_isVersionNewer(appInfo['latest_version']!, currentAppVersion)) {
        return;
      }
      _availableUpdate = appInfo;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(_showUpdatePrompt());
      });
    } catch (error) {
      debugPrint('Deng Link update check is unavailable.');
    }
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

  Future<void> _showUpdatePrompt() async {
    final appInfo = _availableUpdate;
    final context = _navigatorKey.currentContext;
    if (!mounted || _updatePromptShown || appInfo == null || context == null) {
      return;
    }
    _updatePromptShown = true;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Deng Link ${appInfo['latest_version']} is available'),
        content: SingleChildScrollView(
          child: Text(
            appInfo['release_notes']!.trim().isEmpty
                ? 'Install the latest version to get the newest improvements.'
                : appInfo['release_notes']!,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Later'),
          ),
          FilledButton(
            onPressed: () async {
              Navigator.pop(dialogContext);
              final downloadUrl = Uri.tryParse(appInfo['download_url']!);
              if (downloadUrl == null || !downloadUrl.hasScheme) {
                _messengerKey.currentState?.showSnackBar(
                  const SnackBar(content: Text('The update link is invalid.')),
                );
                return;
              }
              final opened = await launchUrl(
                downloadUrl,
                mode: LaunchMode.externalApplication,
              );
              if (!opened) {
                _messengerKey.currentState?.showSnackBar(
                  const SnackBar(
                    content: Text('Could not open the update link.'),
                  ),
                );
              }
            },
            child: const Text('Update now'),
          ),
        ],
      ),
    );
  }

  Future<void> _handleAuthenticated(Map<String, dynamic> profile) async {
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
          SnackBar(content: Text('Could not load language preference: $error')),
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
    try {
      await _api.logOut();
    } catch (error) {
      _messengerKey.currentState?.showSnackBar(
        SnackBar(content: Text('Could not log out: $error')),
      );
      return;
    }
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
        SnackBar(content: Text('Could not save appearance: $error')),
      );
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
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
        foregroundColor: appBarForeground,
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
          child: Directionality(
            textDirection: isRtl ? TextDirection.rtl : TextDirection.ltr,
            child: child!,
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
