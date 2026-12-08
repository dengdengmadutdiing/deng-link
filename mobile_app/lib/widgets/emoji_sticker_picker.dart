import 'package:flutter/material.dart';

class DengLinkEmojiChoice {
  const DengLinkEmojiChoice({
    required this.symbol,
    required this.label,
    required this.insertText,
    this.stickerId,
    this.sendAsSticker = false,
  });

  final String symbol;
  final String label;
  final String insertText;
  final String? stickerId;
  final bool sendAsSticker;

  DengLinkEmojiChoice asSticker() => DengLinkEmojiChoice(
    symbol: symbol,
    label: label,
    insertText: insertText,
    stickerId: stickerId,
    sendAsSticker: true,
  );

  String get messageText => sendAsSticker && stickerId != null
      ? '[[DL_STICKER:$stickerId]]'
      : insertText;
}

class DengLinkEmojiCategory {
  const DengLinkEmojiCategory(this.title, this.choices);

  final String title;
  final List<DengLinkEmojiChoice> choices;
}

List<DengLinkEmojiChoice> _emojiChoices(String category, String symbols) {
  return List<DengLinkEmojiChoice>.unmodifiable(
    symbols
        .split(RegExp(r'\s+'))
        .where((symbol) => symbol.isNotEmpty)
        .map(
          (symbol) => DengLinkEmojiChoice(
            symbol: symbol,
            label: '$category emoji',
            insertText: symbol,
          ),
        ),
  );
}

