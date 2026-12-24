import 'package:synchronized/synchronized.dart';

import 'package:moxxmpp/src/events.dart';
import 'package:moxxmpp/src/jid.dart';
import 'package:moxxmpp/src/managers/base.dart';
import 'package:moxxmpp/src/managers/namespaces.dart';
import 'package:moxxmpp/src/namespaces.dart';
import 'package:moxxmpp/src/stanza.dart';
import 'package:moxxmpp/src/stringxml.dart';

/// The complete set of notes returned by private storage or accepted on write.
class AnnotationsUpdatedEvent extends XmppEvent {
  AnnotationsUpdatedEvent(this.notes);
  final Map<String, String> notes;
}

/// XEP-0145 annotations stored in the account's XEP-0049 private storage.
class AnnotationsManager extends XmppManagerBase {
  AnnotationsManager() : super(annotationsManager);

  final _lock = Lock();
  Map<String, String>? _notes;

  /// Last known notes by bare JID. Null until the first successful request.
  Map<String, String>? get notes => _notes;

  @override
  Future<bool> isSupported() => isFeatureSupported(privateStorageXmlns);

  /// Explicitly refresh the entire document, including notes removed elsewhere.
  Future<Map<String, String>> fetch() => _lock.synchronized(() async {
    return _publish(await _readDocument());
  });

  /// Concurrent lookups share the same document.
  Future<String> load(JID jid) => _lock.synchronized(() async {
    final entries = _notes ?? _publish(await _readDocument());
    return entries[jid.toBare().toString().toLowerCase()] ?? '';
  });

  /// Serializes read-modify-write operations on this account's document.
  /// [change] receives the current note and returns its replacement.
  /// Returning the empty string removes the annotation.
  Future<void> update(
    JID jid,
    String Function(String current) change,
  ) => _lock.synchronized(() async {
    // Always compare against the current server document, even on a cache hit.
    final document = await _readDocument();
    final peer = jid.toBare().toString();
    final old = _find(document, peer);
    final current = old?.innerText() ?? '';
    var confirmed = document;
    try {
      final next = change(current);
      if (current != next) {
        confirmed = await _writeNote(document, peer, next, old);
      }
    } finally {
      // A conflict or rejected write still leaves a valid server read.
      _publish(confirmed);
    }
  });

  Future<XMLNode> _request(String type, XMLNode storage) async {
    final result = await getAttributes()
        .sendStanza(
          StanzaDetails(
            Stanza.iq(
              type: type,
              children: [
                XMLNode.xmlns(
                  tag: 'query',
                  xmlns: privateStorageXmlns,
                  children: [storage],
                ),
              ],
            ),
            shouldEncrypt: false,
          ),
        )
        .timeout(const Duration(seconds: 15));
    if (result == null || result.attributes['type'] != 'result') {
      throw StateError('Private storage request failed');
    }
    return result;
  }

  Map<String, String> _publish(XMLNode document) {
    final entries = <String, String>{};
    for (final child in document.children) {
      final jid = _noteJid(child);
      if (jid != null) entries.putIfAbsent(jid, child.innerText);
    }
    final notes = Map<String, String>.unmodifiable(entries);
    _notes = notes;
    getAttributes().sendEvent(AnnotationsUpdatedEvent(notes));
    return notes;
  }

  Future<XMLNode> _readDocument() async {
    final result = await _request(
      'get',
      XMLNode.xmlns(tag: 'storage', xmlns: rosterNotesXmlns),
    );
    return result
            .firstTag('query', xmlns: privateStorageXmlns)
            ?.firstTag('storage', xmlns: rosterNotesXmlns) ??
        (throw const FormatException('Missing roster notes'));
  }

  String? _noteJid(XMLNode child) =>
      child.tag == 'note' &&
          (child.attributes['xmlns'] ?? rosterNotesXmlns) == rosterNotesXmlns
      ? (child.attributes['jid'] as String?)?.toLowerCase()
      : null;

  bool _matches(XMLNode child, String peer) =>
      _noteJid(child) == peer.toLowerCase();

  XMLNode? _find(XMLNode document, String peer) =>
      document.children.where((e) => _matches(e, peer)).firstOrNull;

  Future<XMLNode> _writeNote(
    XMLNode document,
    String peer,
    String text,
    XMLNode? old,
  ) async {
    final now = DateTime.now().toUtc().toIso8601String();
    final updated = XMLNode(
      tag: 'storage',
      attributes: document.attributes,
      children: [
        for (final child in document.children)
          if (!_matches(child, peer)) child,
        if (text.isNotEmpty)
          XMLNode(
            tag: 'note',
            attributes: {
              ...?old?.attributes,
              'jid': peer,
              'cdate': old?.attributes['cdate'] ?? now,
              'mdate': now,
            },
            text: text,
          ),
      ],
    );
    await _request('set', updated);
    return updated;
  }
}
