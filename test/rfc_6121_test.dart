// Copyright (C) 2026 ResonChat contributors.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';

void main() {
  test('ignores unrelated thread namespaces', () {
    expect(
      threadDataFromStanza(
        XMLNode.fromString(
          "<message><thread xmlns='other'>foreign</thread></message>",
        ),
      ),
      isNull,
    );
  });
  group('threadNode / threadDataFromStanza', () {
    test('round-trips id and parent', () {
      final node = threadNode(id: 'abc-123', parent: 'parent-1');
      expect(node.tag, 'thread');
      expect(node.attributes['xmlns'], stanzaXmlns);
      expect(node.innerText(), 'abc-123');
      expect(node.attributes['parent'], 'parent-1');

      final stanza = XMLNode(
        tag: 'message',
        attributes: {'xmlns': stanzaXmlns},
        children: [node],
      );
      final parsed = threadDataFromStanza(stanza)!;
      expect(parsed.id, 'abc-123');
      expect(parsed.parent, 'parent-1');
    });

    test('omits empty parent', () {
      final node = threadNode(id: 'only');
      expect(node.attributes.containsKey('parent'), isFalse);
    });
  });
}
