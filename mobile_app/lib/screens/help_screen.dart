import 'package:flutter/material.dart';

import '../services/api_service.dart';
import '../widgets/responsive_app_frame.dart';

class HelpScreen extends StatefulWidget {
  const HelpScreen({required this.api, required this.profile, super.key});

  final ApiService api;
  final Map<String, dynamic> profile;

  @override
  State<HelpScreen> createState() => _HelpScreenState();
}

class _HelpScreenState extends State<HelpScreen> {
  late final TextEditingController _contactController;
  final TextEditingController _subjectController = TextEditingController();
  final TextEditingController _messageController = TextEditingController();
  bool _sending = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _contactController = TextEditingController(
      text: '${widget.profile['phone_or_email'] ?? ''}',
    );
  }

  @override
  void dispose() {
    _contactController.dispose();
    _subjectController.dispose();
    _messageController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final contact = _contactController.text.trim();
    final subject = _subjectController.text.trim();
    final message = _messageController.text.trim();
    if (contact.length < 3 || subject.length < 3 || message.length < 10) {
      setState(() {
        _error = 'Add a contact, a subject, and a message with at least 10 characters.';
      });
      return;
    }
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      await widget.api.submitSupportRequest(
        contact: contact,
        subject: subject,
        message: message,
      );
      if (!mounted) return;
      _subjectController.clear();
      _messageController.clear();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Your support request has been sent.')),
      );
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

  @override
  Widget build(BuildContext context) {
    return ResponsiveAppFrame(
      child: Scaffold(
        appBar: AppBar(title: const Text('Help & Developer Info')),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 700),
            child: ListView(
              padding: const EdgeInsets.all(18),
              children: [
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Column(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(20),
                          child: Image.asset(
                            'assets/images/developer.jpg',
                            width: 144,
                            height: 144,
                            fit: BoxFit.cover,
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'Eng. Deng Deng Madut Diing',
                          textAlign: TextAlign.center,
                          style: Theme.of(context).textTheme.titleLarge
                              ?.copyWith(fontWeight: FontWeight.w800),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'Bachelor of Science (Honors) in Computer Science — University of Juba',
                          textAlign: TextAlign.center,
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        Text(
                          'Software Developer & Computer Engineer',
                          textAlign: TextAlign.center,
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                        const SizedBox(height: 14),
                        const Chip(
                          avatar: Icon(Icons.verified_outlined, size: 18),
                          label: Text('Deng Link v1.0 (2026)'),
                        ),
                        const SizedBox(height: 8),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 12,
                          ),
                          decoration: BoxDecoration(
                            color: Theme.of(context)
                                .colorScheme
                                .primaryContainer,
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Text(
                            'Deng Link © 2026 • Developed by Eng. Deng Deng Madut Diing',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: Theme.of(context)
                                  .colorScheme
                                  .onPrimaryContainer,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  'Help & Support',
                  style: Theme.of(context).textTheme.titleLarge
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 6),
                const Text(
                  'Describe what you need help with and we’ll keep your request on file.',
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: _contactController,
                  decoration: const InputDecoration(
                    labelText: 'Your email or phone',
                    prefixIcon: Icon(Icons.contact_mail_outlined),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _subjectController,
                  decoration: const InputDecoration(
                    labelText: 'Subject',
                    prefixIcon: Icon(Icons.subject),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _messageController,
                  minLines: 4,
                  maxLines: 8,
                  decoration: const InputDecoration(
                    labelText: 'How can we help?',
                    alignLabelWithHint: true,
                  ),
                ),
                if (_error != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                FilledButton.icon(
                  onPressed: _sending ? null : _submit,
                  icon: _sending
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.send_outlined),
                  label: Text(_sending ? 'Sending...' : 'Send Support Request'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
