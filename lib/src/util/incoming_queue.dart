import 'dart:async';

import 'package:logging/logging.dart';
import 'package:synchronized/synchronized.dart';

import 'package:moxxmpp/src/awaiter.dart';
import 'package:moxxmpp/src/parser.dart';

/// A queue for incoming [XMPPStreamObject]s to ensure "in order"
/// processing (except for stanzas that are awaited).
class IncomingStanzaQueue {
  IncomingStanzaQueue(this._callback, this._stanzaAwaiter);

  // Admission must stay open while a handler waits for a bypassable IQ.
  final Lock _admission = Lock();
  final Lock _processing = Lock();

  /// The function to call to process an incoming stream object.
  final Future<void> Function(XMPPStreamObject) _callback;

  /// Logger.
  final Logger _log = Logger('IncomingStanzaQueue');

  final StanzaAwaiter _stanzaAwaiter;

  Future<void> _processStreamObject(XMPPStreamObject object) async {
    try {
      await _callback(object);
    } catch (error, stack) {
      _log.severe('Incoming stream handler failed', error, stack);
    }
  }

  Future<void> addStanza(List<XMPPStreamObject> objects) {
    return _admission.synchronized(() async {
      for (final object in objects) {
        if (await canBypassQueue(object)) {
          unawaited(_processStreamObject(object));
        } else {
          unawaited(
            _processing.synchronized(() => _processStreamObject(object)),
          );
        }
      }
    });
  }

  Future<bool> canBypassQueue(XMPPStreamObject object) async {
    if (object is XMPPStreamHeader) {
      return false;
    }

    object as XMPPStreamElement;
    final (awaited, canBypass) = await _stanzaAwaiter.isAwaited(object.node);
    return awaited && canBypass;
  }
}
