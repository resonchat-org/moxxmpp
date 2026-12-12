import 'dart:async';

import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';
import 'package:moxxmpp/src/xeps/xep_0198/types.dart';
import '../helpers/logging.dart';
import '../helpers/xmpp.dart';

Future<void> runIncomingStanzaHandlers(
  StreamManagementManager man,
  Stanza stanza,
) async {
  for (final handler in man.getIncomingPreStanzaHandlers()) {
    if (handler.matches(stanza)) {
      await handler.callback(
        stanza,
        StanzaHandlerData(false, false, stanza, TypedMap()),
      );
    }
  }
}

Future<void> runOutgoingStanzaHandlers(
  StreamManagementManager man,
  Stanza stanza,
) async {
  for (final handler in man.getOutgoingPostStanzaHandlers()) {
    if (handler.matches(stanza)) {
      await handler.callback(
        stanza,
        StanzaHandlerData(false, false, stanza, TypedMap()),
      );
    }
  }
}

XmppManagerAttributes mkAttributes(void Function(StanzaDetails) callback) {
  return XmppManagerAttributes(
    sendStanza: (StanzaDetails details) async {
      callback(details);

      return Stanza.message();
    },
    sendNonza: (nonza) {},
    sendEvent: (event) {},
    getManagerById: getManagerNullStub,
    getConnectionSettings: () => ConnectionSettings(
      jid: JID.fromString('hallo@example.server'),
      password: 'password',
    ),
    getFullJID: () => JID.fromString('hallo@example.server/uwu'),
    getSocket: () => StubTCPSocket([]),
    getConnection: () => XmppConnection(
      TestingReconnectionPolicy(),
      AlwaysConnectedConnectivityManager(),
      ClientToServerNegotiator(),
      StubTCPSocket([]),
    ),
    getNegotiatorById: getNegotiatorNullStub,
  );
}

XMLNode mkAck(int h) => XMLNode.xmlns(
  tag: 'a',
  xmlns: 'urn:xmpp:sm:3',
  attributes: {'h': h.toString()},
);

