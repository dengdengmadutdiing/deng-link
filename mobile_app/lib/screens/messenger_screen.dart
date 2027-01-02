import 'dart:async';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:image_picker/image_picker.dart';
import 'package:just_audio/just_audio.dart';
import 'package:local_auth/local_auth.dart';
import 'package:record/record.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/api_service.dart';
import '../utils/call_tone.dart';
import '../utils/media_session.dart';
import '../widgets/emoji_sticker_picker.dart';
import '../widgets/deng_link_avatar.dart';
import '../widgets/interactive_video_player.dart';
import '../widgets/input_language_picker.dart';
import '../widgets/responsive_app_frame.dart';
import 'call_screen.dart';

String _safeMessengerError(Object error) {
  if (error is ApiException) return _safeMessengerMessage(error.message);
  if (error is TimeoutException) {
    return 'The request timed out. Please try again.';
  }
  return 'Something went wrong. Please try again.';
}

String _safeMessengerMessage(String message) {
  if (message.contains('TimeoutException')) {
    return 'The request timed out. Please try again.';
  }
  return message;
}

enum _ChatAttachmentSource {
  galleryPhoto,
  galleryVideo,
  cameraPhoto,
  cameraVideo,
  audio,
  document,
}

class _ChatPrivacyProtection {
  static const MethodChannel _channel = MethodChannel('deng_link/chat_privacy');
  static int _activeScreens = 0;
  static Future<void> _pendingTransition = Future<void>.value();

  static bool get _isSupportedPlatform =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  static Future<void> enter() async {
    if (!_isSupportedPlatform) return;
    _activeScreens++;
    if (_activeScreens == 1) await _queueTransition(true);
  }

  static Future<void> leave() async {
    if (!_isSupportedPlatform || _activeScreens == 0) return;
    _activeScreens--;
    if (_activeScreens == 0) await _queueTransition(false);
  }

  static Future<void> _queueTransition(bool enabled) {
    final transition = _pendingTransition.then((_) => _setEnabled(enabled));
    _pendingTransition = transition;
    return transition;
  }

  static Future<void> _setEnabled(bool enabled) async {
    try {
      if (enabled) {
      } else {}
    } on Object catch (error) {
      debugPrint('Could not update ScreenProtector for Link Chat: $error');
    }
    try {
      await _channel.invokeMethod<void>(enabled ? 'enable' : 'disable');
    } on PlatformException catch (error) {
      debugPrint('Could not update Link Chat screenshot protection: $error');
    } on MissingPluginException catch (error) {
      debugPrint('Link Chat screenshot protection is unavailable: $error');
    } on Object catch (error) {
      debugPrint('Could not update Link Chat screenshot protection: $error');
    }
  }
}

class MessengerScreen extends StatefulWidget {
  const MessengerScreen({
    required this.api,
    required this.profile,
    this.onOpenProfile,
    super.key,
  });

  final ApiService api;
  final Map<String, dynamic> profile;
  final ValueChanged<Map<String, dynamic>>? onOpenProfile;

  @override
  State<MessengerScreen> createState() => _MessengerScreenState();
}

class _MessengerScreenState extends State<MessengerScreen> {
  late final StreamSubscription<Map<String, dynamic>> _eventSubscription;
  final TextEditingController _searchController = TextEditingController();
  List<Map<String, dynamic>> _conversations = [];
  List<Map<String, dynamic>> _activeUsers = [];
  bool _hasLoadedConversations = false;
  bool _refreshingConversations = false;
  bool _refreshingActiveUsers = false;
  Timer? _fallbackRefreshTimer;

