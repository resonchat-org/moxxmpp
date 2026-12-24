import 'package:moxxmpp/src/jid.dart';
import 'package:moxxmpp/src/namespaces.dart';
import 'package:moxxmpp/src/stringxml.dart';
import 'package:moxxmpp/src/xeps/xep_0060/errors.dart';
import 'package:moxxmpp/src/xeps/xep_0060/xep_0060.dart';

/// A public XEP-0292 card with RFC 6351 property values in document order.
class VCard4 {
  VCard4(this._card) {
    if (_card.tag != 'vcard' || _card.xmlns != vCard4Xmlns) {
      throw const FormatException('Unexpected vCard4 payload');
    }
  }

  final XMLNode _card;

  bool _matches(XMLNode node, String tag) =>
      node.tag == tag && (node.xmlns == null || node.xmlns == vCard4Xmlns);

  /// RFC 6350 allows a text name, UTC offset or URI for the time zone.
  Iterable<String> get timeZones sync* {
    yield* values('tz');
    yield* values('tz', 'utc-offset');
    yield* values('tz', 'uri');
  }

  /// Reads a property such as fn/text, tel/uri or n/surname.
  Iterable<String> values(String property, [String kind = 'text']) sync* {
    for (final entry in _card.children) {
      if (!_matches(entry, property)) continue;
      for (final child in entry.children) {
        if (_matches(child, kind) && child.children.isEmpty) {
          yield child.innerText();
        }
      }
    }
  }
}

/// Retrieves vCard4 profiles published via personal eventing.
extension VCard4PubSub on PubSubManager {
  /// Returns null when a card is unavailable or the node is inaccessible.
  Future<VCard4?> fetchVCard4(JID jid) async {
    final result = await getItems(jid.toBare(), vCard4Node, maxItems: 1);
    if (result.isType<PubSubError>()) return null;
    final item = result.get<List<PubSubItem>>().firstOrNull;
    return item == null ? null : VCard4(item.payload);
  }
}
