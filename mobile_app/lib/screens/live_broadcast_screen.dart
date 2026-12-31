import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../services/api_service.dart';
import '../services/live_recording_storage.dart';
import '../widgets/responsive_app_frame.dart';
import '../utils/media_session.dart';

class LiveBroadcastScreen extends StatefulWidget {
  const LiveBroadcastScreen({
    required this.api,
    required this.profile,
    super.key,
  });

  final ApiService api;
  final Map<String, dynamic> profile;

  @override
  State<LiveBroadcastScreen> createState() => _LiveBroadcastScreenState();
}

class _LiveBroadcastScreenState extends State<LiveBroadcastScreen> {
  static const _maximumReplayBytes = 50 * 1024 * 1024;

  final RTCVideoRenderer _renderer = RTCVideoRenderer();
  final TextEditingController _commentController = TextEditingController();
  final List<Map<String, dynamic>> _comments = [];
  final Map<int, RTCPeerConnection> _viewerConnections = {};
  final Map<int, List<RTCIceCandidate>> _pendingViewerCandidates = {};
  final Set<int> _viewerRemoteDescriptions = {};
  late final StreamSubscription<Map<String, dynamic>> _eventSubscription;
  MediaStream? _localStream;
  MediaRecorder? _recorder;
  String? _recordingPath;
  Uint8List? _recordedReplay;
  Timer? _durationTimer;
  Timer? _broadcastHeartbeatTimer;
  DateTime? _startedAt;
  int? _broadcastId;
  int _viewerCount = 0;
  bool _rendererReady = false;
  bool _cameraReady = false;
  bool _cameraBusy = true;
  bool _muted = false;
  bool _isLive = false;
  bool _isStarting = false;
  bool _isEnding = false;
  bool _isSendingComment = false;
  bool _recordingActive = false;
  String? _cameraError;
  String? _recordingError;

  @override
  void initState() {
    super.initState();
    _eventSubscription = widget.api.events.listen(_handleEvent);
    unawaited(_prepareCamera());
  }

  @override
  void dispose() {
    _eventSubscription.cancel();
    _durationTimer?.cancel();
    _broadcastHeartbeatTimer?.cancel();
    _commentController.dispose();
    for (final connection in _viewerConnections.values.toList()) {
      unawaited(_closeAndDisposePeerConnection(connection));
    }
    _viewerConnections.clear();
    _pendingViewerCandidates.clear();
    _viewerRemoteDescriptions.clear();
    unawaited(_stopLocalMedia());
    if (_rendererReady) unawaited(_renderer.dispose());
    if (_recordingActive && _recorder != null) {
      unawaited(_recorder!.stop());
    }
    super.dispose();
  }

  Future<void> _prepareCamera() async {
    try {
      if (!_rendererReady) {
        await _renderer.initialize();
        _rendererReady = true;
      }
      final stream = await navigator.mediaDevices.getUserMedia({
        'audio': true,
        'video': {'facingMode': 'user'},
      });
      if (!mounted) {
        for (final track in stream.getTracks()) {
          track.stop();
        }
        await stream.dispose();
        return;
      }
      _localStream = stream;
      _renderer.srcObject = stream;
      setState(() {
        _cameraReady = true;
        _cameraBusy = false;
        _cameraError = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _cameraBusy = false;
        _cameraReady = false;
        _cameraError = 'Camera or microphone access is unavailable. You can still start a live studio broadcast, but it will not include a video replay. Check device permissions and try again.';
      });
    }
  }

  void _handleEvent(Map<String, dynamic> event) {
    final broadcastId = _broadcastId;
    if (broadcastId == null ||
        int.tryParse('${event['broadcast_id']}') != broadcastId) {
      return;
    }
    if (event['type'] == 'error') {
      _showMessage(
        event['detail']?.toString() ?? 'The live participant is unavailable.',
      );
    } else if (event['type'] == 'live_viewer_count') {
      final count = int.tryParse('${event['viewer_count']}');
      if (count != null && mounted) setState(() => _viewerCount = count);
    } else if (event['type'] == 'live_viewer_joined') {
      final viewerId = int.tryParse('${event['viewer_id']}');
      if (viewerId != null) unawaited(_connectViewer(viewerId));
    } else if (event['type'] == 'live_viewer_left') {
      final viewerId = int.tryParse('${event['viewer_id']}');
      if (viewerId != null) unawaited(_closeViewerConnection(viewerId));
    } else if (event['type'] == 'live_signal') {
      final viewerId = int.tryParse('${event['sender_id']}');
      if (viewerId != null) unawaited(_handleViewerSignal(viewerId, event));
    } else if (event['type'] == 'live_comment' &&
        event['comment'] is Map<String, dynamic>) {
      _addComment(event['comment'] as Map<String, dynamic>);
    }
  }

