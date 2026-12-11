import 'dart:async';

import 'package:flutter/material.dart';

import '../services/api_service.dart';

class LinkHubTab extends StatefulWidget {
  const LinkHubTab({
    required this.api,
    required this.onMessageSeller,
    super.key,
  });

  final ApiService api;
  final ValueChanged<String> onMessageSeller;

  @override
  State<LinkHubTab> createState() => _LinkHubTabState();
}

class _LinkHubTabState extends State<LinkHubTab> {
  static const _circles = [
    (
      name: 'Juba Makers Circle',
      description: 'Share local ideas, small businesses, and creative work.',
      members: '1.2k members',
      icon: Icons.lightbulb_outline,
    ),
    (
      name: 'South Sudan Stories',
      description: 'Culture, community moments, and stories from home.',
      members: '860 members',
      icon: Icons.public,
    ),
    (
      name: 'Women in Tech',
      description: 'A welcoming space to learn, build, and support each other.',
      members: '420 members',
      icon: Icons.code,
    ),
  ];

  final Set<String> _joinedCircles = {};
  List<Map<String, dynamic>> _savedPosts = [];
  List<Map<String, dynamic>> _marketListings = [];
  bool _loadingSaved = true;
  bool _loadingMarketListings = true;
  String? _savedError;
  String? _marketListingsError;

  @override
  void initState() {
    super.initState();
    unawaited(_loadSavedLinks());
    unawaited(_loadMarketplaceListings());
  }

  Future<void> _loadMarketplaceListings() async {
    if (mounted) {
      setState(() {
        _loadingMarketListings = true;
        _marketListingsError = null;
      });
    }
    try {
      final listings = await widget.api.getMarketplaceListings();
      if (!mounted) return;
      setState(() {
        _marketListings = listings;
        _loadingMarketListings = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _marketListingsError = error is ApiException ? error.message : '$error';
        _loadingMarketListings = false;
      });
    }
  }

  Future<void> _loadSavedLinks() async {
    try {
      final posts = await widget.api.getSavedPosts();
      if (!mounted) return;
      setState(() {
        _savedPosts = posts;
        _loadingSaved = false;
        _savedError = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loadingSaved = false;
        _savedError = error is ApiException ? error.message : '$error';
      });
    }
  }

