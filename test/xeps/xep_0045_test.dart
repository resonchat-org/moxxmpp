import 'dart:async';

import 'package:logging/logging.dart';
import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';
import '../helpers/logging.dart';
import '../helpers/manager.dart';
import '../helpers/xmpp.dart';

void main() {
  initLogger();

  test('groupchat identities distinguish current and past occupants', () async {
    final room = JID.fromString('room@conference.test');
    final muc = MUCManager();
    await muc.prepareRoomList([(room, 'me')]);
    final alice = JID.fromString('alice@example.org');
    final bob = JID.fromString('bob@example.org');
    final state = (await muc.getRoomState(room))!..joined = true;
    state.members['nick'] = RoomMember(
      'nick',
      Affiliation.member,
      Role.participant,
      realJid: alice,
      occupantId: 'alice-id',
    );

    Future<JID?> resolve(String items, {bool live = true, String? id}) =>
        resolveMucMessageSender(
          Stanza.message(
            from: '$room/nick',
            type: 'groupchat',
            children: [
              XMLNode.fromString("<x xmlns='$mucUserXmlns'>$items</x>"),
              if (id != null) OccupantIdData(id).toXML(),
            ],
          ),
          muc,
          live: live,
        );
    expect(await resolve(''), alice);
    expect(await resolve("<item jid='$alice/phone'/>"), alice);
    expect(await resolve("<item jid='$bob'/>"), isNull);
    expect(await resolve("<item jid='$bob'/>", live: false), bob);
    expect(await resolve('', live: false), isNull);
    expect(await resolve('', live: false, id: 'alice-id'), alice);
    expect(await resolve('', live: false, id: 'other-id'), isNull);
    expect(await resolve('', id: 'other-id'), isNull);
    for (final items in [
      "<item jid='@example.org'/>",
      "<item jid='example.org'/>",
      "<item jid='$room/nick'/>",
      "<item jid='$alice'/><item jid='$bob'/>",
      "<item xmlns='urn:other' jid='$alice'/>",
    ]) {
      expect(await resolve(items), isNull, reason: items);
    }
  });

  test('occupant id is a unique child, never the stanza id', () async {
    final handler = OccupantIdManager().getIncomingStanzaHandlers().single;
    for (final ids in [
      <String>[],
      [''],
      ['one'],
      ['one', 'two'],
    ]) {
      final stanza = Stanza.message(
        id: 'wire',
        children: [for (final id in ids) OccupantIdData(id).toXML()],
      );
      final state = await handler.callback(
        stanza,
        StanzaHandlerData(false, false, stanza, TypedMap()),
      );
      expect(
        state.extensions.get<OccupantIdData>()?.id,
        ids.length == 1 && ids.single.isNotEmpty ? 'one' : null,
      );
    }
  });

  for (final condition in [
    'forbidden',
    'not-allowed',
    'registration-required',
  ]) {
    test(
      'join preserves $condition even when the explanation comes first',
      () async {
        final sent = Completer<void>();
        final holder = TestingManagerHolder(
          sendStanza: (_) async {
            sent.complete();
            return null;
          },
        );
        final manager = MUCManager();
        await holder.register([manager]);
        final room = JID.fromString('room@conference.test');
        final joining = manager.joinRoom(room, 'me', resume: true);
        await sent.future;
        final stanza = Stanza.presence(
          from: '$room/me',
          type: 'error',
          children: [
            XMLNode(
              tag: 'error',
              children: [
                XMLNode.xmlns(
                  tag: 'text',
                  xmlns: fullStanzaXmlns,
                  text: 'Reason',
                ),
                XMLNode.xmlns(tag: condition, xmlns: fullStanzaXmlns),
              ],
            ),
          ],
        );
        final handler = manager.getIncomingStanzaHandlers().singleWhere(
          (h) => h.tagName == 'error' && h.stanzaTag == 'presence',
        );
        await handler.callback(
          stanza,
          StanzaHandlerData(false, false, stanza, TypedMap()),
        );
        final error = (await joining).get<MUCError>() as MUCJoinError;
        expect(error.condition, condition);
        expect(error.text, 'Reason');
        expect(error is BannedFromRoomError, condition == 'forbidden');
      },
    );
  }

  test(
    'membership revocation, self rename and kick invalidate distinct state',
    () async {
      final sent = Completer<void>();
      final holder = TestingManagerHolder(
        sendStanza: (_) async {
          sent.complete();
          return null;
        },
      );
      final manager = MUCManager();
      await holder.register([manager]);
      final jid = JID.fromString('room@conference.test');
      final joining = manager.joinRoom(jid, 'me', resume: true);
      await sent.future;
      final handler = manager.getIncomingStanzaHandlers().singleWhere(
        (h) => h.tagXmlns == mucUserXmlns && h.stanzaTag == 'presence',
      );
      Future<void> presence(
        String nick,
        List<String> codes, {
        bool offline = false,
        String? rename,
      }) async {
        final stanza = Stanza.presence(
          from: '$jid/$nick',
          type: offline ? 'unavailable' : null,
          children: [
            OccupantIdData('identity-$nick').toXML(),
            XMLNode.xmlns(
              tag: 'x',
              xmlns: mucUserXmlns,
              children: [
                XMLNode(
                  tag: 'item',
                  attributes: {
                    'role': offline ? 'none' : 'participant',
                    'affiliation': codes.contains('321') ? 'none' : 'member',
                    if (rename != null) 'nick': rename,
                  },
                ),
                for (final code in codes)
                  XMLNode(tag: 'status', attributes: {'code': code}),
              ],
            ),
          ],
        );
        await handler.callback(
          stanza,
          StanzaHandlerData(false, false, stanza, TypedMap()),
        );
      }

      await presence('other', []);
      await presence('me', ['110']);
      expect((await joining).get<bool>(), isTrue);
      final private = Stanza.message(from: '$jid/other', type: 'chat');
      final received = await manager
          .getIncomingStanzaHandlers()
          .singleWhere((h) => h.stanzaTag == 'message')
          .callback(
            private,
            StanzaHandlerData(false, false, private, TypedMap()),
          );
      final snapshot = received.extensions.get<MucPrivateMessageData>();
      await presence('other', ['321'], offline: true);
      expect(snapshot?.sender?.occupantId, 'identity-other');
      expect(
        holder.sentEvents.whereType<MucAffiliationsChangedEvent>(),
        hasLength(1),
      );
      await presence('me', ['110', '303'], offline: true, rename: 'new');
      await presence('new', ['110']);
      final room = await manager.getRoomState(jid);
      expect(room!.members.keys, ['new']);
      expect(room.nick, 'new');
      expect(
        holder.sentEvents.whereType<OwnDataChangedEvent>().single.nick,
        'new',
      );
      expect(holder.sentEvents.whereType<MucRoomLeftEvent>(), isEmpty);
      await presence('new', ['110', '307'], offline: true);
      expect(await manager.getRoomState(jid), isNull);
      expect(holder.sentEvents.last, isA<MucRoomLeftEvent>());
    },
  );

  for (final cause in ['status', 'reason', 'kick', 'destroy']) {
    test(
      'pending join distinguishes old self-presence from removal: $cause',
      () async {
        final sent = Completer<void>();
        final holder = TestingManagerHolder(
          sendStanza: (_) async {
            sent.complete();
            return null;
          },
        );
        final manager = MUCManager();
        await holder.register([manager]);
        final room = JID.fromString('room@conference.test');
        final joining = manager.joinRoom(room, 'me');
        await sent.future;
        Future<void> receive(String xml) async {
          final stanza = Stanza.fromXMLNode(XMLNode.fromString(xml));
          final handler = manager.getIncomingStanzaHandlers().singleWhere(
            (h) => h.matches(stanza),
          );
          await handler.callback(
            stanza,
            StanzaHandlerData(false, false, stanza, TypedMap()),
          );
        }

        const replacement = 'Replaced by new connection';
        final oldPresence =
            "<presence from='$room/me' type='unavailable'>"
            "${cause == 'reason' ? '' : '<status>$replacement</status>'}"
            "<x xmlns='$mucUserXmlns'><item role='none' affiliation='member'>"
            "${cause == 'reason' ? '<reason>$replacement</reason>' : ''}"
            "</item><status code='110'/>"
            "${cause == 'kick' ? '<status code="307"/>' : ''}"
            "${cause == 'destroy' ? '<destroy/>' : ''}</x></presence>";
        await receive(oldPresence);
        if (cause == 'kick' || cause == 'destroy') {
          expect((await joining).isType<RoomNotJoinedError>(), isTrue);
          expect(await manager.getRoomState(room), isNull);
          expect(holder.sentEvents.last, isA<MucRoomLeftEvent>());
          return;
        }
        expect(holder.sentEvents.whereType<MucRoomLeftEvent>(), isEmpty);
        await receive(
          "<presence from='$room/me'><x xmlns='$mucUserXmlns'> "
          "<item role='participant' affiliation='member'/><status code='110'/></x></presence>",
        );
        expect((await manager.getRoomState(room))?.joined, isFalse);
        await receive(
          "<message type='groupchat' from='$room'><subject>Topic</subject></message>",
        );
        expect((await joining).get<bool>(), isTrue);
        final state = await manager.getRoomState(room);
        expect(state?.joined, isTrue);
        expect(state?.members['me']?.role, Role.participant);
        await receive(oldPresence);
        expect(await manager.getRoomState(room), isNull);
      },
    );
  }

  for (final resume in [true, false]) {
    test(
      '${resume ? 'resumed' : 'new'} room confirms self-presence without a subject',
      () async {
        final sent = Completer<void>();
        final holder = TestingManagerHolder(
          sendStanza: (_) async {
            sent.complete();
            return null;
          },
        );
        final manager = MUCManager();
        await holder.register([manager]);
        final jid = JID.fromString('room@conference.test');
        final joining = manager.joinRoom(
          jid,
          'me',
          resume: resume,
          maxHistoryStanzas: 0,
        );
        await sent.future;
        final self = Stanza.presence(
          from: 'room@conference.test/me',
          children: [
            XMLNode.xmlns(
              tag: 'x',
              xmlns: mucUserXmlns,
              children: [
                XMLNode(
                  tag: 'item',
                  attributes: {'role': 'moderator', 'affiliation': 'owner'},
                ),
                XMLNode(tag: 'status', attributes: {'code': '110'}),
                if (!resume)
                  XMLNode(tag: 'status', attributes: {'code': '201'}),
              ],
            ),
          ],
        );
        final handler = manager.getIncomingStanzaHandlers().singleWhere(
          (h) => h.tagXmlns == mucUserXmlns && h.stanzaTag == 'presence',
        );
        await handler.callback(
          self,
          StanzaHandlerData(false, false, self, TypedMap()),
        );
        expect((await joining).get<bool>(), isTrue);
        final room = await manager.getRoomState(jid);
        expect(room!.joined, isTrue);
        expect(room.affiliation, Affiliation.owner);
        expect(room.role, Role.moderator);
        expect(room.created, !resume);
        final destroyed = Stanza.presence(
          from: 'room@conference.test/me',
          type: 'unavailable',
          children: [
            XMLNode.xmlns(
              tag: 'x',
              xmlns: mucUserXmlns,
              children: [XMLNode(tag: 'destroy')],
            ),
          ],
        );
        await handler.callback(
          destroyed,
          StanzaHandlerData(false, false, destroyed, TypedMap()),
        );
        expect(await manager.getRoomState(jid), isNull);
        expect(holder.sentEvents.last, isA<MucRoomLeftEvent>());
      },
    );
  }

  test(
    'only a successful admin query can report an empty affiliation list',
    () {
      final query = XMLNode.xmlns(tag: 'query', xmlns: mucAdminXmlns);
      expect(
        mucAffiliationResult(Stanza.iq(type: 'result', children: [query])),
        isEmpty,
      );
      expect(
        mucAffiliationResult(Stanza.iq(type: 'error', children: [query])),
        isNull,
      );
      expect(mucAffiliationResult(Stanza.iq(type: 'result')), isNull);
      expect(mucAffiliationResult(null), isNull);
    },
  );

  test(
    'room discovery sees the policy after join even without a display name',
    () async {
      final room = JID.fromString('private@conference.example.org');
      var joined = false;
      final holder = TestingManagerHolder(
        sendStanza: (_) async => Stanza.iq(
          type: 'result',
          children: [
            XMLNode.xmlns(
              tag: 'query',
              xmlns: discoInfoXmlns,
              children: [
                XMLNode(
                  tag: 'identity',
                  attributes: {
                    'category': 'conference',
                    'type': 'text',
                    if (!joined) 'name': 'Room',
                  },
                ),
                if (joined)
                  XMLNode(
                    tag: 'feature',
                    attributes: {'var': 'muc_nonanonymous'},
                  ),
              ],
            ),
          ],
        ),
      );
      final muc = MUCManager();
      final disco = DiscoManager([]);
      await holder.register([disco, muc]);
      final before = await disco.discoInfoQuery(room);
      expect(before.get<DiscoInfo>().features, isEmpty);
      joined = true;
      final after = await muc.queryRoomInformation(room);
      expect(
        after.get<RoomInformation>().features,
        contains('muc_nonanonymous'),
      );
      expect(after.get<RoomInformation>().name, isEmpty);
    },
  );

  test('Test connecting to MUCs after a reconnection without stream resumption', () async {
    final fakeSocket = StubTCPSocket([
      StringExpectation(
        "<stream:stream xmlns='jabber:client' version='1.0' xmlns:stream='http://etherx.jabber.org/streams' to='test.server' from='polynomdivision@test.server' xml:lang='en'>",
        '''
<stream:stream
    xmlns="jabber:client"
    version="1.0"
    xmlns:stream="http://etherx.jabber.org/streams"
    from="test.server"
    xml:lang="en">
  <stream:features xmlns="http://etherx.jabber.org/streams">
    <mechanisms xmlns="urn:ietf:params:xml:ns:xmpp-sasl">
      <mechanism>PLAIN</mechanism>
    </mechanisms>
    <bind xmlns="urn:ietf:params:xml:ns:xmpp-bind">
      <required/>
    </bind>
  </stream:features>''',
      ),
      StringExpectation(
        "<auth xmlns='urn:ietf:params:xml:ns:xmpp-sasl' mechanism='PLAIN'>AHBvbHlub21kaXZpc2lvbgBhYWFh</auth>",
        '<success xmlns="urn:ietf:params:xml:ns:xmpp-sasl" />',
      ),
      StringExpectation(
        "<stream:stream xmlns='jabber:client' version='1.0' xmlns:stream='http://etherx.jabber.org/streams' to='test.server' from='polynomdivision@test.server' xml:lang='en'>",
        '''
<stream:stream
    xmlns="jabber:client"
    version="1.0"
    xmlns:stream="http://etherx.jabber.org/streams"
    from="test.server"
    xml:lang="en">
  <stream:features xmlns="http://etherx.jabber.org/streams">
    <bind xmlns="urn:ietf:params:xml:ns:xmpp-bind">
      <required/>
    </bind>
    <session xmlns="urn:ietf:params:xml:ns:xmpp-session">
      <optional/>
    </session>
    <csi xmlns="urn:xmpp:csi:0"/>
    <sm xmlns="urn:xmpp:sm:3"/>
  </stream:features>
''',
      ),
      bindExchange('polynomdivision@test.server'),
      StanzaExpectation(
        '<presence to="channel@muc.example.org/test" xmlns="jabber:client"><x xmlns="http://jabber.org/protocol/muc"><history maxstanzas="0"/></x></presence>',
        '<message from="channel@muc.example.org" type="groupchat" xmlns="jabber:client"><subject/></message>',
        ignoreId: true,
      ),
      StringExpectation(
        "<stream:stream xmlns='jabber:client' version='1.0' xmlns:stream='http://etherx.jabber.org/streams' to='test.server' from='polynomdivision@test.server' xml:lang='en'>",
        '''
<stream:stream
    xmlns="jabber:client"
    version="1.0"
    xmlns:stream="http://etherx.jabber.org/streams"
    from="test.server"
    xml:lang="en">
  <stream:features xmlns="http://etherx.jabber.org/streams">
    <mechanisms xmlns="urn:ietf:params:xml:ns:xmpp-sasl">
      <mechanism>PLAIN</mechanism>
    </mechanisms>
    <bind xmlns="urn:ietf:params:xml:ns:xmpp-bind">
      <required/>
    </bind>
  </stream:features>''',
      ),
      StringExpectation(
        "<auth xmlns='urn:ietf:params:xml:ns:xmpp-sasl' mechanism='PLAIN'>AHBvbHlub21kaXZpc2lvbgBhYWFh</auth>",
        '<success xmlns="urn:ietf:params:xml:ns:xmpp-sasl" />',
      ),
      StringExpectation(
        "<stream:stream xmlns='jabber:client' version='1.0' xmlns:stream='http://etherx.jabber.org/streams' to='test.server' from='polynomdivision@test.server' xml:lang='en'>",
        '''
<stream:stream
    xmlns="jabber:client"
    version="1.0"
    xmlns:stream="http://etherx.jabber.org/streams"
    from="test.server"
    xml:lang="en">
  <stream:features xmlns="http://etherx.jabber.org/streams">
    <bind xmlns="urn:ietf:params:xml:ns:xmpp-bind">
      <required/>
    </bind>
    <session xmlns="urn:ietf:params:xml:ns:xmpp-session">
      <optional/>
    </session>
    <csi xmlns="urn:xmpp:csi:0"/>
    <sm xmlns="urn:xmpp:sm:3"/>
  </stream:features>
''',
      ),
      bindExchange('polynomdivision@test.server'),
      StanzaExpectation(
        '<presence to="channel@muc.example.org/test" xmlns="jabber:client"><x xmlns="http://jabber.org/protocol/muc"><history maxstanzas="0"/></x></presence>',
        '<message from="channel@muc.example.org" type="groupchat" xmlns="jabber:client"><subject/></message>',
        ignoreId: true,
      ),
    ]);
    final conn =
        XmppConnection(
            TestingSleepReconnectionPolicy(0),
            AlwaysConnectedConnectivityManager(),
            ClientToServerNegotiator(),
            fakeSocket,
          )
          ..connectionSettings = ConnectionSettings(
            jid: JID.fromString('polynomdivision@test.server'),
            password: 'aaaa',
          )
          ..setResource('test-resource', triggerEvent: false);
    await conn.registerManagers([DiscoManager([]), MUCManager()]);

    await conn.registerFeatureNegotiators([
      SaslPlainNegotiator(),
      ResourceBindingNegotiator(),
    ]);

    await conn.connect(waitUntilLogin: true, shouldReconnect: true);

    // Join a groupchat
    final joinResult = await conn
        .getManagerById<MUCManager>(mucManager)!
        .joinRoom(
          JID.fromString('channel@muc.example.org'),
          'test',
          maxHistoryStanzas: 0,
        );
    expect(joinResult.isType<bool>(), true);
    expect(joinResult.get<bool>(), true);

    // Trigger a reconnection reason.
    Logger('Test').info('Injecting socket fault');
    fakeSocket.injectSocketFault();

    await pumpEventQueue();
    expect(fakeSocket.getState(), 10);
  });

  test('Test joining a MUC with other members', () async {
    final fakeSocket = StubTCPSocket([
      StringExpectation(
        "<stream:stream xmlns='jabber:client' version='1.0' xmlns:stream='http://etherx.jabber.org/streams' to='test.server' from='polynomdivision@test.server' xml:lang='en'>",
        '''
<stream:stream
    xmlns="jabber:client"
    version="1.0"
    xmlns:stream="http://etherx.jabber.org/streams"
    from="test.server"
    xml:lang="en">
  <stream:features xmlns="http://etherx.jabber.org/streams">
    <mechanisms xmlns="urn:ietf:params:xml:ns:xmpp-sasl">
      <mechanism>PLAIN</mechanism>
    </mechanisms>
    <bind xmlns="urn:ietf:params:xml:ns:xmpp-bind">
      <required/>
    </bind>
  </stream:features>''',
      ),
      StringExpectation(
        "<auth xmlns='urn:ietf:params:xml:ns:xmpp-sasl' mechanism='PLAIN'>AHBvbHlub21kaXZpc2lvbgBhYWFh</auth>",
        '<success xmlns="urn:ietf:params:xml:ns:xmpp-sasl" />',
      ),
      StringExpectation(
        "<stream:stream xmlns='jabber:client' version='1.0' xmlns:stream='http://etherx.jabber.org/streams' to='test.server' from='polynomdivision@test.server' xml:lang='en'>",
        '''
<stream:stream
    xmlns="jabber:client"
    version="1.0"
    xmlns:stream="http://etherx.jabber.org/streams"
    from="test.server"
    xml:lang="en">
  <stream:features xmlns="http://etherx.jabber.org/streams">
    <bind xmlns="urn:ietf:params:xml:ns:xmpp-bind">
      <required/>
    </bind>
    <session xmlns="urn:ietf:params:xml:ns:xmpp-session">
      <optional/>
    </session>
    <csi xmlns="urn:xmpp:csi:0"/>
    <sm xmlns="urn:xmpp:sm:3"/>
  </stream:features>
''',
      ),
      bindExchange('polynomdivision@test.server'),
      StanzaExpectation(
        '<presence to="channel@muc.example.org/test" xmlns="jabber:client"><x xmlns="http://jabber.org/protocol/muc"><history maxstanzas="0"/></x></presence>',
        '',
        ignoreId: true,
      ),
    ]);
    final conn =
        XmppConnection(
            TestingSleepReconnectionPolicy(0),
            AlwaysConnectedConnectivityManager(),
            ClientToServerNegotiator(),
            fakeSocket,
          )
          ..connectionSettings = ConnectionSettings(
            jid: JID.fromString('polynomdivision@test.server'),
            password: 'aaaa',
          )
          ..setResource('test-resource', triggerEvent: false);
    await conn.registerManagers([DiscoManager([]), MUCManager()]);

    await conn.registerFeatureNegotiators([
      SaslPlainNegotiator(),
      ResourceBindingNegotiator(),
    ]);

    await conn.connect(waitUntilLogin: true, shouldReconnect: false);

    // Join a groupchat
    final roomJid = JID.fromString('channel@muc.example.org');
    final joinResult = conn
        .getManagerById<MUCManager>(mucManager)!
        .joinRoom(roomJid, 'test', maxHistoryStanzas: 0);
    await pumpEventQueue();

    fakeSocket
      ..injectRawXml('''
        <presence
           from='channel@muc.example.org/firstwitch'
           id='3DCB0401-D7CF-4E31-BE05-EDF8D057BFBD'>
          <x xmlns='http://jabber.org/protocol/muc#user'>
            <item affiliation='owner' role='moderator'/>
          </x>
        </presence>
        ''')
      ..injectRawXml('''
        <presence
           from='channel@muc.example.org/secondwitch'
           id='C2CD9EE3-8421-431E-854A-A2AD0CE2E23D'>
          <x xmlns='http://jabber.org/protocol/muc#user'>
            <item affiliation='admin' role='moderator'/>
          </x>
        </presence>
        ''')
      ..injectRawXml('''
        <presence
           from='channel@muc.example.org/test'
           id='C2CD9EE3-8421-431E-854A-A2AD0CE2E23E'>
          <x xmlns='http://jabber.org/protocol/muc#user'>
            <item affiliation='member' role='none'/>
            <status code='110' />
          </x>
        </presence>
        ''')
      ..injectRawXml('''
        <message from="channel@muc.example.org" type="groupchat" xmlns="jabber:client">
          <subject/>
        </message>
        ''');

    await joinResult;
    expect(fakeSocket.getState(), 5);

    final room = (await conn
        .getManagerById<MUCManager>(mucManager)!
        .getRoomState(roomJid))!;
    expect(room.joined, true);
    expect(room.members.length, 3);
    expect(room.members['test']!.role, Role.none);
    expect(room.members['test']!.affiliation, Affiliation.member);
    expect(room.members['secondwitch']!.role, Role.moderator);
    expect(room.members['secondwitch']!.affiliation, Affiliation.admin);
    expect(room.members['firstwitch']!.role, Role.moderator);
    expect(room.members['firstwitch']!.affiliation, Affiliation.owner);
  });

  test('Testing a user joining a room', () async {
    final fakeSocket = StubTCPSocket([
      StringExpectation(
        "<stream:stream xmlns='jabber:client' version='1.0' xmlns:stream='http://etherx.jabber.org/streams' to='test.server' from='polynomdivision@test.server' xml:lang='en'>",
        '''
<stream:stream
    xmlns="jabber:client"
    version="1.0"
    xmlns:stream="http://etherx.jabber.org/streams"
    from="test.server"
    xml:lang="en">
  <stream:features xmlns="http://etherx.jabber.org/streams">
    <mechanisms xmlns="urn:ietf:params:xml:ns:xmpp-sasl">
      <mechanism>PLAIN</mechanism>
    </mechanisms>
    <bind xmlns="urn:ietf:params:xml:ns:xmpp-bind">
      <required/>
    </bind>
  </stream:features>''',
      ),
      StringExpectation(
        "<auth xmlns='urn:ietf:params:xml:ns:xmpp-sasl' mechanism='PLAIN'>AHBvbHlub21kaXZpc2lvbgBhYWFh</auth>",
        '<success xmlns="urn:ietf:params:xml:ns:xmpp-sasl" />',
      ),
      StringExpectation(
        "<stream:stream xmlns='jabber:client' version='1.0' xmlns:stream='http://etherx.jabber.org/streams' to='test.server' from='polynomdivision@test.server' xml:lang='en'>",
        '''
<stream:stream
    xmlns="jabber:client"
    version="1.0"
    xmlns:stream="http://etherx.jabber.org/streams"
    from="test.server"
    xml:lang="en">
  <stream:features xmlns="http://etherx.jabber.org/streams">
    <bind xmlns="urn:ietf:params:xml:ns:xmpp-bind">
      <required/>
    </bind>
    <session xmlns="urn:ietf:params:xml:ns:xmpp-session">
      <optional/>
    </session>
    <csi xmlns="urn:xmpp:csi:0"/>
    <sm xmlns="urn:xmpp:sm:3"/>
  </stream:features>
''',
      ),
      bindExchange('polynomdivision@test.server'),
      StanzaExpectation(
        '<presence to="channel@muc.example.org/test" xmlns="jabber:client"><x xmlns="http://jabber.org/protocol/muc"><history maxstanzas="0"/></x></presence>',
        '',
        ignoreId: true,
      ),
    ]);
    final conn =
        XmppConnection(
            TestingSleepReconnectionPolicy(0),
            AlwaysConnectedConnectivityManager(),
            ClientToServerNegotiator(),
            fakeSocket,
          )
          ..connectionSettings = ConnectionSettings(
            jid: JID.fromString('polynomdivision@test.server'),
            password: 'aaaa',
          )
          ..setResource('test-resource', triggerEvent: false);
    await conn.registerManagers([DiscoManager([]), MUCManager()]);

    await conn.registerFeatureNegotiators([
      SaslPlainNegotiator(),
      ResourceBindingNegotiator(),
    ]);

    await conn.connect(waitUntilLogin: true, shouldReconnect: false);

    // Join a groupchat
    final roomJid = JID.fromString('channel@muc.example.org');
    final joinResult = conn
        .getManagerById<MUCManager>(mucManager)!
        .joinRoom(roomJid, 'test', maxHistoryStanzas: 0);
    await pumpEventQueue();

    fakeSocket
      ..injectRawXml('''
        <presence
           from='channel@muc.example.org/firstwitch'
           id='3DCB0401-D7CF-4E31-BE05-EDF8D057BFBD'>
          <x xmlns='http://jabber.org/protocol/muc#user'>
            <item affiliation='owner' role='moderator'/>
          </x>
        </presence>
        ''')
      ..injectRawXml('''
        <presence
           from='channel@muc.example.org/secondwitch'
           id='C2CD9EE3-8421-431E-854A-A2AD0CE2E23D'>
          <x xmlns='http://jabber.org/protocol/muc#user'>
            <item affiliation='admin' role='moderator'/>
          </x>
        </presence>
        ''')
      ..injectRawXml('''
        <presence
           from='channel@muc.example.org/test'
           id='C2CD9EE3-8421-431E-854A-A2AD0CE2E23E'>
          <x xmlns='http://jabber.org/protocol/muc#user'>
            <item affiliation='member' role='none'/>
            <status code='110' />
          </x>
        </presence>
        ''')
      ..injectRawXml('''
        <message from="channel@muc.example.org" type="groupchat" xmlns="jabber:client">
          <subject/>
        </message>
        ''');

    await joinResult;
    final room = (await conn
        .getManagerById<MUCManager>(mucManager)!
        .getRoomState(roomJid))!;
    expect(room.joined, true);
    expect(room.members.length, 3);

    // Now a new user joins the room.
    MemberJoinedEvent? event;
    conn.asBroadcastStream().listen((e) {
      if (e is MemberJoinedEvent) {
        event = e;
      }
    });

    fakeSocket.injectRawXml('''
        <presence
           from='channel@muc.example.org/papatutuwawa'
           id='C2CD9EE3-8421-431E-854A-A2AD0CE2E23G'>
          <x xmlns='http://jabber.org/protocol/muc#user'>
            <item affiliation='admin' role='participant'/>
          </x>
        </presence>
        ''');

    await pumpEventQueue();
    expect(event != null, true);
    expect(event!.member.nick, 'papatutuwawa');
    expect(event!.member.affiliation, Affiliation.admin);
    expect(event!.member.role, Role.participant);

    final roomAfterJoin = (await conn
        .getManagerById<MUCManager>(mucManager)!
        .getRoomState(roomJid))!;
    expect(roomAfterJoin.members.length, 4);
  });

  test('Testing a user leaving a room', () async {
    final fakeSocket = StubTCPSocket([
      StringExpectation(
        "<stream:stream xmlns='jabber:client' version='1.0' xmlns:stream='http://etherx.jabber.org/streams' to='test.server' from='polynomdivision@test.server' xml:lang='en'>",
        '''
<stream:stream
    xmlns="jabber:client"
    version="1.0"
    xmlns:stream="http://etherx.jabber.org/streams"
    from="test.server"
    xml:lang="en">
  <stream:features xmlns="http://etherx.jabber.org/streams">
    <mechanisms xmlns="urn:ietf:params:xml:ns:xmpp-sasl">
      <mechanism>PLAIN</mechanism>
    </mechanisms>
    <bind xmlns="urn:ietf:params:xml:ns:xmpp-bind">
      <required/>
    </bind>
  </stream:features>''',
      ),
      StringExpectation(
        "<auth xmlns='urn:ietf:params:xml:ns:xmpp-sasl' mechanism='PLAIN'>AHBvbHlub21kaXZpc2lvbgBhYWFh</auth>",
        '<success xmlns="urn:ietf:params:xml:ns:xmpp-sasl" />',
      ),
      StringExpectation(
        "<stream:stream xmlns='jabber:client' version='1.0' xmlns:stream='http://etherx.jabber.org/streams' to='test.server' from='polynomdivision@test.server' xml:lang='en'>",
        '''
<stream:stream
    xmlns="jabber:client"
    version="1.0"
    xmlns:stream="http://etherx.jabber.org/streams"
    from="test.server"
    xml:lang="en">
  <stream:features xmlns="http://etherx.jabber.org/streams">
    <bind xmlns="urn:ietf:params:xml:ns:xmpp-bind">
      <required/>
    </bind>
    <session xmlns="urn:ietf:params:xml:ns:xmpp-session">
      <optional/>
    </session>
    <csi xmlns="urn:xmpp:csi:0"/>
    <sm xmlns="urn:xmpp:sm:3"/>
  </stream:features>
''',
      ),
      bindExchange('polynomdivision@test.server'),
      StanzaExpectation(
        '<presence to="channel@muc.example.org/test" xmlns="jabber:client"><x xmlns="http://jabber.org/protocol/muc"><history maxstanzas="0"/></x></presence>',
        '',
        ignoreId: true,
      ),
    ]);
    final conn =
        XmppConnection(
            TestingSleepReconnectionPolicy(0),
            AlwaysConnectedConnectivityManager(),
            ClientToServerNegotiator(),
            fakeSocket,
          )
          ..connectionSettings = ConnectionSettings(
            jid: JID.fromString('polynomdivision@test.server'),
            password: 'aaaa',
          )
          ..setResource('test-resource', triggerEvent: false);
    await conn.registerManagers([DiscoManager([]), MUCManager()]);

    await conn.registerFeatureNegotiators([
      SaslPlainNegotiator(),
      ResourceBindingNegotiator(),
    ]);

    await conn.connect(waitUntilLogin: true, shouldReconnect: false);

    // Join a groupchat
    final roomJid = JID.fromString('channel@muc.example.org');
    final joinResult = conn
        .getManagerById<MUCManager>(mucManager)!
        .joinRoom(roomJid, 'test', maxHistoryStanzas: 0);
    await pumpEventQueue();

    fakeSocket
      ..injectRawXml('''
        <presence
           from='channel@muc.example.org/firstwitch'
           id='3DCB0401-D7CF-4E31-BE05-EDF8D057BFBD'>
          <x xmlns='http://jabber.org/protocol/muc#user'>
            <item affiliation='owner' role='moderator'/>
          </x>
        </presence>
        ''')
      ..injectRawXml('''
        <presence
           from='channel@muc.example.org/secondwitch'
           id='C2CD9EE3-8421-431E-854A-A2AD0CE2E23D'>
          <x xmlns='http://jabber.org/protocol/muc#user'>
            <item affiliation='admin' role='moderator'/>
          </x>
        </presence>
        ''')
      ..injectRawXml('''
        <presence
           from='channel@muc.example.org/test'
           id='C2CD9EE3-8421-431E-854A-A2AD0CE2E23E'>
          <x xmlns='http://jabber.org/protocol/muc#user'>
            <item affiliation='member' role='none'/>
            <status code='110' />
          </x>
        </presence>
        ''')
      ..injectRawXml('''
        <message from="channel@muc.example.org" type="groupchat" xmlns="jabber:client">
          <subject/>
        </message>
        ''');

    await joinResult;
    final room = (await conn
        .getManagerById<MUCManager>(mucManager)!
        .getRoomState(roomJid))!;
    expect(room.joined, true);
    expect(room.members.length, 3);

    // Now a user leaves the room.
    MemberLeftEvent? event;
    conn.asBroadcastStream().listen((e) {
      if (e is MemberLeftEvent) {
        event = e;
      }
    });

    fakeSocket.injectRawXml('''
        <presence
           from='channel@muc.example.org/secondwitch'
           id='C2CD9EE3-8421-431E-854A-A2AD0CE2E23G'
           type='unavailable'>
          <x xmlns='http://jabber.org/protocol/muc#user'>
            <item affiliation='admin' role='none'/>
          </x>
        </presence>
        ''');

    await pumpEventQueue();
    expect(event != null, true);
    expect(event!.nick, 'secondwitch');

    final roomAfterLeave = (await conn
        .getManagerById<MUCManager>(mucManager)!
        .getRoomState(roomJid))!;
    expect(roomAfterLeave.members.length, 2);
  });

  test('Test a user changing their nick name', () async {
    final fakeSocket = StubTCPSocket([
      StringExpectation(
        "<stream:stream xmlns='jabber:client' version='1.0' xmlns:stream='http://etherx.jabber.org/streams' to='test.server' from='polynomdivision@test.server' xml:lang='en'>",
        '''
<stream:stream
    xmlns="jabber:client"
    version="1.0"
    xmlns:stream="http://etherx.jabber.org/streams"
    from="test.server"
    xml:lang="en">
  <stream:features xmlns="http://etherx.jabber.org/streams">
    <mechanisms xmlns="urn:ietf:params:xml:ns:xmpp-sasl">
      <mechanism>PLAIN</mechanism>
    </mechanisms>
    <bind xmlns="urn:ietf:params:xml:ns:xmpp-bind">
      <required/>
    </bind>
  </stream:features>''',
      ),
      StringExpectation(
        "<auth xmlns='urn:ietf:params:xml:ns:xmpp-sasl' mechanism='PLAIN'>AHBvbHlub21kaXZpc2lvbgBhYWFh</auth>",
        '<success xmlns="urn:ietf:params:xml:ns:xmpp-sasl" />',
      ),
      StringExpectation(
        "<stream:stream xmlns='jabber:client' version='1.0' xmlns:stream='http://etherx.jabber.org/streams' to='test.server' from='polynomdivision@test.server' xml:lang='en'>",
        '''
<stream:stream
    xmlns="jabber:client"
    version="1.0"
    xmlns:stream="http://etherx.jabber.org/streams"
    from="test.server"
    xml:lang="en">
  <stream:features xmlns="http://etherx.jabber.org/streams">
    <bind xmlns="urn:ietf:params:xml:ns:xmpp-bind">
      <required/>
    </bind>
    <session xmlns="urn:ietf:params:xml:ns:xmpp-session">
      <optional/>
    </session>
    <csi xmlns="urn:xmpp:csi:0"/>
    <sm xmlns="urn:xmpp:sm:3"/>
  </stream:features>
''',
      ),
      bindExchange('polynomdivision@test.server'),
      StanzaExpectation(
        '<presence to="channel@muc.example.org/test" xmlns="jabber:client"><x xmlns="http://jabber.org/protocol/muc"><history maxstanzas="0"/></x></presence>',
        '',
        ignoreId: true,
      ),
    ]);
    final conn =
        XmppConnection(
            TestingSleepReconnectionPolicy(0),
            AlwaysConnectedConnectivityManager(),
            ClientToServerNegotiator(),
            fakeSocket,
          )
          ..connectionSettings = ConnectionSettings(
            jid: JID.fromString('polynomdivision@test.server'),
            password: 'aaaa',
          )
          ..setResource('test-resource', triggerEvent: false);
    await conn.registerManagers([DiscoManager([]), MUCManager()]);

    await conn.registerFeatureNegotiators([
      SaslPlainNegotiator(),
      ResourceBindingNegotiator(),
    ]);

    await conn.connect(waitUntilLogin: true, shouldReconnect: false);

    // Join a groupchat
    final roomJid = JID.fromString('channel@muc.example.org');
    final joinResult = conn
        .getManagerById<MUCManager>(mucManager)!
        .joinRoom(roomJid, 'test', maxHistoryStanzas: 0);
    await pumpEventQueue();

    fakeSocket
      ..injectRawXml('''
        <presence
           from='channel@muc.example.org/firstwitch'
           id='3DCB0401-D7CF-4E31-BE05-EDF8D057BFBD'>
          <x xmlns='http://jabber.org/protocol/muc#user'>
            <item affiliation='owner' role='moderator'/>
          </x>
        </presence>
        ''')
      ..injectRawXml('''
        <presence
           from='channel@muc.example.org/secondwitch'
           id='C2CD9EE3-8421-431E-854A-A2AD0CE2E23D'>
          <x xmlns='http://jabber.org/protocol/muc#user'>
            <item affiliation='admin' role='moderator'/>
          </x>
        </presence>
        ''')
      ..injectRawXml('''
        <presence
           from='channel@muc.example.org/test'
           id='C2CD9EE3-8421-431E-854A-A2AD0CE2E23E'>
          <x xmlns='http://jabber.org/protocol/muc#user'>
            <item affiliation='member' role='none'/>
            <status code='110' />
          </x>
        </presence>
        ''')
      ..injectRawXml('''
        <message from="channel@muc.example.org" type="groupchat" xmlns="jabber:client">
          <subject/>
        </message>
        ''');

    await joinResult;
    final room = (await conn
        .getManagerById<MUCManager>(mucManager)!
        .getRoomState(roomJid))!;
    expect(room.joined, true);
    expect(room.members.length, 3);

    // Now a new user changes their nick.
    MemberChangedNickEvent? event;
    conn.asBroadcastStream().listen((e) {
      if (e is MemberChangedNickEvent) {
        event = e;
      }
    });

    fakeSocket.injectRawXml('''
        <presence
           from='channel@muc.example.org/firstwitch'
           id='3DCB0401-D7CF-4E31-BE05-EDF8D057BFBD'
           type='unavailable'>
          <x xmlns='http://jabber.org/protocol/muc#user'>
            <item affiliation='owner' role='moderator' nick='papatutuwawa'/>
            <status code='303'/>
          </x>
        </presence>
        ''');

    await pumpEventQueue();
    expect(event != null, true);
    expect(event!.oldNick, 'firstwitch');
    expect(event!.newNick, 'papatutuwawa');

    final roomAfterChange = (await conn
        .getManagerById<MUCManager>(mucManager)!
        .getRoomState(roomJid))!;
    expect(roomAfterChange.members.length, 3);
    expect(roomAfterChange.members['firstwitch'], null);
    expect(roomAfterChange.members['papatutuwawa'] != null, true);
  });
}
