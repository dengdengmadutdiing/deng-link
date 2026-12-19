import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mobile_app/main.dart';
import 'package:mobile_app/app_version.dart';
import 'package:mobile_app/screens/auth_screen.dart';
import 'package:mobile_app/screens/home_screen.dart';
import 'package:mobile_app/screens/link_hub_screen.dart';
import 'package:mobile_app/screens/messenger_screen.dart';
import 'package:mobile_app/screens/settings_screen.dart';
import 'package:mobile_app/services/api_service.dart';
import 'package:mobile_app/widgets/input_language_picker.dart';

ApiService _createMockApi() => ApiService(
  baseUrl: 'https://deng-link-api.onrender.com',
  client: MockClient((request) async {
    if (request.url.path == '/app-version') {
      return http.Response(
        jsonEncode({
          'latest_version': '1.0.0',
          'about_text': 'About Deng Link',
          'download_url': 'https://github.com',
        }),
        200,
      );
    }
    return http.Response(jsonEncode({'detail': 'Not found'}), 404);
  }),
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('shows Deng Link login and sign-up entry point', (
    WidgetTester tester,
  ) async {
    final api = ApiService(
      baseUrl: 'https://deng-link-api.onrender.com',
      client: MockClient((request) async {
        if (request.url.path == '/app-version') {
          return http.Response(
            jsonEncode({
              'latest_version': '1.0.0',
              'about_text': 'About Deng Link',
              'download_url': 'https://github.com',
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'detail': 'Not found'}), 404);
      }),
    );
    await tester.pumpWidget(DengLinkApp(api: api));
    await tester.pumpAndSettle();

    expect(find.text('Deng Link'), findsOneWidget);
    expect(
      find.text('Connect South Sudan with friends around the world'),
      findsOneWidget,
    );
    expect(find.text('Create New Account'), findsOneWidget);
    expect(
      find.text('Deng Link © 2026 • Developed by Eng. Deng Deng Madut Diing'),
      findsNothing,
    );
    expect(find.byType(ClipPath), findsNothing);
    final logoEmblem = find.image(
      const AssetImage('assets/images/logo_monogram.png'),
    );
    expect(logoEmblem, findsOneWidget);
    final monogramSize = tester.getSize(logoEmblem);
    expect(monogramSize.width, closeTo(39.2, 0.001));
    expect(monogramSize.height, closeTo(39.2, 0.001));
    final logoBadge = find
        .ancestor(of: logoEmblem, matching: find.byType(ClipRRect))
        .first;
    expect(
      tester.widget<ClipRRect>(logoBadge).borderRadius,
      BorderRadius.circular(14),
    );
    final badgeSize = tester.getSize(logoBadge);
    expect(badgeSize.width, closeTo(56, 0.001));
    expect(badgeSize.height, closeTo(56, 0.001));
    expect(
      tester.widget<Scaffold>(find.byType(Scaffold).first).backgroundColor,
      const Color(0xFFF0F2F5),
    );
    final theme = tester.widget<MaterialApp>(find.byType(MaterialApp)).theme!;
    expect(theme.colorScheme.primary, const Color(0xFF0D47A1));
    expect(theme.colorScheme.secondary, const Color(0xFFF59E0B));
    expect(
      (theme.cardTheme.shape! as RoundedRectangleBorder).borderRadius,
      BorderRadius.circular(16),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });

  testWidgets('prompts once with the exact app version and release notes', (
    WidgetTester tester,
  ) async {
    final api = ApiService(
      baseUrl: 'https://deng-link-api.onrender.com',
      client: MockClient((request) async {
        if (request.url.path == '/app-version') {
          return http.Response(
            jsonEncode({
              'latest_version': '1.0.1',
              'about_text': 'About Deng Link',
              'download_url': 'https://github.com/example/deng-link/releases',
              'apk_url': 'https://github.com/example/deng-link/releases/latest/download/DengLink.apk',
              'release_notes': 'Improved messaging and photo uploads.',
              'release_id': '123',
              'published_at': '2026-06-01T12:00:00Z',
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'detail': 'Not found'}), 404);
      }),
    );

    expect(
      await api.isUpdateAvailable(await api.getAppVersion(), currentAppVersion),
      isTrue,
    );
    await tester.pumpWidget(DengLinkApp(api: api));
    await tester.pumpAndSettle();

    expect(
      find.text(
        'Deng Link 1.0.1 is available.\n\n'
        'Improved messaging and photo uploads.',
      ),
      findsOneWidget,
    );
    expect(find.text('Update Now'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });

  testWidgets('input language picker inserts local characters and phrases', (
    WidgetTester tester,
  ) async {
    final controller = TextEditingController(text: 'Hello');
    controller.selection = const TextSelection.collapsed(offset: 5);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TextField(
            controller: controller,
            decoration: InputDecoration(
              suffixIcon: InputLanguagePickerButton(controller: controller),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.byTooltip('Input & keyboard language'));
    await tester.pumpAndSettle();
    expect(find.text('Input & Keyboard Language Picker'), findsOneWidget);
    expect(find.text('Dinka (Thuɔŋjäŋ / Thong Muonyjang)'), findsNothing);
    await tester.tap(find.byType(DropdownButtonFormField<String>));
    await tester.pumpAndSettle();
    expect(find.text('Dinka (Thuɔŋjäŋ / Thong Muonyjang)'), findsOneWidget);
    await tester.tap(find.text('Dinka (Thuɔŋjäŋ / Thong Muonyjang)').last);
    await tester.pumpAndSettle();

    await tester.tap(find.text('ŋ'));
    await tester.pumpAndSettle();
    expect(controller.text, 'Helloŋ');
    await tester.tap(find.text('Ci bak'));
    await tester.pumpAndSettle();
    expect(controller.text, 'HelloŋCi bak ');
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
  });

  testWidgets('keeps the login header free of a language chip', (
    WidgetTester tester,
  ) async {
    final api = _createMockApi();
    await tester.pumpWidget(DengLinkApp(api: api));
    await tester.pumpAndSettle();
    expect(find.text('English'), findsNothing);
    expect(find.byTooltip('Choose language'), findsNothing);
    expect(find.text('Log In'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });

  testWidgets('restores cached sessions into home while refreshing /me', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'deng_link_auth_token_v1': 'saved-token',
      'deng_link_user_profile_v1': jsonEncode({
        'id': 42,
        'full_name': 'Cached User',
      }),
    });
    final meResponse = Completer<http.Response>();
    var requestedCurrentUser = false;
    final api = ApiService(
      baseUrl: 'https://deng-link-api.onrender.com',
      client: MockClient((request) async {
        if (request.url.path == '/me') {
          requestedCurrentUser = true;
          return meResponse.future;
        }
        if (request.url.path == '/app-version') {
          return http.Response(
            jsonEncode({
              'latest_version': '1.0.0',
              'about_text': 'About Deng Link',
              'download_url': 'https://github.com',
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'detail': 'Not found'}), 404);
      }),
    );

    await tester.pumpWidget(DengLinkApp(api: api));
    await tester.pump();
    await tester.pump();

    expect(find.byType(HomeScreen), findsOneWidget);
    expect(find.byType(AuthScreen), findsNothing);
    expect(requestedCurrentUser, isTrue);

    meResponse.complete(
      http.Response(jsonEncode({'detail': 'Expired token'}), 401),
    );
    await tester.pump();
    await tester.pump();
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getString('deng_link_auth_token_v1'), 'saved-token');

    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });

  testWidgets('opens the account creation form', (WidgetTester tester) async {
    final api = _createMockApi();
    await tester.pumpWidget(DengLinkApp(api: api));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Create New Account'));
    await tester.tap(find.text('Create New Account'));
    await tester.pumpAndSettle();

    expect(find.text('First Name'), findsOneWidget);
    expect(find.text('Middle Name (optional)'), findsOneWidget);
    expect(find.text('Last Name'), findsOneWidget);
    expect(find.text('Address (optional)'), findsOneWidget);
    expect(find.text('City (optional)'), findsOneWidget);
    expect(find.text('Country (optional)'), findsOneWidget);
    expect(find.text('Phone or Email'), findsOneWidget);
    expect(find.text('Date of Birth'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });

  testWidgets('registers without a middle name and joins the full name', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final api = ApiService(
      baseUrl: 'https://deng-link-api.onrender.com',
      client: MockClient((request) async {
        expect(request.url.path, '/register');
        expect(
          jsonDecode(request.body),
          containsPair('full_name', 'Deng Madut'),
        );
        return http.Response(
          jsonEncode({
            'token': 'registered-token',
            'user': {'id': 42, 'full_name': 'Deng Madut'},
          }),
          201,
        );
      }),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: AuthScreen(api: api, onAuthenticated: (_) async {}),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Create New Account'));
    await tester.pumpAndSettle();

    final signUpForm = find.ancestor(
      of: find.text('Create your account'),
      matching: find.byType(Form),
    );
    final fields = find.descendant(
      of: signUpForm,
      matching: find.byType(TextFormField),
    );
    await tester.ensureVisible(fields.at(0));
    await tester.enterText(fields.at(0), 'Deng');
    await tester.ensureVisible(fields.at(2));
    await tester.enterText(fields.at(2), 'Madut');
    await tester.ensureVisible(fields.at(3));
    await tester.enterText(fields.at(3), 'deng@example.test');
    await tester.ensureVisible(fields.at(4));
    await tester.enterText(fields.at(4), 'password-123');
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    final dateOfBirthButton = find.descendant(
      of: signUpForm,
      matching: find.byType(OutlinedButton),
    );
    await tester.ensureVisible(dateOfBirthButton);
    await tester.pumpAndSettle();
    await tester.tap(dateOfBirthButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Create Account'));
    await tester.tap(find.text('Create Account'));
    await tester.pumpAndSettle();

    expect(find.text('Create your account'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });

  testWidgets('resets password only after verifying the registered email', (
    WidgetTester tester,
  ) async {
    final client = MockClient((request) async {
      if (request.url.path == '/reset-password/request') {
        expect(request.method, 'POST');
        expect(jsonDecode(request.body), {
          'phone_or_email': 'member@example.test',
        });
        return http.Response(
          jsonEncode({
            'message': 'If an account matches, a code has been sent.',
          }),
          200,
        );
      }
      if (request.url.path == '/reset-password/verify') {
        expect(request.method, 'POST');
        expect(jsonDecode(request.body), {
          'phone_or_email': 'member@example.test',
          'code': '123456',
        });
        return http.Response(
          jsonEncode({'reset_token': 'verified-token'}),
          200,
        );
      }
      expect(request.url.path, '/reset-password');
      expect(request.method, 'POST');
      expect(jsonDecode(request.body), {
        'phone_or_email': 'member@example.test',
        'new_password': 'new-password-123',
        'reset_token': 'verified-token',
      });
      return http.Response(
        jsonEncode({
          'message': 'Password reset successfully. Please sign in again.',
        }),
        200,
      );
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);
    await tester.pumpWidget(
      MaterialApp(
        home: AuthScreen(api: api, onAuthenticated: (_) async {}),
      ),
    );

    await tester.tap(find.text('Forgot password?'));
    await tester.pumpAndSettle();
    expect(find.text('Reset Password'), findsOneWidget);
    expect(find.text('Registered Phone or Email'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('reset-phone-or-email')),
      'member@example.test',
    );
    await tester.tap(find.text('Send Verification Code'));
    await tester.pumpAndSettle();
    expect(find.text('Registered Full Name'), findsNothing);
    await tester.enterText(
      find.byKey(const ValueKey('reset-verification-code')),
      '123456',
    );
    await tester.tap(find.text('Verify Code'));
    await tester.pumpAndSettle();
    expect(find.text('Confirm New Password'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(ResetPasswordSheet),
        matching: find.byType(TextFormField),
      ),
      findsNWidgets(3),
    );
    expect(find.text('Registered Full Name'), findsNothing);
    await tester.enterText(
      find.byKey(const ValueKey('reset-new-password')),
      'new-password-123',
    );
    await tester.enterText(
      find.byKey(const ValueKey('reset-confirm-password')),
      'different-password',
    );
    await tester.ensureVisible(
      find.widgetWithText(FilledButton, 'Reset Password'),
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Reset Password'));
    await tester.pumpAndSettle();
    expect(find.text('Passwords do not match'), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('reset-confirm-password')),
      'new-password-123',
    );
    await tester.ensureVisible(
      find.widgetWithText(FilledButton, 'Reset Password'),
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Reset Password'));
    await tester.pumpAndSettle();

    expect(api.isAuthenticated, isFalse);
    expect(
      find.text('Password reset. Log in with your new password.'),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });

  testWidgets('keeps the public developer and admin login hidden', (
    WidgetTester tester,
  ) async {
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000');
    await tester.pumpWidget(
      MaterialApp(
        home: AuthScreen(api: api, onAuthenticated: (_) async {}),
      ),
    );

    expect(find.text('Developer / Admin Login'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });

  testWidgets('shows developer controls for founder and admin profiles', (
    WidgetTester tester,
  ) async {
    for (final accessFields in const <Map<String, dynamic>>[
      {'is_founder': true},
      {'is_admin': true},
      {'role': 'founder'},
    ]) {
      final api = ApiService(
        baseUrl: 'http://127.0.0.1:8000',
        client: MockClient((_) async => http.Response('{}', 404)),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: HomeScreen(
            api: api,
            profile: {'id': 1, 'full_name': 'Founder', ...accessFields},
            isDarkMode: false,
            connectionError: null,
            onToggleDarkMode: () {},
            onLogOut: () async {},
          ),
        ),
      );
      await tester.tap(find.byTooltip('Open menu'));
      await tester.pumpAndSettle();
      await tester.drag(find.byType(Drawer), const Offset(0, -500));
      await tester.pumpAndSettle();

      expect(find.text('Developer / Admin Controls'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await api.dispose();
    }
  });

  testWidgets('fits Link Stream label on a narrow screen', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(320, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final api = ApiService(
      baseUrl: 'http://127.0.0.1:8000',
      client: MockClient((_) async => http.Response('{}', 404)),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(
          api: api,
          profile: const {'id': 1, 'full_name': 'Test User'},
          isDarkMode: false,
          connectionError: null,
          onToggleDarkMode: () {},
          onLogOut: () async {},
        ),
      ),
    );

    for (final text in [
      'Link Stream',
      'Connections',
      'Link Clips',
      'Notifications',
      'Link Hub',
    ]) {
      final label = find.text(text);
      expect(label, findsOneWidget);
      final labelBounds = tester.getRect(label);
      expect(labelBounds.left, greaterThanOrEqualTo(0), reason: text);
      expect(labelBounds.right, lessThanOrEqualTo(320), reason: text);
    }
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });

  testWidgets('shows cached conversations while refreshing Link Chat', (
    WidgetTester tester,
  ) async {
    final conversation = {
      'id': 7,
      'full_name': 'Cached Friend',
      'last_message_preview': 'Hello',
    };
    final refreshResponse = Completer<http.Response>();
    var conversationRequests = 0;
    final api = ApiService(
      baseUrl: 'http://127.0.0.1:8000',
      client: MockClient((request) async {
        if (request.url.path == '/login') {
          return http.Response(
            jsonEncode({
              'token': 'conversation-token',
              'user': {'id': 42, 'full_name': 'Test User'},
            }),
            200,
          );
        }
        if (request.url.path == '/conversations') {
          conversationRequests++;
          if (conversationRequests == 1) {
            return http.Response(
              jsonEncode({
                'conversations': [conversation],
              }),
              200,
            );
          }
          return refreshResponse.future;
        }
        if (request.url.path == '/friends') {
          return http.Response(jsonEncode({'friends': []}), 200);
        }
        if (request.url.path == '/active-users') {
          return http.Response(jsonEncode({'users': []}), 200);
        }
        return http.Response(jsonEncode({'detail': 'Not found'}), 404);
      }),
    );
    await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');
    await api.getConversations();

    await tester.pumpWidget(
      MaterialApp(
        home: MessengerScreen(
          api: api,
          profile: const {'id': 42, 'full_name': 'Test User'},
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('Cached Friend'), findsOneWidget);
    expect(conversationRequests, 2);

    refreshResponse.complete(
      http.Response(
        jsonEncode({
          'conversations': [conversation],
        }),
        200,
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });

  testWidgets('shows an empty state instead of an error when refresh fails', (
    WidgetTester tester,
  ) async {
    final failedRefresh = Completer<http.Response>();
    final api = ApiService(
      baseUrl: 'http://127.0.0.1:8000',
      client: MockClient((request) async {
        if (request.url.path == '/login') {
          return http.Response(
            jsonEncode({
              'token': 'conversation-token',
              'user': {'id': 42, 'full_name': 'Test User'},
            }),
            200,
          );
        }
        if (request.url.path == '/conversations') {
          return failedRefresh.future;
        }
        if (request.url.path == '/active-users') {
          return http.Response(jsonEncode({'users': []}), 200);
        }
        return http.Response(jsonEncode({'detail': 'Not found'}), 404);
      }),
    );
    await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');

    await tester.pumpWidget(
      MaterialApp(
        home: MessengerScreen(
          api: api,
          profile: const {'id': 42, 'full_name': 'Test User'},
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('No messages yet.'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('Unable to load conversations'), findsNothing);

    failedRefresh.complete(
      http.Response(
        jsonEncode({'detail': 'Unable to load conversations'}),
        503,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('No messages yet.'), findsOneWidget);
    expect(find.text('Unable to load conversations'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });

  testWidgets('loads all active users in the Active Now tab', (
    WidgetTester tester,
  ) async {
    final api = ApiService(
      baseUrl: 'http://127.0.0.1:8000',
      client: MockClient((request) async {
        if (request.url.path == '/login') {
          return http.Response(
            jsonEncode({
              'token': 'active-token',
              'user': {'id': 42, 'full_name': 'Test User'},
            }),
            200,
          );
        }
        if (request.url.path == '/conversations') {
          return http.Response(jsonEncode({'conversations': []}), 200);
        }
        if (request.url.path == '/active-users') {
          return http.Response(
            jsonEncode({
              'users': [
                {
                  'id': 51,
                  'full_name': 'Active Member',
                  'profile_photo': null,
                  'is_online': true,
                },
              ],
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'detail': 'Not found'}), 404);
      }),
    );
    await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');

    await tester.pumpWidget(
      MaterialApp(
        home: MessengerScreen(
          api: api,
          profile: const {'id': 42, 'full_name': 'Test User'},
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Active Now'));
    await tester.pumpAndSettle();

    expect(find.text('Active Member'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });

  testWidgets('shows home tabs and Help Desk', (WidgetTester tester) async {
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000');
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(
          api: api,
          profile: const {'id': 1, 'full_name': 'Test User'},
          isDarkMode: false,
          connectionError: null,
          onToggleDarkMode: () {},
          onLogOut: () async {},
        ),
      ),
    );

    expect(find.text('Deng Link'), findsOneWidget);
    final homeAppBar = find.byType(AppBar).first;
    expect(
      find.descendant(
        of: homeAppBar,
        matching: find.image(
          const AssetImage('assets/images/logo_monogram.png'),
        ),
      ),
      findsNothing,
    );
    await tester.tap(find.text("What's happening in your world?"));
    await tester.pumpAndSettle();
    expect(find.text('Create Post'), findsOneWidget);
    expect(find.text('Local greetings & phrases'), findsNothing);
    expect(find.byTooltip('Input & keyboard language'), findsOneWidget);
    expect(find.text('Photo/Video'), findsWidgets);
    await tester.tap(find.byType(DropdownButton<String>));
    await tester.pumpAndSettle();
    expect(find.text('Daily Moment'), findsOneWidget);
    expect(find.text('Event'), findsOneWidget);
    await tester.tap(find.text('Daily Moment'));
    await tester.pumpAndSettle();
    Navigator.of(tester.element(find.text('Share a Daily Moment'))).pop();
    await tester.pumpAndSettle();

    await tester.tap(find.text('Connections'));
    await tester.pumpAndSettle();
    expect(find.text('Find Friends'), findsOneWidget);
    expect(find.text('My Friends'), findsWidgets);

    await tester.tap(find.text('Link Hub'));
    await tester.pumpAndSettle();
    expect(find.text('Your Link Hub'), findsOneWidget);
    expect(find.text('Community Circles'), findsOneWidget);
    final hubList = find.descendant(
      of: find.byType(LinkHubTab),
      matching: find.byType(ListView),
    );
    await tester.drag(hubList, const Offset(0, -520));
    await tester.pumpAndSettle();
    expect(find.text('Local Market'), findsOneWidget);
    await tester.drag(hubList, const Offset(0, -520));
    await tester.pumpAndSettle();
    expect(find.text('Saved Vault'), findsOneWidget);

    await tester.tap(find.byTooltip('Open menu'));
    await tester.pumpAndSettle();
    expect(find.text('Saved Vault'), findsWidgets);
    expect(find.text('My Chronicle'), findsWidgets);
    expect(find.text('Connections'), findsWidgets);
    expect(find.text('Link Clips'), findsWidgets);
    expect(find.text('Creator Display'), findsOneWidget);
    expect(find.text('Language & South Sudanese Keyboard'), findsOneWidget);
    await tester.tap(find.text('Settings & Privacy').first);
    await tester.pumpAndSettle();
    expect(find.text('Deng Link'), findsOneWidget);
    expect(find.text('Your Deng Link Profile'), findsOneWidget);
    final settingsList = find.byType(ListView).last;
    final settingsScrollable = find.descendant(
      of: settingsList,
      matching: find.byType(Scrollable),
    );
    await tester.scrollUntilVisible(
      find.text('Feed & Stream Preferences'),
      300,
      scrollable: settingsScrollable,
    );
    expect(find.text('Feed & Stream Preferences'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Audience & Shield'),
      300,
      scrollable: settingsScrollable,
    );
    expect(find.text('Audience & Shield'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Creator & Partner Studio'),
      300,
      scrollable: settingsScrollable,
    );
    expect(find.text('Creator & Partner Studio'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Deng Link Charter & Help'),
      300,
      scrollable: settingsScrollable,
    );
    expect(find.text('Deng Link Charter & Help'), findsOneWidget);

    final helpDesk = find.text('Help Desk');
    await tester.ensureVisible(helpDesk);
    await tester.pumpAndSettle();
    await tester.tap(helpDesk);
    await tester.pumpAndSettle();

    expect(find.text('Account & Password Reset'), findsWidgets);
    expect(find.text('Verification Badge'), findsWidgets);
    expect(find.text('Send Support Ticket'), findsWidgets);

    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });

  testWidgets('shows Quick Hub tools in the top-right menu', (
    WidgetTester tester,
  ) async {
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000');
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(
          api: api,
          profile: const {'id': 1, 'full_name': 'Test User'},
          isDarkMode: false,
          connectionError: null,
          onToggleDarkMode: () {},
          onLogOut: () async {},
        ),
      ),
    );

    await tester.tap(find.byTooltip('Deng Link Quick Hub'));
    await tester.pumpAndSettle();
    expect(find.text('Saved Vault'), findsOneWidget);
    expect(find.text('Juba & Diaspora Community Events'), findsOneWidget);
    expect(find.text('Marketplace / Classifieds'), findsOneWidget);
    expect(find.text('Polls & Community Pulse'), findsOneWidget);
    expect(find.text('South Sudan Weather & Exchange Rates'), findsOneWidget);
    expect(find.text('Invite Friends to Deng Link'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });

  testWidgets('opens My Chronicle from the left drawer profile card', (
    WidgetTester tester,
  ) async {
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000');
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(
          api: api,
          profile: const {'id': 1, 'full_name': 'Test User'},
          isDarkMode: false,
          connectionError: null,
          onToggleDarkMode: () {},
          onLogOut: () async {},
        ),
      ),
    );

    await tester.tap(find.byTooltip('Open menu'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(Drawer),
        matching: find.text('Test User'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('My Chronicle'), findsWidgets);
    expect(find.text('Edit Profile'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });

  testWidgets('returns from My Chronicle to an interactive home screen', (
    WidgetTester tester,
  ) async {
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000');
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(
          api: api,
          profile: const {'id': 1, 'full_name': 'Test User'},
          isDarkMode: false,
          connectionError: null,
          onToggleDarkMode: () {},
          onLogOut: () async {},
        ),
      ),
    );

    await tester.tap(find.byTooltip('Open menu'));
    await tester.pumpAndSettle();
    await tester.tap(
      find
          .descendant(
            of: find.byType(Drawer),
            matching: find.text('My Chronicle'),
          )
          .last,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(BackButton).first);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Deng Link Quick Hub'));
    await tester.pumpAndSettle();
    expect(find.text('Invite Friends to Deng Link'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });

  testWidgets('opens the dedicated Live Studio from the feed composer', (
    WidgetTester tester,
  ) async {
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000');
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(
          api: api,
          profile: const {'id': 1, 'full_name': 'Test User'},
          isDarkMode: false,
          connectionError: null,
          onToggleDarkMode: () {},
          onLogOut: () async {},
        ),
      ),
    );

    await tester.tap(find.text('Go Live').first);
    await tester.pumpAndSettle();

    expect(find.text('Live Studio'), findsOneWidget);
    expect(find.text('Start Live Stream'), findsOneWidget);
    expect(find.text('Flip camera'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });

  testWidgets('shows a clean empty first-time chat', (
    WidgetTester tester,
  ) async {
    final client = MockClient((request) async {
      if (request.url.path == '/login') {
        return http.Response(
          jsonEncode({
            'token': 'member-token',
            'user': {'id': 10, 'full_name': 'Member'},
          }),
          200,
        );
      }
      if (request.url.path == '/messages/11' && request.method == 'GET') {
        return http.Response(jsonEncode({'messages': []}), 200);
      }
      if (request.url.path == '/messages/11/settings' &&
          request.method == 'GET') {
        return http.Response(
          jsonEncode({
            'settings': {
              'read_receipts': true,
              'typing_indicator': true,
              'pin_messages': true,
              'auto_save_photos': false,
              'restricted': false,
              'biometric_unlock': false,
              'pinned_message_ids': [],
            },
            'has_chat_lock': false,
          }),
          200,
        );
      }
      if (request.url.path == '/messages/11/timer' && request.method == 'GET') {
        return http.Response(jsonEncode({'duration_seconds': null}), 200);
      }
      if (request.url.path == '/messages/11/read' && request.method == 'POST') {
        return http.Response(jsonEncode({'read_count': 0}), 200);
      }
      return http.Response('Not found', 404);
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);
    await api.logIn(phoneOrEmail: 'member@example.test', password: 'pass');

    await tester.pumpWidget(
      MaterialApp(
        home: ChatScreen(
          api: api,
          currentUserId: 10,
          friend: const {'id': 11, 'full_name': 'Friend'},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Say hello to start chatting.'), findsOneWidget);
    expect(find.text('Unable to load messages'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });

  testWidgets('opens cached chat at the newest message when offline', (
    WidgetTester tester,
  ) async {
    final settings = {
      'settings': {
        'read_receipts': true,
        'typing_indicator': true,
        'pin_messages': true,
        'auto_save_photos': false,
        'restricted': false,
        'biometric_unlock': false,
        'pinned_message_ids': <int>[],
      },
      'has_chat_lock': false,
    };
    final messages = List<Map<String, dynamic>>.generate(
      40,
      (index) => {
        'id': index + 1,
        'sender_id': 10,
        'recipient_id': 11,
        'message_type': 'text',
        'content': 'Cached chat message $index',
        'created_at': '2026-12-19T10:00:00Z',
      },
    );
    final client = MockClient((request) async {
      if (request.url.path == '/login') {
        return http.Response(
          jsonEncode({
            'token': 'cached-chat-token',
            'user': {'id': 10, 'full_name': 'Member'},
          }),
          200,
        );
      }
      if (request.url.path == '/messages/11/settings') {
        return http.Response(jsonEncode(settings), 200);
      }
      if (request.url.path == '/messages/11') {
        return http.Response('Offline', 503);
      }
      return http.Response('Not found', 404);
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);
    await api.logIn(phoneOrEmail: 'member@example.test', password: 'pass');
    await api.getChatSettings(11);
    await api.cacheMessagesFor(11, messages);

    await tester.pumpWidget(
      MaterialApp(
        home: ChatScreen(
          api: api,
          currentUserId: 10,
          friend: const {'id': 11, 'full_name': 'Friend'},
        ),
      ),
    );
    await tester.pumpAndSettle();

    final listView = tester.widget<ListView>(find.byType(ListView));
    final position = listView.controller!.position;
    expect(position.pixels, closeTo(position.maxScrollExtent, 1));
    expect(find.text('Cached chat message 39'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });

  testWidgets('About stacks the wordmark and opens the Service Desk form', (
    WidgetTester tester,
  ) async {
    final api = ApiService(
      baseUrl: 'http://127.0.0.1:8000',
      client: MockClient((request) async {
        if (request.url.path == '/app-version') {
          return http.Response(
            jsonEncode({
              'latest_version': '1.3.0',
              'about_text': 'A live Deng Link about message.',
              'download_url': 'https://github.com',
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'detail': 'Not found'}), 404);
      }),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: SettingsScreen(
          api: api,
          profile: const {'id': 10, 'full_name': 'Member'},
          isDarkMode: false,
          onToggleDarkMode: () {},
          onProfileUpdated: (_) {},
          initialSection: 'About Deng Link',
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('v1.3.0'), findsOneWidget);
    expect(find.text('A live Deng Link about message.'), findsOneWidget);
    final logo = find.image(
      const AssetImage('assets/images/logo_monogram.png'),
    );
    final wordmark = find.text('Deng Link');
    expect(logo, findsOneWidget);
    expect(
      tester.getTopLeft(wordmark).dy,
      greaterThan(tester.getTopLeft(logo).dy),
    );
    expect(find.text('Founder & Lead Developer'), findsOneWidget);

    await tester.tap(find.text('Deng Link Service Desk').first);
    await tester.pumpAndSettle();
    expect(find.text('Send Support Ticket'), findsWidgets);
    final contactLabel = find.text('Contact information').last;
    final contactField = find.ancestor(
      of: contactLabel,
      matching: find.byType(TextFormField),
    );
    expect(
      tester.widget<TextFormField>(contactField.first).controller!.text,
      isEmpty,
    );
    final contactDecoration = tester.widget<InputDecorator>(
      find
          .ancestor(of: contactLabel, matching: find.byType(InputDecorator))
          .first,
    );
    expect(
      contactDecoration.decoration.hintText,
      'Your phone or email (optional)',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await api.dispose();
  });
}