final dengLinkEmojiCategories = List<DengLinkEmojiCategory>.unmodifiable([
  DengLinkEmojiCategory(
    'Smileys & Emotion',
    _emojiChoices(
      'Smileys and emotion',
      '''
😀 😃 😄 😁 😆 😅 😂 🤣 🥲 ☺️ 😊 😇 🙂 🙃 😉 😌 😍 🥰 😘 😗 😙 😚 😋 😛 😜 🤪 😝 🤑 🤗 🤭 🫢 🫣 🤫 🤔 🫡 🤐 🤨 😐 😑 😶 🫥 😏 😒 🙄 😬 😮‍💨 🤥 😔 😪 🤤 😴 😷 🤒 🤕 🤢 🤮 🤧 🥵 🥶 🥴 😵 🤯 😎 🥸 🤓 🧐 😕 🫤 😟 🙁 ☹️ 😮 😯 😲 😳 🥺 🥹 😦 😧 😨 😰 😥 😢 😭 😱 😖 😣 😞 😓 😩 😫 🥱 😤 😡 😠 🤬 😈 👿 💀 ☠️ 👻 👽 🤖 💩 🎃
''',
    ),
  ),
  DengLinkEmojiCategory(
    'People & Gestures',
    _emojiChoices(
      'People and gestures',
      '''
👋 🤚 🖐️ ✋ 🖖 🫱 🫲 🫳 🫴 👌 🤌 🤏 ✌️ 🤞 🫰 🤟 🤘 🤙 👈 👉 👆 🖕 👇 ☝️ 🫵 👍 👎 ✊ 👊 🤛 🤜 👏 🙌 🫶 👐 🤲 🙏 ✍️ 💅 🤳 💪 🦾 🦿 🦵 🦶 👂 🦻 👃 🧠 🫀 🫁 🦷 🦴 👀 👁️ 👅 👄 🫦 👶 🧒 👦 👧 🧑 👨 👩 🧔 👴 👵 🧓 🧕 👳 👮 🕵️ 💂 🥷 👷 🤴 👸 🧑‍⚕️ 👨‍⚕️ 👩‍⚕️ 👨‍🎓 👩‍🎓 🧑‍🏫 👨‍🏫 👩‍🏫 🧑‍🌾 👩‍🌾 👨‍🍳 👩‍🍳 🧑‍💻 👨‍💻 👩‍💻 👨‍🚀 👩‍🚀 🧑‍🚒 👮‍♀️ 👮‍♂️ 🧑‍🤝‍🧑 👫 👬 👭 💏 💑 👪 🧍 🧎 🚶 🏃 💃 🕺 🧘 🛀 🛌 🤰 🫄 🫃 🧑‍🦽 🧑‍🦼 🧑‍🦯
''',
    ),
  ),
  DengLinkEmojiCategory(
    'Hearts & Love',
    _emojiChoices(
      'Hearts and love',
      '''
💋 💌 💘 💝 💖 💗 💓 💞 💕 💟 ❣️ 💔 ❤️‍🔥 ❤️‍🩹 ❤️ 🩷 🧡 💛 💚 💙 🩵 💜 🤎 🖤 🩶 🤍 🫀 💑 👩‍❤️‍👩 👨‍❤️‍👨 👩‍❤️‍👨 💏 👩‍❤️‍💋‍👨 👨‍❤️‍💋‍👨 👩‍❤️‍💋‍👩 🫂 🤗 💐 🌹 🥀 🌷 🌺 🌸 🌼 🌻 💮 🪷
''',
    ),
  ),
  DengLinkEmojiCategory(
    'Celebration & Party',
    _emojiChoices(
      'Celebration and party',
      '''
🎉 🎊 🎈 🎂 🎁 🎄 🎆 🎇 🧨 ✨ 🎐 🎏 🎀 🎗️ 🎟️ 🎫 🎖️ 🏆 🥇 🥈 🥉 🏅 🏆 🪅 🪩 🥳 🤩 🥂 🍾 🥁 🎤 🎧 🎼 🎵 🎶 🪇 🪘 🎷 🎺 🪗 🎸 🪕 🎻 🛝 🎠 🎡 🎢 🎭 🎪
''',
    ),
  ),
  DengLinkEmojiCategory(
    'Animals & Nature',
    _emojiChoices(
      'Animals and nature',
      '''
🐶 🐱 🐭 🐹 🐰 🦊 🐻 🐼 🐻‍❄️ 🐨 🐯 🦁 🐮 🐷 🐸 🐵 🙈 🙉 🙊 🐒 🦍 🦧 🐔 🐧 🐦 🐤 🐣 🐥 🦆 🦅 🦉 🦇 🐺 🐗 🐴 🦄 🫎 🫏 🐝 🪱 🐛 🦋 🐌 🪲 🐞 🐜 🪰 🪻 🪳 🦟 🦗 🕷️ 🕸️ 🦂 🐢 🐍 🦎 🦖 🦕 🐙 🦑 🦐 🦞 🦀 🪼 🐠 🐟 🐡 🐬 🦈 🐳 🐋 🦭 🐊 🐅 🐆 🦓 🦍 🐘 🦣 🦛 🦏 🐪 🐫 🦒 🦘 🦬 🐃 🐂 🐄 🐎 🐖 🐏 🐑 🦙 🐐 🦌 🐕 🦮 🐕‍🦺 🐩 🐈 🐈‍⬛ 🪶 🪽 🐓 🦃 🦤 🦚 🦜 🦢 🪿 🦩 🕊️ 🐇 🦝 🦨 🦡 🦫 🦦 🦥 🐁 🐀 🐿️ 🦔 🌵 🎄 🌲 🌳 🌴 🪵 🌱 🌿 ☘️ 🍀 🎍 🪴 🎋 🍃 🍂 🍁 🍄 🪺 🪹 🌾 💐 🌷 🌹 🥀 🪻 🌺 🌸 🌼 🌻 🌞 🌝 🌛 🌜 🌚 🌕 🌖 🌗 🌘 🌑 🌒 🌓 🌔 🌙 🌎 🌍 🌏 🪐 💫 ⭐ 🌟 ✨ ⚡ ☄️ 💥 🔥 🌪️ 🌈 ☀️ 🌤️ ⛅ 🌥️ ☁️ 🌦️ 🌧️ ⛈️ 🌩️ 🌨️ ❄️ ☃️ ⛄ 🌬️ 💨 💧 💦 ☔ 🌊
''',
    ),
  ),
  DengLinkEmojiCategory(
    'Food & Drink',
    _emojiChoices(
      'Food and drink',
      '''
🍏 🍎 🍐 🍊 🍋 🍋‍🟩 🍌 🍉 🍇 🍓 🫐 🍈 🍒 🍑 🥭 🍍 🥥 🥝 🍅 🫒 🥑 🍆 🥔 🥕 🌽 🌶️ 🫑 🥒 🥬 🥦 🧄 🧅 🍄 🥜 🫘 🌰 🍞 🥐 🥖 🫓 🥨 🥯 🥞 🧇 🧀 🍖 🍗 🥩 🥓 🍔 🍟 🍕 🌭 🥪 🌮 🌯 🫔 🥙 🧆 🥚 🍳 🥘 🍲 🫕 🥣 🥗 🍿 🧈 🧂 🥫 🍱 🍘 🍙 🍚 🍛 🍜 🍝 🍠 🍢 🍣 🍤 🍥 🥮 🍡 🥟 🥠 🥡 🦪 🍦 🍧 🍨 🍩 🍪 🎂 🍰 🧁 🥧 🍫 🍬 🍭 🍮 🍯 🍼 🥛 ☕ 🫖 🍵 🍶 🍾 🍷 🍸 🍹 🍺 🍻 🥂 🥃 🫗 🥤 🧋 🧃 🧉 🧊
''',
    ),
  ),
  DengLinkEmojiCategory(
    'Travel & Places',
    _emojiChoices(
      'Travel and places',
      '''
🚗 🚕 🚙 🚌 🚎 🏎️ 🚓 🚑 🚒 🚐 🛻 🚚 🚛 🚜 🦯 🦽 🦼 🛴 🚲 🛵 🏍️ 🛺 🚨 🚔 🚍 🚘 🚖 🚡 🚠 🚟 🚃 🚋 🚞 🚝 🚄 🚅 🚈 🚂 🚆 🚇 🚊 🚉 ✈️ 🛫 🛬 🛩️ 💺 🛰️ 🚀 🛸 🚁 🛶 ⛵ 🚤 🛥️ 🛳️ ⛴️ 🚢 ⚓ 🛟 ⛽ 🚧 🚦 🚥 🚏 🗺️ 🗿 🗽 🗼 🏰 🏯 🏟️ 🎡 🎢 🎠 ⛲ 🏖️ 🏝️ 🏜️ 🌋 ⛰️ 🏔️ 🗻 🏕️ ⛺ 🛖 🏠 🏡 🏘️ 🏚️ 🏗️ 🏭 🏢 🏬 🏣 🏤 🏥 🏦 🏨 🏪 🏫 🏩 💒 🏛️ ⛪ 🕌 🛕 🕍 ⛩️ 🕋 ⛱️ 🌅 🌄 🌇 🌆 🏙️ 🌃 🌉 🌌 🌠 🎇 🎆 🌁
''',
    ),
  ),
  DengLinkEmojiCategory(
    'Flags',
    _emojiChoices(
      'Flags',
      '''
🏳️ 🏴 🏁 🚩 🏳️‍🌈 🏳️‍⚧️ 🏴‍☠️ 🇸🇸 🇸🇩 🇺🇬 🇰🇪 🇪🇹 🇨🇩 🇨🇫 🇹🇿 🇷🇼 🇧🇮 🇪🇷 🇩🇯 🇸🇴 🇳🇬 🇬🇭 🇿🇦 🇪🇬 🇲🇦 🇩🇿 🇹🇳 🇱🇾 🇸🇳 🇨🇲 🇨🇮 🇲🇱 🇳🇪 🇹🇩 🇸🇦 🇦🇪 🇶🇦 🇰🇼 🇪🇬 🇬🇧 🇺🇸 🇨🇦 🇲🇽 🇧🇷 🇦🇷 🇨🇱 🇨🇴 🇵🇪 🇫🇷 🇩🇪 🇮🇹 🇪🇸 🇵🇹 🇳🇱 🇧🇪 🇨🇭 🇸🇪 🇳🇴 🇩🇰 🇫🇮 🇺🇦 🇵🇱 🇹🇷 🇬🇷 🇷🇺 🇮🇳 🇵🇰 🇧🇩 🇨🇳 🇯🇵 🇰🇷 🇹🇭 🇻🇳 🇵🇭 🇮🇩 🇲🇾 🇸🇬 🇦🇺 🇳🇿
''',
    ),
  ),
]);

