import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

Future<String> createLiveRecordingPath() async {
  final directory = await getTemporaryDirectory();
  return '${directory.path}${Platform.pathSeparator}'
      'deng_link_live_${DateTime.now().millisecondsSinceEpoch}.mp4';
}

Future<Uint8List> readLiveRecording(String path) => File(path).readAsBytes();

Future<Uint8List> readWebLiveRecording(String objectUrl) async =>
    throw UnsupportedError('Browser live recordings are unavailable.');