  Future<void> _connectViewer(int viewerId) async {
    if (_viewerConnections.containsKey(viewerId)) return;
    final stream = _localStream;
    if (!_isLive || stream == null) return;
    try {
      final connection = await createPeerConnection({
        'iceServers': await widget.api.getRtcIceServers(),
        'sdpSemantics': 'unified-plan',
      });
      if (!mounted || !_isLive || _viewerConnections.containsKey(viewerId)) {
        await _closeAndDisposePeerConnection(connection);
        return;
      }
      _viewerConnections[viewerId] = connection;
      connection.onIceCandidate = (candidate) =>
          _sendViewerIceCandidate(viewerId, candidate);
      connection.onConnectionState = (state) {
        final value = state.toString().toLowerCase();
        if (value.contains('failed') || value.contains('disconnected')) {
          unawaited(_closeViewerConnection(viewerId));
        }
      };
      for (final track in stream.getTracks()) {
        await connection.addTrack(track, stream);
      }
      final offer = await connection.createOffer();
      await connection.setLocalDescription(offer);
      _sendLiveSignal(viewerId, 'offer', sdp: offer.sdp);
    } catch (error) {
      await _closeViewerConnection(viewerId);
      if (mounted) {
        _showMessage('Could not connect a live viewer: $error');
      }
    }
  }

  Future<void> _handleViewerSignal(
    int viewerId,
    Map<String, dynamic> event,
  ) async {
    final connection = _viewerConnections[viewerId];
    if (connection == null) return;
    try {
      if (event['action'] == 'answer') {
        final sdp = event['sdp'];
        if (sdp is! String || sdp.isEmpty) {
          throw const ApiException('The viewer sent an invalid video answer.');
        }
        await connection.setRemoteDescription(
          RTCSessionDescription(sdp, 'answer'),
        );
        _viewerRemoteDescriptions.add(viewerId);
        for (final candidate
            in _pendingViewerCandidates.remove(viewerId) ??
                const <RTCIceCandidate>[]) {
          await connection.addCandidate(candidate);
        }
      } else if (event['action'] == 'ice_candidate') {
        final candidate = _candidateFromSignal(event);
        if (candidate == null) return;
        if (_viewerRemoteDescriptions.contains(viewerId)) {
          await connection.addCandidate(candidate);
        } else {
          _pendingViewerCandidates
              .putIfAbsent(viewerId, () => [])
              .add(candidate);
        }
      }
    } catch (error) {
      if (mounted) _showMessage('Live stream signaling failed: $error');
    }
  }

  RTCIceCandidate? _candidateFromSignal(Map<String, dynamic> event) {
    final candidate = event['candidate'];
    if (candidate is! String || candidate.isEmpty) return null;
    final mid = event['sdp_mid'];
    final lineIndex = event['sdp_mline_index'];
    return RTCIceCandidate(
      candidate,
      mid is String ? mid : null,
      lineIndex is num ? lineIndex.toInt() : null,
    );
  }

  void _sendViewerIceCandidate(int viewerId, RTCIceCandidate candidate) {
    final value = candidate.candidate;
    if (value == null || value.isEmpty) return;
    _sendLiveSignal(
      viewerId,
      'ice_candidate',
      candidate: value,
      sdpMid: candidate.sdpMid,
      sdpMlineIndex: candidate.sdpMLineIndex,
    );
  }

