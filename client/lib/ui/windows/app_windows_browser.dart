import 'package:flutter/widgets.dart';

import '../../data/models.dart';
import '../../state/room_controller.dart';
import '../process/turn_detail.dart';

void enableMultiWindow(List<String> args) {}

class AppWindows {
  AppWindows._();

  static final instance = AppWindows._();

  bool get supported => false;

  void closeForConnection(String connectionKey) {}
  void closeForRoom(String connectionKey, String roomId) {}
}

class MultiWindowRoot extends StatelessWidget {
  const MultiWindowRoot({super.key, required this.app});

  final Widget app;

  @override
  Widget build(BuildContext context) => app;
}

void openTurnDetail(
  BuildContext context, {
  required RoomController room,
  required ValueNotifier<Message> message,
  int tab = 0,
}) {
  showTurnDetail(context, room: room, message: message, tab: tab);
}
