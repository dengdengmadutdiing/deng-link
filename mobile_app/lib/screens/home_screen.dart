import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';
import 'package:visibility_detector/visibility_detector.dart';
import 'package:share_plus/share_plus.dart';

import '../l10n/deng_link_strings.dart';
import '../services/api_service.dart';
import 'call_screen.dart';
import 'help_screen.dart';
import 'messenger_screen.dart';
import 'profile_screen.dart';
import 'settings_screen.dart';
import 'link_hub_screen.dart';
import 'live_broadcast_screen.dart';
import 'live_viewer_screen.dart';
import 'community_quick_hub_screen.dart';
import '../widgets/interactive_video_player.dart';
import '../widgets/feed_video_route_observer.dart';
import '../widgets/deng_link_avatar.dart';
import '../widgets/input_language_picker.dart';
import '../utils/date_format.dart';
import '../widgets/emoji_sticker_picker.dart';
import '../utils/media_session.dart';

import '../widgets/responsive_app_frame.dart';

String _safeHomeError(Object error) {
  if (error is ApiException) return error.message;
  return 'Something went wrong. Please try again.';
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    required this.api,
    required this.profile,
    required this.isDarkMode,
    required this.connectionError,
    required this.onToggleDarkMode,
    required this.onLogOut,
    this.onLanguageChanged,
    super.key,
  });

  final ApiService api;
  final Map<String, dynamic> profile;
  final bool isDarkMode;
  final String? connectionError;
  final VoidCallback onToggleDarkMode;
  final Future<void> Function() onLogOut;
  final ValueChanged<String>? onLanguageChanged;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  late final StreamSubscription<Map<String, dynamic>> _eventSubscription;
  final TextEditingController _postController = TextEditingController();
  final TextEditingController _headlineController = TextEditingController();
  final TextEditingController _friendSearchController = TextEditingController();
  final ScrollController _feedScrollController = ScrollController();
  final GlobalKey<RefreshIndicatorState> _feedRefreshKey =
      GlobalKey<RefreshIndicatorState>();
  final List<Map<String, dynamic>> _notifications = [];
  final List<Map<String, dynamic>> _messages = [];
  final Map<String, List<Map<String, dynamic>>> _incomingCallCandidates = {};
  final Set<String> _seenIncomingCalls = {};
  final Set<int> _mutedPostIds = {};
  List<Map<String, dynamic>> _posts = [];
  List<Map<String, dynamic>> _stories = [];
  List<Map<String, dynamic>> _reels = [];
  List<Map<String, dynamic>> _activeLiveBroadcasts = [];
  List<Map<String, dynamic>> _friends = [];
  List<Map<String, dynamic>> _selectedTaggedPeople = [];
  List<Map<String, dynamic>> _friendRequests = [];
  List<Map<String, dynamic>> _suggestedPeople = [];
  List<Map<String, dynamic>> _userSearchResults = [];
  int _selectedTab = 0;
  int _savedLinksRevision = 0;
  int _unreadNotifications = 0;
  int _notificationsRequest = 0;
  Timer? _liveRefreshTimer;
  Timer? _incomingCallPollTimer;
  bool _pollingLiveData = false;
  bool _pollingIncomingCalls = false;
  late bool _isConnected;
  String? _unreadMessagesError;
  Uint8List? _selectedMedia;
  Stream<List<int>>? _selectedMediaStream;
  int? _selectedMediaSize;
  String? _selectedMediaName;
  String _selectedPostType = 'post';
  String? _selectedMood;
  bool _isPosting = false;
  double? _postUploadProgress;
  bool _isLoadingFeed = false;
  bool _isLoadingFriends = false;
  String? _feedError;
  String? _friendsError;
  bool _isSearchingUsers = false;
  int _unreadMessages = 0;
  String? _pendingIncomingCallDialog;

  @override
  void initState() {
    super.initState();
    _isConnected = widget.connectionError == null;
    final cachedPosts =
        [
          ...widget.api.cachedPostsFor(postType: 'post'),
          ...widget.api.cachedPostsFor(postType: 'event'),
        ]..sort(
          (first, second) =>
              '${second['created_at']}'.compareTo('${first['created_at']}'),
        );
    _posts = cachedPosts.map(_withAuthorVerification).toList();
    _stories = widget.api
        .cachedPostsFor(postType: 'story')
        .map(_withAuthorVerification)
        .toList();
    _reels = _clipsWithFeedVideos(
      widget.api.cachedPostsFor(clipsOnly: true),
      _posts,
    );
    _friends = widget.api.cachedFriends;
    _friendRequests = widget.api.cachedFriendRequests;
    _suggestedPeople = widget.api.cachedConnectionSuggestions;
    final cachedNotifications = widget.api.cachedNotifications;
    final notifications = cachedNotifications?['notifications'];
    if (notifications is List) {
      _notifications.addAll(
        notifications.whereType<Map<String, dynamic>>().where(
          _isFeedNotification,
        ),
      );
    }
    _unreadNotifications = _notifications
        .where((notification) => notification['read_at'] == null)
        .length;
    _eventSubscription = widget.api.events.listen(_handleEvent);
    for (final event in widget.api.takePendingIncomingCalls()) {
      _handleEvent(event);
    }
    if (widget.api.isAuthenticated) {
      unawaited(widget.api.prefetchConversations());
      unawaited(_loadMutedPostIds());
      _isLoadingFeed = false;
      unawaited(_loadInitialContent());
      _isLoadingFriends = false;
      unawaited(_loadFriends());
      unawaited(_loadActiveLiveBroadcasts());
      unawaited(_refreshUnreadMessages());
      unawaited(_loadNotifications());
      _liveRefreshTimer = Timer.periodic(
        const Duration(seconds: 10),
        (_) => unawaited(_pollLiveData()),
      );
      _incomingCallPollTimer = Timer.periodic(
        const Duration(milliseconds: 1500),
        (_) => unawaited(_pollIncomingCalls()),
      );
      unawaited(_pollIncomingCalls());
    }
  }

  @override
  void dispose() {
    _liveRefreshTimer?.cancel();
    _incomingCallPollTimer?.cancel();
    _eventSubscription.cancel();
    _postController.dispose();
    _headlineController.dispose();
    _friendSearchController.dispose();
    _feedScrollController.dispose();
    super.dispose();
  }

  void _handleEvent(Map<String, dynamic> event) {
    if (!mounted) return;
    final type = event['type'];
    if (const {
      'friend_request',
      'friend_accepted',
      'friend_declined',
      'friend_removed',
      'post_liked',
      'post_reaction',
      'new_comment',
      'post_shared',
      'notification',
    }.contains(type)) {
      unawaited(_loadNotifications());
    }
    if (type == 'post_audience_changed') {
      unawaited(_loadInitialContent());
      return;
    }
    if (type == 'connection') {
      if (event['connected'] == true) {
        unawaited(_loadActiveLiveBroadcasts());
        unawaited(_refreshUnreadMessages());
        unawaited(_loadNotifications());
      }
    }
    if (type == 'live_started' && event['broadcast'] is Map<String, dynamic>) {
      final broadcast = event['broadcast'] as Map<String, dynamic>;
      _upsertLiveBroadcast(broadcast);
    } else if (type == 'live_ended') {
      final broadcastId = int.tryParse('${event['broadcast_id']}');
      if (broadcastId != null && mounted) {
        setState(
          () => _activeLiveBroadcasts.removeWhere(
            (item) => int.tryParse('${item['id']}') == broadcastId,
          ),
        );
      }
    }
    if (type == 'call_signal') {
      final action = event['action'];
      final callId = event['call_id']?.toString();
      if (action == 'offer') {
        unawaited(_handleIncomingCall(event));
      } else if (action == 'ice_candidate' && callId != null) {
        _incomingCallCandidates[callId]?.add(event);
      } else if ((action == 'reject' ||
              action == 'busy' ||
              action == 'hangup') &&
          callId != null) {
        _incomingCallCandidates.remove(callId);
      }
      return;
    }
    if (type == 'friend_request' ||
        type == 'friend_accepted' ||
        type == 'friend_declined' ||
        type == 'friend_removed') {
      unawaited(_loadFriends());
    }
    setState(() {
      if (type == 'presence') {
        final userId = int.tryParse('${event['user_id']}');
        if (userId != null) {
          final online = event['is_online'] == true;
          _setOnlineState(_friends, userId, online);
          _setOnlineState(_friendRequests, userId, online);
          _setOnlineState(_suggestedPeople, userId, online);
          _setOnlineState(_userSearchResults, userId, online);
          final isFriend = _friends.any((friend) => friend['id'] == userId);
          if (isFriend && userId != widget.profile['id']) {
            _notifications.insert(0, {
              'title': 'Connection is ${online ? 'online' : 'offline'}',
              'detail':
                  'Deng Link member $userId is ${online ? 'now online' : 'offline'}.',
            });
          }
        }
      } else if (type == 'chat_message') {
        _messages.insert(0, event);
      } else if (type == 'message' &&
          event['message'] is Map<String, dynamic>) {
        final message = event['message'] as Map<String, dynamic>;
        final recipientId = int.tryParse('${message['recipient_id']}');
        final currentUserId = int.tryParse('${widget.profile['id']}');
        if (recipientId == currentUserId) {
          _unreadMessages++;
          unawaited(_refreshUnreadMessages());
        }
      } else if (type == 'live_started' &&
          event['broadcast'] is Map<String, dynamic>) {
        final broadcast = event['broadcast'] as Map<String, dynamic>;
        final hostId = int.tryParse('${broadcast['host_id']}');
        final currentUserId = int.tryParse('${widget.profile['id']}');
        if (hostId != currentUserId) {
          _notifications.insert(0, {
            'title': 'A member is live',
            'detail':
                '${broadcast['title'] ?? 'A Deng Link member'} is live now.',
          });
        }
      } else if (type == 'live_ended') {
        _notifications.insert(0, {
          'title': 'Live broadcast ended',
          'detail': 'The replay was shared to Link Stream.',
        });
      } else if (type == 'connection') {
        _isConnected = event['connected'] == true;
      } else if (type == 'connection_error') {
        _isConnected = false;
      } else if (type == 'new_post' && event['post'] is Map<String, dynamic>) {
        _upsertPost(event['post'] as Map<String, dynamic>);
      } else if (type == 'post_updated' &&
          event['post'] is Map<String, dynamic>) {
        _upsertPost(event['post'] as Map<String, dynamic>);
      } else if (type == 'post_deleted') {
        final postId = int.tryParse('${event['post_id']}');
        if (postId != null) {
          for (final posts in [_posts, _stories, _reels]) {
            posts.removeWhere((post) => post['id'] == postId);
          }
        }
      } else if (type == 'post_liked') {
        final postId = int.tryParse('${event['post_id']}');
        final userId = int.tryParse('${event['user_id']}');
        if (postId != null) {
          _updatePost(postId, {
            'likes_count': event['likes_count'],
            if (userId == widget.profile['id'])
              'liked_by_me': event['liked'] == true,
          });
        }
      } else if (type == 'post_reaction') {
        final postId = int.tryParse('${event['post_id']}');
        final userId = int.tryParse('${event['user_id']}');
        if (postId != null) {
          _updatePost(postId, {
            'likes_count': event['likes_count'],
            'reactions': event['reactions'],
            if (userId == widget.profile['id'])
              'my_reaction': event['reaction'],
            if (userId == widget.profile['id'])
              'liked_by_me': event['reaction'] != null,
          });
        }
      } else if (type == 'new_comment') {
        final postId = int.tryParse('${event['post_id']}');
        if (postId != null) {
          _updatePost(postId, {'comments_count': event['comments_count']});
        }
      } else if (type == 'comment_deleted') {
        final postId = int.tryParse('${event['post_id']}');
        if (postId != null) {
          _updatePost(postId, {'comments_count': event['comments_count']});
        }
      }
    });
  }

  Future<void> _refreshUnreadMessages() async {
    try {
      final count = await widget.api.getUnreadMessageCount();
      if (!mounted) return;
      setState(() {
        _unreadMessages = count;
        _unreadMessagesError = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(
        () => _unreadMessagesError = error is ApiException
            ? error.message
            : 'Could not refresh messages. Check your connection and try again.',
      );
    }
  }

  Future<void> _loadNotifications() async {
    final request = ++_notificationsRequest;
    try {
      final timedResponse = await widget.api
          .getNotifications()
          .timeout(const Duration(seconds: 25));
      final notifications = timedResponse['notifications'];
      if (notifications is! List || timedResponse['unread_count'] is! int) {
        throw const ApiException(
          'The server returned an invalid notifications list.',
        );
      }
      if (!mounted || request != _notificationsRequest) return;
      setState(() {
        _notifications
          ..clear()
          ..addAll(
            notifications.whereType<Map<String, dynamic>>().where(
              _isFeedNotification,
            ),
          );
        _unreadNotifications = timedResponse['unread_count'] as int;
      });
    } catch (error) {
      if (!mounted || request != _notificationsRequest) return;
      debugPrint('Background notification refresh failed: $error');
    }
  }

  Future<void> _markNotificationsRead() async {
    try {
      await widget.api.markNotificationsRead();
      if (!mounted) return;
      setState(() => _unreadNotifications = 0);
      unawaited(_loadNotifications());
    } catch (error) {
      debugPrint('Could not mark notifications as read: $error');
    }
  }

  Future<void> _loadActiveLiveBroadcasts() async {
    try {
      final broadcasts = await widget.api.getActiveLiveBroadcasts();
      if (mounted) {
        setState(() => _activeLiveBroadcasts = broadcasts);
      }
    } catch (error) {
      debugPrint('Could not load active live broadcasts: $error');
    }
  }

  Future<void> _endLiveBroadcastFromCard(
    Map<String, dynamic> broadcast,
  ) async {
    final broadcastId = int.tryParse('${broadcast['id']}');
    if (broadcastId == null) return;
    try {
      await widget.api.deleteLiveBroadcast(broadcastId);
      if (!mounted) return;
      setState(
        () => _activeLiveBroadcasts.removeWhere(
          (item) => int.tryParse('${item['id']}') == broadcastId,
        ),
      );
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    }
  }

  void _upsertLiveBroadcast(Map<String, dynamic> broadcast) {
    final id = int.tryParse('${broadcast['id']}');
    final hostId = int.tryParse('${broadcast['host_id']}');
    final currentUserId = int.tryParse('${widget.profile['id']}');
    if (id == null || hostId == currentUserId) return;
    final index = _activeLiveBroadcasts.indexWhere(
      (item) => int.tryParse('${item['id']}') == id,
    );
    if (!mounted) return;
    setState(() {
      if (index >= 0) {
        _activeLiveBroadcasts[index] = {
          ..._activeLiveBroadcasts[index],
          ...broadcast,
        };
      } else {
        _activeLiveBroadcasts.insert(0, broadcast);
      }
    });
  }

  Future<void> _openLiveViewer(Map<String, dynamic> broadcast) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) =>
            LiveViewerScreen(api: widget.api, broadcast: broadcast),
      ),
    );
  }

  void _setOnlineState(
    List<Map<String, dynamic>> people,
    int userId,
    bool isOnline,
  ) {
    for (final person in people) {
      if (person['id'] == userId || person['user_id'] == userId) {
        person['is_online'] = isOnline;
      }
    }
  }

  Future<void> _loadFriends({bool background = false}) async {
    try {
      final result = await Future.wait([
        widget.api.getFriends(),
        widget.api.getFriendRequests(),
        widget.api.getConnectionSuggestions(),
      ]).timeout(const Duration(seconds: 25));
      if (!mounted) return;
      setState(() {
        _friends = result[0];
        _friendRequests = result[1];
        _suggestedPeople = result[2];
        _isLoadingFriends = false;
        _friendsError = null;
      });
    } catch (error) {
      if (!mounted) return;
      if (background ||
          _friends.isNotEmpty ||
          _friendRequests.isNotEmpty ||
          _suggestedPeople.isNotEmpty) {
        debugPrint('Background connection refresh failed: $error');
        return;
      }
      setState(() {
        _isLoadingFriends = false;
        _friendsError = error is ApiException
            ? error.message
            : 'Could not load connections. Check your connection and try again.';
      });
    }
  }

  Future<void> _searchPeople(String query) async {
    if (query.trim().isEmpty) {
      setState(() => _userSearchResults = []);
      return;
    }
    setState(() {
      _isSearchingUsers = true;
      _friendsError = null;
    });
    try {
      final users = await widget.api.getUsers(search: query);
      if (!mounted) return;
      setState(() {
        _userSearchResults = users;
        _isSearchingUsers = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _friendsError = error is ApiException
            ? error.message
            : 'Could not search members. Check your connection and try again.';
        _isSearchingUsers = false;
      });
    }
  }

  Future<void> _acceptRequest(Map<String, dynamic> request) async {
    try {
      await widget.api.acceptFriendRequest(request['request_id'] as int);
      await _loadFriends();
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    }
  }

  Future<void> _declineRequest(Map<String, dynamic> request) async {
    try {
      await widget.api.declineFriendRequest(request['request_id'] as int);
      await _loadFriends();
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    }
  }

  Future<void> _sendFriendRequest(Map<String, dynamic> person) async {
    try {
      await widget.api.sendFriendRequest(person['id'] as int);
      await _searchPeople(_friendSearchController.text);
      await _loadFriends();
      if (mounted) _showMessage('Friend request sent.');
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    }
  }

  Future<void> _openChat(Map<String, dynamic> friend) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) => ChatScreen(
          api: widget.api,
          currentUserId: widget.profile['id'] as int,
          friend: friend,
          onOpenProfile: _openUserProfile,
        ),
      ),
    );
    unawaited(_refreshUnreadMessages());
    unawaited(_loadFriends());
  }

  Future<void> _handleIncomingCall(Map<String, dynamic> event) async {
    final otherUserId = int.tryParse('${event['sender_id']}');
    final callId = event['call_id']?.toString();
    if (otherUserId == null ||
        callId == null ||
        !mounted ||
        !_seenIncomingCalls.add(callId)) {
      return;
    }
    widget.api.acknowledgeIncomingCall(callId);
    if (_pendingIncomingCallDialog != null) {
      unawaited(
        widget.api.endCall(callId, action: 'busy').catchError((error) {
          debugPrint('Could not decline the busy incoming call: $error');
          return <String, dynamic>{};
        }),
      );
      return;
    }
    _pendingIncomingCallDialog = callId;
    final candidates = <Map<String, dynamic>>[];
    _incomingCallCandidates[callId] = candidates;
    final friend = _friends.cast<Map<String, dynamic>?>().firstWhere(
      (item) => int.tryParse('${item?['id']}') == otherUserId,
      orElse: () => null,
    );
    final name =
        friend?['full_name']?.toString() ??
        event['full_name']?.toString() ??
        'Deng Link friend';
    final isVideo = event['call_type'] == 'video';
    if (!mounted) return;
    try {
      await Navigator.of(context, rootNavigator: true).push<void>(
        MaterialPageRoute(
          fullscreenDialog: true,
          builder: (context) => CallScreen(
            api: widget.api,
            otherUserId: otherUserId,
            otherUserName: name,
            otherUserProfilePhoto:
                friend?['profile_photo']?.toString() ??
                friend?['avatar_url']?.toString(),
            callId: callId,
            isVideo: isVideo,
            isIncoming: true,
            initialSignal: event,
            initialCandidates: candidates,
            onSignalingReady: () {
              _incomingCallCandidates.remove(callId);
            },
          ),
        ),
      );
    } finally {
      _pendingIncomingCallDialog = null;
      _incomingCallCandidates.remove(callId);
    }
  }

  Future<void> _pollIncomingCalls() async {
    if (_pollingIncomingCalls ||
        !mounted ||
        !widget.api.isAuthenticated) {
      return;
    }
    _pollingIncomingCalls = true;
    try {
      final calls = await widget.api.getIncomingCalls().timeout(
        const Duration(seconds: 25),
      );
      for (final call in calls) {
        unawaited(_handleIncomingCall(call));
      }
    } on Object catch (error) {
      debugPrint('Incoming call poll failed; the next poll will retry: $error');
    } finally {
      _pollingIncomingCalls = false;
    }
  }

  Future<void> _loadInitialContent({bool background = false}) async {
    try {
      final cached = await Future.wait([
        widget.api.getCachedPosts(postType: 'post'),
        widget.api.getCachedPosts(postType: 'story'),
        widget.api.getCachedPosts(clipsOnly: true),
        widget.api.getCachedPosts(postType: 'event'),
      ]);
      if (mounted && cached.any((posts) => posts.isNotEmpty)) {
        setState(() {
          _posts =
              [
                ...cached[0].map(_withAuthorVerification),
                ...cached[3].map(_withAuthorVerification),
              ]..sort(
                (first, second) => '${second['created_at']}'.compareTo(
                  '${first['created_at']}',
                ),
              );
          _stories = cached[1].map(_withAuthorVerification).toList();
          _reels = _clipsWithFeedVideos(cached[2], [
            ...cached[0],
            ...cached[3],
          ]);
          _isLoadingFeed = false;
        });
      }
      final results = await Future.wait([
        widget.api.getPosts(postType: 'post'),
        widget.api.getPosts(postType: 'story'),
        widget.api.getClips(),
        widget.api.getPosts(postType: 'event'),
      ]).timeout(const Duration(seconds: 25));
      if (!mounted) return;
      setState(() {
        _posts =
            [
              ...results[0].map(_withAuthorVerification),
              ...results[3].map(_withAuthorVerification),
            ]..sort(
              (first, second) =>
                  '${second['created_at']}'.compareTo('${first['created_at']}'),
            );
        _stories = results[1].map(_withAuthorVerification).toList();
        _reels = _clipsWithFeedVideos(results[2], [
          ...results[0],
          ...results[3],
        ]);
        _isLoadingFeed = false;
        _feedError = null;
      });
    } catch (error) {
      if (!mounted) return;
      if (background ||
          _posts.isNotEmpty ||
          _stories.isNotEmpty ||
          _reels.isNotEmpty) {
        debugPrint(
          'Background feed refresh failed; retaining cached content: $error',
        );
        return;
      }
      setState(() {
        _isLoadingFeed = false;
        _feedError = error is ApiException
            ? error.message
            : 'Could not load the feed. Check your connection and try again.';
      });
    }
  }

  Future<void> _pollLiveData() async {
    if (!mounted || _pollingLiveData || !widget.api.isAuthenticated) return;
    _pollingLiveData = true;
    try {
      await Future.wait([
        _loadInitialContent(background: true),
        _loadFriends(background: true),
      ]);
    } on Object catch (error) {
      debugPrint('Background live-data polling failed: $error');
    } finally {
      _pollingLiveData = false;
    }
  }

  List<Map<String, dynamic>> _postsOfType(String postType) {
    return switch (postType) {
      'story' => _stories,
      'reel' => _reels,
      _ => _posts,
    };
  }

  bool _isVideoPost(Map<String, dynamic> post) {
    final mediaType = post['media_type']?.toString().toLowerCase();
    return mediaType == 'video' || mediaType?.startsWith('video/') == true;
  }

  List<Map<String, dynamic>> _clipsWithFeedVideos(
    Iterable<Map<String, dynamic>> clips,
    Iterable<Map<String, dynamic>> feedPosts,
  ) {
    final postsById = <String, Map<String, dynamic>>{};
    var unkeyedIndex = 0;
    for (final post in [...feedPosts.where(_isVideoPost), ...clips]) {
      final id = post['id']?.toString();
      final key = id ?? 'unkeyed-${unkeyedIndex++}';
      postsById[key] = _withAuthorVerification(post);
    }
    final posts = postsById.values.toList()
      ..sort(
        (first, second) =>
            '${second['created_at']}'.compareTo('${first['created_at']}'),
      );
    return posts;
  }

  Map<String, dynamic> _withAuthorVerification(Map<String, dynamic> post) {
    final authorId = int.tryParse('${post['author_id']}');
    final currentUserId = int.tryParse('${widget.profile['id']}');
    final isVerified =
        post['author_is_verified'] == true ||
        (authorId == currentUserId && widget.profile['is_verified'] == true);
    return {...post, 'author_is_verified': isVerified};
  }

  void _upsertPost(Map<String, dynamic> post) {
    post = _withAuthorVerification(post);
    final postType = post['post_type']?.toString() ?? 'post';
    final posts = _postsOfType(postType);
    final id = post['id'];
    final index = posts.indexWhere((item) => item['id'] == id);
    if (index >= 0) {
      posts[index] = {...posts[index], ...post};
    } else {
      posts.insert(0, post);
    }
    if (postType != 'reel' && _isVideoPost(post)) {
      _reels = _clipsWithFeedVideos(_reels, [post]);
    }
  }

  void _updatePost(int postId, Map<String, dynamic> changes) {
    for (final posts in [_posts, _stories, _reels]) {
      final index = posts.indexWhere((post) => post['id'] == postId);
      if (index >= 0) posts[index] = {...posts[index], ...changes};
    }
  }

  Future<void> _selectMedia(FileType fileType) async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: fileType,
        withReadStream: true,
      );
      if (result == null || result.files.isEmpty) return;
      final file = result.files.single;
      final isVideo =
          fileType == FileType.video ||
          {'mp4', 'm4v', 'mov', 'webm'}.contains(file.extension?.toLowerCase());
      final maximumSize = isVideo ? 250 : 5;
      if (file.size > maximumSize * 1024 * 1024) {
        throw ApiException('Choose a file smaller than $maximumSize MB.');
      }
      final readStream = file.readStream;
      if (readStream == null) {
        throw const ApiException('Could not read the selected file.');
      }
      final bytes = isVideo
          ? null
          : Uint8List.fromList(
              await readStream.fold<List<int>>(
                <int>[],
                (collected, chunk) => collected..addAll(chunk),
              ),
            );
      if (!mounted) return;
      setState(() {
        _selectedMedia = bytes;
        _selectedMediaStream = isVideo ? readStream : null;
        _selectedMediaSize = isVideo ? file.size : null;
        _selectedMediaName = file.name;
      });
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    }
  }

  Future<void> _publishPost({VoidCallback? onProgressChanged}) async {
    if (_isPosting) return;
    final content = _postController.text.trim();
    final postType = _selectedPostType;
    final uploadedFromStream = _selectedMediaStream != null;
    final hasMedia = _selectedMedia != null || uploadedFromStream;
    if (content.isEmpty &&
        _selectedMedia == null &&
        _selectedMediaStream == null) {
      _showMessage('Write something or add a photo/video first.');
      return;
    }
    setState(() {
      _isPosting = true;
      _postUploadProgress = null;
    });
    try {
      final createdPost = await widget.api
          .createPost(
            content: content,
            headline: _headlineController.text.trim(),
            postType: postType,
            mood: _selectedMood,
            taggedUserIds: _selectedTaggedPeople
                .map((person) => int.tryParse('${person['id']}'))
                .whereType<int>()
                .toList(),
            mediaBytes: _selectedMedia,
            mediaStream: _selectedMediaStream,
            mediaSize: _selectedMediaSize,
            mediaName: _selectedMediaName,
            onUploadProgress: hasMedia
                ? (progress) {
                    if (!mounted) return;
                    setState(() => _postUploadProgress = progress);
                    onProgressChanged?.call();
                  }
                : null,
          )
          .timeout(
            _selectedMedia != null || _selectedMediaStream != null
                ? const Duration(seconds: 180)
                : const Duration(seconds: 25),
            onTimeout: () => throw const ApiException(
              'Publishing timed out. Check your connection and try again.',
            ),
          );
      if (!mounted) return;
      setState(() {
        _upsertPost(createdPost);
        _postController.clear();
        _headlineController.clear();
        _selectedMedia = null;
        _selectedMediaStream = null;
        _selectedMediaSize = null;
        _selectedMediaName = null;
        _selectedPostType = 'post';
        _selectedMood = null;
        _selectedTaggedPeople = [];
      });
      final label = switch (postType) {
        'story' => 'Daily Moment shared.',
        'reel' => 'Link Clip shared.',
        'event' => 'Event shared on Link Stream.',
        _ => 'Shared on Link Stream.',
      };
      _showMessage(label);
      Navigator.of(context).pop(createdPost);
    } catch (error) {
      if (mounted) {
        if (uploadedFromStream) {
          setState(() {
            _selectedMediaStream = null;
            _selectedMediaSize = null;
            _selectedMediaName = null;
          });
        }
        final message = error is ApiException ? error.message : '$error';
        _showMessage(
          uploadedFromStream
              ? '$message Select the video again to retry.'
              : message,
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isPosting = false;
          _postUploadProgress = null;
        });
        onProgressChanged?.call();
      }
    }
  }

  Future<void> _setReaction(Map<String, dynamic> post, String reaction) async {
    try {
      final result = await widget.api.setPostReaction(
        int.parse('${post['id']}'),
        reaction,
      );
      if (!mounted) return;
      setState(() {
        _updatePost(int.parse('${post['id']}'), {
          'likes_count': result['likes_count'],
          'reactions': result['reactions'],
          'my_reaction': result['reaction'],
          'liked_by_me': result['reaction'] != null,
        });
      });
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    }
  }

  Future<void> _chooseReaction(Map<String, dynamic> post) async {
    const options = [
      ('like', '❤️', 'Cheer'),
      ('love', '❤️', 'Love'),
      ('haha', '😂', 'Haha'),
      ('wow', '😮', 'Wow'),
      ('sad', '😢', 'Sad'),
      ('fire', '🔥', 'Fire'),
    ];
    final selected = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Wrap(
            alignment: WrapAlignment.spaceAround,
            children: [
              for (final option in options)
                TweenAnimationBuilder<double>(
                  tween: Tween(begin: .7, end: 1),
                  duration: const Duration(milliseconds: 220),
                  builder: (context, scale, child) =>
                      Transform.scale(scale: scale, child: child),
                  child: TextButton(
                    onPressed: () => Navigator.pop(context, option.$1),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(option.$2, style: const TextStyle(fontSize: 28)),
                        Text(option.$3),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
    if (selected != null) await _setReaction(post, selected);
  }

  Future<void> _toggleSavedPost(Map<String, dynamic> post) async {
    try {
      final response = await widget.api.toggleSavedPost(post['id'] as int);
      if (!mounted) return;
      final saved = response['saved'] == true;
      setState(() {
        _updatePost(post['id'] as int, {'saved_by_me': saved});
        _savedLinksRevision++;
      });
      _showMessage(
        saved ? 'Post added to Saved Vault.' : 'Removed from Saved Vault.',
      );
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    }
  }

  Future<void> _loadMutedPostIds() async {
    try {
      final settings = await widget.api.getUserSettings();
      final values = (settings['muted_post_alerts'] as List? ?? const [])
          .map((value) => int.tryParse('$value'))
          .whereType<int>();
      if (mounted) setState(() => _mutedPostIds.addAll(values));
    } catch (error) {
      debugPrint('Could not load muted post alerts: $error');
    }
  }

  Future<void> _togglePostPin(Map<String, dynamic> post) async {
    final postId = int.tryParse('${post['id']}');
    if (postId == null) return;
    final pinned = post['is_pinned'] != true;
    try {
      final updated = await widget.api.setPostPinned(postId, pinned);
      if (!mounted) return;
      setState(() => _upsertPost(updated));
      _showMessage(pinned ? 'Post pinned to your profile.' : 'Post unpinned.');
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    }
  }

  Future<void> _copyPostLink(Map<String, dynamic> post) async {
    final postId = int.tryParse('${post['id']}');
    final authorId = int.tryParse('${post['author_id']}');
    if (postId == null || authorId == null) {
      _showMessage('Could not create a post link.');
      return;
    }
    final link = Uri.parse(widget.api.baseUrl).replace(
      path: '/profiles/$authorId',
      queryParameters: {'post': '$postId'},
    );
    await Clipboard.setData(ClipboardData(text: link.toString()));
    _showMessage('Post link copied.');
  }

  Future<void> _togglePostNotifications(Map<String, dynamic> post) async {
    final postId = int.tryParse('${post['id']}');
    if (postId == null) return;
    try {
      final settings = await widget.api.getUserSettings();
      final muted = (settings['muted_post_alerts'] as List? ?? const [])
          .map((value) => int.tryParse('$value'))
          .whereType<int>()
          .toSet();
      final mute = !muted.contains(postId);
      if (mute) {
        muted.add(postId);
      } else {
        muted.remove(postId);
      }
      await widget.api.updateUserSettings({
        'muted_post_alerts': muted.toList()..sort(),
      });
      if (!mounted) return;
      setState(() {
        if (mute) {
          _mutedPostIds.add(postId);
        } else {
          _mutedPostIds.remove(postId);
        }
      });
      _showMessage(
        mute
            ? 'Post notifications turned off.'
            : 'Post notifications turned on.',
      );
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    }
  }

  Future<void> _hidePost(Map<String, dynamic> post) async {
    final postId = int.tryParse('${post['id']}');
    if (postId == null) return;
    try {
      final settings = await widget.api.getUserSettings();
      final hidden =
          (settings['hidden_post_ids'] as List? ?? const [])
              .map((value) => int.tryParse('$value'))
              .whereType<int>()
              .toSet()
            ..add(postId);
      await widget.api.updateUserSettings({
        'hidden_post_ids': hidden.toList()..sort(),
      });
      if (!mounted) return;
      setState(() {
        for (final posts in [_posts, _stories, _reels]) {
          posts.removeWhere((item) => int.tryParse('${item['id']}') == postId);
        }
      });
      _showMessage('Post hidden from your feed.');
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    }
  }

  Future<void> _reportPost(Map<String, dynamic> post) async {
    const reasons = [
      'Spam',
      'Harassment or bullying',
      'Hate speech',
      'Violence or dangerous content',
      'False information',
      'Other',
    ];
    final reason = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(title: Text('Report Post')),
            for (final option in reasons)
              ListTile(
                title: Text(option),
                onTap: () => Navigator.pop(context, option),
              ),
          ],
        ),
      ),
    );
    if (reason == null || !mounted) return;
    final postType = post['post_type']?.toString();
    try {
      await widget.api.reportContent(
        contentType: postType == 'story' || postType == 'reel'
            ? postType!
            : 'post',
        contentId: '${post['id']}',
        reason: reason,
      );
      if (mounted) _showMessage('Report submitted for review.');
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    }
  }

  Future<List<Map<String, dynamic>>> _pickTaggedPeople(
    List<Map<String, dynamic>> currentSelection,
  ) async {
    if (_friends.isEmpty) {
      _showMessage('Add a connection before tagging people.');
      return currentSelection;
    }
    final selectedIds = currentSelection
        .map((person) => int.tryParse('${person['id']}'))
        .whereType<int>()
        .toSet();
    final result = await showModalBottomSheet<Set<int>>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheetState) => SafeArea(
          child: SizedBox(
            height: MediaQuery.sizeOf(context).height * .65,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Tag People',
                          style: Theme.of(context).textTheme.titleLarge,
                        ),
                      ),
                      TextButton(
                        onPressed: () =>
                            Navigator.pop(sheetContext, selectedIds),
                        child: const Text('Done'),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: ListView(
                    children: [
                      for (final friend in _friends)
                        CheckboxListTile(
                          value: selectedIds.contains(
                            int.tryParse('${friend['id']}'),
                          ),
                          title: Text('${friend['full_name'] ?? 'Connection'}'),
                          secondary: CircleAvatar(
                            child: Text(
                              '${friend['full_name'] ?? 'D'}'.characters.first
                                  .toUpperCase(),
                            ),
                          ),
                          onChanged: (selected) {
                            final id = int.tryParse('${friend['id']}');
                            if (id == null) return;
                            if (selected == true && selectedIds.length >= 20) {
                              _showMessage('You can tag up to 20 connections.');
                              return;
                            }
                            setSheetState(() {
                              if (selected == true) {
                                selectedIds.add(id);
                              } else {
                                selectedIds.remove(id);
                              }
                            });
                          },
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (result == null) return currentSelection;
    return _friends
        .where((friend) => result.contains(int.tryParse('${friend['id']}')))
        .toList();
  }

  Future<void> _editPost(Map<String, dynamic> post) async {
    final contentController = TextEditingController(
      text: post['content']?.toString() ?? '',
    );
    final headlineController = TextEditingController(
      text: post['headline']?.toString() ?? '',
    );
    var taggedPeople = (post['tagged_people'] as List? ?? [])
        .whereType<Map<String, dynamic>>()
        .toList();
    final moodController = TextEditingController(
      text: post['mood']?.toString() ?? '',
    );
    Uint8List? replacementBytes;
    Stream<List<int>>? replacementStream;
    int? replacementSize;
    String? replacementName;
    var removeMedia = false;
    var saving = false;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('Edit Post'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: headlineController,
                  textCapitalization: TextCapitalization.sentences,
                  maxLength: 1000,
                  decoration: const InputDecoration(labelText: 'Headline'),
                ),
                _TaggedPostTextEditor(
                  controller: contentController,
                  candidates: _friends,
                  taggedPeople: taggedPeople,
                  onAdd: (person) => setDialogState(() {
                    if (!taggedPeople.any(
                      (item) => item['id'] == person['id'],
                    )) {
                      taggedPeople = [...taggedPeople, person];
                    }
                  }),
                  onRemove: (person) => setDialogState(
                    () => taggedPeople.removeWhere(
                      (item) => item['id'] == person['id'],
                    ),
                  ),
                ),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton.icon(
                    onPressed: saving
                        ? null
                        : () async {
                            final updated = await _pickTaggedPeople(
                              taggedPeople,
                            );
                            if (dialogContext.mounted) {
                              setDialogState(() => taggedPeople = updated);
                            }
                          },
                    icon: const Icon(Icons.person_add_alt_1),
                    label: const Text('Tag People'),
                  ),
                ),
                TextField(
                  controller: moodController,
                  textCapitalization: TextCapitalization.sentences,
                  maxLength: 100,
                  decoration: const InputDecoration(labelText: 'Mood'),
                ),
                if (post['media_url'] != null)
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Remove current photo/video'),
                    value: removeMedia,
                    onChanged:
                        replacementBytes != null || replacementStream != null
                        ? null
                        : (value) => setDialogState(
                            () => removeMedia = value ?? false,
                          ),
                  ),
                if (replacementName != null)
                  Text('Selected: $replacementName')
                else
                  TextButton.icon(
                    onPressed: saving
                        ? null
                        : () async {
                            try {
                              final result = await FilePicker.platform
                                  .pickFiles(
                                    type: FileType.media,
                                    withReadStream: true,
                                  );
                              if (result == null || result.files.isEmpty) {
                                return;
                              }
                              final file = result.files.single;
                              final isVideo = {
                                'mp4',
                                'm4v',
                                'mov',
                                'webm',
                              }.contains(file.extension?.toLowerCase());
                              final maxSize = isVideo ? 250 : 5;
                              if (file.size > maxSize * 1024 * 1024) {
                                throw ApiException(
                                  'Choose a file smaller than $maxSize MB.',
                                );
                              }
                              final readStream = file.readStream;
                              if (readStream == null) {
                                throw const ApiException(
                                  'Could not read the selected file.',
                                );
                              }
                              final bytes = isVideo
                                  ? null
                                  : Uint8List.fromList(
                                      await readStream.fold<List<int>>(
                                        <int>[],
                                        (collected, chunk) =>
                                            collected..addAll(chunk),
                                      ),
                                    );
                              if (!dialogContext.mounted) return;
                              setDialogState(() {
                                replacementBytes = bytes;
                                replacementStream = isVideo ? readStream : null;
                                replacementSize = isVideo ? file.size : null;
                                replacementName = file.name;
                                removeMedia = false;
                              });
                            } catch (error) {
                              if (mounted) {
                                _showMessage(
                                  error is ApiException
                                      ? error.message
                                      : '$error',
                                );
                              }
                            }
                          },
                    icon: const Icon(Icons.photo_library_outlined),
                    label: const Text('Replace Photo/Video'),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: saving ? null : () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: saving
                  ? null
                  : () async {
                      setDialogState(() => saving = true);
                      try {
                        final updated = await widget.api.updatePost(
                          postId: int.parse('${post['id']}'),
                          content: contentController.text.trim(),
                          headline: headlineController.text.trim(),
                          mood: moodController.text.trim(),
                          taggedUserIds: taggedPeople
                              .map((person) => int.tryParse('${person['id']}'))
                              .whereType<int>()
                              .toList(),
                          mediaBytes: replacementBytes,
                          mediaStream: replacementStream,
                          mediaSize: replacementSize,
                          mediaName: replacementName,
                          removeMedia: removeMedia,
                        );
                        if (!dialogContext.mounted || !mounted) return;
                        setState(() => _upsertPost(updated));
                        Navigator.pop(dialogContext);
                      } catch (error) {
                        if (dialogContext.mounted) {
                          setDialogState(() => saving = false);
                        }
                        if (mounted) {
                          _showMessage(
                            error is ApiException ? error.message : '$error',
                          );
                        }
                      }
                    },
              child: saving
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('Save'),
            ),
          ],
        ),
      ),
    );
    contentController.dispose();
    headlineController.dispose();
    moodController.dispose();
  }

  Future<bool> _deletePost(Map<String, dynamic> post) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Erase Post Permanently?'),
        content: const Text(
          'This post and its comments will be permanently deleted.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            child: const Text('Erase Post'),
          ),
        ],
      ),
    );
    if (confirmed != true) return false;
    try {
      await widget.api.deletePost(int.parse('${post['id']}'));
      if (!mounted) return true;
      setState(() {
        for (final posts in [_posts, _stories, _reels]) {
          posts.removeWhere((item) => item['id'] == post['id']);
        }
      });
      _showMessage('Post erased permanently.');
      return true;
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
      return false;
    }
  }

  Future<void> _showComments(Map<String, dynamic> post) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => _CommentsSheet(
        api: widget.api,
        post: post,
        currentUserId: int.tryParse('${widget.profile['id']}') ?? -1,
        onOpenProfile: (user) => unawaited(_openUserProfile(user)),
        onCommentsCountChanged: (count) {
          if (!mounted) return;
          setState(
            () => _updatePost(post['id'] as int, {'comments_count': count}),
          );
        },
      ),
    );
  }

  Future<void> _sharePost(Map<String, dynamic> post) async {
    final author = post['author_name']?.toString() ?? 'Deng Link member';
    final content = post['content']?.toString().trim() ?? '';
    final mediaUrl = post['media_url'] is String
        ? _absoluteMediaUrl(widget.api.baseUrl, post['media_url'] as String)
        : null;
    final shareText = StringBuffer('$author shared on Link Stream:');
    if (content.isNotEmpty) shareText.write('\n\n$content');
    if (mediaUrl != null) shareText.write('\n\n$mediaUrl');
    try {
      final result = await SharePlus.instance.share(
        ShareParams(
          title: 'Share a Link Stream post',
          text: shareText.toString(),
        ),
      );
      if (mounted && result.status == ShareResultStatus.success) {
        final postId = int.tryParse('${post['id']}');
        if (postId != null) {
          try {
            await widget.api.recordPostShare(postId);
          } catch (error) {
            if (mounted) {
              _showMessage(
                'Link shared, but spread metrics failed to update: $error',
              );
            }
            return;
          }
        }
        _showMessage('Link shared.');
      }
    } catch (error) {
      if (mounted) _showMessage('Could not share this post: $error');
    }
  }

  void _showMessage(String message) {
    final visibleMessage =
        RegExp(r'\b[A-Za-z][A-Za-z0-9_]*(?:Exception|Error)\b').hasMatch(
          message,
        )
        ? 'Something went wrong. Please try again.'
        : message;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(visibleMessage)));
  }

  Future<void> _showSearch() async {
    final query = await showDialog<String>(
      context: context,
      builder: (context) {
        final controller = TextEditingController();
        return AlertDialog(
          title: const Text('Search Deng Link'),
          content: TextField(
            controller: controller,
            autofocus: true,
            decoration: const InputDecoration(
              hintText: 'Search people, posts and more',
              prefixIcon: Icon(Icons.search),
            ),
            onSubmitted: (value) => Navigator.pop(context, value),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Close'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, controller.text),
              child: const Text('Search'),
            ),
          ],
        );
      },
    );
    if (!mounted || query == null || query.trim().isEmpty) return;
    FeedVideoPlayback.pauseAll();
    setState(() {
      _friendSearchController.text = query.trim();
      _selectedTab = 1;
    });
    try {
      await widget.api.recordActivity(
        activityType: 'search',
        detail: query.trim(),
      );
    } catch (error) {
      if (mounted) _showMessage('Could not save search history: $error');
    }
    await _searchPeople(query);
  }

  Future<void> _showMessenger() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) => MessengerScreen(
          api: widget.api,
          profile: widget.profile,
          onOpenProfile: _openUserProfile,
        ),
      ),
    );
    unawaited(_refreshUnreadMessages());
    unawaited(_loadFriends());
  }

  void _messageSeller(String sellerName) {
    for (final friend in _friends) {
      if (friend['full_name'] == sellerName) {
        unawaited(_openChat(friend));
        return;
      }
    }
    unawaited(_connectToMarketSeller(sellerName));
  }

  Future<void> _connectToMarketSeller(String sellerName) async {
    try {
      final matches = await widget.api.getUsers(search: sellerName);
      Map<String, dynamic>? seller;
      for (final person in matches) {
        if (person['full_name'] == sellerName) {
          seller = person;
          break;
        }
      }
      if (seller == null) {
        _showMessage('$sellerName is not available in your community yet.');
        return;
      }
      final status = seller['friendship_status'];
      final direction = seller['request_direction'];
      if (status == 'accepted') {
        await _openChat(seller);
      } else if (status == 'pending' && direction == 'received') {
        await widget.api.acceptFriendRequest(seller['request_id'] as int);
        await _loadFriends();
        await _openChat(seller);
      } else if (status == 'pending') {
        _showMessage('Your Link request to $sellerName is pending.');
      } else {
        await widget.api.sendFriendRequest(seller['id'] as int);
        await _loadFriends();
        _showMessage('Connect request sent to $sellerName.');
      }
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    }
  }

  void _updateProfile(Map<String, dynamic> profile) {
    setState(() => widget.profile.addAll(profile));
  }

  void _createPost() => unawaited(_openCreatePostSheet());

  Future<void> _createPostWithMedia() async {
    await _selectMedia(FileType.media);
    if (!mounted || (_selectedMedia == null && _selectedMediaStream == null)) {
      return;
    }
    await _openCreatePostSheet(preserveMedia: true);
  }

  void _createStory() => unawaited(_openCreatePostSheet(postType: 'story'));

  void _launchLiveBroadcast() {
    unawaited(_openLiveBroadcast());
  }

  Future<void> _openLiveBroadcast() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) =>
            LiveBroadcastScreen(api: widget.api, profile: widget.profile),
      ),
    );
    if (mounted) await _loadInitialContent();
  }

  Future<void> _openCreatePostSheet({
    String postType = 'post',
    String initialText = '',
    String? initialMood,
    bool preserveMedia = false,
  }) async {
    _postController.text = initialText;
    _headlineController.clear();
    setState(() {
      _selectedPostType = postType;
      _selectedMood = initialMood;
      _selectedTaggedPeople = [];
      if (!preserveMedia) {
        _selectedMedia = null;
        _selectedMediaStream = null;
        _selectedMediaSize = null;
        _selectedMediaName = null;
      }
      _isPosting = false;
    });
    final createdPost = await Navigator.of(context).push<Map<String, dynamic>>(
      MaterialPageRoute(
        builder: (sheetContext) => StatefulBuilder(
          builder: (context, setSheetState) => Scaffold(
            resizeToAvoidBottomInset: true,
            appBar: AppBar(
              title: Text(switch (_selectedPostType) {
                'story' => 'Share a Daily Moment',
                'reel' => 'Share a Link Clip',
                'event' => 'Create an Event',
                _ => 'Create Post',
              }),
            ),
            body: SafeArea(
              child: SingleChildScrollView(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 20),
                  child: _ComposerCard(
                    name:
                        widget.profile['full_name']?.toString() ??
                        'Deng Link member',
                    profilePhoto: widget.profile['profile_photo']?.toString(),
                    baseUrl: widget.api.baseUrl,
                    controller: _postController,
                    headlineController: _headlineController,
                    tagCandidates: _friends,
                    taggedPeople: _selectedTaggedPeople,
                    postType: _selectedPostType,
                    selectedMediaName: _selectedMediaName,
                    selectedMedia: _selectedMedia,
                    mood: _selectedMood,
                    isPosting: _isPosting,
                    uploadProgress: _postUploadProgress,
                    onPostTypeChanged: (value) {
                      setState(() => _selectedPostType = value);
                      setSheetState(() {});
                    },
                    onPickMedia: () {
                      unawaited(
                        _choosePostMedia().whenComplete(() {
                          if (mounted) setSheetState(() {});
                        }),
                      );
                    },
                    onPickTaggedPeople: () async {
                      final selected = await _pickTaggedPeople(
                        _selectedTaggedPeople,
                      );
                      if (!mounted) return;
                      setState(() => _selectedTaggedPeople = selected);
                      setSheetState(() {});
                    },
                    onTagAdded: (person) {
                      setState(() {
                        if (!_selectedTaggedPeople.any(
                          (item) => item['id'] == person['id'],
                        )) {
                          _selectedTaggedPeople = [
                            ..._selectedTaggedPeople,
                            person,
                          ];
                        }
                      });
                      setSheetState(() {});
                    },
                    onTagRemoved: (person) {
                      setState(
                        () => _selectedTaggedPeople.removeWhere(
                          (item) => item['id'] == person['id'],
                        ),
                      );
                      setSheetState(() {});
                    },
                    onLiveVideo: () {
                      Navigator.of(sheetContext).pop();
                      _launchLiveBroadcast();
                    },
                    onFeeling: () {
                      unawaited(_addFeelingInSheet(setSheetState));
                    },
                    onClearMedia: () {
                      setState(() {
                        _selectedMedia = null;
                        _selectedMediaStream = null;
                        _selectedMediaSize = null;
                        _selectedMediaName = null;
                      });
                      setSheetState(() {});
                    },
                    onPost: () {
                      final request = _publishPost(
                        onProgressChanged: () {
                          if (sheetContext.mounted) setSheetState(() {});
                        },
                      );
                      setSheetState(() {});
                      unawaited(
                        request.whenComplete(() {
                          if (sheetContext.mounted) setSheetState(() {});
                        }),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    if (createdPost != null && mounted) {
      setState(() => _upsertPost(createdPost));
    }
    if (mounted) {
      setState(() {
        _postController.clear();
        _headlineController.clear();
        _selectedMedia = null;
        _selectedMediaStream = null;
        _selectedMediaSize = null;
        _selectedMediaName = null;
        _selectedPostType = 'post';
        _selectedMood = null;
        _selectedTaggedPeople = [];
        _isPosting = false;
      });
    }
  }

  Future<void> _choosePostMedia() async {
    final type = await showModalBottomSheet<FileType>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_outlined),
              title: const Text('Choose Photo'),
              onTap: () => Navigator.pop(context, FileType.image),
            ),
            ListTile(
              leading: const Icon(Icons.video_library_outlined),
              title: const Text('Choose Video'),
              onTap: () => Navigator.pop(context, FileType.video),
            ),
          ],
        ),
      ),
    );
    if (type != null) await _selectMedia(type);
  }

  Future<String?> _pickFeeling() async {
    const feelings = [
      'Feeling Blessed 🙏',
      'Celebrating 🎉',
      'Working 💻',
      'Traveling ✈️',
      'Watching Football ⚽',
      'Coding 🚀',
    ];
    return showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(title: Text('How are you feeling?')),
            for (final option in feelings)
              ListTile(
                leading: const Icon(Icons.emoji_emotions_outlined),
                title: Text(option),
                onTap: () => Navigator.pop(context, option),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _addFeelingFromLauncher() async {
    final feeling = await _pickFeeling();
    if (feeling == null || !mounted) return;
    await _openCreatePostSheet(initialMood: feeling);
  }

  Future<void> _addFeelingInSheet(StateSetter setSheetState) async {
    final feeling = await _pickFeeling();
    if (feeling == null || !mounted) return;
    setState(() => _selectedMood = feeling);
    setSheetState(() {});
  }

  Future<void> _showProfile() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) => ProfileScreen(
          api: widget.api,
          profile: widget.profile,
          onProfileUpdated: _updateProfile,
          onAddStory: () => _openCreatePostSheet(postType: 'story'),
          onCreatePost: () => _openCreatePostSheet(),
          onOpenCreatorStudio: _showCreatorDashboard,
          onEditPost: _editPost,
          onErasePost: _deletePost,
          onMessageFriend: _openChat,
          onOpenProfile: _openUserProfile,
        ),
      ),
    );
    _scaffoldKey.currentState?.closeDrawer();
  }

  Future<void> _openUserProfile(Map<String, dynamic> user) async {
    final userId = int.tryParse('${user['id'] ?? user['user_id']}');
    if (userId == null) return;
    if (userId == int.tryParse('${widget.profile['id']}')) {
      await _showProfile();
      return;
    }
    try {
      final profile = await widget.api.getProfile(userId);
      if (!mounted) return;
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (context) => ProfileScreen(
            api: widget.api,
            profile: profile,
            isOwnProfile: false,
            onMessageFriend: _openChat,
            onOpenProfile: _openUserProfile,
          ),
        ),
      );
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    }
  }

  Future<void> _showSettings({String? section}) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) => SettingsScreen(
          api: widget.api,
          profile: widget.profile,
          isDarkMode: widget.isDarkMode,
          onToggleDarkMode: widget.onToggleDarkMode,
          onProfileUpdated: _updateProfile,
          onAccountDeleted: widget.onLogOut,
          initialSection: section,
          onLanguageChanged: _applyLanguage,
        ),
      ),
    );
  }

  Future<void> _openQuickHub(String section) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) =>
            CommunityQuickHubScreen(api: widget.api, initialSection: section),
      ),
    );
  }

  Future<void> _inviteFriends() async {
    final inviteLink = Uri.parse(widget.api.baseUrl)
        .resolve('/invite')
        .toString();
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              leading: Icon(Icons.person_add_alt_1),
              title: Text('Invite friends to Deng Link'),
            ),
            ListTile(
              leading: const Icon(Icons.copy_outlined),
              title: const Text('Copy invite link'),
              onTap: () => Navigator.pop(context, 'copy'),
            ),
            ListTile(
              leading: const Icon(Icons.share_outlined),
              title: const Text('Share invite link'),
              onTap: () => Navigator.pop(context, 'share'),
            ),
          ],
        ),
      ),
    );
    if (action == null || !mounted) return;
    try {
      if (action == 'copy') {
        await Clipboard.setData(ClipboardData(text: inviteLink));
        _showMessage('Invite link copied.');
      } else {
        await SharePlus.instance.share(
          ShareParams(
            title: 'Join me on Deng Link',
            text: 'Connect with me on Deng Link: $inviteLink',
          ),
        );
      }
    } catch (error) {
      _showMessage('Could not share the invite link: $error');
    }
  }

  void _applyLanguage(String language) {
    widget.onLanguageChanged?.call(language);
  }

  Future<void> _showDeveloperInfo() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) =>
            HelpScreen(api: widget.api, profile: widget.profile),
      ),
    );
  }

  Future<void> _showCreatorDashboard() async {
    var isAdmin = false;
    try {
      final currentUser = await widget.api.getCurrentUser();
      isAdmin = _hasDeveloperControls(currentUser);
    } catch (error) {
      if (mounted) {
        _showMessage(
          'Could not verify admin access: '
          '${error is ApiException ? error.message : error}',
        );
      }
    }
    if (!mounted) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) =>
            _CreatorDashboardScreen(api: widget.api, isAdmin: isAdmin),
      ),
    );
  }

  void _closeDrawerAndNavigate(Future<void> Function() navigate) {
    _scaffoldKey.currentState?.closeDrawer();
    Future<void>.delayed(const Duration(milliseconds: 250), () {
      if (mounted) unawaited(navigate());
    });
  }

  bool _hasDeveloperControls(Map<String, dynamic> profile) =>
      profile['is_founder'] == true ||
      profile['is_admin'] == true ||
      profile['role'] == 'founder';

  Widget _buildNavigationDrawer() {
    final strings = DengLinkStrings.of(context);
    final name = widget.profile['full_name']?.toString() ?? 'Deng Link member';
    final photo = widget.profile['profile_photo']?.toString();
    return Drawer(
      child: SafeArea(
        child: ListView(
          padding: EdgeInsets.zero,
          children: [
            InkWell(
              onTap: () => _closeDrawerAndNavigate(_showProfile),
              child: Container(
                padding: const EdgeInsets.fromLTRB(18, 22, 18, 18),
                color: const Color(0xFF0D47A1),
                child: Row(
                  children: [
                    DengLinkAvatar(
                      imageUrl: photo == null
                          ? null
                          : _absoluteMediaUrl(widget.api.baseUrl, photo),
                      fallbackText: name,
                      radius: 27,
                      backgroundColor: Colors.white,
                      placeholder: const Icon(
                        Icons.person,
                        color: Color(0xFF0D47A1),
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.w800,
                                    fontSize: 17,
                                  ),
                                ),
                              ),
                              if (widget.profile['is_verified'] == true) ...[
                                const SizedBox(width: 5),
                                const Icon(
                                  Icons.verified,
                                  size: 18,
                                  color: Color(0xFF1877F2),
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 3),
                          const Text(
                            'View your profile',
                            style: TextStyle(color: Colors.white70),
                          ),
                        ],
                      ),
                    ),
                    const Icon(Icons.chevron_right, color: Colors.white),
                  ],
                ),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.account_circle_outlined),
              title: const Text('My Chronicle'),
              onTap: () => _closeDrawerAndNavigate(_showProfile),
            ),
            ListTile(
              leading: const Icon(Icons.bookmarks_outlined),
              title: const Text('Saved Vault'),
              onTap: () {
                Navigator.pop(context);
                _selectTab(4);
              },
            ),
            ListTile(
              leading: const Icon(Icons.people_outline),
              title: Text(strings.connections),
              onTap: () {
                Navigator.pop(context);
                _selectTab(1);
              },
            ),
            ListTile(
              leading: const Icon(Icons.video_library_outlined),
              title: const Text('Link Clips'),
              onTap: () {
                Navigator.pop(context);
                _selectTab(2);
              },
            ),
            ListTile(
              leading: const Icon(Icons.insights_outlined),
              title: const Text('Creator Display'),
              subtitle: const Text('Reach, followers & engagement'),
              onTap: () => _closeDrawerAndNavigate(_showCreatorDashboard),
            ),
            ListTile(
              leading: const Icon(Icons.language),
              title: const Text('Language & South Sudanese Keyboard'),
              onTap: () {
                Navigator.pop(context);
                unawaited(_showSettings(section: 'Language & Region'));
              },
            ),
            ListTile(
              leading: const Icon(Icons.settings_outlined),
              title: const Text('Settings & Privacy'),
              onTap: () => _closeDrawerAndNavigate(_showSettings),
            ),
            if (_hasDeveloperControls(widget.profile))
              ListTile(
                leading: const Icon(Icons.admin_panel_settings_outlined),
                title: const Text('Developer / Admin Controls'),
                onTap: () => _closeDrawerAndNavigate(_showSettings),
              ),
            ListTile(
              leading: const Icon(Icons.support_agent_rounded),
              title: const Text('Help Desk'),
              onTap: () => _closeDrawerAndNavigate(
                () => _showSettings(section: 'Help Desk'),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.info_outline),
              title: const Text('About Deng Link'),
              onTap: () => _closeDrawerAndNavigate(
                () => _showSettings(section: 'About Deng Link'),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.code_outlined),
              title: const Text('Help & Developer Info'),
              onTap: () => _closeDrawerAndNavigate(_showDeveloperInfo),
            ),
            const Divider(height: 1),
            ExpansionTile(
              leading: const Icon(Icons.settings_outlined),
              title: const Text('Settings & Privacy menu'),
              children: [
                ListTile(
                  leading: const Icon(Icons.settings),
                  title: const Text('Account & Profile Settings'),
                  onTap: () => _closeDrawerAndNavigate(_showSettings),
                ),
                for (final item in const [
                  (
                    'Link Wallet & Payouts',
                    Icons.account_balance_wallet_outlined,
                    'Link Wallet & Payouts',
                  ),
                  ('Help Desk', Icons.support_agent_rounded, 'Help Desk'),
                  ('About Deng Link', Icons.info_outline, 'About Deng Link'),
                  ('Privacy Policy', Icons.lock_outline, 'Privacy Policy'),
                  (
                    'Terms of Service',
                    Icons.policy_outlined,
                    'Terms of Service',
                  ),
                  (
                    'Data Export & Account Deletion',
                    Icons.download_for_offline_outlined,
                    'Data Export & Account Deletion',
                  ),
                ])
                  ListTile(
                    leading: Icon(item.$2),
                    title: Text(item.$1),
                    onTap: () => _closeDrawerAndNavigate(
                      () => _showSettings(section: item.$3),
                    ),
                  ),
              ],
            ),
            ListTile(
              leading: Icon(
                widget.isDarkMode ? Icons.light_mode : Icons.dark_mode_outlined,
              ),
              title: Text(
                widget.isDarkMode ? 'Daylight Display' : 'Theme & Display',
              ),
              onTap: () {
                Navigator.pop(context);
                widget.onToggleDarkMode();
              },
            ),
            ListTile(
              leading: const Icon(Icons.logout),
              title: const Text('Log Out'),
              onTap: widget.onLogOut,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFeed() {
    final profile = widget.profile;
    return RefreshIndicator(
      key: _feedRefreshKey,
      onRefresh: _loadInitialContent,
      child: ListView(
        controller: _feedScrollController,
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
        children: [
          _ComposerLauncherCard(
            name: profile['full_name']?.toString() ?? 'Deng Link member',
            profilePhoto: profile['profile_photo']?.toString(),
            baseUrl: widget.api.baseUrl,
            onOpen: _createPost,
            onOpenProfile: _showProfile,
            onLiveVideo: _launchLiveBroadcast,
            onPickMedia: _createPostWithMedia,
            onFeeling: () => unawaited(_addFeelingFromLauncher()),
          ),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'Daily Moments',
                    style: Theme.of(context).textTheme.titleMedium
                        ?.copyWith(fontWeight: FontWeight.w800),
                  ),
                ),
                TextButton(
                  onPressed: () => _selectTab(2),
                  child: const Text('View Link Clips'),
                ),
              ],
            ),
          ),
          _StoriesStrip(
            stories: _stories,
            baseUrl: widget.api.baseUrl,
            profile: profile,
            onCreateStory: _createStory,
            onOpenStory: _showPostDetails,
          ),
          const SizedBox(height: 12),
          if (_isLoadingFeed)
            const Padding(
              padding: EdgeInsets.all(30),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (_feedError != null)
            _FeedError(message: _feedError!, onRetry: _loadInitialContent)
          else if (_posts.isEmpty)
            _EmptyTab(
              icon: Icons.dynamic_feed_outlined,
              title: 'Your Link Stream starts here',
              detail: 'Share a moment or see what your community is saying.',
            )
          else
            for (final post in _posts)
              _PostCard(
                post: post,
                baseUrl: widget.api.baseUrl,
                currentUserId: int.tryParse('${widget.profile['id']}') ?? -1,
                currentUserProfilePhoto:
                    (widget.profile['profile_pic'] ??
                            widget.profile['profile_photo'])
                        ?.toString(),
                canEdit: _postWithinEditWindow(post),
                onComment: () => _showComments(post),
                onShare: () => _sharePost(post),
                onSave: () => _toggleSavedPost(post),
                onReact: () => _chooseReaction(post),
                onEdit: () => _editPost(post),
                onDelete: () => _deletePost(post),
                onTogglePin: () => _togglePostPin(post),
                onCopyLink: () => _copyPostLink(post),
                onToggleNotifications: () => _togglePostNotifications(post),
                notificationsOff: _mutedPostIds.contains(
                  int.tryParse('${post['id']}'),
                ),
                onHide: () => _hidePost(post),
                onReport: () => _reportPost(post),
                onOpenProfile: () =>
                    _openUserProfile({'id': post['author_id']}),
              ),
        ],
      ),
    );
  }

  Future<void> _showPostDetails(Map<String, dynamic> post) async {
    final createdAt = DateTime.tryParse('${post['created_at']}');
    final remaining = createdAt
        ?.add(const Duration(hours: 24))
        .difference(DateTime.now());
    final isOwner =
        int.tryParse('${post['author_id']}') ==
        int.tryParse('${widget.profile['id']}');
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          'Daily Moment · ${post['author_name'] ?? 'Deng Link member'}',
        ),
        content: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if ((post['content'] as String?)?.isNotEmpty == true)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(post['content'] as String),
                ),
              Stack(
                children: [
                  _PostMedia(
                    post: post,
                    baseUrl: widget.api.baseUrl,
                    height: 360,
                  ),
                  if (remaining != null)
                    Positioned(
                      top: 8,
                      right: 8,
                      child: Chip(
                        avatar: const Icon(Icons.schedule, size: 16),
                        label: Text(
                          remaining.inSeconds <= 0
                              ? 'Expired'
                              : remaining.inHours > 0
                              ? '${remaining.inHours}h left'
                              : '${remaining.inMinutes}m left',
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
          if (isOwner)
            TextButton.icon(
              onPressed: () => unawaited(_deleteStoryFromViewer(post)),
              icon: const Icon(Icons.delete_outline),
              label: const Text('Delete Story'),
            ),
        ],
      ),
    );
  }

  Future<void> _deleteStoryFromViewer(Map<String, dynamic> post) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete Story?'),
        content: const Text('This Daily Moment will be removed.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete Story'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await widget.api.deletePost(int.parse('${post['id']}'));
      if (!mounted) return;
      setState(() {
        _stories.removeWhere((story) => story['id'] == post['id']);
      });
      Navigator.of(context, rootNavigator: true).pop();
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    }
  }

  Widget _buildFriends() {
    final searching = _friendSearchController.text.trim().isNotEmpty;
    final peopleToKnow = _suggestedPeople
        .where((person) => person['friendship_status'] != 'accepted')
        .toList();
    return DefaultTabController(
      length: 3,
      child: Column(
        children: [
          const TabBar(
            isScrollable: true,
            tabAlignment: TabAlignment.center,
            tabs: [
              Tab(text: 'My Friends'),
              Tab(text: 'Friend Requests'),
              Tab(text: 'Find Friends'),
            ],
          ),
          Expanded(
            child: _isLoadingFriends
                ? const Center(child: CircularProgressIndicator())
                : _friendsError != null
                ? _FeedError(message: _friendsError!, onRetry: _loadFriends)
                : TabBarView(
                    children: [
                      ListView(
                        padding: const EdgeInsets.all(14),
                        children: [
                          _SectionHeading(
                            title: 'My Friends',
                            count: _friends.length,
                          ),
                          if (_friends.isEmpty)
                            const Padding(
                              padding: EdgeInsets.all(16),
                              child: Text('Your accepted friends appear here.'),
                            )
                          else
                            for (final friend in _friends) _personTile(friend),
                        ],
                      ),
                      ListView(
                        padding: const EdgeInsets.all(14),
                        children: [
                          _SectionHeading(
                            title: 'Incoming Friend Requests',
                            count: _friendRequests.length,
                          ),
                          if (_friendRequests.isEmpty)
                            const Padding(
                              padding: EdgeInsets.all(16),
                              child: Text('No pending friend requests.'),
                            )
                          else
                            for (final request in _friendRequests)
                              _personTile(request, request: true),
                        ],
                      ),
                      Column(
                        children: [
                          Padding(
                            padding: const EdgeInsets.all(14),
                            child: TextField(
                              controller: _friendSearchController,
                              textInputAction: TextInputAction.search,
                              onSubmitted: _searchPeople,
                              decoration: InputDecoration(
                                hintText: 'Find friends',
                                prefixIcon: const Icon(Icons.search),
                                suffixIcon: _friendSearchController.text.isEmpty
                                    ? null
                                    : IconButton(
                                        tooltip: 'Clear search',
                                        onPressed: () {
                                          _friendSearchController.clear();
                                          setState(
                                            () => _userSearchResults = [],
                                          );
                                        },
                                        icon: const Icon(Icons.close),
                                      ),
                              ),
                              onChanged: (value) {
                                if (value.isEmpty) {
                                  setState(() => _userSearchResults = []);
                                }
                              },
                            ),
                          ),
                          Expanded(
                            child: ListView(
                              padding: const EdgeInsets.fromLTRB(14, 0, 14, 20),
                              children: [
                                _SectionHeading(
                                  title: searching
                                      ? 'Search Results'
                                      : 'People You May Know',
                                  count: searching
                                      ? _userSearchResults.length
                                      : peopleToKnow.length,
                                ),
                                if (_isSearchingUsers)
                                  const Center(
                                    child: CircularProgressIndicator(),
                                  )
                                else if (searching &&
                                    _userSearchResults.isEmpty)
                                  const Padding(
                                    padding: EdgeInsets.all(16),
                                    child: Text('No people found.'),
                                  )
                                else
                                  for (final person
                                      in searching
                                          ? _userSearchResults
                                          : peopleToKnow)
                                    _personTile(person, searchResult: true),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _personTile(
    Map<String, dynamic> person, {
    bool request = false,
    bool searchResult = false,
  }) {
    final status = person['friendship_status']?.toString();
    final direction = person['request_direction']?.toString();
    final messageButton = IconButton(
      tooltip: 'Message ${person['full_name'] ?? 'this person'}',
      onPressed: () => _openChat(person),
      icon: const Icon(Icons.forum_outlined),
    );
    Widget? trailing;
    if (request) {
      trailing = Wrap(
        spacing: 6,
        children: [
          FilledButton.tonal(
            onPressed: () => _acceptRequest(person),
            child: const Text('Accept Link'),
          ),
          IconButton(
            tooltip: 'Decline Link',
            onPressed: () => _declineRequest(person),
            icon: const Icon(Icons.close),
          ),
          messageButton,
        ],
      );
    } else if (searchResult) {
      Widget connectionAction;
      if (status == 'accepted') {
        connectionAction = const Text('Connected');
      } else if (status == 'pending' && direction == 'received') {
        connectionAction = TextButton(
          onPressed: () => _acceptRequest({'request_id': person['request_id']}),
          child: const Text('Accept Link'),
        );
      } else if (status == 'pending') {
        connectionAction = const Text('Link Sent');
      } else {
        connectionAction = FilledButton.tonal(
          onPressed: () => _sendFriendRequest(person),
          child: const Text('Connect / Add Friend'),
        );
      }
      trailing = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(child: connectionAction),
          messageButton,
        ],
      );
    } else {
      trailing = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          messageButton,
          IconButton(
            tooltip: 'Friend actions',
            icon: const Icon(Icons.more_vert),
            onPressed: () => unawaited(_showFriendActions(person)),
          ),
        ],
      );
    }

    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      leading: _FriendAvatar(
        name: '${person['full_name'] ?? 'Deng Link member'}',
        isOnline: person['is_online'] == true,
        profilePhoto: person['profile_photo']?.toString(),
        baseUrl: widget.api.baseUrl,
      ),
      title: Text('${person['full_name'] ?? 'Deng Link member'}'),
      subtitle: Text(
        person['is_online'] == true
            ? 'Online'
            : '${person['phone_or_email'] ?? ''}',
      ),
      trailing: trailing,
      onTap: () => _openUserProfile(person),
    );
  }

  Future<void> _showFriendActions(Map<String, dynamic> friend) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.visibility_off_outlined),
              title: const Text('Unfollow'),
              subtitle: const Text('Stay friends, but hide their posts.'),
              onTap: () => Navigator.pop(context, 'unfollow'),
            ),
            ListTile(
              leading: const Icon(Icons.person_remove_outlined),
              title: const Text('Unfriend'),
              onTap: () => Navigator.pop(context, 'unfriend'),
            ),
            ListTile(
              leading: const Icon(Icons.block, color: Colors.red),
              title: const Text('Block', style: TextStyle(color: Colors.red)),
              onTap: () => Navigator.pop(context, 'block'),
            ),
          ],
        ),
      ),
    );
    if (action == null || !mounted) return;
    final friendId = int.tryParse('${friend['id']}');
    if (friendId == null) return;
    try {
      if (action == 'unfollow') {
        await widget.api.unfollowUser(friendId);
      } else if (action == 'unfriend') {
        await widget.api.removeFriend(friendId);
      } else if (action == 'block') {
        await widget.api.blockUser(friendId);
      }
      if (!mounted) return;
      if (action != 'unfollow') await _loadFriends();
      await _loadInitialContent();
      if (!mounted) return;
      _showMessage(
        action == 'unfollow'
            ? 'You will no longer see their posts in Link Stream.'
            : action == 'unfriend'
            ? 'Connection removed.'
            : 'User blocked.',
      );
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    }
  }

  Widget _buildWatch() {
    if (_isLoadingFeed && _activeLiveBroadcasts.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_feedError != null && _activeLiveBroadcasts.isEmpty) {
      return _FeedError(message: _feedError!, onRetry: _loadInitialContent);
    }
    return Column(
      children: [
        if (_activeLiveBroadcasts.isNotEmpty) ...[
          const ListTile(
            leading: Icon(Icons.live_tv, color: Color(0xFFE53935)),
            title: Text('Live now'),
          ),
          SizedBox(
            height: 128,
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              itemCount: _activeLiveBroadcasts.length,
              itemBuilder: (context, index) {
                final broadcast = _activeLiveBroadcasts[index];
                final isOwner =
                    int.tryParse('${broadcast['host_id']}') ==
                    int.tryParse('${widget.profile['id']}');
                return SizedBox(
                  width: 300,
                  child: Card(
                    child: ListTile(
                      leading: const CircleAvatar(
                        backgroundColor: Color(0xFFE53935),
                        child: Icon(Icons.videocam, color: Colors.white),
                      ),
                      title: Text(
                        '${broadcast['title'] ?? 'Live broadcast'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        '${broadcast['host_name'] ?? 'Deng Link member'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: isOwner
                          ? IconButton(
                              tooltip: 'End and remove live stream',
                              onPressed: () => unawaited(
                                _endLiveBroadcastFromCard(broadcast),
                              ),
                              icon: const Icon(Icons.close),
                            )
                          : const Icon(Icons.play_circle_outline),
                      onTap: () => _openLiveViewer(broadcast),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              _reels.isEmpty
                  ? const _EmptyTab(
                      icon: Icons.ondemand_video_outlined,
                      title: 'No Link Clips yet',
                      detail: 'Choose Link Clip in the composer and share a video with your community.',
                    )
                  : PageView.builder(
                      scrollDirection: Axis.vertical,
                      itemCount: _reels.length,
                      itemBuilder: (context, index) {
                        final post = _reels[index];
                        return _ReelPage(
                          post: post,
                          baseUrl: widget.api.baseUrl,
                          currentUserId:
                              int.tryParse('${widget.profile['id']}') ?? -1,
                          currentUserProfilePhoto:
                              (widget.profile['profile_pic'] ??
                                      widget.profile['profile_photo'])
                                  ?.toString(),
                          canEdit: _postWithinEditWindow(post),
                          onLike: () => _chooseReaction(post),
                          onComment: () => _showComments(post),
                          onShare: () => _sharePost(post),
                          onEdit: () => _editPost(post),
                          onDelete: () => _deletePost(post),
                          onSave: () => _toggleSavedPost(post),
                          onTogglePin: () => _togglePostPin(post),
                          onCopyLink: () => _copyPostLink(post),
                          onToggleNotifications: () =>
                              _togglePostNotifications(post),
                          notificationsOff: _mutedPostIds.contains(
                            int.tryParse('${post['id']}'),
                          ),
                          onHide: () => _hidePost(post),
                          onReport: () => _reportPost(post),
                        );
                      },
                    ),
              Positioned(
                top: 4,
                left: 8,
                child: SafeArea(
                  child: Material(
                    color: Colors.black54,
                    shape: const CircleBorder(),
                    child: IconButton(
                      tooltip: 'Back to Link Stream',
                      onPressed: () {
                        _selectTab(0);
                      },
                      icon: const Icon(Icons.arrow_back, color: Colors.white),
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 4,
                left: 64,
                child: SafeArea(
                  child: FilledButton.icon(
                    onPressed: () =>
                        unawaited(_openCreatePostSheet(postType: 'reel')),
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.black54,
                      foregroundColor: Colors.white,
                    ),
                    icon: const Icon(Icons.add),
                    label: const Text('Create Clip'),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildNotifications() {
    if (_notifications.isEmpty) {
      return const _EmptyTab(
        icon: Icons.notifications_none,
        title: 'You’re all caught up',
        detail: 'New notifications and live updates will show up here.',
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.all(16),
      itemCount: _notifications.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (context, index) {
        final notification = _notifications[index];
        return ListTile(
          leading: CircleAvatar(
            backgroundColor: Theme.of(context).colorScheme.primaryContainer,
            child: Icon(_notificationIcon(notification['event_type'])),
          ),
          title: GestureDetector(
            onTap: () {
              final actorId = int.tryParse('${notification['actor_id']}');
              if (actorId != null) {
                unawaited(_openUserProfile({'id': actorId}));
              }
            },
            child: Text(_notificationTitle(notification)),
          ),
          subtitle: Text(_notificationDetail(notification)),
          onTap: () => _openNotification(notification),
        );
      },
    );
  }

  IconData _notificationIcon(dynamic eventType) => switch (eventType) {
    'friend_accepted' => Icons.people_outline,
    'post_comment' => Icons.chat_bubble_outline,
    'post_like' => Icons.favorite_border,
    'post_mention' || 'post_tag' => Icons.alternate_email,
    'verification_payment_details' => Icons.payments_outlined,
    _ => Icons.notifications_active_outlined,
  };

  String _notificationTitle(Map<String, dynamic> notification) {
    final actor = notification['actor_name'] ?? 'A Deng Link member';
    return switch (notification['event_type']) {
      'friend_accepted' => '$actor accepted your connection request',
      'post_like' => '$actor cheered on your post',
      'post_comment' => '$actor replied to your post',
      'post_mention' => '$actor mentioned you in a post',
      'post_tag' => '$actor tagged you in a post',
      'verification_payment_details' =>
        'Payment instructions for Blue Tick verification',
      _ => 'Deng Link update',
    };
  }

  bool _isFeedNotification(Map<String, dynamic> notification) => const {
    'friend_accepted',
    'post_comment',
    'post_like',
    'post_mention',
    'post_tag',
    'verification_payment_details',
  }.contains(notification['event_type']);

  String _notificationDetail(Map<String, dynamic> notification) {
    final detail = notification['detail']?.toString().trim() ?? '';
    if (detail.isNotEmpty) return detail;
    return '${notification['created_at'] ?? ''}';
  }

  void _openNotification(Map<String, dynamic> notification) {
    final eventType = notification['event_type'];
    if (eventType == 'verification_payment_details') {
      final adminId = int.tryParse('${notification['actor_id']}');
      if (adminId != null) {
        unawaited(
          _openChat({
            'id': adminId,
            'full_name': notification['actor_name'] ?? 'Deng Link Support',
            'is_verification_contact': true,
          }),
        );
      }
      return;
    }
    if (eventType == 'friend_accepted') {
      _selectTab(1);
    } else {
      _selectTab(0);
      if (const {'post_comment', 'post_like'}.contains(eventType)) {
        final postId = int.tryParse('${notification['target_id']}');
        final allPosts = [..._posts, ..._stories, ..._reels];
        final postIndex = allPosts.indexWhere(
          (item) => int.tryParse('${item['id']}') == postId,
        );
        if (postIndex >= 0) unawaited(_showComments(allPosts[postIndex]));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final strings = DengLinkStrings.of(context);
    final tabs = [
      _buildFeed(),
      _buildFriends(),
      _buildWatch(),
      _buildNotifications(),
      LinkHubTab(
        key: ValueKey(_savedLinksRevision),
        api: widget.api,
        onMessageSeller: _messageSeller,
      ),
    ];
    return ResponsiveAppFrame(
      child: Scaffold(
        key: _scaffoldKey,
        drawer: _buildNavigationDrawer(),
        appBar: AppBar(
          toolbarHeight: 66,
          titleSpacing: 4,
          surfaceTintColor: Colors.transparent,
          leading: Builder(
            builder: (context) => IconButton(
              tooltip: 'Open menu',
              icon: const Icon(Icons.menu),
              onPressed: () => Scaffold.of(context).openDrawer(),
            ),
          ),
          title: const Text(
            'Deng Link',
            style: TextStyle(
              color: Color(0xFF0B62F3),
              fontSize: 22,
              fontWeight: FontWeight.w800,
            ),
          ),
          actions: [
            _headerAction(
              tooltip: 'Create',
              icon: Icons.add,
              onPressed: _createPost,
            ),
            _headerAction(
              tooltip: 'Search',
              icon: Icons.search,
              onPressed: _showSearch,
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: Badge(
                isLabelVisible: _unreadMessages > 0,
                label: Text(_unreadMessages > 9 ? '9+' : '$_unreadMessages'),
                child: _headerAction(
                  tooltip: _unreadMessagesError == null
                      ? strings.linkChat
                      : '${strings.linkChat}: $_unreadMessagesError',
                  icon: Icons.forum_outlined,
                  onPressed: _showMessenger,
                ),
              ),
            ),
            PopupMenuButton<String>(
              tooltip: 'Deng Link Quick Hub',
              icon: const Icon(Icons.more_vert),
              onSelected: (value) {
                if (value == 'saved') {
                  _selectTab(4);
                } else if (value == 'events' ||
                    value == 'marketplace' ||
                    value == 'polls' ||
                    value == 'weather') {
                  unawaited(_openQuickHub(value));
                } else if (value == 'invite') {
                  unawaited(_inviteFriends());
                }
              },
              itemBuilder: (context) => const [
                PopupMenuItem(
                  value: 'saved',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.bookmarks_outlined),
                    title: Text('Saved Vault'),
                  ),
                ),
                PopupMenuItem(
                  value: 'events',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.event_outlined),
                    title: Text('Juba & Diaspora Community Events'),
                  ),
                ),
                PopupMenuItem(
                  value: 'marketplace',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.storefront_outlined),
                    title: Text('Marketplace / Classifieds'),
                  ),
                ),
                PopupMenuItem(
                  value: 'polls',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.poll_outlined),
                    title: Text('Polls & Community Pulse'),
                  ),
                ),
                PopupMenuItem(
                  value: 'weather',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.wb_sunny_outlined),
                    title: Text('South Sudan Weather & Exchange Rates'),
                  ),
                ),
                PopupMenuItem(
                  value: 'invite',
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.person_add_alt_1),
                    title: Text('Invite Friends to Deng Link'),
                  ),
                ),
              ],
            ),
          ],
        ),
        body: Column(
          children: [
            if (_selectedTab == 0)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Row(
                  children: [
                    Icon(
                      Icons.circle,
                      size: 9,
                      color: _isConnected ? Colors.green : scheme.outline,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      _isConnected
                          ? 'Live updates connected'
                          : 'Live updates disconnected',
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                  ],
                ),
              ),
            Expanded(
              child: IndexedStack(index: _selectedTab, children: tabs),
            ),
          ],
        ),
        bottomNavigationBar: Container(
          decoration: BoxDecoration(
            color: scheme.surface,
            border: Border(top: BorderSide(color: scheme.outlineVariant)),
          ),
          child: SafeArea(
            top: false,
            child: SizedBox(
              height: 62,
              child: Row(
                children: [
                  Expanded(
                    child: _bottomNavigationItem(
                      index: 0,
                      label: strings.linkStream,
                      icon: const Icon(Icons.home_outlined),
                      selectedIcon: const Icon(Icons.home),
                      scheme: scheme,
                    ),
                  ),
                  Expanded(
                    child: _bottomNavigationItem(
                      index: 1,
                      label: strings.connections,
                      icon: const Icon(Icons.people_outline),
                      selectedIcon: const Icon(Icons.people),
                      scheme: scheme,
                    ),
                  ),
                  Expanded(
                    child: _bottomNavigationItem(
                      index: 2,
                      label: 'Link Clips',
                      icon: const Icon(Icons.ondemand_video_outlined),
                      selectedIcon: const Icon(Icons.ondemand_video),
                      scheme: scheme,
                    ),
                  ),
                  Expanded(
                    child: _bottomNavigationItem(
                      index: 3,
                      label: strings.notifications,
                      icon: Badge(
                        isLabelVisible: _unreadNotifications > 0,
                        label: Text(
                          _unreadNotifications > 9
                              ? '9+'
                              : '$_unreadNotifications',
                        ),
                        child: const Icon(Icons.notifications_none),
                      ),
                      selectedIcon: Badge(
                        isLabelVisible: _unreadNotifications > 0,
                        label: Text(
                          _unreadNotifications > 9
                              ? '9+'
                              : '$_unreadNotifications',
                        ),
                        child: const Icon(Icons.notifications),
                      ),
                      scheme: scheme,
                    ),
                  ),
                  Expanded(
                    child: _bottomNavigationItem(
                      index: 4,
                      label: 'Link Hub',
                      icon: const Icon(Icons.hub_outlined),
                      selectedIcon: const Icon(Icons.hub),
                      scheme: scheme,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _bottomNavigationItem({
    required int index,
    required String label,
    required Widget icon,
    required Widget selectedIcon,
    required ColorScheme scheme,
  }) {
    final selected = _selectedTab == index;
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      excludeSemantics: true,
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () {
          _selectTab(index);
          if (index == 3) unawaited(_markNotificationsRead());
          if (index == 0) {
            if (_feedScrollController.hasClients) {
              unawaited(
                _feedScrollController.animateTo(
                  0,
                  duration: const Duration(milliseconds: 350),
                  curve: Curves.easeOutCubic,
                ),
              );
            }
          }
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 0, vertical: 3),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              AnimatedContainer(
                duration: const Duration(milliseconds: 150),
                height: 28,
                padding: const EdgeInsets.symmetric(horizontal: 6),
                decoration: BoxDecoration(
                  color: selected
                      ? scheme.secondary.withValues(alpha: 0.24)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: IconTheme(
                  data: IconThemeData(
                    size: 21,
                    color: selected ? scheme.primary : scheme.onSurfaceVariant,
                  ),
                  child: selected ? selectedIcon : icon,
                ),
              ),
              const SizedBox(height: 2),
              SizedBox(
                width: double.infinity,
                height: 14,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    label,
                    maxLines: 1,
                    softWrap: false,
                    style: TextStyle(
                      color: selected
                          ? scheme.primary
                          : scheme.onSurfaceVariant,
                      fontSize: 8,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _selectTab(int index) {
    if (_selectedTab != index) FeedVideoPlayback.pauseAll();
    setState(() => _selectedTab = index);
  }

  Widget _headerAction({
    required String tooltip,
    required IconData icon,
    required VoidCallback onPressed,
  }) {
    return IconButton(
      tooltip: tooltip,
      onPressed: onPressed,
      style: IconButton.styleFrom(
        backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
        foregroundColor: Theme.of(context).colorScheme.onSurface,
        shape: const CircleBorder(),
        fixedSize: const Size(42, 42),
        padding: EdgeInsets.zero,
      ),
      icon: Icon(icon, size: 22),
    );
  }
}

class _ComposerLauncherCard extends StatelessWidget {
  const _ComposerLauncherCard({
    required this.name,
    required this.profilePhoto,
    required this.baseUrl,
    required this.onOpen,
    required this.onOpenProfile,
    required this.onLiveVideo,
    required this.onPickMedia,
    required this.onFeeling,
  });

  final String name;
  final String? profilePhoto;
  final String baseUrl;
  final VoidCallback onOpen;
  final VoidCallback onOpenProfile;
  final VoidCallback onLiveVideo;
  final VoidCallback onPickMedia;
  final VoidCallback onFeeling;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          children: [
            Row(
              children: [
                InkWell(
                  customBorder: const CircleBorder(),
                  onTap: onOpenProfile,
                  child: DengLinkAvatar(
                    imageUrl: profilePhoto == null
                        ? null
                        : _absoluteMediaUrl(baseUrl, profilePhoto!),
                    fallbackText: name,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: onOpen,
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 12,
                      ),
                      decoration: BoxDecoration(
                        color: Theme.of(context)
                            .colorScheme
                            .surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        'What\'s happening in your world?',
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            const Divider(height: 1),
            Row(
              children: [
                Expanded(
                  child: _ComposerAction(
                    icon: Icons.video_call_outlined,
                    label: 'Go Live',
                    color: const Color(0xFFE53935),
                    onTap: onLiveVideo,
                  ),
                ),
                Expanded(
                  child: _ComposerAction(
                    icon: Icons.photo_library_outlined,
                    label: 'Photo/Video',
                    color: const Color(0xFF42B72A),
                    suppressSplash: true,
                    onTap: onPickMedia,
                  ),
                ),
                Expanded(
                  child: _ComposerAction(
                    icon: Icons.emoji_emotions_outlined,
                    label: 'Mood/Activity',
                    color: const Color(0xFFF7B928),
                    onTap: onFeeling,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _ComposerCard extends StatelessWidget {
  const _ComposerCard({
    required this.name,
    required this.profilePhoto,
    required this.baseUrl,
    required this.controller,
    required this.headlineController,
    required this.tagCandidates,
    required this.taggedPeople,
    required this.postType,
    required this.selectedMediaName,
    required this.selectedMedia,
    required this.mood,
    required this.isPosting,
    required this.uploadProgress,
    required this.onPostTypeChanged,
    required this.onPickMedia,
    required this.onPickTaggedPeople,
    required this.onTagAdded,
    required this.onTagRemoved,
    required this.onLiveVideo,
    required this.onFeeling,
    required this.onClearMedia,
    required this.onPost,
  });

  final String name;
  final String? profilePhoto;
  final String baseUrl;
  final TextEditingController controller;
  final TextEditingController headlineController;
  final List<Map<String, dynamic>> tagCandidates;
  final List<Map<String, dynamic>> taggedPeople;
  final String postType;
  final String? selectedMediaName;
  final Uint8List? selectedMedia;
  final String? mood;
  final bool isPosting;
  final double? uploadProgress;
  final ValueChanged<String> onPostTypeChanged;
  final VoidCallback onPickMedia;
  final VoidCallback onPickTaggedPeople;
  final ValueChanged<Map<String, dynamic>> onTagAdded;
  final ValueChanged<Map<String, dynamic>> onTagRemoved;
  final VoidCallback onLiveVideo;
  final VoidCallback onFeeling;
  final VoidCallback onClearMedia;
  final VoidCallback onPost;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          children: [
            TextField(
              controller: headlineController,
              textCapitalization: TextCapitalization.sentences,
              maxLength: 1000,
              decoration: const InputDecoration(
                labelText: 'Headline (optional)',
                hintText: 'Add a short subject',
              ),
              minLines: 1,
              maxLines: 2,
            ),
            Row(
              children: [
                DengLinkAvatar(
                  imageUrl: profilePhoto == null
                      ? null
                      : _absoluteMediaUrl(baseUrl, profilePhoto!),
                  fallbackText: name,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _TaggedPostTextEditor(
                    controller: controller,
                    candidates: tagCandidates,
                    taggedPeople: taggedPeople,
                    onAdd: onTagAdded,
                    onRemove: onTagRemoved,
                    onSubmitted: onPost,
                  ),
                ),
              ],
            ),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                onPressed: isPosting ? null : onPickTaggedPeople,
                icon: const Icon(Icons.person_add_alt_1),
                label: const Text('Tag People'),
              ),
            ),
            if (mood != null) ...[
              const SizedBox(height: 8),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: Chip(
                  avatar: const Icon(Icons.emoji_emotions_outlined, size: 18),
                  label: Text(mood!),
                ),
              ),
            ],
            const SizedBox(height: 8),
            Wrap(
              spacing: 4,
              children: [
                for (final emoji in const ['😀', '😂', '🥰', '🙏', '🎉', '🔥'])
                  IconButton(
                    tooltip: 'Insert $emoji',
                    visualDensity: VisualDensity.compact,
                    onPressed: isPosting
                        ? null
                        : () {
                            final value = controller.value;
                            final start = value.selection.isValid
                                ? value.selection.start
                                : value.text.length;
                            final end = value.selection.isValid
                                ? value.selection.end
                                : value.text.length;
                            final updated = value.text.replaceRange(
                              start,
                              end,
                              emoji,
                            );
                            controller.value = TextEditingValue(
                              text: updated,
                              selection: TextSelection.collapsed(
                                offset: start + emoji.length,
                              ),
                            );
                          },
                    icon: Text(emoji, style: const TextStyle(fontSize: 20)),
                  ),
              ],
            ),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                onPressed: isPosting
                    ? null
                    : () => unawaited(
                        _showEmojiStickerPicker(context, controller),
                      ),
                icon: const Icon(Icons.sticky_note_2_outlined),
                label: const Text('Emoji & Stickers'),
              ),
            ),
            const SizedBox(height: 14),
            const Divider(height: 1),
            Row(
              children: [
                Expanded(
                  child: _ComposerAction(
                    icon: Icons.video_call_outlined,
                    label: 'Go Live',
                    color: const Color(0xFFE53935),
                    onTap: isPosting ? null : onLiveVideo,
                  ),
                ),
                Expanded(
                  child: _ComposerAction(
                    icon: Icons.photo_library_outlined,
                    label: 'Photo/Video',
                    color: const Color(0xFF42B72A),
                    suppressSplash: true,
                    onTap: isPosting ? null : onPickMedia,
                  ),
                ),
                Expanded(
                  child: _ComposerAction(
                    icon: Icons.emoji_emotions_outlined,
                    label: 'Mood/Activity',
                    color: const Color(0xFFF7B928),
                    onTap: isPosting ? null : onFeeling,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (uploadProgress != null) ...[
              TweenAnimationBuilder<double>(
                tween: Tween<double>(end: uploadProgress),
                duration: const Duration(milliseconds: 220),
                builder: (context, value, _) =>
                    LinearProgressIndicator(value: value),
              ),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: Text(
                  'Uploading media to cloud... please wait '
                  '(${(uploadProgress! * 100).round()}%)',
                  style: Theme.of(context).textTheme.labelSmall,
                ),
              ),
              const SizedBox(height: 8),
            ],
            Row(
              children: [
                Expanded(
                  child: DropdownButton<String>(
                    value: postType,
                    isExpanded: true,
                    underline: const SizedBox.shrink(),
                    items: const [
                      DropdownMenuItem(
                        value: 'post',
                        child: Text('Link Stream'),
                      ),
                      DropdownMenuItem(
                        value: 'story',
                        child: Text('Daily Moment'),
                      ),
                      DropdownMenuItem(value: 'reel', child: Text('Link Clip')),
                      DropdownMenuItem(value: 'event', child: Text('Event')),
                    ],
                    onChanged: (value) {
                      if (value != null) onPostTypeChanged(value);
                    },
                  ),
                ),
                FilledButton(
                  onPressed: isPosting ? null : onPost,
                  child: isPosting
                      ? const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                            SizedBox(width: 8),
                            Text('Publishing...'),
                          ],
                        )
                      : const Text('Publish'),
                ),
              ],
            ),
            if (selectedMedia != null)
              ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: Container(
                  height: 220,
                  width: double.infinity,
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  alignment: Alignment.center,
                  child:
                      (selectedMediaName?.toLowerCase().endsWith('.mp4') ??
                              false) ||
                          (selectedMediaName?.toLowerCase().endsWith('.mov') ??
                              false) ||
                          (selectedMediaName?.toLowerCase().endsWith('.m4v') ??
                              false) ||
                          (selectedMediaName?.toLowerCase().endsWith('.webm') ??
                              false)
                      ? const Icon(
                          Icons.play_circle_outline,
                          size: 56,
                          color: Color(0xFF0D47A1),
                        )
                      : Image.memory(
                          selectedMedia!,
                          fit: BoxFit.contain,
                          width: double.infinity,
                          height: 220,
                        ),
                ),
              ),
            if (selectedMediaName != null)
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.attach_file),
                title: Text(
                  selectedMediaName!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: IconButton(
                  tooltip: 'Remove attachment',
                  onPressed: isPosting ? null : onClearMedia,
                  icon: const Icon(Icons.close),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _TaggedPostTextEditor extends StatefulWidget {
  const _TaggedPostTextEditor({
    required this.controller,
    required this.candidates,
    required this.taggedPeople,
    required this.onAdd,
    required this.onRemove,
    this.onSubmitted,
  });

  final TextEditingController controller;
  final List<Map<String, dynamic>> candidates;
  final List<Map<String, dynamic>> taggedPeople;
  final ValueChanged<Map<String, dynamic>> onAdd;
  final ValueChanged<Map<String, dynamic>> onRemove;
  final VoidCallback? onSubmitted;

  @override
  State<_TaggedPostTextEditor> createState() => _TaggedPostTextEditorState();
}

class _TaggedPostTextEditorState extends State<_TaggedPostTextEditor> {
  List<Map<String, dynamic>> _suggestions = [];
  int? _mentionStart;
  int? _mentionEnd;

  void _updateSuggestions(String text) {
    final cursor = widget.controller.selection.baseOffset;
    if (cursor < 0 || cursor > text.length) {
      setState(() => _suggestions = []);
      return;
    }
    final match = RegExp(r'@([^\s@]*)$').firstMatch(text.substring(0, cursor));
    if (match == null) {
      setState(() => _suggestions = []);
      return;
    }
    final query = (match.group(1) ?? '').toLowerCase();
    final matches = widget.candidates
        .where((person) {
          final name = '${person['full_name'] ?? ''}';
          final compactName = name.replaceAll(RegExp(r'\s+'), '').toLowerCase();
          return query.isEmpty ||
              compactName.startsWith(query) ||
              name.toLowerCase().contains(query);
        })
        .take(5)
        .toList();
    setState(() {
      _mentionStart = match.start;
      _mentionEnd = cursor;
      _suggestions = matches;
    });
  }

  void _selectSuggestion(Map<String, dynamic> person) {
    final start = _mentionStart;
    final end = _mentionEnd;
    if (start == null || end == null) return;
    final name = '${person['full_name'] ?? 'friend'}';
    final mention = '@${name.replaceAll(RegExp(r'\s+'), '')} ';
    final nextText = widget.controller.text.replaceRange(start, end, mention);
    widget.controller.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: start + mention.length),
    );
    widget.onAdd(person);
    setState(() => _suggestions = []);
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: widget.controller,
          textCapitalization: TextCapitalization.sentences,
          maxLength: 50000,
          decoration: InputDecoration(
            hintText: 'Write something... Type @ to mention a connection.',
            contentPadding: EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            suffixIcon: InputLanguagePickerButton(
              controller: widget.controller,
            ),
          ),
          minLines: 2,
          maxLines: 5,
          onChanged: _updateSuggestions,
          onSubmitted: (_) => widget.onSubmitted?.call(),
        ),
        if (_suggestions.isNotEmpty)
          Card(
            margin: const EdgeInsets.only(top: 2, bottom: 8),
            child: Column(
              children: [
                for (final person in _suggestions)
                  ListTile(
                    dense: true,
                    leading: const Icon(Icons.person_outline),
                    title: Text('${person['full_name'] ?? 'Connection'}'),
                    onTap: () => _selectSuggestion(person),
                  ),
              ],
            ),
          ),
        if (widget.taggedPeople.isNotEmpty)
          Wrap(
            spacing: 6,
            children: [
              for (final person in widget.taggedPeople)
                InputChip(
                  avatar: const Icon(Icons.person, size: 16),
                  label: Text('${person['full_name'] ?? 'Connection'}'),
                  onDeleted: () => widget.onRemove(person),
                ),
            ],
          ),
      ],
    );
  }
}

class _ComposerAction extends StatelessWidget {
  const _ComposerAction({
    required this.icon,
    required this.label,
    required this.color,
    required this.onTap,
    this.suppressSplash = false,
  });

  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback? onTap;
  final bool suppressSplash;

  @override
  Widget build(BuildContext context) {
    final button = TextButton.icon(
      onPressed: onTap,
      icon: Icon(icon, color: color, size: 20),
      label: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.labelSmall,
      ),
      style: TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 8),
        overlayColor: suppressSplash ? Colors.transparent : null,
        splashFactory: suppressSplash ? NoSplash.splashFactory : null,
      ),
    );
    if (!suppressSplash) return button;
    return Theme(
      data: Theme.of(context).copyWith(
        highlightColor: Colors.transparent,
        hoverColor: Colors.transparent,
      ),
      child: button,
    );
  }
}

class _StoriesStrip extends StatelessWidget {
  const _StoriesStrip({
    required this.stories,
    required this.baseUrl,
    required this.profile,
    required this.onCreateStory,
    required this.onOpenStory,
  });

  final List<Map<String, dynamic>> stories;
  final String baseUrl;
  final Map<String, dynamic> profile;
  final VoidCallback onCreateStory;
  final ValueChanged<Map<String, dynamic>> onOpenStory;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 194,
      child: ListView.separated(
        padding: const EdgeInsets.symmetric(vertical: 4),
        scrollDirection: Axis.horizontal,
        itemCount: stories.length + 1,
        separatorBuilder: (_, _) => const SizedBox(width: 10),
        itemBuilder: (context, index) {
          if (index == 0) {
            final profilePhoto = profile['profile_photo']?.toString();
            return _StoryTile(
              onTap: onCreateStory,
              background: const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [Color(0xFF0D47A1), Color(0xFF547EB3)],
              ),
              child: Stack(
                children: [
                  Positioned(
                    left: 0,
                    right: 0,
                    top: 0,
                    height: 120,
                    child: profilePhoto == null
                        ? const Icon(
                            Icons.person,
                            color: Colors.white70,
                            size: 72,
                          )
                        : ClipRRect(
                            borderRadius: BorderRadius.circular(14),
                            child: Image.network(
                              _absoluteMediaUrl(baseUrl, profilePhoto),
                              fit: BoxFit.cover,
                              filterQuality: FilterQuality.high,
                            ),
                          ),
                  ),
                  Align(
                    alignment: Alignment.bottomCenter,
                    child: Container(
                      height: 64,
                      width: double.infinity,
                      color: Theme.of(context).colorScheme.surface,
                      padding: const EdgeInsets.only(top: 18),
                      child: Center(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            '+ Share a Moment',
                            maxLines: 1,
                            style: Theme.of(context).textTheme.labelLarge
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    left: 36,
                    bottom: 43,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: onCreateStory,
                      child: const SizedBox(
                        width: 38,
                        height: 38,
                        child: Center(
                          child: CircleAvatar(
                            radius: 15,
                            backgroundColor: Color(0xFF0D47A1),
                            child: Icon(
                              Icons.add,
                              color: Colors.white,
                              size: 20,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            );
          }
          final story = stories[index - 1];
          final mediaUrl = story['media_url'] as String?;
          final authorPhoto = story['author_profile_photo'] as String?;
          final authorName =
              story['author_name']?.toString() ?? 'Deng Link member';
          return _StoryTile(
            onTap: () => onOpenStory(story),
            image: mediaUrl != null && story['media_type'] == 'image'
                ? NetworkImage(_absoluteMediaUrl(baseUrl, mediaUrl))
                : null,
            background: const LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.transparent, Colors.black87],
              stops: [0.35, 1],
            ),
            child: Stack(
              children: [
                if (story['media_type'] == 'video')
                  const Center(
                    child: Icon(
                      Icons.play_circle_fill,
                      size: 42,
                      color: Colors.white,
                    ),
                  ),
                Positioned(
                  top: 10,
                  left: 10,
                  child: Container(
                    padding: const EdgeInsets.all(2.5),
                    decoration: const BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: LinearGradient(
                        colors: [Color(0xFF0D47A1), Color(0xFFF59E0B)],
                      ),
                    ),
                    child: DengLinkAvatar(
                      imageUrl: authorPhoto == null
                          ? null
                          : _absoluteMediaUrl(baseUrl, authorPhoto),
                      fallbackText: authorName,
                      radius: 18,
                      backgroundColor: Colors.white,
                    ),
                  ),
                ),
                Positioned(
                  left: 10,
                  right: 8,
                  bottom: 10,
                  child: Text(
                    authorName,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                      shadows: [Shadow(blurRadius: 6, color: Colors.black87)],
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _StoryTile extends StatelessWidget {
  const _StoryTile({
    required this.onTap,
    required this.background,
    required this.child,
    this.image,
  });

  final VoidCallback onTap;
  final LinearGradient background;
  final Widget child;
  final ImageProvider? image;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        width: 112,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          boxShadow: const [
            BoxShadow(
              color: Colors.black26,
              blurRadius: 2,
              offset: Offset(0, 1),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(16),
          child: Container(
            decoration: BoxDecoration(
              image: image == null
                  ? null
                  : DecorationImage(image: image!, fit: BoxFit.cover),
            ),
            child: DecoratedBox(
              decoration: BoxDecoration(gradient: background),
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}

class _PostCard extends StatelessWidget {
  const _PostCard({
    required this.post,
    required this.baseUrl,
    required this.currentUserId,
    required this.currentUserProfilePhoto,
    required this.canEdit,
    required this.onComment,
    required this.onShare,
    required this.onSave,
    required this.onReact,
    required this.onEdit,
    required this.onDelete,
    required this.onTogglePin,
    required this.onCopyLink,
    required this.onToggleNotifications,
    required this.notificationsOff,
    required this.onHide,
    required this.onReport,
    required this.onOpenProfile,
  });

  final Map<String, dynamic> post;
  final String baseUrl;
  final int currentUserId;
  final String? currentUserProfilePhoto;
  final bool canEdit;
  final VoidCallback onComment;
  final VoidCallback onShare;
  final VoidCallback onSave;
  final VoidCallback onReact;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final VoidCallback onTogglePin;
  final VoidCallback onCopyLink;
  final VoidCallback onToggleNotifications;
  final bool notificationsOff;
  final VoidCallback onHide;
  final VoidCallback onReport;
  final VoidCallback onOpenProfile;

  @override
  Widget build(BuildContext context) {
    final name = post['author_name']?.toString() ?? 'Deng Link member';
    final isOwnPost = int.tryParse('${post['author_id']}') == currentUserId;
    final profilePhoto =
        (post['avatar_url'] ??
                post['profile_pic'] ??
                post['author_profile_photo'] ??
                (isOwnPost ? currentUserProfilePhoto : null))
            ?.toString();
    final content = post['content']?.toString() ?? '';
    final likes = post['likes_count'] ?? 0;
    final comments = post['comments_count'] ?? 0;
    final liked = post['liked_by_me'] == true;
    final saved = post['saved_by_me'] == true;
    final myReaction = post['my_reaction']?.toString();
    final reactions = post['reactions'] is Map
        ? Map<String, dynamic>.from(post['reactions'] as Map)
        : <String, dynamic>{};
    final taggedPeople = (post['tagged_people'] as List? ?? [])
        .whereType<Map<String, dynamic>>()
        .toList();
    const reactionLabels = {
      'like': ('❤️', 'Cheer'),
      'love': ('❤️', 'Love'),
      'haha': ('😂', 'Haha'),
      'wow': ('😮', 'Wow'),
      'sad': ('😢', 'Sad'),
      'fire': ('🔥', 'Fire'),
    };
    return Card(
      elevation: 1.5,
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 14, 14, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Stack(
                  clipBehavior: Clip.none,
                  children: [
                    InkWell(
                      customBorder: const CircleBorder(),
                      onTap: onOpenProfile,
                      child: DengLinkAvatar(
                        imageUrl: profilePhoto == null
                            ? null
                            : _absoluteMediaUrl(baseUrl, profilePhoto),
                        fallbackText: name,
                      ),
                    ),
                    if (post['author_is_online'] == true)
                      Positioned(
                        right: -1,
                        bottom: -1,
                        child: Container(
                          width: 13,
                          height: 13,
                          decoration: BoxDecoration(
                            color: const Color(0xFF31A24C),
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: Theme.of(context).colorScheme.surface,
                              width: 2,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: InkWell(
                              onTap: onOpenProfile,
                              child: Text(
                                name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ),
                          if (post['author_is_verified'] == true) ...[
                            const SizedBox(width: 4),
                            const Icon(
                              Icons.verified,
                              size: 16,
                              color: Color(0xFF1877F2),
                            ),
                          ],
                        ],
                      ),
                      Row(
                        children: [
                          Text(
                            _timeAgo(post['created_at']),
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            '·',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                          const SizedBox(width: 4),
                          const Icon(Icons.public, size: 13),
                        ],
                      ),
                    ],
                  ),
                ),
                PopupMenuButton<String>(
                  tooltip: 'Post options',
                  onSelected: (action) {
                    switch (action) {
                      case 'edit':
                        onEdit();
                      case 'pin':
                        onTogglePin();
                      case 'save':
                        onSave();
                      case 'copy':
                        onCopyLink();
                      case 'notifications':
                        onToggleNotifications();
                      case 'delete':
                        onDelete();
                      case 'hide':
                        onHide();
                      case 'report':
                        onReport();
                    }
                  },
                  itemBuilder: (context) => [
                    if (isOwnPost && canEdit)
                      const PopupMenuItem(
                        value: 'edit',
                        child: Text('Edit Post'),
                      ),
                    if (isOwnPost)
                      PopupMenuItem(
                        value: 'pin',
                        child: Text(
                          post['is_pinned'] == true
                              ? 'Unpin from Profile'
                              : 'Pin to Profile',
                        ),
                      ),
                    PopupMenuItem(
                      value: 'save',
                      child: Text(saved ? 'Unsave Post' : 'Save Post'),
                    ),
                    const PopupMenuItem(
                      value: 'copy',
                      child: Text('Copy Link'),
                    ),
                    if (isOwnPost)
                      PopupMenuItem(
                        value: 'notifications',
                        child: Text(
                          notificationsOff
                              ? 'Turn On Notifications'
                              : 'Turn Off Notifications',
                        ),
                      ),
                    if (isOwnPost)
                      const PopupMenuItem(
                        value: 'delete',
                        child: Text('Erase Post'),
                      )
                    else ...[
                      const PopupMenuItem(
                        value: 'hide',
                        child: Text('Hide Post'),
                      ),
                      const PopupMenuItem(
                        value: 'report',
                        child: Text('Report Post'),
                      ),
                    ],
                  ],
                  icon: const Icon(Icons.more_vert),
                ),
              ],
            ),
            if (taggedPeople.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                'with ${taggedPeople.map((person) => person['full_name']).join(', ')}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            if ((post['headline'] as String?)?.isNotEmpty == true) ...[
              const SizedBox(height: 12),
              Text(
                post['headline'] as String,
                style: Theme.of(context).textTheme.titleLarge
                    ?.copyWith(fontWeight: FontWeight.w800),
              ),
            ],
            if (content.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(content),
            ],
            if (post['mood'] is String &&
                (post['mood'] as String).isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                '${post['mood']}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            if (post['edited'] == true) ...[
              const SizedBox(height: 4),
              Text('(Edited)', style: Theme.of(context).textTheme.bodySmall),
            ],
            if (post['media_url'] != null) ...[
              const SizedBox(height: 12),
              _PostMedia(post: post, baseUrl: baseUrl),
            ],
            const SizedBox(height: 10),
            Row(
              children: [
                const Icon(
                  Icons.favorite_rounded,
                  size: 16,
                  color: Color(0xFFF59E0B),
                ),
                const SizedBox(width: 5),
                Text('$likes'),
                const Spacer(),
                TextButton(
                  onPressed: onComment,
                  child: Text('$comments replies'),
                ),
              ],
            ),
            if (reactions.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Wrap(
                  spacing: 4,
                  children: [
                    for (final entry in reactions.entries)
                      Text(
                        '${reactionLabels[entry.key]?.$1 ?? '👍'} ${entry.value}',
                        style: Theme.of(context).textTheme.labelSmall,
                      ),
                  ],
                ),
              ),
            const Divider(height: 1),
            Row(
              children: [
                Expanded(
                  child: GestureDetector(
                    onLongPress: onReact,
                    child: TextButton.icon(
                      onPressed: onReact,
                      icon: myReaction == null
                          ? Icon(
                              liked
                                  ? Icons.favorite_rounded
                                  : Icons.favorite_border_rounded,
                              color: liked
                                  ? Theme.of(context).colorScheme.primary
                                  : null,
                            )
                          : Text(reactionLabels[myReaction]?.$1 ?? '👍'),
                      label: Text(
                        reactionLabels[myReaction]?.$2 ?? 'Cheer',
                        style: TextStyle(
                          color: liked
                              ? Theme.of(context).colorScheme.primary
                              : null,
                        ),
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: TextButton.icon(
                    onPressed: onComment,
                    icon: const Icon(Icons.forum_rounded),
                    label: const Text('Reply'),
                  ),
                ),
                Expanded(
                  child: TextButton.icon(
                    onPressed: onShare,
                    icon: const Icon(Icons.campaign_rounded),
                    label: const Text('Spread'),
                  ),
                ),
                IconButton(
                  tooltip: saved
                      ? 'Remove from Saved Vault'
                      : 'Save to Saved Vault',
                  onPressed: onSave,
                  icon: Icon(
                    saved ? Icons.bookmark : Icons.bookmark_border,
                    color: saved ? Theme.of(context).colorScheme.primary : null,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _PostMedia extends StatelessWidget {
  const _PostMedia({
    required this.post,
    required this.baseUrl,
    this.height = 300,
  });

  final Map<String, dynamic> post;
  final String baseUrl;
  final double height;

  @override
  Widget build(BuildContext context) {
    final mediaUrl = post['media_url'] as String?;
    if (mediaUrl == null) return const SizedBox.shrink();
    if (post['media_type'] == 'image') {
      return ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Image.network(
          _absoluteMediaUrl(baseUrl, mediaUrl),
          width: double.infinity,
          height: height,
          fit: BoxFit.cover,
          filterQuality: FilterQuality.high,
          errorBuilder: (context, error, stackTrace) =>
              _mediaPlaceholder(context),
        ),
      );
    }
    return _InlinePostVideo(
      url: _absoluteMediaUrl(baseUrl, mediaUrl),
      height: height,
    );
  }

  Widget _mediaPlaceholder(BuildContext context) {
    return Container(
      height: height,
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: const Center(child: Icon(Icons.broken_image_outlined, size: 42)),
    );
  }
}

class _InlinePostVideo extends StatelessWidget {
  const _InlinePostVideo({required this.url, required this.height});

  final String url;
  final double height;

  @override
  Widget build(BuildContext context) {
    return InteractiveVideoPlayer(
      url: url,
      height: height,
      autoPlay: true,
    );
  }
}

String _timeAgo(dynamic value) {
  final createdAt = DateTime.tryParse('$value')?.toLocal();
  if (createdAt == null) return 'Just now';
  final elapsed = DateTime.now().difference(createdAt);
  if (elapsed.inSeconds < 60) return 'Just now';
  if (elapsed.inMinutes < 60) return '${elapsed.inMinutes}m';
  if (elapsed.inHours < 24) return '${elapsed.inHours}h';
  if (elapsed.inDays < 7) return '${elapsed.inDays}d';
  return formatDateDmy(createdAt);
}

bool _postWithinEditWindow(Map<String, dynamic> post) {
  if (post['can_edit'] is bool) return post['can_edit'] == true;
  final createdAt = DateTime.tryParse('${post['created_at']}')?.toLocal();
  if (createdAt == null) return false;
  final age = DateTime.now().difference(createdAt);
  return age >= Duration.zero && age <= const Duration(minutes: 30);
}

Future<void> _showEmojiStickerPicker(
  BuildContext context,
  TextEditingController controller,
) async {
  final choice = await showDengLinkEmojiPicker(context);
  if (choice != null) {
    insertAtSelection(controller, choice.insertText);
  }
}

String _absoluteMediaUrl(String baseUrl, String mediaUrl) {
  final uri = Uri.parse(mediaUrl);
  return uri.hasScheme
      ? mediaUrl
      : Uri.parse(baseUrl).resolve(mediaUrl).toString();
}

class _EmptyTab extends StatelessWidget {
  const _EmptyTab({
    required this.icon,
    required this.title,
    required this.detail,
  });

  final IconData icon;
  final String title;
  final String detail;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircleAvatar(
              radius: 38,
              backgroundColor: Theme.of(context).colorScheme.primaryContainer,
              child: Icon(
                icon,
                size: 34,
                color: Theme.of(context).colorScheme.primary,
              ),
            ),
            const SizedBox(height: 16),
            Text(title, style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 6),
            Text(detail, textAlign: TextAlign.center),
          ],
        ),
      ),
    );
  }
}

class _FeedError extends StatelessWidget {
  const _FeedError({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.cloud_off_outlined, size: 40),
            const SizedBox(height: 12),
            Text(message, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            FilledButton.tonal(
              onPressed: onRetry,
              child: const Text('Try again'),
            ),
          ],
        ),
      ),
    );
  }
}

class _SectionHeading extends StatelessWidget {
  const _SectionHeading({required this.title, required this.count});

  final String title;
  final int count;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 10, bottom: 6),
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              style: Theme.of(context).textTheme.titleMedium
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
          Text('$count', style: Theme.of(context).textTheme.labelLarge),
        ],
      ),
    );
  }
}

class _FriendAvatar extends StatelessWidget {
  const _FriendAvatar({
    required this.name,
    required this.isOnline,
    required this.profilePhoto,
    required this.baseUrl,
  });

  final String name;
  final bool isOnline;
  final String? profilePhoto;
  final String baseUrl;

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        DengLinkAvatar(
          imageUrl: profilePhoto == null
              ? null
              : _absoluteMediaUrl(baseUrl, profilePhoto!),
          fallbackText: name,
        ),
        if (isOnline)
          Positioned(
            right: 0,
            bottom: 0,
            child: Container(
              width: 12,
              height: 12,
              decoration: BoxDecoration(
                color: Colors.green,
                shape: BoxShape.circle,
                border: Border.all(
                  color: Theme.of(context).colorScheme.surface,
                  width: 2,
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _CommentsSheet extends StatefulWidget {
  const _CommentsSheet({
    required this.api,
    required this.post,
    required this.currentUserId,
    required this.onOpenProfile,
    required this.onCommentsCountChanged,
  });

  final ApiService api;
  final Map<String, dynamic> post;
  final int currentUserId;
  final ValueChanged<Map<String, dynamic>> onOpenProfile;
  final ValueChanged<int> onCommentsCountChanged;

  @override
  State<_CommentsSheet> createState() => _CommentsSheetState();
}

class _CommentsSheetState extends State<_CommentsSheet> {
  final TextEditingController _controller = TextEditingController();
  final List<Map<String, dynamic>> _comments = [];
  late final StreamSubscription<Map<String, dynamic>> _subscription;
  bool _loading = true;
  bool _sending = false;
  Map<String, dynamic>? _replyingTo;
  Uint8List? _attachmentBytes;
  String? _attachmentName;
  String? _error;

  @override
  void initState() {
    super.initState();
    _subscription = widget.api.events.listen(_handleEvent);
    unawaited(_loadComments());
  }

  @override
  void dispose() {
    _subscription.cancel();
    _controller.dispose();
    super.dispose();
  }

  Future<void> _loadComments() async {
    try {
      final comments = await widget.api.getComments(widget.post['id'] as int);
      if (!mounted) return;
      setState(() {
        _comments
          ..clear()
          ..addAll(comments);
        _loading = false;
        _error = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _safeHomeError(error);
      });
    }
  }

  void _handleEvent(Map<String, dynamic> event) {
    if (event['post_id'] != widget.post['id']) {
      return;
    }
    if (event['type'] == 'new_comment' &&
        event['comment'] is Map<String, dynamic>) {
      _appendComment(
        event['comment'] as Map<String, dynamic>,
        event['comments_count'],
      );
    } else if (event['type'] == 'comment_updated' &&
        event['comment'] is Map<String, dynamic>) {
      _replaceComment(event['comment'] as Map<String, dynamic>);
    } else if (event['type'] == 'comment_deleted') {
      _removeComment(event['comment_id'], event['comments_count']);
    } else if (event['type'] == 'comment_reaction') {
      final index = _comments.indexWhere(
        (item) => item['id'] == event['comment_id'],
      );
      if (index >= 0 && mounted) {
        setState(() {
          _comments[index] = {
            ..._comments[index],
            'reactions': event['reactions'],
            if (event['user_id'] == widget.currentUserId)
              'my_reaction': event['reaction'],
          };
        });
      }
    }
  }

  void _replaceComment(Map<String, dynamic> comment) {
    final index = _comments.indexWhere((item) => item['id'] == comment['id']);
    if (index < 0 || !mounted) return;
    setState(
      () => _comments[index] = {
        ..._comments[index],
        ...comment,
        'reactions': comment['reactions'] ?? _comments[index]['reactions'],
        'my_reaction':
            comment['my_reaction'] ?? _comments[index]['my_reaction'],
      },
    );
  }

  void _removeComment(dynamic commentId, dynamic count) {
    if (!mounted) return;
    setState(() {
      for (final comment in _comments) {
        if (comment['parent_comment_id'] == commentId) {
          comment['parent_comment_id'] = null;
        }
      }
      _comments.removeWhere((item) => item['id'] == commentId);
    });
    widget.onCommentsCountChanged(int.tryParse('$count') ?? _comments.length);
  }

  Future<void> _editComment(Map<String, dynamic> comment) async {
    final controller = TextEditingController(
      text: comment['content']?.toString() ?? '',
    );
    final value = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Edit Comment'),
        content: TextField(
          controller: controller,
          autofocus: true,
          textCapitalization: TextCapitalization.sentences,
          maxLength: 2000,
          minLines: 2,
          maxLines: 5,
          decoration: const InputDecoration(hintText: 'Write a comment...'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (value == null || value.isEmpty) return;
    try {
      final updated = await widget.api.updateComment(
        int.parse('${comment['id']}'),
        value,
      );
      _replaceComment(updated);
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = _safeHomeError(error),
        );
      }
    }
  }

  Future<void> _deleteComment(Map<String, dynamic> comment) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete Comment?'),
        content: const Text('This comment will be permanently removed.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      final result = await widget.api.deleteComment(
        int.parse('${comment['id']}'),
      );
      _removeComment(comment['id'], result['comments_count']);
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = _safeHomeError(error),
        );
      }
    }
  }

  void _appendComment(Map<String, dynamic> comment, dynamic count) {
    if (!mounted) return;
    setState(() {
      if (!_comments.any((item) => item['id'] == comment['id'])) {
        _comments.add(comment);
      }
    });
    final commentsCount = int.tryParse('$count') ?? _comments.length;
    widget.onCommentsCountChanged(commentsCount);
  }

  Future<void> _sendComment() async {
    final content = _controller.text.trim();
    if (content.isEmpty || _sending) return;
    final replyingTo = _replyingTo;
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      final result = _attachmentBytes == null
          ? await widget.api.addComment(
              widget.post['id'] as int,
              content,
              parentCommentId: int.tryParse('${replyingTo?['id']}'),
            )
          : await widget.api.addCommentWithMedia(
              widget.post['id'] as int,
              content,
              mediaBytes: _attachmentBytes!,
              mediaName: _attachmentName!,
              parentCommentId: int.tryParse('${replyingTo?['id']}'),
            );
      final comment = result['comment'];
      if (comment is Map<String, dynamic> && mounted) {
        _appendComment(comment, result['comments_count']);
        _controller.clear();
        setState(() {
          _replyingTo = null;
          _attachmentBytes = null;
          _attachmentName = null;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = _safeHomeError(error),
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _chooseCommentAttachment() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.image,
        withData: true,
      );
      if (result == null || result.files.isEmpty) return;
      final file = result.files.single;
      if (file.size > 5 * 1024 * 1024) {
        throw const ApiException('Comment images must be 5 MB or smaller.');
      }
      if (file.bytes == null) {
        throw const ApiException('Could not read the selected image.');
      }
      if (mounted) {
        setState(() {
          _attachmentBytes = file.bytes;
          _attachmentName = file.name;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = _safeHomeError(error),
        );
      }
    }
  }

  Future<void> _reactToComment(
    Map<String, dynamic> comment,
    String reaction,
  ) async {
    try {
      final result = await widget.api.setCommentReaction(
        int.parse('${comment['id']}'),
        reaction,
      );
      final index = _comments.indexWhere((item) => item['id'] == comment['id']);
      if (index >= 0 && mounted) {
        setState(() {
          _comments[index] = {
            ..._comments[index],
            'reactions': result['reactions'],
            'my_reaction': result['reaction'],
          };
        });
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = _safeHomeError(error),
        );
      }
    }
  }

  Future<void> _reportComment(Map<String, dynamic> comment) async {
    try {
      await widget.api.reportContent(
        contentType: 'comment',
        contentId: '${comment['id']}',
        reason: 'Inappropriate comment',
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Comment report submitted.')),
      );
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = _safeHomeError(error),
        );
      }
    }
  }

  Future<void> _showCommentActions(Map<String, dynamic> comment) async {
    final isOwnComment = comment['user_id'] == widget.currentUserId;
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Text('👏'),
              title: const Text('Cheer'),
              onTap: () => Navigator.pop(context, 'cheer'),
            ),
            ListTile(
              leading: const Text('❤️'),
              title: const Text('Love'),
              onTap: () => Navigator.pop(context, 'love'),
            ),
            ListTile(
              leading: const Text('🤝'),
              title: const Text('Support'),
              onTap: () => Navigator.pop(context, 'support'),
            ),
            ListTile(
              leading: const Icon(Icons.reply),
              title: const Text('Reply'),
              onTap: () => Navigator.pop(context, 'reply'),
            ),
            if (isOwnComment) ...[
              ListTile(
                leading: const Icon(Icons.edit_outlined),
                title: const Text('Edit'),
                onTap: () => Navigator.pop(context, 'edit'),
              ),
              ListTile(
                leading: const Icon(Icons.delete_outline, color: Colors.red),
                title: const Text(
                  'Delete',
                  style: TextStyle(color: Colors.red),
                ),
                onTap: () => Navigator.pop(context, 'delete'),
              ),
            ] else
              ListTile(
                leading: const Icon(Icons.flag_outlined),
                title: const Text('Report'),
                onTap: () => Navigator.pop(context, 'report'),
              ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'cheer':
      case 'love':
      case 'support':
        await _reactToComment(comment, action);
        break;
      case 'reply':
        setState(() => _replyingTo = comment);
        break;
      case 'edit':
        await _editComment(comment);
        break;
      case 'delete':
        await _deleteComment(comment);
        break;
      case 'report':
        await _reportComment(comment);
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.75,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Comments',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  Badge(
                    label: Text('${_comments.length}'),
                    child: const Icon(Icons.chat_bubble_outline, size: 20),
                  ),
                  const SizedBox(width: 8),
                  IconButton(
                    tooltip: 'Close',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _error != null && _comments.isEmpty
                  ? _FeedError(message: _error!, onRetry: _loadComments)
                  : _comments.isEmpty
                  ? const Center(child: Text('Be the first to comment.'))
                  : ListView.builder(
                      padding: const EdgeInsets.all(12),
                      itemCount: _comments.length,
                      itemBuilder: (context, index) {
                        final comment = _comments[index];
                        final reactions = comment['reactions'] is Map
                            ? Map<String, dynamic>.from(
                                comment['reactions'] as Map,
                              )
                            : <String, dynamic>{};
                        final nested = comment['parent_comment_id'] != null;
                        return Padding(
                          padding: EdgeInsetsDirectional.only(
                            start: nested ? 28 : 0,
                          ),
                          child: ListTile(
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 4,
                            ),
                            leading: InkWell(
                              customBorder: const CircleBorder(),
                              onTap: () => widget.onOpenProfile({
                                'id': comment['user_id'],
                              }),
                              child: const CircleAvatar(
                                child: Icon(Icons.person_outline),
                              ),
                            ),
                            title: GestureDetector(
                              onTap: () => widget.onOpenProfile({
                                'id': comment['user_id'],
                              }),
                              child: Text(
                                '${comment['author_name'] ?? 'Deng Link member'}',
                              ),
                            ),
                            subtitle: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                GestureDetector(
                                  onTap: () =>
                                      unawaited(_showCommentActions(comment)),
                                  onLongPress: () =>
                                      unawaited(_showCommentActions(comment)),
                                  child: Container(
                                    width: double.infinity,
                                    padding: const EdgeInsets.all(10),
                                    decoration: BoxDecoration(
                                      color: Theme.of(context)
                                          .colorScheme
                                          .surfaceContainerHighest,
                                      borderRadius: BorderRadius.circular(14),
                                    ),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          '${comment['content'] ?? ''}${comment['edited'] == true ? ' (Edited)' : ''}',
                                        ),
                                        if (comment['media_url'] is String)
                                          Padding(
                                            padding: const EdgeInsets.only(
                                              top: 6,
                                            ),
                                            child: Image.network(
                                              _absoluteMediaUrl(
                                                widget.api.baseUrl,
                                                comment['media_url'] as String,
                                              ),
                                              height: 180,
                                              fit: BoxFit.cover,
                                              filterQuality: FilterQuality.high,
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                                Wrap(
                                  spacing: 4,
                                  children: [
                                    TextButton.icon(
                                      onPressed: () => unawaited(
                                        _reactToComment(comment, 'cheer'),
                                      ),
                                      icon: const Text('👏'),
                                      label: Text(
                                        'Cheer ${reactions['cheer'] ?? 0}',
                                        style: TextStyle(
                                          fontWeight:
                                              comment['my_reaction'] == 'cheer'
                                              ? FontWeight.w800
                                              : FontWeight.normal,
                                        ),
                                      ),
                                    ),
                                    TextButton.icon(
                                      onPressed: () => setState(() {
                                        _replyingTo = comment;
                                      }),
                                      icon: const Icon(Icons.reply, size: 18),
                                      label: const Text('Reply'),
                                    ),
                                    if (comment['user_id'] ==
                                        widget.currentUserId) ...[
                                      TextButton.icon(
                                        onPressed: () =>
                                            unawaited(_editComment(comment)),
                                        icon: const Icon(
                                          Icons.edit_outlined,
                                          size: 16,
                                        ),
                                        label: const Text('Edit'),
                                      ),
                                      TextButton.icon(
                                        onPressed: () =>
                                            unawaited(_deleteComment(comment)),
                                        icon: const Icon(
                                          Icons.delete_outline,
                                          size: 16,
                                        ),
                                        label: const Text('Delete'),
                                      ),
                                    ] else
                                      TextButton.icon(
                                        onPressed: () =>
                                            unawaited(_reportComment(comment)),
                                        icon: const Icon(
                                          Icons.flag_outlined,
                                          size: 16,
                                        ),
                                        label: const Text('Report'),
                                      ),
                                  ],
                                ),
                              ],
                            ),
                            trailing: comment['user_id'] == widget.currentUserId
                                ? IconButton(
                                    tooltip: 'Comment actions',
                                    onPressed: () =>
                                        unawaited(_showCommentActions(comment)),
                                    icon: const Icon(Icons.more_vert),
                                  )
                                : null,
                          ),
                        );
                      },
                    ),
            ),
            if (_error != null && _comments.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            SafeArea(
              top: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_replyingTo != null || _attachmentName != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              _replyingTo != null
                                  ? 'Replying to ${_replyingTo!['author_name']}'
                                  : 'Attached: $_attachmentName',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          IconButton(
                            tooltip: 'Clear reply or attachment',
                            onPressed: () => setState(() {
                              _replyingTo = null;
                              _attachmentBytes = null;
                              _attachmentName = null;
                            }),
                            icon: const Icon(Icons.close, size: 18),
                          ),
                        ],
                      ),
                    ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                    child: Row(
                      children: [
                        IconButton(
                          tooltip: 'Add photo or GIF',
                          onPressed: _sending
                              ? null
                              : () => unawaited(_chooseCommentAttachment()),
                          icon: const Icon(Icons.image_outlined),
                        ),
                        Expanded(
                          child: TextField(
                            controller: _controller,
                            textCapitalization: TextCapitalization.sentences,
                            textInputAction: TextInputAction.send,
                            onSubmitted: (_) => _sendComment(),
                            decoration: InputDecoration(
                              hintText: 'Write a comment...',
                              suffixIcon: InputLanguagePickerButton(
                                controller: _controller,
                              ),
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: 'Emoji & Stickers',
                          onPressed: () => unawaited(
                            _showEmojiStickerPicker(context, _controller),
                          ),
                          icon: const Icon(Icons.emoji_emotions_outlined),
                        ),
                        IconButton.filled(
                          tooltip: 'Send comment',
                          onPressed: _sending ? null : _sendComment,
                          icon: _sending
                              ? const SizedBox.square(
                                  dimension: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.send),
                        ),
                      ],
                    ),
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

class _ReelPage extends StatefulWidget {
  const _ReelPage({
    required this.post,
    required this.baseUrl,
    required this.currentUserId,
    required this.currentUserProfilePhoto,
    required this.canEdit,
    required this.onLike,
    required this.onComment,
    required this.onShare,
    required this.onEdit,
    required this.onDelete,
    required this.onSave,
    required this.onTogglePin,
    required this.onCopyLink,
    required this.onToggleNotifications,
    required this.notificationsOff,
    required this.onHide,
    required this.onReport,
  });

  final Map<String, dynamic> post;
  final String baseUrl;
  final int currentUserId;
  final String? currentUserProfilePhoto;
  final bool canEdit;
  final VoidCallback onLike;
  final VoidCallback onComment;
  final VoidCallback onShare;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final VoidCallback onSave;
  final VoidCallback onTogglePin;
  final VoidCallback onCopyLink;
  final VoidCallback onToggleNotifications;
  final bool notificationsOff;
  final VoidCallback onHide;
  final VoidCallback onReport;

  @override
  State<_ReelPage> createState() => _ReelPageState();
}

class _ReelPageState extends State<_ReelPage> with RouteAware {
  VideoPlayerController? _controller;
  String? _videoError;
  bool _isMuted = true;
  bool _isVisible = false;
  double _visibleFraction = 0;
  int _visibilityGeneration = 0;
  final Key _visibilityKey = UniqueKey();
  ModalRoute<dynamic>? _route;
  StreamSubscription<bool>? _userGestureSubscription;

  @override
  void initState() {
    super.initState();
    _userGestureSubscription = FeedVideoPlayback.userGestures.listen((_) {
      unawaited(_enableAudiblePlayback());
    });
    _initializeVideo();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of<dynamic>(context);
    if (route == _route) return;
    if (_route != null) feedVideoRouteObserver.unsubscribe(this);
    _route = route;
    if (route != null) feedVideoRouteObserver.subscribe(this, route);
  }

  @override
  void didPushNext() {
    unawaited(_setVisible(false));
  }

  @override
  void didPopNext() {
    if (_visibleFraction >= 0.5) unawaited(_setVisible(true));
  }

  Future<void> _setVisible(bool visible) async {
    _isVisible = visible;
    final generation = ++_visibilityGeneration;
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    if (!visible) {
      await FeedVideoPlayback.pause(controller);
      return;
    }
    if (controller.value.isPlaying) return;
    try {
      await controller.setVolume(_isMuted ? 0.0 : 1.0);
      if (!mounted || generation != _visibilityGeneration || !_isVisible) {
        return;
      }
      await _playVisibleController(controller);
    } catch (error) {
      if (mounted) {
        setState(() => _videoError = 'Unable to play this clip. Please retry.');
      }
    }
  }

  Future<void> _playVisibleController(
    VideoPlayerController controller,
  ) async {
    try {
      await controller.play();
    } catch (error) {
      if (!kIsWeb || FeedVideoPlayback.hasUserGesture || _isMuted) rethrow;
      await controller.setVolume(0.0);
      await controller.play();
      if (mounted) setState(() => _isMuted = true);
    }
    clearBrowserMediaSession();
  }

  Future<void> _enableAudiblePlayback() async {
    final controller = _controller;
    if (!_isVisible ||
        controller == null ||
        !controller.value.isInitialized) {
      return;
    }
    try {
      await controller.setVolume(1.0);
      if (!controller.value.isPlaying) await controller.play();
      if (mounted) setState(() => _isMuted = false);
      clearBrowserMediaSession();
    } on Object catch (error) {
      debugPrint('Could not unmute the visible Link Clip: $error');
    }
  }

  @override
  void didUpdateWidget(covariant _ReelPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.baseUrl != widget.baseUrl ||
        oldWidget.post['media_url'] != widget.post['media_url']) {
      final previousController = _controller;
      _controller = null;
      if (previousController != null) {
        FeedVideoPlayback.unregister(previousController);
        unawaited(previousController.dispose());
      }
      _videoError = null;
      _isMuted = true;
      _initializeVideo();
    }
  }

  Future<void> _initializeVideo() async {
    final mediaUrl = widget.post['media_url'] as String?;
    if (mediaUrl == null || widget.post['media_type'] != 'video') return;
    final videoUrl = _absoluteMediaUrl(widget.baseUrl, mediaUrl);
    final uri = Uri.tryParse(videoUrl);
    if (uri == null || !uri.hasScheme) {
      if (mounted) {
        setState(() => _videoError = 'Unable to load this clip. Please retry.');
      }
      return;
    }
    final controller = VideoPlayerController.networkUrl(uri);
    _controller = controller;
    FeedVideoPlayback.register(controller);
    try {
      await controller
          .initialize()
          .timeout(const Duration(seconds: 25));
      await controller.setLooping(true);
      await controller.setVolume(0.0);
      if (!mounted || !identical(controller, _controller)) return;
      if (_isVisible) {
        await _playVisibleController(controller);
        if (FeedVideoPlayback.hasUserGesture) {
          await _enableAudiblePlayback();
        }
      }
      if (mounted) setState(() {});
    } catch (error) {
      if (mounted && identical(controller, _controller)) {
        FeedVideoPlayback.unregister(controller);
        await controller.dispose();
        _controller = null;
        setState(() => _videoError = 'Unable to load this clip. Please retry.');
      }
    }
  }

  Future<void> _togglePlayback() async {
    final controller = _controller;
    if (controller == null) return;
    try {
      if (controller.value.isPlaying) {
        await controller.pause();
        clearBrowserMediaSession();
      } else {
        final unmute = FeedVideoPlayback.hasUserGesture;
        await controller.setVolume(unmute || !_isMuted ? 1.0 : 0.0);
        await controller.play();
        clearBrowserMediaSession();
        if (unmute && mounted) setState(() => _isMuted = false);
      }
      if (mounted) setState(() {});
    } catch (error) {
      if (mounted) {
        setState(() => _videoError = 'Unable to play this clip. Please retry.');
      }
    }
  }

  Future<void> _toggleMute() async {
    final controller = _controller;
    if (controller == null) return;
    final muted = !_isMuted;
    try {
      await controller.setVolume(muted ? 0.0 : 1.0);
      clearBrowserMediaSession();
      if (mounted) setState(() => _isMuted = muted);
    } catch (error) {
      if (mounted) {
        setState(() => _videoError = 'Unable to update clip audio.');
      }
    }
  }

  @override
  void dispose() {
    feedVideoRouteObserver.unsubscribe(this);
    final controller = _controller;
    _controller = null;
    if (controller != null) {
      FeedVideoPlayback.unregister(controller);
      unawaited(controller.dispose());
    }
    unawaited(_userGestureSubscription?.cancel());
    super.dispose();
  }

  void _onVisibilityChanged(VisibilityInfo info) {
    _visibleFraction = info.visibleFraction;
    unawaited(_setVisible(_visibleFraction >= 0.5));
  }

  Widget _videoContent(BuildContext context) {
    final mediaUrl = widget.post['media_url'] as String?;
    final controller = _controller;
    if (mediaUrl == null) {
      return const Center(
        child: Icon(
          Icons.video_library_outlined,
          color: Colors.white,
          size: 64,
        ),
      );
    }
    if (widget.post['media_type'] == 'image') {
      return Image.network(
        _absoluteMediaUrl(widget.baseUrl, mediaUrl),
        fit: BoxFit.cover,
        filterQuality: FilterQuality.high,
        errorBuilder: (context, error, stackTrace) => const Center(
          child: Icon(
            Icons.broken_image_outlined,
            color: Colors.white,
            size: 52,
          ),
        ),
      );
    }
    final posterUrl = cloudinaryVideoPosterUrl(
      _absoluteMediaUrl(widget.baseUrl, mediaUrl),
    );
    final poster = posterUrl == null
        ? const SizedBox.expand()
        : Image.network(
            posterUrl,
            fit: BoxFit.cover,
            errorBuilder: (context, error, stackTrace) =>
                const SizedBox.expand(),
          );
    if (_videoError != null) {
      return Stack(
        fit: StackFit.expand,
        children: [
          poster,
          Center(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Text(
                'Unable to play this reel: $_videoError',
                style: const TextStyle(color: Colors.white),
                textAlign: TextAlign.center,
              ),
            ),
          ),
        ],
      );
    }
    if (controller == null || !controller.value.isInitialized) {
      return Stack(
        fit: StackFit.expand,
        children: [
          poster,
          const Center(child: CircularProgressIndicator()),
        ],
      );
    }
    return GestureDetector(
      onTap: () => unawaited(_togglePlayback()),
      child: Stack(
        fit: StackFit.expand,
        children: [
          poster,
          Center(
            child: FittedBox(
              fit: BoxFit.cover,
              child: SizedBox(
                width: controller.value.size.width,
                height: controller.value.size.height,
                child: VideoPlayer(controller),
              ),
            ),
          ),
          ValueListenableBuilder<VideoPlayerValue>(
            valueListenable: controller,
            builder: (context, value, _) => value.isPlaying
                ? const SizedBox.shrink()
                : IgnorePointer(
                    child: Center(
                      child: Container(
                        padding: const EdgeInsets.all(14),
                        decoration: const BoxDecoration(
                          color: Colors.black54,
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(
                          Icons.play_arrow_rounded,
                          color: Colors.white,
                          size: 56,
                        ),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final post = widget.post;
    final authorName = post['author_name']?.toString() ?? 'Deng Link member';
    final isOwnPost =
        int.tryParse('${post['author_id']}') == widget.currentUserId;
    final authorPhoto =
        (post['avatar_url'] ??
                post['profile_pic'] ??
                post['author_profile_photo'] ??
                (isOwnPost ? widget.currentUserProfilePhoto : null))
            ?.toString();
    return VisibilityDetector(
      key: _visibilityKey,
      onVisibilityChanged: _onVisibilityChanged,
      child: Container(
        color: Colors.black,
        child: Stack(
          fit: StackFit.expand,
          children: [
            _videoContent(context),
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.transparent, Colors.black54],
                ),
              ),
            ),
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.centerRight,
                  end: Alignment.centerLeft,
                  colors: [Colors.black38, Colors.transparent],
                  stops: [0, 0.62],
                ),
              ),
            ),
            Positioned(
              left: 18,
              right: 76,
              bottom: 20,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      DengLinkAvatar(
                        imageUrl: authorPhoto == null
                            ? null
                            : _absoluteMediaUrl(widget.baseUrl, authorPhoto),
                        fallbackText: authorName,
                        radius: 15,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          authorName,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                            shadows: [
                              Shadow(blurRadius: 6, color: Colors.black87),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                  if ((post['content'] as String?)?.isNotEmpty == true) ...[
                    const SizedBox(height: 6),
                    Text(
                      post['content'] as String,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        shadows: [Shadow(blurRadius: 6, color: Colors.black87)],
                      ),
                    ),
                  ],
                  if (post['reactions'] is Map &&
                      (post['reactions'] as Map).isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      (post['reactions'] as Map).entries
                          .map((entry) => '${entry.key}: ${entry.value}')
                          .join('  ·  '),
                      style: const TextStyle(
                        color: Colors.white70,
                        shadows: [Shadow(blurRadius: 6, color: Colors.black87)],
                      ),
                    ),
                  ],
                ],
              ),
            ),
            Positioned(
              right: 12,
              bottom: 18,
              child: Column(
                children: [
                  _ReelAction(
                    icon: post['liked_by_me'] == true
                        ? Icons.favorite_rounded
                        : Icons.favorite_border_rounded,
                    label: 'Cheer ${post['likes_count'] ?? 0}',
                    onTap: widget.onLike,
                    onLongPress: widget.onLike,
                  ),
                  const SizedBox(height: 18),
                  _ReelAction(
                    icon: Icons.forum_rounded,
                    label: 'Reply ${post['comments_count'] ?? 0}',
                    onTap: widget.onComment,
                  ),
                  const SizedBox(height: 18),
                  _ReelAction(
                    icon: Icons.more_vert,
                    label: 'More',
                    onTap: () => unawaited(_showOptions()),
                  ),
                  const SizedBox(height: 18),
                  _ReelAction(
                    icon: _isMuted
                        ? Icons.volume_off_rounded
                        : Icons.volume_up_rounded,
                    label: _isMuted ? 'Unmute' : 'Mute',
                    onTap: () => unawaited(_toggleMute()),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showOptions() async {
    final isOwnPost =
        int.tryParse('${widget.post['author_id']}') == widget.currentUserId;
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(title: Text('Link Clip options')),
            ListTile(
              leading: const Icon(Icons.share_outlined),
              title: const Text('Share Clip'),
              onTap: () => Navigator.pop(context, 'share'),
            ),
            ListTile(
              leading: const Icon(Icons.bookmark_border),
              title: Text(
                widget.post['saved_by_me'] == true
                    ? 'Remove from Saved'
                    : 'Save / Bookmark',
              ),
              onTap: () => Navigator.pop(context, 'save'),
            ),
            ListTile(
              leading: const Icon(Icons.link),
              title: const Text('Copy Link'),
              onTap: () => Navigator.pop(context, 'copy'),
            ),
            if (isOwnPost)
              ListTile(
                leading: const Icon(Icons.delete_outline, color: Colors.red),
                title: const Text(
                  'Delete Clip',
                  style: TextStyle(color: Colors.red),
                ),
                onTap: () => Navigator.pop(context, 'delete'),
              )
            else
              ListTile(
                leading: const Icon(Icons.flag_outlined),
                title: const Text('Report Clip'),
                onTap: () => Navigator.pop(context, 'report'),
              ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'share':
        widget.onShare();
        break;
      case 'save':
        widget.onSave();
        break;
      case 'copy':
        widget.onCopyLink();
        break;
      case 'delete':
        widget.onDelete();
        break;
      case 'report':
        widget.onReport();
        break;
    }
  }
}

class _ReelAction extends StatelessWidget {
  const _ReelAction({
    required this.icon,
    required this.label,
    required this.onTap,
    this.onLongPress,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Tooltip(
          message: label,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            onLongPress: onLongPress,
            child: Material(
              color: Colors.transparent,
              child: Container(
                width: 44,
                height: 44,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.65),
                  shape: BoxShape.circle,
                ),
                child: Icon(icon, size: 24, color: Colors.white),
              ),
            ),
          ),
        ),
        const SizedBox(height: 3),
        Text(
          label,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 11,
            shadows: [Shadow(blurRadius: 6, color: Colors.black87)],
          ),
        ),
      ],
    );
  }
}

class _CreatorDashboardScreen extends StatelessWidget {
  const _CreatorDashboardScreen({required this.api, required this.isAdmin});

  final ApiService api;
  final bool isAdmin;

  Future<void> _showMetricBreakdown(
    BuildContext context,
    String metric,
    Map<String, dynamic> metrics,
  ) async {
    final title = switch (metric) {
      'reach' => 'Post Views & Reach',
      'followers' => 'Followers & Growth',
      _ => 'Engagement Breakdown',
    };
    final posts = (metrics['post_metrics'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .toList();
    final followers = (metrics['followers_list'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .toList();
    final growth = (metrics['follower_growth'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .toList();
    final maxViews = posts.fold<int>(1, (maximum, post) {
      final count = int.tryParse('${post['views_count']}') ?? 0;
      return count > maximum ? count : maximum;
    });
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: SizedBox(
          width: 440,
          height: 480,
          child: switch (metric) {
            'reach' => ListView(
              children: [
                ListTile(
                  title: const Text('Unique reach'),
                  trailing: Text('${metrics['reach'] ?? 0}'),
                ),
                ListTile(
                  title: const Text('Post views'),
                  trailing: Text('${metrics['views'] ?? 0}'),
                ),
                const Divider(),
                for (final post in posts)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${post['headline']?.toString().isNotEmpty == true ? post['headline'] : 'Post'}'
                          ' · ${post['views_count'] ?? 0} views',
                        ),
                        const SizedBox(height: 4),
                        LinearProgressIndicator(
                          value:
                              ((int.tryParse('${post['views_count']}') ?? 0) /
                                      maxViews)
                                  .clamp(0, 1)
                                  .toDouble(),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
            'followers' => ListView(
              children: [
                for (final period in growth)
                  ListTile(
                    leading: const Icon(Icons.trending_up),
                    title: Text('${period['period'] ?? ''}'),
                    trailing: Text('+${period['count'] ?? 0}'),
                  ),
                const Divider(),
                for (final follower in followers)
                  ListTile(
                    leading: DengLinkAvatar(
                      imageUrl:
                          (follower['profile_pic'] ?? follower['profile_photo'])
                              is String
                          ? api.resolveUrl(
                              '${follower['profile_pic'] ?? follower['profile_photo']}',
                            )
                          : null,
                      fallbackText: '',
                      placeholder: const Icon(Icons.person_outline),
                    ),
                    title: Text('${follower['full_name'] ?? 'Member'}'),
                    subtitle: Text('Connected ${follower['created_at'] ?? ''}'),
                  ),
              ],
            ),
            _ => ListView(
              children: [
                for (final row in [
                  ('Likes', metrics['likes']),
                  ('Replies', metrics['replies']),
                  ('Spreads', metrics['spreads']),
                ])
                  ListTile(
                    leading: const Icon(Icons.insights_outlined),
                    title: Text(row.$1),
                    trailing: Text('${row.$2 ?? 0}'),
                  ),
                const Divider(),
                ListTile(
                  title: const Text('Total engagement'),
                  trailing: Text('${metrics['engagement'] ?? 0}'),
                ),
              ],
            ),
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ResponsiveAppFrame(
      child: Scaffold(
        appBar: AppBar(title: const Text('Creator Display')),
        body: FutureBuilder<Map<String, dynamic>>(
          future: api.getCreatorDashboard(),
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              return Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    snapshot.error is ApiException
                        ? (snapshot.error! as ApiException).message
                        : 'Could not load creator insights.',
                    textAlign: TextAlign.center,
                  ),
                ),
              );
            }
            if (!snapshot.hasData) {
              return const Center(child: CircularProgressIndicator());
            }
            final metrics = snapshot.data!;
            return ListView(
              padding: const EdgeInsets.all(20),
              children: [
                Text(
                  'Your community at a glance',
                  style: Theme.of(context).textTheme.titleLarge
                      ?.copyWith(fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 8),
                const Text(
                  'Open a metric to explore views, follower growth, and '
                  'engagement across your posts.',
                ),
                const SizedBox(height: 18),
                for (final metric in [
                  (
                    'Reach',
                    'Unique post viewers',
                    Icons.public_outlined,
                    'reach',
                  ),
                  (
                    'Followers',
                    'Accepted connections',
                    Icons.people_outline,
                    'followers',
                  ),
                  (
                    'Engagement',
                    'Likes, replies and spreads',
                    Icons.favorite_border,
                    'engagement',
                  ),
                ])
                  Card(
                    child: ListTile(
                      leading: CircleAvatar(
                        backgroundColor: const Color(0xFF0D47A1)
                            .withValues(alpha: .12),
                        child: Icon(metric.$3, color: const Color(0xFF0D47A1)),
                      ),
                      title: Text(metric.$1),
                      subtitle: Text(metric.$2),
                      trailing: Text(
                        '${metrics[metric.$4] ?? 0}',
                        style: Theme.of(context).textTheme.titleLarge?.copyWith(
                          color: const Color(0xFF0D47A1),
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      onTap: () =>
                          _showMetricBreakdown(context, metric.$4, metrics),
                    ),
                  ),
                if (isAdmin) ...[
                  const SizedBox(height: 18),
                  Text(
                    'Admin / Developer Center',
                    style: Theme.of(context).textTheme.titleLarge
                        ?.copyWith(fontWeight: FontWeight.w800),
                  ),
                  Card(
                    child: ListTile(
                      leading: const Icon(
                        Icons.verified_user_outlined,
                        color: Color(0xFF0D47A1),
                      ),
                      title: const Text('Admin Center'),
                      subtitle: const Text(
                        'Verification, registered users, and compliance audit.',
                      ),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => Navigator.of(context).push<void>(
                        MaterialPageRoute(
                          builder: (context) => _AdminCenterScreen(api: api),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            );
          },
        ),
      ),
    );
  }
}

class _AdminCenterScreen extends StatefulWidget {
  const _AdminCenterScreen({required this.api});

  final ApiService api;

  @override
  State<_AdminCenterScreen> createState() => _AdminCenterScreenState();
}

class _AdminCenterScreenState extends State<_AdminCenterScreen> {
  late Future<List<Map<String, dynamic>>> _requests;
  final Set<int> _updatingIds = {};

  @override
  void initState() {
    super.initState();
    _requests = widget.api.getAdminVerificationRequests();
  }

  void _reload() =>
      setState(() => _requests = widget.api.getAdminVerificationRequests());

  Future<void> _decide(int requestId, String decision) async {
    setState(() => _updatingIds.add(requestId));
    try {
      await widget.api.decideVerificationRequest(requestId, decision);
      if (!mounted) return;
      _reload();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            decision == 'approved'
                ? 'Blue Tick approved.'
                : 'Verification request declined.',
          ),
        ),
      );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(_safeHomeError(error)),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _updatingIds.remove(requestId));
    }
  }

  @override
  Widget build(BuildContext context) {
    return ResponsiveAppFrame(
      child: DefaultTabController(
        length: 3,
        child: Scaffold(
          appBar: AppBar(
            title: const Text('Admin / Developer Center'),
            bottom: const TabBar(
              isScrollable: true,
              tabs: [
                Tab(text: 'Blue Tick Requests'),
                Tab(text: 'User Accounts & Security'),
                Tab(text: 'Legal Compliance Audit Messages'),
              ],
            ),
          ),
          body: TabBarView(
            children: [
              FutureBuilder<List<Map<String, dynamic>>>(
                future: _requests,
                builder: (context, snapshot) {
                  if (snapshot.hasError) {
                    return Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          snapshot.error is ApiException
                              ? (snapshot.error! as ApiException).message
                              : 'Could not load verification requests.',
                          textAlign: TextAlign.center,
                        ),
                      ),
                    );
                  }
                  if (!snapshot.hasData) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  final requests = snapshot.data!;
                  return ListView(
                    padding: const EdgeInsets.all(16),
                    children: [
                      const Card(
                        child: Padding(
                          padding: EdgeInsets.all(14),
                          child: Text(
                            'Admin tools and compliance records are restricted '
                            'to designated accounts.',
                          ),
                        ),
                      ),
                      if (requests.isEmpty)
                        const Padding(
                          padding: EdgeInsets.all(24),
                          child: Text(
                            'There are no pending verification requests.',
                            textAlign: TextAlign.center,
                          ),
                        ),
                      for (final request in requests)
                        Card(
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '${request['full_name'] ?? 'Deng Link member'}',
                                  style: Theme.of(context)
                                      .textTheme
                                      .titleMedium,
                                ),
                                Text('${request['phone_or_email'] ?? ''}'),
                                const SizedBox(height: 8),
                                Text('${request['reason'] ?? ''}'),
                                const SizedBox(height: 10),
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.end,
                                  children: [
                                    TextButton(
                                      onPressed:
                                          _updatingIds.contains(request['id'])
                                          ? null
                                          : () => _decide(
                                              int.parse('${request['id']}'),
                                              'declined',
                                            ),
                                      child: const Text('Decline'),
                                    ),
                                    const SizedBox(width: 8),
                                    FilledButton(
                                      onPressed:
                                          _updatingIds.contains(request['id'])
                                          ? null
                                          : () => _decide(
                                              int.parse('${request['id']}'),
                                              'approved',
                                            ),
                                      child: const Text('Approve Blue Tick'),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  );
                },
              ),
              _AdminUsersTab(api: widget.api),
              _AdminAuditMessagesScreen(api: widget.api),
            ],
          ),
        ),
      ),
    );
  }
}

class _AdminUsersTab extends StatefulWidget {
  const _AdminUsersTab({required this.api});

  final ApiService api;

  @override
  State<_AdminUsersTab> createState() => _AdminUsersTabState();
}

class _AdminUsersTabState extends State<_AdminUsersTab> {
  final TextEditingController _searchController = TextEditingController();
  List<Map<String, dynamic>> _users = [];
  final Set<int> _updatingIds = {};
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_loadUsers());
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadUsers() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final users = await widget.api.getAdminUsers(
        search: _searchController.text,
      );
      if (!mounted) return;
      setState(() {
        _users = users;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _safeHomeError(error);
      });
    }
  }

  Future<void> _updateStatus(
    Map<String, dynamic> account, {
    bool? isVerified,
    bool? isSuspended,
  }) async {
    final userId = int.parse('${account['id']}');
    setState(() => _updatingIds.add(userId));
    try {
      final updated = await widget.api.updateAdminUserStatus(
        userId,
        isVerified: isVerified,
        isSuspended: isSuspended,
      );
      if (!mounted) return;
      setState(() {
        final index = _users.indexWhere((user) => user['id'] == userId);
        if (index >= 0) _users[index] = {...account, ...updated};
      });
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(_safeHomeError(error)),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _updatingIds.remove(userId));
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_error != null) {
      return _FeedError(message: _error!, onRetry: _loadUsers);
    }
    return Column(
      children: [
        const Padding(
          padding: EdgeInsets.fromLTRB(12, 12, 12, 0),
          child: Card(
            child: Padding(
              padding: EdgeInsets.all(12),
              child: Text(
                'Review registered account details and security status. '
                'Passwords are never exposed; stored passwords remain '
                'bcrypt-hashed.',
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(12),
          child: TextField(
            controller: _searchController,
            textInputAction: TextInputAction.search,
            onSubmitted: (_) => unawaited(_loadUsers()),
            decoration: InputDecoration(
              labelText: 'Search registered users',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: IconButton(
                tooltip: 'Search',
                onPressed: () => unawaited(_loadUsers()),
                icon: const Icon(Icons.arrow_forward),
              ),
            ),
          ),
        ),
        Expanded(
          child: _users.isEmpty
              ? const Center(child: Text('No registered users found.'))
              : ListView.builder(
                  itemCount: _users.length,
                  itemBuilder: (context, index) {
                    final account = _users[index];
                    final userId = int.tryParse('${account['id']}') ?? -1;
                    final isAdmin = account['is_admin'] == true;
                    final isUpdating = _updatingIds.contains(userId);
                    return Card(
                      margin: const EdgeInsets.fromLTRB(12, 4, 12, 8),
                      child: Column(
                        children: [
                          ListTile(
                            title: Text(
                              '${account['full_name'] ?? 'Deng Link member'}',
                            ),
                            subtitle: Text(
                              '${account['phone_or_email'] ?? ''}\n'
                              'Registered: ${account['created_at'] ?? 'Unknown'}\n'
                              '${account['is_suspended'] == true ? 'Suspended' : 'Active'}'
                              '${isAdmin ? ' · Admin' : ''}',
                            ),
                            isThreeLine: true,
                            trailing: account['is_verified'] == true
                                ? const Icon(
                                    Icons.verified,
                                    color: Color(0xFF1877F2),
                                  )
                                : null,
                          ),
                          SwitchListTile(
                            title: const Text('Blue Tick verified'),
                            value: account['is_verified'] == true,
                            onChanged: isAdmin || isUpdating
                                ? null
                                : (value) => unawaited(
                                    _updateStatus(account, isVerified: value),
                                  ),
                          ),
                          ListTile(
                            dense: true,
                            leading: const Icon(Icons.security_outlined),
                            title: const Text('Security details'),
                            subtitle: Text(
                              '${account['active_sessions'] ?? 0} active sessions · '
                              '${account['security_alerts_count'] ?? 0} security alerts',
                            ),
                          ),
                          SwitchListTile(
                            title: const Text('Account suspended'),
                            value: account['is_suspended'] == true,
                            onChanged: isAdmin || isUpdating
                                ? null
                                : (value) => unawaited(
                                    _updateStatus(account, isSuspended: value),
                                  ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

class _AdminAuditMessagesScreen extends StatelessWidget {
  const _AdminAuditMessagesScreen({required this.api});

  final ApiService api;

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<List<Map<String, dynamic>>>(
      future: api.getAdminAuditMessages(),
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                snapshot.error is ApiException
                    ? (snapshot.error! as ApiException).message
                    : 'Could not load audit records.',
                textAlign: TextAlign.center,
              ),
            ),
          );
        }
        if (!snapshot.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        return ListView(
          padding: const EdgeInsets.all(12),
          children: [
            const Padding(
              padding: EdgeInsets.all(8),
              child: Text(
                'Restricted administrative view. User-deleted and expired '
                'messages may be retained here for lawful safety review.',
              ),
            ),
            for (final message in snapshot.data!)
              Card(
                child: ListTile(
                  title: Text(
                    '${message['sender_name']} → ${message['recipient_name']}',
                  ),
                  subtitle: Text(
                    '${message['content'] ?? message['media_url'] ?? 'Voice note'}'
                    '${message['unsent_after_window'] == true
                        ? '\nMessage unsent'
                        : message['is_deleted_by_user'] == true
                        ? '\nDeleted by sender'
                        : ''}',
                  ),
                  isThreeLine: true,
                  trailing: message['is_deleted_by_user'] == true
                      ? const Icon(Icons.delete_outline)
                      : null,
                ),
              ),
          ],
        );
      },
    );
  }
}