  void _sendLiveSignal(
    int viewerId,
    String action, {
    String? sdp,
    String? candidate,
    String? sdpMid,
    int? sdpMlineIndex,
  }) {
    final event = <String, dynamic>{
      'type': 'live_signal',
      'broadcast_id': _broadcastId,
      'to_user_id': viewerId,
      'action': action,
    };
    if (sdp != null) event['sdp'] = sdp;
    if (candidate != null) event['candidate'] = candidate;
    if (sdpMid != null) event['sdp_mid'] = sdpMid;
    if (sdpMlineIndex != null) event['sdp_mline_index'] = sdpMlineIndex;
    try {
      widget.api.sendSocketEvent(event);
    } catch (error) {
      if (mounted) _showMessage('Live connection is unavailable: $error');
    }
  }

  Future<void> _closeViewerConnection(int viewerId) async {
    final connection = _viewerConnections.remove(viewerId);
    _pendingViewerCandidates.remove(viewerId);
    _viewerRemoteDescriptions.remove(viewerId);
    if (connection != null) {
      await _closeAndDisposePeerConnection(connection);
    }
  }

  Future<void> _closeAndDisposePeerConnection(
    RTCPeerConnection connection,
  ) async {
    try {
      await connection.close();
    } on Object catch (error) {
      debugPrint('Could not close a live peer connection: $error');
    }
    try {
      await connection.dispose();
    } on Object catch (error) {
      debugPrint('Could not dispose a live peer connection: $error');
    }
  }

  Future<void> _closeViewerConnections() async {
    final viewerIds = _viewerConnections.keys.toList();
    for (final viewerId in viewerIds) {
      await _closeViewerConnection(viewerId);
    }
  }

  void _addComment(Map<String, dynamic> comment) {
    if (!mounted) return;
    final id = comment['id'];
    if (_comments.any((item) => item['id'] == id)) return;
    setState(() {
      _comments.add(comment);
      if (_comments.length > 200) _comments.removeAt(0);
    });
  }

  Future<void> _startBroadcast() async {
    if (_isStarting || _isLive) return;
    setState(() {
      _isStarting = true;
      _recordingError = null;
    });

    String? recordingNotice;
    if (_localStream != null) {
      try {
        await _startRecording();
      } catch (error) {
        recordingNotice = 'Video replay recording could not start: $error';
      }
    }

    try {
      final response = await widget.api.startLiveBroadcast();
      final id = int.tryParse('${response['id']}');
      if (id == null) {
        throw const ApiException(
          'The server started the broadcast without returning its ID.',
        );
      }
      if (!mounted) return;
      setState(() {
        _broadcastId = id;
        _viewerCount = int.tryParse('${response['viewer_count']}') ?? 0;
        _isLive = true;
        _isStarting = false;
        _startedAt = DateTime.now();
      });
      _durationTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
      _broadcastHeartbeatTimer = Timer.periodic(
        const Duration(seconds: 30),
        (_) => unawaited(_heartbeatBroadcast(id)),
      );
      unawaited(_loadComments(id));
      unawaited(_loadViewerCount(id));
      if (recordingNotice != null) {
        setState(() => _recordingError = recordingNotice);
        _showMessage(recordingNotice);
      }
    } catch (error) {
      await _stopRecording();
      if (!mounted) return;
      setState(() => _isStarting = false);
      _showMessage(error is ApiException ? error.message : '$error');
    }
  }

  Future<void> _startRecording() async {
    final stream = _localStream;
    if (stream == null) throw StateError('Camera stream is unavailable.');
    final recorder = MediaRecorder();
    if (kIsWeb) {
      recorder.startWeb(stream);
    } else {
      final videoTracks = stream.getVideoTracks();
      if (videoTracks.isEmpty) {
        throw StateError('No camera track is available.');
      }
      final path = await createLiveRecordingPath();
      await recorder.start(
        path,
        videoTrack: videoTracks.first,
        audioChannel: RecorderAudioChannel.INPUT,
      );
      _recordingPath = path;
    }
    _recorder = recorder;
    _recordingActive = true;
  }

  Future<void> _loadComments(int broadcastId) async {
    try {
      final comments = await widget.api.getLiveComments(broadcastId);
      if (!mounted || _broadcastId != broadcastId) return;
      setState(() {
        _comments
          ..clear()
          ..addAll(comments);
      });
    } catch (error) {
      if (mounted) {
        _showMessage(
          'Could not load live comments: '
          '${error is ApiException ? error.message : error}',
        );
      }
    }
  }

