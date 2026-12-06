import 'package:flutter/widgets.dart';

class DengLinkLanguages {
  static const all = [
    'English',
    'Juba Arabic (عربي جوبا)',
    'Arabic (العربية)',
    'Dinka (Thuɔŋjäŋ / Thong Muonyjang)',
    'Nuer (Thok Naath)',
    'Bari (Kutuk na Bari)',
    'Zande (Pazande)',
    'Shilluk (Dhøg Cøllø)',
    'Lotuko (Otuho)',
    'Toposa',
    'Murle',
    'Madi',
    'Acholi',
    'Kiswahili',
    'French (Français)',
    'Spanish (Español)',
    'Portuguese (Português)',
    'Chinese (中文)',
    'Hindi (हिन्दी)',
    'German (Deutsch)',
    'Turkish (Türkçe)',
    'Amharic (አማርኛ)',
    'Italiano (Italian)',
    '日本語 (Japanese)',
    '한국어 (Korean)',
    'Русский (Russian)',
  ];

  static bool isRtl(String language) =>
      language == 'Juba Arabic (عربي جوبا)' || language == 'Arabic (العربية)';
}

class DengLinkStrings {
  DengLinkStrings(this.language);

  final String language;

  static const _english = {
    'login': 'Log In',
    'createAccount': 'Create New Account',
    'linkStream': 'Link Stream',
    'composerPrompt': "What's happening in your world?",
    'connections': 'Connections',
    'linkChat': 'Link Chat',
    'notifications': 'Notifications',
    'settingsPrivacy': 'Deng Link Settings & Help',
  };

  static const _translations = {
    'Juba Arabic (عربي جوبا)': {
      'login': 'تسجيل الدخول',
      'createAccount': 'إنشاء حساب',
      'linkStream': 'رابط الدفق',
      'composerPrompt': 'ماذا يحدث في عالمك؟',
      'connections': 'اتصالات',
      'linkChat': 'ربط الدردشة',
      'notifications': 'الإخطارات',
      'settingsPrivacy': 'إعدادات ومساعدة Deng Link',
    },
    'Arabic (العربية)': {
      'login': 'تسجيل الدخول',
      'createAccount': 'إنشاء حساب',
      'linkStream': 'رابط الدفق',
      'composerPrompt': 'ماذا يحدث في عالمك؟',
      'connections': 'اتصالات',
      'linkChat': 'ربط الدردشة',
      'notifications': 'الإخطارات',
      'settingsPrivacy': 'إعدادات ومساعدة Deng Link',
    },
    'Dinka (Thuɔŋjäŋ / Thong Muonyjang)': {
      'login': 'Lɔ thïn',
      'createAccount': 'Cak Akawn',
      'linkStream': 'Rek de pïu',
      'composerPrompt': 'Yeŋö ye rot looi në pinynhomdu yic?',
      'connections': 'Kä ye röt rek',
      'linkChat': 'Link de jam',
      'notifications': 'Kä ye kɔc lɛ̈k',
      'settingsPrivacy': 'Kä ye tääu thïn & kuɔny de Deng Link',
    },
    'Nuer (Thok Naath)': {
      'login': 'Login',
      'createAccount': 'Ca̱k Akɔn',
      'linkStream': 'Link I̱thti̱riɛm',
      'composerPrompt': 'Ɛŋu mi ci tuɔɔk rɛy ɣɔaadu?',
      'connections': 'Kɔnɛkcini̱',
      'linkChat': 'Link Chat',
      'notifications': 'Nöti̱pi̱këcini̱',
      'settingsPrivacy': 'Thɛttiŋni̱ & kuɔny de Deng Link',
    },
    'Kiswahili': {
      'login': 'Ingia',
      'createAccount': 'Fungua Akaunti',
      'linkStream': 'Mtiririko wa Link',
      'composerPrompt': 'Nini kinatokea katika ulimwengu wako?',
      'connections': 'Miunganisho',
      'linkChat': 'Gumzo la Link',
      'notifications': 'Arifa',
      'settingsPrivacy': 'Mipangilio na Msaada wa Deng Link',
    },
    'French (Français)': {
      'login': 'Connexion',
      'createAccount': 'Créer un compte',
      'linkStream': 'Fil Link',
      'composerPrompt': 'Que se passe-t-il dans votre monde ?',
      'connections': 'Relations',
      'linkChat': 'Discussion Link',
      'notifications': 'Notifications',
      'settingsPrivacy': 'Paramètres et aide Deng Link',
    },
    'Spanish (Español)': {
      'login': 'Iniciar sesión',
      'createAccount': 'Crear cuenta',
      'linkStream': 'Flujo de enlaces',
      'composerPrompt': '¿Qué está pasando en tu mundo?',
      'connections': 'Conexiones',
      'linkChat': 'Chat de Link',
      'notifications': 'Notificaciones',
      'settingsPrivacy': 'Configuración y ayuda de Deng Link',
    },
  };

  static DengLinkStrings of(BuildContext context) {
    final inherited = context
        .dependOnInheritedWidgetOfExactType<DengLinkLocale>();
    return DengLinkStrings(inherited?.language ?? 'English');
  }

  String get login => _value('login');
  String get createAccount => _value('createAccount');
  String get linkStream => _value('linkStream');
  String get composerPrompt => _value('composerPrompt');
  String get connections => _value('connections');
  String get linkChat => _value('linkChat');
  String get notifications => _value('notifications');
  String get settingsPrivacy => _value('settingsPrivacy');

  String _value(String key) => _translations[language]?[key] ?? _english[key]!;
}

class DengLinkLocale extends InheritedWidget {
  const DengLinkLocale({
    required this.language,
    required super.child,
    super.key,
  });

  final String language;

  @override
  bool updateShouldNotify(DengLinkLocale oldWidget) =>
      language != oldWidget.language;
}
