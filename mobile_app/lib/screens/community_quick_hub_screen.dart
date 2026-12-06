import 'dart:async';

import 'package:flutter/material.dart';

import '../services/api_service.dart';

class CommunityQuickHubScreen extends StatelessWidget {
  const CommunityQuickHubScreen({
    required this.api,
    required this.initialSection,
    super.key,
  });

  final ApiService api;
  final String initialSection;

  int get _initialIndex => switch (initialSection) {
    'marketplace' => 1,
    'polls' => 2,
    'weather' => 3,
    _ => 0,
  };

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 4,
      initialIndex: _initialIndex,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Deng Link Quick Hub'),
          bottom: const TabBar(
            isScrollable: true,
            tabs: [
              Tab(icon: Icon(Icons.event_outlined), text: 'Events'),
              Tab(icon: Icon(Icons.storefront_outlined), text: 'Marketplace'),
              Tab(icon: Icon(Icons.poll_outlined), text: 'Polls'),
              Tab(icon: Icon(Icons.wb_sunny_outlined), text: 'Weather & Rates'),
            ],
          ),
        ),
        body: TabBarView(
          children: [
            _EventsTab(api: api),
            _MarketplaceTab(api: api),
            _PollsTab(api: api),
            _WeatherAndRatesTab(api: api),
          ],
        ),
      ),
    );
  }
}

class _EventsTab extends StatefulWidget {
  const _EventsTab({required this.api});

  final ApiService api;

  @override
  State<_EventsTab> createState() => _EventsTabState();
}

class _EventsTabState extends State<_EventsTab> {
  List<Map<String, dynamic>> _events = [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final events = await widget.api.getCommunityEvents();
      if (!mounted) return;
      setState(() {
        _events = events;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = _errorMessage(error);
        _loading = false;
      });
    }
  }

  Future<void> _createEvent() async {
    final title = TextEditingController();
    final description = TextEditingController();
    final location = TextEditingController();
    var startsAt = DateTime.now().add(const Duration(days: 1));
    final event = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('Create a community event'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: title,
                  maxLength: 200,
                  decoration: const InputDecoration(labelText: 'Event name'),
                ),
                TextField(
                  controller: description,
                  maxLength: 3000,
                  maxLines: 3,
                  decoration: const InputDecoration(labelText: 'Details'),
                ),
                TextField(
                  controller: location,
                  maxLength: 255,
                  decoration: const InputDecoration(
                    labelText: 'Location (Juba, diaspora, or online)',
                  ),
                ),
                TextButton.icon(
                  onPressed: () async {
                    final date = await showDatePicker(
                      context: context,
                      initialDate: startsAt,
                      firstDate: DateTime.now(),
                      lastDate: DateTime.now().add(const Duration(days: 730)),
                    );
                    if (date == null || !context.mounted) return;
                    final time = await showTimePicker(
                      context: context,
                      initialTime: TimeOfDay.fromDateTime(startsAt),
                    );
                    if (time == null || !context.mounted) return;
                    setDialogState(
                      () => startsAt = DateTime(
                        date.year,
                        date.month,
                        date.day,
                        time.hour,
                        time.minute,
                      ),
                    );
                  },
                  icon: const Icon(Icons.schedule_outlined),
                  label: Text(
                    'Starts ${MaterialLocalizations.of(context).formatMediumDate(startsAt)} '
                    '${MaterialLocalizations.of(context).formatTimeOfDay(TimeOfDay.fromDateTime(startsAt))}',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, {
                'title': title.text.trim(),
                'description': description.text.trim(),
                'location': location.text.trim(),
                'starts_at': startsAt,
              }),
              child: const Text('Publish'),
            ),
          ],
        ),
      ),
    );
    title.dispose();
    description.dispose();
    location.dispose();
    if (event == null) return;
    if ((event['title'] as String).length < 3 ||
        (event['location'] as String).length < 2) {
      _showMessage('Add an event name and location.');
      return;
    }
    try {
      await widget.api.createCommunityEvent(
        title: event['title'] as String,
        description: event['description'] as String,
        location: event['location'] as String,
        startsAt: event['starts_at'] as DateTime,
      );
      await _load();
    } catch (error) {
      _showMessage(_errorMessage(error));
    }
  }

  Future<void> _rsvp(Map<String, dynamic> event) async {
    final current = event['my_rsvp']?.toString();
    final next = current == 'attending' ? 'interested' : 'attending';
    try {
      await widget.api.rsvpCommunityEvent(int.parse('${event['id']}'), next);
      await _load();
    } catch (error) {
      _showMessage(_errorMessage(error));
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    if (_loading && _events.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null && _events.isEmpty) {
      return _LoadError(message: _error!, onRetry: _load);
    }
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          FilledButton.icon(
            onPressed: _createEvent,
            icon: const Icon(Icons.add),
            label: const Text('Create a Juba or diaspora event'),
          ),
          const SizedBox(height: 12),
          if (_events.isEmpty)
            const _EmptyHub(
              icon: Icons.event_available_outlined,
              text: 'No upcoming events yet. Create the first gathering.',
            )
          else
            for (final event in _events)
              Card(
                child: ListTile(
                  leading: const CircleAvatar(
                    child: Icon(Icons.event_outlined),
                  ),
                  title: Text('${event['title']}'),
                  subtitle: Text(
                    '${event['location']} · ${_formatDate(event['starts_at'])}\n'
                    '${event['attending_count']} attending · '
                    '${event['host_name']}',
                  ),
                  isThreeLine: true,
                  trailing: TextButton(
                    onPressed: () => _rsvp(event),
                    child: Text(
                      event['my_rsvp'] == null
                          ? 'RSVP'
                          : event['my_rsvp'] == 'attending'
                          ? 'Attending'
                          : 'Interested',
                    ),
                  ),
                ),
              ),
        ],
      ),
    );
  }
}