  Future<void> _loadViewerCount(int broadcastId) async {
    try {
      final broadcasts = await widget.api.getActiveLiveBroadcasts();
      final active = broadcasts.where(
        (broadcast) => int.tryParse('${broadcast['id']}') == broadcastId,
      );
      if (active.isEmpty || !mounted || _broadcastId != broadcastId) return;
      final count = int.tryParse('${active.first['viewer_count']}');
      if (count != null) setState(() => _viewerCount = count);
    } catch (error) {
      debugPrint('Could not refresh live viewer count: $error');
    }
  }

  Future<void> _heartbeatBroadcast(int broadcastId) async {
    try {
      await widget.api.heartbeatLiveBroadcast(broadcastId);
    } on Object catch (error) {
      debugPrint('Live broadcast heartbeat failed; retrying: $error');
    }
  }

  Future<void> _sendComment() async {
    final broadcastId = _broadcastId;
    final content = _commentController.text.trim();
    if (broadcastId == null || content.isEmpty || _isSendingComment) return;
    setState(() => _isSendingComment = true);
    try {
      final comment = await widget.api.addLiveComment(broadcastId, content);
      _commentController.clear();
      _addComment(comment);
    } catch (error) {
      if (mounted) {
        _showMessage(error is ApiException ? error.message : '$error');
      }
    } finally {
      if (mounted) setState(() => _isSendingComment = false);
    }
  }

  Future<Uint8List?> _finishRecording() async {
    if (_recordedReplay != null) return _recordedReplay;
    if (!_recordingActive || _recorder == null) return null;

    final recorder = _recorder!;
    _recorder = null;
    _recordingActive = false;
    final result = await recorder.stop();
    if (kIsWeb) {
      if (result is! String || result.isEmpty) {
        throw StateError('The browser did not provide the recorded video.');
      }
      _recordedReplay = await readWebLiveRecording(result);
    } else {
      final path = _recordingPath;
      _recordingPath = null;
      if (path == null) {
        throw StateError('The recorded video file could not be located.');
      }
      _recordedReplay = await readLiveRecording(path);
    }
    if (_recordedReplay!.isEmpty) {
      throw StateError('The recorded video is empty.');
    }
    if (_recordedReplay!.length > _maximumReplayBytes) {
      _recordedReplay = null;
      throw StateError('The replay exceeds the 50 MB upload limit.');
    }
    return _recordedReplay;
  }

  Future<void> _stopRecording() async {
    final recorder = _recorder;
    _recorder = null;
    _recordingActive = false;
    _recordingPath = null;
    if (recorder != null) await recorder.stop();
  }

  Future<void> _stopLocalMedia() async {
    final stream = _localStream;
    _localStream = null;
    if (_rendererReady) _renderer.srcObject = null;
    if (stream == null) return;
    for (final track in stream.getTracks()) {
      track.stop();
    }
    try {
      await stream.dispose();
    } on Object catch (error) {
      debugPrint('Could not dispose the live media stream: $error');
    }
  }

  Future<void> _endBroadcast() async {
    final broadcastId = _broadcastId;
    if (broadcastId == null || _isEnding) return;
    clearBrowserMediaSession();
    _durationTimer?.cancel();
    _broadcastHeartbeatTimer?.cancel();
    setState(() {
      _isEnding = true;
      _isLive = false;
    });

    String? replayWarning;
    Uint8List? replay;
    final mediaCleanup = Future.wait([
      _closeViewerConnections(),
      _stopLocalMedia(),
    ]).timeout(const Duration(seconds: 2));
    final replayRequest = _finishRecording();
    try {
      await mediaCleanup;
    } catch (error) {
      replayWarning = 'The camera or microphone could not be released: $error';
    }

    try {
      replay = await replayRequest.timeout(const Duration(seconds: 4));
    } catch (error) {
      replayWarning ??= 'The video replay could not be saved: $error';
    }

    try {
      await widget.api
          .endLiveBroadcast(
            broadcastId: broadcastId,
            content:
                'Live studio broadcast by '
                '${widget.profile['full_name'] ?? 'a Deng Link member'} has ended.',
            replayBytes: replay,
            replayName: kIsWeb ? 'live_replay.webm' : 'live_replay.mp4',
          )
          .timeout(const Duration(seconds: 25));
    } catch (error) {
      replayWarning ??=
          'The broadcast ended on this device, but the server could not be updated: $error';
    }

    if (!mounted) return;
    setState(() {
      _isEnding = false;
      _broadcastId = null;
    });
    _showMessage(
      replayWarning ?? 'Live broadcast ended. A Link Stream update was saved.',
    );
    Navigator.of(context).pop();
  }

