import 'package:flutter/foundation.dart';
import 'package:web/web.dart' as web;

void clearBrowserMediaSession() {
  try {
    final session = web.window.navigator.mediaSession;
    session
      ..metadata = null
      ..playbackState = 'none';
  } on Object catch (error) {
    debugPrint('Could not clear browser media-session metadata: $error');
  }
}
