import 'dart:async';
import 'dart:collection';

import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:synchronized/synchronized.dart';

import 'package:moxxmpp/src/stanza.dart';
import 'package:moxxmpp/src/stringxml.dart';

class StanzaQueueEntry {
  const StanzaQueueEntry(this.details, this.completer);

  /// The actual data to send.
  final StanzaDetails details;

  /// The [Completer] to resolve when the response is received.
  final Completer<XMLNode>? completer;

  void cancel(Stanza stanza) {
    completer?.complete(
      Stanza(
        tag: stanza.tag,
        to: stanza.from,
        from: stanza.to,
        id: stanza.id,
        type: 'error',
      ),
    );
  }
}

/// A function that is executed when a job is popped from the queue.
typedef SendStanzaFunction = Future<void> Function(StanzaQueueEntry);

/// A function that is called before popping a queue item. Should return true when
/// the [SendStanzaFunction] can be executed.
typedef CanSendCallback = Future<bool> Function();

/// Sends queued stanzas in order, allowing live IQ requests during encryption.
class AsyncStanzaQueue {
  AsyncStanzaQueue(this._sendStanzaFunction, this._canSendCallback);

  /// The lock for accessing [AsyncStanzaQueue._queue].
  final Lock _lock = Lock();

  /// The actual job queue.
  final Queue<StanzaQueueEntry> _queue = Queue<StanzaQueueEntry>();

  /// Sends the stanza when we can pop from the queue.
  final SendStanzaFunction _sendStanzaFunction;

  final CanSendCallback _canSendCallback;

  @visibleForTesting
  Queue<StanzaQueueEntry> get queue => _queue;

  bool _running = false;
  final Logger _log = Logger('AsyncStanzaQueue');

  Future<void> enqueueStanza(StanzaQueueEntry entry) {
    return _lock.synchronized(() async {
      // Encryption may await device discovery or a bundle IQ. Blocking that
      // IQ behind the message would deadlock the sender.
      if (_running &&
          entry.details.stanza.tag == 'iq' &&
          entry.details.awaitable &&
          await _canSendCallback()) {
        unawaited(_send(entry));
        return;
      }
      _queue.add(entry);
      await _startNext();
    });
  }

  Future<void> clear() => _lock.synchronized(() {
    for (final entry in _queue) {
      entry.cancel(entry.details.stanza);
    }
    _queue.clear();
  });

  Future<void> restart() => _lock.synchronized(_startNext);

  // Called under _lock. The actual send must run outside the critical section.
  Future<void> _startNext() async {
    if (_running || _queue.isEmpty || !await _canSendCallback()) return;
    _running = true;
    unawaited(_runJob(_queue.removeFirst()));
  }

  Future<void> _send(StanzaQueueEntry entry) async {
    try {
      await _sendStanzaFunction(entry);
    } catch (error, stack) {
      final completer = entry.completer;
      if (completer != null && !completer.isCompleted) {
        completer.completeError(error, stack);
      } else {
        _log.severe('Stanza send failed', error, stack);
      }
    }
  }

  Future<void> _runJob(StanzaQueueEntry entry) async {
    await _send(entry);
    await _lock.synchronized(() {
      _running = false;
      return _startNext();
    });
  }
}
