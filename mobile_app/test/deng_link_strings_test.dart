import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/l10n/deng_link_strings.dart';

void main() {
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
