// Copyright (C) 2026 ResonChat contributors.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';
import 'helpers/manager.dart';

void main() {
  test(
    'only subscribe requests approval, replies and withdrawals retain their direction',
    () async {
      final holder = TestingManagerHolder();
      final manager = PresenceManager();
      await holder.register([manager]);
      final handler = manager.getIncomingStanzaHandlers().single;
      Future<void> receive(
        String type, {
        String? from = 'a@example.org/mobile',
      }) async {
        final stanza = Stanza.presence(type: type, from: from);
        final state = await handler.callback(
          stanza,
          StanzaHandlerData(false, false, stanza, TypedMap()),
        );
        expect(state.done, isTrue);
      }

      await receive('subscribe');
      expect(
        holder.sentEvents.removeLast(),
        isA<SubscriptionRequestReceivedEvent>(),
      );
      for (final change in SubscriptionChange.values) {
        await receive(change.name);
        final event =
            holder.sentEvents.removeLast() as SubscriptionChangedEvent;
        expect(event.change, change);
        expect(event.from.toString(), 'a@example.org/mobile');
      }
      await receive('subscribe', from: null);
      await receive('unsubscribed', from: '');
      await receive('probe');
      expect(holder.sentEvents, isEmpty);
    },
  );
}
