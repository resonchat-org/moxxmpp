import 'dart:async';

import 'package:moxxmpp/src/jid.dart';
import 'package:moxxmpp/src/stanza.dart';
import 'package:moxxmpp/src/stringxml.dart';

/// (JID we sent a stanza to, the id of the sent stanza, the tag of the sent stanza).
// ignore: avoid_private_typedef_functions
typedef _StanzaCompositeKey = (String?, String, String);

/// (The completer to be completed when the response is received, flag indicating
///  whether the response can bypass the queue)
// ignore: avoid_private_typedef_functions
typedef _PendingData = (Completer<XMLNode>, bool);

/// (Is the stanza awaited, can it bypass the queue)
typedef IsAwaitedResult = (bool, bool);

/// Matches replies by recipient, stanza id and tag.
class StanzaAwaiter {
  StanzaAwaiter(this._account);

  final JID Function() _account;
  final Map<_StanzaCompositeKey, _PendingData> _pending = {};

  // Server IQs may use the domain, our bare JID, our bound resource or
  // no address. For other IQs the sender must be the exact recipient.
  _StanzaCompositeKey _key(String? jid, String id, String tag) {
    if (tag == 'iq' && jid != null) {
      final account = _account();
      if (jid == account.domain ||
          jid == account.toString() ||
          jid == account.toBare().toString()) {
        return (null, id, tag);
      }
    }
    return (jid, id, tag);
  }

  /// Register synchronously before writing. Only the reply is asynchronous.
  Future<XMLNode> addPending(
    String? to,
    String id,
    String tag, {
    bool responseCanBypassQueue = true,
  }) {
    final key = _key(to, id, tag);
    if (_pending.containsKey(key)) {
      throw StateError('Duplicate pending $tag id $id for $to');
    }
    final completer = Completer<XMLNode>();
    _pending[key] = (completer, responseCanBypassQueue);
    return completer.future;
  }

  /// No reply can arrive for a stanza rejected by the transport.
  void cancel(Stanza stanza) {
    final key = _key(stanza.to, stanza.id!, stanza.tag);
    _pending
        .remove(key)
        ?.$1
        .complete(
          Stanza(
            tag: stanza.tag,
            from: stanza.to,
            to: stanza.from,
            id: stanza.id,
            type: 'error',
          ),
        );
  }

  /// End requests whose replies can no longer arrive. Match the local
  /// error response used when a pre-send handler cancels a stanza.
  void cancelPending() {
    for (final entry in _pending.entries) {
      final (from, id, tag) = entry.key;
      entry.value.$1.complete(
        Stanza(tag: tag, from: from, id: id, type: 'error'),
      );
    }
    _pending.clear();
  }

  // Both preview (queue bypass) and consumption must use identical rules.
  _StanzaCompositeKey? _responseKey(XMLNode stanza) {
    final id = stanza.attributes['id'] as String?;
    if (id == null || _pending.isEmpty) return null;
    if (stanza.tag == 'iq' &&
        !const ['result', 'error'].contains(stanza.attributes['type'])) {
      return null;
    }
    final from = stanza.attributes['from'] as String?;
    return _key(from, id, stanza.tag);
  }

  Future<bool> onData(XMLNode stanza) async {
    final key = _responseKey(stanza);
    if (key == null) return false;
    final pending = _pending.remove(key);
    if (pending == null) return false;
    pending.$1.complete(stanza);
    return true;
  }

  Future<IsAwaitedResult> isAwaited(XMLNode stanza) async {
    final key = _responseKey(stanza);
    final pending = key == null ? null : _pending[key];
    return (pending != null, pending?.$2 ?? false);
  }
}
