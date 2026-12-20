import 'package:just_audio/just_audio.dart';

class CallTonePlayer {
  final AudioPlayer _player = AudioPlayer();
  bool _disposed = false;

  static void prepareFromUserGesture() {}

  static Future<void> cancelPrepared() async {}

  Future<void> start({required bool recipientOnline}) async {
    if (_disposed) return;
    await _player.stop();
    await _player.setAsset(
      recipientOnline
          ? 'assets/audio/ringback.wav'
          : 'assets/audio/dialtone.wav',
    );
    await _player.setLoopMode(LoopMode.one);
    await _player.play();
  }

  Future<void> stop() async {
    if (_disposed) return;
    await _player.stop();
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _player.dispose();
  }
}