final dengLinkStickerChoices = List<DengLinkEmojiChoice>.unmodifiable([
  const DengLinkEmojiChoice(
    symbol: '👋',
    label: 'Cï baak greeting',
    insertText: 'Cï baak',
    stickerId: 'cibaak_greeting',
  ),
  const DengLinkEmojiChoice(
    symbol: '🤝',
    label: 'Kudual greeting',
    insertText: 'Kudual',
    stickerId: 'kudual_greeting',
  ),
  const DengLinkEmojiChoice(
    symbol: '🌙',
    label: 'Salaam greeting',
    insertText: 'As-salamu alaykum',
    stickerId: 'salaam_greeting',
  ),
  const DengLinkEmojiChoice(
    symbol: '🇸🇸',
    label: 'South Sudan pride',
    insertText: 'South Sudan 🇸🇸',
    stickerId: 'south_sudan_flag',
  ),
  const DengLinkEmojiChoice(
    symbol: '🕊️',
    label: 'Peace for South Sudan',
    insertText: 'Peace for South Sudan',
    stickerId: 'peace_dove',
  ),
  const DengLinkEmojiChoice(
    symbol: '🥁',
    label: 'Community drum',
    insertText: 'Community drum',
    stickerId: 'community_drum',
  ),
  const DengLinkEmojiChoice(
    symbol: '☕',
    label: 'Coffee greeting',
    insertText: 'Coffee together?',
    stickerId: 'coffee_greeting',
  ),
  const DengLinkEmojiChoice(
    symbol: '✨',
    label: 'Congratulations',
    insertText: 'Congratulations!',
    stickerId: 'congratulations',
  ),
  const DengLinkEmojiChoice(
    symbol: '🌟',
    label: 'Eid Mubarak',
    insertText: 'Eid Mubarak',
    stickerId: 'eid_mubarak',
  ),
  const DengLinkEmojiChoice(
    symbol: '💪',
    label: 'Stay strong',
    insertText: 'Stay strong!',
    stickerId: 'stay_strong',
  ),
  const DengLinkEmojiChoice(
    symbol: '🙏',
    label: 'Thank you',
    insertText: 'Thank you',
    stickerId: 'thank_you',
  ),
  const DengLinkEmojiChoice(
    symbol: '🎉',
    label: 'Celebration',
    insertText: 'Let us celebrate!',
    stickerId: 'celebration',
  ),
  const DengLinkEmojiChoice(
    symbol: '❤️',
    label: 'Sending love',
    insertText: 'Sending love',
    stickerId: 'sending_love',
  ),
  const DengLinkEmojiChoice(
    symbol: '🤗',
    label: 'Warm welcome',
    insertText: 'A warm welcome!',
    stickerId: 'warm_welcome',
  ),
  const DengLinkEmojiChoice(
    symbol: '🌅',
    label: 'Good morning',
    insertText: 'Good morning!',
    stickerId: 'good_morning',
  ),
  const DengLinkEmojiChoice(
    symbol: '🌙',
    label: 'Good night',
    insertText: 'Good night',
    stickerId: 'good_night',
  ),
  const DengLinkEmojiChoice(
    symbol: '🫶',
    label: 'Community love',
    insertText: 'Community love',
    stickerId: 'community_love',
  ),
  const DengLinkEmojiChoice(
    symbol: '🤝',
    label: 'Together we rise',
    insertText: 'Together we rise',
    stickerId: 'together_we_rise',
  ),
  const DengLinkEmojiChoice(
    symbol: '🕊️',
    label: 'Choose peace',
    insertText: 'Choose peace',
    stickerId: 'choose_peace',
  ),
  const DengLinkEmojiChoice(
    symbol: '📣',
    label: 'Community voice',
    insertText: 'Community voice',
    stickerId: 'community_voice',
  ),
  const DengLinkEmojiChoice(
    symbol: '🏡',
    label: 'Home and belonging',
    insertText: 'Home and belonging',
    stickerId: 'home_belonging',
  ),
  const DengLinkEmojiChoice(
    symbol: '🌍',
    label: 'Connected worldwide',
    insertText: 'Connected worldwide',
    stickerId: 'connected_worldwide',
  ),
  const DengLinkEmojiChoice(
    symbol: '🧡',
    label: 'Orange heart',
    insertText: 'With love',
    stickerId: 'orange_heart',
  ),
  const DengLinkEmojiChoice(
    symbol: '💙',
    label: 'Blue heart',
    insertText: 'Blue heart for you',
    stickerId: 'blue_heart',
  ),
  const DengLinkEmojiChoice(
    symbol: '💛',
    label: 'Yellow heart',
    insertText: 'You brighten my day',
    stickerId: 'yellow_heart',
  ),
  const DengLinkEmojiChoice(
    symbol: '🌻',
    label: 'Sunshine',
    insertText: 'Sending sunshine',
    stickerId: 'sending_sunshine',
  ),
  const DengLinkEmojiChoice(
    symbol: '⭐',
    label: 'Shine bright',
    insertText: 'Shine bright',
    stickerId: 'shine_bright',
  ),
  const DengLinkEmojiChoice(
    symbol: '🛡️',
    label: 'Courage',
    insertText: 'Courage and hope',
    stickerId: 'courage_hope',
  ),
  const DengLinkEmojiChoice(
    symbol: '🎓',
    label: 'Proud of you',
    insertText: 'Proud of you!',
    stickerId: 'proud_of_you',
  ),
  const DengLinkEmojiChoice(
    symbol: '🎂',
    label: 'Birthday wishes',
    insertText: 'Happy birthday!',
    stickerId: 'birthday_wishes',
  ),
  const DengLinkEmojiChoice(
    symbol: '👏',
    label: 'Well done',
    insertText: 'Well done!',
    stickerId: 'well_done',
  ),
  const DengLinkEmojiChoice(
    symbol: '🥳',
    label: 'Big celebration',
    insertText: 'Big celebration!',
    stickerId: 'big_celebration',
  ),
  const DengLinkEmojiChoice(
    symbol: '🌈',
    label: 'Hopeful days',
    insertText: 'Hopeful days ahead',
    stickerId: 'hopeful_days',
  ),
  const DengLinkEmojiChoice(
    symbol: '🕯️',
    label: 'Remembering together',
    insertText: 'Remembering together',
    stickerId: 'remembering_together',
  ),
  const DengLinkEmojiChoice(
    symbol: '🫂',
    label: 'Sending a hug',
    insertText: 'Sending a hug',
    stickerId: 'sending_a_hug',
  ),
  const DengLinkEmojiChoice(
    symbol: '🥂',
    label: 'Cheers',
    insertText: 'Cheers to us!',
    stickerId: 'cheers_to_us',
  ),
]);

