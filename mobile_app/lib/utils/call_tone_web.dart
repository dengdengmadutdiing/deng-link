import 'dart:async';
import 'dart:js_interop';

import 'package:flutter/foundation.dart';
import 'package:web/web.dart' as web;

class CallTonePlayer {
  static web.AudioContext? _preparedContext;

  web.AudioContext? _context;
  Timer? _timer;
  bool _disposed = false;
  int _generation = 0;

  static void prepareFromUserGesture() {
    try {
      final previous = _preparedContext;
      final context = web.AudioContext();
      _preparedContext = context;
      if (previous != null) _closeContext(previous);
      _resumeContext(context);
    } on Object catch (error) {
      debugPrint('Could not prepare call tone audio: $error');
    }
  }

  static Future<void> cancelPrepared() async {
    final context = _preparedContext;
    _preparedContext = null;
    if (context != null) _closeContext(context);
  }

  static void _resumeContext(web.AudioContext context) {
    unawaited(
      context.resume().toDart.then<void>(
        (_) {},
        onError: (Object error) {
          debugPrint('Call tone audio context could not resume: $error');
        },
      ),
    );
  }

  static void _closeContext(web.AudioContext context) {
    unawaited(
      context.close().toDart.then<void>(
        (_) {},
        onError: (Object error) {
          debugPrint('Could not close the call tone audio context: $error');
        },
      ),
    );
  }

  Future<void> start({required bool recipientOnline}) async {
    await stop();
    if (_disposed) return;

    final context = _preparedContext ?? web.AudioContext();
    _preparedContext = null;
    _context = context;
    _resumeContext(context);
    final generation = ++_generation;
    _playCycle(context, recipientOnline);
    _timer = Timer.periodic(
      Duration(milliseconds: recipientOnline ? 3000 : 2400),
      (_) {
        if (!_disposed &&
            generation == _generation &&
            identical(_context, context)) {
          _playCycle(context, recipientOnline);
        }
      },
    );
  }

  void _playCycle(web.AudioContext context, bool recipientOnline) {
    final startTime = context.currentTime;
    _playBeep(
      context,
      frequency: recipientOnline ? 440 : 520,
      startTime: startTime,
      duration: recipientOnline ? 0.16 : 0.22,
    );
    if (recipientOnline) {
      _playBeep(
        context,
        frequency: 440,
        startTime: startTime + 0.3,
        duration: 0.16,
      );
    }
  }

  void _playBeep(
    web.AudioContext context, {
    required double frequency,
    required double startTime,
    required double duration,
  }) {
    final oscillator = context.createOscillator();
    final gain = context.createGain();
    oscillator.frequency.value = frequency;
    gain.gain.setValueAtTime(0.001, startTime);
    gain.gain.linearRampToValueAtTime(0.12, startTime + 0.01);
    gain.gain.linearRampToValueAtTime(0.001, startTime + duration);
    oscillator.connect(gain);
    gain.connect(context.destination);
    oscillator.start(startTime);
    oscillator.stop(startTime + duration);
  }

  Future<void> stop() async {
    _generation++;
    _timer?.cancel();
    _timer = null;
    final context = _context;
    _context = null;
    if (context != null) _closeContext(context);
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await stop();
  }
}