  @override
  void initState() {
    super.initState();
    unawaited(_ChatPrivacyProtection.enter());
    _conversations = _mergeConversationUsers(
      widget.api.cachedConversations,
      widget.api.cachedFriends,
    );
    _activeUsers = _mergeActiveUsers(
      widget.api.cachedActiveUsers,
      widget.api.cachedFriends,
    );
    _eventSubscription = widget.api.events.listen(_handleEvent);
    unawaited(_loadConversations());
    unawaited(_loadActiveUsers());
    _fallbackRefreshTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      unawaited(_loadConversations());
      unawaited(_loadActiveUsers());
    });
  }

  @override
  void dispose() {
    unawaited(_ChatPrivacyProtection.leave());
    _eventSubscription.cancel();
    _fallbackRefreshTimer?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  void _handleEvent(Map<String, dynamic> event) {
    final type = event['type'];
    if (type == 'friend_request' ||
        type == 'friend_accepted' ||
        type == 'friend_declined' ||
        type == 'friend_removed' ||
        type == 'message' ||
        type == 'message_deleted') {
      unawaited(_loadConversations());
      if (type != 'message' && type != 'message_deleted') {
        unawaited(_loadActiveUsers());
      }
    } else if (type == 'presence') {
      final userId = int.tryParse('${event['user_id']}');
      if (userId == null || !mounted) return;
      final conversationIndex = _conversations.indexWhere(
        (friend) => friend['id'] == userId,
      );
      final activeIndex = _activeUsers.indexWhere(
        (user) => user['id'] == userId,
      );
      setState(() {
        if (conversationIndex >= 0) {
          _conversations[conversationIndex] = {
            ..._conversations[conversationIndex],
            'is_online': event['is_online'] == true,
            if (event['last_active_at'] != null)
              'last_active_at': event['last_active_at'],
          };
        }
        if (activeIndex >= 0) {
          _activeUsers[activeIndex] = {
            ..._activeUsers[activeIndex],
            'is_online': event['is_online'] == true,
            if (event['last_active_at'] != null)
              'last_active_at': event['last_active_at'],
          };
        }
      });
      if (event['is_online'] == true && activeIndex < 0) {
        unawaited(_loadActiveUsers());
      }
    }
  }

  Future<void> _loadConversations() async {
    if (_refreshingConversations) return;
    _refreshingConversations = true;
    try {
      if (!_hasLoadedConversations) await _loadCachedConversations();
      if (!mounted) return;
      try {
        final conversations = await widget.api.getConversations().timeout(
          const Duration(seconds: 25),
        );
        if (!mounted) return;
        setState(() {
          _conversations = _mergeConversationUsers(conversations, [
            ...widget.api.cachedFriends,
            ..._activeUsers,
          ]);
          _hasLoadedConversations = true;
        });
      } on TimeoutException {
        debugPrint('Conversation refresh timed out; keeping cached messages.');
      } on Object catch (error) {
        debugPrint(
          'Conversation refresh failed; keeping cached messages: $error',
        );
      }
    } finally {
      _refreshingConversations = false;
    }
  }

  Future<void> _loadCachedConversations() async {
    try {
      final conversations = await widget.api.getCachedConversations();
      if (!mounted || _hasLoadedConversations) return;
      setState(() {
        if (_conversations.isEmpty) _conversations = conversations;
      });
      _hasLoadedConversations = true;
    } on Object catch (error) {
      debugPrint('Could not load cached conversations: $error');
      _hasLoadedConversations = true;
    }
  }

  Future<List<Map<String, dynamic>>> _getCachedOnFailure(
    Future<List<Map<String, dynamic>>> request, {
    required List<Map<String, dynamic>> fallback,
    required String label,
  }) async {
    try {
      return await request.timeout(const Duration(seconds: 25));
    } on TimeoutException {
      debugPrint('$label refresh timed out; keeping cached data.');
    } on Object catch (error) {
      debugPrint('$label refresh failed; keeping cached data: $error');
    }
    return fallback;
  }

  Map<String, dynamic> _mergeUserPresence(
    Map<String, dynamic> existing,
    Map<String, dynamic> other,
  ) {
    final existingLastActive =
        existing['last_active_at'] ?? existing['last_seen_at'];
    final otherLastActive = other['last_active_at'] ?? other['last_seen_at'];
    final existingActiveTime = _parseTimestamp(existingLastActive);
    final otherActiveTime = _parseTimestamp(otherLastActive);
    final lastActive =
        otherActiveTime != null &&
            (existingActiveTime == null ||
                otherActiveTime.isAfter(existingActiveTime))
        ? otherLastActive
        : existingLastActive;
    final merged = {
      ...other,
      ...existing,
      'last_active_at': lastActive,
      'is_online': existing['is_online'] ?? other['is_online'],
    };
    if (lastActive != null) {
      merged['is_online'] = _isOnline(merged);
    }
    return merged;
  }

  List<Map<String, dynamic>> _mergeActiveUsers(
    List<Map<String, dynamic>> users,
    List<Map<String, dynamic>> friends,
  ) {
    final merged = <String, Map<String, dynamic>>{
      for (final user in users)
        if (user['id'] != null) '${user['id']}': Map.of(user),
    };
    for (final friend in friends) {
      final id = friend['id'];
      if (id == null) continue;
      final existing = merged['$id'];
      if (existing == null) {
        merged['$id'] = {...friend, 'is_online': friend['is_online'] == true};
        continue;
      }
      merged['$id'] = _mergeUserPresence(existing, friend);
    }
    return merged.values.toList();
  }

  List<Map<String, dynamic>> _mergeConversationUsers(
    List<Map<String, dynamic>> conversations,
    List<Map<String, dynamic>> friends,
  ) {
    final merged = <String, Map<String, dynamic>>{
      for (final conversation in conversations)
        if (conversation['id'] != null || conversation['peer_id'] != null)
          '${conversation['peer_id'] ?? conversation['id']}':
              Map<String, dynamic>.of(conversation),
    };
    for (final friend in friends) {
      final id = friend['id'];
      if (id == null) continue;
      final existing = merged['$id'];
      if (existing == null) {
        merged['$id'] = {
          ...friend,
          'peer_id': id,
          'last_message_preview':
              friend['last_message_preview'] ?? 'Start a conversation',
          'last_message_at': friend['last_message_at'],
          'unread_count': friend['unread_count'] ?? 0,
        };
        continue;
      }
      merged['$id'] = _mergeUserPresence(existing, friend);
    }
    return merged.values.toList();
  }

  DateTime? _parseTimestamp(Object? value) {
    if (value == null) return null;
    final raw = '$value';
    final parsed = DateTime.tryParse(raw);
    if (parsed == null) return null;
    if (RegExp(r'(?:Z|[+-]\d{2}:\d{2})$', caseSensitive: false).hasMatch(raw)) {
      return parsed.toLocal();
    }
    return DateTime.utc(
      parsed.year,
      parsed.month,
      parsed.day,
      parsed.hour,
      parsed.minute,
      parsed.second,
      parsed.millisecond,
      parsed.microsecond,
    ).toLocal();
  }

  bool _isOnline(Map<String, dynamic> user) {
    final lastActive = _parseTimestamp(
      user['last_active_at'] ?? user['last_seen_at'],
    );
    if (lastActive == null) return user['is_online'] == true;
    final elapsed = DateTime.now().difference(lastActive.toLocal());
    return elapsed <= const Duration(minutes: 2);
  }

  String _activeStatus(Map<String, dynamic> user) {
    if (_isOnline(user)) return 'Online';
    final lastActive = _parseTimestamp(
      user['last_active_at'] ?? user['last_seen_at'],
    );
    if (lastActive == null) return 'Last active unavailable';
    final elapsed = DateTime.now().difference(lastActive.toLocal());
    if (elapsed.inMinutes < 1) return 'Active just now';
    if (elapsed.inHours < 1) return 'Active ${elapsed.inMinutes}m ago';
    if (elapsed.inDays < 1) return 'Active ${elapsed.inHours}h ago';
    return 'Active ${elapsed.inDays}d ago';
  }

  String? _conversationTimestamp(Map<String, dynamic> conversation) {
    final timestamp = _parseTimestamp(
      conversation['last_message_at'] ?? conversation['updated_at'],
    );
    if (timestamp == null) return null;
    final now = DateTime.now();
    if (timestamp.year == now.year &&
        timestamp.month == now.month &&
        timestamp.day == now.day) {
      return '${timestamp.hour.toString().padLeft(2, '0')}:'
          '${timestamp.minute.toString().padLeft(2, '0')}';
    }
    return '${timestamp.day}/${timestamp.month}';
  }

  Future<void> _loadActiveUsers() async {
    if (_refreshingActiveUsers) return;
    _refreshingActiveUsers = true;
    try {
      final results = await Future.wait([
        _getCachedOnFailure(
          widget.api.getActiveUsers(),
          fallback: widget.api.cachedActiveUsers,
          label: 'Online status',
        ),
        _getCachedOnFailure(
          widget.api.getFriends(),
          fallback: widget.api.cachedFriends,
          label: 'Connections',
        ),
      ]);
      if (!mounted) return;
      setState(() {
        _activeUsers = _mergeActiveUsers(results[0], results[1]);
        _conversations = _mergeConversationUsers(_conversations, results[1]);
      });
    } finally {
      _refreshingActiveUsers = false;
    }
  }

  Future<void> _openConversation(Map<String, dynamic> friend) async {
    await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (context) => ChatScreen(
          api: widget.api,
          currentUserId: widget.profile['id'] as int,
          friend: friend,
          onOpenProfile: widget.onOpenProfile,
        ),
      ),
    );
    if (mounted) {
      unawaited(_loadConversations());
      unawaited(_loadActiveUsers());
    }
  }

  @override
  Widget build(BuildContext context) {
    return ResponsiveAppFrame(
      child: DefaultTabController(
        length: 2,
        initialIndex: 0,
        child: Scaffold(
          appBar: AppBar(
            title: const Text('Link Chat'),
            bottom: TabBar(
              tabs: [
                Tab(text: 'Messages', icon: Icon(Icons.forum_outlined)),
                Tab(text: 'Active Now', icon: Icon(Icons.circle, size: 12)),
              ],
              onTap: (index) {
                if (index == 1) unawaited(_loadActiveUsers());
              },
            ),
          ),
          body: Column(
            children: [
              Padding(
                padding: const EdgeInsets.all(14),
                child: TextField(
                  controller: _searchController,
                  decoration: InputDecoration(
                    hintText: 'Search conversations or connections',
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: _searchController.text.isEmpty
                        ? null
                        : IconButton(
                            tooltip: 'Clear search',
                            onPressed: () {
                              _searchController.clear();
                              setState(() {});
                            },
                            icon: const Icon(Icons.close),
                          ),
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ),
              Expanded(
                child: TabBarView(
                  children: [_buildConversationList(), _buildActiveNowList()],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildConversationList() {
    return Column(
      children: [
        _buildOnlineConnectionsStrip(),
        Expanded(child: _buildConversationResults()),
      ],
    );
  }

  Widget _buildOnlineConnectionsStrip() {
    final connections = [..._activeUsers]
      ..sort((first, second) {
        final firstOnline = _isOnline(first);
        final secondOnline = _isOnline(second);
        if (firstOnline != secondOnline) return firstOnline ? -1 : 1;
        return '${first['full_name'] ?? ''}'.compareTo(
          '${second['full_name'] ?? ''}',
        );
      });
    return SizedBox(
      height: 124,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Text(
              'Online connections',
              style: Theme.of(context).textTheme.titleSmall
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
          Expanded(
            child: connections.isEmpty
                ? Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        'No connections yet.',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  )
                : ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    itemCount: connections.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 8),
                    itemBuilder: (context, index) {
                      final friend = connections[index];
                      final isOnline = _isOnline(friend);
                      return SizedBox(
                        width: 92,
                        child: InkWell(
                          onTap: () => _openConversation(friend),
                          borderRadius: BorderRadius.circular(12),
                          child: Column(
                            children: [
                              Stack(
                                children: [
                                  _OnlineAvatar(
                                    user: friend,
                                    baseUrl: widget.api.baseUrl,
                                    radius: 23,
                                  ),
                                  Positioned(
                                    right: 0,
                                    bottom: 0,
                                    child: Icon(
                                      Icons.circle,
                                      size: 12,
                                      color: isOnline
                                          ? Colors.green
                                          : Colors.grey,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              Text(
                                '${friend['full_name'] ?? 'Connection'}'
                                    .split(' ')
                                    .first,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.labelSmall,
                              ),
                              Text(
                                _activeStatus(friend),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.labelSmall,
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildConversationResults() {
    if (_filteredConversations.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Text(
            _conversations.isEmpty
                ? 'No conversations or connections yet.'
                : 'No conversations match that search.',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    return ListView.separated(
      itemCount: _filteredConversations.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (context, index) {
        final friend = _filteredConversations[index];
        return ListTile(
          leading: InkWell(
            customBorder: const CircleBorder(),
            onTap: widget.onOpenProfile == null
                ? null
                : () => widget.onOpenProfile!(friend),
            child: _OnlineAvatar(user: friend, baseUrl: widget.api.baseUrl),
          ),
          title: InkWell(
            onTap: widget.onOpenProfile == null
                ? null
                : () => widget.onOpenProfile!(friend),
            child: Text('${friend['full_name'] ?? 'Deng Link member'}'),
          ),
          subtitle: Text(
            '${friend['last_message_preview'] ?? 'Start a conversation'}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (_conversationTimestamp(friend) case final timestamp?)
                Text(timestamp, style: Theme.of(context).textTheme.labelSmall),
              if ((int.tryParse('${friend['unread_count'] ?? 0}') ?? 0) > 0)
                Container(
                  margin: const EdgeInsets.only(top: 4),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.primary,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    (int.tryParse('${friend['unread_count']}') ?? 0) > 99
                        ? '99+'
                        : '${friend['unread_count']}',
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: Theme.of(context).colorScheme.onPrimary,
                    ),
                  ),
                ),
            ],
          ),
          onTap: () => _openConversation(friend),
        );
      },
    );
  }

  Widget _buildActiveNowList() {
    if (_filteredActiveUsers.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _activeUsers.isEmpty
                    ? 'No connections yet.'
                    : 'No connections match that search.',
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      );
    }
    return Column(
      children: [
        Expanded(
          child: ListView.separated(
            itemCount: _filteredActiveUsers.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (context, index) {
              final friend = _filteredActiveUsers[index];
              final isOnline = _isOnline(friend);
              return ListTile(
                leading: InkWell(
                  customBorder: const CircleBorder(),
                  onTap: widget.onOpenProfile == null
                      ? null
                      : () => widget.onOpenProfile!(friend),
                  child: _OnlineAvatar(
                    user: friend,
                    baseUrl: widget.api.baseUrl,
                  ),
                ),
                title: InkWell(
                  onTap: widget.onOpenProfile == null
                      ? null
                      : () => widget.onOpenProfile!(friend),
                  child: Text('${friend['full_name'] ?? 'Deng Link member'}'),
                ),
                subtitle: Row(
                  children: [
                    Icon(
                      Icons.circle,
                      size: 9,
                      color: isOnline ? Colors.green : Colors.grey,
                    ),
                    const SizedBox(width: 6),
                    Text(_activeStatus(friend)),
                  ],
                ),
                trailing: IconButton(
                  tooltip: 'Message connection',
                  onPressed: () => _openConversation(friend),
                  icon: const Icon(Icons.chat_bubble_outline),
                ),
                onTap: () => _openConversation(friend),
              );
            },
          ),
        ),
      ],
    );
  }

  List<Map<String, dynamic>> get _filteredConversations {
    final query = _searchController.text.trim().toLowerCase();
    if (query.isEmpty) return _conversations;
    return _conversations.where((conversation) {
      final name = conversation['full_name']?.toString().toLowerCase() ?? '';
      final preview =
          conversation['last_message_preview']?.toString().toLowerCase() ?? '';
      return name.contains(query) || preview.contains(query);
    }).toList();
  }

  List<Map<String, dynamic>> get _filteredActiveUsers {
    final query = _searchController.text.trim().toLowerCase();
    final users = _activeUsers.where((friend) {
      return query.isEmpty ||
          '${friend['full_name'] ?? ''}'.toLowerCase().contains(query);
    }).toList();
    users.sort((first, second) {
      final firstOnline = _isOnline(first);
      final secondOnline = _isOnline(second);
      if (firstOnline != secondOnline) return firstOnline ? -1 : 1;
      return '${first['full_name'] ?? ''}'.compareTo(
        '${second['full_name'] ?? ''}',
      );
    });
    return users;
  }
}

class ChatScreen extends StatefulWidget {
  const ChatScreen({
    required this.api,
    required this.currentUserId,
    required this.friend,
    this.onOpenProfile,
    super.key,
  });

  final ApiService api;
  final int currentUserId;
  final Map<String, dynamic> friend;
  final ValueChanged<Map<String, dynamic>>? onOpenProfile;

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final TextEditingController _messageController = TextEditingController();
  final FocusNode _messageFocusNode = FocusNode();
  final ScrollController _messageScrollController = ScrollController();
  final AudioRecorder _recorder = AudioRecorder();
  final ImagePicker _imagePicker = ImagePicker();
  final LocalAuthentication _localAuthentication = LocalAuthentication();
  final List<Map<String, dynamic>> _messages = [];
  late final StreamSubscription<Map<String, dynamic>> _eventSubscription;
  StreamSubscription<Uint8List>? _recordingSubscription;
  BytesBuilder? _recordedBytes;
  bool _loading = true;
  bool _isLocked = true;
  bool _sending = false;
  double? _uploadProgress;
  bool _startingCall = false;
  bool _recording = false;
  bool _otherTyping = false;
  bool _sentTypingState = false;
  bool _friendIsOnline = false;
  String? _friendLastActive;
  int? _timerSeconds;
  Map<String, dynamic> _chatSettings = {
    'read_receipts': true,
    'typing_indicator': true,
    'pin_messages': true,
    'auto_save_photos': false,
    'restricted': false,
    'biometric_unlock': false,
    'pinned_message_ids': <int>[],
  };
  Timer? _expiryTimer;
  Timer? _typingTimer;
  Timer? _remoteTypingTimer;
  Timer? _readReceiptRetryTimer;
  int _readReceiptRetryAttempt = 0;
  String? _error;
  String? _loadError;

  int get _friendId => widget.friend['id'] as int;

  @override
  void initState() {
    super.initState();
    _messages.addAll(widget.api.cachedMessagesFor(_friendId));
    _sortMessagesLatestLast();
    _friendIsOnline = widget.friend['is_online'] == true;
    _friendLastActive =
        widget.friend['last_active_at']?.toString() ??
        widget.friend['last_seen_at']?.toString();
    final cachedSettings = widget.api.cachedChatSettingsFor(_friendId);
    if (cachedSettings != null) {
      final settings = cachedSettings['settings'];
      if (settings is Map<String, dynamic>) {
        _chatSettings = Map<String, dynamic>.of(settings);
      }
      _isLocked = cachedSettings['has_chat_lock'] == true;
      _loading = false;
    }
    _eventSubscription = widget.api.events.listen(_handleEvent);
    unawaited(_ChatPrivacyProtection.enter());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollToLatest(animate: false);
    });
    unawaited(_prepareConversation());
  }

  @override
  void dispose() {
    _eventSubscription.cancel();
    unawaited(_ChatPrivacyProtection.leave());
    _expiryTimer?.cancel();
    _typingTimer?.cancel();
    _remoteTypingTimer?.cancel();
    _readReceiptRetryTimer?.cancel();
    if (_sentTypingState) unawaited(_sendTypingState(false));
    _messageScrollController.dispose();
    _recordingSubscription?.cancel();
    unawaited(_disposeRecorder());
    _messageController.dispose();
    _messageFocusNode.dispose();
    super.dispose();
  }

  Future<void> _disposeRecorder() async {
    try {
      if (_recording) await _recorder.stop();
      await _recordingSubscription?.cancel();
      await _recorder.dispose();
    } on Object catch (error) {
      debugPrint('Could not fully release the voice-note recorder: $error');
    }
  }

  Future<void> _prepareConversation() async {
    final cachedSettings = widget.api.cachedChatSettingsFor(_friendId);
    final cachedUnlocked =
        cachedSettings != null && cachedSettings['has_chat_lock'] != true;
    if (mounted) {
      setState(() {
        _isLocked = !cachedUnlocked;
        _loading = !cachedUnlocked;
        _loadError = null;
      });
    }
    try {
      final response = await widget.api
          .getChatSettings(_friendId)
          .timeout(const Duration(seconds: 25));
      final settings = response['settings'] as Map<String, dynamic>;
      var isUnlocked = response['has_chat_lock'] != true;
      if (!isUnlocked && mounted) {
        setState(() {
          _isLocked = true;
          _loading = true;
        });
      }
      if (!isUnlocked && settings['biometric_unlock'] == true) {
        try {
          isUnlocked = await _localAuthentication.authenticate(
            localizedReason: 'Unlock this Link Chat conversation',
            options: const AuthenticationOptions(
              biometricOnly: true,
              stickyAuth: true,
            ),
          );
        } on Object catch (error) {
          debugPrint('Biometric Link Chat unlock failed: $error');
        }
      }
      if (!isUnlocked) {
        final passcode = await _promptForChatPasscode();
        if (passcode == null || !mounted) {
          if (mounted) Navigator.of(context).maybePop();
          return;
        }
        await widget.api.verifyChatLock(_friendId, passcode);
        isUnlocked = true;
      }
      if (!mounted) return;
      setState(() {
        _chatSettings = settings;
        _isLocked = !isUnlocked;
        _loading = false;
      });
      if (!isUnlocked) return;
      await _loadMessages();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = _messages.isEmpty ? _safeMessengerError(error) : null;
      });
    }
  }

  Future<String?> _promptForChatPasscode() {
    final controller = TextEditingController();
    return showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text('Unlock Link Chat'),
        content: TextField(
          controller: controller,
          autofocus: true,
          obscureText: true,
          keyboardType: TextInputType.visiblePassword,
          decoration: const InputDecoration(labelText: 'Passcode or password'),
          onSubmitted: (value) => Navigator.pop(context, value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('Unlock'),
          ),
        ],
      ),
    ).whenComplete(controller.dispose);
  }

  Future<void> _loadMessages() async {
    if (!mounted) return;
    setState(() {
      _loading = _messages.isEmpty;
      _loadError = null;
      _error = null;
    });
    try {
      final messages = await widget.api
          .getMessages(_friendId)
          .timeout(const Duration(seconds: 25));
      if (!mounted) return;
      setState(() {
        _messages
          ..clear()
          ..addAll(messages);
        _sortMessagesLatestLast();
        _loading = false;
        _loadError = null;
      });
      _scrollToLatest(animate: false);
      _scheduleExpiry();
      await _markCurrentChatRead();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = _safeMessengerError(error);
      });
      if (_messages.isNotEmpty) _scrollToLatest(animate: false);
    }
  }

  void _handleEvent(Map<String, dynamic> event) {
    if (event['type'] == 'presence' &&
        int.tryParse('${event['user_id']}') == _friendId &&
        mounted) {
      setState(() {
        _friendIsOnline = event['is_online'] == true;
        if (event['last_active_at'] is String) {
          _friendLastActive = event['last_active_at'] as String;
        }
      });
      return;
    }
    if (event['type'] == 'typing') {
      if (int.tryParse('${event['sender_id']}') != _friendId ||
          _chatSettings['typing_indicator'] != true ||
          !mounted) {
        return;
      }
      final isTyping = event['is_typing'] == true;
      _remoteTypingTimer?.cancel();
      setState(() => _otherTyping = isTyping);
      if (isTyping) {
        _remoteTypingTimer = Timer(const Duration(seconds: 3), () {
          if (mounted) setState(() => _otherTyping = false);
        });
      }
      return;
    }
    if (event['type'] == 'message_receipts') {
      final ids = (event['message_ids'] as List?)
          ?.map((id) => int.tryParse('$id'))
          .whereType<int>()
          .toSet();
      final status = event['status'];
      if (ids == null || ids.isEmpty || !mounted) return;
      final receiptTime = status == 'read'
          ? event['read_at']
          : event['delivered_at'];
      setState(() {
        for (var index = 0; index < _messages.length; index++) {
          final message = _messages[index];
          if (!ids.contains(int.tryParse('${message['id']}'))) continue;
          _messages[index] = {
            ...message,
            'delivered_at': receiptTime ?? message['delivered_at'],
            if (status == 'read') 'read_at': receiptTime,
          };
        }
      });
      unawaited(widget.api.cacheMessagesFor(_friendId, _messages));
      return;
    }
    if (event['type'] == 'message_deleted') {
      final messageId = int.tryParse('${event['message_id']}');
      if (messageId != null && mounted) {
        _applyMessageDeletion(
          messageId,
          unsent: event['unsent_after_window'] == true,
        );
      }
      return;
    }
    if (event['type'] == 'conversation_timer_updated') {
      final lowId = int.tryParse('${event['user_low_id']}');
      final highId = int.tryParse('${event['user_high_id']}');
      final pair = [widget.currentUserId, _friendId]..sort();
      if (lowId == pair[0] && highId == pair[1] && mounted) {
        final duration = event['duration_seconds'];
        setState(() => _timerSeconds = duration is int ? duration : null);
      }
      return;
    }
    if (event['type'] != 'message' ||
        event['message'] is! Map<String, dynamic>) {
      return;
    }
    final message = event['message'] as Map<String, dynamic>;
    final senderId = message['sender_id'];
    final recipientId = message['recipient_id'];
    final belongsToConversation =
        (senderId == widget.currentUserId && recipientId == _friendId) ||
        (senderId == _friendId && recipientId == widget.currentUserId);
    if (belongsToConversation) {
      _upsertMessage(message);
      if (senderId == _friendId && recipientId == widget.currentUserId) {
        unawaited(_markCurrentChatRead());
      }
    }
  }

  Future<void> _markCurrentChatRead() async {
    if (_chatSettings['read_receipts'] != true) return;
    try {
      await widget.api.markMessagesRead(_friendId);
      _readReceiptRetryAttempt = 0;
      _readReceiptRetryTimer?.cancel();
      _readReceiptRetryTimer = null;
    } catch (error) {
      debugPrint('Could not update Link Chat read status: $error');
      if (!mounted ||
          _readReceiptRetryTimer != null ||
          _readReceiptRetryAttempt >= 2) {
        return;
      }
      _readReceiptRetryAttempt++;
      _readReceiptRetryTimer = Timer(
        Duration(seconds: 2 * _readReceiptRetryAttempt),
        () {
          _readReceiptRetryTimer = null;
          if (mounted) unawaited(_markCurrentChatRead());
        },
      );
    }
  }

  void _upsertMessage(Map<String, dynamic> message) {
    if (!mounted) return;
    final isNew = !_messages.any((item) => item['id'] == message['id']);
    setState(() {
      final index = _messages.indexWhere((item) => item['id'] == message['id']);
      if (index >= 0) {
        _messages[index] = {..._messages[index], ...message};
      } else {
        _messages.add(message);
      }
      _sortMessagesLatestLast();
    });
    if (isNew) {
      _scrollToLatest();
      if (_chatSettings['auto_save_photos'] == true) {
        unawaited(_autoSavePhoto(message));
      }
    }
    unawaited(widget.api.cacheMessagesFor(_friendId, _messages));
    _scheduleExpiry();
  }

  Future<void> _autoSavePhoto(Map<String, dynamic> message) async {
    if (message['sender_id'] == widget.currentUserId ||
        message['message_type'] != 'media' ||
        !'${message['media_type'] ?? ''}'.toLowerCase().startsWith('image/') ||
        kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.android &&
            defaultTargetPlatform != TargetPlatform.iOS)) {
      return;
    }
    try {
      var hasPermission = await Gal.hasAccess();
      if (!hasPermission) hasPermission = await Gal.requestAccess();
      if (!hasPermission) {
        throw const ApiException('Photo-library access was not granted.');
      }
      final mediaUrl = message['media_url']?.toString();
      if (mediaUrl == null || mediaUrl.isEmpty) {
        throw const ApiException('The received photo has no media URL.');
      }
      final bytes = await widget.api.downloadMediaBytes(
        _mediaUrl(widget.api.baseUrl, mediaUrl),
      );
      await Gal.putImageBytes(
        bytes,
        name:
            'deng_link_${message['id'] ?? DateTime.now().millisecondsSinceEpoch}',
        album: 'Deng Link Chats',
      );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Could not save the received photo: '
              '${error is ApiException ? error.message : error}',
            ),
          ),
        );
      }
    }
  }

  void _onMessageChanged(String text) {
    if (_chatSettings['typing_indicator'] != true) return;
    final isTyping = text.trim().isNotEmpty;
    if (isTyping && !_sentTypingState) unawaited(_sendTypingState(true));
    _typingTimer?.cancel();
    if (isTyping) {
      _typingTimer = Timer(
        const Duration(seconds: 2),
        () => unawaited(_sendTypingState(false)),
      );
    } else if (_sentTypingState) {
      unawaited(_sendTypingState(false));
    }
  }

  Future<void> _sendTypingState(bool isTyping) async {
    if (isTyping && _chatSettings['typing_indicator'] != true) return;
    if (_sentTypingState == isTyping) return;
    _sentTypingState = isTyping;
    try {
      widget.api.sendSocketEvent({
        'type': 'typing',
        'to_user_id': _friendId,
        'is_typing': isTyping,
      });
    } on ApiException catch (error) {
      _sentTypingState = false;
      debugPrint('Could not send Link Chat typing status: $error');
    }
  }

  void _scrollToLatest({bool animate = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_messageScrollController.hasClients) return;
      final position = _messageScrollController.position;
      final target = position.minScrollExtent;
      if (animate) {
        unawaited(
          _messageScrollController.animateTo(
            target,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOut,
          ),
        );
      } else {
        _messageScrollController.jumpTo(target);
      }
    });
  }

  void _sortMessagesLatestLast() {
    _messages.sort(_compareMessageOrder);
  }

  int _compareMessageOrder(
    Map<String, dynamic> first,
    Map<String, dynamic> second,
  ) {
    final firstCreated = DateTime.tryParse('${first['created_at'] ?? ''}');
    final secondCreated = DateTime.tryParse('${second['created_at'] ?? ''}');
    if (firstCreated == null && secondCreated != null) return -1;
    if (secondCreated == null && firstCreated != null) return 1;
    if (firstCreated != null && secondCreated != null) {
      final byCreated = firstCreated.compareTo(secondCreated);
      if (byCreated != 0) return byCreated;
    }
    return (int.tryParse('${first['id']}') ?? 0).compareTo(
      int.tryParse('${second['id']}') ?? 0,
    );
  }

  void _scheduleExpiry() {
    _expiryTimer?.cancel();
    final now = DateTime.now();
    final expiries = _messages
        .map((message) => DateTime.tryParse('${message['expires_at']}'))
        .whereType<DateTime>()
        .where((expiry) => expiry.isAfter(now))
        .toList();
    if (expiries.isEmpty) return;
    expiries.sort();
    _expiryTimer = Timer(expiries.first.difference(now), () {
      if (!mounted) return;
      setState(() {});
      _scheduleExpiry();
    });
  }

  List<Map<String, dynamic>> get _visibleMessages {
    final now = DateTime.now();
    final visible = _messages.where((message) {
      if (message['unsent_after_window'] == true) return true;
      final expiry = DateTime.tryParse('${message['expires_at']}');
      return expiry == null || expiry.isAfter(now);
    }).toList();
    visible.sort(_compareMessageOrder);
    return visible;
  }

  void _applyMessageDeletion(int messageId, {required bool unsent}) {
    setState(() {
      final index = _messages.indexWhere(
        (message) => message['id'] == messageId,
      );
      if (index < 0) return;
      if (unsent) {
        _messages[index] = {
          ..._messages[index],
          'content': null,
          'is_deleted_by_user': true,
          'unsent_after_window': true,
        };
      } else {
        _messages.removeAt(index);
      }
    });
    unawaited(widget.api.cacheMessagesFor(_friendId, _messages));
    _scheduleExpiry();
  }

  Future<void> _deleteMessage(
    Map<String, dynamic> message,
    String action,
  ) async {
    try {
      final id = int.parse('${message['id']}');
      final result = await widget.api.deleteMessage(id, action: action);
      if (mounted) {
        _applyMessageDeletion(
          id,
          unsent:
              result['action'] == 'unsend' ||
              result['unsent_after_window'] == true,
        );
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ApiException ? error.message : '$error',
        );
      }
    }
  }

  Future<void> _showMessageOptions(Map<String, dynamic> message) async {
    final isMine = message['sender_id'] == widget.currentUserId;
    final messageId = int.tryParse('${message['id']}');
    final isPinned = messageId != null && _pinnedMessageIds.contains(messageId);
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_chatSettings['pin_messages'] == true)
              ListTile(
                leading: Icon(
                  isPinned ? Icons.push_pin_outlined : Icons.push_pin,
                ),
                title: Text(isPinned ? 'Unpin message' : 'Pin message'),
                onTap: () => Navigator.pop(context, isPinned ? 'unpin' : 'pin'),
              ),
            if (isMine)
              ListTile(
                leading: const Icon(Icons.undo),
                title: const Text('Unsend for everyone'),
                onTap: () => Navigator.pop(context, 'unsend'),
              ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('Delete for me'),
              onTap: () => Navigator.pop(context, 'delete_for_me'),
            ),
            if (!isMine)
              ListTile(
                leading: const Icon(Icons.reply),
                title: const Text('Reply'),
                onTap: () => Navigator.pop(context, 'reply'),
              ),
          ],
        ),
      ),
    );
    if (action == 'reply') {
      _replyTo(message);
    } else if (action == 'pin' || action == 'unpin') {
      await _togglePinnedMessage(message);
    } else if (action != null) {
      await _deleteMessage(message, action);
    }
  }

  void _replyTo(Map<String, dynamic> message) {
    final sender = '${message['sender_name'] ?? 'your connection'}';
    final content = message['message_type'] == 'voice'
        ? 'voice note'
        : '${message['content'] ?? ''}'.trim();
    final quote = content.isEmpty ? '' : '"$content" ';
    _messageController.text = 'Replying to $sender: $quote';
    _messageController.selection = TextSelection.collapsed(
      offset: _messageController.text.length,
    );
    _messageFocusNode.requestFocus();
  }

  List<int> get _pinnedMessageIds =>
      (_chatSettings['pinned_message_ids'] as List? ?? const [])
          .map((id) => int.tryParse('$id'))
          .whereType<int>()
          .toList();

  Future<void> _togglePinnedMessage(Map<String, dynamic> message) async {
    final messageId = int.tryParse('${message['id']}');
    if (messageId == null) return;
    final pinnedIds = _pinnedMessageIds;
    if (pinnedIds.contains(messageId)) {
      pinnedIds.remove(messageId);
    } else {
      if (pinnedIds.length >= 100) {
        setState(() => _error = 'This chat already has 100 pinned messages.');
        return;
      }
      pinnedIds.add(messageId);
    }
    try {
      final settings = await widget.api.updateChatSettings(_friendId, {
        'pinned_message_ids': pinnedIds,
      });
      _applyChatSettings(settings);
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ApiException ? error.message : '$error',
        );
      }
    }
  }

  void _applyChatSettings(Map<String, dynamic> settings) {
    if (!mounted) return;
    setState(() => _chatSettings = settings);
    if (settings['typing_indicator'] != true) {
      _typingTimer?.cancel();
      _remoteTypingTimer?.cancel();
      if (_sentTypingState) unawaited(_sendTypingState(false));
      setState(() => _otherTyping = false);
    }
  }

  Future<void> _openChatSettings() async {
    final shouldCloseChat = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (context) => ChatSettingsScreen(
          api: widget.api,
          friend: widget.friend,
          initialSettings: _chatSettings,
          initialTimerSeconds: _timerSeconds,
          onSettingsChanged: _applyChatSettings,
          onTimerChanged: (seconds) {
            if (mounted) setState(() => _timerSeconds = seconds);
          },
        ),
      ),
    );
    if (shouldCloseChat == true && mounted) {
      Navigator.of(context).pop(true);
    }
  }

  Future<void> _sendText() async {
    final content = _messageController.text.trim();
    if (content.isEmpty || _sending) return;
    setState(() {
      _sending = true;
      _uploadProgress = null;
      _error = null;
    });
    try {
      final message = await widget.api.sendMessage(_friendId, content);
      _upsertMessage(message);
      _messageController.clear();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ApiException ? error.message : '$error',
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _sending = false;
          _uploadProgress = null;
        });
      }
    }
  }

  Future<void> _pickAttachment() async {
    if (_sending || _recording) return;
    final source = await showModalBottomSheet<_ChatAttachmentSource>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('Choose photo from gallery'),
              onTap: () =>
                  Navigator.pop(context, _ChatAttachmentSource.galleryPhoto),
            ),
            ListTile(
              leading: const Icon(Icons.video_library_outlined),
              title: const Text('Choose video from gallery'),
              onTap: () =>
                  Navigator.pop(context, _ChatAttachmentSource.galleryVideo),
            ),
            ListTile(
              leading: const Icon(Icons.camera_alt_outlined),
              title: const Text('Take a photo'),
              onTap: () =>
                  Navigator.pop(context, _ChatAttachmentSource.cameraPhoto),
            ),
            ListTile(
              leading: const Icon(Icons.videocam_outlined),
              title: const Text('Record a video'),
              onTap: () =>
                  Navigator.pop(context, _ChatAttachmentSource.cameraVideo),
            ),
            ListTile(
              leading: const Icon(Icons.audiotrack_outlined),
              title: const Text('Choose audio file'),
              onTap: () => Navigator.pop(context, _ChatAttachmentSource.audio),
            ),
            ListTile(
              leading: const Icon(Icons.attach_file),
              title: const Text('Choose document'),
              onTap: () =>
                  Navigator.pop(context, _ChatAttachmentSource.document),
            ),
          ],
        ),
      ),
    );
    if (source == null || !mounted) return;
    setState(() {
      _sending = true;
      _uploadProgress = null;
      _error = null;
    });
    try {
      if (source != _ChatAttachmentSource.audio &&
          source != _ChatAttachmentSource.document) {
        final isPhoto =
            source == _ChatAttachmentSource.galleryPhoto ||
            source == _ChatAttachmentSource.cameraPhoto;
        final isCamera =
            source == _ChatAttachmentSource.cameraPhoto ||
            source == _ChatAttachmentSource.cameraVideo;
        final pickedFile = isPhoto
            ? await _imagePicker.pickImage(
                source: isCamera ? ImageSource.camera : ImageSource.gallery,
                imageQuality: 85,
                maxWidth: 2048,
                maxHeight: 2048,
              )
            : await _imagePicker.pickVideo(
                source: isCamera ? ImageSource.camera : ImageSource.gallery,
              );
        if (pickedFile == null) return;
        await _sendPickedMedia(
          fileName: pickedFile.name,
          fileSize: await pickedFile.length(),
          mediaStream: pickedFile.openRead(),
        );
        return;
      }

      final isAudio = source == _ChatAttachmentSource.audio;
      final selection = await FilePicker.platform.pickFiles(
        type: isAudio ? FileType.audio : FileType.custom,
        allowedExtensions: isAudio
            ? const ['aac', 'm4a', 'mp3', 'ogg', 'opus', 'wav']
            : const [
                'csv',
                'doc',
                'docx',
                'pdf',
                'ppt',
                'pptx',
                'txt',
                'xls',
                'xlsx',
                'zip',
              ],
        allowMultiple: false,
        withReadStream: true,
      );
      if (selection == null || selection.files.isEmpty) return;
      final file = selection.files.single;
      final mediaStream = file.readStream;
      final bytes = file.bytes;
      if ((mediaStream == null || file.size <= 0) &&
          (bytes == null || bytes.isEmpty)) {
        throw const ApiException('The selected file could not be read.');
      }
      await _sendPickedMedia(
        fileName: file.name,
        fileSize: file.size,
        mediaStream: mediaStream,
        bytes: mediaStream == null ? bytes : null,
      );
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ApiException ? error.message : '$error',
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _sending = false;
          _uploadProgress = null;
        });
      }
    }
  }

  Future<void> _sendPickedMedia({
    required String fileName,
    required int fileSize,
    Stream<List<int>>? mediaStream,
    Uint8List? bytes,
  }) async {
    final maxSize = 150 * 1024 * 1024;
    if (fileSize > maxSize) {
      throw ApiException(
        'This attachment exceeds the ${maxSize ~/ (1024 * 1024)} MB limit.',
      );
    }
    final message = await widget.api.sendMediaMessage(
      _friendId,
      bytes: bytes,
      fileName: fileName,
      fileSize: fileSize,
      mediaStream: mediaStream,
      content: fileName,
      onUploadProgress: (progress) {
        if (mounted) setState(() => _uploadProgress = progress);
      },
    );
    _upsertMessage(message);
  }

  Future<void> _pickEmoji() async {
    final choice = await showDengLinkEmojiPicker(context, allowStickers: true);
    if (choice == null) return;
    if (choice.sendAsSticker) {
      await _sendSticker(choice);
    } else {
      insertAtSelection(_messageController, choice.insertText);
    }
  }

  Future<void> _sendSticker(DengLinkEmojiChoice choice) async {
    if (_sending) return;
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      final message = await widget.api.sendMessage(
        _friendId,
        choice.messageText,
      );
      _upsertMessage(message);
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ApiException ? error.message : '$error',
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _toggleRecording() async {
    if (_recording) {
      await _finishRecording();
      return;
    }
    try {
      if (!await _recorder.hasPermission()) {
        throw const ApiException(
          'Microphone permission is required for voice notes.',
        );
      }
      _recordedBytes = BytesBuilder(copy: false);
      final audioStream = await _recorder.startStream(
        const RecordConfig(
          encoder: AudioEncoder.pcm16bits,
          sampleRate: 44100,
          numChannels: 1,
        ),
      );
      _recordingSubscription = audioStream.listen(
        _recordedBytes!.add,
        onError: (Object error) {
          if (mounted) setState(() => _error = 'Recording failed: $error');
        },
      );
      if (mounted) {
        setState(() {
          _recording = true;
          _error = null;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ApiException ? error.message : '$error',
        );
      }
    }
  }

  Future<void> _finishRecording() async {
    setState(() {
      _recording = false;
    });
    try {
      await _recorder.stop();
      await _recordingSubscription?.cancel();
      _recordingSubscription = null;
      final pcmBytes = _recordedBytes?.takeBytes() ?? Uint8List(0);
      _recordedBytes = null;
      if (pcmBytes.isEmpty) {
        throw const ApiException('No audio was captured.');
      }
      if (!mounted) return;
      final shouldSend = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Voice note preview'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('Review the waveform before sending.'),
              const SizedBox(height: 18),
              _VoiceWaveformPreview(pcmBytes: pcmBytes),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Discard'),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.pop(context, true),
              icon: const Icon(Icons.send_rounded),
              label: const Text('Send Voice Note'),
            ),
          ],
        ),
      );
      if (shouldSend != true || !mounted) return;
      setState(() => _sending = true);
      final message = await widget.api.sendVoiceMessage(
        _friendId,
        _wrapPcmAsWav(pcmBytes),
      );
      _upsertMessage(message);
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ApiException ? error.message : '$error',
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Uint8List _wrapPcmAsWav(Uint8List pcm) {
    const sampleRate = 44100;
    const channels = 1;
    const bitsPerSample = 16;
    final header = ByteData(44)
      ..setUint8(0, 0x52)
      ..setUint8(1, 0x49)
      ..setUint8(2, 0x46)
      ..setUint8(3, 0x46)
      ..setUint32(4, 36 + pcm.length, Endian.little)
      ..setUint8(8, 0x57)
      ..setUint8(9, 0x41)
      ..setUint8(10, 0x56)
      ..setUint8(11, 0x45)
      ..setUint8(12, 0x66)
      ..setUint8(13, 0x6d)
      ..setUint8(14, 0x74)
      ..setUint8(15, 0x20)
      ..setUint32(16, 16, Endian.little)
      ..setUint16(20, 1, Endian.little)
      ..setUint16(22, channels, Endian.little)
      ..setUint32(24, sampleRate, Endian.little)
      ..setUint32(28, sampleRate * channels * bitsPerSample ~/ 8, Endian.little)
      ..setUint16(32, channels * bitsPerSample ~/ 8, Endian.little)
      ..setUint16(34, bitsPerSample, Endian.little)
      ..setUint8(36, 0x64)
      ..setUint8(37, 0x61)
      ..setUint8(38, 0x74)
      ..setUint8(39, 0x61)
      ..setUint32(40, pcm.length, Endian.little);
    return Uint8List.fromList([...header.buffer.asUint8List(), ...pcm]);
  }

  Future<void> _startCall({required bool video}) async {
    if (_startingCall) return;
    CallTonePlayer.prepareFromUserGesture();
    setState(() => _startingCall = true);
    try {
      final call = await widget.api.startCall(_friendId, video: video);
      final callId = call['call_id']?.toString();
      if (callId == null || callId.isEmpty) {
        throw const ApiException('The server did not create a call session.');
      }
      if (!mounted) return;
      final name =
          call['user_name']?.toString() ??
          '${widget.friend['full_name'] ?? 'Friend'}';
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (context) => CallScreen(
            api: widget.api,
            otherUserId: _friendId,
            otherUserName: name,
            otherUserProfilePhoto:
                widget.friend['profile_photo']?.toString() ??
                widget.friend['avatar_url']?.toString(),
            callId: callId,
            isVideo: video,
            isIncoming: false,
            initialStatus: call['status']?.toString() ?? 'calling',
          ),
        ),
      );
      if (mounted) FocusManager.instance.primaryFocus?.unfocus();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              error is ApiException
                  ? error.message
                  : 'Could not start the call. Please try again.',
            ),
          ),
        );
      }
    } finally {
      await CallTonePlayer.cancelPrepared();
      if (mounted) setState(() => _startingCall = false);
    }
  }

  String _lastActiveLabel() {
    final timestamp = DateTime.tryParse(_friendLastActive ?? '');
    if (timestamp == null) return 'Last active recently';
    final elapsed = DateTime.now().difference(timestamp.toLocal());
    if (elapsed.inMinutes < 1) return 'Last active just now';
    if (elapsed.inHours < 1) return 'Last active ${elapsed.inMinutes}m ago';
    if (elapsed.inDays < 1) return 'Last active ${elapsed.inHours}h ago';
    return 'Last active ${elapsed.inDays}d ago';
  }

  @override
  Widget build(BuildContext context) {
    final friendName = '${widget.friend['full_name'] ?? 'Deng Link member'}';
    final statusError = _error ?? _loadError;
    return ResponsiveAppFrame(
      child: Scaffold(
        appBar: AppBar(
          title: Row(
            children: [
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: _openChatSettings,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      children: [
                        _OnlineAvatar(
                          user: widget.friend,
                          baseUrl: widget.api.baseUrl,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                friendName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              Text(
                                _otherTyping
                                    ? 'Typing...'
                                    : _friendIsOnline
                                    ? 'Online'
                                    : _lastActiveLabel(),
                                style: Theme.of(context).textTheme.labelSmall,
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
          actions: [
            if (widget.friend['is_verification_contact'] != true) ...[
              IconButton(
                tooltip: 'Audio call',
                onPressed: _startingCall
                    ? null
                    : () => unawaited(_startCall(video: false)),
                icon: const Icon(Icons.call_outlined),
              ),
              IconButton(
                tooltip: 'Video call',
                onPressed: _startingCall
                    ? null
                    : () => unawaited(_startCall(video: true)),
                icon: const Icon(Icons.videocam_outlined),
              ),
            ],
          ],
        ),
        body: Column(
          children: [
            if (_uploadProgress != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Column(
                  children: [
                    LinearProgressIndicator(value: _uploadProgress),
                    Text(
                      'Uploading ${(_uploadProgress! * 100).round()}%',
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                  ],
                ),
              ),
            Expanded(
              child: _isLocked
                  ? _loadError != null
                        ? _SimpleError(
                            message: _safeMessengerMessage(_loadError!),
                            onRetry: _prepareConversation,
                          )
                        : const Center(child: CircularProgressIndicator())
                  : _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _loadError != null && _messages.isEmpty
                  ? _SimpleError(
                      message: _safeMessengerMessage(_loadError!),
                      onRetry: _loadMessages,
                    )
                  : _visibleMessages.isEmpty
                  ? const Center(child: Text('Say hello to start chatting.'))
                  : ListView.builder(
                      controller: _messageScrollController,
                      reverse: true,
                      padding: const EdgeInsets.all(14),
                      itemCount: _visibleMessages.length,
                      itemBuilder: (context, index) {
                        final message =
                            _visibleMessages[_visibleMessages.length -
                                index -
                                1];
                        final mine =
                            message['sender_id'] == widget.currentUserId;
                        return _MessageBubble(
                          message: message,
                          isMine: mine,
                          baseUrl: widget.api.baseUrl,
                          onCallBack: message['call_metadata'] is Map
                              ? () => unawaited(
                                  _startCall(
                                    video:
                                        (message['call_metadata']
                                            as Map)['call_type'] ==
                                        'video',
                                  ),
                                )
                              : null,
                          onOptions: () =>
                              unawaited(_showMessageOptions(message)),
                        );
                      },
                    ),
            ),
            if (statusError != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Text(
                  _safeMessengerMessage(statusError),
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
                child: Row(
                  children: [
                    if (widget.friend['is_verification_contact'] != true) ...[
                      IconButton(
                        tooltip: 'Choose emoji',
                        onPressed: _sending || _recording ? null : _pickEmoji,
                        icon: const Icon(Icons.emoji_emotions_outlined),
                      ),
                      IconButton(
                        tooltip: 'Attach photo, video, or file',
                        onPressed: _sending || _recording
                            ? null
                            : _pickAttachment,
                        style: IconButton.styleFrom(
                          overlayColor: Colors.transparent,
                          splashFactory: NoSplash.splashFactory,
                          highlightColor: Colors.transparent,
                          hoverColor: Colors.transparent,
                        ),
                        icon: const Icon(Icons.attach_file),
                      ),
                      IconButton(
                        tooltip: _recording
                            ? 'Stop and send voice note'
                            : 'Record voice note',
                        onPressed: _sending ? null : _toggleRecording,
                        color: _recording ? Colors.red : null,
                        icon: Icon(
                          _recording ? Icons.stop_circle : Icons.mic_none,
                        ),
                      ),
                    ],
                    Expanded(
                      child: TextField(
                        controller: _messageController,
                        focusNode: _messageFocusNode,
                        textCapitalization: TextCapitalization.sentences,
                        textInputAction: TextInputAction.send,
                        onChanged: _onMessageChanged,
                        onSubmitted: (_) => _sendText(),
                        decoration: InputDecoration(
                          hintText: _recording
                              ? 'Recording voice note...'
                              : 'Message your connection',
                          suffixIcon: _sending
                              ? const Padding(
                                  padding: EdgeInsets.all(12),
                                  child: SizedBox.square(
                                    dimension: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  ),
                                )
                              : InputLanguagePickerButton(
                                  controller: _messageController,
                                ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    IconButton.filled(
                      tooltip: 'Send message',
                      onPressed: _sending || _recording ? null : _sendText,
                      icon: const Icon(Icons.send),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class ChatSettingsScreen extends StatefulWidget {
  const ChatSettingsScreen({
    required this.api,
    required this.friend,
    required this.initialSettings,
    required this.initialTimerSeconds,
    required this.onSettingsChanged,
    required this.onTimerChanged,
    super.key,
  });

  final ApiService api;
  final Map<String, dynamic> friend;
  final Map<String, dynamic> initialSettings;
  final int? initialTimerSeconds;
  final ValueChanged<Map<String, dynamic>> onSettingsChanged;
  final ValueChanged<int?> onTimerChanged;

  @override
  State<ChatSettingsScreen> createState() => _ChatSettingsScreenState();
}

class _ChatSettingsScreenState extends State<ChatSettingsScreen> {
  final LocalAuthentication _localAuthentication = LocalAuthentication();
  late Map<String, dynamic> _settings;
  int? _timerSeconds;
  bool _hasChatLock = false;
  bool _loading = true;
  bool _saving = false;
  String? _error;

  int get _friendId => widget.friend['id'] as int;

  bool get _gallerySupported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  @override
  void initState() {
    super.initState();
    _settings = Map<String, dynamic>.of(widget.initialSettings);
    _timerSeconds = widget.initialTimerSeconds;
    unawaited(_loadSettings());
  }

  Future<void> _loadSettings() async {
    try {
      final values = await Future.wait([
        widget.api.getChatSettings(_friendId),
        widget.api.getConversationTimer(_friendId),
      ]);
      final response = values[0] as Map<String, dynamic>;
      if (!mounted) return;
      setState(() {
        _settings = response['settings'] as Map<String, dynamic>;
        _hasChatLock = response['has_chat_lock'] == true;
        _timerSeconds = values[1] as int?;
        _error = null;
      });
      widget.onSettingsChanged(_settings);
      widget.onTimerChanged(_timerSeconds);
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = error is ApiException ? error.message : '$error');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _updateSettings(Map<String, dynamic> updates) async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final settings = await widget.api.updateChatSettings(_friendId, updates);
      if (!mounted) return;
      setState(() => _settings = settings);
      widget.onSettingsChanged(settings);
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ApiException ? error.message : '$error',
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _setBoolean(String key, bool value) async {
    final updates = <String, dynamic>{key: value};
    if (key == 'restricted' && value) {
      updates['read_receipts'] = false;
      updates['typing_indicator'] = false;
    }
    await _updateSettings(updates);
  }

  Future<void> _changeTimer(int seconds) async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final duration = await widget.api.updateConversationTimer(
        _friendId,
        seconds == 0 ? null : seconds,
      );
      if (!mounted) return;
      setState(() => _timerSeconds = duration);
      widget.onTimerChanged(duration);
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ApiException ? error.message : '$error',
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _setChatLock() async {
    final passcode = TextEditingController();
    final confirmation = TextEditingController();
    String? dialogError;
    final shouldSave = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text(_hasChatLock ? 'Change chat lock' : 'Set chat lock'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: passcode,
                autofocus: true,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: 'PIN or password (4 to 72 characters)',
                ),
              ),
              TextField(
                controller: confirmation,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: 'Confirm PIN or password',
                ),
              ),
              if (dialogError != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    dialogError!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () {
                if (passcode.text.trim().length < 4 ||
                    passcode.text.length > 72) {
                  setDialogState(() {
                    dialogError = 'Use 4 to 72 characters.';
                  });
                  return;
                }
                if (passcode.text != confirmation.text) {
                  setDialogState(() {
                    dialogError = 'The passcodes do not match.';
                  });
                  return;
                }
                Navigator.pop(context, true);
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    if (shouldSave != true || !mounted) {
      passcode.dispose();
      confirmation.dispose();
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.api.setChatLock(_friendId, passcode.text);
      if (!mounted) return;
      setState(() {
        _hasChatLock = true;
        _settings['biometric_unlock'] = false;
      });
      widget.onSettingsChanged(_settings);
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Chat lock enabled.')));
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ApiException ? error.message : '$error',
        );
      }
    } finally {
      passcode.dispose();
      confirmation.dispose();
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _removeChatLock() async {
    final confirmed = await _confirm(
      title: 'Remove chat lock?',
      message: 'This conversation will no longer require a passcode to open.',
      action: 'Remove',
    );
    if (!confirmed || !mounted) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.api.removeChatLock(_friendId);
      if (!mounted) return;
      setState(() {
        _hasChatLock = false;
        _settings['biometric_unlock'] = false;
      });
      widget.onSettingsChanged(_settings);
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Chat lock removed.')));
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ApiException ? error.message : '$error',
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _toggleBiometric(bool enabled) async {
    if (enabled) {
      try {
        final available = await _localAuthentication.getAvailableBiometrics();
        if (available.isEmpty) {
          throw const ApiException(
            'No biometric unlock method is enrolled on this device.',
          );
        }
      } catch (error) {
        if (mounted) {
          setState(
            () => _error = error is ApiException ? error.message : '$error',
          );
        }
        return;
      }
    }
    await _setBoolean('biometric_unlock', enabled);
  }

  Future<void> _blockFriend() async {
    final confirmed = await _confirm(
      title: 'Block this connection?',
      message: 'Blocking removes the friendship and prevents profile and message access.',
      action: 'Block',
    );
    if (!confirmed || !mounted) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.api.blockUser(_friendId);
      if (mounted) Navigator.of(context).pop(true);
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ApiException ? error.message : '$error',
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _deleteChat() async {
    final confirmed = await _confirm(
      title: 'Delete this chat?',
      message: 'This removes the conversation history from your chat list.',
      action: 'Delete',
    );
    if (!confirmed || !mounted) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.api.deleteConversation(_friendId);
      if (mounted) Navigator.of(context).pop(true);
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ApiException ? error.message : '$error',
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<bool> _confirm({
    required String title,
    required String message,
    required String action,
  }) async {
    return await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(title),
            content: Text(message),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(action),
              ),
            ],
          ),
        ) ??
        false;
  }

  @override
  Widget build(BuildContext context) {
    final friendName =
        '${widget.friend['full_name'] ?? 'Deng Link connection'}';
    return ResponsiveAppFrame(
      child: Scaffold(
        appBar: AppBar(title: const Text('Chat Settings & Info')),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : ListView(
                children: [
                  if (_error != null)
                    MaterialBanner(
                      content: Text(_safeMessengerMessage(_error!)),
                      actions: [
                        TextButton(
                          onPressed: _loadSettings,
                          child: const Text('Retry'),
                        ),
                      ],
                    ),
                  ListTile(
                    leading: const Icon(Icons.person_outline),
                    title: Text(friendName),
                    subtitle: const Text('Settings apply to this conversation'),
                  ),
                  const Divider(),
                  ListTile(
                    leading: const Icon(Icons.timer_outlined),
                    title: const Text('Disappearing Messages'),
                    subtitle: const Text(
                      'Choose when messages expire for both participants.',
                    ),
                    trailing: DropdownButton<int>(
                      value:
                          const {
                            0,
                            30,
                            300,
                            3600,
                            86400,
                            604800,
                          }.contains(_timerSeconds ?? 0)
                          ? _timerSeconds ?? 0
                          : 0,
                      onChanged: _saving
                          ? null
                          : (seconds) {
                              if (seconds != null) {
                                unawaited(_changeTimer(seconds));
                              }
                            },
                      items: const [
                        DropdownMenuItem(value: 0, child: Text('Off')),
                        DropdownMenuItem(value: 30, child: Text('30 sec')),
                        DropdownMenuItem(value: 300, child: Text('5 min')),
                        DropdownMenuItem(value: 3600, child: Text('1 hour')),
                        DropdownMenuItem(value: 86400, child: Text('24 hours')),
                        DropdownMenuItem(value: 604800, child: Text('7 days')),
                      ],
                    ),
                  ),
                  SwitchListTile(
                    secondary: const Icon(Icons.done_all),
                    title: const Text('Read Receipts'),
                    subtitle: const Text(
                      'Let this connection know when you read messages.',
                    ),
                    value: _settings['read_receipts'] == true,
                    onChanged: _saving
                        ? null
                        : (value) =>
                              unawaited(_setBoolean('read_receipts', value)),
                  ),
                  SwitchListTile(
                    secondary: const Icon(Icons.more_horiz),
                    title: const Text('Typing Indicator'),
                    subtitle: const Text('Show when either of you is typing.'),
                    value: _settings['typing_indicator'] == true,
                    onChanged: _saving
                        ? null
                        : (value) =>
                              unawaited(_setBoolean('typing_indicator', value)),
                  ),
                  SwitchListTile(
                    secondary: const Icon(Icons.push_pin_outlined),
                    title: const Text('Pin Messages'),
                    subtitle: Text(
                      '${(_settings['pinned_message_ids'] as List? ?? const []).length} messages pinned',
                    ),
                    value: _settings['pin_messages'] == true,
                    onChanged: _saving
                        ? null
                        : (value) =>
                              unawaited(_setBoolean('pin_messages', value)),
                  ),
                  SwitchListTile(
                    secondary: const Icon(Icons.photo_library_outlined),
                    title: const Text('Auto-Save Photos'),
                    subtitle: Text(
                      _gallerySupported
                          ? 'Save received chat photos to your device gallery.'
                          : 'Gallery auto-save is available on Android and iOS.',
                    ),
                    value: _settings['auto_save_photos'] == true,
                    onChanged: _saving
                        ? null
                        : (value) {
                            if (value && !_gallerySupported) {
                              setState(
                                () => _error = 'Gallery auto-save is available on Android and iOS.',
                              );
                              return;
                            }
                            unawaited(_setBoolean('auto_save_photos', value));
                          },
                  ),
                  SwitchListTile(
                    secondary: const Icon(Icons.visibility_off_outlined),
                    title: const Text('Restrict'),
                    subtitle: const Text(
                      'Turn off read receipts and typing status for this chat.',
                    ),
                    value: _settings['restricted'] == true,
                    onChanged: _saving
                        ? null
                        : (value) =>
                              unawaited(_setBoolean('restricted', value)),
                  ),
                  ListTile(
                    leading: const Icon(Icons.lock_outline),
                    title: const Text('Chat Lock'),
                    subtitle: Text(
                      _hasChatLock
                          ? 'Passcode enabled${_settings['biometric_unlock'] == true ? ' · Biometric unlock' : ''}'
                          : 'Protect this conversation with a PIN or password.',
                    ),
                    trailing: TextButton(
                      onPressed: _saving
                          ? null
                          : _hasChatLock
                          ? _removeChatLock
                          : _setChatLock,
                      child: Text(_hasChatLock ? 'Remove' : 'Set up'),
                    ),
                  ),
                  if (_hasChatLock)
                    SwitchListTile(
                      secondary: const Icon(Icons.fingerprint),
                      title: const Text('Biometric Unlock'),
                      subtitle: const Text(
                        'Use this device biometrics after setting a passcode.',
                      ),
                      value: _settings['biometric_unlock'] == true,
                      onChanged: _saving
                          ? null
                          : (value) => unawaited(_toggleBiometric(value)),
                    ),
                  const Divider(),
                  ListTile(
                    leading: const Icon(Icons.block_outlined),
                    title: const Text('Block'),
                    subtitle: const Text(
                      'Remove the friendship and block profile and message access.',
                    ),
                    onTap: _saving ? null : _blockFriend,
                  ),
                  ListTile(
                    leading: Icon(
                      Icons.delete_outline,
                      color: Theme.of(context).colorScheme.error,
                    ),
                    title: Text(
                      'Delete Chat',
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                    subtitle: const Text('Delete this conversation history.'),
                    onTap: _saving ? null : _deleteChat,
                  ),
                  if (_saving)
                    const Padding(
                      padding: EdgeInsets.all(16),
                      child: Center(child: CircularProgressIndicator()),
                    ),
                ],
              ),
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  const _MessageBubble({
    required this.message,
    required this.isMine,
    required this.baseUrl,
    required this.onCallBack,
    required this.onOptions,
  });

  final Map<String, dynamic> message;
  final bool isMine;
  final String baseUrl;
  final VoidCallback? onCallBack;
  final VoidCallback onOptions;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isUnsent = message['unsent_after_window'] == true;
    final sticker = message['message_type'] == 'voice'
        ? null
        : dengLinkStickerFromMessage('${message['content'] ?? ''}');
    final isMediaMessage =
        message['message_type'] == 'media' && message['media_url'] is String;
    final isCallLog = message['message_type'] == 'call_log';
    final callMetadata = message['call_metadata'];
    final isVideoCall =
        callMetadata is Map && callMetadata['call_type'] == 'video';
    final callLogText = isCallLog
        ? _callLogText(message, isVideo: isVideoCall)
        : null;
    final mediaUrl = isMediaMessage
        ? _mediaUrl(baseUrl, '${message['media_url']}')
        : null;
    return Align(
      alignment: isMine ? Alignment.centerRight : Alignment.centerLeft,
      child: GestureDetector(
        onLongPress: isUnsent ? null : onOptions,
        child: Container(
          constraints: const BoxConstraints(maxWidth: 300),
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: isUnsent
                ? colorScheme.surfaceContainerHighest.withValues(alpha: .72)
                : isMine
                ? colorScheme.primary
                : colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(18),
          ),
          child: isUnsent
              ? Text(
                  isMine ? 'You unsent a message' : 'This message was unsent',
                  style: TextStyle(
                    color: colorScheme.onSurfaceVariant,
                    fontStyle: FontStyle.italic,
                    shadows: [
                      Shadow(
                        color: colorScheme.shadow.withValues(alpha: .2),
                        offset: const Offset(0, 1),
                        blurRadius: 2,
                      ),
                    ],
                  ),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (isMediaMessage && mediaUrl != null)
                      _ChatMediaAttachment(
                        url: mediaUrl,
                        mediaType: '${message['media_type'] ?? ''}',
                        fileName: '${message['content'] ?? 'File'}',
                        fileSize: int.tryParse('${message['media_size']}'),
                        isMine: isMine,
                      )
                    else if (isCallLog)
                      InkWell(
                        onTap: onCallBack,
                        borderRadius: BorderRadius.circular(8),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              isVideoCall
                                  ? Icons.videocam_outlined
                                  : Icons.call_outlined,
                              color: isMine
                                  ? Colors.white
                                  : colorScheme.primary,
                            ),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                callLogText ??
                                    '${message['content'] ?? 'Call'}',
                                style: TextStyle(
                                  color: isMine ? Colors.white : null,
                                ),
                              ),
                            ),
                            IconButton(
                              tooltip: 'Call back',
                              onPressed: onCallBack,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                minWidth: 36,
                                minHeight: 36,
                              ),
                              icon: Icon(
                                isVideoCall
                                    ? Icons.video_call_outlined
                                    : Icons.phone_callback_outlined,
                                color: isMine
                                    ? Colors.white
                                    : colorScheme.onSurface,
                              ),
                            ),
                          ],
                        ),
                      )
                    else
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: message['message_type'] == 'voice'
                                ? _VoiceNotePlayer(
                                    url: _mediaUrl(
                                      baseUrl,
                                      '${message['media_url']}',
                                    ),
                                    isMine: isMine,
                                    durationSeconds: int.tryParse(
                                      '${message['duration_seconds'] ?? ''}',
                                    ),
                                  )
                                : sticker != null
                                ? _StickerMessageCard(
                                    choice: sticker,
                                    isMine: isMine,
                                  )
                                : Text(
                                    '${message['content'] ?? ''}',
                                    style: TextStyle(
                                      color: isMine ? Colors.white : null,
                                    ),
                                  ),
                          ),
                          IconButton(
                            tooltip: 'Message options',
                            onPressed: onOptions,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                              minWidth: 36,
                              minHeight: 36,
                            ),
                            icon: Icon(
                              Icons.more_vert,
                              size: 18,
                              color: isMine
                                  ? Colors.white
                                  : colorScheme.onSurface,
                            ),
                          ),
                        ],
                      ),
                    if (isMediaMessage)
                      IconButton(
                        tooltip: 'Message options',
                        onPressed: onOptions,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 36,
                          minHeight: 32,
                        ),
                        icon: Icon(
                          Icons.more_vert,
                          size: 18,
                          color: isMine ? Colors.white : colorScheme.onSurface,
                        ),
                      ),
                    const SizedBox(height: 3),
                    _MessageTimestamp(message: message, isMine: isMine),
                  ],
                ),
        ),
      ),
    );
  }
}

String _callLogText(Map<String, dynamic> message, {required bool isVideo}) {
  final kind = isVideo ? 'Video' : 'Audio';
  final metadata = message['call_metadata'];
  if (metadata is! Map) return '${message['content'] ?? 'Call'}';
  switch (metadata['outcome']) {
    case 'completed':
      final content = message['content']?.toString() ?? '';
      final durationFromContent = content.contains('·')
          ? content.split('·').skip(1).join('·').trim()
          : '';
      final durationSeconds = int.tryParse(
        '${metadata['duration_seconds'] ?? 0}',
      );
      final duration = durationFromContent.isNotEmpty
          ? durationFromContent
          : durationSeconds == null
          ? ''
          : durationSeconds >= 60
          ? '${durationSeconds ~/ 60}m ${durationSeconds % 60}s'
          : '${durationSeconds}s';
      return duration.isEmpty ? '$kind Call' : '$kind Call · $duration';
    case 'missed':
      return 'Missed $kind Call';
    case 'cancelled':
      return '$kind Call cancelled';
    default:
      return '${message['content'] ?? 'Call'}';
  }
}

class _ChatMediaAttachment extends StatelessWidget {
  const _ChatMediaAttachment({
    required this.url,
    required this.mediaType,
    required this.fileName,
    required this.fileSize,
    required this.isMine,
  });

  final String url;
  final String mediaType;
  final String fileName;
  final int? fileSize;
  final bool isMine;

  @override
  Widget build(BuildContext context) {
    if (mediaType.startsWith('image/')) {
      return InkWell(
        onTap: () => unawaited(_showChatImagePreview(context, url)),
        borderRadius: BorderRadius.circular(12),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Image.network(
            url,
            width: 250,
            height: 210,
            fit: BoxFit.cover,
            filterQuality: FilterQuality.high,
            errorBuilder: (context, error, stackTrace) => const SizedBox(
              width: 250,
              height: 150,
              child: Center(child: Icon(Icons.broken_image_outlined)),
            ),
          ),
        ),
      );
    }
    if (mediaType.startsWith('audio/')) {
      return _VoiceNotePlayer(url: url, isMine: isMine);
    }
    if (mediaType.startsWith('video/')) {
      return SizedBox(
        width: 250,
        child: InteractiveVideoPlayer(url: url, height: 190),
      );
    }
    return InkWell(
      onTap: () => unawaited(_openChatMedia(context, url)),
      borderRadius: BorderRadius.circular(10),
      child: Container(
        width: 250,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surface.withValues(alpha: .18),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: [
            const Icon(Icons.insert_drive_file_outlined),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(fileName, maxLines: 2, overflow: TextOverflow.ellipsis),
                  if (fileSize != null)
                    Text(
                      _formatAttachmentSize(fileSize!),
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                ],
              ),
            ),
            const Icon(Icons.download_outlined),
          ],
        ),
      ),
    );
  }
}

Future<void> _showChatImagePreview(BuildContext context, String url) {
  return showDialog<void>(
    context: context,
    builder: (context) => Dialog.fullscreen(
      backgroundColor: Colors.black,
      child: Stack(
        children: [
          Positioned.fill(
            child: InteractiveViewer(
              minScale: 1,
              maxScale: 5,
              child: Center(
                child: Image.network(
                  url,
                  fit: BoxFit.contain,
                  filterQuality: FilterQuality.high,
                  errorBuilder: (context, error, stackTrace) => const Icon(
                    Icons.broken_image_outlined,
                    color: Colors.white,
                    size: 56,
                  ),
                ),
              ),
            ),
          ),
          SafeArea(
            child: Align(
              alignment: Alignment.topRight,
              child: IconButton(
                tooltip: 'Close preview',
                onPressed: () => Navigator.pop(context),
                color: Colors.white,
                icon: const Icon(Icons.close),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

String _formatAttachmentSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

Future<void> _openChatMedia(BuildContext context, String url) async {
  try {
    final opened = await launchUrl(
      Uri.parse(url),
      mode: LaunchMode.externalApplication,
    );
    if (!opened && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not open this attachment.')),
      );
    }
  } on Object catch (error) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Could not open this attachment: ${_safeMessengerError(error)}',
          ),
        ),
      );
    }
  }
}

class _MessageTimestamp extends StatelessWidget {
  const _MessageTimestamp({required this.message, required this.isMine});

  final Map<String, dynamic> message;
  final bool isMine;

  @override
  Widget build(BuildContext context) {
    final createdAt = _parseUtcTimestamp(message['created_at']);
    final time = createdAt == null ? '' : _messageTimeAgo(createdAt);
    final read = message['read_at'] != null;
    final delivered = message['delivered_at'] != null;
    final receipt = read
        ? ('✓✓', const Color(0xFF1877F2), 'Read')
        : delivered
        ? ('✓✓', Colors.grey, 'Delivered')
        : ('✓', isMine ? Colors.white70 : Colors.grey, 'Sent');
    final colorScheme = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          time,
          style: TextStyle(
            fontSize: 10,
            color: isMine ? Colors.white70 : colorScheme.onSurfaceVariant,
          ),
        ),
        if (isMine) ...[
          const SizedBox(width: 4),
          Tooltip(
            message: receipt.$3,
            child: Text(
              receipt.$1,
              style: TextStyle(
                color: receipt.$2,
                fontSize: 12,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ],
    );
  }
}

DateTime? _parseUtcTimestamp(dynamic value) {
  final timestamp = '$value'.trim();
  if (timestamp.isEmpty || timestamp == 'null') return null;
  final hasTimezone = RegExp(
    r'(Z|[+-]\d{2}:\d{2})$',
    caseSensitive: false,
  ).hasMatch(timestamp);
  return DateTime.tryParse(hasTimezone ? timestamp : '${timestamp}Z')?.toUtc();
}

String _messageTimeAgo(DateTime createdAt) {
  final elapsed = DateTime.now().toUtc().difference(createdAt);
  if (elapsed.inSeconds < 60) return 'Just now';
  if (elapsed.inMinutes < 60) return '${elapsed.inMinutes}m';
  if (elapsed.inHours < 24) return '${elapsed.inHours}h';
  if (elapsed.inDays < 7) return '${elapsed.inDays}d';
  final local = createdAt.toLocal();
  return '${local.day}/${local.month}/${local.year}';
}

class _StickerMessageCard extends StatelessWidget {
  const _StickerMessageCard({required this.choice, required this.isMine});

  final DengLinkEmojiChoice choice;
  final bool isMine;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: '${choice.label} sticker',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(choice.symbol, style: const TextStyle(fontSize: 48)),
          Text(
            choice.label,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: isMine ? Colors.white : null,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}

class _VoiceWaveformPreview extends StatelessWidget {
  const _VoiceWaveformPreview({required this.pcmBytes});

  final Uint8List pcmBytes;

  @override
  Widget build(BuildContext context) {
    final waveform = _waveformSamples(pcmBytes);
    final seconds = (pcmBytes.lengthInBytes / (44100 * 2)).round();
    final duration = Duration(seconds: seconds);
    final timeLabel =
        '${duration.inMinutes.toString().padLeft(2, '0')}:'
        '${(duration.inSeconds % 60).toString().padLeft(2, '0')}';
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          height: 58,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              for (final level in waveform)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 1.5),
                  child: Container(
                    width: 3,
                    height: 8 + level * 44,
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.primary,
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 4),
        Text(timeLabel, style: Theme.of(context).textTheme.labelMedium),
      ],
    );
  }
}

List<double> _waveformSamples(Uint8List pcmBytes) {
  const barCount = 44;
  final sampleCount = pcmBytes.lengthInBytes ~/ 2;
  if (sampleCount == 0) return List<double>.filled(barCount, 0.12);
  final data = ByteData.sublistView(pcmBytes);
  return List<double>.generate(barCount, (bar) {
    final start = bar * sampleCount ~/ barCount;
    final end = (bar + 1) * sampleCount ~/ barCount;
    var peak = 0;
    for (var index = start; index < end; index++) {
      final sample = data.getInt16(index * 2, Endian.little).abs();
      if (sample > peak) peak = sample;
    }
    return (peak / 32768).clamp(0.12, 1.0).toDouble();
  });
}

class _VoiceNotePlayer extends StatefulWidget {
  const _VoiceNotePlayer({
    required this.url,
    required this.isMine,
    this.durationSeconds,
  });

  final String url;
  final bool isMine;
  final int? durationSeconds;

  @override
  State<_VoiceNotePlayer> createState() => _VoiceNotePlayerState();
}

class _VoiceNotePlayerState extends State<_VoiceNotePlayer> {
  final AudioPlayer _player = AudioPlayer();
  StreamSubscription<PlayerState>? _playerStateSubscription;
  bool _loading = false;
  bool _wasPlaying = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _playerStateSubscription = _player.playerStateStream.listen((state) {
      if (state.playing) clearBrowserMediaSession();
      if (state.processingState == ProcessingState.completed ||
          (_wasPlaying && !state.playing)) {
        clearBrowserMediaSession();
      }
      _wasPlaying = state.playing;
    });
  }

  @override
  void dispose() {
    unawaited(_playerStateSubscription?.cancel());
    clearBrowserMediaSession();
    _player.dispose();
    super.dispose();
  }

  Future<void> _togglePlayback() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      if (_player.playing) {
        await _player.pause();
        clearBrowserMediaSession();
      } else {
        if (_player.audioSource == null) {
          final source = kIsWeb
              ? AudioSource.uri(Uri.parse(widget.url))
              // just_audio's disk cache remains experimental but allows notes
              // already played online to remain available offline.
              // ignore: experimental_member_use
              : LockCachingAudioSource(Uri.parse(widget.url));
          await _player
              .setAudioSource(source)
              .timeout(const Duration(seconds: 20));
        }
        if (_player.processingState == ProcessingState.completed) {
          await _player.seek(Duration.zero);
        }
        unawaited(_playAudio());
      }
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _playAudio() async {
    try {
      await _player.play();
    } on Object catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          visualDensity: VisualDensity.compact,
          onPressed: _loading ? null : _togglePlayback,
          style: IconButton.styleFrom(
            overlayColor: Colors.transparent,
            splashFactory: NoSplash.splashFactory,
          ),
          icon: _loading
              ? const SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Icon(_player.playing ? Icons.pause : Icons.play_arrow),
          color: widget.isMine ? Colors.white : null,
        ),
        Text(
          _error == null
              ? _voiceDurationLabel(widget.durationSeconds)
              : 'Could not play audio',
          style: TextStyle(color: widget.isMine ? Colors.white : null),
        ),
      ],
    );
  }
}

String _voiceDurationLabel(int? seconds) {
  if (seconds == null || seconds < 0) return 'Voice note';
  final duration = Duration(seconds: seconds);
  final hours = duration.inHours;
  final minutes = duration.inMinutes.remainder(60);
  final remainingSeconds = duration.inSeconds.remainder(60);
  final time = hours > 0
      ? '${hours.toString().padLeft(2, '0')}:'
            '${minutes.toString().padLeft(2, '0')}:'
            '${remainingSeconds.toString().padLeft(2, '0')}'
      : '${duration.inMinutes.toString().padLeft(2, '0')}:'
            '${remainingSeconds.toString().padLeft(2, '0')}';
  return 'Voice note · $time';
}

class _OnlineAvatar extends StatelessWidget {
  const _OnlineAvatar({required this.user, required this.baseUrl, this.radius});

  final Map<String, dynamic> user;
  final String baseUrl;
  final double? radius;

  @override
  Widget build(BuildContext context) {
    final name = '${user['full_name'] ?? 'D'}';
    return Stack(
      children: [
        DengLinkAvatar(
          imageUrl: user['profile_photo'] == null
              ? null
              : _mediaUrl(baseUrl, '${user['profile_photo']}'),
          fallbackText: name,
          radius: radius ?? 20,
        ),
        if (user['is_online'] == true)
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

class _SimpleError extends StatelessWidget {
  const _SimpleError({required this.message, required this.onRetry});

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

String _mediaUrl(String baseUrl, String mediaPath) {
  final uri = Uri.parse(mediaPath);
  return uri.hasScheme
      ? mediaPath
      : Uri.parse(baseUrl).resolve(mediaPath).toString();
}
