import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as image;
import 'package:mobile_app/services/api_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('uses the production backend URL by default', () async {
    final api = ApiService.forCurrentPlatform();

    expect(api.baseUrl, 'https://deng-link-api.onrender.com');
    await api.dispose();
  });

  test('restores a persisted token and clears it on explicit logout', () async {
    final client = MockClient((request) async {
      if (request.url.path == '/login') {
        return http.Response(
          jsonEncode({
            'token': 'saved-token',
            'user': {'id': 42, 'full_name': 'Test User'},
          }),
          200,
        );
      }
      if (request.url.path == '/me') {
        expect(request.headers['Authorization'], 'Bearer saved-token');
        return http.Response(
          jsonEncode({'id': 42, 'full_name': 'Test User'}),
          200,
        );
      }
      if (request.url.path == '/me/logout') {
        expect(request.headers['Authorization'], 'Bearer saved-token');
        return http.Response(jsonEncode({'status': 'logged_out'}), 200);
      }
      return http.Response('Not found', 404);
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);
    await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');
    expect(api.cachedUserProfile?['id'], 42);
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getString('deng_link_user_profile_v1'), isNotNull);

    final restoredApi = ApiService(
      baseUrl: 'http://127.0.0.1:8000',
      client: client,
    );
    await restoredApi.restoreSession();
    expect(restoredApi.isAuthenticated, isTrue);
    expect(restoredApi.cachedUserProfile?['full_name'], 'Test User');
    expect((await restoredApi.getCurrentUser())['id'], 42);

    await restoredApi.logOut();
    expect(restoredApi.isAuthenticated, isFalse);
    expect(preferences.getString('deng_link_auth_token_v1'), isNull);
    expect(preferences.getString('deng_link_user_profile_v1'), isNull);
    await api.dispose();
    await restoredApi.dispose();
  });

  test('refreshes an expired token and retries the original API request', () async {
    var profileRequests = 0;
    final client = MockClient((request) async {
      if (request.url.path == '/login') {
        return http.Response(
          jsonEncode({
            'token': 'old-token',
            'user': {'id': 42, 'full_name': 'Test User'},
          }),
          200,
        );
      }
      if (request.url.path == '/me' && profileRequests++ == 0) {
        expect(request.headers['Authorization'], 'Bearer old-token');
        return http.Response(
          jsonEncode({'detail': 'Invalid or expired token'}),
          401,
        );
      }
      if (request.url.path == '/auth/refresh') {
        expect(request.headers['Authorization'], 'Bearer old-token');
        return http.Response(jsonEncode({'token': 'new-token'}), 200);
      }
      if (request.url.path == '/me') {
        expect(request.headers['Authorization'], 'Bearer new-token');
        return http.Response(
          jsonEncode({'id': 42, 'full_name': 'Test User'}),
          200,
        );
      }
      return http.Response('Not found', 404);
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);
    await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');

    expect((await api.getCurrentUser())['id'], 42);
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getString('deng_link_auth_token_v1'), 'new-token');
    await api.dispose();
  });

  test(
    'persists friends, notifications, feeds and profile snapshots',
    () async {
      final friend = {'id': 7, 'full_name': 'Friend'};
      final post = {'id': 101, 'content': 'Cached feed post'};
      final profile = {
        'id': 8,
        'full_name': 'Cached profile',
        'phone': '+21190000000',
        'email': 'profile@example.test',
      };
      final client = MockClient((request) async {
        if (request.url.path == '/login') {
          return http.Response(
            jsonEncode({
              'token': 'cache-token',
              'user': {'id': 42, 'full_name': 'Test User'},
            }),
            200,
          );
        }
        if (request.url.path == '/posts') {
          return http.Response(
            jsonEncode({
              'posts': [post],
            }),
            200,
          );
        }
        if (request.url.path == '/friends') {
          return http.Response(
            jsonEncode({
              'friends': [friend],
            }),
            200,
          );
        }
        if (request.url.path == '/notifications') {
          return http.Response(
            jsonEncode({
              'notifications': [
                {'id': 5, 'detail': 'Cached alert'},
              ],
              'unread_count': 1,
            }),
            200,
          );
        }
        if (request.url.path == '/profiles/8') {
          return http.Response(jsonEncode(profile), 200);
        }
        return http.Response('Not found', 404);
      });
      final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);
      await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');
      await api.getPosts(postType: 'post');
      await api.getFriends();
      await api.getNotifications();
      await api.getProfile(8);

      final restoredApi = ApiService(
        baseUrl: 'http://127.0.0.1:8000',
        client: MockClient((_) async => http.Response('Offline', 503)),
      );
      await restoredApi.restoreSession();
      expect(restoredApi.cachedPostsFor(postType: 'post'), [post]);
      expect(restoredApi.cachedFriends, [friend]);
      expect(restoredApi.cachedNotifications?['unread_count'], 1);
      expect(restoredApi.cachedProfileFor(8), {
        'id': 8,
        'full_name': 'Cached profile',
      });

      await api.dispose();
      await restoredApi.dispose();
    },
  );

  test('caches conversations per restored user', () async {
    final conversation = {
      'id': 7,
      'full_name': 'Cached Conversation',
      'last_message_preview': 'Hello',
      'last_message_at': '2026-05-02T12:00:00',
    };
    final olderConversation = {
      'id': 8,
      'full_name': 'Older Conversation',
      'last_message_preview': 'Earlier',
      'last_message_at': '2026-05-01T12:00:00',
    };
    var conversationRequests = 0;
    final client = MockClient((request) async {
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
        return http.Response(
          jsonEncode({
            'conversations': [olderConversation, conversation],
          }),
          200,
        );
      }
      return http.Response('Not found', 404);
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);
    await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');
    final conversations = await api.getConversations();
    expect(conversations.map((item) => item['peer_id']).toList(), [7, 8]);
    expect(conversations.first['peer_name'], 'Cached Conversation');
    expect(conversations.first['last_message'], 'Hello');
    expect(conversations.first['updated_at'], '2026-05-02T12:00:00');
    expect(conversations.first['unread_count'], 0);
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getString('cached_conversations_v1'), isNotNull);

    final restoredApi = ApiService(
      baseUrl: 'http://127.0.0.1:8000',
      client: client,
    );
    await restoredApi.restoreSession();
    expect(await restoredApi.getCachedConversations(), conversations);
    expect(conversationRequests, 1);
    await api.dispose();
    await restoredApi.dispose();
  });

  test('restores cached message threads for immediate chat display', () async {
    final messages = [
      {
        'id': 101,
        'sender_id': 42,
        'recipient_id': 7,
        'content': 'Cached message',
        'created_at': '2026-05-02T12:00:00Z',
      },
    ];
    final client = MockClient((request) async {
      if (request.url.path == '/login') {
        return http.Response(
          jsonEncode({
            'token': 'message-cache-token',
            'user': {'id': 42, 'full_name': 'Test User'},
          }),
          200,
        );
      }
      if (request.url.path == '/conversations') {
        return http.Response(
          jsonEncode({
            'conversations': [
              {'id': 7, 'full_name': 'Friend'},
            ],
          }),
          200,
        );
      }
      if (request.url.path == '/messages/7') {
        return http.Response(jsonEncode({'messages': messages}), 200);
      }
      return http.Response('Not found', 404);
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);
    await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');
    await api.getConversations();
    await api.getMessages(7);

    final restoredApi = ApiService(
      baseUrl: 'http://127.0.0.1:8000',
      client: client,
    );
    await restoredApi.restoreSession();

    expect(restoredApi.cachedMessagesFor(7), messages);
    await api.dispose();
    await restoredApi.dispose();
  });

  test('returns a cached duration for newly sent voice notes', () async {
    final audioBytes = Uint8List(44 + 44100 * 2 * 3);
    final client = MockClient((request) async {
      if (request.url.path == '/login') {
        return http.Response(
          jsonEncode({
            'token': 'voice-cache-token',
            'user': {'id': 42, 'full_name': 'Test User'},
          }),
          200,
        );
      }
      if (request.url.path == '/messages/voice') {
        expect(request.method, 'POST');
        return http.Response(
          jsonEncode({'id': 88, 'message_type': 'voice'}),
          201,
        );
      }
      return http.Response('Not found', 404);
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);
    await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');
    final message = await api.sendVoiceMessage(7, audioBytes);

    expect(message['duration_seconds'], 3);
    await api.dispose();
  });

  test('loads active users from the active-users endpoint', () async {
    final user = {
      'id': 51,
      'full_name': 'Active User',
      'profile_photo': '/media/active',
      'is_online': true,
    };
    final client = MockClient((request) async {
      if (request.url.path == '/login') {
        return http.Response(
          jsonEncode({
            'token': 'active-token',
            'user': {'id': 42, 'full_name': 'Test User'},
          }),
          200,
        );
      }
      expect(request.url.path, '/active-users');
      expect(request.headers['Authorization'], 'Bearer active-token');
      return http.Response(
        jsonEncode({
          'users': [user],
        }),
        200,
      );
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);
    await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');

    expect(await api.getActiveUsers(), [user]);

    await api.dispose();
  });

  test('fetches app version without authentication', () async {
    final client = MockClient((request) async {
      expect(request.url.path, '/app-version');
      expect(request.headers.containsKey('Authorization'), isFalse);
      return http.Response(
        jsonEncode({
          'latest_version': '1.1.0',
          'about_text': 'About Deng Link',
          'download_url': 'https://github.com',
          'apk_url': 'https://github.com',
          'release_notes': 'Bug fixes and improvements.',
          'release_id': '23',
          'published_at': '2026-05-01T12:00:00Z',
          'privacy_policy_text': 'Privacy text',
          'terms_text': 'Terms text',
        }),
        200,
      );
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);

    expect(await api.getAppVersion(), {
      'latest_version': '1.1.0',
      'about_text': 'About Deng Link',
      'download_url': 'https://github.com',
      'apk_url': 'https://github.com',
      'release_notes': 'Bug fixes and improvements.',
      'release_id': '23',
      'published_at': '2026-05-01T12:00:00Z',
      'privacy_policy_text': 'Privacy text',
      'terms_text': 'Terms text',
    });
    await api.dispose();
  });

  test('uses the cached app version when the network is unavailable', () async {
    final appInfo = {
      'latest_version': '1.2.0',
      'about_text': 'About Deng Link',
      'download_url': 'https://github.com/example.apk',
      'apk_url': 'https://github.com/example.apk',
      'release_notes': 'Release notes',
      'release_id': '42',
      'published_at': '2026-06-01T00:00:00Z',
      'privacy_policy_text': 'Privacy text',
      'terms_text': 'Terms text',
    };
    final onlineApi = ApiService(
      baseUrl: 'http://127.0.0.1:8000',
      client: MockClient((_) async => http.Response(jsonEncode(appInfo), 200)),
    );
    expect(await onlineApi.getAppVersion(), appInfo);
    await onlineApi.dispose();

    final offlineApi = ApiService(
      baseUrl: 'http://127.0.0.1:8000',
      client: MockClient((_) async => http.Response('Unavailable', 503)),
    );
    expect(await offlineApi.getAppVersion(), appInfo);
    await offlineApi.dispose();
  });

  test('submits birthday requests with the uploaded ID attachment', () async {
    final client = MockClient((request) async {
      if (request.url.path == '/login') {
        return http.Response(
          jsonEncode({
            'token': 'test-token',
            'user': {'id': 42, 'full_name': 'Test User'},
          }),
          200,
        );
      }
      expect(request.url.path, '/me/birthday-change-request');
      expect(request.method, 'POST');
      expect(request.headers['Authorization'], 'Bearer test-token');
      expect(
        request.headers['content-type'],
        startsWith('multipart/form-data; boundary='),
      );
      expect(request.body, contains('name="requested_birthday"'));
      expect(request.body, contains('2000-01-02'));
      expect(request.body, contains('name="reason"'));
      expect(request.body, contains('My recorded date is incorrect.'));
      expect(request.body, contains('name="attachment"'));
      expect(request.body, contains('filename="identity.pdf"'));
      return http.Response(jsonEncode({'ticket_id': 9, 'status': 'open'}), 201);
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);
    await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');

    final result = await api.requestBirthdayChange(
      requestedBirthday: DateTime(2000, 1, 2),
      reason: 'My recorded date is incorrect.',
      attachment: Uint8List.fromList('%PDF-test'.codeUnits),
      attachmentName: 'identity.pdf',
    );

    expect(result, {'ticket_id': 9, 'status': 'open'});
    await api.dispose();
  });

  test('requests authenticated ICE server configuration', () async {
    final client = MockClient((request) async {
      if (request.url.path == '/login') {
        return http.Response(
          jsonEncode({
            'token': 'test-token',
            'user': {'id': 42, 'full_name': 'Test User'},
          }),
          200,
        );
      }
      if (request.url.path == '/calls/ice-servers') {
        expect(request.headers['Authorization'], 'Bearer test-token');
        return http.Response(
          jsonEncode({
            'ice_servers': [
              {'urls': 'stun:stun.example.test:3478'},
            ],
          }),
          200,
        );
      }
      if (request.url.path == '/me/photos') {
        expect(request.method, 'POST');
        expect(request.headers['Authorization'], 'Bearer test-token');
        return http.Response(
          jsonEncode({'id': 42, 'profile_photo': '/uploads/avatar.jpg'}),
          200,
        );
      }
      if (request.url.path == '/me/avatar') {
        expect(request.method, 'POST');
        expect(request.headers['Authorization'], 'Bearer test-token');
        expect(
          request.headers['content-type'],
          startsWith('multipart/form-data; boundary='),
        );
        expect(
          String.fromCharCodes(request.bodyBytes),
          contains('name="profile_photo"'),
        );
        return http.Response(
          jsonEncode({'id': 42, 'profile_photo': '/media/profile-photo'}),
          200,
        );
      }
      return http.Response('Not found', 404);
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);

    await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');
    final iceServers = await api.getCallIceServers();

    expect(iceServers, [
      {'urls': 'stun:stun.example.test:3478'},
    ]);
    final profile = await api.uploadPhotos(
      profilePhoto: Uint8List.fromList(
        image.encodePng(image.Image(width: 1, height: 1)),
      ),
      profilePhotoName: 'avatar.png',
    );
    expect(profile['profile_photo'], '/uploads/avatar.jpg');
    final avatar = await api.uploadAvatar(
      profilePhoto: Uint8List.fromList(
        image.encodePng(image.Image(width: 1, height: 1)),
      ),
      profilePhotoName: 'avatar.png',
    );
    expect(avatar['profile_photo'], '/media/profile-photo');
    await api.dispose();
  });

  test('uses authenticated Link Hub and Connections endpoints', () async {
    final client = MockClient((request) async {
      if (request.url.path == '/login') {
        return http.Response(
          jsonEncode({
            'token': 'test-token',
            'user': {'id': 42, 'full_name': 'Test User'},
          }),
          200,
        );
      }
      expect(request.headers['Authorization'], 'Bearer test-token');
      if (request.url.path == '/saved-posts') {
        return http.Response(jsonEncode({'posts': []}), 200);
      }
      if (request.url.path == '/posts/23/save') {
        expect(request.method, 'POST');
        return http.Response(jsonEncode({'post_id': 23, 'saved': true}), 200);
      }
      if (request.url.path == '/conversations') {
        return http.Response(jsonEncode({'conversations': []}), 200);
      }
      if (request.url.path == '/connections/suggestions') {
        return http.Response(jsonEncode({'users': []}), 200);
      }
      if (request.url.path == '/connections/requests') {
        return http.Response(jsonEncode({'requests': []}), 200);
      }
      if (request.url.path == '/connections/request/19') {
        expect(request.method, 'POST');
        return http.Response(
          jsonEncode({'request_id': 19, 'status': 'pending'}),
          201,
        );
      }
      if (request.url.path == '/connections/accept/20') {
        expect(request.method, 'POST');
        return http.Response(
          jsonEncode({'request_id': 20, 'status': 'accepted'}),
          200,
        );
      }
      if (request.url.path == '/connections/decline/17') {
        expect(request.method, 'POST');
        return http.Response(
          jsonEncode({'request_id': 17, 'status': 'declined'}),
          200,
        );
      }
      if (request.url.path == '/friends/18') {
        expect(request.method, 'DELETE');
        return http.Response(
          jsonEncode({'removed': true, 'friend_id': 18}),
          200,
        );
      }
      return http.Response('Not found', 404);
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);

    await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');

    expect(await api.getSavedPosts(), isEmpty);
    expect((await api.toggleSavedPost(23))['saved'], isTrue);
    expect(await api.getConversations(), isEmpty);
    expect(await api.getConnectionSuggestions(), isEmpty);
    expect(await api.getFriendRequests(), isEmpty);
    expect((await api.sendFriendRequest(19))['status'], 'pending');
    expect((await api.acceptFriendRequest(20))['status'], 'accepted');
    expect((await api.declineFriendRequest(17))['status'], 'declined');
    expect((await api.removeFriend(18))['removed'], isTrue);
    await api.dispose();
  });

  test('uses authenticated Quick Hub community endpoints', () async {
    final client = MockClient((request) async {
      if (request.url.path == '/login') {
        return http.Response(
          jsonEncode({
            'token': 'test-token',
            'user': {'id': 42, 'full_name': 'Test User'},
          }),
          200,
        );
      }
      expect(request.headers['Authorization'], 'Bearer test-token');
      if (request.url.path == '/community/events') {
        if (request.method == 'GET') {
          return http.Response(jsonEncode({'events': []}), 200);
        }
        expect(jsonDecode(request.body), {
          'title': 'Juba gathering',
          'description': 'Community meetup',
          'location': 'Juba',
          'starts_at': '2025-01-01T12:00:00.000Z',
        });
        return http.Response(jsonEncode({'id': 4}), 201);
      }
      if (request.url.path == '/community/events/4/rsvp') {
        expect(request.method, 'POST');
        expect(jsonDecode(request.body), {'status': 'going'});
        return http.Response(jsonEncode({'status': 'going'}), 200);
      }
      if (request.url.path == '/community/listings') {
        if (request.method == 'GET') {
          return http.Response(jsonEncode({'listings': []}), 200);
        }
        expect(jsonDecode(request.body), {
          'title': 'Bicycle',
          'description': 'Used bicycle',
          'category': 'items',
          'price': 100.0,
          'currency': 'USD',
          'location': 'Juba',
        });
        return http.Response(jsonEncode({'id': 5}), 201);
      }
      if (request.url.path == '/community/polls') {
        if (request.method == 'GET') {
          return http.Response(jsonEncode({'polls': []}), 200);
        }
        expect(jsonDecode(request.body), {
          'question': 'Community meeting?',
          'options': ['Friday', 'Saturday'],
        });
        return http.Response(jsonEncode({'id': 6}), 201);
      }
      if (request.url.path == '/community/polls/6/vote') {
        expect(request.method, 'POST');
        expect(jsonDecode(request.body), {'option_id': 9});
        return http.Response(jsonEncode({'voted': true}), 200);
      }
      if (request.url.path == '/community/exchange-rate') {
        return http.Response(jsonEncode({'configured': false}), 200);
      }
      return http.Response('Not found', 404);
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);

    await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');
    expect(await api.getCommunityEvents(), isEmpty);
    expect(
      (await api.createCommunityEvent(
        title: 'Juba gathering',
        description: 'Community meetup',
        location: 'Juba',
        startsAt: DateTime.utc(2025, 1, 1, 12),
      ))['id'],
      4,
    );
    expect((await api.rsvpCommunityEvent(4, 'going'))['status'], 'going');
    expect(await api.getMarketplaceListings(), isEmpty);
    expect(
      (await api.createMarketplaceListing(
        title: 'Bicycle',
        description: 'Used bicycle',
        category: 'items',
        price: 100,
        currency: 'USD',
        location: 'Juba',
      ))['id'],
      5,
    );
    expect(await api.getCommunityPolls(), isEmpty);
    expect(
      (await api.createCommunityPoll(
        question: 'Community meeting?',
        options: ['Friday', 'Saturday'],
      ))['id'],
      6,
    );
    expect((await api.voteOnCommunityPoll(6, 9))['voted'], isTrue);
    expect((await api.getSspExchangeRate())['configured'], isFalse);
    await api.dispose();
  });

  test('updates Chronicle post audience and pin state', () async {
    final client = MockClient((request) async {
      if (request.url.path == '/login') {
        return http.Response(
          jsonEncode({
            'token': 'test-token',
            'user': {'id': 42, 'full_name': 'Test User'},
          }),
          200,
        );
      }
      expect(request.headers['Authorization'], 'Bearer test-token');
      if (request.url.path == '/me/logout') {
        return http.Response(jsonEncode({'status': 'logged_out'}), 200);
      }
      expect(request.method, 'PUT');
      if (request.url.path == '/posts/23/audience') {
        expect(jsonDecode(request.body), {'audience': 'connections'});
        return http.Response(
          jsonEncode({'id': 23, 'audience': 'connections'}),
          200,
        );
      }
      if (request.url.path == '/posts/23/pin') {
        expect(jsonDecode(request.body), {'pinned': true});
        return http.Response(jsonEncode({'id': 23, 'is_pinned': true}), 200);
      }
      return http.Response('Not found', 404);
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);

    await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');
    expect(
      (await api.setPostAudience(23, 'connections'))['audience'],
      'connections',
    );
    expect((await api.setPostPinned(23, true))['is_pinned'], isTrue);
    await api.dispose();
  });

  test('submits authenticated support tickets', () async {
    final client = MockClient((request) async {
      if (request.url.path == '/login') {
        return http.Response(
          jsonEncode({
            'token': 'test-token',
            'user': {'id': 42, 'full_name': 'Test User'},
          }),
          200,
        );
      }
      if (request.url.path == '/me/logout') {
        return http.Response(jsonEncode({'status': 'logged_out'}), 200);
      }
      expect(request.url.path, '/support/tickets');
      expect(request.method, 'POST');
      expect(request.headers['Authorization'], 'Bearer test-token');
      expect(jsonDecode(request.body), {
        'contact': 'test@example.test',
        'subject': 'Account & Password Reset: Sign-in help',
        'message': 'I cannot sign in to my account.',
      });
      return http.Response(
        jsonEncode({'ticket_id': 31, 'status': 'received'}),
        201,
      );
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);

    await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');
    final ticket = await api.submitSupportRequest(
      contact: 'test@example.test',
      subject: 'Account & Password Reset: Sign-in help',
      message: 'I cannot sign in to my account.',
    );
    expect(ticket, {'ticket_id': 31, 'status': 'received'});
    await api.dispose();
  });

  test('registers a named account with optional address details', () async {
    final client = MockClient((request) async {
      if (request.url.path == '/me/logout') {
        return http.Response(jsonEncode({'status': 'logged_out'}), 200);
      }
      expect(request.url.path, '/register');
      expect(jsonDecode(request.body), {
        'full_name': 'Deng Madut Diing',
        'phone_or_email': 'deng@example.test',
        'password': 'password-123',
        'dob': '1990-01-02',
        'address': 'Block 4',
        'city': 'Juba',
        'country': 'South Sudan',
      });
      return http.Response(
        jsonEncode({
          'token': 'registered-token',
          'user': {'id': 42, 'full_name': 'Deng Madut Diing'},
        }),
        201,
      );
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);

    final profile = await api.register(
      fullName: 'Deng Madut Diing',
      phoneOrEmail: 'deng@example.test',
      password: 'password-123',
      dob: '1990-01-02',
      address: 'Block 4',
      city: 'Juba',
      country: 'South Sudan',
    );

    expect(profile['full_name'], 'Deng Madut Diing');
    expect(api.isAuthenticated, isTrue);
    await api.dispose();
  });

  test('registers with an email when no phone is supplied', () async {
    final client = MockClient((request) async {
      expect(request.url.path, '/register');
      expect(jsonDecode(request.body), {
        'full_name': 'Email Member',
        'email': 'email@example.test',
        'password': 'password-123',
        'dob': '1995-03-04',
        'address': '',
        'city': '',
        'country': '',
      });
      return http.Response(
        jsonEncode({
          'token': 'email-token',
          'user': {'id': 43, 'full_name': 'Email Member'},
        }),
        201,
      );
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);

    final profile = await api.register(
      fullName: 'Email Member',
      email: 'email@example.test',
      password: 'password-123',
      dob: '1995-03-04',
    );

    expect(profile['id'], 43);
    expect(api.isAuthenticated, isTrue);
    expect(api.cachedUserProfile?['id'], 43);
    await api.dispose();
  });

  test('updates missing phone and email on the profile', () async {
    final client = MockClient((request) async {
      if (request.url.path == '/login') {
        return http.Response(
          jsonEncode({
            'token': 'profile-token',
            'user': {'id': 42},
          }),
          200,
        );
      }
      if (request.url.path == '/me' && request.method == 'PUT') {
        expect(request.body, contains('name="phone"'));
        expect(request.body, contains('+211985477772'));
        expect(request.body, contains('name="email"'));
        expect(request.body, contains('member@example.test'));
        return http.Response(
          jsonEncode({
            'id': 42,
            'phone': '+211985477772',
            'email': 'member@example.test',
          }),
          200,
        );
      }
      return http.Response('Not found', 404);
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);
    await api.logIn(phoneOrEmail: 'member@example.test', password: 'password');

    final profile = await api.updateMe(
      phone: '+211985477772',
      email: 'member@example.test',
    );

    expect(profile['phone'], '+211985477772');
    expect(profile['email'], 'member@example.test');
    await api.dispose();
  });

  test('admin service desk lists and updates support tickets', () async {
    final client = MockClient((request) async {
      if (request.url.path == '/login') {
        return http.Response(
          jsonEncode({
            'token': 'admin-token',
            'user': {'id': 42, 'full_name': 'Test Admin'},
          }),
          200,
        );
      }
      expect(request.headers['Authorization'], 'Bearer admin-token');
      if (request.url.path == '/me/logout') {
        return http.Response(jsonEncode({'status': 'logged_out'}), 200);
      }
      if (request.url.path == '/admin/support-tickets' &&
          request.method == 'GET') {
        return http.Response(
          jsonEncode({
            'tickets': [
              {'id': 31, 'status': 'open', 'subject': 'Sign-in help'},
            ],
          }),
          200,
        );
      }
      expect(request.url.path, '/admin/support-tickets/31/reply');
      expect(request.method, 'POST');
      expect(jsonDecode(request.body), {
        'reply': 'Please try resetting your password.',
        'resolved': true,
      });
      return http.Response(
        jsonEncode({'ticket_id': 31, 'status': 'resolved'}),
        200,
      );
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);

    await api.logIn(phoneOrEmail: 'admin@example.test', password: 'password');
    expect((await api.getAdminSupportTickets()).single['id'], 31);
    final result = await api.replyToSupportTicket(
      31,
      reply: 'Please try resetting your password.',
      resolved: true,
    );

    expect(result['status'], 'resolved');
    await api.dispose();
  });

  test('records an authenticated post spread', () async {
    final client = MockClient((request) async {
      if (request.url.path == '/login') {
        return http.Response(
          jsonEncode({
            'token': 'member-token',
            'user': {'id': 42, 'full_name': 'Test Member'},
          }),
          200,
        );
      }
      if (request.url.path == '/me/logout') {
        return http.Response(jsonEncode({'status': 'logged_out'}), 200);
      }
      expect(request.url.path, '/posts/25/share');
      expect(request.method, 'POST');
      expect(request.headers['Authorization'], 'Bearer member-token');
      return http.Response(
        jsonEncode({'post_id': 25, 'spreads_count': 4}),
        201,
      );
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);

    await api.logIn(phoneOrEmail: 'member@example.test', password: 'password');
    final result = await api.recordPostShare(25);

    expect(result['spreads_count'], 4);
    await api.dispose();
  });

  test('uses authenticated post and comment moderation endpoints', () async {
    final client = MockClient((request) async {
      if (request.url.path == '/login') {
        return http.Response(
          jsonEncode({
            'token': 'test-token',
            'user': {'id': 42, 'full_name': 'Test User'},
          }),
          200,
        );
      }
      expect(request.headers['Authorization'], 'Bearer test-token');
      if (request.url.path == '/posts/23/reaction') {
        expect(request.method, 'POST');
        expect(jsonDecode(request.body), {'reaction': 'love'});
        return http.Response(
          jsonEncode({
            'post_id': 23,
            'user_id': 42,
            'reaction': 'love',
            'likes_count': 3,
            'reactions': {'love': 2, 'like': 1},
          }),
          200,
        );
      }
      if (request.url.path == '/comments/61') {
        if (request.method == 'PUT') {
          expect(jsonDecode(request.body), {'content': 'Updated'});
          return http.Response(
            jsonEncode({'id': 61, 'content': 'Updated', 'edited': true}),
            200,
          );
        }
        if (request.method == 'DELETE') {
          return http.Response(
            jsonEncode({
              'deleted': true,
              'comment_id': 61,
              'comments_count': 2,
            }),
            200,
          );
        }
      }
      if (request.url.path == '/posts/23' && request.method == 'DELETE') {
        return http.Response(jsonEncode({'deleted': true, 'post_id': 23}), 200);
      }
      if (request.url.path == '/posts/23' && request.method == 'PUT') {
        expect(
          request.headers['content-type'],
          startsWith('multipart/form-data'),
        );
        expect(request.body, contains('name="content"'));
        expect(request.body, contains('Edited body'));
        expect(request.body, contains('name="mood"'));
        expect(request.body, contains('Coding 🚀'));
        expect(request.body, contains('name="tagged_user_ids"'));
        expect(request.body, contains('[18]'));
        return http.Response(
          jsonEncode({'id': 23, 'content': 'Edited body', 'edited': true}),
          200,
        );
      }
      return http.Response('Not found', 404);
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);

    await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');
    expect((await api.setPostReaction(23, 'love'))['reaction'], 'love');
    expect((await api.updateComment(61, 'Updated'))['edited'], isTrue);
    expect((await api.deleteComment(61))['comments_count'], 2);
    expect(
      (await api.updatePost(
        postId: 23,
        content: 'Edited body',
        mood: 'Coding 🚀',
        taggedUserIds: [18],
      ))['content'],
      'Edited body',
    );
    await api.deletePost(23);
    await api.dispose();
  });

  test('uses authenticated live broadcast and comment endpoints', () async {
    final client = MockClient((request) async {
      if (request.url.path == '/login') {
        return http.Response(
          jsonEncode({
            'token': 'test-token',
            'user': {'id': 42, 'full_name': 'Test User'},
          }),
          200,
        );
      }
      expect(request.headers['Authorization'], 'Bearer test-token');
      if (request.url.path == '/live/active') {
        return http.Response(jsonEncode({'broadcasts': []}), 200);
      }
      if (request.url.path == '/live/start') {
        expect(request.method, 'POST');
        return http.Response(
          jsonEncode({'id': 31, 'host_id': 42, 'viewer_count': 0}),
          201,
        );
      }
      if (request.url.path == '/live/31/comments' && request.method == 'GET') {
        return http.Response(jsonEncode({'comments': []}), 200);
      }
      if (request.url.path == '/live/31/comments' && request.method == 'POST') {
        expect(request.body, jsonEncode({'content': 'Hello live'}));
        return http.Response(
          jsonEncode({'id': 5, 'content': 'Hello live'}),
          201,
        );
      }
      if (request.url.path == '/live/31/end') {
        expect(request.method, 'POST');
        return http.Response(
          jsonEncode({
            'broadcast_id': 31,
            'post': {'id': 90, 'post_type': 'post'},
          }),
          200,
        );
      }
      return http.Response('Not found', 404);
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);

    await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');
    expect(await api.getActiveLiveBroadcasts(), isEmpty);
    expect((await api.startLiveBroadcast())['id'], 31);
    expect(await api.getLiveComments(31), isEmpty);
    expect((await api.addLiveComment(31, 'Hello live'))['id'], 5);
    expect(
      (await api.endLiveBroadcast(
        broadcastId: 31,
        content: 'Live ended',
      ))['post'],
      {'id': 90, 'post_type': 'post'},
    );
    await api.dispose();
  });

  test(
    'password reset requires a verified code and does not sign in',
    () async {
      final client = MockClient((request) async {
        if (request.url.path == '/reset-password/request') {
          expect(jsonDecode(request.body), {
            'phone_or_email': 'member@example.test',
          });
          return http.Response(jsonEncode({'message': 'Code sent'}), 200);
        }
        if (request.url.path == '/reset-password/verify') {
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
        expect(jsonDecode(request.body), {
          'phone_or_email': 'member@example.test',
          'new_password': 'new-password-123',
          'reset_token': 'verified-token',
        });
        return http.Response(
          jsonEncode({'message': 'Password reset successfully'}),
          200,
        );
      });
      final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);

      await api.requestPasswordResetCode(phoneOrEmail: 'member@example.test');
      final token = await api.verifyPasswordResetCode(
        phoneOrEmail: 'member@example.test',
        code: '123456',
      );
      await api.resetPassword(
        phoneOrEmail: 'member@example.test',
        newPassword: 'new-password-123',
        resetToken: token,
      );

      expect(api.isAuthenticated, isFalse);
      await api.dispose();
    },
  );

  test('admin login authenticates through the dedicated endpoint', () async {
    final client = MockClient((request) async {
      if (request.url.path == '/me/logout') {
        expect(request.headers['Authorization'], 'Bearer admin-token');
        return http.Response(jsonEncode({'status': 'logged_out'}), 200);
      }
      expect(request.url.path, '/admin/login');
      expect(request.method, 'POST');
      expect(jsonDecode(request.body), {
        'phone_or_email': 'admin@example.test',
        'password': 'admin-password',
        'developer_secret_key': 'server-only-secret',
      });
      return http.Response(
        jsonEncode({
          'token': 'admin-token',
          'user': {'id': 42, 'full_name': 'Admin', 'is_admin': true},
        }),
        200,
      );
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);

    final profile = await api.adminLogIn(
      phoneOrEmail: 'admin@example.test',
      password: 'admin-password',
      developerSecretKey: 'server-only-secret',
    );

    expect(profile['is_admin'], isTrue);
    expect(api.isAuthenticated, isTrue);
    await api.dispose();
  });

  test(
    'persists account settings, verification, reports, and sessions',
    () async {
      final client = MockClient((request) async {
        if (request.url.path == '/login') {
          return http.Response(
            jsonEncode({
              'token': 'settings-token',
              'user': {'id': 42, 'full_name': 'Test User'},
            }),
            200,
          );
        }
        expect(request.headers['Authorization'], 'Bearer settings-token');
        if (request.url.path == '/me/settings' && request.method == 'GET') {
          return http.Response(jsonEncode({'language': 'English'}), 200);
        }
        if (request.url.path == '/me/settings' && request.method == 'PUT') {
          expect(jsonDecode(request.body), {
            'settings': {'profile_locked': true},
          });
          return http.Response(
            jsonEncode({
              'settings': {'profile_locked': true},
            }),
            200,
          );
        }
        if (request.url.path == '/me/verification') {
          expect(jsonDecode(request.body), {'reason': 'Public figure request'});
          return http.Response(
            jsonEncode({'request_id': 3, 'status': 'pending'}),
            201,
          );
        }
        if (request.url.path == '/me/sessions' && request.method == 'GET') {
          return http.Response(
            jsonEncode({
              'sessions': [
                {'session_id': 'session-1', 'is_current': true},
              ],
            }),
            200,
          );
        }
        if (request.url.path == '/me/sessions/session-2' &&
            request.method == 'DELETE') {
          return http.Response(
            jsonEncode({'session_id': 'session-2', 'status': 'revoked'}),
            200,
          );
        }
        if (request.url.path == '/me/security-alerts') {
          return http.Response(
            jsonEncode({
              'alerts': [
                {'alert_type': 'failed_login', 'detail': 'Failed sign-in'},
              ],
            }),
            200,
          );
        }
        if (request.url.path == '/reports') {
          expect(jsonDecode(request.body), {
            'content_type': 'post',
            'content_id': '25',
            'reason': 'Spam',
            'details': null,
          });
          return http.Response(
            jsonEncode({'report_id': 9, 'status': 'received'}),
            201,
          );
        }
        if (request.url.path == '/me/logout') {
          return http.Response(jsonEncode({'status': 'logged_out'}), 200);
        }
        return http.Response('Not found', 404);
      });
      final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);

      await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');
      expect(await api.getUserSettings(), {'language': 'English'});
      expect(await api.updateUserSettings({'profile_locked': true}), {
        'profile_locked': true,
      });
      expect(
        (await api.requestVerification('Public figure request'))['status'],
        'pending',
      );
      expect((await api.getSessions()).single['session_id'], 'session-1');
      expect(
        (await api.getSecurityAlerts()).single['alert_type'],
        'failed_login',
      );
      await api.revokeSession('session-2');
      expect(
        (await api.submitContentReport(
          contentType: 'post',
          contentId: '25',
          reason: 'Spam',
        ))['report_id'],
        9,
      );
      await api.dispose();
    },
  );

  test('uses authenticated chat timers and admin review endpoints', () async {
    final client = MockClient((request) async {
      if (request.url.path == '/login') {
        return http.Response(
          jsonEncode({
            'token': 'admin-token',
            'user': {'id': 42, 'full_name': 'Test Admin'},
          }),
          200,
        );
      }
      expect(request.headers['Authorization'], 'Bearer admin-token');
      if (request.url.path == '/me' && request.method == 'GET') {
        return http.Response(jsonEncode({'id': 42, 'is_admin': true}), 200);
      }
      if (request.url.path == '/messages/unread-count') {
        return http.Response(jsonEncode({'unread_count': 3}), 200);
      }
      if (request.url.path == '/notifications' && request.method == 'GET') {
        return http.Response(
          jsonEncode({
            'notifications': [
              {'id': 2, 'event_type': 'message'},
            ],
            'unread_count': 1,
          }),
          200,
        );
      }
      if (request.url.path == '/notifications/read' &&
          request.method == 'POST') {
        return http.Response(jsonEncode({'read_count': 1}), 200);
      }
      if (request.url.path == '/messages/18/timer' && request.method == 'GET') {
        return http.Response(jsonEncode({'duration_seconds': 30}), 200);
      }
      if (request.url.path == '/messages/18/timer' && request.method == 'PUT') {
        expect(jsonDecode(request.body), {'duration_seconds': 300});
        return http.Response(jsonEncode({'duration_seconds': 300}), 200);
      }
      if (request.url.path == '/messages/19' && request.method == 'GET') {
        return http.Response(jsonEncode({'messages': []}), 200);
      }
      if (request.url.path == '/messages/18/read' && request.method == 'POST') {
        return http.Response(jsonEncode({'read_count': 0}), 200);
      }
      if (request.url.path == '/messages/24' && request.method == 'DELETE') {
        expect(request.url.queryParameters['action'], 'delete_for_me');
        return http.Response(jsonEncode({'deleted': true}), 200);
      }
      if (request.url.path == '/messages/25' && request.method == 'DELETE') {
        expect(request.url.queryParameters['action'], 'unsend');
        return http.Response(jsonEncode({'deleted': true}), 200);
      }
      if (request.url.path == '/admin/verification-requests') {
        return http.Response(
          jsonEncode({
            'requests': [
              {'id': 7, 'user_id': 9, 'status': 'pending'},
            ],
          }),
          200,
        );
      }
      if (request.url.path == '/admin/verification-requests/7' &&
          request.method == 'PUT') {
        expect(jsonDecode(request.body), {'status': 'approved'});
        return http.Response(
          jsonEncode({'request_id': 7, 'status': 'approved'}),
          200,
        );
      }
      if (request.url.path == '/admin/users' && request.method == 'GET') {
        expect(request.url.queryParameters['search'], 'Member');
        return http.Response(
          jsonEncode({
            'users': [
              {'id': 9, 'is_verified': false, 'is_suspended': false},
            ],
          }),
          200,
        );
      }
      if (request.url.path == '/admin/users/9/status' &&
          request.method == 'PUT') {
        expect(jsonDecode(request.body), {
          'is_verified': true,
          'is_suspended': false,
          'role': 'moderator',
        });
        return http.Response(
          jsonEncode({
            'user_id': 9,
            'is_verified': true,
            'is_suspended': false,
            'role': 'moderator',
          }),
          200,
        );
      }
      if (request.url.path == '/admin/content-reports' &&
          request.method == 'GET') {
        return http.Response(
          jsonEncode({
            'reports': [
              {'id': 12, 'status': 'received'},
            ],
          }),
          200,
        );
      }
      if (request.url.path == '/admin/content-reports/12' &&
          request.method == 'PUT') {
        expect(jsonDecode(request.body), {'status': 'reviewing'});
        return http.Response(
          jsonEncode({'report_id': 12, 'status': 'reviewing'}),
          200,
        );
      }
      if (request.url.path == '/admin/live/13/end' &&
          request.method == 'POST') {
        return http.Response(
          jsonEncode({'broadcast_id': 13, 'status': 'ended'}),
          200,
        );
      }
      if (request.url.path == '/admin/support-tickets/14/birthday-decision' &&
          request.method == 'POST') {
        expect(jsonDecode(request.body), {'approved': true, 'reply': null});
        return http.Response(
          jsonEncode({'ticket_id': 14, 'approved': true}),
          200,
        );
      }
      if (request.url.path == '/admin/global-alerts' &&
          request.method == 'POST') {
        expect(jsonDecode(request.body), {'message': 'Service update'});
        return http.Response(
          jsonEncode({'sent': true, 'recipient_count': 11}),
          200,
        );
      }
      if (request.url.path == '/admin/audit-messages') {
        expect(request.url.queryParameters['limit'], '500');
        return http.Response(
          jsonEncode({
            'messages': [
              {'id': 24, 'is_deleted_by_user': true},
            ],
          }),
          200,
        );
      }
      return http.Response('Not found', 404);
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);

    await api.logIn(phoneOrEmail: 'admin@example.test', password: 'password');
    expect((await api.getCurrentUser())['is_admin'], isTrue);
    expect(await api.getUnreadMessageCount(), 3);
    expect((await api.getNotifications())['unread_count'], 1);
    await api.markNotificationsRead();
    expect(await api.getConversationTimer(18), 30);
    expect(await api.updateConversationTimer(18, 300), 300);
    expect(await api.getMessages(19), isEmpty);
    await api.markMessagesRead(18);
    await api.deleteMessage(24, action: 'delete_for_me');
    await api.deleteMessage(25);
    expect((await api.getAdminVerificationRequests()).single['id'], 7);
    expect(
      (await api.decideVerificationRequest(7, 'approved'))['status'],
      'approved',
    );
    expect((await api.getAdminUsers(search: 'Member')).single['id'], 9);
    final updatedUser = await api.updateAdminUserStatus(
      9,
      isVerified: true,
      isSuspended: false,
      role: 'moderator',
    );
    expect(updatedUser['is_verified'], isTrue);
    expect((await api.getAdminContentReports()).single['id'], 12);
    expect(
      (await api.updateAdminContentReport(12, 'reviewing'))['status'],
      'reviewing',
    );
    expect((await api.endAdminLiveBroadcast(13))['status'], 'ended');
    expect(
      (await api.decideBirthdayChange(14, approved: true))['approved'],
      isTrue,
    );
    expect(
      (await api.sendGlobalAlert(' Service update '))['recipient_count'],
      11,
    );
    expect((await api.getAdminAuditMessages()).single['id'], 24);
    await api.dispose();
  });

  test(
    'uploads a chat attachment through the persistent media endpoint',
    () async {
      final client = MockClient((request) async {
        if (request.url.path == '/login') {
          return http.Response(
            jsonEncode({
              'token': 'media-token',
              'user': {'id': 42, 'full_name': 'Test User'},
            }),
            200,
          );
        }
        expect(request.url.path, '/messages/media');
        expect(request.method, 'POST');
        expect(request.headers['Authorization'], 'Bearer media-token');
        expect(
          request.headers['content-type'],
          startsWith('multipart/form-data; boundary='),
        );
        expect(request.body, contains('name="to_user_id"'));
        expect(request.body, contains('name="media"; filename="photo.jpg"'));
        expect(request.body, contains('name="content"'));
        expect(request.body, contains('photo.jpg'));
        return http.Response(
          jsonEncode({
            'id': 11,
            'message_type': 'media',
            'media_type': 'image/jpeg',
            'media_url': '/media/abc',
          }),
          201,
        );
      });
      final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);
      await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');

      final result = await api.sendMediaMessage(
        18,
        bytes: Uint8List.fromList([1, 2, 3]),
        fileName: 'photo.jpg',
        fileSize: 3,
        content: 'photo.jpg',
      );

      expect(result['media_url'], '/media/abc');
      await api.dispose();
    },
  );

  test('uses HTTP fallback endpoints for call signaling', () async {
    final client = MockClient((request) async {
      if (request.url.path == '/login') {
        return http.Response(
          jsonEncode({
            'token': 'call-token',
            'user': {'id': 42, 'full_name': 'Test User'},
          }),
          200,
        );
      }
      expect(request.headers['Authorization'], 'Bearer call-token');
      if (request.url.path == '/calls/start') {
        expect(request.method, 'POST');
        expect(jsonDecode(request.body), {
          'to_user_id': 18,
          'call_type': 'video',
        });
        return http.Response(jsonEncode({'call_id': 'call-123'}), 201);
      }
      if (request.url.path == '/calls/call-123/signal') {
        expect(jsonDecode(request.body), {
          'action': 'offer',
          'to_user_id': 18,
          'call_type': 'video',
          'sdp': 'offer-sdp',
        });
        return http.Response(jsonEncode({'signal_id': 1}), 201);
      }
      if (request.url.path == '/calls/call-123/answer') {
        expect(jsonDecode(request.body), {'sdp': 'answer-sdp'});
        return http.Response(jsonEncode({'signal_id': 2}), 200);
      }
      if (request.url.path == '/calls/call-123/end') {
        expect(jsonDecode(request.body), {'action': 'hangup'});
        return http.Response(jsonEncode({'status': 'ended'}), 200);
      }
      if (request.url.path == '/calls/incoming') {
        return http.Response(jsonEncode({'calls': []}), 200);
      }
      if (request.url.path == '/calls/call-123/signals') {
        expect(request.url.queryParameters['after_id'], '0');
        return http.Response(jsonEncode({'signals': []}), 200);
      }
      return http.Response('Not found', 404);
    });
    final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);
    await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');

    final call = await api.startCall(18, video: true);
    expect(call['call_id'], 'call-123');
    await api.sendCallSignal(
      'call-123',
      toUserId: 18,
      action: 'offer',
      callType: 'video',
      sdp: 'offer-sdp',
    );
    await api.answerCall('call-123', 'answer-sdp');
    await api.endCall('call-123');
    expect(await api.getIncomingCalls(), isEmpty);
    expect(await api.getCallSignals('call-123'), isEmpty);
    await api.dispose();
  });

  test(
    'saves Blue Tick eligibility and sends selected payment details',
    () async {
      final client = MockClient((request) async {
        if (request.url.path == '/login') {
          return http.Response(
            jsonEncode({
              'token': 'admin-token',
              'user': {'id': 42, 'full_name': 'Test Admin'},
            }),
            200,
          );
        }
        expect(request.headers['Authorization'], 'Bearer admin-token');
        if (request.url.path == '/admin/verification-subscription') {
          expect(request.method, 'PUT');
          expect(jsonDecode(request.body), {
            'usd_price': 12.0,
            'ssp_price': 180000.0,
            'founder_share_percent': 100,
            'minimum_connections': 25,
            'checkout_links': {'Visa': 'https://payments.example.test'},
            'payment_instructions': {
              'm-Gurush': 'Dial *355# and pay {ssp_price} SSP.',
            },
          });
          return http.Response(jsonEncode({'status': 'updated'}), 200);
        }
        expect(
          request.url.path,
          '/admin/verification-requests/7/payment-instructions',
        );
        expect(request.method, 'POST');
        expect(jsonDecode(request.body), {'provider': 'm-Gurush'});
        return http.Response(jsonEncode({'request_id': 7}), 200);
      });
      final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);
      await api.logIn(phoneOrEmail: 'admin@example.test', password: 'password');

      expect(
        (await api.updateVerificationSubscription(
          usdPrice: 12,
          sspPrice: 180000,
          founderSharePercent: 100,
          minimumConnections: 25,
          checkoutLinks: {'Visa': 'https://payments.example.test'},
          paymentInstructions: {
            'm-Gurush': 'Dial *355# and pay {ssp_price} SSP.',
          },
        ))['status'],
        'updated',
      );
      expect(
        (await api.sendVerificationPaymentDetails(
          requestId: 7,
          provider: 'm-Gurush',
        ))['request_id'],
        7,
      );
      await api.dispose();
    },
  );

  test(
    'caches chat lock settings and reports multipart upload progress',
    () async {
      final progress = <double>[];
      final client = MockClient((request) async {
        if (request.url.path == '/login') {
          return http.Response(
            jsonEncode({
              'token': 'chat-cache-token',
              'user': {'id': 42, 'full_name': 'Test User'},
            }),
            200,
          );
        }
        if (request.url.path == '/messages/7/settings') {
          return http.Response(
            jsonEncode({
              'settings': {'read_receipts': true, 'typing_indicator': true},
              'has_chat_lock': false,
            }),
            200,
          );
        }
        if (request.url.path == '/messages/media') {
          expect(
            request.headers['content-type'],
            startsWith('multipart/form-data'),
          );
          return http.Response(
            jsonEncode({
              'id': 81,
              'sender_id': 42,
              'recipient_id': 7,
              'media_url': 'https://media.example.test/clip.mp4',
            }),
            201,
          );
        }
        return http.Response('Not found', 404);
      });
      final api = ApiService(baseUrl: 'http://127.0.0.1:8000', client: client);
      await api.logIn(phoneOrEmail: 'test@example.test', password: 'password');
      await api.getChatSettings(7);
      await api.sendMediaMessage(
        7,
        fileName: 'clip.mp4',
        fileSize: 4,
        bytes: Uint8List.fromList([1, 2, 3, 4]),
        onUploadProgress: progress.add,
      );

      expect(progress, isNotEmpty);
      expect(progress.last, 1);
      final restoredApi = ApiService(
        baseUrl: 'http://127.0.0.1:8000',
        client: MockClient((_) async => http.Response('Offline', 503)),
      );
      await restoredApi.restoreSession();
      expect(restoredApi.cachedChatSettingsFor(7), {
        'settings': {'read_receipts': true, 'typing_indicator': true},
        'has_chat_lock': false,
      });
      await api.dispose();
      await restoredApi.dispose();
    },
  );
}
