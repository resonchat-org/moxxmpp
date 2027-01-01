import 'dart:async';

import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';
import 'helpers/xmpp.dart';

class _Offline extends AlwaysConnectedConnectivityManager {
  final waiting = Completer<void>();
  final online = Completer<void>();
  @override
  Future<void> waitForConnection() {
    waiting.complete();
    return online.future;
  }
}

class _Dial extends StubTCPSocket {
  _Dial() : super([]);
  final endpoints = <(String?, int?)>[];

  @override
  Future<bool> connect(String domain, {String? host, int? port}) async {
    endpoints.add((host, port));
    return false;
  }
}

class _WriteFailure extends StubTCPSocket {
  _WriteFailure(ConnectionSettings settings)
    : super(buildAuthenticatedPlay(settings).take(4).toList());

  @override
  bool write(Object? object, {String? redact}) {
    if (getState() >= 4 && object.toString().startsWith('<iq')) {
      return false;
    }
    return super.write(object);
  }
}

void main() {
  final settings = ConnectionSettings(
    jid: JID.fromString('user@example.org'),
    password: 'test',
  );

  XmppConnection connection(StubTCPSocket socket) => XmppConnection(
    TestingReconnectionPolicy(),
    AlwaysConnectedConnectivityManager(),
    ClientToServerNegotiator(),
    socket,
  )..connectionSettings = settings;

  test('disconnect cancels login before connectivity returns', () async {
    final network = _Offline();
    final socket = _Dial();
    final conn = XmppConnection(
      TestingReconnectionPolicy(),
      network,
      ClientToServerNegotiator(),
      socket,
    )..connectionSettings = settings;
    final login = conn.connect(waitForConnection: true, waitUntilLogin: true);
    await network.waiting.future;
    await conn.disconnect();
    final result = await login.timeout(const Duration(seconds: 1));
    expect(result.isType<ConnectionCancelledError>(), isTrue);
    network.online.complete();
    await pumpEventQueue();
    expect(socket.endpoints, isEmpty);
  });

  test(
    'SM waits through interleaved presence, counts only managed stanzas and resumes',
    () async {
      final login = buildAuthenticatedPlay(settings, sm: true);
      final socket = StubTCPSocket([
        ...login.take(4),
        StringExpectation(
          "<enable xmlns='$smXmlns' resume='true' />",
          "<presence from='room@conference.test/me'><x xmlns='$mucUserXmlns'/></presence> "
              "<failed xmlns='urn:other'/><enabled xmlns='urn:other'/> "
              "<enabled xmlns='$smXmlns' id='token' resume='true'/>",
        ),
        login.last,
        StringExpectation("<a xmlns='$smXmlns' h='1' />", ''),
      ]);
      final conn = connection(socket);
      final manager = StreamManagementManager();
      final archive = MessageArchiveManagementManager();
      await conn.registerManagers([manager, PresenceManager(), archive]);
      await conn.registerFeatureNegotiators([
        SaslPlainNegotiator(),
        ResourceBindingNegotiator(),
        StreamManagementNegotiator(),
      ]);
      final presence = conn
          .asBroadcastStream()
          .where((e) => e is PresenceReceivedEvent)
          .first;
      await conn
          .connect(waitUntilLogin: true, enableReconnectOnSuccess: false)
          .timeout(const Duration(seconds: 2));
      expect(manager.isStreamManagementEnabled(), isTrue);
      expect(manager.state.s2c, 0);
      expect(
        (await presence as PresenceReceivedEvent).data.from.resource,
        'me',
      );
      socket.injectRawXml(
        "<presence from='peer@example.org/a'/><r xmlns='$smXmlns'/>",
      );
      await pumpEventQueue();
      expect(socket.getState(), 7);
      expect(manager.state.s2c, 1);
      final interrupted = archive.requestMessages(settings.jid.toBare());
      await pumpEventQueue();
      expect(socket.getState(), 8);
      socket.injectSocketFault();
      await pumpEventQueue();
      expect(await conn.getConnectionState(), XmppConnectionState.notConnected);
      await conn.disconnect(preserveResumption: true);
      expect((await interrupted).isType<MAMError>(), isTrue);
      expect(socket.getState(), 8, reason: 'no unavailable or stream close');
      expect(manager.state.c2s, greaterThan(0));
      expect(manager.getUnackedStanzas(), isEmpty);

      final nextSocket = StubTCPSocket([
        ...login.take(3),
        StringExpectation(
          "<resume xmlns='$smXmlns' previd='token' h='1' />",
          "<iq type='result' id='late'/><failed xmlns='urn:other'/> "
              "<resumed xmlns='$smXmlns' previd='token' h='0'/>",
        ),
        StringExpectation("<a xmlns='$smXmlns' h='2' />", ''),
      ]);
      final next = connection(nextSocket);
      final restored = StreamManagementManager();
      await restored.setState(manager.state);
      await next.registerManagers([restored]);
      await next.registerFeatureNegotiators([
        SaslPlainNegotiator(),
        ResourceBindingNegotiator(),
        StreamManagementNegotiator(),
      ]);
      await next
          .connect(waitUntilLogin: true)
          .timeout(const Duration(seconds: 2));
      expect(nextSocket.getState(), 4);
      expect(restored.streamResumed, isTrue);
      expect(restored.state.s2c, 1);
      expect(restored.state.c2s, 0);
      nextSocket.injectRawXml(
        "<iq type='result' id='late'><fin xmlns='$mamXmlns'/></iq> "
        "<r xmlns='$smXmlns'/>",
      );
      await pumpEventQueue();
      expect(restored.state.s2c, 2);
      expect(nextSocket.getState(), 5);
      await next.disconnect();
      expect(restored.state.streamResumptionId, isNull);
    },
  );

  test(
    'late MAM fin and IQ errors are silent; unhandled requests still bounce',
    () async {
      final socket = StubTCPSocket(
        buildAuthenticatedPlay(settings).take(4).toList(),
      );
      final conn = connection(socket);
      await conn.registerFeatureNegotiators([
        SaslPlainNegotiator(),
        ResourceBindingNegotiator(),
      ]);
      await conn.connect(waitUntilLogin: true);
      socket.injectRawXml(
        "<iq type='result' id='old'><fin xmlns='$mamXmlns'/></iq> "
        "<iq type='error' id='old2'><error type='cancel'/></iq>",
      );
      await pumpEventQueue();
      expect(socket.getState(), 4);
      socket.injectRawXml(
        "<iq type='get' id='new'><query xmlns='urn:unknown'/></iq>",
      );
      await pumpEventQueue();
      expect(socket.getState(), 5);
      await conn.disconnect();
    },
  );

  test('a resource conflict retries once with server assignment', () async {
    final socket = StubTCPSocket([
      ...buildAuthenticatedPlay(settings).take(3),
      StanzaExpectation(
        '<iq xmlns="jabber:client" type="set" id="a"><bind xmlns="$bindXmlns"><resource>Client.1234</resource></bind></iq>',
        '<iq xmlns="jabber:client" type="error" id="a"><error type="cancel"><conflict xmlns="urn:ietf:params:xml:ns:xmpp-stanzas"/></error></iq>',
        ignoreId: true,
        adjustId: true,
      ),
      bindExchange('user@example.org'),
    ]);
    final conn = connection(socket);
    await conn.registerFeatureNegotiators([
      SaslPlainNegotiator(),
      ResourceBindingNegotiator(resource: 'Client.1234'),
    ]);
    await conn
        .connect(waitUntilLogin: true)
        .timeout(const Duration(seconds: 2));
    expect(conn.resource, 'MU29eEZn');
    await conn.disconnect();
  });

  test('bind requires the matching IQ and a full JID from our domain', () async {
    for (final (id, payload) in [
      (
        'wrong',
        '<bind xmlns="$bindXmlns"><jid>user@example.org/mobile</jid></bind>',
      ),
      ('request', '<other/>'),
      ('request', '<bind xmlns="$bindXmlns"/>'),
      (
        'request',
        '<bind xmlns="$bindXmlns"><jid>user@example.org</jid></bind>',
      ),
      (
        'request',
        '<bind xmlns="$bindXmlns"><jid>user@elsewhere.org/mobile</jid></bind>',
      ),
    ]) {
      final socket = StubTCPSocket([
        ...buildAuthenticatedPlay(settings).take(3),
        StanzaExpectation(
          bindExchange('user@example.org').expectation,
          '<iq xmlns="jabber:client" type="result" id="$id">$payload</iq>',
          ignoreId: true,
          adjustId: id == 'request',
        ),
      ]);
      final conn = connection(socket);
      await conn.registerFeatureNegotiators([
        SaslPlainNegotiator(),
        ResourceBindingNegotiator(),
      ]);
      final result = await conn
          .connect(waitUntilLogin: true)
          .timeout(const Duration(seconds: 2));
      expect(
        result.isType<ResourceBindingFailedError>(),
        isTrue,
        reason: '$id $payload',
      );
      expect(conn.resource, isEmpty);
    }
  });

  for (final (location, endpoint) in [
    ('xmpp.example.org:5223', ('xmpp.example.org', 5223)),
    ('[2001:db8::1]:5222', ('2001:db8::1', 5222)),
    ('invalid:port', (null, null)),
  ]) {
    test('resumption location $location is parsed before dialing', () async {
      final socket = _Dial();
      final conn = connection(socket);
      final sm = StreamManagementManager();
      await conn.registerManagers([sm]);
      await sm.setState(
        StreamManagementState(
          0,
          0,
          streamResumptionId: 'old',
          streamResumptionLocation: location,
        ),
      );
      final result = await conn.connect(waitUntilLogin: true);
      expect(result.isType<NoConnectionPossibleError>(), isTrue);
      expect(socket.endpoints.first, endpoint);
    });
  }

  test(
    'a write failure releases the IQ without waiting for disconnect',
    () async {
      final conn = connection(_WriteFailure(settings));
      await conn.registerFeatureNegotiators([
        SaslPlainNegotiator(),
        ResourceBindingNegotiator(),
      ]);
      await conn.connect(waitUntilLogin: true);
      addTearDown(conn.disconnect);
      final request = StanzaDetails(Stanza.iq(type: 'get', id: 'fail'));
      for (var attempt = 0; attempt < 2; attempt++) {
        final reply = await conn
            .sendStanza(request)
            .timeout(const Duration(seconds: 1));
        expect(reply?.attributes['type'], 'error');
      }
    },
  );

  test(
    'explicit disconnect ends queued requests that never reached the wire',
    () async {
      final conn = connection(StubTCPSocket([]));
      final pending = conn.sendStanza(
        StanzaDetails(Stanza.iq(type: 'get', id: 'offline')),
      );
      await conn.disconnect();
      expect(
        (await pending.timeout(const Duration(seconds: 1)))?.attributes['type'],
        'error',
      );
    },
  );

  test(
    'an awaitable request needs a usable id before entering the queue',
    () async {
      final conn = connection(StubTCPSocket([]));
      await expectLater(
        conn.sendStanza(StanzaDetails(Stanza.iq(type: 'get'), addId: false)),
        throwsArgumentError,
      );
    },
  );

  test('closing a session releases outstanding IQ requests', () async {
    final socket = StubTCPSocket(
      buildAuthenticatedPlay(settings).take(4).toList(),
    );
    final conn = connection(socket);
    await conn.registerFeatureNegotiators([
      SaslPlainNegotiator(),
      ResourceBindingNegotiator(),
    ]);
    await conn.connect(waitUntilLogin: true);
    final response = conn.sendStanza(
      StanzaDetails(Stanza.iq(type: 'get', id: 'waiting')),
    );
    await pumpEventQueue();
    expect(socket.getState(), 5);
    await conn.disconnect();
    final result = await response.timeout(const Duration(seconds: 1));
    expect(result?.attributes['type'], 'error');
    expect(result?.attributes['id'], 'waiting');
  });

  test(
    'disconnect during a pre-send lookup cancels the unsent message',
    () async {
      final socket = StubTCPSocket(
        buildAuthenticatedPlay(settings).take(4).toList(),
      );
      final conn = connection(socket);
      final entered = Completer<void>();
      final release = Completer<void>();
      await conn.registerManagers([
        OmemoManager(() async => throw StateError('unexpected encryption'), (
          _,
          _,
        ) async {
          entered.complete();
          await release.future;
          return false;
        }),
      ]);
      await conn.registerFeatureNegotiators([
        SaslPlainNegotiator(),
        ResourceBindingNegotiator(),
      ]);
      await conn.connect(waitUntilLogin: true);
      final cancelled = <String?>[];
      final sub = conn.asBroadcastStream().listen((event) {
        if (event is StanzaSendingCancelledEvent) {
          cancelled.add(event.data.stanza.id);
        }
      });
      addTearDown(sub.cancel);
      await conn.sendStanza(
        StanzaDetails(
          Stanza.message(
            to: 'bob@example.org',
            id: 'm1',
            children: [XMLNode(tag: 'body', text: 'x')],
          ),
          awaitable: false,
        ),
      );
      await entered.future;
      await conn.disconnect();
      release.complete();
      await pumpEventQueue();
      expect(cancelled, ['m1']);
    },
  );
}
