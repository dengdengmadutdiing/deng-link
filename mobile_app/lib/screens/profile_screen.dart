import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../services/api_service.dart';
import '../utils/date_format.dart';
import '../widgets/birthday_change_request_dialog.dart';
import '../widgets/deng_link_avatar.dart';
import '../widgets/responsive_app_frame.dart';
import '../widgets/interactive_video_player.dart';

void _ignoreProfileUpdate(Map<String, dynamic> _) {}

Future<void> _ignoreProfileAction() async {}

Future<void> _ignorePostAction(Map<String, dynamic> _) async {}

Future<bool> _keepPost(Map<String, dynamic> _) async => false;

class ProfileScreen extends StatefulWidget {
  const ProfileScreen({
    required this.api,
    required this.profile,
    this.onProfileUpdated = _ignoreProfileUpdate,
    this.onAddStory = _ignoreProfileAction,
    this.onCreatePost = _ignoreProfileAction,
    this.onOpenCreatorStudio = _ignoreProfileAction,
    this.onEditPost = _ignorePostAction,
    this.onErasePost = _keepPost,
    this.onMessageFriend,
    this.onOpenProfile,
    this.isOwnProfile = true,
    super.key,
  });

  final ApiService api;
  final Map<String, dynamic> profile;
  final ValueChanged<Map<String, dynamic>> onProfileUpdated;
  final Future<void> Function() onAddStory;
  final Future<void> Function() onCreatePost;
  final Future<void> Function() onOpenCreatorStudio;
  final Future<void> Function(Map<String, dynamic>) onEditPost;
  final Future<bool> Function(Map<String, dynamic>) onErasePost;
  final Future<void> Function(Map<String, dynamic>)? onMessageFriend;
  final ValueChanged<Map<String, dynamic>>? onOpenProfile;
  final bool isOwnProfile;

