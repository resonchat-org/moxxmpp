// Copyright (C) 2026 ResonChat contributors.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';
import '../helpers/manager.dart';

class _Rooms extends MUCManager {
  final room = RoomState(
    roomJid: JID.fromString('room@example.org'),
    joined: true,
    nick: 'mine',
  );

  @override
  Future<RoomState?> getRoomState(JID roomJid) async => room;
}

void main() {
  final own = TestingManagerHolder.jid;
  final peer = JID.fromString('peer@example.org/phone');
  final author = JID.fromString('room@example.org/author');
  late TestingManagerHolder holder;
  late ChatMarkerManager manager;
  late _Rooms rooms;
  setUp(() async {
    holder = TestingManagerHolder();
    manager = ChatMarkerManager();
    rooms = _Rooms();
    await holder.register([manager, rooms]);
  });

  Future<void> parse(
    Stanza stanza, [
    List<StanzaHandlerExtension> extensions = const [],
  ]) async {
    await manager.getIncomingStanzaHandlers().single.callback(
      stanza,
      StanzaHandlerData(false, false, stanza, TypedMap.fromList(extensions)),
    );
  }

  test('a sent carbon retains its original recipient and direction', () async {
    await parse(
      Stanza.message(
        from: own.toString(),
        to: peer.toString(),
        type: 'chat',
        children: [const ChatMarkerData(ChatMarker.displayed, 'seen').toXML()],
      ),
      [const CarbonsData(true, direction: CarbonDirection.sent)],
    );
    final event = holder.sentEvents.single as ChatMarkerEvent;
    expect(event.from, own);
    expect(event.to, peer);
    expect(event.carbonDirection, CarbonDirection.sent);
    expect(event.archive, isNull);
    expect(event.messageType, 'chat');
  });

  test(
    'room author-scoped ids round-trip; delayed readers never borrow live identity',
    () async {
      final marker = ChatMarkerData(
        ChatMarker.displayed,
        'local',
        sender: author,
      ).toXML();
      expect(marker.attributes['sender'], author.toString());
      rooms.room.members['reader'] = RoomMember(
        'reader',
        Affiliation.member,
        Role.participant,
        realJid: peer,
      );
      final item = XMLNode.xmlns(
        tag: 'x',
        xmlns: mucUserXmlns,
        children: [
          XMLNode(tag: 'item', attributes: {'jid': 'archived@example.org'}),
        ],
      );
      Stanza group({bool delayed = false}) => Stanza.message(
        type: 'groupchat',
        from: 'room@example.org/reader',
        to: own.toString(),
        children: [
          marker,
          item,
          if (delayed) XMLNode.xmlns(tag: 'delay', xmlns: delayedDeliveryXmlns),
        ],
      );
      await parse(group());
      await parse(group(delayed: true));
      final events = holder.sentEvents.cast<ChatMarkerEvent>();
      expect(events.first.sender, author);
      expect(events.first.roomReader, peer.toBare());
      expect(events.last.roomReader, isNull);
      final results = <XmppEvent>[];
      await parse(group(), [
        MAMData(
          'catch-up',
          DelayedDeliveryData(author.toBare(), DateTime.utc(2026)),
          onResult: results.add,
        ),
      ]);
      final archived = results.single as ChatMarkerEvent;
      expect(archived.archive, author.toBare());
      expect(archived.roomReader, JID.fromString('archived@example.org'));
      expect(events, hasLength(2));
    },
  );

  test(
    'invalid room author, wrong message type and ambiguous markers are ignored',
    () async {
      for (final sender in [
        '',
        'room@example.org',
        'other@example.org/author',
        'room@example.org/',
      ]) {
        await parse(
          Stanza.message(
            type: 'groupchat',
            from: 'room@example.org/reader',
            children: [
              XMLNode.xmlns(
                tag: 'displayed',
                xmlns: chatMarkersXmlns,
                attributes: {'sender': sender, 'id': '1'},
              ),
            ],
          ),
        );
      }
      final marker = ChatMarkerData(
        ChatMarker.displayed,
        '1',
        sender: author,
      ).toXML();
      await parse(
        Stanza.message(
          type: 'chat',
          from: 'room@example.org/reader',
          children: [marker],
        ),
      );
      await parse(
        Stanza.message(
          type: 'groupchat',
          from: 'room@example.org/reader',
          children: [marker, marker],
        ),
      );
      expect(holder.sentEvents, isEmpty);
    },
  );
}
