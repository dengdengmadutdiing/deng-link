import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';
import 'package:visibility_detector/visibility_detector.dart';

import 'feed_video_route_observer.dart';
import '../utils/media_session.dart';

String? cloudinaryVideoPosterUrl(String videoUrl) {
  final uri = Uri.tryParse(videoUrl);
  if (uri == null ||
      (uri.host != 'cloudinary.com' &&
          !uri.host.endsWith('.cloudinary.com')) ||
      !uri.path.contains('/video/upload/')) {
    return null;
  }
  final path = uri.path
      .replaceFirst('/video/upload/', '/video/upload/so_0/')
      .replaceFirst(RegExp(r'\.[^./]+$'), '.jpg');
  return uri.replace(path: path).toString();
}

class InteractiveVideoPlayer extends StatefulWidget {
  const InteractiveVideoPlayer({
    required this.url,
    required this.height,
    this.autoPlay = false,
    super.key,
  });

  final String url;
  final double height;
  final bool autoPlay;

  @override
  State<InteractiveVideoPlayer> createState() => _InteractiveVideoPlayerState();
}

class _InteractiveVideoPlayerState extends State<InteractiveVideoPlayer>
    with RouteAware, AutomaticKeepAliveClientMixin<InteractiveVideoPlayer> {
  VideoPlayerController? _controller;
  String? _error;
  final Key _visibilityKey = UniqueKey();
  ModalRoute<dynamic>? _route;
  bool _isVisible = false;
  bool _readyForAutoPlay = false;
  VideoPlayerController? _autoPlayInProgress;
  StreamSubscription<bool>? _userGestureSubscription;

  @override
  bool get wantKeepAlive => true;

  void _handleVideoValue() {
    final controller = _controller;
    if (controller != null && controller.value.isCompleted) {
      clearBrowserMediaSession();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of<dynamic>(context);
    if (route == _route) return;
    if (_route != null) feedVideoRouteObserver.unsubscribe(this);
    _route = route;
    if (route != null) feedVideoRouteObserver.subscribe(this, route);
  }

  @override
  void didPushNext() {
    final controller = _controller;
    if (controller != null) unawaited(FeedVideoPlayback.pause(controller));
  }

  @override
  void didPopNext() {
    if (_isVisible) unawaited(_autoPlayIfVisible());
  }

  @override
  void initState() {
    super.initState();
    _userGestureSubscription = FeedVideoPlayback.userGestures.listen((_) {
      unawaited(_enableAudiblePlayback());
    });
    _initialize();
  }

  @override
  void didUpdateWidget(covariant InteractiveVideoPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      final previous = _controller;
      _controller = null;
      _error = null;
      _readyForAutoPlay = false;
      if (previous != null) {
        previous.removeListener(_handleVideoValue);
        FeedVideoPlayback.unregister(previous);
        unawaited(previous.dispose());
      }
      _initialize();
    } else if (!oldWidget.autoPlay && widget.autoPlay && _isVisible) {
      unawaited(_autoPlayIfVisible());
    }
  }

  Future<void> _initialize() async {
    final uri = Uri.tryParse(widget.url);
    if (uri == null || !uri.hasScheme) {
      if (mounted) {
        setState(() => _error = 'Unable to load this video. Please try again.');
      }
      return;
    }
    final controller = VideoPlayerController.networkUrl(uri);
    _controller = controller;
    controller.addListener(_handleVideoValue);
    FeedVideoPlayback.register(controller);
    try {
      await controller
          .initialize()
          .timeout(const Duration(seconds: 25));
      await controller.setVolume(0.0);
      if (!mounted || !identical(controller, _controller)) return;
      _readyForAutoPlay = true;
      setState(() {});
      if (widget.autoPlay && _isVisible) {
        await _autoPlayIfVisible();
      }
    } catch (error) {
      if (identical(controller, _controller)) {
        FeedVideoPlayback.unregister(controller);
        controller.removeListener(_handleVideoValue);
        await controller.dispose();
      }
      if (mounted && identical(controller, _controller)) {
        setState(() => _error = 'Unable to load this video. Please try again.');
      }
    }
  }

  Future<void> _autoPlayIfVisible() async {
    final controller = _controller;
    if (!widget.autoPlay ||
        !_isVisible ||
        !_readyForAutoPlay ||
        controller == null ||
        !controller.value.isInitialized ||
        controller.value.isPlaying ||
        identical(_autoPlayInProgress, controller)) {
      return;
    }
    _autoPlayInProgress = controller;
    try {
      await controller.setVolume(0.0);
      await controller.play();
      clearBrowserMediaSession();
      if (FeedVideoPlayback.hasUserGesture) {
        await controller.setVolume(1.0);
      }
    } catch (error) {
      if (kIsWeb && !FeedVideoPlayback.hasUserGesture) {
        try {
          await controller.setVolume(0.0);
          await controller.play();
          clearBrowserMediaSession();
        } on Object catch (fallbackError) {
          debugPrint('Feed video autoplay failed: $fallbackError');
        }
      } else {
        debugPrint('Feed video autoplay failed: $error');
      }
    } finally {
      if (identical(_autoPlayInProgress, controller)) {
        _autoPlayInProgress = null;
      }
    }
  }

  Future<void> _enableAudiblePlayback() async {
    final controller = _controller;
    if (!widget.autoPlay ||
        !_isVisible ||
        !_readyForAutoPlay ||
        controller == null ||
        !controller.value.isInitialized) {
      return;
    }
    try {
      await controller.setVolume(1.0);
      if (!controller.value.isPlaying) await controller.play();
      clearBrowserMediaSession();
    } on Object catch (error) {
      debugPrint('Could not unmute the visible feed video: $error');
    }
  }

  Future<void> _togglePlayback(VideoPlayerController controller) async {
    try {
      if (controller.value.isPlaying) {
        await controller.pause();
        clearBrowserMediaSession();
      } else {
        if (FeedVideoPlayback.hasUserGesture) {
          await controller.setVolume(1.0);
        }
        await controller.play();
        clearBrowserMediaSession();
      }
    } catch (error) {
      if (mounted) {
        setState(() => _error = 'Unable to play this video. Please try again.');
      }
    }
  }

  Future<void> _toggleMute(VideoPlayerController controller) async {
    try {
      final mute = controller.value.volume != 0;
      await controller.setVolume(mute ? 0 : 1);
      clearBrowserMediaSession();
    } catch (error) {
      if (mounted) {
        setState(() => _error = 'Unable to change video volume.');
      }
    }
  }

  Future<void> _openFullscreen(VideoPlayerController controller) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (context) => Scaffold(
          backgroundColor: Colors.black,
          appBar: AppBar(
            backgroundColor: Colors.black,
            foregroundColor: Colors.white,
            leading: IconButton(
              tooltip: 'Close full-screen video',
              onPressed: () => Navigator.pop(context),
              icon: const Icon(Icons.close),
            ),
          ),
          body: Center(
            child: AspectRatio(
              aspectRatio: controller.value.aspectRatio,
              child: _buildControls(controller, fullscreen: true),
            ),
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    feedVideoRouteObserver.unsubscribe(this);
    unawaited(_userGestureSubscription?.cancel());
    final controller = _controller;
    _controller = null;
    if (controller != null) {
      controller.removeListener(_handleVideoValue);
      FeedVideoPlayback.unregister(controller);
      unawaited(controller.dispose());
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final poster = cloudinaryVideoPosterUrl(widget.url);
    late final Widget content;
    if (_error != null) {
      content = ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: SizedBox(
          height: widget.height,
          child: Stack(
            fit: StackFit.expand,
            children: [
              _posterBackground(poster),
              Center(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    _error!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    } else {
      final controller = _controller;
      if (controller == null || !controller.value.isInitialized) {
        content = Container(
          height: widget.height,
          decoration: BoxDecoration(
            color: Colors.black87,
            borderRadius: BorderRadius.circular(12),
          ),
          clipBehavior: Clip.antiAlias,
          child: Stack(
            fit: StackFit.expand,
            children: [
              _posterBackground(poster),
              const Center(
                child: CircularProgressIndicator(color: Colors.white),
              ),
            ],
          ),
        );
      } else {
        content = ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: SizedBox(
            height: widget.height,
            width: double.infinity,
            child: _buildControls(controller),
          ),
        );
      }
    }
    return VisibilityDetector(
      key: _visibilityKey,
      onVisibilityChanged: (visibility) {
        final visible = visibility.visibleFraction >= 0.5;
        if (_isVisible == visible) return;
        _isVisible = visible;
        if (!visible) {
          final controller = _controller;
          if (controller != null) {
            unawaited(FeedVideoPlayback.pause(controller));
          }
        } else {
          unawaited(_autoPlayIfVisible());
        }
      },
      child: content,
    );
  }

  Widget _posterBackground(String? poster) {
    if (poster == null) return const SizedBox.shrink();
    return Image.network(
      poster,
      fit: BoxFit.cover,
      errorBuilder: (context, error, stackTrace) => const SizedBox.shrink(),
    );
  }

  Widget _buildControls(
    VideoPlayerController controller, {
    bool fullscreen = false,
  }) {
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: controller,
      builder: (context, value, _) => Stack(
        fit: StackFit.expand,
        children: [
          _posterBackground(cloudinaryVideoPosterUrl(widget.url)),
          FittedBox(
            fit: fullscreen ? BoxFit.contain : BoxFit.cover,
            child: SizedBox(
              width: value.size.width,
              height: value.size.height,
              child: VideoPlayer(controller),
            ),
          ),
          Center(
            child: IconButton.filledTonal(
              tooltip: value.isPlaying ? 'Pause video' : 'Play video',
              onPressed: () => unawaited(_togglePlayback(controller)),
              icon: Icon(
                value.isPlaying ? Icons.pause : Icons.play_arrow_rounded,
                size: 36,
              ),
              style: IconButton.styleFrom(
                backgroundColor: Colors.black54,
                foregroundColor: Colors.white,
              ),
            ),
          ),
          Positioned(
            top: 8,
            right: 8,
            child: IconButton.filledTonal(
              tooltip: value.volume == 0 ? 'Unmute video' : 'Mute video',
              onPressed: () => unawaited(_toggleMute(controller)),
              icon: Icon(
                value.volume == 0
                    ? Icons.volume_off_rounded
                    : Icons.volume_up_rounded,
              ),
              style: IconButton.styleFrom(
                backgroundColor: Colors.black54,
                foregroundColor: Colors.white,
              ),
            ),
          ),
          Positioned(
            left: 10,
            right: 10,
            bottom: 4,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                VideoProgressIndicator(
                  controller,
                  allowScrubbing: true,
                  colors: const VideoProgressColors(
                    playedColor: Color(0xFF1877F2),
                    bufferedColor: Colors.white54,
                    backgroundColor: Colors.white24,
                  ),
                ),
                Row(
                  children: [
                    IconButton(
                      tooltip: value.isPlaying ? 'Pause video' : 'Play video',
                      onPressed: () => unawaited(_togglePlayback(controller)),
                      color: Colors.white,
                      icon: Icon(
                        value.isPlaying
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                      ),
                    ),
                    const Spacer(),
                    if (!fullscreen)
                      IconButton(
                        tooltip: 'Full-screen video',
                        onPressed: () => unawaited(_openFullscreen(controller)),
                        color: Colors.white,
                        icon: const Icon(Icons.fullscreen_rounded),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