void main() {
  initLogger();

  final stanza = Stanza(
    to: 'some.user@server.example',
    tag: 'message',
    xmlns: stanzaXmlns,
  );

  test('Test stream with SM enablement', () async {
    final attributes = mkAttributes((_) {});
    final manager = StreamManagementManager()..register(attributes);

    // [...]
    // <enable /> // <enabled />
    await manager.onXmppEvent(StreamManagementEnabledEvent(resource: 'hallo'));
    expect(manager.state.c2s, 0);
    expect(manager.state.s2c, 0);

    expect(manager.isStreamManagementEnabled(), true);

    // Send a stanza 5 times
    for (var i = 0; i < 5; i++) {
      await runOutgoingStanzaHandlers(manager, stanza);
    }
    expect(manager.state.c2s, 5);

    // Receive 3 stanzas
    for (var i = 0; i < 3; i++) {
      await runIncomingStanzaHandlers(manager, stanza);
    }
    expect(manager.state.s2c, 3);
  });

  group('resume response validation', () {
    late StreamManagementManager sm;
    late StreamManagementNegotiator negotiator;
    setUp(() async {
      final conn =
          XmppConnection(
              TestingReconnectionPolicy(),
              AlwaysConnectedConnectivityManager(),
              ClientToServerNegotiator(),
              StubTCPSocket([]),
            )
            ..connectionSettings = ConnectionSettings(
              jid: JID.fromString('a@example.org'),
              password: 'pw',
            );
      sm = StreamManagementManager();
      negotiator = StreamManagementNegotiator()..resource = 'phone';
      await conn.registerManagers([sm]);
      await conn.registerFeatureNegotiators([negotiator]);
      await sm.onXmppEvent(
        StreamManagementEnabledEvent(resource: 'phone', id: 'old'),
      );
      for (final id in ['first', 'second']) {
        await runOutgoingStanzaHandlers(sm, stanza.copyWith(id: id));
      }
      await sm.onXmppEvent(ConnectingEvent());
      addTearDown(sm.resetState);
    });

    for (final inline in [false, true]) {
      test('failed resume honours the last server ack (inline: $inline)', () async {
        final failed = XMLNode.fromString(
          "<failed xmlns='urn:xmpp:sm:3' h='1'/>",
        );
        if (inline) {
          await negotiator.onSasl2FeaturesReceived(
            XMLNode.fromString(
              "<authentication><inline><resume xmlns='urn:xmpp:sm:3'/></inline></authentication>",
            ),
          );
          await negotiator.onBind2FeaturesReceived([smXmlns]);
          await negotiator.onSasl2Success(
            XMLNode(
              tag: 'success',
              children: [
                failed,
                XMLNode.fromString(
                  "<bound xmlns='urn:xmpp:bind:0'><enabled xmlns='urn:xmpp:sm:3' id='new' resume='true'/></bound>",
                ),
              ],
            ),
          );
          expect(sm.state.streamResumptionId, 'new');
        } else {
          await negotiator.negotiate(XMLNode(tag: 'features'));
          await negotiator.negotiate(failed);
          expect(sm.state.streamResumptionId, isNull);
        }
        expect(sm.getUnackedStanzas().values.map((e) => e.stanza.id), [
          'second',
        ]);
        expect(negotiator.resumeFailed, isTrue);
      });
    }

    for (final attributes in [
      "previd='wrong' h='2'",
      "previd='old'",
      "previd='old' h='-1'",
    ]) {
      test('invalid resumed $attributes cannot consume the queue', () async {
        await negotiator.negotiate(XMLNode(tag: 'features'));
        final result = await negotiator.negotiate(
          XMLNode.fromString("<resumed xmlns='urn:xmpp:sm:3' $attributes/>"),
        );
        expect(result.isType<NegotiatorError>(), isTrue);
        expect(sm.streamResumed, isFalse);
        expect(sm.getUnackedStanzas(), hasLength(2));
        expect(sm.state.streamResumptionId, isNull);
      });
    }
  });

  group('Acking', () {
    test('Test completely clearing the queue', () async {
      final attributes = mkAttributes((_) {});
      final manager = StreamManagementManager()..register(attributes);

      await manager.onXmppEvent(
        StreamManagementEnabledEvent(resource: 'hallo'),
      );

      // Send a stanza 5 times
      for (var i = 0; i < 5; i++) {
        await runOutgoingStanzaHandlers(manager, stanza);
      }

      // <a h='5'/>
      await manager.runNonzaHandlers(mkAck(5));
      expect(manager.getUnackedStanzas().length, 0);
    });
    test('Send an ack with h > c2s', () async {
      final attributes = mkAttributes((_) {});
      final manager = StreamManagementManager()..register(attributes);

      await manager.onXmppEvent(
        StreamManagementEnabledEvent(resource: 'hallo'),
      );

      // Send a stanza 5 times
      for (var i = 0; i < 5; i++) {
        await runOutgoingStanzaHandlers(manager, stanza);
      }

      // <a h='3'/>
      await manager.runNonzaHandlers(mkAck(6));
      expect(manager.getUnackedStanzas().length, 0);
      expect(manager.state.c2s, 6);
    });
    test('Send an ack with h < c2s', () async {
      final attributes = mkAttributes((_) {});
      final manager = StreamManagementManager()..register(attributes);

      await manager.onXmppEvent(
        StreamManagementEnabledEvent(resource: 'hallo'),
      );

      // Send a stanza 5 times
      for (var i = 0; i < 5; i++) {
        await runOutgoingStanzaHandlers(manager, stanza);
      }

      // <a h='3'/>
      await manager.runNonzaHandlers(mkAck(3));
      expect(manager.getUnackedStanzas().length, 2);
      expect(manager.state.c2s, 5);
    });
  });

  group('stream boundaries', () {
    late StreamManagementManager sm;
    late List<StanzaDetails> resent;

    setUp(() async {
      resent = [];
      sm = StreamManagementManager()..register(mkAttributes(resent.add));
      await sm.onXmppEvent(StreamManagementEnabledEvent(resource: 'one'));
      addTearDown(sm.resetState);
    });

    test(
      'concurrent writes retain each stanza under its own sequence',
      () async {
        await Future.wait([
          for (var i = 1; i <= 4; i++)
            runOutgoingStanzaHandlers(sm, stanza.copyWith(id: 'm$i')),
        ]);
        expect(sm.getUnackedStanzas().values.map((e) => e.stanza.id), [
          'm1',
          'm2',
          'm3',
          'm4',
        ]);
      },
    );

    test('a later IQ does not keep a message ack timer running', () async {
      await runOutgoingStanzaHandlers(sm, stanza.copyWith(id: 'm1'));
      await runOutgoingStanzaHandlers(sm, Stanza.iq(type: 'get', id: 'iq'));
      await sm.runNonzaHandlers(mkAck(1));
      expect(sm.getUnackedStanzas().keys, [2]);
      expect(await sm.getPendingAcks(), 0);
    });

    test('both counters and partial acks cross the uint32 boundary', () async {
      const max = 0xffffffff;
      await sm.setState(const StreamManagementState(max - 1, max));
      await runIncomingStanzaHandlers(sm, stanza);
      await runOutgoingStanzaHandlers(sm, stanza.copyWith(id: 'before'));
      await runOutgoingStanzaHandlers(sm, stanza.copyWith(id: 'after'));
      expect(sm.state.s2c, 0);
      expect(sm.state.c2s, 0);
      await sm.runNonzaHandlers(mkAck(max));
      expect(sm.state.c2s, 0);
      expect(sm.getUnackedStanzas().keys, [0]);
      expect(await sm.getPendingAcks(), 1);
      await sm.runNonzaHandlers(mkAck(0));
      expect(sm.getUnackedStanzas(), isEmpty);
      expect(await sm.getPendingAcks(), 0);
    });

    test('reset discards outstanding stanzas and disables counting', () async {
      await runOutgoingStanzaHandlers(sm, stanza.copyWith(id: 'old'));
      await sm.resetState();
      await runIncomingStanzaHandlers(sm, stanza);
      expect(sm.isStreamManagementEnabled(), isFalse);
      expect(sm.getUnackedStanzas(), isEmpty);
      expect(sm.state.s2c, 0);
    });

    test('a fresh stream must renumber unacknowledged stanzas', () async {
      await sm.setState(const StreamManagementState(9, 0));
      await runOutgoingStanzaHandlers(
        sm,
        Stanza.iq(type: 'set', id: 'old-action'),
      );
      await runOutgoingStanzaHandlers(sm, stanza.copyWith(id: 'retry'));
      await sm.onXmppEvent(ConnectingEvent());
      await sm.onXmppEvent(StreamManagementEnabledEvent(resource: 'two'));
      await sm.onXmppEvent(
        ConnectionStateChangedEvent(
          XmppConnectionState.connected,
          XmppConnectionState.connecting,
        ),
      );
      final retry = resent.single;
      expect(retry.stanza.id, 'retry');
      expect(
        retry.postSendExtensions?.get<StreamManagementData>()?.queueId,
        isNull,
      );
      expect(sm.getUnackedStanzas(), isEmpty);
    });

    test('malformed ack does not discard a queued message', () async {
      await runOutgoingStanzaHandlers(sm, stanza);
      for (final value in ['invalid', '-1', '4294967296']) {
        await sm.runNonzaHandlers(
          XMLNode.xmlns(tag: 'a', xmlns: smXmlns, attributes: {'h': value}),
        );
        expect(sm.getUnackedStanzas().keys, [1]);
      }
    });
  });

  group('Counting acks', () {
    test('Sending all pending acks at once', () async {
      final attributes = mkAttributes((_) {});
      final manager = StreamManagementManager()..register(attributes);
      await manager.onXmppEvent(
        StreamManagementEnabledEvent(resource: 'hallo'),
      );

      // <r/> is requested only for a message that already has an id.
      final message = stanza.copyWith(id: 'm1');
      for (var i = 0; i < 5; i++) {
        await runOutgoingStanzaHandlers(manager, message);
      }
      expect(await manager.getPendingAcks(), 5);

      // Ack all of them at once
      await manager.runNonzaHandlers(mkAck(5));
      expect(await manager.getPendingAcks(), 0);
    });
    test('Sending partial pending acks at once', () async {
      final attributes = mkAttributes((_) {});
      final manager = StreamManagementManager()..register(attributes);
      await manager.onXmppEvent(
        StreamManagementEnabledEvent(resource: 'hallo'),
      );

      final message = stanza.copyWith(id: 'm1');
      for (var i = 0; i < 5; i++) {
        await runOutgoingStanzaHandlers(manager, message);
      }
      expect(await manager.getPendingAcks(), 5);

      // Ack only 3 of them at once
      await manager.runNonzaHandlers(mkAck(3));
      expect(await manager.getPendingAcks(), 2);

      // Drain the remainder so the ack timer does not outlive the test.
      await manager.runNonzaHandlers(mkAck(5));
    });

    test('Test counting incoming stanzas for which handlers end early', () async {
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
        StringExpectation(
          "<enable xmlns='urn:xmpp:sm:3' resume='true' />",
          '<enabled xmlns="urn:xmpp:sm:3" id="some-long-sm-id" resume="true" />',
        ),
      ]);

      final conn =
          XmppConnection(
              TestingReconnectionPolicy(),
              AlwaysConnectedConnectivityManager(),
              ClientToServerNegotiator(),
              fakeSocket,
            )
            ..connectionSettings = ConnectionSettings(
              jid: JID.fromString('polynomdivision@test.server'),
              password: 'aaaa',
            );
      final sm = StreamManagementManager();
      await conn.registerManagers([sm, CarbonsManager()..forceEnable()]);
      await conn.registerFeatureNegotiators([
        SaslPlainNegotiator(),
        ResourceBindingNegotiator(),
        StreamManagementNegotiator(),
      ]);

      await conn.connect(waitUntilLogin: true);
      expect(fakeSocket.getState(), 5);
      expect(await conn.getConnectionState(), XmppConnectionState.connected);
      expect(
        conn
            .getManagerById<StreamManagementManager>(smManager)!
            .isStreamManagementEnabled(),
        true,
      );

      // Send an invalid carbon
      fakeSocket.injectRawXml('''
<message xmlns='jabber:client'
         from='romeo@montague.example'
         to='romeo@montague.example/home'
         type='chat'>
  <received xmlns='urn:xmpp:carbons:2'>
    <forwarded xmlns='urn:xmpp:forward:0'>
      <message xmlns='jabber:client'
               from='juliet@capulet.example/balcony'
               to='romeo@montague.example/garden'
               type='chat'>
        <body>What man art thou that, thus bescreen'd in night, so stumblest on my counsel?</body>
        <thread>0e3141cd80894871a68e6fe6b1ec56fa</thread>
      </message>
    </forwarded>
  </received>
</message>
      ''');

      await pumpEventQueue();
      expect(sm.state.s2c, 1);
    });

    test('Test counting incoming stanzas that are awaited', () async {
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
        StringExpectation(
          "<enable xmlns='urn:xmpp:sm:3' resume='true' />",
          '<enabled xmlns="urn:xmpp:sm:3" id="some-long-sm-id" resume="true" />',
        ),
        StanzaExpectation(
          "<presence xmlns='jabber:client'><show>chat</show></presence>",
          '<iq type="result" />',
        ),
        StanzaExpectation(
          "<iq to='user@example.com' type='get' id='a' xmlns='jabber:client' />",
          "<iq from='user@example.com' type='result' id='a' />",
          ignoreId: true,
          adjustId: true,
        ),
      ]);

      final conn =
          XmppConnection(
              TestingReconnectionPolicy(),
              AlwaysConnectedConnectivityManager(),
              ClientToServerNegotiator(),
              fakeSocket,
            )
            ..connectionSettings = ConnectionSettings(
              jid: JID.fromString('polynomdivision@test.server'),
              password: 'aaaa',
            );
      await conn.registerManagers([
        PresenceManager(),
        RosterManager(TestingRosterStateManager('', [])),
        DiscoManager([]),
        StreamManagementManager(),
      ]);
      await conn.registerFeatureNegotiators([
        SaslPlainNegotiator(),
        ResourceBindingNegotiator(),
        StreamManagementNegotiator(),
      ]);

      await conn.connect(waitUntilLogin: true);
      await conn.sendStanza(
        StanzaDetails(Stanza.iq(to: 'user@example.com', type: 'get')),
      );
      expect(fakeSocket.getState(), 7);
      expect(conn.getStreamManagementManager()!.state.s2c, 2);
      expect(await conn.getConnectionState(), XmppConnectionState.connected);
      expect(
        conn
            .getManagerById<StreamManagementManager>(smManager)!
            .isStreamManagementEnabled(),
        true,
      );
    });

    test('Test a failed stream resumption', () async {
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
        StringExpectation(
          "<resume xmlns='urn:xmpp:sm:3' previd='id-1' h='10' />",
          "<failed xmlns='urn:xmpp:sm:3' h='another-sequence-number'><item-not-found xmlns='urn:ietf:params:xml:ns:xmpp-stanzas'/></failed>",
        ),
        bindExchange('polynomdivision@test.server'),
        StringExpectation(
          "<enable xmlns='urn:xmpp:sm:3' resume='true' />",
          '<enabled xmlns="urn:xmpp:sm:3" id="id-2" resume="true" />',
        ),
      ]);

      final conn =
          XmppConnection(
              TestingReconnectionPolicy(),
              AlwaysConnectedConnectivityManager(),
              ClientToServerNegotiator(),
              fakeSocket,
            )
            ..connectionSettings = ConnectionSettings(
              jid: JID.fromString('polynomdivision@test.server'),
              password: 'aaaa',
            );
      await conn.registerManagers([StreamManagementManager()]);
      await conn.registerFeatureNegotiators([
        SaslPlainNegotiator(),
        ResourceBindingNegotiator(),
        StreamManagementNegotiator()..resource = 'test-resource',
      ]);
      await conn
          .getManagerById<StreamManagementManager>(smManager)!
          .setState(
            const StreamManagementState(10, 10, streamResumptionId: 'id-1'),
          );

      await conn.connect(waitUntilLogin: true);

      expect(fakeSocket.getState(), 6);
      expect(await conn.getConnectionState(), XmppConnectionState.connected);
      expect(
        conn
            .getManagerById<StreamManagementManager>(smManager)!
            .isStreamManagementEnabled(),
        true,
      );
      expect(conn.resource, 'MU29eEZn');
      expect(
        conn
            .getNegotiatorById<StreamManagementNegotiator>(
              streamManagementNegotiator,
            )!
            .resource,
        'MU29eEZn',
      );
    });

    test('Test a successful stream resumption', () async {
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
        StringExpectation(
          "<resume xmlns='urn:xmpp:sm:3' previd='id-1' h='10' />",
          "<resumed xmlns='urn:xmpp:sm:3' previd='id-1' h='12' />",
        ),
      ]);

      final conn =
          XmppConnection(
              TestingReconnectionPolicy(),
              AlwaysConnectedConnectivityManager(),
              ClientToServerNegotiator(),
              fakeSocket,
            )
            ..connectionSettings = ConnectionSettings(
              jid: JID.fromString('polynomdivision@test.server'),
              password: 'aaaa',
            );
      await conn.registerManagers([
        PresenceManager(),
        RosterManager(TestingRosterStateManager('', [])),
        DiscoManager([]),
        StreamManagementManager(),
      ]);
      await conn.getStreamManagementManager()!.setState(
        const StreamManagementState(
          10,
          10,
          resource: 'abc123',
          streamResumptionId: 'id-1',
        ),
      );
      await conn.registerFeatureNegotiators([
        SaslPlainNegotiator(),
        ResourceBindingNegotiator(),
        StreamManagementNegotiator(),
      ]);
      await conn.connect(waitUntilLogin: true);
      expect(conn.resource, 'abc123');
      expect(fakeSocket.getState(), 4);
      expect(await conn.getConnectionState(), XmppConnectionState.connected);
      final sm = conn.getManagerById<StreamManagementManager>(smManager)!;
      expect(sm.isStreamManagementEnabled(), true);
      expect(sm.streamResumed, true);
    });
  });

  test('Test timing out an ack request', () async {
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
      StringExpectation(
        "<resume xmlns='urn:xmpp:sm:3' previd='id-1' h='10' />",
        "<resumed xmlns='urn:xmpp:sm:3' previd='id-1' h='12' />",
      ),
      StanzaExpectation(
        "<message to='localhost' xmlns='jabber:client' />",
        '',
        ignoreId: true,
      ),
      StanzaExpectation("<r xmlns='urn:xmpp:sm:3' />", ''),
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
      StringExpectation(
        "<resume xmlns='urn:xmpp:sm:3' previd='id-1' h='10' />",
        "<resumed xmlns='urn:xmpp:sm:3' previd='id-1' h='12' />",
      ),
      StanzaExpectation(
        "<message to='localhost' xmlns='jabber:client' />",
        '',
        ignoreId: true,
      ),
      StanzaExpectation("<r xmlns='urn:xmpp:sm:3' />", ''),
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
          );
    await conn.registerManagers([
      StreamManagementManager(ackTimeout: const Duration(minutes: 9999)),
    ]);
    await conn.registerFeatureNegotiators([
      SaslPlainNegotiator(),
      StreamManagementNegotiator()..resource = 'abc123',
    ]);
    await conn
        .getManagerById<StreamManagementManager>(smManager)!
        .setState(
          const StreamManagementState(10, 10, streamResumptionId: 'id-1'),
        );

    await conn.connect(waitUntilLogin: true);
    expect(fakeSocket.getState(), 4);
    expect(await conn.getConnectionState(), XmppConnectionState.connected);

    // A message with an id is what requests <r/>. An IQ does not.
    unawaited(
      conn.sendStanza(
        StanzaDetails(Stanza.message(to: 'localhost', id: 'msg-1')),
      ),
    );

    await pumpEventQueue();
    expect(fakeSocket.getState(), 6);

    // Trigger a fake timeout
    await conn
        .getManagerById<StreamManagementManager>(smManager)!
        .handleAckTimeout();

    // Wait for reconnect
    await pumpEventQueue();
    expect(fakeSocket.getState(), 12);
  });

  test('Test SASL2 inline stream resumption', () async {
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
    <authentication xmlns='urn:xmpp:sasl:2'>
      <mechanism>PLAIN</mechanism>
      <inline>
        <resume xmlns="urn:xmpp:sm:3" />
      </inline>
    </authentication>
    <bind xmlns="urn:ietf:params:xml:ns:xmpp-bind">
      <required/>
    </bind>
  </stream:features>''',
      ),
      StanzaExpectation(
        "<authenticate xmlns='urn:xmpp:sasl:2' mechanism='PLAIN'><user-agent id='d4565fa7-4d72-4749-b3d3-740edbf87770'><software>moxxmpp</software><device>PapaTutuWawa's awesome device</device></user-agent><initial-response>AHBvbHlub21kaXZpc2lvbgBhYWFh</initial-response><resume xmlns='urn:xmpp:sm:3' previd='test-prev-id' h='2' /></authenticate>",
        '''
<success xmlns='urn:xmpp:sasl:2'>
  <authorization-identifier>polynomdivision@test.server</authorization-identifier>
  <resumed xmlns='urn:xmpp:sm:3' h='25' previd='test-prev-id' />
</success>
        ''',
      ),
    ]);
    final sm = StreamManagementManager();
    await sm.setState(
      sm.state.copyWith(c2s: 25, s2c: 2, streamResumptionId: 'test-prev-id'),
    );

    final conn =
        XmppConnection(
            TestingReconnectionPolicy(),
            AlwaysConnectedConnectivityManager(),
            ClientToServerNegotiator(),
            fakeSocket,
          )
          ..connectionSettings = ConnectionSettings(
            jid: JID.fromString('polynomdivision@test.server'),
            password: 'aaaa',
          )
          ..setResource('test-resource', triggerEvent: false);
    await conn.registerManagers([
      RosterManager(TestingRosterStateManager('', [])),
      DiscoManager([]),
      sm,
    ]);
    await conn.registerFeatureNegotiators([
      SaslPlainNegotiator(),
      ResourceBindingNegotiator(),
      StreamManagementNegotiator()..resource = 'test-resource',
      Sasl2Negotiator()
        ..userAgent = const UserAgent(
          id: 'd4565fa7-4d72-4749-b3d3-740edbf87770',
          software: 'moxxmpp',
          device: "PapaTutuWawa's awesome device",
        ),
    ]);

    final result = await conn.connect(
      waitUntilLogin: true,
      shouldReconnect: false,
      enableReconnectOnSuccess: false,
    );
    expect(result.isType<NegotiatorError>(), false);

    expect(sm.state.c2s, 25);
    expect(sm.state.s2c, 2);
    expect(conn.resource, 'test-resource');
  });

  test('Test SASL2 inline stream resumption with Bind2', () async {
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
    <authentication xmlns='urn:xmpp:sasl:2'>
      <mechanism>PLAIN</mechanism>
      <inline>
        <resume xmlns="urn:xmpp:sm:3" />
        <bind xmlns="urn:xmpp:bind:0">
          <inline>
            <feature var="urn:xmpp:sm:3" />
          </inline>
        </bind>
      </inline>
    </authentication>
    <bind xmlns="urn:ietf:params:xml:ns:xmpp-bind">
      <required/>
    </bind>
  </stream:features>''',
      ),
      StanzaExpectation(
        "<authenticate xmlns='urn:xmpp:sasl:2' mechanism='PLAIN'><user-agent id='d4565fa7-4d72-4749-b3d3-740edbf87770'><software>moxxmpp</software><device>PapaTutuWawa's awesome device</device></user-agent><initial-response>AHBvbHlub21kaXZpc2lvbgBhYWFh</initial-response><bind xmlns='urn:xmpp:bind:0'><enable xmlns='urn:xmpp:sm:3' resume='true' /></bind><resume xmlns='urn:xmpp:sm:3' previd='test-prev-id' h='2' /></authenticate>",
        '''
<success xmlns='urn:xmpp:sasl:2'>
  <authorization-identifier>polynomdivision@test.server</authorization-identifier>
  <resumed xmlns='urn:xmpp:sm:3' h='25' previd='test-prev-id' />
</success>
        ''',
      ),
    ]);
    final sm = StreamManagementManager();
    await sm.setState(
      sm.state.copyWith(c2s: 25, s2c: 2, streamResumptionId: 'test-prev-id'),
    );

    final conn =
        XmppConnection(
            TestingReconnectionPolicy(),
            AlwaysConnectedConnectivityManager(),
            ClientToServerNegotiator(),
            fakeSocket,
          )
          ..connectionSettings = ConnectionSettings(
            jid: JID.fromString('polynomdivision@test.server'),
            password: 'aaaa',
          )
          ..setResource('test-resource', triggerEvent: false);
    await conn.registerManagers([
      RosterManager(TestingRosterStateManager('', [])),
      DiscoManager([]),
      sm,
    ]);
    await conn.registerFeatureNegotiators([
      SaslPlainNegotiator(),
      ResourceBindingNegotiator(),
      StreamManagementNegotiator()..resource = 'test-resource',
      Bind2Negotiator(),
      Sasl2Negotiator()
        ..userAgent = const UserAgent(
          id: 'd4565fa7-4d72-4749-b3d3-740edbf87770',
          software: 'moxxmpp',
          device: "PapaTutuWawa's awesome device",
        ),
    ]);

    final result = await conn.connect(
      waitUntilLogin: true,
      shouldReconnect: false,
      enableReconnectOnSuccess: false,
    );
    expect(result.isType<NegotiatorError>(), false);

    expect(sm.state.c2s, 25);
    expect(sm.state.s2c, 2);
    expect(conn.resource, 'test-resource');
  });

  test('Test failed SASL2 inline stream resumption with Bind2', () async {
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
    <authentication xmlns='urn:xmpp:sasl:2'>
      <mechanism>PLAIN</mechanism>
      <inline>
        <resume xmlns="urn:xmpp:sm:3" />
        <bind xmlns="urn:xmpp:bind:0">
          <inline>
            <feature var="urn:xmpp:sm:3" />
          </inline>
        </bind>
      </inline>
    </authentication>
    <bind xmlns="urn:ietf:params:xml:ns:xmpp-bind">
      <required/>
    </bind>
  </stream:features>''',
      ),
      StanzaExpectation(
        "<authenticate xmlns='urn:xmpp:sasl:2' mechanism='PLAIN'><user-agent id='d4565fa7-4d72-4749-b3d3-740edbf87770'><software>moxxmpp</software><device>PapaTutuWawa's awesome device</device></user-agent><initial-response>AHBvbHlub21kaXZpc2lvbgBhYWFh</initial-response><bind xmlns='urn:xmpp:bind:0'><enable xmlns='urn:xmpp:sm:3' resume='true' /></bind><resume xmlns='urn:xmpp:sm:3' previd='test-prev-id' h='2' /></authenticate>",
        '''
<success xmlns='urn:xmpp:sasl:2'>
  <authorization-identifier>polynomdivision@test.server/test-resource</authorization-identifier>
  <failed xmlns='urn:xmpp:sm:3' />
  <bound xmlns='urn:xmpp:bind:0'>
    <failed xmlns='urn:xmpp:sm:3' />
  </bound>
</success>
        ''',
      ),
    ]);
    final sm = StreamManagementManager();
    await sm.setState(
      sm.state.copyWith(c2s: 25, s2c: 2, streamResumptionId: 'test-prev-id'),
    );

    final conn =
        XmppConnection(
            TestingReconnectionPolicy(),
            AlwaysConnectedConnectivityManager(),
            ClientToServerNegotiator(),
            fakeSocket,
          )
          ..connectionSettings = ConnectionSettings(
            jid: JID.fromString('polynomdivision@test.server'),
            password: 'aaaa',
          )
          ..setResource('test-resource', triggerEvent: false);
    await conn.registerManagers([
      RosterManager(TestingRosterStateManager('', [])),
      DiscoManager([]),
      sm,
    ]);

    final smn = StreamManagementNegotiator();
    await conn.registerFeatureNegotiators([
      SaslPlainNegotiator(),
      ResourceBindingNegotiator(),
      smn,
      Bind2Negotiator(),
      Sasl2Negotiator()
        ..userAgent = const UserAgent(
          id: 'd4565fa7-4d72-4749-b3d3-740edbf87770',
          software: 'moxxmpp',
          device: "PapaTutuWawa's awesome device",
        ),
    ]);

    final result = await conn.connect(
      waitUntilLogin: true,
      shouldReconnect: false,
      enableReconnectOnSuccess: false,
    );
    expect(result.isType<NegotiatorError>(), false);

    expect(smn.isResumed, false);
    expect(smn.resumeFailed, true);
    expect(smn.streamEnablementFailed, true);
    expect(conn.resource, 'test-resource');
  });

  test('Test resending state changes', () async {
    final manager = StreamManagementManager();
    final attributes = mkAttributes((details) async {
      for (final handler in manager.getOutgoingPostStanzaHandlers()) {
        await handler.callback(
          details.stanza,
          StanzaHandlerData(
            false,
            false,
            stanza,
            details.postSendExtensions ?? TypedMap(),
          ),
        );
      }
    });
    manager.register(attributes);

    await manager.onXmppEvent(StreamManagementEnabledEvent(resource: 'hallo'));

    // Send a stanza 5 times
    for (var i = 0; i < 5; i++) {
      await runOutgoingStanzaHandlers(manager, stanza);
    }

    // <a h='3'/>
    await manager.runNonzaHandlers(mkAck(3));
    expect(manager.getUnackedStanzas(), hasLength(2));
    final oldC2s = manager.state.c2s;
    final oldQueue = Map<int, SMQueueEntry>.from(manager.getUnackedStanzas());

    // Disconnect and reconnect
    await manager.onXmppEvent(ConnectingEvent());
    await manager.onXmppEvent(StreamResumedEvent(h: 3));

    expect(manager.state.c2s, oldC2s);
    expect(manager.getUnackedStanzas(), oldQueue);

    // Now they get acked
    await manager.runNonzaHandlers(mkAck(5));
    expect(manager.getUnackedStanzas().length, 0);
    expect(manager.state.c2s, 5);
  });
}
