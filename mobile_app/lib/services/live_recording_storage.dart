import 'dart:typed_data';

import 'live_recording_storage_stub.dart'
    if (dart.library.io) 'live_recording_storage_io.dart'
    if (dart.library.js_interop) 'live_recording_storage_web.dart'
    as platform;

Future<String> createLiveRecordingPath() => platform.createLiveRecordingPath();

Future<Uint8List> readLiveRecording(String path) =>
    platform.readLiveRecording(path);

Future<Uint8List> readWebLiveRecording(String objectUrl) =>
    platform.readWebLiveRecording(objectUrl);