DengLinkEmojiChoice? dengLinkStickerFromMessage(String message) {
  for (final choice in dengLinkStickerChoices) {
    if (choice.stickerId != null &&
        message == '[[DL_STICKER:${choice.stickerId}]]') {
      return choice.asSticker();
    }
  }
  return null;
}

Future<DengLinkEmojiChoice?> showDengLinkEmojiPicker(
  BuildContext context, {
  bool allowStickers = false,
}) {
  return showModalBottomSheet<DengLinkEmojiChoice>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (context) => DefaultTabController(
      length: dengLinkEmojiCategories.length,
      child: _DengLinkEmojiPicker(allowStickers: allowStickers),
    ),
  );
}

class _DengLinkEmojiPicker extends StatefulWidget {
  const _DengLinkEmojiPicker({required this.allowStickers});

  final bool allowStickers;

  @override
  State<_DengLinkEmojiPicker> createState() => _DengLinkEmojiPickerState();
}

class _DengLinkEmojiPickerState extends State<_DengLinkEmojiPicker> {
  String _query = '';

  List<DengLinkEmojiChoice> get _searchResults {
    final query = _query.trim().toLowerCase();
    final choices = <DengLinkEmojiChoice>[
      for (final category in dengLinkEmojiCategories) ...category.choices,
      if (widget.allowStickers) ...dengLinkStickerChoices,
    ];
    return choices
        .where(
          (choice) =>
              choice.label.toLowerCase().contains(query) ||
              choice.symbol.contains(query),
        )
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * .78,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: Text(
                'Emojis & Cultural Stickers',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: TextField(
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.search),
                  hintText: 'Search emojis and stickers',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
                onChanged: (value) => setState(() => _query = value),
              ),
            ),
            const SizedBox(height: 8),
            TabBar(
              isScrollable: true,
              tabs: [
                for (final category in dengLinkEmojiCategories)
                  Tab(text: category.title),
              ],
            ),
            Expanded(
              child: _query.trim().isNotEmpty
                  ? _buildChoiceList(_searchResults, includeStickers: true)
                  : TabBarView(
                      children: [
                        for (var index = 0;
                            index < dengLinkEmojiCategories.length;
                            index++)
                          _buildCategory(index),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCategory(int index) {
    final category = dengLinkEmojiCategories[index];
    return SingleChildScrollView(
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.allowStickers && index == 0) ...[
            Text(
              'Deng Link Stickers',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: 6),
            _buildChoiceList(dengLinkStickerChoices, includeStickers: true),
            const SizedBox(height: 8),
          ],
          _buildChoiceList(category.choices, includeStickers: false),
        ],
      ),
    );
  }

