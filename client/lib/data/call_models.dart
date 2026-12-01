import 'package:flutter/foundation.dart';

import 'models.dart';

// ---------------------------------------------------------------------------
// 成员之间的点名往来（宿主能力位 members.calls）：对话模式里成员在自己的回合中调用 send_message，
// 点名其他成员交流、质疑或求助。宿主在三类消息的 meta 上记录往来：
// - meta.call：发起者的点名（回合里发出的 post_*，producerTurnKey 指向发起回合）；
// - meta.callReply：被点名者这一回合的最终回复，交回发起者（wakes 为真时会再唤醒 TA）；
// - meta.callFollowUp：发起者被回应唤醒后的跟进回合，结论交回最初请 TA 回答的人。
// ---------------------------------------------------------------------------

enum CallIntent { talk, challenge, ask }

extension CallIntentInfo on CallIntent {
  String get label => switch (this) {
        CallIntent.talk => '交流',
        CallIntent.challenge => '质疑',
        CallIntent.ask => '求助',
      };

  /// 发起一方：“质疑 Sol”“向 Sol 求助”“和 Sol 交流”。
  String phrase(String names) => switch (this) {
        CallIntent.talk => '和 $names 交流',
        CallIntent.challenge => '质疑 $names',
        CallIntent.ask => '向 $names 求助',
      };

  /// 回合进行中的状态：“质疑 Sol 中”“向 Sol 求助中”“和 Sol 交流中”。
  String progress(String names) => switch (this) {
        CallIntent.talk => names.isEmpty ? '交流中' : '和 $names 交流中',
        CallIntent.challenge => names.isEmpty ? '质疑中' : '质疑 $names 中',
        CallIntent.ask => names.isEmpty ? '求助中' : '向 $names 求助中',
      };

  static CallIntent? parse(Object? value) => CallIntent.values.asNameMap()[value];

  /// 被点名一方的回复：“回应 Astra 的质疑”“答复 Astra 的求助”“回复 Astra”。
  String answerPhrase(String caller) => switch (this) {
        CallIntent.talk => '回复 $caller',
        CallIntent.challenge => '回应 $caller 的质疑',
        CallIntent.ask => '答复 $caller 的求助',
      };

  /// 发起者收到回复后的跟进：“收到 Sol 的回应”“收到 Sol 的答复”“收到 Sol 的回复”。
  String followUpPhrase(String replier) => switch (this) {
        CallIntent.talk => '收到 $replier 的回复',
        CallIntent.challenge => '收到 $replier 的回应',
        CallIntent.ask => '收到 $replier 的答复',
      };
}

CallIntent _intent(Object? v) => CallIntent.values.asNameMap()[v] ?? CallIntent.talk;
List<String> _ids(Object? v) => v is List ? v.whereType<String>().toList() : const [];

/// 发起者的一次点名（`meta.call`）。
@immutable
class MemberCall {
  const MemberCall({required this.intent, required this.expectReply, this.targets = const [], this.origin = userId});

  final CallIntent intent;

  /// 对方的回复会不会交回并再唤醒发起者（质疑、求助默认会）。
  final bool expectReply;

  /// 被点名的成员（不含 user）。
  final List<String> targets;

  /// 发起者这一回合原本要回答的人：跟进回合的结论交给 TA。
  final String origin;

  static MemberCall? of(Json meta) {
    final raw = meta['call'];
    if (raw is! Map || raw['intent'] is! String) return null;
    return MemberCall(
      intent: _intent(raw['intent']),
      expectReply: raw['expectReply'] == true,
      targets: _ids(raw['targets']),
      origin: raw['origin'] as String? ?? userId,
    );
  }
}

/// 被点名者的回复（`meta.callReply`）：交回 [caller]。
@immutable
class CallReply {
  const CallReply({required this.callId, required this.caller, required this.intent, this.wakes = false});

  /// 发起点名的那条消息（已并入发起者的回合卡片）。
  final String callId;
  final String caller;
  final CallIntent intent;

  /// 这条回复会再唤醒发起者。
  final bool wakes;

  static CallReply? of(Json meta) {
    final raw = meta['callReply'];
    if (raw is! Map || raw['caller'] is! String) return null;
    return CallReply(
      callId: raw['callId'] as String? ?? '',
      caller: raw['caller'] as String,
      intent: _intent(raw['intent']),
      wakes: raw['wakes'] == true,
    );
  }
}

/// 发起者收到回复后的跟进回合（`meta.callFollowUp`）。
@immutable
class CallFollowUp {
  const CallFollowUp({required this.replyId, required this.withMember, required this.intent, this.callId});

  final String? callId;

  /// 唤醒这一回合的那条回复。
  final String replyId;

  /// 往来的另一方。
  final String withMember;
  final CallIntent intent;

  static CallFollowUp? of(Json meta) {
    final raw = meta['callFollowUp'];
    if (raw is! Map || raw['with'] is! String) return null;
    return CallFollowUp(
      callId: raw['callId'] as String?,
      replyId: raw['replyId'] as String? ?? '',
      withMember: raw['with'] as String,
      intent: _intent(raw['intent']),
    );
  }
}

extension MessageCalls on Message {
  MemberCall? get call => MemberCall.of(meta);
  CallReply? get callReply => CallReply.of(meta);
  CallFollowUp? get callFollowUp => CallFollowUp.of(meta);

  /// 这条消息参与了成员之间的点名往来（点名、回应或跟进）。
  bool get inCallExchange => meta.containsKey('call') || meta.containsKey('callReply') || meta.containsKey('callFollowUp');
}
