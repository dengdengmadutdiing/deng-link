import 'package:web/web.dart' as web;

void hideIosStandaloneApkDownload() {
  if (web.document.documentElement?.classList.contains('hide-apk-download') ??
      false) {
    web.document.querySelector('.apk-download')?.setAttribute('hidden', '');
  }
}