  Future<void> _removeSavedLink(int postId) async {
    try {
      await widget.api.toggleSavedPost(postId);
      await _loadSavedLinks();
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(error is ApiException ? error.message : '$error'),
        ),
      );
    }
  }

  void _showMarketItem({
    required String title,
    required String category,
    required String price,
    required String location,
    required String seller,
  }) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: Theme.of(context).textTheme.titleLarge
                    ?.copyWith(fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 8),
              Text(category),
              const SizedBox(height: 8),
              Text(
                price,
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  color: Theme.of(context).colorScheme.primary,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 4),
              Text(location),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: () {
                    Navigator.of(context).pop();
                    widget.onMessageSeller(seller);
                  },
                  icon: const Icon(Icons.forum_outlined),
                  label: Text('Ask $seller in Link Chat'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 28),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Row(
              children: [
                CircleAvatar(
                  radius: 26,
                  backgroundColor: theme.colorScheme.primaryContainer,
                  child: Icon(
                    Icons.hub_outlined,
                    color: theme.colorScheme.primary,
                    size: 28,
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Your Link Hub',
                        style: theme.textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Find your circles, explore nearby, and keep useful links.',
                        style: theme.textTheme.bodyMedium,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 14),
        _HubSectionTitle(
          title: 'Community Circles',
          detail: 'Find people around shared interests.',
        ),
        for (final circle in _circles)
          Card(
            margin: const EdgeInsets.only(bottom: 8),
            child: ListTile(
              leading: CircleAvatar(
                backgroundColor: theme.colorScheme.primaryContainer,
                child: Icon(circle.icon, color: theme.colorScheme.primary),
              ),
              title: Text(
                circle.name,
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              subtitle: Text('${circle.description}\n${circle.members}'),
              isThreeLine: true,
              trailing: OutlinedButton(
                onPressed: () => setState(() {
                  if (!_joinedCircles.add(circle.name)) {
                    _joinedCircles.remove(circle.name);
                  }
                }),
                child: Text(
                  _joinedCircles.contains(circle.name) ? 'Joined' : 'Join',
                ),
              ),
            ),
          ),
        const SizedBox(height: 12),
        _HubSectionTitle(
          title: 'Local Market',
          detail: 'Browse community listings in and around Juba.',
          trailing: IconButton(
            tooltip: 'Refresh local listings',
            onPressed: _loadMarketplaceListings,
            icon: const Icon(Icons.refresh),
          ),
        ),
        if (_loadingMarketListings && _marketListings.isEmpty)
          const Padding(
            padding: EdgeInsets.all(20),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (_marketListingsError != null && _marketListings.isEmpty)
          ListTile(
            title: Text('Could not load local listings: $_marketListingsError'),
            trailing: IconButton(
              tooltip: 'Retry loading local listings',
              onPressed: _loadMarketplaceListings,
              icon: const Icon(Icons.refresh),
            ),
          )
        else if (_marketListings.isEmpty)
          const ListTile(
            leading: Icon(Icons.storefront_outlined),
            title: Text('No local listings yet.'),
            subtitle: Text('Community listings will appear here.'),
          )
        else
          for (final item in _marketListings)
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: ListTile(
                leading: CircleAvatar(
                  backgroundColor: theme.colorScheme.secondaryContainer,
                  child: Icon(switch (item['category']) {
                    'service' => Icons.handyman_outlined,
                    'job' => Icons.work_outline,
                    _ => Icons.shopping_bag_outlined,
                  }, color: theme.colorScheme.onSecondaryContainer),
                ),
                title: Text(
                  '${item['title']}',
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                subtitle: Text(
                  '${item['currency']} ${item['price']} · ${item['location']}',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => _showMarketItem(
                  title: '${item['title']}',
                  category: '${item['category']}',
                  price: '${item['currency']} ${item['price']}',
                  location: '${item['location']}',
                  seller: '${item['author_name']}',
                ),
              ),
            ),
        const SizedBox(height: 12),
        _HubSectionTitle(
          title: 'Saved Vault',
          detail: 'Posts you saved from Link Stream.',
          trailing: IconButton(
            tooltip: 'Refresh saved links',
            onPressed: _loadSavedLinks,
            icon: const Icon(Icons.refresh),
          ),
        ),
        if (_loadingSaved)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (_savedError != null)
          Card(
            child: ListTile(
              leading: const Icon(Icons.cloud_off_outlined),
              title: const Text('Saved Vault is unavailable'),
              subtitle: Text(_savedError!),
              trailing: IconButton(
                tooltip: 'Retry',
                onPressed: _loadSavedLinks,
                icon: const Icon(Icons.refresh),
              ),
            ),
          )
        else if (_savedPosts.isEmpty)
          const Card(
            child: Padding(
              padding: EdgeInsets.all(18),
              child: Text(
                'Save a post from Link Stream and it will be kept here.',
              ),
            ),
          )
        else
          for (final post in _savedPosts)
            _SavedLinkCard(
              post: post,
              baseUrl: widget.api.baseUrl,
              onRemove: () => _removeSavedLink(post['id'] as int),
            ),
      ],
    );
  }
}

class _HubSectionTitle extends StatelessWidget {
  const _HubSectionTitle({
    required this.title,
    required this.detail,
    this.trailing,
  });

  final String title;
  final String detail;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 6, 2, 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: Theme.of(context).textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.w800),
                ),
                Text(detail, style: Theme.of(context).textTheme.bodySmall),
              ],
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}

class _SavedLinkCard extends StatelessWidget {
  const _SavedLinkCard({
    required this.post,
    required this.baseUrl,
    required this.onRemove,
  });

  final Map<String, dynamic> post;
  final String baseUrl;
  final VoidCallback onRemove;

  String? _mediaUrl() {
    final path = post['media_url']?.toString();
    if (path == null || path.isEmpty) return null;
    return Uri.parse(baseUrl).resolve(path).toString();
  }

  @override
  Widget build(BuildContext context) {
    final mediaUrl = _mediaUrl();
    final author = post['author_name']?.toString() ?? 'Deng Link member';
    final content = post['content']?.toString() ?? '';
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    author,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
                IconButton(
                  tooltip: 'Remove from Saved Vault',
                  onPressed: onRemove,
                  icon: const Icon(Icons.bookmark, color: Color(0xFF0D47A1)),
                ),
              ],
            ),
            if (content.isNotEmpty) Text(content),
            if (mediaUrl != null) ...[
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: Image.network(
                  mediaUrl,
                  height: 190,
                  width: double.infinity,
                  fit: BoxFit.cover,
                  filterQuality: FilterQuality.high,
                  errorBuilder: (context, error, stackTrace) => Container(
                    height: 120,
                    color: Theme.of(context)
                        .colorScheme
                        .surfaceContainerHighest,
                    alignment: Alignment.center,
                    child: const Icon(Icons.broken_image_outlined),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
