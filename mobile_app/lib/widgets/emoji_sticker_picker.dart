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

const dengLinkEmojiCategories = [
  DengLinkEmojiCategory('Smileys & Hearts', [
    DengLinkEmojiChoice(symbol: '😀', label: 'Grinning', insertText: '😀'),
    DengLinkEmojiChoice(symbol: '😂', label: 'Laughing', insertText: '😂'),
    DengLinkEmojiChoice(
      symbol: '🥰',
      label: 'Smiling hearts',
      insertText: '🥰',
    ),
    DengLinkEmojiChoice(symbol: '😍', label: 'Heart eyes', insertText: '😍'),
    DengLinkEmojiChoice(symbol: '😢', label: 'Sad', insertText: '😢'),
    DengLinkEmojiChoice(symbol: '😮', label: 'Surprised', insertText: '😮'),
    DengLinkEmojiChoice(symbol: '❤️', label: 'Red heart', insertText: '❤️'),
    DengLinkEmojiChoice(symbol: '💙', label: 'Blue heart', insertText: '💙'),
    DengLinkEmojiChoice(symbol: '💛', label: 'Yellow heart', insertText: '💛'),
    DengLinkEmojiChoice(symbol: '🧡', label: 'Orange heart', insertText: '🧡'),
  ]),
  DengLinkEmojiCategory('South Sudan & Africa Pride', [
    DengLinkEmojiChoice(
      symbol: '🇸🇸',
      label: 'South Sudan Pride',
      insertText: '🇸🇸',
      stickerId: 'south_sudan_flag',
    ),
    DengLinkEmojiChoice(symbol: '🇸🇩', label: 'Sudan', insertText: '🇸🇩'),
    DengLinkEmojiChoice(symbol: '🇺🇬', label: 'Uganda', insertText: '🇺🇬'),
    DengLinkEmojiChoice(symbol: '🇰🇪', label: 'Kenya', insertText: '🇰🇪'),
    DengLinkEmojiChoice(
      symbol: '🥁',
      label: 'Community drum',
      insertText: '🥁',
      stickerId: 'community_drum',
    ),
    DengLinkEmojiChoice(
      symbol: '☕',
      label: 'Coffee',
      insertText: '☕',
      stickerId: 'coffee_greeting',
    ),
    DengLinkEmojiChoice(symbol: '🍵', label: 'Tea', insertText: '🍵'),
    DengLinkEmojiChoice(symbol: '🔱', label: 'Spear', insertText: '🔱'),
    DengLinkEmojiChoice(symbol: '🛡️', label: 'Shield', insertText: '🛡️'),
    DengLinkEmojiChoice(
      symbol: '🕊️',
      label: 'Peace dove',
      insertText: '🕊️',
      stickerId: 'peace_dove',
    ),
    DengLinkEmojiChoice(symbol: '⭐', label: 'Star', insertText: '⭐'),
    DengLinkEmojiChoice(
      symbol: '👋',
      label: 'Cï baak',
      insertText: 'Cï baak',
      stickerId: 'cibaak_greeting',
    ),
    DengLinkEmojiChoice(
      symbol: '🤝',
      label: 'Kudual',
      insertText: 'Kudual',
      stickerId: 'kudual_greeting',
    ),
    DengLinkEmojiChoice(
      symbol: '🌙',
      label: 'As-salamu alaykum',
      insertText: 'As-salamu alaykum',
      stickerId: 'salaam_greeting',
    ),
  ]),
  DengLinkEmojiCategory('Celebrations', [
    DengLinkEmojiChoice(symbol: '🎉', label: 'Party popper', insertText: '🎉'),
    DengLinkEmojiChoice(symbol: '🎊', label: 'Confetti', insertText: '🎊'),
    DengLinkEmojiChoice(symbol: '🎂', label: 'Birthday', insertText: '🎂'),
    DengLinkEmojiChoice(symbol: '🎆', label: 'Fireworks', insertText: '🎆'),
    DengLinkEmojiChoice(symbol: '🏆', label: 'Trophy', insertText: '🏆'),
    DengLinkEmojiChoice(
      symbol: '✨',
      label: 'Congratulations',
      insertText: 'Congratulations ✨',
      stickerId: 'congratulations',
    ),
    DengLinkEmojiChoice(
      symbol: '🌟',
      label: 'Eid Mubarak',
      insertText: 'Eid Mubarak 🌟',
      stickerId: 'eid_mubarak',
    ),
  ]),
  DengLinkEmojiCategory('Gestures & Reactions', [
    DengLinkEmojiChoice(symbol: '🙌', label: 'Raised hands', insertText: '🙌'),
    DengLinkEmojiChoice(symbol: '👏', label: 'Clapping', insertText: '👏'),
    DengLinkEmojiChoice(symbol: '🙏', label: 'Thanks', insertText: '🙏'),
    DengLinkEmojiChoice(symbol: '🤲', label: 'Open hands', insertText: '🤲'),
    DengLinkEmojiChoice(symbol: '👍', label: 'Thumbs up', insertText: '👍'),
    DengLinkEmojiChoice(
      symbol: '🤝',
      label: 'Solidarity',
      insertText: '🤝',
      stickerId: 'solidarity',
    ),
    DengLinkEmojiChoice(symbol: '💪', label: 'Strength', insertText: '💪'),
    DengLinkEmojiChoice(symbol: '❤️', label: 'Love', insertText: '❤️'),
  ]),
];

DengLinkEmojiChoice? dengLinkStickerFromMessage(String message) {
  for (final category in dengLinkEmojiCategories) {
    for (final choice in category.choices) {
      if (choice.stickerId != null &&
          message == '[[DL_STICKER:${choice.stickerId}]]') {
        return choice.asSticker();
      }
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
      child: SafeArea(
        child: SizedBox(
          height: 390,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Text(
                  'Emojis & Cultural Stickers',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                ),
              ),
              TabBar(
                isScrollable: true,
                tabs: [
                  for (final category in dengLinkEmojiCategories)
                    Tab(text: category.title),
                ],
              ),
              Expanded(
                child: TabBarView(
                  children: [
                    for (final category in dengLinkEmojiCategories)
                      SingleChildScrollView(
                        padding: const EdgeInsets.all(12),
                        child: Wrap(
                          alignment: WrapAlignment.center,
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final choice in category.choices)
                              SizedBox(
                                width: 104,
                                child: Card(
                                  child: Padding(
                                    padding: const EdgeInsets.all(6),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          choice.symbol,
                                          style: const TextStyle(fontSize: 28),
                                        ),
                                        Text(
                                          choice.label,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          textAlign: TextAlign.center,
                                          style: Theme.of(context)
                                              .textTheme
                                              .labelSmall,
                                        ),
                                        Row(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          children: [
                                            IconButton(
                                              tooltip: 'Insert ${choice.label}',
                                              visualDensity:
                                                  VisualDensity.compact,
                                              onPressed: () => Navigator.pop(
                                                context,
                                                choice,
                                              ),
                                              icon: const Icon(
                                                Icons.add_rounded,
                                                size: 19,
                                              ),
                                            ),
                                            if (allowStickers &&
                                                choice.stickerId != null)
                                              IconButton(
                                                tooltip:
                                                    'Send ${choice.label} sticker',
                                                visualDensity:
                                                    VisualDensity.compact,
                                                onPressed: () => Navigator.pop(
                                                  context,
                                                  choice.asSticker(),
                                                ),
                                                icon: const Icon(
                                                  Icons.send_rounded,
                                                  size: 17,
                                                ),
                                              ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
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
