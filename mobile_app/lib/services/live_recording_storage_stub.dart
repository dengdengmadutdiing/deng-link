import 'dart:typed_data';

Future<String> createLiveRecordingPath() async =>
    throw UnsupportedError('Live recording is unavailable on this platform.');

Future<Uint8List> readLiveRecording(String path) async =>
    throw UnsupportedError('Native live recordings are unavailable.');

Future<Uint8List> readWebLiveRecording(String objectUrl) async =>
    throw UnsupportedError('Browser live recordings are unavailable.');
