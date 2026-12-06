import 'dart:math' as math;

import 'package:flutter/material.dart';

class ResponsiveAppFrame extends StatelessWidget {
  const ResponsiveAppFrame({
    required this.child,
    this.maxWidth = 520,
    super.key,
  });

  final Widget child;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth.isFinite
            ? math.min(maxWidth, constraints.maxWidth)
            : maxWidth;
        return Align(
          alignment: Alignment.topCenter,
          child: Container(
            width: width,
            decoration: BoxDecoration(
              boxShadow: constraints.maxWidth > maxWidth
                  ? [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.08),
                        blurRadius: 28,
                        offset: const Offset(0, 4),
                      ),
                    ]
                  : null,
            ),
            child: child,
          ),
        );
      },
    );
  }
}
