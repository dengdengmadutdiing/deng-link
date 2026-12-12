import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../services/api_service.dart';

class LiveViewerScreen extends StatefulWidget {
  const LiveViewerScreen({
    required this.api,
    required this.broadcast,
    super.key,
  });

  final ApiService api;
  final Map<String, dynamic> broadcast;

  @override
  State<LiveViewerScreen> createState() => _LiveViewerScreenState();
}

class _LiveViewerScreenState extends State<LiveViewerScreen> {
  final RTCVideoRenderer _renderer = RTCVideoRenderer();
  final List<RTCIceCandidate> _pendingCandidates = [];
  late final StreamSubscription<Map<String, dynamic>> _eventSubscription;
  RTCPeerConnection? _peerConnection;
  MediaStream? _remoteStream;
  bool _rendererReady = false;
  bool _joined = false;
  bool _remoteDescriptionSet = false;
  int? _viewerCount;
  String? _error;

  int get _broadcastId => int.parse('${widget.broadcast['id']}');
  int get _hostId => int.parse('${widget.broadcast['host_id']}');

  @override
  void initState() {
    super.initState();
    _eventSubscription = widget.api.events.listen(_handleEvent);
    unawaited(_joinBroadcast());
  }

  @override
  void dispose() {
    _eventSubscription.cancel();
    if (_joined) {
      try {
        widget.api.sendSocketEvent({
          'type': 'live_viewer_leave',
          'broadcast_id': _broadcastId,
        });
      } catch (error) {
        debugPrint('Could not leave live room: $error');
      }
    }
    final connection = _peerConnection;
    final stream = _remoteStream;
    _remoteStream = null;
    if (_rendererReady) _renderer.srcObject = null;
    for (final track in stream?.getTracks() ?? <MediaStreamTrack>[]) {
      track.stop();
    }
    if (stream != null) unawaited(_disposeRemoteStream(stream));
    if (connection != null) {
      unawaited(_closeAndDisposePeerConnection(connection));
    }
    if (_rendererReady) unawaited(_renderer.dispose());
    super.dispose();
  }

  Future<void> _closeAndDisposePeerConnection(
    RTCPeerConnection connection,
  ) async {
    try {
      await connection.close();
    } on Object catch (error) {
      debugPrint('Could not close the live viewer connection: $error');
    }
    try {
      await connection.dispose();
    } on Object catch (error) {
      debugPrint('Could not dispose the live viewer connection: $error');
    }
  }

  Future<void> _disposeRemoteStream(MediaStream stream) async {
    try {
      await stream.dispose();
    } on Object catch (error) {
      debugPrint('Could not dispose the live viewer media stream: $error');
    }
  }

