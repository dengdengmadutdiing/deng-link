import 'package:flutter/material.dart';

class DengLinkAvatar extends StatelessWidget {
  const DengLinkAvatar({
    required this.imageUrl,
    required this.fallbackText,
    this.radius = 20,
    this.backgroundColor,
    this.placeholder,
    this.fallbackTextStyle,
    super.key,
  });

  final String? imageUrl;
  final String fallbackText;
  final double radius;
  final Color? backgroundColor;
  final Widget? placeholder;
  final TextStyle? fallbackTextStyle;

  @override
  Widget build(BuildContext context) {
    final fallback =
        placeholder ??
        Text(
          fallbackText.isEmpty ? 'D' : fallbackText[0].toUpperCase(),
          style: fallbackTextStyle,
        );
    final url = imageUrl?.trim();
    return CircleAvatar(
      radius: radius,
      backgroundColor: backgroundColor,
      child: url == null || url.isEmpty
          ? fallback
          : ClipOval(
              child: Image.network(
                url,
                width: radius * 2,
                height: radius * 2,
                fit: BoxFit.cover,
                filterQuality: FilterQuality.high,
                errorBuilder: (context, error, stackTrace) =>
                    Center(child: fallback),
              ),
            ),
    );
  }
}