  @override
  State<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends State<ProfileScreen> {
  List<Map<String, dynamic>> _posts = [];
  List<Map<String, dynamic>> _friends = [];
  bool _loading = true;
  String? _error;
  bool _uploadingPhoto = false;
  bool _friendRequestSent = false;
  String _friendshipStatus = 'none';
  String _selectedChronicleTab = 'All';
  Map<String, dynamic> _settings = {};

  @override
  void initState() {
    super.initState();
    final userId = int.tryParse('${widget.profile['id']}');
    if (userId != null) {
      _posts = widget.api.cachedPostsFor(authorId: userId);
      _loading = _posts.isEmpty;
    }
    if (widget.isOwnProfile) _friends = widget.api.cachedFriends;
    _friendshipStatus =
        widget.profile['friendship_status']?.toString() ?? 'none';
    _friendRequestSent = _friendshipStatus == 'request_sent';
    unawaited(_loadProfileContent());
  }

  Future<void> _loadProfileContent() async {
    try {
      final posts = await widget.api.getUserPosts(
        int.parse('${widget.profile['id']}'),
      );
      var friends = <Map<String, dynamic>>[];
      var settings = <String, dynamic>{};
      if (widget.isOwnProfile) {
        try {
          friends = await widget.api.getFriends();
        } catch (error) {
          debugPrint('Could not load profile connections: $error');
        }
        try {
          settings = await widget.api.getUserSettings();
        } catch (error) {
          debugPrint('Could not load Chronicle preferences: $error');
        }
      }
      if (!mounted) return;
      setState(() {
        _posts = posts;
        _friends = friends;
        _settings = settings;
        _loading = false;
        _error = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _posts.isEmpty
            ? error is ApiException
                  ? error.message
                  : '$error'
            : null;
      });
    }
  }

  Future<bool> _savePostPreference(
    String key,
    int postId, {
    bool remove = false,
  }) async {
    final previous = _settings[key];
    final values = previous is List
        ? previous
              .map((value) => int.tryParse('$value'))
              .whereType<int>()
              .toSet()
        : <int>{};
    if (remove) {
      values.remove(postId);
    } else {
      values.add(postId);
    }
    try {
      final saved = await widget.api.updateUserSettings({
        key: values.toList()..sort(),
      });
      if (mounted) setState(() => _settings.addAll(saved));
      return true;
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
      return false;
    }
  }

  Future<void> _copyPostLink(Map<String, dynamic> post) async {
    final postId = int.tryParse('${post['id']}');
    final profileId = int.tryParse('${post['author_id']}');
    if (postId == null || profileId == null) {
      _showMessage('Could not create a post link.');
      return;
    }
    final link = Uri.parse(widget.api.baseUrl).replace(
      path: '/profiles/$profileId',
      queryParameters: {'post': '$postId'},
    );
    await Clipboard.setData(ClipboardData(text: link.toString()));
    _showMessage('Post link copied.');
  }

  Future<void> _spreadPost(Map<String, dynamic> post) async {
    final headline = post['headline']?.toString().trim() ?? '';
    final content = post['content']?.toString().trim() ?? '';
    final author = post['author_name']?.toString() ?? 'Deng Link member';
    final text = StringBuffer('$author shared on Deng Link:');
    if (headline.isNotEmpty) text.write('\n\n$headline');
    if (content.isNotEmpty) text.write('\n\n$content');
    text.write(
      '\n\n${widget.api.baseUrl}/profiles/${post['author_id']}?post=${post['id']}',
    );
    try {
      final result = await SharePlus.instance.share(
        ShareParams(title: 'Spread a Deng Link post', text: text.toString()),
      );
      final postId = int.tryParse('${post['id']}');
      if (result.status == ShareResultStatus.success && postId != null) {
        try {
          await widget.api.recordPostShare(postId);
        } catch (error) {
          if (mounted) {
            _showMessage(
              'Post shared, but spread metrics failed to update: $error',
            );
          }
        }
      }
    } catch (error) {
      if (mounted) _showMessage('Could not share this post: $error');
    }
  }

  Future<void> _replyAudience(Map<String, dynamic> post) async {
    final postId = int.tryParse('${post['id']}');
    if (postId == null) return;
    final current = _settings['reply_audience'];
    final selected = current is Map ? current['$postId']?.toString() : null;
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(title: Text('Reply Audience')),
            for (final option in const [
              ('everyone', 'Everyone'),
              ('connections', 'Connections'),
              ('only_me', 'Only Me'),
            ])
              ListTile(
                title: Text(option.$2),
                trailing: selected == option.$1
                    ? const Icon(Icons.check_rounded)
                    : null,
                onTap: () => Navigator.pop(context, option.$1),
              ),
          ],
        ),
      ),
    );
    if (choice == null) return;
    final audiences = current is Map
        ? Map<String, dynamic>.from(current)
        : <String, dynamic>{};
    audiences['$postId'] = choice;
    try {
      final saved = await widget.api.updateUserSettings({
        'reply_audience': audiences,
      });
      if (mounted) {
        setState(() => _settings.addAll(saved));
        _showMessage('Reply audience updated.');
      }
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    }
  }

  Future<void> _showChronicleActions(Map<String, dynamic> post) async {
    final postId = int.tryParse('${post['id']}');
    final saved = post['saved_by_me'] == true;
    final muted =
        postId != null &&
        (_settings['muted_post_alerts'] as List? ?? const []).contains(postId);
    final options = widget.isOwnProfile
        ? [
            ('revise', 'Edit Post', Icons.edit_outlined),
            (
              'pin',
              post['is_pinned'] == true
                  ? 'Unpin from Profile'
                  : 'Pin to Profile',
              Icons.push_pin_outlined,
            ),
            (
              'vault',
              saved ? 'Unsave Post' : 'Save Post',
              Icons.bookmark_border,
            ),
            ('copy', 'Copy Link', Icons.link_outlined),
            (
              'mute',
              muted ? 'Turn On Notifications' : 'Turn Off Notifications',
              Icons.notifications_off_outlined,
            ),
            ('erase', 'Erase Post', Icons.delete_forever_rounded),
            ('spread', 'Spread Post', Icons.share_outlined),
            ('reply', 'Reply Audience', Icons.forum_outlined),
            ('tag', 'Tag Connections', Icons.person_add_alt_1),
            ('audience', 'Edit Audience', Icons.visibility_outlined),
            ('boost', 'Boost / Sponsor Post', Icons.campaign_outlined),
            ('archive', 'Store in Archive', Icons.archive_outlined),
          ]
        : [
            (
              'vault',
              saved ? 'Unsave Post' : 'Save Post',
              Icons.bookmark_border,
            ),
            ('copy', 'Copy Link', Icons.link_outlined),
            ('hide', 'Hide Post', Icons.visibility_off_outlined),
            ('report', 'Report Post', Icons.flag_outlined),
          ];
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(title: Text('Post actions')),
            for (final option in options)
              ListTile(
                leading: Icon(
                  option.$3,
                  color: option.$1 == 'erase' ? const Color(0xFFD32F2F) : null,
                ),
                title: Text(
                  option.$2,
                  style: option.$1 == 'erase'
                      ? const TextStyle(color: Color(0xFFD32F2F))
                      : null,
                ),
                onTap: () => Navigator.pop(context, option.$1),
              ),
          ],
        ),
      ),
    );
    if (!mounted || action == null || postId == null) return;
    switch (action) {
      case 'mute':
        final shouldUnmute = muted;
        if (await _savePostPreference(
          'muted_post_alerts',
          postId,
          remove: shouldUnmute,
        )) {
          _showMessage(
            shouldUnmute
                ? 'Post notifications turned on.'
                : 'Post notifications turned off.',
          );
        }
      case 'vault':
        try {
          final response = await widget.api.toggleSavedPost(postId);
          if (mounted) {
            setState(() {
              final index = _posts.indexWhere((item) => item['id'] == postId);
              if (index >= 0) {
                _posts[index] = {
                  ..._posts[index],
                  'saved_by_me': response['saved'] == true,
                };
              }
            });
            _showMessage(
              response['saved'] == true ? 'Post saved.' : 'Post unsaved.',
            );
          }
        } catch (error) {
          _showMessage(error is ApiException ? error.message : '$error');
        }
      case 'spread':
        await _spreadPost(post);
      case 'reply':
        await _replyAudience(post);
      case 'tag':
      case 'revise':
        await _editChroniclePost(post);
      case 'pin':
        await _togglePinned(post);
      case 'audience':
        await _changePostAudience(post);
      case 'boost':
        _showMessage('Sponsorship is not available yet. Contact Help Desk.');
      case 'archive':
        if (await _savePostPreference('archived_post_ids', postId)) {
          _showMessage('Post stored in your Archive.');
        }
      case 'erase':
        if (await widget.onErasePost(post) && mounted) {
          setState(() {
            _posts.removeWhere((item) => item['id'] == post['id']);
          });
        }
      case 'copy':
        await _copyPostLink(post);
      case 'hide':
        if (await _savePostPreference('hidden_post_ids', postId) && mounted) {
          setState(
            () => _posts.removeWhere((item) => item['id'] == post['id']),
          );
          _showMessage('Post hidden from your feed.');
        }
      case 'report':
        await _reportChroniclePost(post);
    }
  }

  Future<void> _reportChroniclePost(Map<String, dynamic> post) async {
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
    if (reason == null) return;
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

  Future<void> _editProfile() async {
    final updated = await showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) =>
          _EditProfileSheet(api: widget.api, profile: widget.profile),
    );
    if (updated == null || !mounted) return;
    widget.onProfileUpdated(updated);
    setState(() {});
  }

  Future<void> _addStory() async {
    await widget.onAddStory();
    if (mounted) await _loadProfileContent();
  }

  Future<void> _sendFriendRequest() async {
    try {
      await widget.api.sendFriendRequest(int.parse('${widget.profile['id']}'));
      if (!mounted) return;
      setState(() {
        _friendRequestSent = true;
        _friendshipStatus = 'request_sent';
      });
      _showMessage('Connect request sent.');
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    }
  }

  Future<void> _showFriendActions() async {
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
    final profileId = int.tryParse('${widget.profile['id']}');
    if (profileId == null) return;
    try {
      if (action == 'unfollow') {
        await widget.api.unfollowUser(profileId);
      } else if (action == 'unfriend') {
        await widget.api.removeFriend(profileId);
      } else if (action == 'block') {
        await widget.api.blockUser(profileId);
      }
      if (!mounted) return;
      if (action != 'unfollow') {
        setState(() => _friendshipStatus = 'none');
      }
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

  Future<void> _shareProfileLink() async {
    final profileId = widget.profile['id'];
    if (profileId == null) {
      _showMessage('Could not create a profile link.');
      return;
    }
    final link = Uri.parse(widget.api.baseUrl)
        .replace(path: '/profiles/$profileId')
        .toString();
    try {
      await SharePlus.instance.share(
        ShareParams(
          title:
              '${widget.profile['full_name'] ?? 'Deng Link member'} on Deng Link',
          text: 'Connect with me on Deng Link: $link',
        ),
      );
    } catch (error) {
      if (mounted) _showMessage('Could not share profile link: $error');
    }
  }

  String _audienceForPost(Map<String, dynamic> post) {
    final audience = post['audience']?.toString();
    if (const {'public', 'connections', 'only_me'}.contains(audience)) {
      return audience!;
    }
    return widget.profile['post_visibility'] == 'friends'
        ? 'connections'
        : 'public';
  }

  Future<void> _togglePinned(Map<String, dynamic> post) async {
    final postId = int.tryParse('${post['id']}');
    if (postId == null) {
      _showMessage('Could not update this post.');
      return;
    }
    final pinned = post['is_pinned'] != true;
    try {
      final updated = await widget.api.setPostPinned(postId, pinned);
      if (!mounted) return;
      setState(() {
        final index = _posts.indexWhere((item) => item['id'] == postId);
        if (index >= 0) _posts[index] = {..._posts[index], ...updated};
        _posts.sort((first, second) {
          final pinOrder = (second['is_pinned'] == true ? 1 : 0).compareTo(
            first['is_pinned'] == true ? 1 : 0,
          );
          if (pinOrder != 0) return pinOrder;
          return '${second['created_at']}'.compareTo('${first['created_at']}');
        });
      });
      _showMessage(pinned ? 'Pinned to the top of My Chronicle.' : 'Unpinned.');
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    }
  }

  Future<void> _changePostAudience(Map<String, dynamic> post) async {
    const options = [
      ('public', 'Public', Icons.public_outlined),
      ('connections', 'Connections', Icons.people_outline),
      ('only_me', 'Only Me', Icons.lock_outline),
    ];
    final current = _audienceForPost(post);
    final selection = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(title: Text('Change Audience')),
            for (final option in options)
              ListTile(
                leading: Icon(option.$3),
                title: Text(option.$2),
                trailing: current == option.$1
                    ? const Icon(Icons.check_rounded)
                    : null,
                onTap: () => Navigator.pop(context, option.$1),
              ),
          ],
        ),
      ),
    );
    if (selection == null || selection == current) return;
    final postId = int.tryParse('${post['id']}');
    if (postId == null) {
      _showMessage('Could not update this post audience.');
      return;
    }
    try {
      final updated = await widget.api.setPostAudience(postId, selection);
      if (!mounted) return;
      setState(() {
        final index = _posts.indexWhere((item) => item['id'] == postId);
        if (index >= 0) _posts[index] = {..._posts[index], ...updated};
      });
      _showMessage(
        'Post audience updated to ${selection.replaceAll('_', ' ')}.',
      );
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    }
  }

  Future<void> _editChroniclePost(Map<String, dynamic> post) async {
    await widget.onEditPost(post);
    if (mounted) await _loadProfileContent();
  }

  Future<void> _uploadPhoto({required bool cover}) async {
    if (_uploadingPhoto) return;
    setState(() => _uploadingPhoto = true);
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.image,
        withData: true,
      );
      if (result == null || result.files.isEmpty) return;
      final file = result.files.single;
      final bytes = file.bytes;
      if (bytes == null) {
        throw const ApiException('Could not read the selected photo.');
      }
      final confirmed = await _confirmPhotoPreview(bytes, cover: cover);
      if (confirmed != true) return;
      final updated = cover
          ? await widget.api.uploadPhotos(
              coverPhoto: bytes,
              coverPhotoName: file.name,
            )
          : await widget.api.uploadAvatar(
              profilePhoto: bytes,
              profilePhotoName: file.name,
            );
      if (!mounted) return;
      widget.onProfileUpdated(updated);
      setState(() {});
      _showMessage(
        '${cover ? 'Cover' : 'Profile'} photo uploaded successfully.',
      );
    } on PlatformException {
      if (mounted) {
        _showMessage('Allow Deng Link to access your photos, then try again.');
      }
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    } finally {
      if (mounted) setState(() => _uploadingPhoto = false);
    }
  }

  Future<bool?> _confirmPhotoPreview(Uint8List bytes, {required bool cover}) {
    return showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Preview ${cover ? 'cover' : 'profile'} photo'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              cover
                  ? 'Preview the wide cover crop. Drag or zoom to inspect the fit.'
                  : 'Preview the circular profile crop. Drag or zoom to inspect the fit.',
            ),
            const SizedBox(height: 12),
            AspectRatio(
              aspectRatio: cover ? 16 / 9 : 1,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(cover ? 12 : 200),
                child: InteractiveViewer(
                  minScale: 1,
                  maxScale: 4,
                  child: Image.memory(bytes, fit: BoxFit.cover),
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
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Use Photo'),
          ),
        ],
      ),
    );
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  String _mediaUrl(String path) {
    return widget.api.resolveUrl(path);
  }

  @override
  Widget build(BuildContext context) {
    final name = '${widget.profile['full_name'] ?? 'Deng Link member'}';
    final birthday = formatDateDmyValue(widget.profile['dob']);
    final coverPhoto = widget.profile['cover_photo']?.toString();
    final profilePhoto = widget.profile['profile_photo']?.toString();
    final friends = _friends.take(9).toList();
    final bin = (_settings['binned_post_ids'] as List? ?? [])
        .map((value) => int.tryParse('$value'))
        .whereType<int>()
        .toSet();
    final archived = (_settings['archived_post_ids'] as List? ?? [])
        .map((value) => int.tryParse('$value'))
        .whereType<int>()
        .toSet();
    final chroniclePosts = _posts.where((post) {
      final postId = int.tryParse('${post['id']}');
      if (bin.contains(postId) || archived.contains(postId)) return false;
      return switch (_selectedChronicleTab) {
        'Clips' => post['post_type'] == 'reel',
        'Photos' => post['media_type'] == 'image',
        'Events' => post['post_type'] == 'event',
        _ => true,
      };
    }).toList();
    return ResponsiveAppFrame(
      child: Scaffold(
        appBar: AppBar(
          title: Text(widget.isOwnProfile ? 'My Chronicle' : 'Chronicle'),
        ),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: ListView(
              padding: const EdgeInsets.only(bottom: 28),
              children: [
                SizedBox(
                  height: 284,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        height: 236,
                        child: coverPhoto == null
                            ? const DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: LinearGradient(
                                    colors: [
                                      Color(0xFF0D47A1),
                                      Color(0xFF547EB3),
                                    ],
                                  ),
                                ),
                              )
                            : Image.network(
                                _mediaUrl(coverPhoto),
                                fit: BoxFit.cover,
                                filterQuality: FilterQuality.high,
                                errorBuilder: (_, _, _) =>
                                    const ColoredBox(color: Color(0xFF0D47A1)),
                              ),
                      ),
                      if (widget.isOwnProfile)
                        Positioned(
                          right: 14,
                          bottom: 62,
                          child: IconButton.filledTonal(
                            tooltip: 'Change cover photo',
                            onPressed: _uploadingPhoto
                                ? null
                                : () => _uploadPhoto(cover: true),
                            icon: const Icon(Icons.camera_alt_outlined),
                          ),
                        ),
                      Positioned(
                        left: 20,
                        bottom: 0,
                        child: Stack(
                          children: [
                            CircleAvatar(
                              radius: 64,
                              backgroundColor: Theme.of(context)
                                  .colorScheme
                                  .surface,
                              child: CircleAvatar(
                                radius: 58,
                                backgroundColor: Theme.of(context)
                                    .colorScheme
                                    .primaryContainer,
                                child: profilePhoto == null
                                    ? Text(
                                        name.isEmpty
                                            ? 'D'
                                            : name[0].toUpperCase(),
                                        style: const TextStyle(fontSize: 40),
                                      )
                                    : ClipOval(
                                        child: Image.network(
                                          _mediaUrl(profilePhoto),
                                          width: 116,
                                          height: 116,
                                          fit: BoxFit.cover,
                                          filterQuality: FilterQuality.high,
                                          errorBuilder: (_, _, _) => Center(
                                            child: Text(
                                              name.isEmpty
                                                  ? 'D'
                                                  : name[0].toUpperCase(),
                                              style: const TextStyle(
                                                fontSize: 40,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                              ),
                            ),
                            if (widget.isOwnProfile)
                              Positioned(
                                right: 4,
                                bottom: 6,
                                child: IconButton.filledTonal(
                                  tooltip: 'Change profile photo',
                                  onPressed: _uploadingPhoto
                                      ? null
                                      : () => _uploadPhoto(cover: false),
                                  icon: const Icon(Icons.camera_alt_outlined),
                                ),
                              ),
                          ],
                        ),
                      ),
                      if (_uploadingPhoto)
                        const Positioned(
                          left: 0,
                          right: 0,
                          top: 0,
                          child: LinearProgressIndicator(),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 18),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Card(
                        margin: EdgeInsets.zero,
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Flexible(
                                    child: Text(
                                      name,
                                      style: Theme.of(context)
                                          .textTheme
                                          .headlineSmall
                                          ?.copyWith(
                                            fontWeight: FontWeight.w800,
                                          ),
                                    ),
                                  ),
                                  if (widget.profile['is_verified'] ==
                                      true) ...[
                                    const SizedBox(width: 6),
                                    const Icon(
                                      Icons.verified,
                                      color: Color(0xFF1877F2),
                                      size: 22,
                                    ),
                                  ],
                                ],
                              ),
                              if ((widget.profile['bio'] as String?)
                                      ?.isNotEmpty ==
                                  true)
                                Padding(
                                  padding: const EdgeInsets.only(top: 6),
                                  child: Text(widget.profile['bio'] as String),
                                ),
                              const SizedBox(height: 14),
                              if (widget.isOwnProfile) ...[
                                Row(
                                  children: [
                                    Expanded(
                                      child: FilledButton.icon(
                                        onPressed: _addStory,
                                        icon: const Icon(
                                          Icons.add_circle_outline,
                                        ),
                                        label: const Text(
                                          'Share a Daily Moment',
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: OutlinedButton.icon(
                                        onPressed: _editProfile,
                                        icon: const Icon(Icons.edit_outlined),
                                        label: const Text('Edit Profile'),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 10),
                                Row(
                                  children: [
                                    Expanded(
                                      child: OutlinedButton.icon(
                                        onPressed: widget.onOpenCreatorStudio,
                                        icon: const Icon(
                                          Icons.insights_outlined,
                                        ),
                                        label: const Text('Creator Studio'),
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: FilledButton.icon(
                                        onPressed: widget.onCreatePost,
                                        icon: const Icon(Icons.add),
                                        label: const Text('+ Create'),
                                      ),
                                    ),
                                  ],
                                ),
                              ] else
                                Row(
                                  children: [
                                    Expanded(
                                      child: _friendshipStatus == 'friends'
                                          ? OutlinedButton.icon(
                                              onPressed: _showFriendActions,
                                              icon: const Icon(
                                                Icons.people_alt_outlined,
                                              ),
                                              label: const Text(
                                                'Friends ✓',
                                                maxLines: 1,
                                                softWrap: false,
                                              ),
                                            )
                                          : FilledButton.icon(
                                              onPressed:
                                                  _friendshipStatus ==
                                                          'request_sent' ||
                                                      _friendshipStatus ==
                                                          'request_received'
                                                  ? null
                                                  : _sendFriendRequest,
                                              icon: const Icon(
                                                Icons.person_add_alt_1,
                                              ),
                                              label: Text(
                                                _friendshipStatus ==
                                                            'request_sent' ||
                                                        _friendRequestSent
                                                    ? 'Request Sent'
                                                    : _friendshipStatus ==
                                                          'request_received'
                                                    ? 'Request Received'
                                                    : 'Add Friend',
                                                maxLines: 1,
                                                softWrap: false,
                                              ),
                                            ),
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: OutlinedButton.icon(
                                        onPressed:
                                            widget.onMessageFriend == null
                                            ? null
                                            : () => widget.onMessageFriend!(
                                                widget.profile,
                                              ),
                                        icon: const Icon(Icons.forum_outlined),
                                        label: const Text(
                                          'Message',
                                          maxLines: 1,
                                          softWrap: false,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 18),
                      _ProfileSectionCard(
                        title: 'Details',
                        icon: Icons.info_outline,
                        child: Column(
                          children: [
                            _AboutLine(
                              icon: Icons.home_outlined,
                              label: widget.profile['residence'] == null
                                  ? null
                                  : 'Lives in ${widget.profile['residence']}',
                              emptyLabel: widget.isOwnProfile
                                  ? 'Add your residence'
                                  : 'Not shared',
                            ),
                            _AboutLine(
                              icon: Icons.school_outlined,
                              label: widget.profile['education'] == null
                                  ? null
                                  : 'Studied at ${widget.profile['education']}',
                              emptyLabel: widget.isOwnProfile
                                  ? 'Add your education'
                                  : 'Not shared',
                            ),
                            _AboutLine(
                              icon: Icons.work_outline,
                              label: widget.profile['workplace'] == null
                                  ? null
                                  : 'Works at ${widget.profile['workplace']}',
                              emptyLabel: widget.isOwnProfile
                                  ? 'Add your workplace'
                                  : 'Not shared',
                            ),
                            _AboutLine(
                              icon: Icons.cake_outlined,
                              label: birthday == null ? null : 'Born $birthday',
                              emptyLabel: widget.isOwnProfile
                                  ? 'Add your date of birth'
                                  : 'Not shared',
                            ),
                          ],
                        ),
                      ),
                      if (widget.isOwnProfile) ...[
                        const SizedBox(height: 14),
                        _ProfileSectionCard(
                          title: 'Connections',
                          icon: Icons.people_outline,
                          trailing: Text('${_friends.length}'),
                          child: _loading
                              ? const LinearProgressIndicator()
                              : _error != null
                              ? Text(_error!)
                              : _friends.isEmpty
                              ? const Text('Your friends will appear here.')
                              : GridView.builder(
                                  shrinkWrap: true,
                                  physics: const NeverScrollableScrollPhysics(),
                                  itemCount: friends.length,
                                  gridDelegate:
                                      const SliverGridDelegateWithFixedCrossAxisCount(
                                        crossAxisCount: 3,
                                        crossAxisSpacing: 10,
                                        mainAxisSpacing: 12,
                                        childAspectRatio: 0.82,
                                      ),
                                  itemBuilder: (context, index) {
                                    final friend = friends[index];
                                    final friendName =
                                        '${friend['full_name'] ?? 'Friend'}';
                                    final photo = friend['profile_photo']
                                        ?.toString();
                                    return Column(
                                      children: [
                                        Expanded(
                                          child: InkWell(
                                            onTap: widget.onOpenProfile == null
                                                ? null
                                                : () => widget.onOpenProfile!(
                                                    friend,
                                                  ),
                                            child: ClipRRect(
                                              borderRadius:
                                                  BorderRadius.circular(12),
                                              child: photo == null
                                                  ? Container(
                                                      width: double.infinity,
                                                      color: Theme.of(context)
                                                          .colorScheme
                                                          .primaryContainer,
                                                      child: Center(
                                                        child: Text(
                                                          friendName[0]
                                                              .toUpperCase(),
                                                          style: Theme.of(context)
                                                              .textTheme
                                                              .headlineMedium,
                                                        ),
                                                      ),
                                                    )
                                                  : Image.network(
                                                      _mediaUrl(photo),
                                                      width: double.infinity,
                                                      fit: BoxFit.cover,
                                                      filterQuality:
                                                          FilterQuality.high,
                                                    ),
                                            ),
                                          ),
                                        ),
                                        const SizedBox(height: 5),
                                        InkWell(
                                          onTap: widget.onOpenProfile == null
                                              ? null
                                              : () => widget.onOpenProfile!(
                                                  friend,
                                                ),
                                          child: Text(
                                            friendName,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ),
                                        if (widget.onMessageFriend != null)
                                          TextButton.icon(
                                            onPressed: () => unawaited(
                                              widget.onMessageFriend!(friend),
                                            ),
                                            style: TextButton.styleFrom(
                                              visualDensity:
                                                  VisualDensity.compact,
                                            ),
                                            icon: const Icon(
                                              Icons.forum_outlined,
                                              size: 15,
                                            ),
                                            label: const Text(
                                              'Message',
                                              maxLines: 1,
                                              softWrap: false,
                                            ),
                                          ),
                                      ],
                                    );
                                  },
                                ),
                        ),
                      ],
                      const SizedBox(height: 14),
                      _ProfileSectionCard(
                        title: widget.isOwnProfile
                            ? 'My Chronicle'
                            : 'Chronicle',
                        icon: Icons.article_outlined,
                        trailing: IconButton(
                          tooltip: 'Share Profile Link',
                          onPressed: _shareProfileLink,
                          icon: const Icon(Icons.share_rounded),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            SegmentedButton<String>(
                              segments: const [
                                ButtonSegment(value: 'All', label: Text('All')),
                                ButtonSegment(
                                  value: 'Clips',
                                  label: Text('Clips'),
                                ),
                                ButtonSegment(
                                  value: 'Photos',
                                  label: Text('Photos'),
                                ),
                                ButtonSegment(
                                  value: 'Events',
                                  label: Text('Events'),
                                ),
                              ],
                              selected: {_selectedChronicleTab},
                              onSelectionChanged: (value) => setState(
                                () => _selectedChronicleTab = value.first,
                              ),
                            ),
                            const SizedBox(height: 12),
                            if (_loading)
                              const LinearProgressIndicator()
                            else if (_error != null)
                              Text(_error!)
                            else if (chroniclePosts.isEmpty)
                              Text(
                                _selectedChronicleTab == 'Events'
                                    ? 'Events you share will appear here.'
                                    : 'Your Chronicle is ready for a post.',
                              )
                            else
                              for (final post in chroniclePosts)
                                _ChroniclePost(
                                  post: post,
                                  mediaUrl: _mediaUrl,
                                  profilePhoto:
                                      (widget.profile['profile_pic'] ??
                                              widget.profile['profile_photo'])
                                          ?.toString(),
                                  audience: _audienceForPost(post),
                                  authorVerified:
                                      post['author_is_verified'] == true ||
                                      (int.tryParse('${post['author_id']}') ==
                                              int.tryParse(
                                                '${widget.profile['id']}',
                                              ) &&
                                          widget.profile['is_verified'] ==
                                              true),
                                  isOwner: widget.isOwnProfile,
                                  onPin: () => _togglePinned(post),
                                  onActions: () => _showChronicleActions(post),
                                  onOpenProfile: widget.onOpenProfile == null
                                      ? null
                                      : () => widget.onOpenProfile!({
                                          'id': post['author_id'],
                                        }),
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
        ),
      ),
    );
  }
}

class _EditProfileSheet extends StatefulWidget {
  const _EditProfileSheet({required this.api, required this.profile});

  final ApiService api;
  final Map<String, dynamic> profile;

  @override
  State<_EditProfileSheet> createState() => _EditProfileSheetState();
}

class _EditProfileSheetState extends State<_EditProfileSheet> {
  late final TextEditingController _name;
  late final TextEditingController _phone;
  late final TextEditingController _email;
  late final TextEditingController _bio;
  late final TextEditingController _residence;
  late final TextEditingController _education;
  late final TextEditingController _workplace;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _name = TextEditingController(text: '${widget.profile['full_name'] ?? ''}');
    final legacyContact = '${widget.profile['phone_or_email'] ?? ''}';
    final legacyIsEmail = legacyContact.contains('@');
    final email = '${widget.profile['email'] ?? ''}';
    final phone = '${widget.profile['phone'] ?? ''}';
    _email = TextEditingController(
      text: email.isNotEmpty
          ? email
          : legacyIsEmail
          ? legacyContact
          : '',
    );
    _phone = TextEditingController(
      text: phone.isNotEmpty
          ? phone
          : legacyIsEmail
          ? ''
          : legacyContact,
    );
    _bio = TextEditingController(text: '${widget.profile['bio'] ?? ''}');
    _residence = TextEditingController(
      text: '${widget.profile['residence'] ?? ''}',
    );
    _education = TextEditingController(
      text: '${widget.profile['education'] ?? ''}',
    );
    _workplace = TextEditingController(
      text: '${widget.profile['workplace'] ?? ''}',
    );
  }

  @override
  void dispose() {
    _name.dispose();
    _phone.dispose();
    _email.dispose();
    _bio.dispose();
    _residence.dispose();
    _education.dispose();
    _workplace.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final updated = await widget.api.updateMe(
        fullName: _name.text.trim(),
        phone: _phone.text.trim().isEmpty ? null : _phone.text.trim(),
        email: _email.text.trim().isEmpty ? null : _email.text.trim(),
        bio: _bio.text.trim(),
        residence: _residence.text.trim(),
        education: _education.text.trim(),
        workplace: _workplace.text.trim(),
      );
      if (mounted) Navigator.pop(context, updated);
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error is ApiException ? error.message : '$error';
          _saving = false;
        });
      }
    }
  }

  Future<void> _requestBirthdayChange() async {
    final draft = await showDialog<BirthdayChangeDraft>(
      context: context,
      builder: (context) => BirthdayChangeRequestDialog(
        currentBirthday: widget.profile['dob']?.toString(),
      ),
    );
    if (draft == null || !mounted) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.api.requestBirthdayChange(
        requestedBirthday: draft.birthday,
        reason: draft.reason,
        attachment: draft.attachment,
        attachmentName: draft.attachmentName,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Birthday change request sent to the Service Desk.'),
          ),
        );
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error is ApiException ? error.message : '$error';
        });
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final birthday = DateTime.tryParse('${widget.profile['dob'] ?? ''}');
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          20,
          8,
          20,
          MediaQuery.viewInsetsOf(context).bottom + 20,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Edit Profile',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 16),
              _editField(_name, 'Full Name'),
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text(
                    (int.tryParse(
                                  '${widget.profile['name_change_days_remaining'] ?? ''}',
                                ) ??
                                0) >
                            0
                        ? 'Full names can be changed once every 30 days. '
                              '${widget.profile['name_change_days_remaining']} day(s) remaining.'
                        : 'You can change your full name once every 30 days.',
                  ),
                ),
              ),
              const Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: EdgeInsets.only(bottom: 10),
                  child: Text(
                    'Add a missing email or phone number; either can be used to sign in.',
                  ),
                ),
              ),
              _editField(_phone, 'Phone Number'),
              _editField(_email, 'Email Address'),
              _editField(
                _bio,
                'Bio',
                maxLines: 3,
                textCapitalization: TextCapitalization.sentences,
              ),
              _editField(_residence, 'Residence'),
              _editField(_education, 'Education'),
              _editField(_workplace, 'Workplace'),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.cake_outlined),
                title: const Text('Request Birthday Change'),
                subtitle: Text(
                  birthday == null
                      ? 'Current birthday: Not set'
                      : 'Current birthday: ${formatDateDmy(birthday)}',
                ),
                onTap: _saving ? null : _requestBirthdayChange,
              ),
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text(
                  _error ?? '',
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: _saving ? null : _save,
                  child: _saving
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('Save Changes'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _editField(
    TextEditingController controller,
    String label, {
    int maxLines = 1,
    TextCapitalization? textCapitalization,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: TextField(
        controller: controller,
        maxLines: maxLines,
        textCapitalization:
            textCapitalization ??
            (label == 'Full Name'
                ? TextCapitalization.words
                : TextCapitalization.none),
        decoration: InputDecoration(labelText: label),
      ),
    );
  }
}

class _ProfileSectionCard extends StatelessWidget {
  const _ProfileSectionCard({
    required this.title,
    required this.icon,
    required this.child,
    this.trailing,
  });

  final String title;
  final IconData icon;
  final Widget child;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: EdgeInsets.zero,
      elevation: 1,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, color: Theme.of(context).colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title,
                    style: Theme.of(context).textTheme.titleMedium
                        ?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
                ?trailing,
              ],
            ),
            const SizedBox(height: 14),
            child,
          ],
        ),
      ),
    );
  }
}