  Widget _buildChoiceList(
    List<DengLinkEmojiChoice> choices, {
    required bool includeStickers,
  }) {
    if (choices.isEmpty) {
      return const Padding(
        padding: EdgeInsets.all(24),
        child: Center(child: Text('No matching emojis or stickers.')),
      );
    }
    return Wrap(
      alignment: WrapAlignment.center,
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final choice in choices)
          SizedBox(
            width: includeStickers && choice.stickerId != null ? 112 : 76,
            child: Card(
              child: Padding(
                padding: const EdgeInsets.all(5),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      choice.symbol,
                      style: TextStyle(
                        fontSize:
                            includeStickers && choice.stickerId != null
                                ? 32
                                : 28,
                      ),
                    ),
                    Text(
                      choice.label,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        IconButton(
                          tooltip: 'Insert ${choice.label}',
                          visualDensity: VisualDensity.compact,
                          onPressed: () => Navigator.pop(context, choice),
                          icon: const Icon(Icons.add_rounded, size: 18),
                        ),
                        if (widget.allowStickers &&
                            includeStickers &&
                            choice.stickerId != null)
                          IconButton(
                            tooltip: 'Send ${choice.label} sticker',
                            visualDensity: VisualDensity.compact,
                            onPressed: () =>
                                Navigator.pop(context, choice.asSticker()),
                            icon: const Icon(Icons.send_rounded, size: 17),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

void insertAtSelection(TextEditingController controller, String insertion) {
  final value = controller.value;
  final start = value.selection.isValid
      ? value.selection.start
      : value.text.length;
  final end = value.selection.isValid ? value.selection.end : value.text.length;
  final text = value.text.replaceRange(start, end, insertion);
  controller.value = TextEditingValue(
    text: text,
    selection: TextSelection.collapsed(offset: start + insertion.length),
  );
}
