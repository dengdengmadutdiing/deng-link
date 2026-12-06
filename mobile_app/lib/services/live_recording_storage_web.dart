import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

Future<String> createLiveRecordingPath() async =>
    throw UnsupportedError('Native live recordings are unavailable.');

Future<Uint8List> readLiveRecording(String path) async =>
    throw UnsupportedError('Native live recordings are unavailable.');

Future<Uint8List> readWebLiveRecording(String objectUrl) async {
  try {
    final response = await web.window.fetch(objectUrl.toJS).toDart;
    if (!response.ok) {
      throw StateError('The browser could not read the recorded video.');
    }
    final buffer = await response.arrayBuffer().toDart;
    return buffer.toDart.asUint8List();
  } finally {
    web.URL.revokeObjectURL(objectUrl);
  }
}
