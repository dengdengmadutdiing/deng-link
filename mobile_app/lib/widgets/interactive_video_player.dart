import 'dart:async';

import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';
import 'package:visibility_detector/visibility_detector.dart';

import 'feed_video_route_observer.dart';
import '../utils/media_session.dart';

class InteractiveVideoPlayer extends StatefulWidget {
  const InteractiveVideoPlayer({
    required this.url,
    required this.height,
    super.key,
  });

  final String url;
  final double height;

  @override
  State<InteractiveVideoPlayer> createState() => _InteractiveVideoPlayerState();
}

class _InteractiveVideoPlayerState extends State<InteractiveVideoPlayer>
    with RouteAware, AutomaticKeepAliveClientMixin<InteractiveVideoPlayer> {
  VideoPlayerController? _controller;
  String? _error;
  final Key _visibilityKey = UniqueKey();
  ModalRoute<dynamic>? _route;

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
  void initState() {
    super.initState();
    _initialize();
  }

  @override
  void didUpdateWidget(covariant InteractiveVideoPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      final previous = _controller;
      _controller = null;
      _error = null;
      if (previous != null) {
        previous.removeListener(_handleVideoValue);
        FeedVideoPlayback.unregister(previous);
        unawaited(previous.dispose());
      }
      _initialize();
    }
  }

  Future<void> _initialize() async {
    final controller = VideoPlayerController.networkUrl(Uri.parse(widget.url));
    _controller = controller;
    controller.addListener(_handleVideoValue);
    FeedVideoPlayback.register(controller);
    try {
      await controller.initialize();
      if (mounted && identical(controller, _controller)) setState(() {});
    } catch (error) {
      if (mounted && identical(controller, _controller)) {
        setState(() => _error = 'Unable to load this video: $error');
      }
    }
  }

  Future<void> _togglePlayback(VideoPlayerController controller) async {
    try {
      if (controller.value.isPlaying) {
        await controller.pause();
        clearBrowserMediaSession();
      } else {
        await controller.play();
      }
    } catch (error) {
      if (mounted) setState(() => _error = 'Unable to play this video: $error');
    }
  }

  Future<void> _toggleMute(VideoPlayerController controller) async {
    try {
      await controller.setVolume(controller.value.volume == 0 ? 1 : 0);
    } catch (error) {
      if (mounted) {
        setState(() => _error = 'Unable to change video volume: $error');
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
    final controller = _controller;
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
    final poster = _cloudinaryPosterUrl(widget.url);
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
        if (visibility.visibleFraction < 0.5) {
          final controller = _controller;
          if (controller != null) {
            unawaited(FeedVideoPlayback.pause(controller));
          }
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

  String? _cloudinaryPosterUrl(String videoUrl) {
    final uri = Uri.tryParse(videoUrl);
    if (uri == null ||
        !uri.host.endsWith('cloudinary.com') ||
        !uri.path.contains('/video/upload/')) {
      return null;
    }
    final path = uri.path
        .replaceFirst('/video/upload/', '/video/upload/so_0/')
        .replaceFirst(RegExp(r'\.[^./]+$'), '.jpg');
    return uri.replace(path: path).toString();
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
          _posterBackground(_cloudinaryPosterUrl(widget.url)),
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
                    IconButton(
                      tooltip: value.volume == 0
                          ? 'Unmute video'
                          : 'Mute video',
                      onPressed: () => unawaited(_toggleMute(controller)),
                      color: Colors.white,
                      icon: Icon(
                        value.volume == 0
                            ? Icons.volume_off_rounded
                            : Icons.volume_up_rounded,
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
