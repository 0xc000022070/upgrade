import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:upgrade/application/drops/clips.dart';
import 'package:upgrade/features/files/transfer_queue.dart';
import 'package:upgrade/features/files/transfers.dart';
import 'package:upgrade/features/shell/input/clip_paste.dart';
import 'package:upgrade/features/shell/session/shell_sessions.dart';
import 'package:upgrade/platform/shell/shell_connection.dart';

// The agent reads the clipboard on the paste keystroke, so the next picture's
// clipboard write has to wait for that read.
const attachGap = Duration(milliseconds: 300);

typedef Attachment = ({PasteFile file, QueuedFile queued});

class Attachments extends ChangeNotifier {
  Attachments({
    required this.store,
    required this.session,
    required this.transfers,
  });

  final ShellSessions store;
  final ShellSession session;
  final Transfers transfers;

  String? _status;
  var _busy = false;
  var _left = false;
  List<QueuedFile> _queue = const [];
  List<AttachItem> _items = const [];

  String? get status => _status;
  bool get busy => _busy;
  List<QueuedFile> get queue => _queue;
  List<AttachItem> get items => _items;

  void preparing(int index, int count) =>
      _say('PREPARING ${index + 1} OF $count');

  Future<bool> attachClip(UserIntent intent, Clip clip) async {
    if (_busy) return false;
    _busy = true;
    _queue = const [];
    _say('SENDING');
    return _finish(
      await pasteClip(
        store: store,
        session: session,
        clip: clip,
        action: UserAction(intent),
      ),
    );
  }

  Future<bool> attach(
    UserIntent intent,
    String source,
    Future<List<Attachment>> Function() pick,
  ) async {
    if (_busy) return false;
    final action = UserAction(intent);
    _busy = true;
    _queue = const [];
    _say('READING $source');
    final List<Attachment> picked;
    try {
      picked = await pick();
    } catch (error) {
      _busy = false;
      _say('$source · $error');
      return false;
    }
    if (picked.isEmpty) {
      _busy = false;
      _say(null);
      return false;
    }
    if (_left) return false;
    final items = [for (final p in picked) AttachItem(bytes: p.queued.bytes)];
    final stop = TransferStop();
    final job = transfers.begin(
      verb: 'ATTACHING',
      host: session.host.name,
      files: [for (final p in picked) p.queued],
      stop: stop,
    );
    _queue = [for (final p in picked) p.queued];
    _items = items;
    _say('ATTACHING 1 OF ${picked.length}');
    final last = await pasteFiles(
      store: store,
      session: session,
      files: [
        for (final p in picked)
          (
            fileName: p.file.fileName,
            body: p.file.body.stoppedBy(stop),
            image: p.file.image,
          ),
      ],
      action: action,
      before: (i) async {
        if (_left || stop.stopped) return false;
        _say('ATTACHING ${i + 1} OF ${picked.length}');
        if (i > 0) await Future<void>.delayed(attachGap);
        return !_left;
      },
      onItem: (index, item) {
        job.report(index, item);
        items[index] = item;
        _changed();
      },
    ).whenComplete(job.end);
    return _finish(last, count: picked.length);
  }

  bool _finish(PasteResult result, {int count = 1}) {
    final done = result.outcome != PasteOutcome.failed;
    _busy = false;
    _say(count > 1 && done ? '${result.label} · $count' : result.line);
    return done;
  }

  void _say(String? status) {
    _status = status;
    _changed();
  }

  void _changed() {
    if (!_left) notifyListeners();
  }

  @override
  void dispose() {
    _left = true;
    super.dispose();
  }
}
