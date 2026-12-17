import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// In memory for one connection. Only text and uploaded attachment references
/// are retained. Editors, IME composition, focus and file bytes stay local.
class ComposerDraft extends ChangeNotifier {
  TextEditingValue edit = TextEditingValue.empty;
  final attachments = <DraftAttachment>[];
  bool sending = false;

  void updateAttachment(DraftAttachment item) {
    final i = attachments.indexWhere((a) => a.localId == item.localId);
    if (i < 0) return;
    attachments[i] = item;
    notifyListeners();
  }

  void beginSend() {
    sending = true;
    notifyListeners();
  }

  void finishSend({required bool confirmed, required String text, required List<String> sentIds}) {
    if (confirmed) {
      if (edit.text == text) edit = TextEditingValue.empty;
      attachments.removeWhere((a) => sentIds.contains(a.attachmentId));
    }
    sending = false;
    notifyListeners();
  }
}

class DraftAttachment {
  const DraftAttachment({
    required this.localId,
    required this.name,
    required this.size,
    required this.uploading,
    this.attachmentId,
    this.error,
  });

  final String localId;
  final String name;
  final int size;
  final bool uploading;
  final String? attachmentId;
  final String? error;
}
