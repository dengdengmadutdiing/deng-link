import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

class BirthdayChangeDraft {
  const BirthdayChangeDraft({
    required this.birthday,
    required this.reason,
    required this.attachment,
    required this.attachmentName,
  });

  final DateTime birthday;
  final String reason;
  final Uint8List attachment;
  final String attachmentName;
}

class BirthdayChangeRequestDialog extends StatefulWidget {
  const BirthdayChangeRequestDialog({this.currentBirthday, super.key});

  final String? currentBirthday;

  @override
  State<BirthdayChangeRequestDialog> createState() =>
      _BirthdayChangeRequestDialogState();
}

class _BirthdayChangeRequestDialogState
    extends State<BirthdayChangeRequestDialog> {
  late DateTime _birthday =
      DateTime.tryParse(widget.currentBirthday ?? '') ?? DateTime(2000, 1, 1);
  final TextEditingController _reason = TextEditingController();
  Uint8List? _attachment;
  String? _attachmentName;
  String? _error;

  @override
  void dispose() {
    _reason.dispose();
    super.dispose();
  }

  Future<void> _selectBirthday() async {
    final today = DateTime.now();
    final selected = await showDatePicker(
      context: context,
      initialDate: _birthday.isAfter(today) ? today : _birthday,
      firstDate: DateTime(1900),
      lastDate: today,
    );
    if (selected != null && mounted) {
      setState(() {
        _birthday = selected;
        _error = null;
      });
    }
  }

  Future<void> _selectAttachment() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['jpg', 'jpeg', 'png', 'webp', 'pdf'],
        withData: true,
      );
      if (result == null || result.files.isEmpty) return;
      final file = result.files.single;
      if (file.bytes == null) {
        setState(() => _error = 'Could not read the selected ID document.');
        return;
      }
      if (file.size > 10 * 1024 * 1024) {
        setState(() => _error = 'Choose an ID document smaller than 10 MB.');
        return;
      }
      setState(() {
        _attachment = file.bytes;
        _attachmentName = file.name;
        _error = null;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = 'Allow Deng Link to access your files, then try again.';
        });
      }
    }
  }

  void _submit() {
    if (_reason.text.trim().length < 10 || _attachment == null) {
      setState(() {
        _error = _attachment == null
            ? 'Attach an ID document and enter a reason of at least 10 characters.'
            : 'Enter a reason of at least 10 characters.';
      });
      return;
    }
    Navigator.of(context).pop(
      BirthdayChangeDraft(
        birthday: _birthday,
        reason: _reason.text.trim(),
        attachment: _attachment!,
        attachmentName: _attachmentName ?? 'identity_document.jpg',
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final date =
        '${_birthday.year.toString().padLeft(4, '0')}-'
        '${_birthday.month.toString().padLeft(2, '0')}-'
        '${_birthday.day.toString().padLeft(2, '0')}';
    return AlertDialog(
      title: const Text('Request Birthday Change'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'The Deng Link Service Desk will review your request and ID document.',
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: _selectBirthday,
              icon: const Icon(Icons.calendar_today_outlined),
              label: Text('Requested birthday: $date'),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _reason,
              minLines: 3,
              maxLines: 5,
              textCapitalization: TextCapitalization.sentences,
              decoration: const InputDecoration(
                labelText: 'Reason',
                hintText: 'Explain why your birthday should be changed.',
              ),
            ),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: _selectAttachment,
              icon: const Icon(Icons.upload_file_outlined),
              label: Text(_attachmentName ?? 'Upload ID document'),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _submit, child: const Text('Send Request')),
      ],
    );
  }
}