  Future<void> _handleBack() async {
    if (_isEnding) return;
    if (!_isLive) {
      Navigator.of(context).pop();
      return;
    }
    final shouldEnd = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('End live broadcast?'),
        content: const Text(
          'Your broadcast will end and its replay will be saved to Link Stream.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Keep Live'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('End Live'),
          ),
        ],
      ),
    );
    if (shouldEnd == true) await _endBroadcast();
  }

  Future<void> _toggleMute() async {
    final muted = !_muted;
    for (final track
        in _localStream?.getAudioTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = !muted;
    }
    if (mounted) setState(() => _muted = muted);
  }

  Future<void> _flipCamera() async {
    final tracks = _localStream?.getVideoTracks() ?? <MediaStreamTrack>[];
    if (tracks.isEmpty) return;
    try {
      await Helper.switchCamera(tracks.first);
    } catch (error) {
      _showMessage('Could not switch camera: $error');
    }
  }

  String get _elapsed {
    final startedAt = _startedAt;
    if (startedAt == null) return '00:00';
    final elapsed = DateTime.now().difference(startedAt);
    final hours = elapsed.inHours.toString().padLeft(2, '0');
    final minutes = (elapsed.inMinutes % 60).toString().padLeft(2, '0');
    final seconds = (elapsed.inSeconds % 60).toString().padLeft(2, '0');
    return elapsed.inHours > 0
        ? '$hours:$minutes:$seconds'
        : '$minutes:$seconds';
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    return ResponsiveAppFrame(
      child: PopScope(
        canPop: !_isLive && !_isEnding,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) unawaited(_handleBack());
        },
        child: Scaffold(
          backgroundColor: const Color(0xFF10131A),
          body: Stack(
            fit: StackFit.expand,
            children: [
              _buildPreview(),
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.black.withValues(alpha: 0.62),
                      Colors.transparent,
                      Colors.black.withValues(alpha: 0.76),
                    ],
                    stops: const [0, 0.48, 1],
                  ),
                ),
              ),
              SafeArea(
                child: Column(
                  children: [
                    _buildHeader(),
                    if (_cameraError != null || _cameraBusy)
                      _buildFallbackBanner(),
                    const Spacer(),
                    _buildCommentOverlay(),
                    _buildControls(),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPreview() {
    if (_rendererReady && _cameraReady) {
      return RTCVideoView(
        _renderer,
        mirror: true,
        objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
      );
    }
    return const DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF172554), Color(0xFF10131A), Color(0xFF3B0764)],
        ),
      ),
      child: Center(
        child: Icon(Icons.videocam_outlined, color: Colors.white24, size: 96),
      ),
    );
  }

  Widget _buildHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      child: Row(
        children: [
          IconButton(
            tooltip: 'Close live studio',
            onPressed: _handleBack,
            color: Colors.white,
            icon: const Icon(Icons.close),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Text(
              _isLive ? 'Deng Link Live' : 'Live Studio',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 20,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
          if (_isLive) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: const Color(0xFFE53935),
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Text(
                'LIVE',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 12,
                  fontWeight: FontWeight.w900,
                ),
              ),
            ),
            const SizedBox(width: 8),
            _statusChip(Icons.circle, _elapsed, color: Colors.redAccent),
            const SizedBox(width: 8),
            _statusChip(Icons.visibility, '$_viewerCount'),
          ] else
            _statusChip(
              _cameraReady ? Icons.videocam : Icons.videocam_off,
              _cameraReady ? 'Preview' : 'Studio mode',
            ),
        ],
      ),
    );
  }

  Widget _statusChip(IconData icon, String label, {Color? color}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.42),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: color ?? Colors.white),
          const SizedBox(width: 5),
          Text(
            label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFallbackBanner() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 18),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.58),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            const Icon(Icons.info_outline, color: Colors.white70),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                _cameraBusy
                    ? 'Preparing your camera preview...'
                    : _cameraError!,
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
            ),
            if (!_cameraBusy)
              IconButton(
                tooltip: 'Try camera again',
                onPressed: () {
                  setState(() {
                    _cameraBusy = true;
                    _cameraError = null;
                  });
                  unawaited(_prepareCamera());
                },
                color: Colors.white,
                icon: const Icon(Icons.refresh),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildCommentOverlay() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 8, 18, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_comments.isEmpty)
            const Padding(
              padding: EdgeInsets.only(bottom: 12),
              child: Text(
                'Live comments will appear here',
                style: TextStyle(color: Colors.white70, fontSize: 13),
              ),
            )
          else
            SizedBox(
              height: 148,
              child: ListView.builder(
                reverse: true,
                itemCount: _comments.length,
                itemBuilder: (context, index) {
                  final comment = _comments[_comments.length - index - 1];
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.48),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        child: RichText(
                          text: TextSpan(
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 13,
                            ),
                            children: [
                              TextSpan(
                                text:
                                    '${comment['author_name'] ?? 'Deng Link member'}  ',
                                style: const TextStyle(
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                              TextSpan(text: '${comment['content'] ?? ''}'),
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          if (_isLive)
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _commentController,
                    textCapitalization: TextCapitalization.sentences,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) => _sendComment(),
                    style: const TextStyle(color: Colors.white),
                    decoration: InputDecoration(
                      hintText: 'Write a live comment...',
                      hintStyle: const TextStyle(color: Colors.white70),
                      filled: true,
                      fillColor: Colors.black.withValues(alpha: 0.52),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(24),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filled(
                  tooltip: 'Send comment',
                  onPressed: _isSendingComment ? null : _sendComment,
                  icon: _isSendingComment
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.send_rounded),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildControls() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 4, 18, 24),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              _StudioControl(
                icon: _muted ? Icons.mic_off : Icons.mic,
                label: _muted ? 'Unmute' : 'Mute mic',
                onTap: _toggleMute,
              ),
              const SizedBox(width: 28),
              _StudioControl(
                icon: Icons.cameraswitch_outlined,
                label: 'Flip camera',
                onTap: _flipCamera,
              ),
            ],
          ),
          const SizedBox(height: 18),
          SizedBox(
            width: double.infinity,
            height: 52,
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: _isLive
                    ? const Color(0xFFE53935)
                    : const Color(0xFF0D47A1),
                foregroundColor: Colors.white,
              ),
              onPressed: _isStarting || _isEnding
                  ? null
                  : _isLive
                  ? _endBroadcast
                  : _startBroadcast,
              icon: _isStarting || _isEnding
                  ? const SizedBox.square(
                      dimension: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : Icon(
                      _isLive
                          ? Icons.stop_circle_outlined
                          : Icons.wifi_tethering,
                    ),
              label: Text(
                _isStarting
                    ? 'Starting...'
                    : _isEnding
                    ? 'Saving live replay...'
                    : _isLive
                    ? 'End Live'
                    : 'Start Live Stream',
                style: const TextStyle(fontWeight: FontWeight.w800),
              ),
            ),
          ),
          if (_recordingError != null) ...[
            const SizedBox(height: 10),
            Text(
              _recordingError!,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.orangeAccent, fontSize: 12),
            ),
          ],
        ],
      ),
    );
  }
}

class _StudioControl extends StatelessWidget {
  const _StudioControl({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        IconButton.filledTonal(
          onPressed: onTap,
          style: IconButton.styleFrom(
            backgroundColor: Colors.black.withValues(alpha: 0.52),
            foregroundColor: Colors.white,
            fixedSize: const Size(54, 54),
          ),
          icon: Icon(icon),
        ),
        const SizedBox(height: 4),
        Text(label, style: const TextStyle(color: Colors.white, fontSize: 12)),
      ],
    );
  }
}
