import 'package:flutter/material.dart';

import '../l10n/deng_link_strings.dart';

class InputLanguagePickerButton extends StatelessWidget {
  const InputLanguagePickerButton({required this.controller, super.key});

  final TextEditingController controller;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: 'Input & keyboard language',
    visualDensity: VisualDensity.compact,
    onPressed: () => showInputLanguagePicker(context, controller),
    icon: const Icon(Icons.language),
  );
}

Future<void> showInputLanguagePicker(
  BuildContext context,
  TextEditingController controller,
) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (context) => _InputLanguagePicker(controller: controller),
  );
}

class _InputLanguagePicker extends StatefulWidget {
  const _InputLanguagePicker({required this.controller});

  final TextEditingController controller;

  @override
  State<_InputLanguagePicker> createState() => _InputLanguagePickerState();
}

class _InputLanguagePickerState extends State<_InputLanguagePicker> {
  String _language = 'English';

  static const _phrases = ['Ci bak', 'Yiɛ̈n aŋu', 'Malek', 'Kudual', 'Salam'];
  static const _characters = ['ɛ', 'ɔ', 'ŋ', 'ä', 'ë', 'ï', 'ö', 'ü'];

  void _insert(String value, {bool addSpace = false}) {
    final controller = widget.controller;
    final text = controller.text;
    final selection = controller.selection;
    final start = selection.isValid ? selection.start : text.length;
    final end = selection.isValid ? selection.end : text.length;
    final inserted = addSpace ? '$value ' : value;
    controller.value = TextEditingValue(
      text: text.replaceRange(start, end, inserted),
      selection: TextSelection.collapsed(offset: start + inserted.length),
    );
    if (!addSpace) return;
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        0,
        20,
        MediaQuery.viewInsetsOf(context).bottom + 20,
      ),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Input & Keyboard Language Picker',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 6),
            Text(
              'Choose a language for typing. Keyboard layouts follow your '
              'device settings; use the quick inserts below for local text.',
              style: TextStyle(color: colors.onSurfaceVariant),
            ),
            const SizedBox(height: 16),
            DropdownButtonFormField<String>(
              initialValue: _language,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: 'Language',
                prefixIcon: Icon(Icons.language),
              ),
              items: [
                for (final language in DengLinkLanguages.all)
                  DropdownMenuItem(
                    value: language,
                    child: Text(language, overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: (value) {
                if (value != null) setState(() => _language = value);
              },
            ),
            const SizedBox(height: 16),
            Text(
              'Quick local phrases',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final phrase in _phrases)
                  ActionChip(
                    label: Text(phrase),
                    onPressed: () => _insert(phrase, addSpace: true),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              'Special characters',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                for (final character in _characters)
                  ActionChip(
                    label: Text(character),
                    onPressed: () => _insert(character),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