class _AboutLine extends StatelessWidget {
  const _AboutLine({
    required this.icon,
    required this.label,
    required this.emptyLabel,
  });

  final IconData icon;
  final dynamic label;
  final String emptyLabel;

  @override
  Widget build(BuildContext context) {
    final value = label?.toString();
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        children: [
          Icon(icon, size: 20, color: Theme.of(context).colorScheme.primary),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              value == null || value.isEmpty ? emptyLabel : value,
              style: TextStyle(
                color: value == null || value.isEmpty
                    ? Theme.of(context).colorScheme.outline
                    : null,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ChroniclePost extends StatelessWidget {
  const _ChroniclePost({
    required this.post,
    required this.mediaUrl,
    required this.profilePhoto,
    required this.audience,
    required this.authorVerified,
    required this.isOwner,
    required this.onPin,
    required this.onActions,
    this.onOpenProfile,
  });

  final Map<String, dynamic> post;
  final String Function(String) mediaUrl;
  final String? profilePhoto;
  final String audience;
  final bool authorVerified;
  final bool isOwner;
  final VoidCallback onPin;
  final VoidCallback onActions;
  final VoidCallback? onOpenProfile;

  @override
  Widget build(BuildContext context) {
    final path = post['media_url']?.toString();
    final authorPhoto =
        (post['avatar_url'] ??
                post['profile_pic'] ??
                post['author_profile_photo'] ??
                profilePhoto)
            ?.toString();
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                InkWell(
                  customBorder: const CircleBorder(),
                  onTap: onOpenProfile,
                  child: DengLinkAvatar(
                    imageUrl: authorPhoto == null
                        ? null
                        : mediaUrl(authorPhoto),
                    fallbackText: '${post['author_name'] ?? 'Member'}',
                    radius: 18,
                    placeholder: const Icon(Icons.person_outline, size: 20),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        child: InkWell(
                          onTap: onOpenProfile,
                          child: Text(
                            '${post['author_name'] ?? 'Deng Link member'}',
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                        ),
                      ),
                      if (authorVerified) ...[
                        const SizedBox(width: 4),
                        const Icon(
                          Icons.verified,
                          color: Color(0xFF1877F2),
                          size: 16,
                        ),
                      ],
                    ],
                  ),
                ),
                if (isOwner && post['is_pinned'] == true)
                  const Padding(
                    padding: EdgeInsets.only(right: 6),
                    child: Icon(Icons.push_pin_rounded, size: 17),
                  ),
                if (isOwner)
                  IconButton(
                    tooltip: post['is_pinned'] == true
                        ? 'Unpin from Chronicle'
                        : 'Pin to Chronicle',
                    onPressed: onPin,
                    icon: Icon(
                      post['is_pinned'] == true
                          ? Icons.push_pin_rounded
                          : Icons.push_pin_outlined,
                    ),
                  ),
                IconButton(
                  tooltip: 'Post actions',
                  onPressed: onActions,
                  icon: const Icon(Icons.more_horiz_rounded),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Row(
              children: [
                Icon(switch (audience) {
                  'connections' => Icons.people_outline,
                  'only_me' => Icons.lock_outline,
                  _ => Icons.public_outlined,
                }, size: 15),
                const SizedBox(width: 5),
                Text(switch (audience) {
                  'connections' => 'Connections',
                  'only_me' => 'Only Me',
                  _ => 'Public',
                }, style: Theme.of(context).textTheme.labelSmall),
              ],
            ),
            if ((post['headline'] as String?)?.isNotEmpty == true) ...[
              const SizedBox(height: 12),
              Text(
                post['headline'] as String,
                style: Theme.of(context).textTheme.titleMedium
                    ?.copyWith(fontWeight: FontWeight.w800),
              ),
            ],
            if ('${post['content'] ?? ''}'.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text('${post['content']}'),
            ],
            if (path != null && post['media_type'] == 'image') ...[
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: Image.network(
                  mediaUrl(path),
                  width: double.infinity,
                  height: 260,
                  fit: BoxFit.cover,
                  filterQuality: FilterQuality.high,
                ),
              ),
            ],
            if (path != null && post['media_type'] == 'video') ...[
              const SizedBox(height: 10),
              InteractiveVideoPlayer(url: mediaUrl(path), height: 240),
            ],
          ],
        ),
      ),
    );
  }
}
