import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_version.dart';
import '../l10n/deng_link_strings.dart';
import '../services/api_service.dart';
import '../utils/date_format.dart';
import '../widgets/birthday_change_request_dialog.dart';
import '../widgets/deng_link_avatar.dart';
import '../widgets/deng_link_brand.dart';
import '../widgets/interactive_video_player.dart';
import '../widgets/responsive_app_frame.dart';

const _defaultApkDownloadUrl =
    'https://github.com/dengdengmadutdiing/deng-link/releases/latest/download/DengLink.apk';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    required this.api,
    required this.profile,
    required this.isDarkMode,
    required this.onToggleDarkMode,
    required this.onProfileUpdated,
    this.onAccountDeleted,
    this.initialSection,
    this.onLanguageChanged,
    super.key,
  });

  final ApiService api;
  final Map<String, dynamic> profile;
  final bool isDarkMode;
  final VoidCallback onToggleDarkMode;
  final ValueChanged<Map<String, dynamic>> onProfileUpdated;
  final Future<void> Function()? onAccountDeleted;
  final String? initialSection;
  final ValueChanged<String>? onLanguageChanged;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late String _postVisibility;
  late String _phonePrivacy;
  late String _emailPrivacy;
  late bool _showOnline;
  late bool _darkMode;
  late Map<String, dynamic> _currentUser;
  bool _uploading = false;

  @override
  void initState() {
    super.initState();
    _postVisibility = widget.profile['post_visibility']?.toString() ?? 'public';
    _phonePrivacy = widget.profile['phone_privacy']?.toString() ?? 'only_me';
    _emailPrivacy = widget.profile['email_privacy']?.toString() ?? 'only_me';
    _showOnline = widget.profile['show_online'] != false;
    _darkMode = widget.isDarkMode;
    _currentUser = {...widget.profile};
    unawaited(_loadCurrentUser());
    if (widget.initialSection != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _openDetail(widget.initialSection!);
      });
    }
  }

  Future<void> _loadCurrentUser() async {
    try {
      final currentUser = await widget.api.getCurrentUser();
      if (mounted) {
        setState(() {
          _currentUser = currentUser;
          _phonePrivacy = currentUser['phone_privacy']?.toString() ?? 'only_me';
          _emailPrivacy = currentUser['email_privacy']?.toString() ?? 'only_me';
        });
        widget.onProfileUpdated(currentUser);
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Could not verify admin access: '
              '${error is ApiException ? error.message : error}',
            ),
          ),
        );
      }
    }
  }

  Future<void> _openDetail(String title, {String? contentTitle}) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) => _SettingsDetailScreen(
          api: widget.api,
          profile: widget.profile,
          title: title,
          contentTitle: contentTitle,
          isDarkMode: widget.isDarkMode,
          onToggleDarkMode: widget.onToggleDarkMode,
          onProfileUpdated: widget.onProfileUpdated,
          onAccountDeleted: widget.onAccountDeleted,
          onLanguageChanged: widget.onLanguageChanged,
        ),
      ),
    );
  }

  Future<void> _editField(String field, String label) async {
    final controller = TextEditingController(
      text: '${widget.profile[field] ?? ''}',
    );
    final value = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Edit $label'),
        content: field == 'full_name'
            ? Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    (int.tryParse(
                                  '${widget.profile['name_change_days_remaining'] ?? ''}',
                                ) ??
                                0) >
                            0
                        ? 'Your Deng Link name can only be changed once every '
                              '30 days. ${widget.profile['name_change_days_remaining']} '
                              'day(s) remain.'
                        : 'Your Deng Link name can only be changed once every '
                              '30 days.',
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: controller,
                    autofocus: true,
                    textCapitalization: TextCapitalization.words,
                    decoration: InputDecoration(labelText: label),
                  ),
                ],
              )
            : TextField(
                controller: controller,
                autofocus: true,
                textCapitalization: field == 'bio' || field == 'status'
                    ? TextCapitalization.sentences
                    : TextCapitalization.none,
                decoration: InputDecoration(labelText: label),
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
    if (value == null) return;
    try {
      final updated = await widget.api.updateMe(
        fullName: field == 'full_name' ? value : null,
        phoneOrEmail: field == 'phone_or_email' ? value : null,
        phone: field == 'phone' && value.isNotEmpty ? value : null,
        email: field == 'email' && value.isNotEmpty ? value : null,
        residence: field == 'residence' ? value : null,
        education: field == 'education' ? value : null,
        workplace: field == 'workplace' ? value : null,
      );
      if (!mounted) return;
      widget.onProfileUpdated(updated);
      setState(() {});
      _showMessage('$label updated.');
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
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
    if (draft == null) return;
    try {
      await widget.api.requestBirthdayChange(
        requestedBirthday: draft.birthday,
        reason: draft.reason,
        attachment: draft.attachment,
        attachmentName: draft.attachmentName,
      );
      if (mounted) {
        _showMessage('Birthday change request sent to the Service Desk.');
      }
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    }
  }

  Future<void> _setPostVisibility(String value) async {
    final previous = _postVisibility;
    setState(() => _postVisibility = value);
    try {
      final updated = await widget.api.updateMe(postVisibility: value);
      if (!mounted) return;
      widget.onProfileUpdated(updated);
    } catch (error) {
      if (!mounted) return;
      setState(() => _postVisibility = previous);
      _showMessage(error is ApiException ? error.message : '$error');
    }
  }

  Future<void> _setOnlineStatus(bool value) async {
    final previous = _showOnline;
    setState(() => _showOnline = value);
    try {
      final updated = await widget.api.updateMe(showOnline: value);
      if (!mounted) return;
      widget.onProfileUpdated(updated);
      _showMessage(
        value ? 'Online status is visible.' : 'Online status hidden.',
      );
    } catch (error) {
      if (!mounted) return;
      setState(() => _showOnline = previous);
      _showMessage(error is ApiException ? error.message : '$error');
    }
  }

  Future<void> _setContactPrivacy(String field, String value) async {
    final previous = field == 'phone_privacy' ? _phonePrivacy : _emailPrivacy;
    setState(() {
      if (field == 'phone_privacy') {
        _phonePrivacy = value;
      } else {
        _emailPrivacy = value;
      }
    });
    try {
      final updated = await widget.api.updateMe(
        phonePrivacy: field == 'phone_privacy' ? value : null,
        emailPrivacy: field == 'email_privacy' ? value : null,
      );
      if (!mounted) return;
      _currentUser.addAll(updated);
      widget.onProfileUpdated(updated);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        if (field == 'phone_privacy') {
          _phonePrivacy = previous;
        } else {
          _emailPrivacy = previous;
        }
      });
      _showMessage(error is ApiException ? error.message : '$error');
    }
  }

  Future<void> _uploadPhoto({required bool cover}) async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.image,
        withData: true,
      );
      if (result == null || result.files.isEmpty) return;
      final file = result.files.single;
      final Uint8List? bytes = file.bytes;
      if (bytes == null) {
        throw const ApiException('Could not read the selected photo.');
      }
      setState(() => _uploading = true);
      final updated = await widget.api.uploadPhotos(
        profilePhoto: cover ? null : bytes,
        profilePhotoName: cover ? null : file.name,
        coverPhoto: cover ? bytes : null,
        coverPhotoName: cover ? file.name : null,
      );
      if (!mounted) return;
      widget.onProfileUpdated(updated);
      _showMessage('${cover ? 'Cover' : 'Profile'} photo updated.');
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  Future<void> _changePassword() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) => _ChangePasswordScreen(api: widget.api),
      ),
    );
  }

  Future<void> _openAdminControls(
    String tab, {
    bool adminResponsibility = false,
  }) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) => _AdminControlsScreen(
          api: widget.api,
          initialTab: tab,
          isDeveloper:
              !adminResponsibility && _hasDeveloperControls(_currentUser),
        ),
      ),
    );
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    return ResponsiveAppFrame(
      child: Scaffold(
        appBar: AppBar(title: const DengLinkBrand(emblemSize: 32)),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                _SettingsGroup(
                  title: 'Your Deng Link Profile',
                  subtitle: 'Manage your personal information.',
                  icon: Icons.account_circle_outlined,
                  children: [
                    _AccountFieldTile(
                      label: 'Deng Link Name',
                      value: widget.profile['full_name'],
                      icon: Icons.person_outline,
                      onTap: () => _editField('full_name', 'Deng Link Name'),
                    ),
                    _AccountFieldTile(
                      label: 'Email / Phone',
                      value: widget.profile['phone_or_email'],
                      icon: Icons.contact_mail_outlined,
                      onTap: () =>
                          _editField('phone_or_email', 'Email / Phone'),
                    ),
                    _AccountFieldTile(
                      label: 'Add / Link Email',
                      value: widget.profile['email'],
                      icon: Icons.alternate_email,
                      onTap: () => _editField('email', 'Email Address'),
                    ),
                    _AccountFieldTile(
                      label: 'Add / Link Phone Number',
                      value: widget.profile['phone'],
                      icon: Icons.phone_outlined,
                      onTap: () => _editField('phone', 'Phone Number'),
                    ),
                    _AccountFieldTile(
                      label: 'Birthday Change Request',
                      value: formatDateDmyValue(widget.profile['dob']),
                      icon: Icons.cake_outlined,
                      onTap: _requestBirthdayChange,
                    ),
                    _AccountFieldTile(
                      label: 'Residence',
                      value: widget.profile['residence'],
                      icon: Icons.home_outlined,
                      onTap: () => _editField('residence', 'Residence'),
                    ),
                    _AccountFieldTile(
                      label: 'Education',
                      value: widget.profile['education'],
                      icon: Icons.school_outlined,
                      onTap: () => _editField('education', 'Education'),
                    ),
                    _AccountFieldTile(
                      label: 'Workplace',
                      value: widget.profile['workplace'],
                      icon: Icons.work_outline,
                      onTap: () => _editField('workplace', 'Workplace'),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                _SettingsGroup(
                  title: 'Sign-in Security',
                  subtitle: 'Protect your account and sign-in details.',
                  icon: Icons.shield_outlined,
                  children: [
                    ListTile(
                      leading: const Icon(Icons.password_outlined),
                      title: const Text('Change Password'),
                      subtitle: const Text(
                        'Use your current password to continue',
                      ),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: _changePassword,
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                _SettingsGroup(
                  title: 'Profile Photos',
                  subtitle: 'Choose the photos people see on your profile.',
                  icon: Icons.photo_library_outlined,
                  children: [
                    ListTile(
                      leading: const Icon(Icons.account_circle_outlined),
                      title: const Text('Profile Picture'),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: _uploading
                          ? null
                          : () => _uploadPhoto(cover: false),
                    ),
                    ListTile(
                      leading: const Icon(Icons.panorama_outlined),
                      title: const Text('Cover Photo'),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: _uploading
                          ? null
                          : () => _uploadPhoto(cover: true),
                    ),
                    if (_uploading) const LinearProgressIndicator(),
                  ],
                ),
                const SizedBox(height: 14),
                _SettingsGroup(
                  title: 'Audience Controls',
                  subtitle: 'Control your audience and how you appear online.',
                  icon: Icons.lock_outline,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
                      child: Text(
                        'Who can see your posts?',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: SegmentedButton<String>(
                        segments: const [
                          ButtonSegment(
                            value: 'public',
                            icon: Icon(Icons.public),
                            label: Text('Public'),
                          ),
                          ButtonSegment(
                            value: 'friends',
                            icon: Icon(Icons.people_outline),
                            label: Text('Friends'),
                          ),
                        ],
                        selected: {_postVisibility},
                        onSelectionChanged: (selection) =>
                            _setPostVisibility(selection.first),
                      ),
                    ),
                    for (final contactPrivacy in [
                      ('Phone Privacy', 'phone_privacy', _phonePrivacy),
                      ('Email Privacy', 'email_privacy', _emailPrivacy),
                    ])
                      ListTile(
                        title: Text(contactPrivacy.$1),
                        trailing: DropdownButton<String>(
                          value: contactPrivacy.$3,
                          items: const [
                            DropdownMenuItem(
                              value: 'only_me',
                              child: Text('Private'),
                            ),
                            DropdownMenuItem(
                              value: 'friends',
                              child: Text('My Friends'),
                            ),
                            DropdownMenuItem(
                              value: 'public',
                              child: Text('Global'),
                            ),
                          ],
                          onChanged: (value) {
                            if (value != null) {
                              unawaited(
                                _setContactPrivacy(contactPrivacy.$2, value),
                              );
                            }
                          },
                        ),
                      ),
                    SwitchListTile(
                      secondary: const Icon(Icons.circle_outlined),
                      title: const Text('Online Status'),
                      subtitle: const Text(
                        'Let friends see when you are online',
                      ),
                      value: _showOnline,
                      onChanged: _setOnlineStatus,
                    ),
                    SwitchListTile(
                      secondary: const Icon(Icons.dark_mode_outlined),
                      title: const Text('Dark Mode'),
                      subtitle: const Text('Use a darker appearance'),
                      value: _darkMode,
                      onChanged: (_) {
                        setState(() => _darkMode = !_darkMode);
                        widget.onToggleDarkMode();
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                _SettingsGroup(
                  title: 'Deng Link Account Hub',
                  subtitle: 'Account ownership, sign-in security and payouts.',
                  icon: Icons.account_circle_outlined,
                  children: [
                    _featureTile(
                      'Account Ownership',
                      Icons.manage_accounts_outlined,
                      contentTitle: 'Account Information & Permissions',
                    ),
                    _featureTile(
                      'Security & Login',
                      Icons.phonelink_lock,
                      contentTitle: 'Authentication & Verification',
                    ),
                    _featureTile(
                      'Link Wallet & Payouts',
                      Icons.account_balance_wallet_outlined,
                    ),
                    _featureTile(
                      'Contact Info',
                      Icons.contact_mail_outlined,
                      contentTitle: 'Contact Info',
                    ),
                    _featureTile(
                      'Saved Login',
                      Icons.remember_me_outlined,
                      contentTitle: 'Saved Login',
                    ),
                    _featureTile(
                      'Security Alerts',
                      Icons.notification_important_outlined,
                      contentTitle: 'Security Alerts',
                    ),
                    _featureTile(
                      'Secure Storage',
                      Icons.lock_clock_outlined,
                      contentTitle: 'Secure Storage',
                    ),
                    _featureTile(
                      'Where You’re Logged In',
                      Icons.devices_outlined,
                      contentTitle: 'Where You’re Logged In',
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                _SettingsGroup(
                  title: 'Feed & Stream Preferences',
                  subtitle: 'Shape your Link Stream and everyday experience.',
                  icon: Icons.dynamic_feed_outlined,
                  children: [
                    _featureTile(
                      'Link Stream Controls',
                      Icons.dynamic_feed_outlined,
                      contentTitle: 'Posts, Stories, Pages & Reels',
                    ),
                    _featureTile(
                      'Alerts & Sounds',
                      Icons.notifications_outlined,
                      contentTitle: 'Notifications',
                    ),
                    _featureTile(
                      'Language & South Sudanese Keyboard',
                      Icons.language,
                      contentTitle: 'Language & Region',
                    ),
                    _featureTile(
                      'Theme & Display',
                      Icons.palette_outlined,
                      contentTitle: 'Preferences',
                    ),
                    _featureTile(
                      'Media Gallery',
                      Icons.photo_library_outlined,
                      contentTitle: 'Media Gallery',
                    ),
                    _featureTile('Media', Icons.perm_media_outlined),
                    _featureTile(
                      'Accessibility',
                      Icons.accessibility_new,
                      contentTitle: 'Accessibility',
                    ),
                    _featureTile('Browser', Icons.public_outlined),
                    _featureTile('History', Icons.history),
                  ],
                ),
                const SizedBox(height: 14),
                _SettingsGroup(
                  title: 'Audience & Shield',
                  subtitle:
                      'Choose who sees, replies to and shares your posts.',
                  icon: Icons.shield_outlined,
                  children: [
                    _featureTile(
                      'Profile Shield',
                      Icons.lock_outline,
                      contentTitle: 'Profile Details & Locking',
                    ),
                    _featureTile(
                      'Connections & Blocking',
                      Icons.block,
                      contentTitle: 'Blocked Users',
                    ),
                    _featureTile(
                      'Active Status',
                      Icons.circle_outlined,
                      contentTitle: 'Privacy Checkup',
                    ),
                    _featureTile(
                      'Who Can Reply & Spread',
                      Icons.forum_rounded,
                      contentTitle: 'Followers & Public Content',
                    ),
                    _featureTile(
                      'Profile & Tagging',
                      Icons.sell_outlined,
                      contentTitle: 'Profile & Tagging',
                    ),
                    _featureTile(
                      'Device Requests',
                      Icons.devices_other,
                      contentTitle: 'Device Requests',
                    ),
                    _featureTile(
                      'Time Management',
                      Icons.timer_outlined,
                      contentTitle: 'Time Management',
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                _SettingsGroup(
                  title: 'Creator & Partner Studio',
                  subtitle: 'Tools for creators, local partners and identity.',
                  icon: Icons.auto_awesome_outlined,
                  children: [
                    _featureTile(
                      'Creator Display',
                      Icons.insights_outlined,
                      contentTitle: 'Dashboards',
                    ),
                    _featureTile(
                      'Sponsored & Local Ads',
                      Icons.ads_click,
                      contentTitle: 'Ad Preferences',
                    ),
                    _featureTile(
                      'Verification Badge',
                      Icons.verified_outlined,
                      contentTitle: 'Verify User with Blue Tick',
                    ),
                    _featureTile(
                      'Professional Mode',
                      Icons.auto_graph_outlined,
                      contentTitle: 'Professional Mode',
                    ),
                    _featureTile(
                      'Family Center',
                      Icons.family_restroom,
                      contentTitle: 'Family Center',
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                _SettingsGroup(
                  title: 'Deng Link Charter & Help',
                  subtitle: 'Get support and review our community commitments.',
                  icon: Icons.policy_outlined,
                  children: [
                    _featureTile('Help Desk', Icons.support_agent_rounded),
                    _featureTile(
                      'Community Charter',
                      Icons.gavel,
                      contentTitle: 'Community Standards & Violations',
                    ),
                    _featureTile(
                      'Privacy & Security Ledger',
                      Icons.privacy_tip_outlined,
                      contentTitle: 'Privacy Policy',
                    ),
                    _featureTile(
                      'Data Export & Account Deletion',
                      Icons.manage_accounts_outlined,
                    ),
                    _featureTile(
                      'Terms of Service',
                      Icons.description_outlined,
                      contentTitle: 'Terms of Service',
                    ),
                    _featureTile(
                      'Deng Link Policy',
                      Icons.policy_outlined,
                      contentTitle: 'Deng Link Policy',
                    ),
                    _featureTile(
                      'Report Content / Violation',
                      Icons.flag_outlined,
                      contentTitle: 'Report Content / Violation',
                    ),
                    _featureTile('About Deng Link', Icons.info_outline),
                  ],
                ),
                if (_hasAdminControls(_currentUser))
                  _SettingsGroup(
                    title: 'Admin Responsibilities',
                    subtitle: 'Admin tools are limited to these six duties.',
                    icon: Icons.admin_panel_settings_outlined,
                    children: [
                      for (final duty in const [
                        ('Live broadcast moderation', 'live_moderation'),
                        ('Content & Link Hub moderation', 'content_moderation'),
                        ('Account & birthday approvals', 'approvals'),
                        ('User sanctions', 'sanctions'),
                        (
                          'Verification & role assignment (Moderators/badges only)',
                          'verification',
                        ),
                        ('Global alerts', 'alerts'),
                      ])
                        ListTile(
                          leading: const Icon(Icons.chevron_right),
                          title: Text(duty.$1),
                          onTap: () => _openAdminControls(
                            duty.$2,
                            adminResponsibility: true,
                          ),
                        ),
                      ListTile(
                        leading: const Icon(Icons.receipt_long_outlined),
                        title: const Text('Verification payment approvals'),
                        subtitle: const Text(
                          'Review subscription references and confirm receipts.',
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => Navigator.of(context).push<void>(
                          MaterialPageRoute(
                            builder: (context) =>
                                _VerificationPaymentsAdminScreen(
                                  api: widget.api,
                                ),
                          ),
                        ),
                      ),
                      ListTile(
                        leading: const Icon(
                          Icons.account_balance_wallet_outlined,
                        ),
                        title: const Text('Wallet payout approvals'),
                        subtitle: const Text(
                          'Review bank and mobile-money withdrawal requests.',
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => Navigator.of(context).push<void>(
                          MaterialPageRoute(
                            builder: (context) =>
                                _WalletPayoutAdminScreen(api: widget.api),
                          ),
                        ),
                      ),
                    ],
                  ),
                if (_hasDeveloperControls(_currentUser))
                  _SettingsGroup(
                    title: 'Developer Controls',
                    subtitle: 'Developer access to all Deng Link controls.',
                    icon: Icons.admin_panel_settings_outlined,
                    children: [
                      ListTile(
                        leading: const Icon(Icons.payments_outlined),
                        title: const Text('Blue Tick Subscription Pricing'),
                        subtitle: const Text(
                          'Set annual prices and secure checkout links.',
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () =>
                            _openDetail('Verification Subscription Pricing'),
                      ),
                      ListTile(
                        leading: const Icon(Icons.manage_accounts_outlined),
                        title: const Text('Admin Management'),
                        subtitle: const Text(
                          'Promote or remove admins and review the Admin Roles guide.',
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _openAdminControls('admin_management'),
                      ),
                      ListTile(
                        leading: const Icon(Icons.people_alt_outlined),
                        title: const Text('Manage Users & Roles'),
                        subtitle: const Text(
                          'View all accounts and grant or revoke Admin / Blue Tick.',
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _openAdminControls('users'),
                      ),
                      ListTile(
                        leading: const Icon(Icons.receipt_long_outlined),
                        title: const Text('Audit & Compliance'),
                        subtitle: const Text(
                          'Inspect chats, deleted media, and admin audit log.',
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _openAdminControls('audit'),
                      ),
                      ListTile(
                        leading: const Icon(Icons.verified_outlined),
                        title: const Text('Blue Tick Requests'),
                        subtitle: const Text(
                          'Approve or decline verification requests.',
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _openAdminControls('verification'),
                      ),
                      ListTile(
                        leading: const Icon(Icons.system_update_alt_outlined),
                        title: const Text('Edit About & Version Info'),
                        subtitle: const Text(
                          'Update the live app version, release notes, and About text.',
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => Navigator.of(context).push<void>(
                          MaterialPageRoute(
                            builder: (context) =>
                                _EditAppInfoScreen(api: widget.api),
                          ),
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _featureTile(String title, IconData icon, {String? contentTitle}) {
    return ListTile(
      leading: Icon(icon),
      title: Text(title),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => _openDetail(title, contentTitle: contentTitle),
    );
  }
}

bool _hasDeveloperControls(Map<String, dynamic> profile) =>
    profile['is_founder'] == true && profile['role'] == 'founder';

bool _hasAdminControls(Map<String, dynamic> profile) =>
    _hasDeveloperControls(profile) || profile['is_admin'] == true;

class _ChangePasswordScreen extends StatefulWidget {
  const _ChangePasswordScreen({required this.api});

  final ApiService api;

  @override
  State<_ChangePasswordScreen> createState() => _ChangePasswordScreenState();
}

class _ChangePasswordScreenState extends State<_ChangePasswordScreen> {
  final _formKey = GlobalKey<FormState>();
  final _currentPassword = TextEditingController();
  final _newPassword = TextEditingController();
  final _confirmPassword = TextEditingController();
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _currentPassword.dispose();
    _newPassword.dispose();
    _confirmPassword.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.api.updateMe(
        currentPassword: _currentPassword.text,
        password: _newPassword.text,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Password updated successfully.')),
        );
        Navigator.pop(context);
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error is ApiException ? error.message : '$error';
          _saving = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ResponsiveAppFrame(
      child: Scaffold(
        appBar: AppBar(title: const Text('Change Password')),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Form(
              key: _formKey,
              child: ListView(
                padding: const EdgeInsets.all(20),
                children: [
                  const Text(
                    'Choose a strong password you have not used before.',
                  ),
                  const SizedBox(height: 18),
                  _passwordField(
                    _currentPassword,
                    'Current Password',
                    validator: (value) => value == null || value.isEmpty
                        ? 'Enter your current password.'
                        : null,
                  ),
                  _passwordField(
                    _newPassword,
                    'New Password',
                    validator: (value) => value == null || value.length < 8
                        ? 'Use at least 8 characters.'
                        : null,
                  ),
                  _passwordField(
                    _confirmPassword,
                    'Confirm New Password',
                    validator: (value) => value != _newPassword.text
                        ? 'Passwords do not match.'
                        : null,
                  ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Text(
                        _error!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ),
                  FilledButton(
                    onPressed: _saving ? null : _save,
                    child: _saving
                        ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('Update Password'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _passwordField(
    TextEditingController controller,
    String label, {
    required String? Function(String?) validator,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: TextFormField(
        controller: controller,
        obscureText: true,
        validator: validator,
        decoration: InputDecoration(labelText: label),
      ),
    );
  }
}

class _AccountFieldTile extends StatelessWidget {
  const _AccountFieldTile({
    required this.label,
    required this.value,
    required this.icon,
    required this.onTap,
  });

  final String label;
  final dynamic value;
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: Icon(icon),
      title: Text(label),
      subtitle: Text(
        value == null || '$value'.isEmpty ? 'Not added' : '$value',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: onTap,
    );
  }
}

class _SettingsGroup extends StatelessWidget {
  const _SettingsGroup({
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.children,
  });

  final String title;
  final String subtitle;
  final IconData icon;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: EdgeInsets.zero,
      elevation: 1,
      child: Column(
        children: [
          ListTile(
            leading: CircleAvatar(
              backgroundColor: Theme.of(context).colorScheme.primaryContainer,
              child: Icon(icon, color: Theme.of(context).colorScheme.primary),
            ),
            title: Text(
              title,
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
            subtitle: Text(subtitle),
          ),
          const Divider(height: 1),
          ...children,
        ],
      ),
    );
  }
}

class _SettingsDetailScreen extends StatefulWidget {
  const _SettingsDetailScreen({
    required this.api,
    required this.profile,
    required this.title,
    this.contentTitle,
    required this.isDarkMode,
    required this.onToggleDarkMode,
    required this.onProfileUpdated,
    this.onLanguageChanged,
    this.onAccountDeleted,
  });

  final ApiService api;
  final Map<String, dynamic> profile;
  final String title;
  final String? contentTitle;
  final bool isDarkMode;
  final VoidCallback onToggleDarkMode;
  final ValueChanged<Map<String, dynamic>> onProfileUpdated;
  final ValueChanged<String>? onLanguageChanged;
  final Future<void> Function()? onAccountDeleted;

  @override
  State<_SettingsDetailScreen> createState() => _SettingsDetailScreenState();
}

class _SettingsDetailScreenState extends State<_SettingsDetailScreen> {
  String get _contentTitle => widget.contentTitle ?? widget.title;

  Map<String, dynamic> _settings = {};
  bool _loading = true;
  bool _saving = false;
  String? _error;
  Future<List<Map<String, dynamic>>>? _securityAlertsFuture;
  Future<List<Map<String, dynamic>>>? _blockedUsersFuture;
  Future<Map<String, String>>? _appInfoFuture;

  @override
  void initState() {
    super.initState();
    if (_needsSettings()) {
      _loadSettings();
    } else {
      _loading = false;
    }
    if (_contentTitle == 'Security Alerts') {
      _securityAlertsFuture = widget.api.getSecurityAlerts();
    }
    if (_contentTitle == 'Blocked Users') {
      _blockedUsersFuture = widget.api.getBlockedUsers();
    }
    if (_contentTitle == 'About Deng Link' ||
        _contentTitle == 'Terms of Service' ||
        _contentTitle == 'Privacy Policy') {
      _loadAppInfo();
    }
  }

  void _loadAppInfo() {
    final cached = widget.api.cachedAppVersion;
    _appInfoFuture = cached == null
        ? widget.api.getAppVersion()
        : Future.value(cached);
    if (cached == null) return;
    unawaited(
      widget.api
          .getAppVersion()
          .then<void>((info) {
            if (mounted) setState(() => _appInfoFuture = Future.value(info));
          })
          .catchError((Object error) {
            debugPrint('Could not refresh app information: $error');
          }),
    );
  }

  bool _needsSettings() =>
      !_isPolicy(_contentTitle) &&
      !{
        'Link Wallet & Payouts',
        'Help Desk',
        'About Deng Link',
        'Data Export & Account Deletion',
        'Report Content / Violation',
        'Where You’re Logged In',
        'Device Requests',
        'History',
        'Verify User with Blue Tick',
        'Contact Info',
        'Change Password',
        'Media Gallery',
        'Dashboards',
      }.contains(_contentTitle);

  Future<void> _loadSettings() async {
    try {
      final settings = await widget.api.getUserSettings();
      if (!mounted) return;
      setState(() {
        _settings = settings;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error is ApiException ? error.message : '$error';
        _loading = false;
      });
    }
  }

  Future<void> _save(String key, dynamic value) async {
    final previous = _settings[key];
    setState(() {
      _settings[key] = value;
      _saving = true;
      _error = null;
    });
    try {
      final saved = await widget.api.updateUserSettings({key: value});
      if (mounted) setState(() => _settings.addAll(saved));
    } catch (error) {
      if (!mounted) return;
      setState(() {
        if (previous == null) {
          _settings.remove(key);
        } else {
          _settings[key] = previous;
        }
        _error = error is ApiException ? error.message : '$error';
      });
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _message(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    return ResponsiveAppFrame(
      child: Scaffold(
        appBar: AppBar(
          title: Text(
            _contentTitle == 'Help Desk'
                ? 'Deng Link Service Desk'
                : widget.title,
          ),
        ),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : _error != null && _settings.isEmpty
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(_error!, textAlign: TextAlign.center),
                ),
              )
            : _buildContent(),
      ),
    );
  }

  Widget _buildContent() {
    if (_isPolicy(_contentTitle)) return _buildPolicy();
    if (_contentTitle == 'Link Wallet & Payouts') {
      return _WalletView(api: widget.api);
    }
    if (_contentTitle == 'Help Desk') {
      return _HelpDeskView(api: widget.api);
    }
    if (_contentTitle == 'About Deng Link') {
      return _buildAboutDengLink();
    }
    if (_contentTitle == 'Data Export & Account Deletion') {
      return _AccountPrivacyView(
        api: widget.api,
        onAccountDeleted: widget.onAccountDeleted,
      );
    }
    if (_contentTitle == 'Report Content / Violation') {
      return _ReportContentScreen(api: widget.api, showAppBar: false);
    }
    if (_contentTitle == 'Where You’re Logged In' ||
        _contentTitle == 'Device Requests') {
      return _buildSessions();
    }
    if (_contentTitle == 'History') return _buildHistory();
    if (_contentTitle == 'Security Alerts') return _buildSecurityAlerts();
    if (_contentTitle == 'Verify User with Blue Tick') {
      return _buildVerification();
    }
    if (_contentTitle == 'Verification Subscription Pricing') {
      return _VerificationSubscriptionAdminScreen(api: widget.api);
    }
    if (_contentTitle == 'Contact Info') return _buildContactInfo();
    if (_contentTitle == 'Languages' || _contentTitle == 'Language & Region') {
      return _buildLanguage();
    }
    if (_contentTitle == 'Time Management') return _buildTimeManagement();
    if (_contentTitle == 'Blocked Users') return _buildBlockingList();
    if (_contentTitle == 'Change Password') {
      return Center(
        child: FilledButton.icon(
          onPressed: () => Navigator.of(context).push<void>(
            MaterialPageRoute(
              builder: (context) => _ChangePasswordScreen(api: widget.api),
            ),
          ),
          icon: const Icon(Icons.password),
          label: const Text('Change Password'),
        ),
      );
    }
    if (_contentTitle == 'Media Gallery') return _buildMediaGallery();
    if (_contentTitle == 'Dashboards') return _buildCreatorMetrics();

    final options = _optionsFor(_contentTitle);
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        if (_saving) const LinearProgressIndicator(),
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 4, 4, 14),
          child: Text(
            _descriptionFor(_contentTitle),
            style: Theme.of(context).textTheme.bodyLarge,
          ),
        ),
        for (final option in options)
          SwitchListTile(
            title: Text(option.$1),
            subtitle: Text(option.$3),
            value: _settings[option.$2] is bool
                ? _settings[option.$2] as bool
                : option.$4,
            onChanged: _saving ? null : (value) => _save(option.$2, value),
          ),
        if (_contentTitle == 'Preferences' && widget.isDarkMode)
          const ListTile(
            leading: Icon(Icons.dark_mode_outlined),
            title: Text('Dark Mode'),
            subtitle: Text('Dark appearance is currently enabled.'),
          ),
        if (_contentTitle == 'Preferences' && !widget.isDarkMode)
          ListTile(
            leading: const Icon(Icons.dark_mode_outlined),
            title: const Text('Dark Mode'),
            subtitle: const Text('Use a darker appearance'),
            trailing: Switch(
              value: widget.isDarkMode,
              onChanged: (_) => widget.onToggleDarkMode(),
            ),
          ),
        if (_contentTitle == 'Account Information & Permissions')
          ListTile(
            leading: const Icon(Icons.manage_accounts_outlined),
            title: const Text('Review account information'),
            subtitle: Text(
              '${widget.profile['full_name'] ?? ''} • '
              '${widget.profile['phone_or_email'] ?? ''}',
            ),
          ),
        if (_contentTitle == 'Family Center')
          const ListTile(
            leading: Icon(Icons.family_restroom),
            title: Text('Family Center'),
            subtitle: Text(
              'Family supervision tools are not currently connected to an '
              'adult or guardian account.',
            ),
          ),
      ],
    );
  }

  List<(String, String, String, bool)> _optionsFor(String title) {
    switch (title) {
      case 'Authentication & Verification':
        return [
          (
            'Two-factor authentication',
            'two_factor_enabled',
            'Add a second step when signing in.',
            false,
          ),
        ];
      case 'Saved Login':
        return [
          (
            'Save login on this device',
            'saved_login',
            'Keep this device available for quicker sign-in.',
            false,
          ),
        ];
      case 'Security Alerts':
        return [
          (
            'Login alerts',
            'security_alerts',
            'Notify you about sign-ins that may be unfamiliar.',
            true,
          ),
        ];
      case 'Secure Storage':
        return [
          (
            'Use secure storage',
            'secure_storage',
            'Passwords are stored as salted bcrypt hashes, not readable text. '
                'Account details are access-controlled and are not shown publicly '
                'unless you choose to share them. Deng Link does not collect or '
                'store payment-card details.',
            true,
          ),
        ];
      case 'Profile Details & Locking':
      case 'Privacy Checkup':
        return [
          (
            'Lock your profile',
            'profile_locked',
            'Limit profile details to people you approve.',
            false,
          ),
          (
            'Allow profile tagging',
            'profile_tagging',
            'Let others tag you in posts and photos.',
            true,
          ),
          (
            'Show active status',
            'active_status',
            'Let connections see when you are online.',
            true,
          ),
        ];
      case 'Profile & Tagging':
        return [
          (
            'Allow profile tagging',
            'profile_tagging',
            'Let others tag you in posts and photos.',
            true,
          ),
          (
            'Lock your profile',
            'profile_locked',
            'Limit profile details to people you approve.',
            false,
          ),
        ];
      case 'Posts, Stories, Pages & Reels':
        return [
          (
            'Public posts',
            'posts_audience',
            'Allow posts to be viewed by everyone.',
            true,
          ),
          (
            'Public stories',
            'stories_audience',
            'Allow stories to be viewed by everyone.',
            true,
          ),
          (
            'Public pages',
            'pages_audience',
            'Allow pages to be viewed by everyone.',
            true,
          ),
          (
            'Public reels',
            'reels_audience',
            'Allow reels to be viewed by everyone.',
            true,
          ),
        ];
      case 'Followers & Public Content':
        return [
          (
            'Public followers',
            'followers_public',
            'Allow people to follow your public updates.',
            true,
          ),
        ];
      case 'Notifications':
        return [
          (
            'Push and in-app notifications',
            'notifications_enabled',
            'Receive updates about connections and activity.',
            true,
          ),
          (
            'Security alerts',
            'security_alerts',
            'Receive alerts about sign-in activity.',
            true,
          ),
        ];
      case 'Media':
        return [
          (
            'Autoplay videos',
            'media_autoplay',
            'Play videos automatically while browsing.',
            true,
          ),
          (
            'Data saver',
            'data_saver',
            'Reduce media data usage on mobile connections.',
            false,
          ),
        ];
      case 'Accessibility':
        return [
          (
            'Larger text',
            'large_text',
            'Use a larger text scale in supported views.',
            false,
          ),
          (
            'Reduce motion',
            'reduced_motion',
            'Reduce animated transitions where supported.',
            false,
          ),
        ];
      case 'Professional Mode':
        return [
          (
            'Professional mode',
            'professional_mode',
            'Enable creator-facing tools and insights.',
            false,
          ),
        ];
      case 'Ad Preferences':
        return [
          (
            'Personalized ads',
            'ad_personalization',
            'Allow relevant ads based on your activity.',
            false,
          ),
        ];
      case 'Browser':
        return [
          (
            'Save browser history',
            'browser_history',
            'Keep activity history for browsing in Deng Link.',
            true,
          ),
        ];
      case 'Family Center':
        return [
          (
            'Family Center',
            'family_center',
            'Enable family safety tools when a guardian is linked.',
            false,
          ),
        ];
      default:
        return [
          (
            'Show active status',
            'active_status',
            'Let connections see when you are online.',
            true,
          ),
          (
            'Login alerts',
            'security_alerts',
            'Notify you about unfamiliar sign-ins.',
            true,
          ),
        ];
    }
  }

  String _descriptionFor(String title) {
    return switch (title) {
      'Authentication & Verification' =>
        'Add another layer of protection to account sign-ins.',
      'Privacy Checkup' => 'Review who can see your profile and contact you.',
      'Profile Details & Locking' =>
        'Choose how much of your profile is visible to others.',
      'Device Requests' =>
        'Review active devices and revoke sessions you do not recognize.',
      'Media Gallery' => 'Manage the photos associated with your profile.',
      _ => 'Choose the controls that work best for your account.',
    };
  }

  bool _isPolicy(String title) => const {
    'Terms of Service',
    'Privacy Policy',
    'Deng Link Policy',
    'Community Standards & Violations',
  }.contains(title);

  Widget _buildPolicy() {
    final (heading, paragraphs) = switch (_contentTitle) {
      'Terms of Service' => (
        'Terms of Service',
        [
          'Effective version 1.0. Use Deng Link only where you may lawfully '
              'access it and provide account information that is accurate and '
              'kept up to date. You are responsible for protecting your password '
              'and for activity performed through your account.',
          'You keep ownership of content you create. By sharing content, you '
              'allow Deng Link to host, store, display, and transmit it as needed '
              'to provide the features you choose. Your audience settings control '
              'who can see eligible posts; recipients may retain or share content '
              'they can access.',
          'Do not impersonate others, harass or threaten people, violate privacy '
              'or intellectual-property rights, distribute unlawful or deceptive '
              'material, send spam or malware, or attempt to access accounts or '
              'systems without authorization.',
          'Deng Link may review reports, remove content, limit features, or '
              'suspend accounts when reasonably needed to enforce these terms, '
              'protect members, or comply with law. You may contact the Help Desk '
              'to ask about an account or moderation decision.',
          'Features may change or become temporarily unavailable. Deng Link is '
              'provided subject to applicable law; to the extent permitted by '
              'law, no uninterrupted-service guarantee is made. You may stop '
              'using the service and request account deletion from Data Export & '
              'Account Deletion. Some records may need to be retained where '
              'required for safety, security, or legal obligations.',
          'These terms may be updated as the service changes. The current version '
              'is shown here. Questions can be sent through the Deng Link Service Desk.',
        ],
      ),
      'Privacy Policy' => (
        'Privacy Policy',
        [
          'Effective version 1.0. Deng Link processes account and contact details, '
              'profile fields and photos, posts and other content, messages, '
              'reactions, connections, settings, support requests, reports, '
              'wallet transactions and payout details, and login, security, and '
              'administrative records. Information is collected when you use the '
              'app or submit it to a feature.',
          'We use this information to create and secure accounts, provide chat, '
              'feeds, calls, support and wallet features, remember your choices, '
              'deliver notifications, prevent abuse, investigate reports, and '
              'meet applicable legal obligations. Passwords are stored as salted '
              'bcrypt hashes rather than readable text. Deng Link does not '
              'collect or store payment-card details.',
          'Profile fields and posts may be visible according to their audience '
              'settings. Messages are sent to their intended participants. '
              'Audience controls cannot prevent recipients from making their '
              'own copies of information they can access. Do not post details '
              'you do not want those recipients to see.',
          'Deng Link may share information with service providers that help '
              'operate hosting, communications, or storage; with authorized '
              'personnel handling safety and support; or when disclosure is '
              'necessary to protect people, the service, or comply with law. '
              'We do not display private contact details publicly unless you '
              'choose to include them in content.',
          'We retain information while needed to provide the service and for '
              'security, safety, dispute-resolution, and legal purposes. Deleting '
              'your account removes account-linked content and records covered by '
              'the deletion flow; limited records may remain where required or '
              'reasonably necessary for those purposes. Message timers and delete '
              'controls affect chat visibility and do not guarantee immediate '
              'erasure from backups or records required for review.',
          'You can review and download account information using Data Export & '
              'Account Deletion, update profile and audience settings, revoke '
              'sessions, or request permanent account deletion after password '
              'confirmation. Access to information is limited by account '
              'permissions. No online transmission or storage method can be '
              'guaranteed completely secure.',
          'For privacy questions or requests, contact the Deng Link Service '
              'Desk through Help Desk. This policy '
              'may be updated when practices or features change; the current '
              'version is shown here.',
        ],
      ),
      'Deng Link Policy' => (
        'Deng Link Policy',
        [
          'Respect the privacy, safety, and intellectual property rights of '
              'other members.',
          'Do not spam, impersonate others, distribute malware, or attempt '
              'unauthorized access to Deng Link systems.',
          'Policy violations may lead to content removal, account restrictions, '
              'or suspension.',
        ],
      ),
      _ => (
        'Community Standards & Violations',
        [
          'Keep Deng Link safe: do not post credible threats, harassment, '
              'exploitation, hate-based abuse, or private information without consent.',
          'Do not share fraudulent, deceptive, or unlawful content. Repeated or '
              'serious violations may result in account suspension.',
          'Use the reporting flow to send content for review. Reports are '
              'stored for the Deng Link safety team.',
        ],
      ),
    };
    final remoteField = switch (_contentTitle) {
      'Privacy Policy' => 'privacy_policy_text',
      'Terms of Service' => 'terms_text',
      _ => null,
    };
    return FutureBuilder<Map<String, String>>(
      future: _appInfoFuture,
      builder: (context, snapshot) {
        final remoteText = remoteField == null
            ? null
            : snapshot.data?[remoteField] ??
                  widget.api.cachedAppVersion?[remoteField];
        final displayedParagraphs =
            remoteText == null || remoteText.trim().isEmpty
            ? paragraphs
            : [remoteText];
        return ListView(
          padding: const EdgeInsets.all(20),
          children: [
            _VerificationSubscriptionPanel(api: widget.api),
            Icon(
              _contentTitle == 'Community Standards & Violations'
                  ? Icons.gavel
                  : Icons.policy_outlined,
              size: 40,
              color: const Color(0xFFF59E0B),
            ),
            const SizedBox(height: 12),
            Text(
              heading,
              style: Theme.of(context).textTheme.headlineSmall
                  ?.copyWith(fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 12),
            for (final paragraph in displayedParagraphs)
              Padding(
                padding: const EdgeInsets.only(bottom: 14),
                child: Text(
                  paragraph,
                  style: Theme.of(context).textTheme.bodyLarge,
                ),
              ),
            if (_contentTitle == 'Community Standards & Violations')
              FilledButton.icon(
                onPressed: () => Navigator.of(context).push<void>(
                  MaterialPageRoute(
                    builder: (context) => _ReportContentScreen(api: widget.api),
                  ),
                ),
                icon: const Icon(Icons.flag_outlined),
                label: const Text('Report Content / Violation'),
              ),
          ],
        );
      },
    );
  }

  Widget _buildVerification() {
    final isVerified = widget.profile['is_verified'] == true;
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        Icon(
          isVerified ? Icons.verified : Icons.verified_outlined,
          size: 48,
          color: const Color(0xFF1877F2),
        ),
        const SizedBox(height: 14),
        Text(
          isVerified ? 'Your account is verified' : 'Request a blue badge',
          style: Theme.of(context).textTheme.titleLarge
              ?.copyWith(fontWeight: FontWeight.w800),
        ),
        const SizedBox(height: 8),
        Text(
          isVerified
              ? 'The blue check appears beside your name on your profile and posts.'
              : 'Submit a request for review. Verification is granted by '
                    'Deng Link after review; submitting does not activate a badge.',
        ),
        const SizedBox(height: 16),
        _VerificationSubscriptionPanel(api: widget.api),
        if (!isVerified) ...[
          const SizedBox(height: 18),
          FilledButton(
            onPressed: _requestVerification,
            child: const Text('Request Verification'),
          ),
        ],
      ],
    );
  }

  Future<void> _requestVerification() async {
    final controller = TextEditingController();
    final reason = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Verification request'),
        content: TextField(
          controller: controller,
          minLines: 3,
          maxLines: 5,
          decoration: const InputDecoration(
            labelText: 'Why should this account be verified?',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('Submit'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (reason == null) return;
    if (reason.length < 10) {
      _message('Add at least 10 characters so the request can be reviewed.');
      return;
    }
    try {
      final response = await widget.api.requestVerification(reason);
      if (mounted) {
        _message(
          response['status'] == 'approved'
              ? 'This account is already verified.'
              : 'Verification request submitted for review.',
        );
      }
    } catch (error) {
      if (mounted) {
        _message(error is ApiException ? error.message : '$error');
      }
    }
  }

  Widget _buildContactInfo() {
    return ListView(
      children: [
        _AccountFieldTile(
          label: 'Name',
          value: widget.profile['full_name'],
          icon: Icons.person_outline,
          onTap: () => _editContactField('full_name', 'Name'),
        ),
        _AccountFieldTile(
          label: 'Phone or email',
          value: widget.profile['phone_or_email'],
          icon: Icons.contact_mail_outlined,
          onTap: () => _editContactField('phone_or_email', 'Phone or email'),
        ),
      ],
    );
  }

  Future<void> _editContactField(String field, String label) async {
    final controller = TextEditingController(
      text: '${widget.profile[field] ?? ''}',
    );
    final value = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Edit $label'),
        content: TextField(
          controller: controller,
          autofocus: true,
          textCapitalization: field == 'full_name'
              ? TextCapitalization.words
              : field == 'bio' || field == 'status'
              ? TextCapitalization.sentences
              : TextCapitalization.none,
          decoration: InputDecoration(labelText: label),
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
      final updated = await widget.api.updateMe(
        fullName: field == 'full_name' ? value : null,
        phoneOrEmail: field == 'phone_or_email' ? value : null,
      );
      if (mounted) {
        widget.onProfileUpdated(updated);
        _message('$label updated.');
      }
    } catch (error) {
      if (mounted) _message(error is ApiException ? error.message : '$error');
    }
  }

  Widget _buildLanguage() {
    const legacyNames = {
      'Arabic': 'Arabic (العربية)',
      'Bari': 'Bari (Kutuk na Bari)',
      'Dinka': 'Dinka (Thuɔŋjäŋ / Thong Muonyjang)',
      'Nuer': 'Nuer (Thok Naath)',
      'Swahili': 'Kiswahili',
    };
    final storedLanguage = _settings['language']?.toString() ?? 'English';
    final normalizedLanguage = legacyNames[storedLanguage] ?? storedLanguage;
    final selected = DengLinkLanguages.all.contains(normalizedLanguage)
        ? normalizedLanguage
        : 'English';
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        const Text('Choose your preferred app language.'),
        const SizedBox(height: 12),
        for (final language in DengLinkLanguages.all)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(language),
            trailing: language == selected
                ? const Icon(Icons.check, color: Color(0xFFF59E0B))
                : null,
            onTap: () {
              widget.onLanguageChanged?.call(language);
              unawaited(_save('language', language));
            },
          ),
        const ListTile(
          contentPadding: EdgeInsets.zero,
          leading: Icon(Icons.public),
          title: Text('Region'),
          subtitle: Text('South Sudan'),
        ),
      ],
    );
  }

  Widget _buildTimeManagement() {
    final minutes = (_settings['daily_limit_minutes'] as num?)?.toInt() ?? 120;
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        const Text('Set a daily reminder for your time in the app.'),
        const SizedBox(height: 14),
        Text('Daily reminder: $minutes minutes'),
        Slider(
          value: minutes.toDouble().clamp(15, 360),
          min: 15,
          max: 360,
          divisions: 23,
          label: '$minutes min',
          onChanged: (value) => setState(() {
            _settings['daily_limit_minutes'] = value.round();
          }),
          onChangeEnd: (value) => _save('daily_limit_minutes', value.round()),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Break reminders'),
          subtitle: const Text('Remind me to take a break while browsing.'),
          value: _settings['break_reminders'] as bool? ?? false,
          onChanged: (value) => _save('break_reminders', value),
        ),
      ],
    );
  }

  Widget _buildSessions() {
    return FutureBuilder<List<Map<String, dynamic>>>(
      future: widget.api.getSessions(),
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Text(
                snapshot.error is ApiException
                    ? (snapshot.error! as ApiException).message
                    : 'Could not load active sessions.',
              ),
            ),
          );
        }
        if (!snapshot.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        final sessions = snapshot.data!;
        if (sessions.isEmpty) {
          return const Center(child: Text('No active sessions found.'));
        }
        return ListView(
          padding: const EdgeInsets.all(12),
          children: [
            const Padding(
              padding: EdgeInsets.all(8),
              child: Text(
                'Review devices signed into your account. Revoke any session '
                'you do not recognize.',
              ),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                onPressed:
                    sessions.any((session) => session['is_current'] != true)
                    ? _revokeOtherSessions
                    : null,
                icon: const Icon(Icons.logout),
                label: const Text('Log Out Other Devices'),
              ),
            ),
            for (final session in sessions)
              Card(
                child: ListTile(
                  leading: const Icon(Icons.devices_outlined),
                  title: Text(
                    '${session['device_label'] ?? 'Device'}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    '${session['device_platform'] ?? 'unknown'}'
                    '${session['ip_or_location'] == null ? '' : ' · ${session['ip_or_location']}'}'
                    '\nLast active ${session['last_active_at'] ?? session['created_at'] ?? ''}'
                    '${session['is_current'] == true ? ' • This device' : ''}',
                  ),
                  trailing: IconButton(
                    tooltip: session['is_current'] == true
                        ? 'Current device'
                        : 'Revoke device',
                    icon: const Icon(Icons.logout),
                    onPressed: session['is_current'] == true
                        ? null
                        : () => _revokeSession('${session['session_id']}'),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Future<void> _revokeSession(String sessionId) async {
    try {
      await widget.api.revokeSession(sessionId);
      if (!mounted) return;
      _message('Device session revoked.');
      setState(() {});
    } catch (error) {
      if (mounted) _message(error is ApiException ? error.message : '$error');
    }
  }

  Future<void> _revokeOtherSessions() async {
    try {
      final count = await widget.api.revokeOtherSessions();
      if (!mounted) return;
      _message(
        count == 0
            ? 'No other active devices were found.'
            : 'Logged out $count other device${count == 1 ? '' : 's'}.',
      );
      setState(() {});
    } catch (error) {
      if (mounted) _message(error is ApiException ? error.message : '$error');
    }
  }

  Widget _buildHistory() {
    return FutureBuilder<List<Map<String, dynamic>>>(
      future: widget.api.getUserHistory(),
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(
            child: Text(
              snapshot.error is ApiException
                  ? (snapshot.error! as ApiException).message
                  : 'Could not load activity history.',
            ),
          );
        }
        if (!snapshot.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        final history = snapshot.data!;
        if (history.isEmpty) {
          return const Center(
            child: Text('No recent activity has been saved.'),
          );
        }
        return ListView(
          children: [
            for (final record in history)
              ListTile(
                leading: Icon(
                  record['activity_type'] == 'search'
                      ? Icons.search
                      : Icons.history,
                ),
                title: Text('${record['detail'] ?? ''}'),
                subtitle: Text(
                  '${record['activity_type'] ?? 'activity'} • '
                  '${record['created_at'] ?? ''}',
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildSecurityAlerts() {
    return Column(
      children: [
        SwitchListTile(
          title: const Text('Login alerts'),
          subtitle: const Text(
            'Record successful, failed, and blocked sign-in attempts.',
          ),
          value: _settings['security_alerts'] as bool? ?? true,
          onChanged: _saving
              ? null
              : (value) => _save('security_alerts', value),
        ),
        const Divider(height: 1),
        Expanded(
          child: FutureBuilder<List<Map<String, dynamic>>>(
            future: _securityAlertsFuture,
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return Center(
                  child: Text(
                    snapshot.error is ApiException
                        ? (snapshot.error! as ApiException).message
                        : 'Could not load security alerts.',
                  ),
                );
              }
              if (!snapshot.hasData) {
                return const Center(child: CircularProgressIndicator());
              }
              final alerts = snapshot.data!;
              if (alerts.isEmpty) {
                return const Center(child: Text('No sign-in alerts yet.'));
              }
              return ListView(
                children: [
                  for (final alert in alerts)
                    ListTile(
                      leading: const Icon(
                        Icons.shield_outlined,
                        color: Color(0xFF0D47A1),
                      ),
                      title: Text('${alert['detail'] ?? ''}'),
                      subtitle: Text(
                        '${alert['alert_type'] ?? 'security'} • '
                        '${alert['created_at'] ?? ''}',
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildBlockingList() {
    final current = _settings['block_list'];
    final blocked = current is List ? current.cast<String>() : <String>[];
    return FutureBuilder<List<Map<String, dynamic>>>(
      future: _blockedUsersFuture,
      builder: (context, snapshot) {
        final users = snapshot.data ?? const <Map<String, dynamic>>[];
        final legacyEntries = blocked
            .where((entry) => int.tryParse(entry) == null)
            .toList();
        return ListView(
          children: [
            ListTile(
              leading: const Icon(Icons.person_add_alt_1),
              title: const Text('Block a person'),
              onTap: _addBlockedPerson,
            ),
            if (snapshot.connectionState == ConnectionState.waiting)
              const Center(
                child: Padding(
                  padding: EdgeInsets.all(20),
                  child: CircularProgressIndicator(),
                ),
              ),
            if (snapshot.hasError)
              ListTile(
                title: const Text('Could not load blocked users.'),
                trailing: IconButton(
                  tooltip: 'Retry',
                  icon: const Icon(Icons.refresh),
                  onPressed: () => setState(
                    () => _blockedUsersFuture = widget.api.getBlockedUsers(),
                  ),
                ),
              ),
            if (snapshot.hasData && users.isEmpty && legacyEntries.isEmpty)
              const ListTile(title: Text('Your blocking list is empty.')),
            for (final user in users)
              ListTile(
                leading: const Icon(Icons.block),
                title: Text('${user['full_name'] ?? 'Deng Link member'}'),
                subtitle: Text('Profile ID: ${user['id']}'),
                trailing: IconButton(
                  tooltip: 'Unblock ${user['full_name'] ?? 'user'}',
                  icon: const Icon(Icons.remove_circle_outline),
                  onPressed: () => _unblockProfile(user['id'] as int),
                ),
              ),
            for (final person in legacyEntries)
              ListTile(
                leading: const Icon(Icons.block_outlined),
                title: Text(person),
                subtitle: const Text('Legacy blocking-list entry'),
                trailing: IconButton(
                  tooltip: 'Remove $person',
                  icon: const Icon(Icons.remove_circle_outline),
                  onPressed: () => _save(
                    'block_list',
                    blocked.where((entry) => entry != person).toList(),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildAboutDengLink() {
    const highlights = [
      ('South Sudanese Languages', Icons.translate),
      ('Link Stream', Icons.dynamic_feed_outlined),
      ('Daily Moments', Icons.auto_awesome_outlined),
      ('Link Clips', Icons.ondemand_video_outlined),
      ('Link Chat', Icons.forum_outlined),
      ('Creator Studio', Icons.insights_outlined),
    ];
    return ListView(
      padding: const EdgeInsets.all(18),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(22),
            child: Column(
              children: [
                const DengLinkBrand(emblemSize: 84, wordmark: false),
                const SizedBox(height: 12),
                Text(
                  'Deng Link',
                  style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                    color: const Color(0xFF0B62F3),
                    fontWeight: FontWeight.w800,
                    letterSpacing: .5,
                  ),
                ),
                const SizedBox(height: 3),
                FutureBuilder<Map<String, String>>(
                  future: _appInfoFuture,
                  builder: (context, snapshot) {
                    if (snapshot.hasError) {
                      return Column(
                        children: [
                          Text(
                            'v$currentAppVersion',
                            style: Theme.of(context).textTheme.labelLarge,
                          ),
                          const SizedBox(height: 8),
                          const Text('Live app information is unavailable.'),
                        ],
                      );
                    }
                    if (!snapshot.hasData) {
                      return const CircularProgressIndicator();
                    }
                    return Column(
                      children: [
                        Text(
                          'v${snapshot.data!['latest_version']}',
                          style: Theme.of(context).textTheme.labelLarge,
                        ),
                        const SizedBox(height: 10),
                        Text(
                          snapshot.data!['about_text']!,
                          textAlign: TextAlign.center,
                          style: const TextStyle(fontSize: 16, height: 1.45),
                        ),
                      ],
                    );
                  },
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 14),
        Card(
          child: const ListTile(
            leading: Icon(Icons.person_outline),
            title: Text('Founder & Lead Developer'),
            subtitle: Text('Eng. Deng Deng Madut Diing'),
          ),
        ),
        const SizedBox(height: 8),
        Card(
          child: ListTile(
            leading: const Icon(Icons.support_agent_rounded),
            title: const Text('Deng Link Service Desk'),
            subtitle: const Text('Private in-app help and developer inbox'),
            onTap: () => Navigator.of(context).push<void>(
              MaterialPageRoute(
                builder: (context) => ResponsiveAppFrame(
                  child: Scaffold(
                    appBar: AppBar(title: const Text('Deng Link Service Desk')),
                    body: ListView(
                      padding: const EdgeInsets.all(16),
                      children: [_SupportTicketForm(api: widget.api)],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 14),
        Card(
          child: ListTile(
            leading: const Icon(Icons.system_update_alt_outlined),
            title: const Text('Check for Updates'),
            subtitle: const Text(
              'Download and install the latest Deng Link version.',
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: _checkForUpdates,
          ),
        ),
        const SizedBox(height: 14),
        Text(
          'Platform Highlights',
          style: Theme.of(context).textTheme.titleMedium
              ?.copyWith(fontWeight: FontWeight.w800),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final item in highlights)
              Chip(avatar: Icon(item.$2, size: 18), label: Text(item.$1)),
          ],
        ),
      ],
    );
  }

  Future<void> _checkForUpdates() async {
    try {
      final info = await widget.api.getAppVersion();
      if (!mounted) return;
      final updateAvailable = await widget.api.isUpdateAvailable(
        info,
        currentAppVersion,
      );
      if (!mounted) return;
      if (!updateAvailable) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Deng Link is up to date.')),
        );
        return;
      }
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Update Available'),
          content: Text(
            info['release_notes']!.trim().isEmpty
                ? 'Install the latest version now.'
                : info['release_notes']!,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Later'),
            ),
            FilledButton(
              onPressed: () async {
                Navigator.pop(dialogContext);
                try {
                  await widget.api.downloadAndInstallUpdate(info['apk_url']!);
                  await widget.api.recordInstalledRelease(info);
                  if (mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Update download started.')),
                    );
                  }
                } catch (error) {
                  if (mounted) {
                    ScaffoldMessenger.of(context)
                        .showSnackBar(SnackBar(content: Text('$error')));
                  }
                }
              },
              child: const Text('Update Now'),
            ),
          ],
        ),
      );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not check for updates: $error')),
        );
      }
    }
  }

  Future<void> _addBlockedPerson() async {
    final controller = TextEditingController();
    final person = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Block a person'),
        content: TextField(
          controller: controller,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(labelText: 'Profile ID'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('Block'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (person == null || person.isEmpty) return;
    final userId = int.tryParse(person);
    if (userId == null) {
      setState(() => _error = 'Enter a valid profile ID.');
      return;
    }
    try {
      await widget.api.blockUser(userId);
      if (!mounted) return;
      setState(() {
        _blockedUsersFuture = widget.api.getBlockedUsers();
        _error = null;
      });
      await _loadSettings();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ApiException ? error.message : '$error',
        );
      }
    }
  }

  Future<void> _unblockProfile(int userId) async {
    try {
      await widget.api.unblockUser(userId);
      if (!mounted) return;
      setState(() => _blockedUsersFuture = widget.api.getBlockedUsers());
      await _loadSettings();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ApiException ? error.message : '$error',
        );
      }
    }
  }

  Widget _buildMediaGallery() {
    return ListView(
      padding: const EdgeInsets.all(18),
      children: [
        const Text('Your current profile and cover images.'),
        const SizedBox(height: 12),
        ListTile(
          leading: const Icon(Icons.account_circle_outlined),
          title: const Text('Profile picture'),
          subtitle: Text(
            widget.profile['profile_photo']?.toString() ?? 'No photo uploaded',
          ),
        ),
        ListTile(
          leading: const Icon(Icons.panorama_outlined),
          title: const Text('Cover photo'),
          subtitle: Text(
            widget.profile['cover_photo']?.toString() ?? 'No cover uploaded',
          ),
        ),
      ],
    );
  }

  Widget _buildCreatorMetrics() {
    return FutureBuilder<Map<String, dynamic>>(
      future: widget.api.getCreatorDashboard(),
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Text(
                snapshot.error is ApiException
                    ? (snapshot.error! as ApiException).message
                    : 'Could not load creator metrics.',
              ),
            ),
          );
        }
        if (!snapshot.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        final metrics = snapshot.data!;
        final cards = [
          (
            'Reach',
            'Post views and unique audience',
            Icons.public_outlined,
            'reach',
          ),
          (
            'Followers',
            'Connections and growth',
            Icons.people_outline,
            'followers',
          ),
          (
            'Engagement',
            'Likes, replies and spreads',
            Icons.favorite_border,
            'engagement',
          ),
        ];
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            for (final card in cards)
              Card(
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: () => _showCreatorMetricBreakdown(card.$4, metrics),
                  child: ListTile(
                    leading: CircleAvatar(child: Icon(card.$3)),
                    title: Text(card.$1),
                    subtitle: Text(card.$2),
                    trailing: Text(
                      '${metrics[card.$4] ?? 0}',
                      style: Theme.of(context).textTheme.titleLarge
                          ?.copyWith(fontWeight: FontWeight.w800),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Future<void> _showCreatorMetricBreakdown(
    String metric,
    Map<String, dynamic> metrics,
  ) async {
    final title = switch (metric) {
      'reach' => 'Post Views & Reach',
      'followers' => 'Followers & Growth',
      _ => 'Engagement Breakdown',
    };
    final postMetrics = (metrics['post_metrics'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .toList();
    final followers = (metrics['followers_list'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .toList();
    final growth = (metrics['follower_growth'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .toList();
    final maxViews = postMetrics.fold<int>(1, (maximum, post) {
      final value = int.tryParse('${post['views_count']}') ?? 0;
      return value > maximum ? value : maximum;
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
                if (postMetrics.isEmpty)
                  const ListTile(title: Text('No posts to show yet.')),
                for (final post in postMetrics)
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
                if (followers.isEmpty)
                  const ListTile(title: Text('No followers yet.')),
                for (final follower in followers)
                  ListTile(
                    leading: DengLinkAvatar(
                      imageUrl:
                          (follower['profile_pic'] ?? follower['profile_photo'])
                              is String
                          ? widget.api.resolveUrl(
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
}

class _WalletView extends StatefulWidget {
  const _WalletView({required this.api});

  final ApiService api;

  @override
  State<_WalletView> createState() => _WalletViewState();
}

class _WalletViewState extends State<_WalletView> {
  static const _providers = [
    'm-Gurush',
    'MTN MoMo',
    'Zain Cash',
    'Bank Transfer',
  ];

  late Future<Map<String, dynamic>> _walletFuture;
  final _formKey = GlobalKey<FormState>();
  final _accountNameController = TextEditingController();
  final _accountReferenceController = TextEditingController();
  String _provider = _providers.first;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _walletFuture = widget.api.getWallet();
    unawaited(_loadSavedPayoutMethod());
  }

  Future<void> _loadSavedPayoutMethod() async {
    try {
      final wallet = await _walletFuture;
      final method = wallet['payout_method'];
      if (method is Map<String, dynamic> && mounted) {
        setState(() {
          final provider = method['provider']?.toString();
          if (_providers.contains(provider)) _provider = provider!;
          _accountNameController.text =
              method['account_name']?.toString() ?? '';
          _accountReferenceController.text =
              method['account_reference']?.toString() ?? '';
        });
      }
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
  }

  @override
  void dispose() {
    _accountNameController.dispose();
    _accountReferenceController.dispose();
    super.dispose();
  }

  Future<void> _saveMethod() async {
    if (!_formKey.currentState!.validate() || _saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.api.savePayoutMethod(
        provider: _provider,
        accountName: _accountNameController.text.trim(),
        accountReference: _accountReferenceController.text.trim(),
      );
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Payout method saved.')));
      }
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _requestPayout(String currency) async {
    final controller = TextEditingController();
    final amountText = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Request $currency withdrawal'),
        content: TextField(
          controller: controller,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: InputDecoration(labelText: 'Amount in $currency'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('Submit request'),
          ),
        ],
      ),
    );
    controller.dispose();
    final amount = double.tryParse(amountText ?? '');
    if (amount == null || amount <= 0) return;
    try {
      await widget.api.requestWalletPayout(amount: amount, currency: currency);
      if (mounted) {
        setState(() => _walletFuture = widget.api.getWallet());
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Withdrawal request sent for approval.'),
          ),
        );
      }
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
  }

  String _money(dynamic value, String currency) {
    final amount = value is num ? value : 0;
    return '${amount.toStringAsFixed(2)} $currency';
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Map<String, dynamic>>(
      future: _walletFuture,
      builder: (context, snapshot) {
        if (snapshot.hasError && !snapshot.hasData) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text('${snapshot.error}'),
            ),
          );
        }
        if (!snapshot.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        final wallet = snapshot.data!;
        final balances = wallet['balances'] is Map<String, dynamic>
            ? wallet['balances'] as Map<String, dynamic>
            : <String, dynamic>{};
        final thresholds = wallet['thresholds'] is Map<String, dynamic>
            ? wallet['thresholds'] as Map<String, dynamic>
            : <String, dynamic>{};
        final usd = balances['USD'] is num ? balances['USD'] as num : 0;
        final ssp = balances['SSP'] is num ? balances['SSP'] as num : 0;
        final usdThreshold = thresholds['USD'] is num
            ? thresholds['USD'] as num
            : 20;
        final sspThreshold = thresholds['SSP'] is num
            ? thresholds['SSP'] as num
            : 100000;
        final transactions = (wallet['transactions'] as List? ?? [])
            .whereType<Map<String, dynamic>>()
            .toList();
        final payoutRequests = (wallet['payout_requests'] as List? ?? [])
            .whereType<Map<String, dynamic>>()
            .toList();
        final developerEarnings = wallet['developer_earnings'];
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Available earnings',
                      style: Theme.of(context).textTheme.titleMedium
                          ?.copyWith(fontWeight: FontWeight.w800),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '${_money(usd, 'USD')}  ·  ${_money(ssp, 'SSP')}',
                      style: Theme.of(context).textTheme.headlineSmall
                          ?.copyWith(fontWeight: FontWeight.w800),
                    ),
                    const SizedBox(height: 18),
                    Text(
                      'USD payout threshold: ${_money(usdThreshold, 'USD')}',
                    ),
                    const SizedBox(height: 6),
                    LinearProgressIndicator(
                      value: (usd / usdThreshold).clamp(0, 1).toDouble(),
                      minHeight: 8,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'SSP payout threshold: ${_money(sspThreshold, 'SSP')}',
                    ),
                    const SizedBox(height: 6),
                    LinearProgressIndicator(
                      value: (ssp / sspThreshold).clamp(0, 1).toDouble(),
                      minHeight: 8,
                    ),
                  ],
                ),
              ),
            ),
            if (developerEarnings is Map<String, dynamic>)
              Card(
                child: ListTile(
                  leading: const Icon(Icons.insights_outlined),
                  title: const Text('Developer Earnings'),
                  subtitle: Text(
                    '${_money(developerEarnings['USD'], 'USD')} · '
                    '${_money(developerEarnings['SSP'], 'SSP')} '
                    'from verified subscription payments',
                  ),
                ),
              ),
            const SizedBox(height: 14),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Form(
                  key: _formKey,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        'Payout method',
                        style: Theme.of(context).textTheme.titleMedium
                            ?.copyWith(fontWeight: FontWeight.w800),
                      ),
                      const SizedBox(height: 10),
                      DropdownButtonFormField<String>(
                        initialValue: _provider,
                        decoration: const InputDecoration(
                          labelText: 'Provider',
                        ),
                        items: [
                          for (final provider in _providers)
                            DropdownMenuItem(
                              value: provider,
                              child: Text(provider),
                            ),
                        ],
                        onChanged: _saving
                            ? null
                            : (provider) {
                                if (provider != null) {
                                  setState(() => _provider = provider);
                                }
                              },
                      ),
                      const SizedBox(height: 8),
                      TextFormField(
                        controller: _accountNameController,
                        maxLength: 100,
                        decoration: const InputDecoration(
                          labelText: 'Account holder name',
                        ),
                        validator: (value) =>
                            value == null || value.trim().isEmpty
                            ? 'Enter the account holder name.'
                            : null,
                      ),
                      TextFormField(
                        controller: _accountReferenceController,
                        maxLength: 100,
                        decoration: InputDecoration(
                          labelText: _provider == 'Bank Transfer'
                              ? 'Bank account / transfer reference'
                              : 'Mobile money number',
                        ),
                        validator: (value) =>
                            value == null || value.trim().length < 3
                            ? 'Enter a valid payout reference.'
                            : null,
                      ),
                      if (_error != null)
                        Text(
                          _error!,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      FilledButton(
                        onPressed: _saving ? null : _saveMethod,
                        child: _saving
                            ? const SizedBox.square(
                                dimension: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Text('Save payout method'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: 14),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      'Payout withdrawal request',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      'Requests are sent to your saved payout method and require administrator approval.',
                    ),
                    Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 8,
                      children: [
                        OutlinedButton(
                          onPressed: () => _requestPayout('USD'),
                          child: const Text('Request USD payout'),
                        ),
                        OutlinedButton(
                          onPressed: () => _requestPayout('SSP'),
                          child: const Text('Request SSP payout'),
                        ),
                      ],
                    ),
                    for (final request in payoutRequests)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          '${_money(request['amount'], '${request['currency']}')} withdrawal',
                        ),
                        subtitle: Text(
                          '${request['status']} · ${request['created_at']}',
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 14),
            Text(
              'Transaction history',
              style: Theme.of(context).textTheme.titleMedium
                  ?.copyWith(fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 6),
            if (transactions.isEmpty)
              const Card(
                child: ListTile(
                  leading: Icon(Icons.receipt_long_outlined),
                  title: Text('No transactions yet'),
                  subtitle: Text('Earnings and payouts will appear here.'),
                ),
              )
            else
              for (final transaction in transactions)
                Card(
                  child: ListTile(
                    leading: Icon(
                      transaction['transaction_type'] == 'payout'
                          ? Icons.north_east
                          : Icons.south_west,
                    ),
                    title: Text(
                      '${transaction['description'] ?? 'Transaction'}',
                    ),
                    subtitle: Text(
                      '${transaction['status'] ?? ''} · '
                      '${transaction['created_at'] ?? ''}',
                    ),
                    trailing: Text(
                      _money(
                        transaction['amount'],
                        '${transaction['currency'] ?? ''}',
                      ),
                    ),
                  ),
                ),
          ],
        );
      },
    );
  }
}

class _VerificationSubscriptionPanel extends StatefulWidget {
  const _VerificationSubscriptionPanel({required this.api});

  final ApiService api;

  @override
  State<_VerificationSubscriptionPanel> createState() =>
      _VerificationSubscriptionPanelState();
}

class _VerificationSubscriptionPanelState
    extends State<_VerificationSubscriptionPanel> {
  final _referenceController = TextEditingController();
  Map<String, dynamic>? _config;
  List<Map<String, dynamic>> _payments = [];
  Uint8List? _proofBytes;
  String? _proofName;
  String _provider = 'm-Gurush';
  String _currency = 'USD';
  bool _loading = true;
  bool _sending = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _referenceController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final config = await widget.api.getVerificationSubscription();
      final payments = await widget.api.getMyVerificationPayments();
      if (!mounted) return;
      final providers = (config['providers'] as List? ?? [])
          .map((item) => '$item')
          .toList();
      setState(() {
        _config = config;
        _payments = payments;
        if (providers.isNotEmpty && !providers.contains(_provider)) {
          _provider = providers.first;
        }
        _loading = false;
        _error = null;
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = error is ApiException ? error.message : '$error';
        });
      }
    }
  }

  Future<void> _chooseProof() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.image,
        withData: true,
      );
      if (result == null || result.files.isEmpty) return;
      final file = result.files.single;
      if (file.size > 5 * 1024 * 1024) {
        throw const ApiException('Payment proof must be 5 MB or smaller.');
      }
      if (file.bytes == null) {
        throw const ApiException('Could not read the selected proof image.');
      }
      if (mounted) {
        setState(() {
          _proofBytes = file.bytes;
          _proofName = file.name;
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

  Future<void> _submit() async {
    if (_sending || _referenceController.text.trim().length < 3) {
      setState(
        () => _error = 'Enter a payment reference of at least 3 characters.',
      );
      return;
    }
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      await widget.api.submitVerificationPayment(
        provider: _provider,
        currency: _currency,
        reference: _referenceController.text.trim(),
        proofBytes: _proofBytes,
        proofName: _proofName,
      );
      _referenceController.clear();
      _proofBytes = null;
      _proofName = null;
      await _load();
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

  Future<void> _openCheckout() async {
    final links = _config?['checkout_links'];
    final rawUrl = links is Map ? links[_provider]?.toString() : null;
    if (rawUrl == null || rawUrl.isEmpty) {
      setState(() => _error = 'No checkout link is configured for $_provider.');
      return;
    }
    final uri = Uri.tryParse(rawUrl);
    if (uri == null || uri.scheme != 'https') {
      setState(() => _error = 'The configured checkout link is invalid.');
      return;
    }
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication) &&
        mounted) {
      setState(() => _error = 'Could not open the checkout link.');
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.all(20),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (_config == null) {
      return Padding(
        padding: const EdgeInsets.all(16),
        child: Text(_error ?? 'Subscription pricing is unavailable.'),
      );
    }
    final providers = (_config!['providers'] as List? ?? [])
        .map((item) => '$item')
        .toList();
    final price = _currency == 'USD'
        ? _config!['usd_price']
        : _config!['ssp_price'];
    final selectedProvider = providers.contains(_provider)
        ? _provider
        : providers.isEmpty
        ? null
        : providers.first;
    final eligibility = _config!['eligibility'] is Map
        ? _config!['eligibility'] as Map
        : const <String, dynamic>{};
    final instructions = _config!['display_payment_instructions'] is Map
        ? _config!['display_payment_instructions'] as Map
        : const <String, dynamic>{};
    final selectedInstructions = selectedProvider == null
        ? null
        : instructions[selectedProvider]?.toString().trim();
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Get Blue Tick Verified (Annual)',
              style: Theme.of(context).textTheme.titleMedium
                  ?.copyWith(fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 8),
            Text(
              'Annual subscription: ${_config!['usd_price']} USD or '
              '${_config!['ssp_price']} SSP.',
            ),
            const SizedBox(height: 6),
            Text(
              'Friends/followers: '
              '${eligibility['connection_count'] ?? 0} / '
              '${eligibility['minimum_connections'] ?? _config!['minimum_connections'] ?? 0}'
              '${eligibility['eligible'] == true ? ' · Eligible' : ' · Requirement not met'}',
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w700,
                color: eligibility['eligible'] == true
                    ? Colors.green.shade700
                    : Theme.of(context).colorScheme.error,
              ),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              initialValue: _currency,
              decoration: const InputDecoration(labelText: 'Currency'),
              items: const [
                DropdownMenuItem(value: 'USD', child: Text('USD')),
                DropdownMenuItem(value: 'SSP', child: Text('SSP')),
              ],
              onChanged: _sending
                  ? null
                  : (value) {
                      if (value != null) setState(() => _currency = value);
                    },
            ),
            DropdownButtonFormField<String>(
              initialValue: selectedProvider,
              decoration: const InputDecoration(labelText: 'Payment method'),
              items: [
                for (final provider in providers)
                  DropdownMenuItem(value: provider, child: Text(provider)),
              ],
              onChanged: _sending
                  ? null
                  : (value) {
                      if (value != null) setState(() => _provider = value);
                    },
            ),
            if (selectedInstructions != null &&
                selectedInstructions.isNotEmpty) ...[
              const SizedBox(height: 8),
              SelectableText(
                selectedInstructions,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
            ] else
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Text(
                  'Payment recipient details will appear here after an admin sends them.',
                ),
              ),
            const SizedBox(height: 8),
            if (price != null) Text('Amount due: $price $_currency per year.'),
            OutlinedButton.icon(
              onPressed: _openCheckout,
              icon: const Icon(Icons.open_in_new),
              label: const Text('Open secure checkout (if configured)'),
            ),
            TextField(
              controller: _referenceController,
              decoration: const InputDecoration(
                labelText: 'Payment transaction/reference ID',
              ),
            ),
            TextButton.icon(
              onPressed: _sending ? null : _chooseProof,
              icon: const Icon(Icons.image_outlined),
              label: Text(_proofName ?? 'Attach payment proof (optional)'),
            ),
            FilledButton(
              onPressed: _sending ? null : _submit,
              child: _sending
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('Submit payment for review'),
            ),
            const SizedBox(height: 6),
            const Text(
              'Blue Tick is activated after payment verification and approval. '
              'Do not submit card details in this app.',
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            if (_payments.isNotEmpty) ...[
              const Divider(height: 24),
              Text(
                'Payment submissions',
                style: Theme.of(context).textTheme.titleSmall,
              ),
              for (final payment in _payments)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    '${payment['provider']} · ${payment['amount']} '
                    '${payment['currency']}',
                  ),
                  subtitle: Text(
                    '${payment['reference']} · ${payment['status']}',
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

class _VerificationSubscriptionAdminScreen extends StatefulWidget {
  const _VerificationSubscriptionAdminScreen({required this.api});

  final ApiService api;

  @override
  State<_VerificationSubscriptionAdminScreen> createState() =>
      _VerificationSubscriptionAdminScreenState();
}

class _VerificationSubscriptionAdminScreenState
    extends State<_VerificationSubscriptionAdminScreen> {
  final _usdController = TextEditingController();
  final _sspController = TextEditingController();
  final _shareController = TextEditingController(text: '100');
  final _minimumConnectionsController = TextEditingController(text: '0');
  final _linksController = TextEditingController(text: '{}');
  final Map<String, TextEditingController> _instructionControllers = {};
  bool _loading = true;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _usdController.dispose();
    _sspController.dispose();
    _shareController.dispose();
    _minimumConnectionsController.dispose();
    _linksController.dispose();
    for (final controller in _instructionControllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final config = await widget.api.getVerificationSubscription();
      if (!mounted) return;
      final instructions = config['payment_instructions'];
      final savedInstructions = instructions is Map
          ? instructions
          : const <String, dynamic>{};
      for (final provider in (config['providers'] as List? ?? const [])) {
        final name = '$provider';
        final controller = _instructionControllers.putIfAbsent(
          name,
          TextEditingController.new,
        );
        controller.text = '${savedInstructions[name] ?? ''}';
      }
      setState(() {
        _usdController.text = '${config['usd_price']}';
        _sspController.text = '${config['ssp_price']}';
        _shareController.text = '${config['founder_share_percent']}';
        _minimumConnectionsController.text =
            '${config['minimum_connections'] ?? 0}';
        _linksController.text = const JsonEncoder.withIndent('  ')
            .convert(config['checkout_links'] ?? {});
        _loading = false;
        _error = null;
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = error is ApiException ? error.message : '$error';
        });
      }
    }
  }

  Future<void> _save() async {
    final usd = double.tryParse(_usdController.text.trim());
    final ssp = double.tryParse(_sspController.text.trim());
    final share = int.tryParse(_shareController.text.trim());
    final minimumConnections = int.tryParse(
      _minimumConnectionsController.text.trim(),
    );
    dynamic decodedLinks;
    try {
      decodedLinks = jsonDecode(_linksController.text);
    } on FormatException {
      setState(() => _error = 'Enter checkout links as valid JSON.');
      return;
    }
    if (usd == null ||
        ssp == null ||
        share == null ||
        minimumConnections == null ||
        decodedLinks is! Map<String, dynamic> ||
        share < 0 ||
        share > 100 ||
        minimumConnections < 0) {
      setState(
        () => _error = 'Enter valid prices, a 0–100 share, a nonnegative connection requirement, and a JSON checkout-link map.',
      );
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.api.updateVerificationSubscription(
        usdPrice: usd,
        sspPrice: ssp,
        founderSharePercent: share,
        minimumConnections: minimumConnections,
        checkoutLinks: decodedLinks.map(
          (key, value) => MapEntry(key, '$value'),
        ),
        paymentInstructions: {
          for (final entry in _instructionControllers.entries)
            if (entry.value.text.trim().isNotEmpty)
              entry.key: entry.value.text.trim(),
        },
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Subscription configuration saved.')),
        );
      }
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

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        TextField(
          controller: _usdController,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: const InputDecoration(labelText: 'Annual price (USD)'),
        ),
        TextField(
          controller: _sspController,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: const InputDecoration(labelText: 'Annual price (SSP)'),
        ),
        TextField(
          controller: _shareController,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(
            labelText: 'Founder/developer share (%)',
          ),
        ),
        TextField(
          controller: _minimumConnectionsController,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(
            labelText: 'Minimum required friends/followers',
            helperText: 'Eligibility counts accepted friend connections.',
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _linksController,
          minLines: 5,
          maxLines: 12,
          decoration: const InputDecoration(
            labelText: 'HTTPS checkout links (JSON provider-to-URL map)',
            helperText:
                'Example: {"Stripe":"https://…","m-Gurush":"https://…"}',
          ),
        ),
        for (final entry in _instructionControllers.entries)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: TextField(
              controller: entry.value,
              minLines: 2,
              maxLines: 5,
              decoration: InputDecoration(
                labelText: '${entry.key} payment instructions',
                helperText:
                    'Available placeholders: {usd_price}, {ssp_price}, '
                    '{user_name}, {request_id}, {checkout_link}.',
              ),
            ),
          ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        FilledButton(
          onPressed: _saving ? null : _save,
          child: _saving
              ? const SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Save verification settings'),
        ),
      ],
    );
  }
}

class _VerificationPaymentsAdminScreen extends StatefulWidget {
  const _VerificationPaymentsAdminScreen({required this.api});

  final ApiService api;

  @override
  State<_VerificationPaymentsAdminScreen> createState() =>
      _VerificationPaymentsAdminScreenState();
}

class _VerificationPaymentsAdminScreenState
    extends State<_VerificationPaymentsAdminScreen> {
  List<Map<String, dynamic>> _payments = [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final payments = await widget.api.getAdminVerificationPayments();
      if (mounted) {
        setState(() {
          _payments = payments;
          _loading = false;
          _error = null;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = error is ApiException ? error.message : '$error';
        });
      }
    }
  }

  Future<void> _decide(int id, String decision) async {
    try {
      await widget.api.decideVerificationPayment(id, decision);
      await _load();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ApiException ? error.message : '$error',
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return Scaffold(
        appBar: AppBar(title: const Text('Verification Payment Review')),
        body: const Center(child: CircularProgressIndicator()),
      );
    }
    if (_error != null && _payments.isEmpty) {
      return Scaffold(
        appBar: AppBar(title: const Text('Verification Payment Review')),
        body: Center(child: Text(_error!)),
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Verification Payment Review')),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          padding: const EdgeInsets.all(12),
          children: [
            if (_error != null) Text(_error!),
            if (_payments.isEmpty)
              const ListTile(title: Text('No pending subscription payments.')),
            for (final payment in _payments)
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${payment['full_name']} · ${payment['provider']}',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      Text(
                        '${payment['amount']} ${payment['currency']} · '
                        '${payment['reference']}',
                      ),
                      if (payment['proof_url'] is String)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Image.network(
                            Uri.parse(widget.api.baseUrl)
                                .resolve('${payment['proof_url']}')
                                .toString(),
                            height: 180,
                            fit: BoxFit.contain,
                            filterQuality: FilterQuality.high,
                          ),
                        ),
                      Row(
                        children: [
                          TextButton(
                            onPressed: () => unawaited(
                              _decide(
                                int.parse('${payment['id']}'),
                                'declined',
                              ),
                            ),
                            child: const Text('Decline'),
                          ),
                          const Spacer(),
                          FilledButton(
                            onPressed: () => unawaited(
                              _decide(
                                int.parse('${payment['id']}'),
                                'approved',
                              ),
                            ),
                            child: const Text('Approve & grant Blue Tick'),
                          ),
                        ],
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

class _WalletPayoutAdminScreen extends StatefulWidget {
  const _WalletPayoutAdminScreen({required this.api});

  final ApiService api;

  @override
  State<_WalletPayoutAdminScreen> createState() =>
      _WalletPayoutAdminScreenState();
}

class _WalletPayoutAdminScreenState extends State<_WalletPayoutAdminScreen> {
  List<Map<String, dynamic>> _requests = [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final requests = await widget.api.getAdminWalletPayoutRequests();
      if (mounted) {
        setState(() {
          _requests = requests;
          _loading = false;
          _error = null;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = error is ApiException ? error.message : '$error';
        });
      }
    }
  }

  Future<void> _decide(int id, String decision) async {
    try {
      await widget.api.decideWalletPayoutRequest(id, decision);
      await _load();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ApiException ? error.message : '$error',
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return Scaffold(
        appBar: AppBar(title: const Text('Wallet Payout Review')),
        body: const Center(child: CircularProgressIndicator()),
      );
    }
    if (_error != null && _requests.isEmpty) {
      return Scaffold(
        appBar: AppBar(title: const Text('Wallet Payout Review')),
        body: Center(child: Text(_error!)),
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Wallet Payout Review')),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          padding: const EdgeInsets.all(12),
          children: [
            if (_error != null) Text(_error!),
            if (_requests.isEmpty)
              const ListTile(title: Text('No pending payout requests.')),
            for (final request in _requests)
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${request['full_name']} · ${request['amount']} '
                        '${request['currency']}',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      Text(
                        '${request['payout_method']?['provider'] ?? ''} · '
                        '${request['payout_method']?['account_name'] ?? ''} · '
                        '${request['payout_method']?['account_reference'] ?? ''}',
                      ),
                      Row(
                        children: [
                          TextButton(
                            onPressed: () => unawaited(
                              _decide(
                                int.parse('${request['id']}'),
                                'declined',
                              ),
                            ),
                            child: const Text('Decline'),
                          ),
                          const Spacer(),
                          FilledButton(
                            onPressed: () => unawaited(
                              _decide(
                                int.parse('${request['id']}'),
                                'approved',
                              ),
                            ),
                            child: const Text('Approve payout'),
                          ),
                        ],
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

class _AccountPrivacyView extends StatefulWidget {
  const _AccountPrivacyView({
    required this.api,
    required this.onAccountDeleted,
  });

  final ApiService api;
  final Future<void> Function()? onAccountDeleted;

  @override
  State<_AccountPrivacyView> createState() => _AccountPrivacyViewState();
}

class _AccountPrivacyViewState extends State<_AccountPrivacyView> {
  bool _exporting = false;
  bool _deleting = false;
  String? _error;

  Future<void> _exportData() async {
    setState(() {
      _exporting = true;
      _error = null;
    });
    try {
      final data = await widget.api.exportAccountData();
      await SharePlus.instance.share(
        ShareParams(
          title: 'Deng Link account data export',
          text: const JsonEncoder.withIndent('  ').convert(data),
        ),
      );
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _deleteAccount() async {
    final controller = TextEditingController();
    final password = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Permanently delete account?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Your profile, posts, messages, photos, and account data will be '
              'permanently removed. Enter your password to confirm.',
            ),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'Current password'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
              foregroundColor: Theme.of(context).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('Delete permanently'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (password == null || password.isEmpty || !mounted) return;
    setState(() {
      _deleting = true;
      _error = null;
    });
    try {
      await widget.api.deleteAccount(password);
      if (widget.onAccountDeleted != null) {
        await widget.onAccountDeleted!();
      } else if (mounted) {
        Navigator.of(context).popUntil((route) => route.isFirst);
      }
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(18),
      children: [
        const Card(
          child: ListTile(
            leading: Icon(Icons.privacy_tip_outlined),
            title: Text('Your account data'),
            subtitle: Text(
              'Request a copy of your account information or permanently '
              'delete your Deng Link account and associated content.',
            ),
          ),
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: _exporting ? null : _exportData,
          icon: const Icon(Icons.download_outlined),
          label: Text(_exporting ? 'Preparing export…' : 'Export my data'),
        ),
        const SizedBox(height: 10),
        OutlinedButton.icon(
          onPressed: _deleting ? null : _deleteAccount,
          icon: const Icon(Icons.delete_forever_outlined),
          label: Text(
            _deleting ? 'Deleting account…' : 'Permanently delete account',
          ),
        ),
        if (_error != null) ...[
          const SizedBox(height: 12),
          Text(
            _error!,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ],
      ],
    );
  }
}

class _HelpDeskView extends StatefulWidget {
  const _HelpDeskView({required this.api});

  final ApiService api;

  @override
  State<_HelpDeskView> createState() => _HelpDeskViewState();
}

class _HelpDeskViewState extends State<_HelpDeskView> {
  final _searchController = TextEditingController();

  static const _faqs = [
    (
      'Account & Password Reset',
      'Use Forgot password? on the login screen. Enter your registered phone '
          'or email, verify the code you receive, then choose a new password. '
          'Deng Link support will never ask you to send your password.',
    ),
    (
      'Verification Badge',
      'Open Creator & Partner Studio in Settings and choose Verification '
          'Badge to review the available verification information.',
    ),
    (
      'Privacy & Shield Controls',
      'Use Audience & Shield to manage profile protection, active status, '
          'connections, and who can see your posts.',
    ),
    (
      'Reporting Abuse',
      'Report a post or other content from its options menu. Include the '
          'content ID and a clear description in your support ticket if you '
          'need to follow up.',
    ),
    (
      'Monetization & Payouts',
      'Creator monetization and payout services are not available yet. You '
          'can send a support ticket to ask about future availability. Never '
          'include passwords or full payment-card details.',
    ),
  ];

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final query = _searchController.text.trim().toLowerCase();
    final matches = _faqs.where((faq) {
      return query.isEmpty ||
          faq.$1.toLowerCase().contains(query) ||
          faq.$2.toLowerCase().contains(query);
    }).toList();
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        TextField(
          controller: _searchController,
          decoration: InputDecoration(
            hintText: 'Search help topics',
            prefixIcon: const Icon(Icons.search),
            suffixIcon: query.isEmpty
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
        const SizedBox(height: 12),
        if (matches.isEmpty)
          const Padding(
            padding: EdgeInsets.all(16),
            child: Text('No help topics match that search.'),
          )
        else
          for (final faq in matches)
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: ExpansionTile(
                leading: const Icon(Icons.help_outline),
                title: Text(faq.$1),
                initiallyExpanded: query.isNotEmpty,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
                    child: Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: Text(faq.$2),
                    ),
                  ),
                ],
              ),
            ),
        const SizedBox(height: 14),
        _SupportTicketForm(api: widget.api),
      ],
    );
  }
}

class _SupportTicketForm extends StatefulWidget {
  const _SupportTicketForm({required this.api});

  final ApiService api;

  @override
  State<_SupportTicketForm> createState() => _SupportTicketFormState();
}

class _SupportTicketFormState extends State<_SupportTicketForm> {
  static const _topics = [
    'Account & Password Reset',
    'Verification Badge',
    'Privacy & Shield Controls',
    'Reporting Abuse',
    'Monetization & Payouts',
  ];

  final _formKey = GlobalKey<FormState>();
  final _contactController = TextEditingController();
  final _subjectController = TextEditingController();
  final _messageController = TextEditingController();
  String _topic = _topics.first;
  bool _sending = false;
  String? _error;
  String? _ticketId;

  @override
  void dispose() {
    _contactController.dispose();
    _subjectController.dispose();
    _messageController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate() || _sending) return;
    setState(() {
      _sending = true;
      _error = null;
      _ticketId = null;
    });
    try {
      final response = await widget.api.submitSupportRequest(
        contact: _contactController.text.trim(),
        subject: '$_topic: ${_subjectController.text.trim()}',
        message: _messageController.text.trim(),
      );
      final ticketId = response['ticket_id'];
      if (response['status'] != 'received' || ticketId == null) {
        throw const ApiException(
          'The server did not confirm receipt of your support ticket.',
        );
      }
      if (!mounted) return;
      setState(() => _ticketId = '$ticketId');
      _subjectController.clear();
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

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Send Support Ticket',
                style: Theme.of(context).textTheme.titleLarge
                    ?.copyWith(fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 6),
              const Text('Deng Link Service Desk'),
              if (_ticketId != null) ...[
                const SizedBox(height: 12),
                Card(
                  color: Theme.of(context).colorScheme.secondaryContainer,
                  child: ListTile(
                    leading: const Icon(Icons.check_circle_outline),
                    title: Text('Ticket #$_ticketId received'),
                    subtitle: const Text(
                      'Your request has been sent to the support team.',
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                initialValue: _topic,
                decoration: const InputDecoration(labelText: 'Topic'),
                items: [
                  for (final topic in _topics)
                    DropdownMenuItem(value: topic, child: Text(topic)),
                ],
                onChanged: _sending
                    ? null
                    : (value) {
                        if (value != null) setState(() => _topic = value);
                      },
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: _contactController,
                maxLength: 255,
                decoration: const InputDecoration(
                  labelText: 'Contact information',
                  hintText: 'Your phone or email (optional)',
                ),
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: _subjectController,
                maxLength: 150,
                decoration: const InputDecoration(labelText: 'Subject'),
                validator: (value) => value == null || value.trim().length < 3
                    ? 'Enter a subject with at least 3 characters.'
                    : null,
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: _messageController,
                minLines: 3,
                maxLines: 6,
                maxLength: 5000,
                decoration: const InputDecoration(
                  labelText: 'How can we help?',
                  alignLabelWithHint: true,
                ),
                validator: (value) => value == null || value.trim().length < 10
                    ? 'Add at least 10 characters so we can help.'
                    : null,
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              FilledButton.icon(
                onPressed: _sending ? null : _submit,
                icon: _sending
                    ? const SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.send_rounded),
                label: Text(_sending ? 'Sending...' : 'Send Support Ticket'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EditAppInfoScreen extends StatefulWidget {
  const _EditAppInfoScreen({required this.api});

  final ApiService api;

  @override
  State<_EditAppInfoScreen> createState() => _EditAppInfoScreenState();
}

class _EditAppInfoScreenState extends State<_EditAppInfoScreen> {
  final _version = TextEditingController();
  final _about = TextEditingController();
  final _downloadUrl = TextEditingController();
  final _releaseNotes = TextEditingController();
  final _privacyPolicy = TextEditingController();
  final _terms = TextEditingController();
  bool _loading = true;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _version.dispose();
    _about.dispose();
    _downloadUrl.dispose();
    _releaseNotes.dispose();
    _privacyPolicy.dispose();
    _terms.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final cached = widget.api.cachedAppVersion;
      if (cached != null) {
        _applyAppInfo(cached);
        if (mounted) setState(() => _loading = false);
      }
      final info = await widget.api.getAppVersion();
      if (!mounted) return;
      _applyAppInfo(info);
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ApiException ? error.message : '$error',
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _applyAppInfo(Map<String, String> info) {
    _version.text = info['latest_version'] ?? '';
    _about.text = info['about_text'] ?? '';
    final downloadUrl =
        info['apk_url'] ?? info['download_url'] ?? _defaultApkDownloadUrl;
    _downloadUrl.text = downloadUrl.isEmpty
        ? _defaultApkDownloadUrl
        : downloadUrl;
    _releaseNotes.text = info['release_notes'] ?? '';
    _privacyPolicy.text = info['privacy_policy_text'] ?? '';
    _terms.text = info['terms_text'] ?? '';
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.api.updateAppInfo({
        'latest_version': _version.text.trim(),
        'about_text': _about.text.trim(),
        'download_url': _downloadUrl.text.trim(),
        'release_notes': _releaseNotes.text.trim(),
        'privacy_policy_text': _privacyPolicy.text.trim(),
        'terms_text': _terms.text.trim(),
      });
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('About and version info updated.')),
      );
      Navigator.pop(context);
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

  @override
  Widget build(BuildContext context) {
    return ResponsiveAppFrame(
      child: Scaffold(
        appBar: AppBar(title: const Text('Edit About & Version Info')),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : ListView(
                padding: const EdgeInsets.all(20),
                children: [
                  TextField(
                    controller: _version,
                    decoration: const InputDecoration(
                      labelText: 'Latest version',
                      hintText: '1.0.0',
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _about,
                    minLines: 3,
                    maxLines: 6,
                    decoration: const InputDecoration(labelText: 'About text'),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _downloadUrl,
                    keyboardType: TextInputType.url,
                    decoration: const InputDecoration(
                      labelText: 'Direct APK URL',
                      hintText: _defaultApkDownloadUrl,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _releaseNotes,
                    minLines: 3,
                    maxLines: 6,
                    decoration: const InputDecoration(
                      labelText: 'Release notes',
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _privacyPolicy,
                    minLines: 5,
                    maxLines: 12,
                    maxLength: 20000,
                    decoration: const InputDecoration(
                      labelText: 'Privacy policy text',
                      alignLabelWithHint: true,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _terms,
                    minLines: 5,
                    maxLines: 12,
                    maxLength: 20000,
                    decoration: const InputDecoration(
                      labelText: 'Terms of service text',
                      alignLabelWithHint: true,
                    ),
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 12),
                    Text(
                      _error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ],
                  const SizedBox(height: 18),
                  FilledButton(
                    onPressed: _saving ? null : _save,
                    child: _saving
                        ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('Save App Information'),
                  ),
                ],
              ),
      ),
    );
  }
}

class _ReportContentScreen extends StatefulWidget {
  const _ReportContentScreen({required this.api, this.showAppBar = true});

  final ApiService api;
  final bool showAppBar;

  @override
  State<_ReportContentScreen> createState() => _ReportContentScreenState();
}

class _ReportContentScreenState extends State<_ReportContentScreen> {
  final _formKey = GlobalKey<FormState>();
  final _contentId = TextEditingController();
  final _details = TextEditingController();
  String _contentType = 'post';
  String _reason = 'Harassment or bullying';
  bool _sending = false;

  static const _reasons = [
    'Harassment or bullying',
    'Hate or abusive content',
    'Violence or threats',
    'Spam or scam',
    'Impersonation',
    'Privacy violation',
    'Other Community Standards violation',
  ];

  @override
  void dispose() {
    _contentId.dispose();
    _details.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() => _sending = true);
    try {
      await widget.api.submitContentReport(
        contentType: _contentType,
        contentId: _contentId.text.trim(),
        reason: _reason,
        details: _details.text.trim(),
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Report submitted for review.')),
      );
      Navigator.pop(context);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(error is ApiException ? error.message : '$error'),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final form = Form(
      key: _formKey,
      child: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          const Text(
            'Reports are reviewed by the Deng Link safety team. '
            'Submitting a report does not automatically suspend an account.',
          ),
          const SizedBox(height: 16),
          DropdownButtonFormField<String>(
            initialValue: _contentType,
            decoration: const InputDecoration(labelText: 'Content type'),
            items:
                const [
                      ('post', 'Post'),
                      ('profile', 'Profile'),
                      ('comment', 'Comment'),
                      ('story', 'Story'),
                      ('reel', 'Reel'),
                      ('page', 'Page'),
                    ]
                    .map(
                      (item) => DropdownMenuItem(
                        value: item.$1,
                        child: Text(item.$2),
                      ),
                    )
                    .toList(),
            onChanged: (value) {
              if (value != null) setState(() => _contentType = value);
            },
          ),
          const SizedBox(height: 12),
          TextFormField(
            controller: _contentId,
            decoration: const InputDecoration(
              labelText: 'Content or profile ID',
            ),
            validator: (value) => value == null || value.trim().isEmpty
                ? 'Enter the ID of the content you are reporting.'
                : null,
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<String>(
            initialValue: _reason,
            decoration: const InputDecoration(labelText: 'Reason'),
            items: [
              for (final reason in _reasons)
                DropdownMenuItem(value: reason, child: Text(reason)),
            ],
            onChanged: (value) {
              if (value != null) setState(() => _reason = value);
            },
          ),
          const SizedBox(height: 12),
          TextFormField(
            controller: _details,
            minLines: 3,
            maxLines: 6,
            maxLength: 2000,
            decoration: const InputDecoration(
              labelText: 'Additional details (optional)',
              alignLabelWithHint: true,
            ),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: _sending ? null : _submit,
            icon: _sending
                ? const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.flag_outlined),
            label: Text(_sending ? 'Submitting...' : 'Submit Report'),
          ),
        ],
      ),
    );
    if (!widget.showAppBar) return form;
    return Scaffold(
      appBar: AppBar(title: const Text('Report Content / Violation')),
      body: form,
    );
  }
}

class _AdminControlsScreen extends StatefulWidget {
  const _AdminControlsScreen({
    required this.api,
    required this.isDeveloper,
    this.initialTab,
  });

  final ApiService api;
  final bool isDeveloper;
  final String? initialTab;

  @override
  State<_AdminControlsScreen> createState() => _AdminControlsScreenState();
}

class _AdminControlsScreenState extends State<_AdminControlsScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;
  final TextEditingController _globalAlertController = TextEditingController();
  String _selectedTab = 'users';
  bool _loading = true;
  String? _error;
  List<Map<String, dynamic>> _users = [];
  List<Map<String, dynamic>> _auditMessages = [];
  List<Map<String, dynamic>> _verificationRequests = [];
  List<Map<String, dynamic>> _supportTickets = [];
  List<Map<String, dynamic>> _activeBroadcasts = [];
  List<Map<String, dynamic>> _contentReports = [];
  final Set<int> _sendingPaymentDetails = {};

  @override
  void initState() {
    super.initState();
    _selectedTab = widget.initialTab ?? 'users';
    _tabController = TabController(
      length: widget.isDeveloper ? 5 : 6,
      vsync: this,
      initialIndex: _tabIndex(_selectedTab),
    );
    _loadAll();
  }

  int _tabIndex(String tab) {
    if (!widget.isDeveloper) {
      return const {
        'live_moderation': 0,
        'content_moderation': 1,
        'approvals': 2,
        'sanctions': 3,
        'verification': 4,
        'alerts': 5,
        'audit': 0,
        'service': 2,
        'users': 3,
      }[tab]!;
    }
    return const {
      'users': 0,
      'audit': 1,
      'verification': 2,
      'service': 3,
      'admin_management': 4,
    }[tab]!;
  }

  Future<void> _loadAll() async {
    if (!mounted) return;
    setState(() => _loading = true);
    try {
      final loads = <Future<void>>[
        _loadUsers(),
        _loadVerificationRequests(),
        _loadSupportTickets(),
      ];
      if (widget.isDeveloper) {
        loads.add(_loadAuditMessages());
      } else {
        loads
          ..add(_loadActiveBroadcasts())
          ..add(_loadContentReports());
      }
      await Future.wait(loads);
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = error is ApiException ? error.message : '$error');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _loadUsers() async {
    final users = await widget.api.getAdminUsers();
    if (mounted) setState(() => _users = users);
  }

  Future<void> _loadAuditMessages() async {
    final messages = await widget.api.getAdminAuditMessages();
    if (mounted) setState(() => _auditMessages = messages);
  }

  Future<void> _loadVerificationRequests() async {
    final requests = await widget.api.getAdminVerificationRequests();
    if (mounted) setState(() => _verificationRequests = requests);
  }

  Future<void> _sendVerificationPaymentDetails(int requestId) async {
    try {
      final config = await widget.api.getVerificationSubscription();
      final providers = (config['providers'] as List? ?? const [])
          .map((provider) => '$provider')
          .toList();
      if (providers.isEmpty) {
        throw const ApiException(
          'No verification payment providers are configured.',
        );
      }
      if (!mounted) return;
      var selectedProvider = providers.first;
      final provider = await showDialog<String>(
        context: context,
        builder: (context) => StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            title: const Text('Send payment details'),
            content: DropdownButtonFormField<String>(
              initialValue: selectedProvider,
              decoration: const InputDecoration(labelText: 'Payment method'),
              items: [
                for (final item in providers)
                  DropdownMenuItem(value: item, child: Text(item)),
              ],
              onChanged: (value) {
                if (value != null) {
                  setDialogState(() => selectedProvider = value);
                }
              },
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, selectedProvider),
                child: const Text('Send'),
              ),
            ],
          ),
        ),
      );
      if (provider == null || !mounted) return;
      setState(() => _sendingPaymentDetails.add(requestId));
      await widget.api.sendVerificationPaymentDetails(
        requestId: requestId,
        provider: provider,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Payment details sent by notification and Link Chat.'),
        ),
      );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(error is ApiException ? error.message : '$error'),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _sendingPaymentDetails.remove(requestId));
    }
  }

  Future<void> _loadSupportTickets() async {
    final tickets = await widget.api.getAdminSupportTickets();
    if (mounted) setState(() => _supportTickets = tickets);
  }

  Future<void> _loadActiveBroadcasts() async {
    final broadcasts = await widget.api.getActiveLiveBroadcasts();
    if (mounted) setState(() => _activeBroadcasts = broadcasts);
  }

  Future<void> _loadContentReports() async {
    final reports = await widget.api.getAdminContentReports();
    if (mounted) setState(() => _contentReports = reports);
  }

  Future<void> _endAdminBroadcast(Map<String, dynamic> broadcast) async {
    try {
      await widget.api.endAdminLiveBroadcast(int.parse('${broadcast['id']}'));
      await _loadActiveBroadcasts();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(error is ApiException ? error.message : '$error'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    }
  }

  Future<void> _updateContentReport(
    Map<String, dynamic> report,
    String status,
  ) async {
    try {
      await widget.api.updateAdminContentReport(
        int.parse('${report['id']}'),
        status,
      );
      await _loadContentReports();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(error is ApiException ? error.message : '$error'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    }
  }

  Future<void> _decideBirthdayTicket(
    Map<String, dynamic> ticket,
    bool approved,
  ) async {
    try {
      await widget.api.decideBirthdayChange(
        int.parse('${ticket['id']}'),
        approved: approved,
      );
      await _loadSupportTickets();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(error is ApiException ? error.message : '$error'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    }
  }

  Future<void> _sendGlobalAlert() async {
    try {
      final result = await widget.api.sendGlobalAlert(
        _globalAlertController.text,
      );
      _globalAlertController.clear();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Alert sent to ${result['recipient_count'] ?? 0} accounts.',
            ),
          ),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(error is ApiException ? error.message : '$error'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    }
  }

  Future<void> _replyToSupportTicket(Map<String, dynamic> ticket) async {
    final controller = TextEditingController(
      text: ticket['reply']?.toString() ?? '',
    );
    var resolved = ticket['status'] == 'resolved';
    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text('Ticket #${ticket['id']}'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: controller,
                minLines: 3,
                maxLines: 6,
                maxLength: 5000,
                onChanged: (_) => setDialogState(() {}),
                decoration: const InputDecoration(
                  labelText: 'Reply to the user (optional)',
                  alignLabelWithHint: true,
                ),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Mark as Resolved'),
                value: resolved,
                onChanged: (value) =>
                    setDialogState(() => resolved = value ?? false),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: controller.text.trim().isEmpty && !resolved
                  ? null
                  : () => Navigator.pop(context, {
                      'reply': controller.text.trim(),
                      'resolved': resolved,
                    }),
              child: Text(resolved ? 'Save & Resolve' : 'Send Reply'),
            ),
          ],
        ),
      ),
    );
    controller.dispose();
    if (result == null) return;
    try {
      await widget.api.replyToSupportTicket(
        int.parse('${ticket['id']}'),
        reply: (result['reply'] as String).isEmpty
            ? null
            : result['reply'] as String,
        resolved: result['resolved'] as bool,
      );
      await _loadSupportTickets();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              result['resolved'] == true
                  ? 'Ticket marked as resolved.'
                  : 'Reply sent.',
            ),
          ),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(error is ApiException ? error.message : '$error'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    }
  }

  Future<void> _setUserStatus(
    int userId, {
    bool? isAdmin,
    bool? isVerified,
    bool? isSuspended,
    String? role,
  }) async {
    try {
      if (isAdmin != null) {
        await widget.api.toggleAdminRole(userId);
      } else {
        await widget.api.updateAdminUserStatus(
          userId,
          isVerified: isVerified,
          isSuspended: isSuspended,
          role: role,
        );
      }
      await _loadUsers();
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('User status updated.')));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(error is ApiException ? error.message : '$error'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    }
  }

  Future<void> _decideVerification(int requestId, String decision) async {
    try {
      await widget.api.decideVerificationRequest(requestId, decision);
      await _loadVerificationRequests();
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Request $decision.')));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(error is ApiException ? error.message : '$error'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    }
  }

  @override
  void dispose() {
    _tabController.dispose();
    _globalAlertController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ResponsiveAppFrame(
      child: Scaffold(
        appBar: AppBar(
          title: Text(
            widget.isDeveloper ? 'Developer Controls' : 'Admin Controls',
          ),
          bottom: TabBar(
            controller: _tabController,
            isScrollable: true,
            tabAlignment: TabAlignment.start,
            tabs: widget.isDeveloper
                ? const [
                    Tab(text: 'Users', icon: Icon(Icons.people_outline)),
                    Tab(text: 'Audit', icon: Icon(Icons.receipt_long_outlined)),
                    Tab(text: 'Blue Tick', icon: Icon(Icons.verified_outlined)),
                    Tab(
                      text: 'Service Desk',
                      icon: Icon(Icons.support_agent_outlined),
                    ),
                    Tab(
                      text: 'Admin Management',
                      icon: Icon(Icons.manage_accounts_outlined),
                    ),
                  ]
                : const [
                    Tab(text: 'Live Streams'),
                    Tab(text: 'Content / Audit & Reports'),
                    Tab(text: 'Birthday & Account Approvals'),
                    Tab(text: 'User Sanctions / Bans'),
                    Tab(text: 'Blue Tick & Moderator Roles'),
                    Tab(text: 'Send Global Alert'),
                  ],
            onTap: (index) {
              final sections = widget.isDeveloper
                  ? const [
                      'users',
                      'audit',
                      'verification',
                      'service',
                      'admin_management',
                    ]
                  : const [
                      'live_moderation',
                      'content_moderation',
                      'approvals',
                      'sanctions',
                      'verification',
                      'alerts',
                    ];
              setState(() => _selectedTab = sections[index]);
            },
          ),
        ),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : _error != null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24.0),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(
                        _error!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 16),
                      ElevatedButton(
                        onPressed: _loadAll,
                        child: const Text('Retry'),
                      ),
                    ],
                  ),
                ),
              )
            : TabBarView(
                controller: _tabController,
                children: widget.isDeveloper
                    ? [
                        _buildUsersTab(),
                        _buildAuditTab(),
                        _buildVerificationTab(),
                        _buildServiceDeskTab(),
                        _buildAdminManagementTab(),
                      ]
                    : [
                        _buildLiveModerationTab(),
                        _buildContentModerationTab(),
                        _buildApprovalsTab(),
                        _buildUsersTab(),
                        _buildVerificationTab(),
                        _buildGlobalAlertTab(),
                      ],
              ),
      ),
    );
  }

  Widget _buildUsersTab() => _usersTabBody();

  Widget _buildLiveModerationTab() {
    return RefreshIndicator(
      onRefresh: _loadActiveBroadcasts,
      child: _activeBroadcasts.isEmpty
          ? ListView(
              children: const [
                SizedBox(height: 180),
                Center(child: Text('There are no active live streams.')),
              ],
            )
          : ListView.builder(
              padding: const EdgeInsets.all(12),
              itemCount: _activeBroadcasts.length,
              itemBuilder: (context, index) {
                final broadcast = _activeBroadcasts[index];
                return Card(
                  child: ListTile(
                    leading: const Icon(Icons.live_tv_outlined),
                    title: Text('${broadcast['title'] ?? 'Live stream'}'),
                    subtitle: Text(
                      '${broadcast['host_name'] ?? 'Member'}'
                      ' · ${broadcast['viewer_count'] ?? 0} viewers'
                      '\nStarted ${broadcast['started_at'] ?? ''}',
                    ),
                    isThreeLine: true,
                    trailing: IconButton(
                      tooltip: 'End live stream',
                      color: Theme.of(context).colorScheme.error,
                      icon: const Icon(Icons.stop_circle_outlined),
                      onPressed: () => _endAdminBroadcast(broadcast),
                    ),
                  ),
                );
              },
            ),
    );
  }

  Widget _buildContentModerationTab() {
    return RefreshIndicator(
      onRefresh: _loadContentReports,
      child: _contentReports.isEmpty
          ? ListView(
              children: const [
                SizedBox(height: 180),
                Center(
                  child: Text('No content or Link Hub reports to review.'),
                ),
              ],
            )
          : ListView.builder(
              padding: const EdgeInsets.all(12),
              itemCount: _contentReports.length,
              itemBuilder: (context, index) {
                final report = _contentReports[index];
                final resolved = report['status'] == 'resolved';
                return Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.flag_outlined),
                          title: Text(
                            '${report['content_type']} report · '
                            '#${report['content_id']}',
                          ),
                          subtitle: Text(
                            'Reported by ${report['reporter_name'] ?? 'Member'}'
                            ' · ${report['created_at'] ?? ''}'
                            '\nReason: ${report['reason'] ?? ''}'
                            '\nStatus: ${report['status'] ?? 'received'}',
                          ),
                          isThreeLine: true,
                        ),
                        if (report['details']?.toString().isNotEmpty == true)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Text('${report['details']}'),
                          ),
                        Wrap(
                          spacing: 8,
                          children: [
                            if (!resolved && report['status'] != 'reviewing')
                              OutlinedButton(
                                onPressed: () =>
                                    _updateContentReport(report, 'reviewing'),
                                child: const Text('Mark Reviewing'),
                              ),
                            if (!resolved)
                              FilledButton(
                                onPressed: () =>
                                    _updateContentReport(report, 'resolved'),
                                child: const Text('Resolve Report'),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
    );
  }

  Widget _buildApprovalsTab() => DefaultTabController(
    length: 2,
    child: Column(
      children: [
        const TabBar(
          tabs: [
            Tab(text: 'Birthday Requests'),
            Tab(text: 'Account Review'),
          ],
        ),
        Expanded(
          child: TabBarView(
            children: [_buildBirthdayApprovalsTab(), _buildUsersTab()],
          ),
        ),
      ],
    ),
  );

  Widget _buildBirthdayApprovalsTab() {
    final requests = _supportTickets
        .where(
          (ticket) =>
              ticket['ticket_type'] == 'birthday_change' &&
              ticket['status'] == 'open',
        )
        .toList();
    return RefreshIndicator(
      onRefresh: _loadSupportTickets,
      child: requests.isEmpty
          ? ListView(
              children: const [
                SizedBox(height: 180),
                Center(child: Text('No pending birthday change requests.')),
              ],
            )
          : ListView.builder(
              padding: const EdgeInsets.all(12),
              itemCount: requests.length,
              itemBuilder: (context, index) {
                final request = requests[index];
                return Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.cake_outlined),
                          title: Text(
                            '${request['full_name'] ?? 'Member'} · '
                            '${request['requested_birthday'] ?? ''}',
                          ),
                          subtitle: Text(
                            '${request['reason'] ?? request['message'] ?? ''}',
                          ),
                        ),
                        Wrap(
                          spacing: 8,
                          children: [
                            OutlinedButton(
                              onPressed: () =>
                                  _decideBirthdayTicket(request, false),
                              child: const Text('Decline'),
                            ),
                            FilledButton(
                              onPressed: () =>
                                  _decideBirthdayTicket(request, true),
                              child: const Text('Approve'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
    );
  }

  Widget _buildGlobalAlertTab() => ListView(
    padding: const EdgeInsets.all(20),
    children: [
      const ListTile(
        contentPadding: EdgeInsets.zero,
        leading: Icon(Icons.campaign_outlined),
        title: Text('Send Global Alert'),
        subtitle: Text(
          'This alert will appear in notifications for all non-suspended accounts.',
        ),
      ),
      const SizedBox(height: 12),
      TextField(
        controller: _globalAlertController,
        minLines: 3,
        maxLines: 6,
        maxLength: 500,
        decoration: const InputDecoration(
          labelText: 'Alert message',
          alignLabelWithHint: true,
          border: OutlineInputBorder(),
        ),
      ),
      const SizedBox(height: 12),
      FilledButton.icon(
        onPressed: _sendGlobalAlert,
        icon: const Icon(Icons.send_outlined),
        label: const Text('Send to All Users'),
      ),
    ],
  );

  Widget _buildAdminManagementTab() => Column(
    children: [
      const ListTile(
        leading: Icon(Icons.info_outline),
        title: Text('Admin Roles guide'),
        subtitle: Text(
          'Admins handle moderation, approvals, sanctions, verification, and global alerts. '
          'Only the Developer can promote or remove Admins.',
        ),
      ),
      const Divider(height: 1),
      Expanded(child: _usersTabBody()),
    ],
  );

  Widget _buildAuditTab() => _auditTabBody();

  Widget _buildVerificationTab() => DefaultTabController(
    length: 2,
    child: Column(
      children: [
        const TabBar(
          tabs: [
            Tab(text: 'Blue Tick Requests'),
            Tab(text: 'Moderator Roles'),
          ],
        ),
        Expanded(
          child: TabBarView(
            children: [_verificationTabBody(), _buildModeratorRoleTabBody()],
          ),
        ),
      ],
    ),
  );

  Widget _buildModeratorRoleTabBody() {
    final users = _users
        .where((user) => user['is_admin'] != true && user['is_founder'] != true)
        .toList();
    return RefreshIndicator(
      onRefresh: _loadUsers,
      child: users.isEmpty
          ? ListView(
              children: const [
                SizedBox(height: 180),
                Center(
                  child: Text('No accounts available for moderator roles.'),
                ),
              ],
            )
          : ListView.builder(
              padding: const EdgeInsets.all(12),
              itemCount: users.length,
              itemBuilder: (context, index) {
                final user = users[index];
                final role = user['role'] == 'moderator'
                    ? 'moderator'
                    : 'member';
                return Card(
                  child: ListTile(
                    leading: const Icon(Icons.shield_outlined),
                    title: Text('${user['full_name'] ?? 'Member'}'),
                    subtitle: Text('${user['phone_or_email'] ?? ''}'),
                    trailing: DropdownButton<String>(
                      value: role,
                      items: const [
                        DropdownMenuItem(
                          value: 'member',
                          child: Text('Member'),
                        ),
                        DropdownMenuItem(
                          value: 'moderator',
                          child: Text('Moderator'),
                        ),
                      ],
                      onChanged: (value) {
                        if (value != null && value != role) {
                          _setUserStatus(
                            int.parse('${user['id']}'),
                            role: value,
                          );
                        }
                      },
                    ),
                  ),
                );
              },
            ),
    );
  }

  Widget _buildServiceDeskTab() {
    return RefreshIndicator(
      onRefresh: _loadSupportTickets,
      child: _supportTickets.isEmpty
          ? ListView(
              children: const [
                SizedBox(height: 180),
                Center(child: Text('No service requests yet.')),
              ],
            )
          : ListView.builder(
              padding: const EdgeInsets.all(12),
              itemCount: _supportTickets.length,
              itemBuilder: (context, index) {
                final ticket = _supportTickets[index];
                final resolved = ticket['status'] == 'resolved';
                return Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(
                            resolved
                                ? Icons.check_circle_outline
                                : Icons.support_agent_outlined,
                          ),
                          title: Text('${ticket['subject'] ?? 'Help request'}'),
                          subtitle: Text(
                            '${ticket['full_name'] ?? 'Member'}'
                            '${ticket['contact']?.toString().isNotEmpty == true ? ' • ${ticket['contact']}' : ''}'
                            '\n${ticket['created_at'] ?? ''}'
                            '\nStatus: ${resolved ? 'Resolved' : 'Open'}',
                          ),
                          isThreeLine: true,
                          trailing: IconButton(
                            tooltip: resolved ? 'View reply' : 'Reply',
                            icon: Icon(
                              resolved
                                  ? Icons.visibility_outlined
                                  : Icons.reply,
                            ),
                            onPressed: () => _replyToSupportTicket(ticket),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          child: Text('${ticket['message'] ?? ''}'),
                        ),
                        if (ticket['reply']?.toString().isNotEmpty == true)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
                            child: Text(
                              'Service Desk reply: ${ticket['reply']}',
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                );
              },
            ),
    );
  }

  Widget _usersTabBody() {
    return RefreshIndicator(
      onRefresh: _loadUsers,
      child: _users.isEmpty
          ? const Center(child: Text('No users found.'))
          : ListView.builder(
              itemCount: _users.length,
              itemBuilder: (context, index) {
                final user = _users[index];
                final isAdmin = user['is_admin'] == true;
                final isVerified = user['is_verified'] == true;
                final isSuspended = user['is_suspended'] == true;
                return Card(
                  margin: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  child: ListTile(
                    leading: CircleAvatar(
                      child: Text(
                        '${user['full_name']?.toString().isNotEmpty == true ? user['full_name'][0] : '?'}'
                            .toUpperCase(),
                      ),
                    ),
                    title: Text(
                      '${user['full_name'] ?? 'Unknown'}',
                      style: TextStyle(
                        fontWeight: isAdmin
                            ? FontWeight.w800
                            : FontWeight.normal,
                        color: isAdmin ? Colors.indigo : null,
                      ),
                    ),
                    subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text('${user['phone_or_email'] ?? ''}'),
                        Text(
                          'Admin: ${isAdmin ? 'Yes' : 'No'} • '
                          'Blue Tick: ${isVerified ? 'Yes' : 'No'} • '
                          'Suspended: ${isSuspended ? 'Yes' : 'No'}',
                          style: TextStyle(
                            fontSize: 12,
                            color: isSuspended ? Colors.red : null,
                          ),
                        ),
                        if (widget.isDeveloper)
                          TextButton.icon(
                            onPressed: () => _setUserStatus(
                              int.parse('${user['id']}'),
                              isAdmin: !isAdmin,
                            ),
                            icon: Icon(
                              isAdmin
                                  ? Icons.remove_moderator_outlined
                                  : Icons.admin_panel_settings_outlined,
                              size: 18,
                            ),
                            label: Text(
                              isAdmin ? 'Remove Admin' : 'Promote to Admin',
                            ),
                          ),
                      ],
                    ),
                    trailing: Wrap(
                      spacing: 8,
                      children: [
                        Switch(
                          value: isVerified,
                          onChanged: (value) => _setUserStatus(
                            int.parse('${user['id']}'),
                            isVerified: value,
                          ),
                        ),
                        if (!isSuspended)
                          IconButton(
                            icon: const Icon(Icons.block, color: Colors.red),
                            tooltip: 'Suspend account',
                            onPressed: () => _setUserStatus(
                              int.parse('${user['id']}'),
                              isSuspended: true,
                            ),
                          )
                        else
                          IconButton(
                            icon: const Icon(
                              Icons.block_outlined,
                              color: Colors.green,
                            ),
                            tooltip: 'Unsuspend account',
                            onPressed: () => _setUserStatus(
                              int.parse('${user['id']}'),
                              isSuspended: false,
                            ),
                          ),
                      ],
                    ),
                  ),
                );
              },
            ),
    );
  }

  bool _isAuditVideo(Map<String, dynamic> message) {
    final mediaUrl = message['media_preview']?.toString();
    final path = mediaUrl == null
        ? ''
        : Uri.tryParse(mediaUrl)?.path.toLowerCase() ?? mediaUrl.toLowerCase();
    return message['message_type'] == 'video' ||
        path.endsWith('.mp4') ||
        path.endsWith('.mov') ||
        path.endsWith('.webm') ||
        path.endsWith('.m4v');
  }

  bool _isAuditImage(Map<String, dynamic> message) {
    final mediaUrl = message['media_preview']?.toString();
    final path = mediaUrl == null
        ? ''
        : Uri.tryParse(mediaUrl)?.path.toLowerCase() ?? mediaUrl.toLowerCase();
    return message['message_type'] == 'image' ||
        path.endsWith('.jpg') ||
        path.endsWith('.jpeg') ||
        path.endsWith('.png') ||
        path.endsWith('.webp') ||
        path.endsWith('.gif');
  }

  Future<void> _showAuditDetails(Map<String, dynamic> message) async {
    final isAlert = message['record_type'] == 'security_alert';
    final mediaUrl = message['media_preview']?.toString();
    final content = message['content']?.toString() ?? '';
    final resolvedMediaUrl = mediaUrl == null
        ? null
        : widget.api.resolveUrl(mediaUrl);

    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(isAlert ? 'Security alert details' : 'Message inspection'),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('From: ${message['sender_name'] ?? 'Unknown user'}'),
                Text('To: ${message['recipient_name'] ?? 'Unknown user'}'),
                const SizedBox(height: 8),
                Text('Time: ${message['created_at'] ?? 'Unknown'}'),
                if (message['status'] != null) ...[
                  const SizedBox(height: 8),
                  Chip(label: Text('${message['status']}'.toUpperCase())),
                ],
                if (message['alert_type'] != null) ...[
                  const SizedBox(height: 8),
                  Text('Alert type: ${message['alert_type']}'),
                ],
                const SizedBox(height: 10),
                SelectableText(content.isEmpty ? '(No text content)' : content),
                if (resolvedMediaUrl != null) ...[
                  const SizedBox(height: 14),
                  if (_isAuditVideo(message))
                    InteractiveVideoPlayer(url: resolvedMediaUrl, height: 240)
                  else if (_isAuditImage(message))
                    ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: Image.network(
                        resolvedMediaUrl,
                        fit: BoxFit.contain,
                        filterQuality: FilterQuality.high,
                        errorBuilder: (context, error, stackTrace) =>
                            const Text('Media preview could not be loaded.'),
                      ),
                    )
                  else
                    SelectableText('Media: $resolvedMediaUrl'),
                ],
              ],
            ),
          ),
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

  Widget _auditTabBody() {
    return RefreshIndicator(
      onRefresh: _loadAuditMessages,
      child: _auditMessages.isEmpty
          ? const Center(child: Text('No audit messages.'))
          : ListView.builder(
              itemCount: _auditMessages.length,
              itemBuilder: (context, index) {
                final msg = _auditMessages[index];
                final isAlert = msg['record_type'] == 'security_alert';
                final content = msg['content']?.toString() ?? '';
                final preview = msg['media_preview']?.toString();
                return Card(
                  margin: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  child: ListTile(
                    leading: isAlert
                        ? const Icon(Icons.security_rounded)
                        : preview != null && _isAuditImage(msg)
                        ? ClipRRect(
                            borderRadius: BorderRadius.circular(6),
                            child: Image.network(
                              widget.api.resolveUrl(preview),
                              width: 48,
                              height: 48,
                              fit: BoxFit.cover,
                              filterQuality: FilterQuality.high,
                              errorBuilder: (context, error, stackTrace) =>
                                  const Icon(Icons.broken_image_outlined),
                            ),
                          )
                        : Icon(
                            preview != null
                                ? Icons.perm_media_outlined
                                : Icons.message_outlined,
                          ),
                    title: Text(
                      isAlert
                          ? 'Security alert: ${msg['alert_type'] ?? 'Account activity'}'
                          : '${msg['sender_name'] ?? 'Unknown'} → ${msg['recipient_name'] ?? 'Unknown'}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          content.isEmpty ? 'Shared media' : content,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 4),
                        Wrap(
                          spacing: 8,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Chip(
                              visualDensity: VisualDensity.compact,
                              label: Text('${msg['status'] ?? 'unknown'}'),
                            ),
                            Text(
                              '${msg['created_at'] ?? ''}',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ],
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => _showAuditDetails(msg),
                  ),
                );
              },
            ),
    );
  }

  Widget _verificationTabBody() {
    return RefreshIndicator(
      onRefresh: _loadVerificationRequests,
      child: _verificationRequests.isEmpty
          ? const Center(child: Text('No pending verification requests.'))
          : ListView.builder(
              itemCount: _verificationRequests.length,
              itemBuilder: (context, index) {
                final req = _verificationRequests[index];
                return Card(
                  margin: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  child: ListTile(
                    title: Text('${req['reason'] ?? 'Verification request'}'),
                    subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text('User ID: ${req['user_id'] ?? ''}'),
                        Text(
                          'Friends/followers: '
                          '${req['connection_count'] ?? 0} / '
                          '${req['minimum_connections'] ?? 0}'
                          '${req['eligible'] == true ? ' · Eligible' : ' · Requirement not met'}',
                          style: TextStyle(
                            color: req['eligible'] == true
                                ? Colors.green.shade700
                                : Theme.of(context).colorScheme.error,
                          ),
                        ),
                        Text(
                          '${req['created_at'] ?? ''}',
                          style: const TextStyle(
                            fontSize: 11,
                            color: Colors.grey,
                          ),
                        ),
                      ],
                    ),
                    trailing:
                        _sendingPaymentDetails.contains(
                          int.tryParse('${req['id']}'),
                        )
                        ? const SizedBox.square(
                            dimension: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : PopupMenuButton<String>(
                            onSelected: (action) {
                              final id = int.parse('${req['id']}');
                              if (action == 'payment_details') {
                                unawaited(_sendVerificationPaymentDetails(id));
                              } else {
                                unawaited(_decideVerification(id, action));
                              }
                            },
                            itemBuilder: (context) => const [
                              PopupMenuItem(
                                value: 'payment_details',
                                child: Text('Send Payment Details'),
                              ),
                              PopupMenuItem(
                                value: 'approved',
                                child: Text('Approve'),
                              ),
                              PopupMenuItem(
                                value: 'declined',
                                child: Text('Decline'),
                              ),
                            ],
                          ),
                  ),
                );
              },
            ),
    );
  }
}