class _MarketplaceTab extends StatefulWidget {
  const _MarketplaceTab({required this.api});

  final ApiService api;

  @override
  State<_MarketplaceTab> createState() => _MarketplaceTabState();
}

class _MarketplaceTabState extends State<_MarketplaceTab> {
  List<Map<String, dynamic>> _listings = [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final listings = await widget.api.getMarketplaceListings();
      if (!mounted) return;
      setState(() {
        _listings = listings;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = _errorMessage(error);
        _loading = false;
      });
    }
  }

  Future<void> _createListing() async {
    final title = TextEditingController();
    final description = TextEditingController();
    final location = TextEditingController();
    final price = TextEditingController();
    var category = 'item';
    var currency = 'SSP';
    final listing = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('Create marketplace listing'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: title,
                  maxLength: 200,
                  decoration: const InputDecoration(labelText: 'Title'),
                ),
                DropdownButtonFormField<String>(
                  initialValue: category,
                  decoration: const InputDecoration(labelText: 'Listing type'),
                  items: const [
                    DropdownMenuItem(value: 'item', child: Text('Item')),
                    DropdownMenuItem(value: 'service', child: Text('Service')),
                    DropdownMenuItem(value: 'job', child: Text('Job')),
                  ],
                  onChanged: (value) {
                    if (value != null) setDialogState(() => category = value);
                  },
                ),
                TextField(
                  controller: description,
                  maxLength: 3000,
                  maxLines: 3,
                  decoration: const InputDecoration(labelText: 'Description'),
                ),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: price,
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                        ),
                        decoration: const InputDecoration(labelText: 'Price'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    DropdownButton<String>(
                      value: currency,
                      items: const [
                        DropdownMenuItem(value: 'SSP', child: Text('SSP')),
                        DropdownMenuItem(value: 'USD', child: Text('USD')),
                      ],
                      onChanged: (value) {
                        if (value != null) {
                          setDialogState(() => currency = value);
                        }
                      },
                    ),
                  ],
                ),
                TextField(
                  controller: location,
                  maxLength: 255,
                  decoration: const InputDecoration(labelText: 'Location'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, {
                'title': title.text.trim(),
                'description': description.text.trim(),
                'category': category,
                'price': double.tryParse(price.text.trim()),
                'currency': currency,
                'location': location.text.trim(),
              }),
              child: const Text('Publish'),
            ),
          ],
        ),
      ),
    );
    title.dispose();
    description.dispose();
    location.dispose();
    price.dispose();
    if (listing == null) return;
    final listingPrice = listing['price'];
    if ((listing['title'] as String).length < 3 ||
        (listing['description'] as String).length < 5 ||
        (listing['location'] as String).length < 2 ||
        listingPrice is! double ||
        listingPrice < 0) {
      _showMessage('Complete all fields with a valid non-negative price.');
      return;
    }
    try {
      await widget.api.createMarketplaceListing(
        title: listing['title'] as String,
        description: listing['description'] as String,
        category: listing['category'] as String,
        price: listingPrice,
        currency: listing['currency'] as String,
        location: listing['location'] as String,
      );
      await _load();
    } catch (error) {
      _showMessage(_errorMessage(error));
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    if (_loading && _listings.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null && _listings.isEmpty) {
      return _LoadError(message: _error!, onRetry: _load);
    }
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          FilledButton.icon(
            onPressed: _createListing,
            icon: const Icon(Icons.add_business_outlined),
            label: const Text('Post an item, service, or job'),
          ),
          const SizedBox(height: 12),
          if (_listings.isEmpty)
            const _EmptyHub(
              icon: Icons.storefront_outlined,
              text: 'No listings yet. Share a local item, service, or job.',
            )
          else
            for (final listing in _listings)
              Card(
                child: ListTile(
                  leading: Icon(switch (listing['category']) {
                    'service' => Icons.handyman_outlined,
                    'job' => Icons.work_outline,
                    _ => Icons.shopping_bag_outlined,
                  }),
                  title: Text('${listing['title']}'),
                  subtitle: Text(
                    '${listing['description']}\n${listing['location']} · '
                    '${listing['author_name']}',
                  ),
                  isThreeLine: true,
                  trailing: Text(
                    '${listing['currency']} '
                    '${_formatAmount(listing['price'])}',
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
              ),
        ],
      ),
    );
  }
}

