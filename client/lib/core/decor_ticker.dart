import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// 装饰性循环动画（流场壁纸、头像光环、跳动的点、光标、微光…）共用的低帧率节拍。
///
/// 普通 AnimationController 每次屏幕刷新都要出一帧：在 120Hz 的手机上，只要还有一个光环在转，
/// 整个界面就要每秒重新绘制 120 次（Impeller 没有图层缓存，每帧都是整屏重绘），既卡又费电。
/// 装饰动画改用 [DecorTicker]：所有装饰动画对齐到同一个约 30 帧/秒的节拍，同一拍一起推进、只出一帧。
/// 滚动、拖动、页面切换等交互动画不受影响，照常按屏幕刷新率满帧运行。
class DecorTicker extends Ticker {
  DecorTicker(super.onTick, {super.debugLabel, this.every = 1}) : assert(every >= 1);

  /// 每隔几拍推进一次：流场壁纸变化极慢，用 2（约 15 帧/秒）就足够顺滑。
  final int every;

  bool _queued = false;
  int _beats = 0;

  @override
  bool get scheduled => _queued || super.scheduled;

  @override
  void scheduleTick({bool rescheduling = false}) {
    if (!rescheduling) {
      // 刚启动（或解除静音）时立即出第一帧，动画不会“慢半拍”才开始。
      super.scheduleTick();
      return;
    }
    _queued = true;
    DecorBeat.instance._add(this);
  }

  void _beat() {
    if (!_queued) return;
    if (++_beats < every) {
      // 这一拍跳过，继续排队等下一拍（不出帧）。
      DecorBeat.instance._add(this);
      return;
    }
    _beats = 0;
    _queued = false;
    // 这里在计时器回调里（不在上一帧的回调之内），按新登记的帧回调处理（rescheduling 只允许在帧回调里用）。
    if (shouldScheduleTick) super.scheduleTick();
  }

  @override
  void unscheduleTick() {
    if (_queued) {
      _queued = false;
      DecorBeat.instance._remove(this);
    }
    super.unscheduleTick();
  }
}

/// 装饰节拍：一个计时器，到点时把排队的装饰 ticker 一起放行，它们会在同一帧里推进。
class DecorBeat {
  DecorBeat._();

  static final instance = DecorBeat._();

  /// 两拍之间的等待。加上等下一次屏幕刷新的时间，实际约 30 帧/秒（120Hz 屏）或 28 帧/秒（60Hz 屏）。
  static const interval = Duration(milliseconds: 28);

  final _queue = <DecorTicker>{};
  Timer? _timer;
  Timer? _quiet;

  /// 接下来 [period] 内装饰动画先停一停（不出帧），到时自动继续；再次调用从现在起重新计时。
  ///
  /// 列表滚动、拖动时调用：手机上壁纸每推进一拍，上面所有毛玻璃都要重新模糊一遍，
  /// 和滚动抢同一帧的 GPU 时间就会掉帧。滚动期间暂停装饰，帧预算全留给滚动的内容。
  void quietFor(Duration period) {
    // 没有装饰动画在等下一拍时不用暂停（滚动的下一帧还会再调用）。
    if (_queue.isEmpty) return;
    _quiet?.cancel();
    _quiet = Timer(period, () {
      _quiet = null;
      if (_queue.isNotEmpty && !_asleep) {
        _timer?.cancel();
        _timer = Timer(Duration.zero, _fire);
      }
    });
  }

  /// 现在是否处于暂停期（测试用）。
  @visibleForTesting
  bool get quiet => _quiet != null;

  bool _asleep = false;
  bool get asleep => _asleep;

  /// 没人在用、也没有成员在工作时，装饰动画整体停下（界面一帧都不画，省电、手机不发热）；
  /// 一有操作或新动静就醒来，从停下的地方接着动。
  void setAsleep(bool asleep) {
    if (asleep == _asleep) return;
    _asleep = asleep;
    if (!asleep && _queue.isNotEmpty && _quiet == null) {
      _timer?.cancel();
      _timer = Timer(Duration.zero, _fire);
    }
  }

  /// 正在等待下一拍的装饰动画数量（测试用）。
  @visibleForTesting
  int get pending => _queue.length;

  void _add(DecorTicker t) {
    _queue.add(t);
    // 同一拍推进的装饰动画在同一帧里重新排队，只会启动一个计时器，下一拍它们又一起推进。
    _timer ??= Timer(interval, _fire);
  }

  void _remove(DecorTicker t) {
    _queue.remove(t);
    if (_queue.isEmpty) {
      _timer?.cancel();
      _timer = null;
      _quiet?.cancel();
      _quiet = null;
    }
  }

  void _fire() {
    _timer = null;
    // 暂停或休眠期间先不放行；结束时会重新排一拍。
    if (_quiet != null || _asleep) return;
    final batch = _queue.toList(growable: false);
    _queue.clear();
    for (final t in batch) {
      t._beat();
    }
  }
}

/// 与 [SingleTickerProviderStateMixin] 用法相同，但创建的是低帧率的 [DecorTicker]。
/// 只用于不影响交互的循环装饰动画。
mixin DecorTickerProviderStateMixin<T extends StatefulWidget> on State<T> implements TickerProvider {
  DecorTicker? _ticker;
  ValueListenable<TickerModeData>? _tickerModeNotifier;

  /// 每隔几拍推进一次（见 [DecorTicker.every]）。
  int get decorEvery => 1;

  @override
  Ticker createTicker(TickerCallback onTick) {
    assert(_ticker == null, '$runtimeType 只能创建一个装饰 ticker（DecorTickerProviderStateMixin）。');
    _ticker = DecorTicker(
      onTick,
      every: decorEvery,
      debugLabel: kDebugMode ? 'decor ${describeIdentity(this)}' : null,
    );
    _updateTickerModeNotifier();
    _updateTicker();
    return _ticker!;
  }

  @override
  void dispose() {
    assert(
      _ticker == null || !_ticker!.isActive,
      '$this 在装饰 ticker 仍在运行时被销毁：请先在 dispose 里销毁 AnimationController。',
    );
    _tickerModeNotifier?.removeListener(_updateTicker);
    _tickerModeNotifier = null;
    super.dispose();
  }

  @override
  void activate() {
    super.activate();
    _updateTickerModeNotifier();
    _updateTicker();
  }

  void _updateTicker() {
    final values = _tickerModeNotifier!.value;
    final ticker = _ticker;
    if (ticker == null) return;
    ticker.muted = !values.enabled;
    ticker.forceFrames = values.forceFrames;
  }

  void _updateTickerModeNotifier() {
    final next = TickerMode.getValuesNotifier(context);
    if (next == _tickerModeNotifier) return;
    _tickerModeNotifier?.removeListener(_updateTicker);
    next.addListener(_updateTicker);
    _tickerModeNotifier = next;
  }
}
