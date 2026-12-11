import 'package:flutter/material.dart';

class DengLinkBrand extends StatelessWidget {
  const DengLinkBrand({
    this.emblemSize = 44,
    this.wordmark = true,
    this.wordmarkColor,
    super.key,
  });

  final double emblemSize;
  final bool wordmark;
  final Color? wordmarkColor;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(emblemSize * .25),
          child: Container(
            width: emblemSize,
            height: emblemSize,
            color: const Color(0xFF0B62F3),
            alignment: Alignment.center,
            child: Image.asset(
              'assets/images/logo_monogram.png',
              width: emblemSize * .7,
              height: emblemSize * .7,
              fit: BoxFit.contain,
              filterQuality: FilterQuality.high,
            ),
          ),
        ),
        if (wordmark) ...[
          SizedBox(width: emblemSize * .2),
          Text(
            'Deng Link',
            style: TextStyle(
              color: wordmarkColor ?? const Color(0xFF0B62F3),
              fontSize: emblemSize * .31,
              fontWeight: FontWeight.w800,
              letterSpacing: emblemSize * .01,
            ),
          ),
        ],
      ],
    );
  }
}
