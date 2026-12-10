import 'dart:async';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';
import 'package:record/record.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/api_service.dart';
import '../widgets/emoji_sticker_picker.dart';
import '../widgets/interactive_video_player.dart';
import '../widgets/input_language_picker.dart';
import '../widgets/responsive_app_frame.dart';
import 'call_screen.dart';

enum _ChatAttachmentSource { media, document }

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
  bool _loading = true;
  bool _refreshing = false;
  bool _loadingActiveUsers = true;
  bool _hasLoadedConversations = false;
  String? _conversationError;
  String? _activeUsersError;

  @override
  void initState() {
    super.initState();
    _conversations = widget.api.cachedConversations
        .map((conversation) => Map<String, dynamic>.of(conversation))
        .toList();
    _loading = _conversations.isEmpty;
    _refreshing = true;
    _eventSubscription = widget.api.events.listen(_handleEvent);
    unawaited(_loadCachedConversations());
    unawaited(_loadConversations());
    unawaited(_loadActiveUsers());
  }

  @override
  void dispose() {
    _eventSubscription.cancel();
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
          };
        }
        if (activeIndex >= 0) {
          _activeUsers[activeIndex] = {
            ..._activeUsers[activeIndex],
            'is_online': event['is_online'] == true,
          };
        }
      });
      if (event['is_online'] == true && activeIndex < 0) {
        unawaited(_loadActiveUsers());
      }
    }
  }

  Future<void> _loadConversations() async {
    if (mounted) setState(() => _refreshing = true);
    List<Map<String, dynamic>> conversations = [];
    try {
      conversations = await widget.api.getConversations();
    } catch (error) {
      debugPrint('Conversation refresh failed; loading friend history: $error');
    }

    if (conversations.isEmpty) {
      try {
        final friends = await widget.api.getFriends();
        conversations = await _loadFriendConversationsWithHistory(friends);
      } catch (error) {
        debugPrint(
          'Could not load accepted-friend conversation history: $error',
        );
      }
    }

    if (!mounted) return;
    if (conversations.isEmpty && _conversations.isNotEmpty) {
      conversations = _conversations;
    }
    setState(() {
      _conversations = conversations;
      _conversationError = null;
      _loading = false;
      _refreshing = false;
      _hasLoadedConversations = true;
    });
  }

  Future<List<Map<String, dynamic>>> _loadFriendConversationsWithHistory(
    List<Map<String, dynamic>> friends,
  ) async {
    final conversations = <Map<String, dynamic>>[];
    for (final friend in friends) {
      final friendId = int.tryParse('${friend['id']}');
      if (friendId == null) continue;
      try {
        final messages = await widget.api.getMessages(friendId);
        if (messages.isEmpty) continue;
        final latest = messages.last;
        final name = friend['full_name'] ?? 'Deng Link member';
        final avatar = friend['profile_photo'] ?? friend['avatar_url'];
        final preview =
            latest['content'] ??
            (latest['message_type'] == 'voice' ? 'Voice note' : 'Attachment');
        conversations.add({
          ...friend,
          'id': friendId,
          'peer_id': friendId,
          'user_id': friendId,
          'peer_name': name,
          'full_name': name,
          'peer_avatar': avatar,
          'avatar_url': avatar,
          'profile_photo': avatar,
          'last_message': preview,
          'last_message_preview': preview,
          'updated_at': latest['created_at'],
          'last_message_at': latest['created_at'],
          'unread_count': 0,
        });
      } catch (error) {
        debugPrint(
          'Could not load message history for accepted friend $friendId: $error',
        );
      }
    }
    return conversations;
  }

  Future<void> _loadCachedConversations() async {
    try {
      final conversations = await widget.api.getCachedConversations();
      if (!mounted || _hasLoadedConversations) return;
      setState(() {
        if (_conversations.isEmpty) _conversations = conversations;
        if (conversations.isNotEmpty) _loading = false;
      });
    } on Object catch (error) {
      debugPrint('Could not load cached conversations: $error');
    }
  }

  Future<void> _loadActiveUsers() async {
    if (mounted) {
      setState(() {
        _loadingActiveUsers = _activeUsers.isEmpty;
        _activeUsersError = null;
      });
    }
    List<Map<String, dynamic>> users = [];
    Object? activeUsersError;
    try {
      users = await widget.api.getActiveUsers();
    } catch (error) {
      activeUsersError = error;
      debugPrint(
        'Active-user refresh failed; showing accepted friends: $error',
      );
    }

    List<Map<String, dynamic>> friends = [];
    try {
      friends = await widget.api.getFriends();
    } catch (error) {
      debugPrint('Could not load accepted friends for Active Now: $error');
      activeUsersError ??= error;
    }

    final liveUsers = <String, Map<String, dynamic>>{
      for (final user in users)
        if (user['id'] != null) '${user['id']}': user,
    };
    final mergedUsers = <String, Map<String, dynamic>>{...liveUsers};
    for (final friend in friends) {
      final id = friend['id'];
      if (id == null) continue;
      final key = '$id';
      mergedUsers.putIfAbsent(
        key,
        () => {
          ...friend,
          'is_online': activeUsersError == null
              ? false
              : friend['is_online'] == true,
        },
      );
    }
    if (!mounted) return;
    setState(() {
      _activeUsers = mergedUsers.values.toList();
      _loadingActiveUsers = false;
      _activeUsersError = activeUsersError == null
          ? null
          : activeUsersError is ApiException
          ? activeUsersError.message
          : '$activeUsersError';
    });
  }

  Future<void> _openConversation(Map<String, dynamic> friend) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) => ChatScreen(
          api: widget.api,
          currentUserId: widget.profile['id'] as int,
          friend: friend,
          onOpenProfile: widget.onOpenProfile,
        ),
      ),
    );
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
              if (_refreshing)
                const LinearProgressIndicator(
                  minHeight: 2,
                  backgroundColor: Colors.transparent,
                ),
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
    if (_loading && !_hasLoadedConversations) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_filteredConversations.isEmpty) {
      if (_conversationError != null) {
        return _SimpleError(
          message: _conversationError!,
          onRetry: _loadConversations,
        );
      }
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Text(
            _conversations.isEmpty
                ? 'No messages yet.'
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
            '${friend['is_online'] == true ? 'Online' : 'Connection'}'
            ' · ${friend['last_message_preview'] ?? 'Start a conversation'}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _openConversation(friend),
        );
      },
    );
  }

  Widget _buildActiveNowList() {
    if (_loadingActiveUsers) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_filteredActiveUsers.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'No connections online right now',
                textAlign: TextAlign.center,
              ),
              if (_activeUsersError != null) ...[
                const SizedBox(height: 8),
                Text(
                  _activeUsersError!,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
                TextButton(
                  onPressed: _loadActiveUsers,
                  child: const Text('Retry'),
                ),
              ],
            ],
          ),
        ),
      );
    }
    return Column(
      children: [
        if (_activeUsersError != null)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(
              'Live status is unavailable. Showing accepted connections.',
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        Expanded(
          child: ListView.separated(
            itemCount: _filteredActiveUsers.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (context, index) {
              final friend = _filteredActiveUsers[index];
              final isOnline = friend['is_online'] == true;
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
                    Text(isOnline ? 'Online' : 'Offline'),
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
    return _activeUsers.where((friend) {
      return friend['is_online'] == true &&
          (query.isEmpty ||
              '${friend['full_name'] ?? ''}'.toLowerCase().contains(query));
    }).toList();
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
  final AudioRecorder _recorder = AudioRecorder();
  final List<Map<String, dynamic>> _messages = [];
  late final StreamSubscription<Map<String, dynamic>> _eventSubscription;
  StreamSubscription<Uint8List>? _recordingSubscription;
  BytesBuilder? _recordedBytes;
  bool _loading = true;
  bool _sending = false;
  bool _startingCall = false;
  bool _recording = false;
  bool _timerLoading = true;
  int? _timerSeconds;
  String? _timerError;
  Timer? _expiryTimer;
  String? _error;
  String? _loadError;
  String? _readError;

  int get _friendId => widget.friend['id'] as int;

  @override
  void initState() {
    super.initState();
    _messages.addAll(widget.api.cachedMessagesFor(_friendId));
    _loading = _messages.isEmpty;
    _eventSubscription = widget.api.events.listen(_handleEvent);
    unawaited(_loadMessages());
    unawaited(_loadConversationTimer());
  }

  @override
  void dispose() {
    _eventSubscription.cancel();
    _expiryTimer?.cancel();
    _recordingSubscription?.cancel();
    _recorder.dispose();
    _messageController.dispose();
    _messageFocusNode.dispose();
    super.dispose();
  }

  Future<void> _loadMessages() async {
    if (!mounted) return;
    setState(() {
      _loading = _messages.isEmpty;
      _loadError = null;
      _readError = null;
      _error = null;
    });
    try {
      final messages = await widget.api.getMessages(_friendId);
      if (!mounted) return;
      setState(() {
        _messages
          ..clear()
          ..addAll(messages);
        _loading = false;
        _loadError = null;
      });
      _scheduleExpiry();
      try {
        await widget.api.markMessagesRead(_friendId);
      } catch (error) {
        if (mounted) {
          setState(
            () => _readError = error is ApiException ? error.message : '$error',
          );
        }
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = error is ApiException ? error.message : '$error';
      });
    }
  }

  void _handleEvent(Map<String, dynamic> event) {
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
    try {
      await widget.api.markMessagesRead(_friendId);
      if (mounted) setState(() => _readError = null);
    } catch (error) {
      if (mounted) {
        setState(
          () => _readError = error is ApiException ? error.message : '$error',
        );
      }
    }
  }

  void _upsertMessage(Map<String, dynamic> message) {
    if (!mounted) return;
    setState(() {
      final index = _messages.indexWhere((item) => item['id'] == message['id']);
      if (index >= 0) {
        _messages[index] = {..._messages[index], ...message};
      } else {
        _messages.add(message);
      }
    });
    unawaited(widget.api.cacheMessagesFor(_friendId, _messages));
    _scheduleExpiry();
  }

  Future<void> _loadConversationTimer() async {
    try {
      final duration = await widget.api.getConversationTimer(_friendId);
      if (mounted) setState(() => _timerSeconds = duration);
    } catch (error) {
      if (mounted) {
        setState(
          () => _timerError = error is ApiException ? error.message : '$error',
        );
      }
    } finally {
      if (mounted) setState(() => _timerLoading = false);
    }
  }

  Future<void> _setConversationTimer(int seconds) async {
    setState(() {
      _timerLoading = true;
      _timerError = null;
    });
    try {
      final duration = await widget.api.updateConversationTimer(
        _friendId,
        seconds == 0 ? null : seconds,
      );
      if (mounted) setState(() => _timerSeconds = duration);
    } catch (error) {
      if (mounted) {
        setState(
          () => _timerError = error is ApiException ? error.message : '$error',
        );
      }
    } finally {
      if (mounted) setState(() => _timerLoading = false);
    }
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
    return _messages.where((message) {
      if (message['unsent_after_window'] == true) return true;
      final expiry = DateTime.tryParse('${message['expires_at']}');
      return expiry == null || expiry.isAfter(now);
    }).toList();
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
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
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

  Future<void> _sendText() async {
    final content = _messageController.text.trim();
    if (content.isEmpty || _sending) return;
    setState(() {
      _sending = true;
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
      if (mounted) setState(() => _sending = false);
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
              title: const Text('Photo or video'),
              onTap: () => Navigator.pop(context, _ChatAttachmentSource.media),
            ),
            ListTile(
              leading: const Icon(Icons.attach_file),
              title: const Text('Document or file'),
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
      _error = null;
    });
    try {
      final selection = await FilePicker.platform.pickFiles(
        type: source == _ChatAttachmentSource.media
            ? FileType.media
            : FileType.custom,
        allowedExtensions: source == _ChatAttachmentSource.document
            ? const [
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
              ]
            : null,
        allowMultiple: false,
        withData: true,
      );
      if (selection == null || selection.files.isEmpty) return;
      final file = selection.files.single;
      if (file.size > 50 * 1024 * 1024) {
        throw const ApiException('Attachments must be 50 MB or smaller.');
      }
      final bytes = file.bytes;
      if (bytes == null || bytes.isEmpty) {
        throw const ApiException('The selected file could not be read.');
      }
      final message = await widget.api.sendMediaMessage(
        _friendId,
        bytes: bytes,
        fileName: file.name,
        content: source == _ChatAttachmentSource.document ? file.name : null,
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
      if (mounted) setState(() => _startingCall = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final friendName = '${widget.friend['full_name'] ?? 'Deng Link member'}';
    final statusError =
        _error ??
        (_readError == null
            ? null
            : 'Could not update read status: $_readError') ??
        _loadError;
    return ResponsiveAppFrame(
      child: Scaffold(
        appBar: AppBar(
          title: Row(
            children: [
              InkWell(
                customBorder: const CircleBorder(),
                onTap: widget.onOpenProfile == null
                    ? null
                    : () => widget.onOpenProfile!(widget.friend),
                child: _OnlineAvatar(
                  user: widget.friend,
                  baseUrl: widget.api.baseUrl,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    InkWell(
                      onTap: widget.onOpenProfile == null
                          ? null
                          : () => widget.onOpenProfile!(widget.friend),
                      child: Text(
                        friendName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Text(
                      widget.friend['is_online'] == true
                          ? 'Online'
                          : 'Link Chat',
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                  ],
                ),
              ),
            ],
          ),
          actions: [
            PopupMenuButton<int>(
              tooltip: _timerError == null
                  ? 'Disappearing messages'
                  : 'Timer setting failed: $_timerError',
              enabled: !_timerLoading,
              initialValue: _timerSeconds ?? 0,
              onSelected: _setConversationTimer,
              icon: Icon(
                Icons.timer_outlined,
                color: _timerSeconds == null
                    ? null
                    : Theme.of(context).colorScheme.primary,
              ),
              itemBuilder: (context) => const [
                PopupMenuItem(value: 0, child: Text('Off')),
                PopupMenuItem(value: 30, child: Text('30 Seconds')),
                PopupMenuItem(value: 300, child: Text('5 Minutes')),
                PopupMenuItem(value: 3600, child: Text('1 Hour')),
                PopupMenuItem(value: 86400, child: Text('24 Hours')),
                PopupMenuItem(value: 604800, child: Text('7 Days')),
              ],
            ),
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
        ),
        body: Column(
          children: [
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _loadError != null && _messages.isEmpty
                  ? _SimpleError(message: _loadError!, onRetry: _loadMessages)
                  : _visibleMessages.isEmpty
                  ? const Center(child: Text('Say hello to start chatting.'))
                  : ListView.builder(
                      padding: const EdgeInsets.all(14),
                      itemCount: _visibleMessages.length,
                      itemBuilder: (context, index) {
                        final message = _visibleMessages[index];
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
                  statusError,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
                child: Row(
                  children: [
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
                    Expanded(
                      child: TextField(
                        controller: _messageController,
                        focusNode: _messageFocusNode,
                        textCapitalization: TextCapitalization.sentences,
                        textInputAction: TextInputAction.send,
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
  });

  final String url;
  final String mediaType;
  final String fileName;

  @override
  Widget build(BuildContext context) {
    if (mediaType.startsWith('image/')) {
      return InkWell(
        onTap: () => unawaited(_openChatMedia(context, url)),
        borderRadius: BorderRadius.circular(12),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Image.network(
            url,
            width: 250,
            height: 210,
            fit: BoxFit.cover,
            errorBuilder: (context, error, stackTrace) => const SizedBox(
              width: 250,
              height: 150,
              child: Center(child: Icon(Icons.broken_image_outlined)),
            ),
          ),
        ),
      );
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
              child: Text(
                fileName,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const Icon(Icons.download_outlined),
          ],
        ),
      ),
    );
  }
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
        SnackBar(content: Text('Could not open this attachment: $error')),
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
  return '${local.month}/${local.day}/${local.year}';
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
  const _VoiceNotePlayer({required this.url, required this.isMine});

  final String url;
  final bool isMine;

  @override
  State<_VoiceNotePlayer> createState() => _VoiceNotePlayerState();
}

class _VoiceNotePlayerState extends State<_VoiceNotePlayer> {
  final AudioPlayer _player = AudioPlayer();
  bool _loading = false;
  String? _error;

  @override
  void dispose() {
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
      } else {
        if (_player.audioSource == null) await _player.setUrl(widget.url);
        if (_player.processingState == ProcessingState.completed) {
          await _player.seek(Duration.zero);
        }
        await _player.play();
      }
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _loading = false);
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
          icon: _loading
              ? const SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Icon(_player.playing ? Icons.pause : Icons.play_arrow),
          color: widget.isMine ? Colors.white : null,
        ),
        Text(
          _error == null ? 'Voice note' : 'Could not play audio',
          style: TextStyle(color: widget.isMine ? Colors.white : null),
        ),
      ],
    );
  }
}

class _OnlineAvatar extends StatelessWidget {
  const _OnlineAvatar({required this.user, required this.baseUrl});

  final Map<String, dynamic> user;
  final String baseUrl;

  @override
  Widget build(BuildContext context) {
    final name = '${user['full_name'] ?? 'D'}';
    return Stack(
      children: [
        CircleAvatar(
          foregroundImage: user['profile_photo'] == null
              ? null
              : NetworkImage(_mediaUrl(baseUrl, '${user['profile_photo']}')),
          child: Text(name.isEmpty ? 'D' : name[0].toUpperCase()),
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