class _PollsTab extends StatefulWidget {
  const _PollsTab({required this.api});

  final ApiService api;

  @override
  State<_PollsTab> createState() => _PollsTabState();
}

class _PollsTabState extends State<_PollsTab> {
  List<Map<String, dynamic>> _polls = [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final polls = await widget.api.getCommunityPolls();
      if (!mounted) return;
      setState(() {
        _polls = polls;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = _errorMessage(error);
        _loading = false;
      });
    }
  }

  Future<void> _createPoll() async {
    final question = TextEditingController();
    final options = [TextEditingController(), TextEditingController()];
    final poll = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('Create a community poll'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: question,
                  maxLength: 300,
                  decoration: const InputDecoration(labelText: 'Question'),
                ),
                for (var index = 0; index < options.length; index++)
                  TextField(
                    controller: options[index],
                    maxLength: 100,
                    decoration: InputDecoration(
                      labelText: 'Option ${index + 1}',
                      suffixIcon: options.length > 2
                          ? IconButton(
                              onPressed: () => setDialogState(
                                () => options.removeAt(index).dispose(),
                              ),
                              icon: const Icon(Icons.remove_circle_outline),
                            )
                          : null,
                    ),
                  ),
                if (options.length < 6)
                  TextButton.icon(
                    onPressed: () => setDialogState(
                      () => options.add(TextEditingController()),
                    ),
                    icon: const Icon(Icons.add),
                    label: const Text('Add option'),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, {
                'question': question.text.trim(),
                'options': options.map((option) => option.text.trim()).toList(),
              }),
              child: const Text('Publish poll'),
            ),
          ],
        ),
      ),
    );
    question.dispose();
    for (final option in options) {
      option.dispose();
    }
    if (poll == null) return;
    final optionTexts = poll['options'] as List<String>;
    if ((poll['question'] as String).length < 5 ||
        optionTexts.length < 2 ||
        optionTexts.any((option) => option.isEmpty) ||
        optionTexts.toSet().length != optionTexts.length) {
      _showMessage('Add a question and at least two unique options.');
      return;
    }
    try {
      await widget.api.createCommunityPoll(
        question: poll['question'] as String,
        options: optionTexts,
      );
      await _load();
    } catch (error) {
      _showMessage(_errorMessage(error));
    }
  }

  Future<void> _vote(int pollId, int optionId) async {
    try {
      await widget.api.voteOnCommunityPoll(pollId, optionId);
      await _load();
    } catch (error) {
      _showMessage(_errorMessage(error));
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    if (_loading && _polls.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null && _polls.isEmpty) {
      return _LoadError(message: _error!, onRetry: _load);
    }
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          FilledButton.icon(
            onPressed: _createPoll,
            icon: const Icon(Icons.add),
            label: const Text('Ask the community'),
          ),
          const SizedBox(height: 12),
          if (_polls.isEmpty)
            const _EmptyHub(
              icon: Icons.poll_outlined,
              text: 'No polls yet. Start a community pulse.',
            )
          else
            for (final poll in _polls)
              _PollCard(
                poll: poll,
                onVote: (optionId) =>
                    _vote(int.parse('${poll['id']}'), optionId),
              ),
        ],
      ),
    );
  }
}

class _PollCard extends StatelessWidget {
  const _PollCard({required this.poll, required this.onVote});

  final Map<String, dynamic> poll;
  final ValueChanged<int> onVote;

  @override
  Widget build(BuildContext context) {
    final options = poll['options'] as List? ?? const [];
    final totalVotes = options.fold<int>(
      0,
      (total, option) => total + (int.tryParse('${option['votes']}') ?? 0),
    );
    final myVote = int.tryParse('${poll['my_vote']}');
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${poll['question']}',
              style: Theme.of(context).textTheme.titleMedium
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
            Text('By ${poll['creator_name']} · $totalVotes votes'),
            const SizedBox(height: 8),
            for (final option in options)
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: Text('${option['text']}'),
                subtitle: LinearProgressIndicator(
                  value: totalVotes == 0
                      ? 0
                      : (int.tryParse('${option['votes']}') ?? 0) / totalVotes,
                ),
                trailing: Text('${option['votes']}'),
                onTap: () => onVote(int.parse('${option['option_id']}')),
                selected: myVote == int.tryParse('${option['option_id']}'),
              ),
          ],
        ),
      ),
    );
  }
}

