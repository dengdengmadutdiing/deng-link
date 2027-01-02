import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../services/api_service.dart';
import '../widgets/deng_link_avatar.dart';
import '../widgets/responsive_app_frame.dart';
import '../utils/call_tone.dart';
import '../utils/media_session.dart';

class CallScreen extends StatefulWidget {
  const CallScreen({
    required this.api,
    required this.otherUserId,
    required this.otherUserName,
    this.otherUserProfilePhoto,
    required this.callId,
    required this.isVideo,
    required this.isIncoming,
    this.initialStatus = 'ringing',
    this.initialError,
    this.initialSignal,
    this.initialCandidates = const [],
    this.onSignalingReady,
    super.key,
  });

  final ApiService api;
  final int otherUserId;
  final String otherUserName;
  final String? otherUserProfilePhoto;
  final String callId;
  final bool isVideo;
  final bool isIncoming;
  final String initialStatus;
  final String? initialError;
  final Map<String, dynamic>? initialSignal;
  final List<Map<String, dynamic>> initialCandidates;
  final VoidCallback? onSignalingReady;

  @override
  State<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends State<CallScreen> {
  late final StreamSubscription<Map<String, dynamic>> _subscription;
  final CallTonePlayer _callTonePlayer = CallTonePlayer();
  final RTCVideoRenderer _localRenderer = RTCVideoRenderer();
  final RTCVideoRenderer _remoteRenderer = RTCVideoRenderer();
  final List<RTCIceCandidate> _pendingCandidates = [];
  final List<Map<String, dynamic>> _deferredSignals = [];
  final Set<String> _candidateKeys = {};
  final Set<int> _handledSignalIds = {};
  Timer? _durationTimer;
  Timer? _callStatusPollingTimer;
  Timer? _signalPollingTimer;
  Timer? _terminalStatusTimer;
  RTCPeerConnection? _peerConnection;
  MediaStream? _localStream;
  MediaStream? _remoteStream;
  Duration _duration = Duration.zero;
  bool _localRendererInitialized = false;
  bool _remoteRendererInitialized = false;
  bool _remoteDescriptionSet = false;
  bool _processingOffer = false;
  bool _connected = false;
  bool _accepted = false;
  bool _preparing = false;
  bool _muted = false;
  bool _speaker = false;
  bool _cameraEnabled = true;
  bool _ended = false;
  bool _closing = false;
  bool _callToneDisposed = false;
  int _toneGeneration = 0;
  String _callStatus = 'ringing';
  String? _error;
  String? _terminalStatus;

  @override
  void initState() {
    super.initState();
    _subscription = widget.api.events.listen(_handleEvent);
    _callStatus = widget.initialStatus;
    _accepted = !widget.isIncoming;
    if (widget.initialError != null) {
      _ended = true;
      _error = widget.initialError;
      return;
    }
    if (widget.initialStatus == 'user_offline') {
      _ended = true;
      _callStatus = 'user_offline';
      _terminalStatus = 'User is not Online';
      return;
    }
    final initialSignalId = int.tryParse(
      '${widget.initialSignal?['signal_id']}',
    );
    if (initialSignalId != null) _handledSignalIds.add(initialSignalId);
    widget.onSignalingReady?.call();
    _signalPollingTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => unawaited(_pollCallSignals()),
    );
    _callStatusPollingTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => unawaited(_pollCallStatus()),
    );
    unawaited(_updateCallTone());
    if (_accepted) unawaited(_prepareCall());
  }

  @override
  void dispose() {
    _subscription.cancel();
    _durationTimer?.cancel();
    _callStatusPollingTimer?.cancel();
    _signalPollingTimer?.cancel();
    _terminalStatusTimer?.cancel();
    unawaited(_disposeCallResources());
    super.dispose();
  }

  Future<void> _disposeCallResources() async {
    await _releaseMedia(disposeRenderers: true);
    await _disposeCallTone();
  }

  Future<void> _disposeCallTone() async {
    if (_callToneDisposed) return;
    _callToneDisposed = true;
    await _callTonePlayer.dispose();
  }

  Future<void> _prepareCall() async {
    if (_preparing || !_accepted || _ended) return;
    _preparing = true;
    try {
      await _localRenderer.initialize();
      _localRendererInitialized = true;
      await _remoteRenderer.initialize();
      _remoteRendererInitialized = true;
      if (!mounted || _ended) {
        await _releaseMedia(disposeRenderers: true);
        return;
      }
      final stream = await navigator.mediaDevices.getUserMedia({
        'audio': true,
        'video': widget.isVideo
            ? {
                'facingMode': 'user',
                'width': {'ideal': 1280},
                'height': {'ideal': 720},
              }
            : false,
      });
      if (!mounted || _ended) {
        for (final track in stream.getTracks()) {
          track.stop();
        }
        await stream.dispose();
        return;
      }
      _localStream = stream;
      if (widget.isVideo) _localRenderer.srcObject = stream;
      for (final track in stream.getAudioTracks()) {
        track.enabled = true;
      }
      if (!kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.android ||
              defaultTargetPlatform == TargetPlatform.iOS)) {
        try {
          await Helper.setSpeakerphoneOn(true);
          _speaker = true;
        } on Object catch (error) {
          debugPrint('Could not enable speaker output for the call: $error');
        }
      }

      final connection = await createPeerConnection({
        'iceServers': await widget.api.getCallIceServers(),
        'sdpSemantics': 'unified-plan',
      });
      if (!mounted || _ended) {
        for (final track in stream.getTracks()) {
          track.stop();
        }
        await _closeAndDisposePeerConnection(connection);
        if (identical(_localStream, stream)) {
          _localStream = null;
          await stream.dispose();
        }
        return;
      }
      _peerConnection = connection;
      for (final track in stream.getTracks()) {
        await connection.addTrack(track, stream);
      }
      connection.onIceCandidate = _sendIceCandidate;
      connection.onTrack = _handleRemoteTrack;
      connection.onConnectionState = _handleConnectionState;
      connection.onIceConnectionState = (state) {
        if (state.toString().toLowerCase().contains('failed')) {
          _showError(
            'Could not connect the call. A TURN server may be required on this network.',
          );
        }
      };

      final initialSignal = widget.initialSignal;
      if (widget.isIncoming) {
        for (final candidate
            in widget.initialCandidates
                .map(_candidateFromSignal)
                .whereType<RTCIceCandidate>()) {
          if (_rememberCandidate(candidate)) {
            _pendingCandidates.add(candidate);
          }
        }
        final offer = initialSignal?['sdp'] is String
            ? initialSignal
            : await _waitForIncomingOffer();
        if (offer != null && !_remoteDescriptionSet && !_ended) {
          await _acceptOffer(offer);
        }
      } else {
        await _createOffer();
      }
      await _drainDeferredSignals();
    } catch (error) {
      await _releaseMedia();
      if (!_ended) {
        _showError(
          error is ApiException
              ? error.message
              : 'Could not set up the call. Check your connection and permissions.',
        );
      }
    } finally {
      _preparing = false;
    }
  }

  Future<void> _createOffer() async {
    final connection = _peerConnection!;
    final offer = await connection.createOffer();
    await connection.setLocalDescription(offer);
    _sendSignal('offer', sdp: offer.sdp);
  }

  Future<void> _updateCallTone() async {
    String? tone;
    if (!_connected && !_ended) {
      if (widget.isIncoming) {
        if (!_accepted) tone = 'ringing';
      } else {
        tone = switch (_callStatus) {
          'calling' => 'calling',
          'ringing' => 'ringing',
          _ => null,
        };
      }
    }
    final generation = ++_toneGeneration;
    try {
      if (!_callToneDisposed) await _callTonePlayer.stop();
      if (tone == null ||
          _callToneDisposed ||
          !mounted ||
          generation != _toneGeneration ||
          _ended ||
          _connected) {
        return;
      }
      await _callTonePlayer.start(recipientOnline: tone == 'ringing');
      if (!mounted || generation != _toneGeneration || _ended || _connected) {
        await _callTonePlayer.stop();
        return;
      }
    } on Object catch (error) {
      debugPrint('Could not play call status tone: $error');
    }
  }

  Future<void> _acceptIncomingCall() async {
    if (!widget.isIncoming || _accepted || _ended || _preparing) return;
    unawaited(
      widget.api.acceptCall(widget.callId).catchError((Object error) {
        debugPrint('Could not register call acceptance: $error');
        return <String, dynamic>{};
      }),
    );
    setState(() => _accepted = true);
    unawaited(_updateCallTone());
    await _prepareCall();
  }

  Future<void> _pollCallStatus() async {
    if (_ended || _connected) return;
    try {
      final response = await widget.api.getCallStatus(widget.callId);
      final status = response['status'];
      if (!mounted || status is! String) return;
      switch (status) {
        case 'calling':
        case 'ringing':
          if (_callStatus != status) {
            setState(() => _callStatus = status);
            unawaited(_updateCallTone());
          }
          break;
        case 'answered':
        case 'accepted':
          if (_callStatus != status) {
            setState(() => _callStatus = status);
            unawaited(_updateCallTone());
          }
          break;
        case 'declined':
          await _finishWithStatus('Call Declined');
          break;
        case 'cancelled':
          await _finishWithStatus('Call ended');
          break;
        case 'user_offline':
          await _finishWithStatus('User is not Online');
          break;
        case 'not_picked':
        case 'no_answer':
          await _finishWithStatus('Call not Picked');
          break;
        case 'ended':
          await _finishWithStatus('Call ended');
          break;
      }
    } on Object catch (error) {
      debugPrint('Call status refresh failed: $error');
    }
  }

  Future<void> _finishWithStatus(String message) async {
    if (_ended) return;
    _ended = true;
    _callStatusPollingTimer?.cancel();
    await _releaseMedia();
    await _disposeCallTone();
    if (mounted) {
      setState(() {
        _ended = true;
        _terminalStatus = message;
        _callStatus = switch (message) {
          'Call Declined' => 'declined',
          'Call not Picked' => 'not_picked',
          'User is not Online' => 'user_offline',
          _ => 'ended',
        };
      });
      _terminalStatusTimer = Timer(
        const Duration(seconds: 2),
        () => unawaited(_closeCall()),
      );
    }
  }

  Future<void> _acceptOffer(Map<String, dynamic> signal) async {
    if (_processingOffer || _remoteDescriptionSet || _ended) return;
    final offerSdp = signal['sdp'];
    if (offerSdp is! String || offerSdp.isEmpty) {
      throw const ApiException('The incoming call did not include media data.');
    }
    _processingOffer = true;
    try {
      await _peerConnection!.setRemoteDescription(
        RTCSessionDescription(offerSdp, 'offer'),
      );
      _remoteDescriptionSet = true;
      await _applyPendingCandidates();
      final answer = await _peerConnection!.createAnswer();
      await _peerConnection!.setLocalDescription(answer);
      final answerSdp = answer.sdp;
      if (answerSdp == null || answerSdp.isEmpty) {
        throw const ApiException('The call answer did not include media data.');
      }
      await widget.api.answerCall(widget.callId, answerSdp);
    } finally {
      _processingOffer = false;
    }
  }

  Future<Map<String, dynamic>?> _waitForIncomingOffer() async {
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    var afterSignalId = 0;
    while (DateTime.now().isBefore(deadline) && mounted && !_ended) {
      if (_remoteDescriptionSet) return null;
      final deferredOfferIndex = _deferredSignals.indexWhere(
        (signal) =>
            signal['action'] == 'offer' &&
            signal['sdp'] is String &&
            (signal['sdp'] as String).isNotEmpty,
      );
      if (deferredOfferIndex >= 0) {
        return _deferredSignals.removeAt(deferredOfferIndex);
      }
      try {
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) break;
        final signals = await widget.api
            .getCallSignals(widget.callId, afterId: afterSignalId)
            .timeout(remaining);
        for (final signal in signals) {
          final signalId = int.tryParse('${signal['signal_id']}');
          if (signalId != null && signalId > afterSignalId) {
            afterSignalId = signalId;
          }
          if (signal['action'] == 'offer' &&
              signal['sdp'] is String &&
              (signal['sdp'] as String).isNotEmpty) {
            return signal;
          }
          await _handleSignal(signal);
        }
      } on TimeoutException {
        break;
      }
      if (!_remoteDescriptionSet && !_ended) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    }
    if (_remoteDescriptionSet || _ended) return null;
    throw const ApiException(
      'The caller has not sent the call offer yet. Please try again.',
    );
  }

  Future<void> _handleSignal(Map<String, dynamic> event) async {
    final connection = _peerConnection;
    try {
      if (_ended) return;
      final signalId = int.tryParse('${event['signal_id']}');
      final action = event['action'];
      if (_peerConnection == null &&
          action != 'unavailable' &&
          action != 'reject' &&
          action != 'busy' &&
          action != 'hangup') {
        if (signalId != null) {
          if (!_handledSignalIds.add(signalId)) return;
        }
        _deferredSignals.add(event);
        return;
      }
      if (signalId != null) {
        if (!_handledSignalIds.add(signalId)) return;
      }
      if (event['action'] == 'unavailable') {
        await _finishWithStatus('User is not Online');
        return;
      }
      if (event['action'] == 'reject') {
        await _finishWithStatus('Call Declined');
        return;
      }
      if (event['action'] == 'busy') {
        await _finishWithStatus('Call ended');
        return;
      }
      if (event['action'] == 'hangup') {
        await _pollCallStatus();
        if (!_ended) await _finishWithStatus('Call ended');
        return;
      }
      if (event['action'] == 'ice_candidate') {
        final iceCandidate = _candidateFromSignal(event);
        if (iceCandidate == null || !_rememberCandidate(iceCandidate)) return;
        if (connection == null || !_remoteDescriptionSet) {
          _pendingCandidates.add(iceCandidate);
        } else {
          await connection.addCandidate(iceCandidate);
        }
        return;
      }
      if (event['action'] == 'offer') {
        if (widget.isIncoming && _accepted && connection != null) {
          await _acceptOffer(event);
        }
        return;
      }
      if (connection == null) return;
      if (event['action'] == 'answer') {
        final sdp = event['sdp'];
        if (sdp is! String || sdp.isEmpty) {
          throw const ApiException('The answer did not include media data.');
        }
        await connection.setRemoteDescription(
          RTCSessionDescription(sdp, 'answer'),
        );
        _remoteDescriptionSet = true;
        await _applyPendingCandidates();
      }
    } catch (error) {
      _showError('Call setup failed. Please check your connection and retry.');
    }
  }

  RTCIceCandidate? _candidateFromSignal(Map<String, dynamic> signal) {
    final candidate = signal['candidate'];
    if (candidate is! String || candidate.isEmpty) return null;
    final mid = signal['sdp_mid'];
    final lineIndex = signal['sdp_mline_index'];
    return RTCIceCandidate(
      candidate,
      mid is String ? mid : null,
      lineIndex is num ? lineIndex.toInt() : null,
    );
  }

  bool _rememberCandidate(RTCIceCandidate candidate) {
    final key =
        '${candidate.candidate}|${candidate.sdpMid}|${candidate.sdpMLineIndex}';
    return _candidateKeys.add(key);
  }

  void _handleEvent(Map<String, dynamic> event) {
    if (event['type'] != 'call_signal' ||
        event['call_id']?.toString() != widget.callId ||
        int.tryParse('${event['sender_id']}') != widget.otherUserId) {
      return;
    }
    unawaited(_handleSignal(event));
  }

  Future<void> _pollCallSignals() async {
    if (_ended) return;
    try {
      final signals = await widget.api.getCallSignals(
        widget.callId,
        afterId: 0,
      );
      for (final signal in signals) {
        await _handleSignal(signal);
      }
    } on Object catch (error) {
      debugPrint('Call signaling refresh failed: $error');
    }
  }

  Future<void> _drainDeferredSignals() async {
    final deferred = List<Map<String, dynamic>>.of(_deferredSignals);
    _deferredSignals.clear();
    for (final signal in deferred) {
      final signalId = int.tryParse('${signal['signal_id']}');
      if (signalId != null) _handledSignalIds.remove(signalId);
      await _handleSignal(signal);
    }
  }

  void _sendIceCandidate(RTCIceCandidate candidate) {
    final value = candidate.candidate;
    if (value == null || value.isEmpty) return;
    _sendSignal(
      'ice_candidate',
      candidate: value,
      sdpMid: candidate.sdpMid,
      sdpMlineIndex: candidate.sdpMLineIndex,
    );
  }

  void _sendSignal(
    String action, {
    String? sdp,
    String? candidate,
    String? sdpMid,
    int? sdpMlineIndex,
  }) {
    unawaited(
      _sendCallSignal(
        action,
        sdp: sdp,
        candidate: candidate,
        sdpMid: sdpMid,
        sdpMlineIndex: sdpMlineIndex,
      ),
    );
  }

  Future<void> _sendCallSignal(
    String action, {
    String? sdp,
    String? candidate,
    String? sdpMid,
    int? sdpMlineIndex,
  }) async {
    try {
      await widget.api.sendCallSignal(
        widget.callId,
        toUserId: widget.otherUserId,
        action: action,
        callType: widget.isVideo ? 'video' : 'audio',
        sdp: sdp,
        candidate: candidate,
        sdpMid: sdpMid,
        sdpMlineIndex: sdpMlineIndex,
      );
    } on Object catch (error) {
      _showError(
        error is ApiException ? error.message : 'Call signaling is temporarily unavailable. Please reconnect and try again.',
      );
    }
  }

  Future<void> _applyPendingCandidates() async {
    final connection = _peerConnection;
    if (connection == null) return;
    for (final candidate in _pendingCandidates) {
      await connection.addCandidate(candidate);
    }
    _pendingCandidates.clear();
  }

  void _handleRemoteTrack(RTCTrackEvent event) {
    final stream = event.streams.isNotEmpty
        ? event.streams.first
        : _remoteStream;
    if (stream == null) return;
    _remoteStream = stream;
    if (_remoteRendererInitialized) _remoteRenderer.srcObject = stream;
  }

  void _handleConnectionState(RTCPeerConnectionState state) {
    if (state.toString().toLowerCase().contains('connected')) {
      if (!_callToneDisposed) unawaited(_callTonePlayer.stop());
      _callStatusPollingTimer?.cancel();
      _startCallTimer();
    } else if (state.toString().toLowerCase().contains('failed')) {
      _showError(
        'Could not connect the call. A TURN server may be required on this network.',
      );
    }
  }

  void _startCallTimer() {
    if (_connected || !mounted) return;
    setState(() {
      _connected = true;
      _callStatus = 'answered';
    });
    unawaited(_updateCallTone());
    _durationTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _duration += const Duration(seconds: 1));
    });
  }

  void _showError(String message) {
    if (mounted) setState(() => _error = message);
  }

  String get _status {
    if (_terminalStatus != null) return _terminalStatus!;
    if (_ended) return 'Call ended';
    if (_connected) {
      final minutes = _duration.inMinutes.toString().padLeft(2, '0');
      final seconds = (_duration.inSeconds % 60).toString().padLeft(2, '0');
      return 'Connected ($minutes:$seconds)';
    }

    if (_callStatus == 'calling') return 'Calling...';
    if (_callStatus == 'ringing') return 'Ringing...';
    if (_callStatus == 'answered') return 'Connecting...';
    if (_callStatus == 'user_offline') return 'User is not Online';
    return widget.isIncoming ? 'Connecting...' : 'Calling...';
  }

  String? get _otherUserAvatarUrl {
    final photo = widget.otherUserProfilePhoto?.trim();
    if (photo == null || photo.isEmpty) return null;
    final uri = Uri.tryParse(photo);
    if (uri == null) return null;
    return uri.hasScheme
        ? photo
        : Uri.parse(widget.api.baseUrl).resolve(photo).toString();
  }

  Future<void> _toggleMute() async {
    final muted = !_muted;
    for (final track
        in _localStream?.getAudioTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = !muted;
    }
    if (mounted) setState(() => _muted = muted);
  }

  Future<void> _toggleCamera() async {
    final enabled = !_cameraEnabled;
    for (final track
        in _localStream?.getVideoTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = enabled;
    }
    if (mounted) setState(() => _cameraEnabled = enabled);
  }

  Future<void> _toggleSpeaker() async {
    final enabled = !_speaker;
    if (!kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS)) {
      try {
        await Helper.setSpeakerphoneOn(enabled);
      } catch (error) {
        debugPrint('Could not update call audio output: $error');
        return;
      }
    }
    if (mounted) setState(() => _speaker = enabled);
  }

  Future<void> _closeCall() async {
    if (_closing) return;
    _closing = true;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final shouldSendEndRequest = !_ended;
    _ended = true;
    _callStatusPollingTimer?.cancel();
    await _releaseMedia(disposeRenderers: true);
    await _disposeCallTone();
    final endRequest = shouldSendEndRequest
        ? widget.api.endCall(
            widget.callId,
            action: widget.isIncoming && !_accepted ? 'reject' : 'hangup',
          )
        : null;
    if (mounted) Navigator.pop(context);
    if (endRequest != null) {
      unawaited(() async {
        try {
          await endRequest;
        } on Object catch (error) {
          debugPrint('Could not end the call: $error');
          if (messenger?.mounted == true) {
            messenger!.showSnackBar(
              const SnackBar(content: Text('Could not end the call.')),
            );
          }
        }
      }());
    }
  }

  Future<void> _releaseMedia({bool disposeRenderers = false}) async {
    clearBrowserMediaSession();
    _callStatusPollingTimer?.cancel();
    _durationTimer?.cancel();
    final connection = _peerConnection;
    _peerConnection = null;
    final localStream = _localStream;
    _localStream = null;
    final remoteStream = _remoteStream;
    _remoteStream = null;
    if (_localRendererInitialized && _localRenderer.srcObject == localStream) {
      _localRenderer.srcObject = null;
    }
    if (_remoteRendererInitialized &&
        _remoteRenderer.srcObject == remoteStream) {
      _remoteRenderer.srcObject = null;
    }
    for (final track in localStream?.getTracks() ?? <MediaStreamTrack>[]) {
      track.stop();
    }
    for (final track in remoteStream?.getTracks() ?? <MediaStreamTrack>[]) {
      track.stop();
    }
    final cleanup = <Future<void>>[];
    if (connection != null) {
      cleanup.add(_closeAndDisposePeerConnection(connection));
    }
    if (localStream != null) cleanup.add(_disposeMediaStream(localStream));
    if (remoteStream != null) cleanup.add(_disposeMediaStream(remoteStream));
    if (!_callToneDisposed) cleanup.add(_stopCallTone());
    await Future.wait(cleanup);
    if (disposeRenderers) {
      if (_localRendererInitialized) {
        _localRendererInitialized = false;
        await _localRenderer.dispose();
      }
      if (_remoteRendererInitialized) {
        _remoteRendererInitialized = false;
        await _remoteRenderer.dispose();
      }
    }
  }

  Future<void> _closeAndDisposePeerConnection(
    RTCPeerConnection connection,
  ) async {
    try {
      await connection.close();
    } on Object catch (error) {
      debugPrint('Could not close the call peer connection: $error');
    }
    try {
      await connection.dispose();
    } on Object catch (error) {
      debugPrint('Could not dispose the call peer connection: $error');
    }
  }

  Future<void> _disposeMediaStream(MediaStream stream) async {
    try {
      await stream.dispose();
    } on Object catch (error) {
      debugPrint('Could not dispose call media stream: $error');
    }
  }

  Future<void> _stopCallTone() async {
    try {
      await _callTonePlayer.stop();
    } on Object catch (error) {
      debugPrint('Could not stop the call tone: $error');
    }
  }

  @override
  Widget build(BuildContext context) {
    return ResponsiveAppFrame(
      child: PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) unawaited(_closeCall());
        },
        child: Scaffold(
          backgroundColor: const Color(0xFF111827),
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            foregroundColor: Colors.white,
            title: Text(widget.isVideo ? 'Video Call' : 'Audio Call'),
          ),
          body: SafeArea(
            child: Stack(
              children: [
                Positioned.fill(
                  child: widget.isVideo && _remoteRenderer.srcObject != null
                      ? RTCVideoView(_remoteRenderer, mirror: false)
                      : const ColoredBox(color: Color(0xFF111827)),
                ),
                if (widget.isVideo && _remoteRenderer.srcObject != null)
                  Positioned(
                    top: 16,
                    left: 16,
                    child: DengLinkAvatar(
                      imageUrl: _otherUserAvatarUrl,
                      fallbackText: widget.otherUserName,
                      radius: 24,
                      backgroundColor: Colors.white.withValues(alpha: 0.14),
                      fallbackTextStyle: const TextStyle(color: Colors.white),
                    ),
                  ),
                Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (!widget.isVideo || _remoteRenderer.srcObject == null)
                        DengLinkAvatar(
                          imageUrl: _otherUserAvatarUrl,
                          fallbackText: widget.otherUserName.isEmpty
                              ? '?'
                              : widget.otherUserName,
                          radius: 64,
                          backgroundColor: Colors.white.withValues(alpha: 0.14),
                          fallbackTextStyle: const TextStyle(
                            color: Colors.white,
                            fontSize: 44,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      const SizedBox(height: 22),
                      Text(
                        widget.otherUserName,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 24,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        widget.isIncoming && !_accepted
                            ? 'Incoming ${widget.isVideo ? 'video' : 'audio'} call'
                            : _status,
                        style: TextStyle(
                          color: _terminalStatus != null
                              ? Colors.redAccent
                              : Colors.white.withValues(alpha: 0.76),
                        ),
                      ),
                      if (_error != null && _terminalStatus == null) ...[
                        const SizedBox(height: 16),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 28),
                          child: Text(
                            _error!,
                            textAlign: TextAlign.center,
                            style: const TextStyle(color: Colors.redAccent),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (widget.isVideo && _localRenderer.srcObject != null)
                  Positioned(
                    top: 16,
                    right: 16,
                    width: 112,
                    height: 160,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(14),
                      child: RTCVideoView(
                        _localRenderer,
                        mirror: true,
                        objectFit:
                            RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
                      ),
                    ),
                  ),
                Align(
                  alignment: Alignment.bottomCenter,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(20, 20, 20, 28),
                    child: widget.isIncoming && !_accepted
                        ? Row(
                            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                            children: [
                              _CallControl(
                                icon: Icons.call_end,
                                label: 'Decline',
                                background: const Color(0xFFE53935),
                                onTap: _closeCall,
                              ),
                              _CallControl(
                                icon: widget.isVideo
                                    ? Icons.videocam
                                    : Icons.call,
                                label: 'Accept',
                                background: const Color(0xFF2E7D32),
                                onTap: () => unawaited(_acceptIncomingCall()),
                              ),
                            ],
                          )
                        : Row(
                            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                            children: [
                              _CallControl(
                                icon: _muted ? Icons.mic_off : Icons.mic,
                                label: _muted ? 'Unmute' : 'Mute',
                                selected: _muted,
                                onTap: _toggleMute,
                              ),
                              if (kIsWeb ||
                                  defaultTargetPlatform ==
                                      TargetPlatform.android ||
                                  defaultTargetPlatform == TargetPlatform.iOS)
                                _CallControl(
                                  icon: Icons.volume_up,
                                  label: _speaker ? 'Speaker On' : 'Speaker',
                                  selected: _speaker,
                                  onTap: _toggleSpeaker,
                                ),
                              if (widget.isVideo)
                                _CallControl(
                                  icon: _cameraEnabled
                                      ? Icons.videocam
                                      : Icons.videocam_off,
                                  label: _cameraEnabled
                                      ? 'Camera'
                                      : 'Camera off',
                                  selected: !_cameraEnabled,
                                  onTap: _toggleCamera,
                                ),
                              _CallControl(
                                icon: Icons.call_end,
                                label: 'End',
                                background: const Color(0xFFE53935),
                                onTap: _closeCall,
                              ),
                            ],
                          ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CallControl extends StatelessWidget {
  const _CallControl({
    required this.icon,
    required this.label,
    required this.onTap,
    this.selected = false,
    this.background,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool selected;
  final Color? background;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton.filled(
          onPressed: onTap,
          style: IconButton.styleFrom(
            backgroundColor:
                background ?? (selected ? Colors.white : Colors.white24),
            foregroundColor: selected && background == null
                ? const Color(0xFF111827)
                : Colors.white,
            fixedSize: const Size(58, 58),
          ),
          icon: Icon(icon),
        ),
        const SizedBox(height: 6),
        Text(label, style: const TextStyle(color: Colors.white)),
      ],
    );
  }
}
