import 'package:flutter/material.dart';

import '../services/api_service.dart';
import '../widgets/responsive_app_frame.dart';

class HelpScreen extends StatelessWidget {
  const HelpScreen({required this.api, required this.profile, super.key});

  final ApiService api;
  final Map<String, dynamic> profile;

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
              ],
            ),
          ),
        ),
      ),
    );
  }
}
