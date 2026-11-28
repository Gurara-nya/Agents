import 'dart:async';

import 'package:flutter/foundation.dart';

/// 全局共享 1 秒时钟（F8）：
/// 仅在至少有一个订阅者（例如进行中的流程卡、回合详情或倒计时卡）时启动定时器，
/// 订阅者归零时立即停止，避免每张卡片各自维护独立 `Timer.periodic`。
class SharedClock extends ChangeNotifier {
  SharedClock._();

  static final SharedClock instance = SharedClock._();

  Timer? _timer;
  int _listenerCount = 0;
  int _tick = 0;

  int get tick => _tick;
  bool get isRunning => _timer != null;
  int get listenerCount => _listenerCount;

  @override
  void addListener(VoidCallback listener) {
    super.addListener(listener);
    _listenerCount++;
    _sync();
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (_listenerCount > 0) _listenerCount--;
    _sync();
  }

  void _sync() {
    if (_listenerCount > 0 && _timer == null) {
      _timer = Timer.periodic(const Duration(seconds: 1), (_) {
        _tick++;
        notifyListeners();
      });
    } else if (_listenerCount <= 0 && _timer != null) {
      _timer?.cancel();
      _timer = null;
    }
  }
}
