import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/l10n/deng_link_strings.dart';
import 'package:mobile_app/widgets/emoji_sticker_picker.dart';

void main() {
  test('provides eight emoji categories and the full sticker set', () {
    expect(dengLinkEmojiCategories, hasLength(8));
    expect(
      dengLinkEmojiCategories
          .expand((category) => category.choices)
          .map((choice) => choice.symbol)
          .toSet()
          .length,
      greaterThanOrEqualTo(300),
    );
    expect(dengLinkStickerChoices.length, greaterThanOrEqualTo(30));
    expect(
      dengLinkEmojiCategories.last.choices.map((choice) => choice.symbol),
      contains('🇸🇸'),
    );
  });

  testWidgets('searches emoji categories and Deng Link stickers', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () =>
                    showDengLinkEmojiPicker(context, allowStickers: true),
                child: const Text('Open picker'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open picker'));
    await tester.pumpAndSettle();

    expect(find.byType(TabBar), findsOneWidget);
    expect(find.byType(TextField), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Flags');
    await tester.pumpAndSettle();

    expect(find.text('Flags emoji'), findsWidgets);
    expect(find.text('Smileys and emotion emoji'), findsNothing);
  });

  test('exposes all requested languages and uses English fallback', () {
    expect(DengLinkLanguages.all, hasLength(26));
    expect(DengLinkLanguages.isRtl('Arabic (العربية)'), isTrue);
    expect(
      DengLinkLanguages.all,
      contains('Dinka (Thuɔŋjäŋ / Thong Muonyjang)'),
    );
    expect(
      DengLinkLanguages.isRtl('Dinka (Thuɔŋjäŋ / Thong Muonyjang)'),
      isFalse,
    );
    expect(
      DengLinkStrings('Bari (Kutuk na Bari)').login,
      DengLinkStrings('English').login,
    );
    expect(DengLinkStrings('French (Français)').login, 'Connexion');
    expect(
      DengLinkStrings('English').settingsPrivacy,
      'Deng Link Settings & Help',
    );
  });

  testWidgets('provides translated strings through locale inheritance', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: DengLinkLocale(
          language: 'Arabic (العربية)',
          child: Directionality(
            textDirection: TextDirection.rtl,
            child: _LoginLabel(),
          ),
        ),
      ),
    );

    expect(find.text('تسجيل الدخول'), findsOneWidget);
    expect(
      tester
          .widget<Directionality>(find.byType(Directionality).last)
          .textDirection,
      TextDirection.rtl,
    );
  });
}

class _LoginLabel extends StatelessWidget {
  const _LoginLabel();

  @override
  Widget build(BuildContext context) {
    return Text(DengLinkStrings.of(context).login);
  }
}
