import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';

class TokenCount extends StatelessWidget {
  const TokenCount({super.key, required this.value, this.style, this.reduceMotion = false});

  final ValueListenable<int?> value;
  final TextStyle? style;
  final bool reduceMotion;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int?>(
      valueListenable: value,
      builder: (context, count, _) {
        if (count == null) return Text('Token · —', style: style);
        return TweenAnimationBuilder<double>(
          tween: Tween(begin: 0, end: count.toDouble()),
          duration: reduceMotion || MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : const Duration(milliseconds: 360),
          curve: Curves.easeOutCubic,
          builder: (context, current, _) => Text('Token · ${formatTokenCount(current.round())}', style: style),
        );
      },
    );
  }
}
