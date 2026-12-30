import 'dart:async';

import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';
import 'package:moxxmpp/src/xeps/xep_0030/cache.dart';
import '../helpers/logging.dart';
import '../helpers/manager.dart';
import '../helpers/xmpp.dart';

void main() {
  initLogger();

  test('concurrent sweeps query and publish each service once', () async {
    final disco = DiscoManager([]);
    var requests = 0;
    final holder = TestingManagerHolder(
      sendStanza: (details) async {
        requests++;
        final items =
            details.stanza.firstTag('query')!.attributes['xmlns'] ==
            discoItemsXmlns;
        return XMLNode.fromString(
          items
              ? "<iq type='result'><query xmlns='$discoItemsXmlns'><item jid='upload.example.org'/><item jid='upload.example.org'/></query></iq>"
              : "<iq type='result'><query xmlns='$discoInfoXmlns'/></iq>",
        );
      },
    );
    await holder.register([disco]);
    final results = await Future.wait([
      disco.performDiscoSweep(),
      disco.performDiscoSweep(),
    ]);
    for (final result in results) {
      expect(result.get<List<DiscoInfo>>(), hasLength(2));
    }
    await disco.ensureDiscoSweep();
    expect(requests, 3);
    expect(holder.sentEvents.whereType<ServerItemDiscoEvent>(), hasLength(2));
  });

  for (final items in [true, false]) {
    test(
      'failed discovery releases concurrent waiters and allows retry, items=$items',
      () async {
        final disco = DiscoManager([]);
        final first = Completer<XMLNode?>();
        var requests = 0;
        final holder = TestingManagerHolder(
          sendStanza: (details) async {
            if (++requests == 1) return first.future;
            return XMLNode.fromString(
              "<iq type='result'><query xmlns='${items ? discoItemsXmlns : discoInfoXmlns}'/></iq>",
            );
          },
        );
        await holder.register([disco]);
        final jid = JID.fromString('example.org');
        Future<bool> query() async => items
            ? (await disco.discoItemsQuery(jid)).isType<List<DiscoItem>>()
            : (await disco.discoInfoQuery(jid)).isType<DiscoInfo>();
        final group = Future.wait([query(), query()]);
        await pumpEventQueue();
        expect(requests, 1);
        if (items) {
          first.complete(null);
        } else {
          first.completeError(StateError('disconnected'));
        }
        expect(await group, [false, false]);
        expect(await query(), isTrue);
        expect(requests, 2);
      },
    );
  }

  test('an uncached room query cannot escape its stream', () async {
    final disco = DiscoManager([]);
    final reply = Completer<XMLNode?>();
    final holder = TestingManagerHolder(sendStanza: (_) => reply.future);
    await holder.register([disco]);
    final result = disco.discoInfoQuery(
      JID.fromString('room@example.org'),
      shouldCache: false,
    );
    await disco.onXmppEvent(StreamNegotiationsDoneEvent(false));
    reply.complete(
      XMLNode.fromString(
        "<iq type='result'><query xmlns='$discoInfoXmlns'/></iq>",
      ),
    );
    expect((await result).isType<DiscoError>(), isTrue);
  });

  test('late service discovery cannot fill the next stream cache', () async {
    final disco = DiscoManager([]);
    final first = Completer<XMLNode?>();
    var calls = 0;
    final holder = TestingManagerHolder(
      sendStanza: (_) async {
        if (++calls == 1) return first.future;
        return XMLNode.fromString(
          "<iq type='result'><query xmlns='$discoInfoXmlns'/></iq>",
        );
      },
    );
    await holder.register([disco]);
    final pending = disco.performDiscoSweep();
    await pumpEventQueue();
    await disco.onXmppEvent(StreamNegotiationsDoneEvent(false));
    first.complete(
      XMLNode.fromString(
        "<iq type='result'><query xmlns='$discoInfoXmlns'/></iq>",
      ),
    );
    expect((await pending).isType<DiscoError>(), isTrue);
    expect(disco.serverItems, isEmpty);
    await disco.discoInfoQuery(JID.fromString('example.org'));
    expect(calls, 2);
  });

  test('Test having multiple disco requests for the same JID', () async {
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
      StanzaExpectation(
        "<presence xmlns='jabber:client'><show>chat</show><c xmlns='http://jabber.org/protocol/caps' hash='sha-1' node='http://moxxmpp.example' ver='3QvQ2RAy45XBDhArjxy/vEWMl+E=' /></presence>",
        '',
      ),
      StanzaExpectation(
        "<iq type='get' id='ec325efc-9924-4c48-93f8-ed34a2b0e5fc' to='romeo@montague.lit/orchard' xmlns='jabber:client'><query xmlns='http://jabber.org/protocol/disco#info' /></iq>",
        '',
        ignoreId: true,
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
      RosterManager(TestingRosterStateManager(null, [])),
      DiscoManager([]),
      EntityCapabilitiesManager('http://moxxmpp.example'),
    ]);
    await conn.registerFeatureNegotiators([
      SaslPlainNegotiator(),
      SaslScramNegotiator(10, '', '', ScramHashType.sha512),
      ResourceBindingNegotiator(),
    ]);

    final disco = conn.getManagerById<DiscoManager>(discoManager)!;

    await conn.connect(waitUntilLogin: true);

    final jid = JID.fromString('romeo@montague.lit/orchard');
    final result1 = disco.discoInfoQuery(jid);
    final result2 = disco.discoInfoQuery(jid);

    await pumpEventQueue();
    expect(
      disco.infoTracker.getRunningTasks(DiscoCacheKey(jid, null)).length,
      1,
    );
    fakeSocket.injectRawXml(
      "<iq type='result' id='${fakeSocket.lastId!}' from='romeo@montague.lit/orchard' to='polynomdivision@test.server/MU29eEZn' xmlns='jabber:client'><query xmlns='http://jabber.org/protocol/disco#info' /></iq>",
    );

    await pumpEventQueue();

    expect(fakeSocket.getState(), 6);
    expect(await result1, await result2);
    expect(disco.infoTracker.hasTasksRunning(), false);
  });

  group('Interactions with Entity Capabilities', () {
    test('Do not query when the capability hash is cached', () async {
      final tm = TestingManagerHolder();
      final ecm = EntityCapabilitiesManager('');
      final dm = DiscoManager([]);

      await tm.register([dm, ecm]);

      // Inject a capability hash into the cache
      final aliceJid = JID.fromString('alice@example.org/abc123');
      ecm.injectIntoCache(
        aliceJid,
        'AAAAAAAAAAAAA',
        DiscoInfo(const [], const [], const [], '', aliceJid),
      );

      // Query Alice's device
      final result = await dm.discoInfoQuery(aliceJid);
      expect(result.isType<DiscoError>(), false);
      expect(tm.socket.getState(), 0);
    });
  });
}
