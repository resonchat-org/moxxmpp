// Copyright (C) 2026 ResonChat contributors.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';
import '../helpers/manager.dart';

void main() {
  test('receipts and markers preserve replies and ignore bounces', () async {
    final holder = TestingManagerHolder();
    final receipts = MessageDeliveryReceiptManager();
    final markers = ChatMarkerManager();
    await holder.register([receipts, markers]);
    for (final type in ['error', 'chat']) {
      final stanza = Stanza.message(
        type: type,
        from: 'alice@example.org/phone',
        children: [
          XMLNode(tag: 'body', text: 'reply'),
          XMLNode.xmlns(
            tag: 'received',
            xmlns: deliveryXmlns,
            attributes: {'id': '1'},
          ),
          XMLNode.xmlns(
            tag: 'displayed',
            xmlns: chatMarkersXmlns,
            attributes: {'id': '2'},
          ),
        ],
      );
      final state = StanzaHandlerData(false, false, stanza, TypedMap());
      for (final manager in [receipts, markers]) {
        await manager.getIncomingStanzaHandlers().first.callback(stanza, state);
        expect(state.done, isFalse);
      }
      if (type == 'error') expect(holder.sentEvents, isEmpty);
    }
    expect(
      holder.sentEvents.whereType<DeliveryReceiptReceivedEvent>().single.id,
      '1',
    );
    expect(holder.sentEvents.whereType<ChatMarkerEvent>().single.id, '2');
  });

  test(
    'receipts preserve the addressee and ignore errors and missing IDs',
    () async {
      final holder = TestingManagerHolder();
      final manager = MessageDeliveryReceiptManager();
      await holder.register([manager]);
      final handler = manager.getIncomingStanzaHandlers().first;
      for (final (type, id) in [('error', '1'), ('chat', ''), ('chat', '1')]) {
        final stanza = Stanza.message(
          type: type,
          from: 'me@example.org/phone',
          to: 'alice@example.org',
          children: [
            XMLNode.xmlns(
              tag: 'received',
              xmlns: deliveryXmlns,
              attributes: {if (id.isNotEmpty) 'id': id},
            ),
          ],
        );
        await handler.callback(
          stanza,
          StanzaHandlerData(false, false, stanza, TypedMap()),
        );
      }
      final receipt = holder.sentEvents.single as DeliveryReceiptReceivedEvent;
      expect(receipt.to, JID.fromString('alice@example.org'));
      expect(receipt.id, '1');
    },
  );
}