class _WeatherAndRatesTab extends StatefulWidget {
  const _WeatherAndRatesTab({required this.api});

  final ApiService api;

  @override
  State<_WeatherAndRatesTab> createState() => _WeatherAndRatesTabState();
}

class _WeatherAndRatesTabState extends State<_WeatherAndRatesTab> {
  late Future<Map<String, dynamic>> _weather;
  late Future<Map<String, dynamic>> _rate;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  void _refresh() {
    _weather = widget.api.getJubaWeather();
    _rate = widget.api.getSspExchangeRate();
  }

  Future<void> _reload() async {
    setState(_refresh);
    await Future.wait([_weather, _rate]);
  }

  @override
  Widget build(BuildContext context) {
    return RefreshIndicator(
      onRefresh: _reload,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const ListTile(
            leading: Icon(Icons.location_city_outlined),
            title: Text('Juba, South Sudan'),
            subtitle: Text('Current weather'),
          ),
          FutureBuilder<Map<String, dynamic>>(
            future: _weather,
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return _InlineLoadError(
                  message: 'Weather unavailable: ${snapshot.error}',
                );
              }
              final current = snapshot.data?['current'];
              if (current is! Map<String, dynamic>) {
                return const LinearProgressIndicator();
              }
              return Card(
                child: ListTile(
                  leading: const Icon(Icons.wb_sunny_outlined),
                  title: Text(
                    '${current['temperature_2m']} °C',
                    style: Theme.of(context).textTheme.headlineSmall,
                  ),
                  subtitle: Text(
                    'Humidity ${current['relative_humidity_2m']}% · '
                    'Wind ${current['wind_speed_10m']} km/h',
                  ),
                ),
              );
            },
          ),
          const SizedBox(height: 16),
          const ListTile(
            leading: Icon(Icons.currency_exchange_outlined),
            title: Text('SSP / USD Exchange Rate'),
            subtitle: Text('Configured by the Deng Link deployment'),
          ),
          FutureBuilder<Map<String, dynamic>>(
            future: _rate,
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return _InlineLoadError(
                  message: 'Exchange rate unavailable: ${snapshot.error}',
                );
              }
              final rate = snapshot.data;
              if (rate == null) return const LinearProgressIndicator();
              if (rate['configured'] != true) {
                return const Card(
                  child: ListTile(
                    leading: Icon(Icons.info_outline),
                    title: Text('Rate not configured'),
                    subtitle: Text(
                      'Set SSP_PER_USD and SSP_RATE_UPDATED_AT on the backend.',
                    ),
                  ),
                );
              }
              return Card(
                child: ListTile(
                  leading: const Icon(Icons.currency_exchange),
                  title: Text('1 USD = ${rate['ssp_per_usd']} SSP'),
                  subtitle: Text('Updated ${rate['updated_at']}'),
                ),
              );
            },
          ),
          const SizedBox(height: 12),
          Text(
            'Weather data provided by Open-Meteo. Exchange rates are deployment-configured; verify rates before a transaction.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}

class _LoadError extends StatelessWidget {
  const _LoadError({required this.message, required this.onRetry});

  final String message;
  final Future<void> Function() onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(message, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: onRetry,
              icon: const Icon(Icons.refresh),
              label: const Text('Retry'),
            ),
          ],
        ),
      ),
    );
  }
}

class _InlineLoadError extends StatelessWidget {
  const _InlineLoadError({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(padding: const EdgeInsets.all(16), child: Text(message)),
    );
  }
}

class _EmptyHub extends StatelessWidget {
  const _EmptyHub({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 40),
      child: Column(
        children: [
          Icon(icon, size: 40, color: Theme.of(context).colorScheme.primary),
          const SizedBox(height: 12),
          Text(text, textAlign: TextAlign.center),
        ],
      ),
    );
  }
}

String _errorMessage(Object error) =>
    error is ApiException ? error.message : '$error';

String _formatDate(Object? value) {
  final date = DateTime.tryParse('$value')?.toLocal();
  if (date == null) return 'Time unavailable';
  return '${date.year}-${date.month.toString().padLeft(2, '0')}-'
      '${date.day.toString().padLeft(2, '0')} '
      '${date.hour.toString().padLeft(2, '0')}:'
      '${date.minute.toString().padLeft(2, '0')}';
}

String _formatAmount(Object? value) {
  final amount = num.tryParse('$value');
  if (amount == null) return '0';
  return amount == amount.roundToDouble()
      ? amount.toStringAsFixed(0)
      : amount.toStringAsFixed(2);
}
