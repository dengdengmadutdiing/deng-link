import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:video_player/video_player.dart';

import '../utils/media_session.dart';

final RouteObserver<ModalRoute<dynamic>> feedVideoRouteObserver =
    RouteObserver<ModalRoute<dynamic>>();

class FeedVideoPlayback {
  static final Set<VideoPlayerController> _controllers = {};
  static final StreamController<bool> _userGestureController =
      StreamController<bool>.broadcast(sync: true);
  static bool _hasUserGesture = false;

  static bool get hasUserGesture => _hasUserGesture;
  static Stream<bool> get userGestures => _userGestureController.stream;

  static void registerUserGesture() {
    if (_hasUserGesture) return;
    _hasUserGesture = true;
    _userGestureController.add(true);
    unawaited(_unlockActiveVideoAudio());
  }

  static Future<void> _unlockActiveVideoAudio() async {
    for (final controller in _controllers.toList()) {
      if (!controller.value.isInitialized || !controller.value.isPlaying) {
        continue;
      }
      try {
        await controller.setVolume(1.0);
      } on Object catch (error) {
        debugPrint('Could not unlock active video audio: $error');
      }
    }
  }

  static void register(VideoPlayerController controller) {
    _controllers.add(controller);
  }

  static void unregister(VideoPlayerController controller) {
    _controllers.remove(controller);
  }

  static void pauseAll() {
    for (final controller in _controllers.toList()) {
      unawaited(pause(controller));
    }
  }

  static Future<void> pause(VideoPlayerController controller) async {
    if (!controller.value.isInitialized || !controller.value.isPlaying) return;
    try {
      await controller.pause();
      clearBrowserMediaSession();
    } on Object catch (error) {
      debugPrint('Could not pause feed video: $error');
    }
  }
}