  Future<void> _joinBroadcast() async {
    try {
      await _renderer.initialize();
      _rendererReady = true;
      if (!mounted) {
        await _renderer.dispose();
        _rendererReady = false;
        return;
      }
      final connection = await createPeerConnection({
        'iceServers': await widget.api.getRtcIceServers(),
        'sdpSemantics': 'unified-plan',
      });
      if (!mounted) {
        await _closeAndDisposePeerConnection(connection);
        return;
      }
      _peerConnection = connection;
      connection.onTrack = (event) {
        if (event.streams.isNotEmpty && mounted) {
          final stream = event.streams.first;
          _remoteStream = stream;
          setState(() => _renderer.srcObject = stream);
        }
      };
      connection.onConnectionState = (state) {
        if (state.toString().toLowerCase().contains('failed') && mounted) {
          setState(
            () => _error = 'The live stream could not connect. A TURN server may be required on this network.',
          );
        }
      };
      connection.onIceCandidate = _sendIceCandidate;
      widget.api.sendSocketEvent({
        'type': 'live_viewer_join',
        'broadcast_id': _broadcastId,
      });
      _joined = true;
      if (mounted) setState(() {});
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = error is ApiException ? error.message : '$error');
    }
  }

  void _handleEvent(Map<String, dynamic> event) {
    if (event['type'] == 'connection' && event['connected'] == true) {
      if (_joined) {
        try {
          widget.api.sendSocketEvent({
            'type': 'live_viewer_join',
            'broadcast_id': _broadcastId,
          });
        } catch (error) {
          if (mounted) setState(() => _error = '$error');
        }
      }
      return;
    }
    if (int.tryParse('${event['broadcast_id']}') != _broadcastId) return;
    if (event['type'] == 'error') {
      if (mounted) {
        setState(
          () => _error =
              event['detail']?.toString() ?? 'The live host is unavailable.',
        );
      }
    } else if (event['type'] == 'live_viewer_count') {
      final count = int.tryParse('${event['viewer_count']}');
      if (count != null && mounted) setState(() => _viewerCount = count);
    } else if (event['type'] == 'live_ended') {
      if (mounted) Navigator.of(context).maybePop();
    } else if (event['type'] == 'live_signal' &&
        int.tryParse('${event['sender_id']}') == _hostId) {
      unawaited(_handleSignal(event));
    }
  }

  Future<void> _handleSignal(Map<String, dynamic> event) async {
    final connection = _peerConnection;
    if (connection == null) return;
    try {
      if (event['action'] == 'offer') {
        final sdp = event['sdp'];
        if (sdp is! String || sdp.isEmpty) {
          throw const ApiException(
            'The live host sent an invalid video offer.',
          );
        }
        await connection.setRemoteDescription(
          RTCSessionDescription(sdp, 'offer'),
        );
        _remoteDescriptionSet = true;
        await _applyPendingCandidates();
        final answer = await connection.createAnswer();
        await connection.setLocalDescription(answer);
        widget.api.sendSocketEvent({
          'type': 'live_signal',
          'broadcast_id': _broadcastId,
          'to_user_id': _hostId,
          'action': 'answer',
          'sdp': answer.sdp,
        });
      } else if (event['action'] == 'ice_candidate') {
        final candidate = _candidateFromSignal(event);
        if (candidate == null) return;
        if (_remoteDescriptionSet) {
          await connection.addCandidate(candidate);
        } else {
          _pendingCandidates.add(candidate);
        }
      }
    } catch (error) {
      if (mounted) {
        setState(() => _error = 'Unable to connect to the live stream: $error');
      }
    }
  }

  RTCIceCandidate? _candidateFromSignal(Map<String, dynamic> signal) {
    final value = signal['candidate'];
    if (value is! String || value.isEmpty) return null;
    final mid = signal['sdp_mid'];
    final lineIndex = signal['sdp_mline_index'];
    return RTCIceCandidate(
      value,
      mid is String ? mid : null,
      lineIndex is num ? lineIndex.toInt() : null,
    );
  }

  Future<void> _applyPendingCandidates() async {
    final connection = _peerConnection;
    if (connection == null) return;
    for (final candidate in _pendingCandidates) {
      await connection.addCandidate(candidate);
    }
    _pendingCandidates.clear();
  }

  void _sendIceCandidate(RTCIceCandidate candidate) {
    final value = candidate.candidate;
    if (value == null || value.isEmpty) return;
    try {
      widget.api.sendSocketEvent({
        'type': 'live_signal',
        'broadcast_id': _broadcastId,
        'to_user_id': _hostId,
        'action': 'ice_candidate',
        'candidate': value,
        'sdp_mid': candidate.sdpMid,
        'sdp_mline_index': candidate.sdpMLineIndex,
      });
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('${widget.broadcast['title'] ?? 'Live broadcast'}'),
        actions: [
          if (_viewerCount != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Center(child: Text('$_viewerCount watching')),
            ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: _renderer.srcObject == null
                ? Center(
                    child: _error == null
                        ? const CircularProgressIndicator()
                        : Padding(
                            padding: const EdgeInsets.all(24),
                            child: Text(_error!, textAlign: TextAlign.center),
                          ),
                  )
                : RTCVideoView(
                    _renderer,
                    objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
                  ),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.all(12),
              child: Text(_error!, textAlign: TextAlign.center),
            ),
        ],
      ),
    );
  }
}
