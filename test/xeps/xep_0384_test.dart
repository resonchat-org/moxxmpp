import 'package:logging/logging.dart';
import 'package:omemo_dart/omemo_dart.dart';
import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';
import '../helpers/manager.dart';
import '../helpers/xmpp.dart';

class _Socket extends StubTCPSocket {
  _Socket() : super([]);

  final messages = <String>[];

  @override
  bool write(Object? object, {String? redact}) {
    final xml = object! as String;
    if (xml.startsWith('<message')) messages.add(xml);
    return true;
  }
}

class _Connected extends XmppConnection {
  _Connected(_Socket socket)
    : super(
        TestingReconnectionPolicy(),
        AlwaysConnectedConnectivityManager(),
        ClientToServerNegotiator(),
        socket,
      ) {
    connectionSettings = ConnectionSettings(
      jid: JID.fromString('alice@example.org'),
      password: '',
    );
    setResource('mobile', triggerEvent: false);
  }

  @override
  Future<XmppConnectionState> getConnectionState() async =>
      XmppConnectionState.connected;
}

class _Pep extends PubSubManager {
  _Pep(this.failBundle);
  final bool failBundle;

  @override
  Future<Result<PubSubError, List<PubSubItem>>> getItems(
    JID jid,
    String node, {
    int? maxItems,
  }) async => const Result(<PubSubItem>[]);

  @override
  Future<Result<PubSubError, bool>> publish(
    JID jid,
    String node,
    XMLNode payload, {
    String? id,
    PubSubPublishOptions? options,
  }) async {
    if (failBundle && node == omemoBundlesXmlns) {
      return Result(ForbiddenError());
    }
    return const Result(true);
  }
}

void main() {
  const peer = 'bob@example.org';
  final message = Stanza.message(
    to: peer,
    id: 'm1',
    children: [XMLNode(tag: 'body', text: 'private text')],
  );
  final details = StanzaDetails(message, awaitable: false, bypassQueue: true);
  late _Socket socket;
  late _Connected connection;
  late StreamManagementManager sm;

  setUp(() async {
    socket = _Socket();
    connection = _Connected(socket);
    sm = StreamManagementManager();
  });

  test(
    'Jingle fingerprint round trip is bound to the selected OMEMO device',
    () async {
      const sender = 'alice@example.org';
      final alice = await AxolotlDevice.generateNewDevice(
        sender,
        preKeyCount: 1,
      );
      final bob = await AxolotlDevice.generateNewDevice(peer, preKeyCount: 1);
      OmemoManager pair(AxolotlDevice local, AxolotlDevice other) {
        final manager = AxolotlOmemoManager(
          local,
          fetchDeviceList: (_) async => [await other.deviceId],
          fetchBundle: (_, _) => other.toBundle(),
        );
        return OmemoManager(() async => manager, (_, _) async => true);
      }

      final a = pair(alice, bob);
      final b = pair(bob, alice);
      final encrypted = await a.sealFingerprint(
        peer,
        await bob.deviceId,
        'AA:BB',
      );
      expect(encrypted.toXml(), isNot(contains('AA:BB')));
      final opened = await b.openFingerprint(
        sender,
        XMLNode.fromString(encrypted.toXml()),
      );
      expect(opened.value, 'AA:BB');
      expect(opened.device, await alice.deviceId);
      await expectLater(
        a.sealFingerprint(peer, (await bob.deviceId) + 1, 'AA:BB'),
        throwsStateError,
      );
    },
  );

  Future<void> register(OmemoManager manager) async {
    await connection.registerManagers([sm, manager]);
    await sm.onXmppEvent(StreamManagementEnabledEvent(resource: 'mobile'));
    addTearDown(() => sm.onXmppEvent(ConnectingEvent()));
  }

  Future<AxolotlDevice> registerPair({bool autoEncrypt = true}) async {
    final bob = await AxolotlDevice.generateNewDevice(peer, preKeyCount: 1);
    final alice = AxolotlOmemoManager(
      await AxolotlDevice.generateNewDevice(
        'alice@example.org',
        preKeyCount: 1,
      ),
      fetchDeviceList: (_) async => [await bob.deviceId],
      fetchBundle: (_, _) => bob.toBundle(),
    );
    await register(
      OmemoManager(() async => alice, (_, _) async => autoEncrypt),
    );
    return bob;
  }

  test('an empty reviewed set cannot encrypt to discovered devices', () async {
    await registerPair();
    await connection.sendStanza(
      StanzaDetails(
        message,
        awaitable: false,
        bypassQueue: true,
        forceEncryption: true,
        extensions: TypedMap<StanzaHandlerExtension>.fromList([
          OmemoReviewedDevices({peer: <int, String>{}}),
        ]),
      ),
    );
    await pumpEventQueue();
    expect(socket.messages, isEmpty);
    expect(sm.getUnackedStanzaCount(), 0);
  });

  test('resumption replays exactly the original ciphertext', () async {
    await registerPair();
    await connection.sendStanza(details);
    final sent = socket.messages.single;
    expect(sent, contains('<encrypted'));
    expect(sent, isNot(contains('private text')));
    expect(sm.getUnackedStanzas().values.single.stanza.toXml(), sent);
    await sm.onXmppEvent(StreamResumedEvent(h: 0));
    await pumpEventQueue();
    expect(socket.messages, [sent, sent]);
    expect(sm.state.c2s, 1);
  });

  test('classic groupchat opens with a MUC item before presence', () async {
    final bob = await registerPair();
    await connection.sendStanza(details);
    final sent = Stanza.fromXMLNode(XMLNode.fromString(socket.messages.single));
    final receiver = OmemoManager(
      () async => AxolotlOmemoManager(
        bob,
        fetchDeviceList: (_) async => null,
        fetchBundle: (_, _) async => null,
      ),
      (_, _) async => false,
    );
    await TestingManagerHolder().register([receiver, MUCManager()]);
    final handler = receiver.getIncomingPreStanzaHandlers().singleWhere(
      (h) => h.stanzaTag == 'message',
    );
    Future<StanzaHandlerData> deliver(List<XMLNode> extra) {
      final stanza = sent.copyWith(
        from: 'room@conference.test/alice',
        type: 'groupchat',
        children: [...sent.children, ...extra],
      );
      return handler.callback(
        stanza,
        StanzaHandlerData(false, false, stanza, TypedMap()),
      );
    }

    final item = XMLNode.fromString(
      "<x xmlns='$mucUserXmlns'><item jid='alice@example.org/mobile'/></x>",
    );
    expect((await deliver([])).encryptionError, isA<UnknownOmemoError>());
    expect(
      (await deliver([item, item])).encryptionError,
      isA<UnknownOmemoError>(),
    );
    final opened = await deliver([item]);
    expect(opened.encryptionError, isNull);
    expect(opened.stanza.firstTag('body')?.innerText(), 'private text');
  });

  test('numeric prekey opens the body without logging the plaintext', () async {
    final previousLevel = Logger.root.level;
    Logger.root.level = Level.ALL;
    final records = <String>[];
    final sub = Logger(
      'XmppConnection',
    ).onRecord.listen((e) => records.add(e.message));
    addTearDown(() async {
      await sub.cancel();
      Logger.root.level = previousLevel;
    });
    final bob = await registerPair();
    await connection.sendStanza(details);
    final sent = socket.messages.single;
    expect(sent, contains("prekey='true'"));
    final settings = ConnectionSettings(
      jid: JID.fromString(peer),
      password: 'test',
    );
    final incoming = StubTCPSocket(
      buildAuthenticatedPlay(settings).take(4).toList(),
    );
    final receiver = XmppConnection(
      TestingReconnectionPolicy(),
      AlwaysConnectedConnectivityManager(),
      ClientToServerNegotiator(),
      incoming,
    )..connectionSettings = settings;
    await receiver.registerManagers([
      MessageManager(),
      OmemoManager(
        () async => AxolotlOmemoManager(
          bob,
          fetchDeviceList: (_) async => null,
          fetchBundle: (_, _) async => null,
        ),
        (_, _) async => false,
      ),
    ]);
    await receiver.registerFeatureNegotiators([
      SaslPlainNegotiator(),
      ResourceBindingNegotiator(),
    ]);
    await receiver.connect(waitUntilLogin: true);
    final result = receiver.asBroadcastStream().firstWhere(
      (event) => event is MessageEvent,
    );
    incoming.injectRawXml(
      sent
          .replaceFirst(
            '<message ',
            "<message from='alice@example.org/mobile' ",
          )
          .replaceFirst("prekey='true'", "prekey='1'"),
    );
    final event = await result as MessageEvent;
    expect(event.encryptionError, isNull);
    expect(event.encrypted, isTrue);
    expect(event.get<MessageBodyData>()?.body, 'private text');
    expect(records, isNotEmpty);
    expect(records.any((line) => line.contains('private text')), isFalse);
  });

  test(
    'classic OMEMO preserves reply, edit and thread metadata only',
    () async {
      await registerPair(autoEncrypt: false);
      await connection.sendStanza(
        StanzaDetails(
          message.copyWith(
            children: [
              ...message.children,
              XMLNode.xmlns(
                tag: 'reply',
                xmlns: replyXmlns,
                attributes: {'id': 'ref'},
              ),
              XMLNode.xmlns(
                tag: 'fallback',
                xmlns: fallbackIndicationXmlns,
                attributes: {'for': replyXmlns},
                children: [
                  XMLNode(tag: 'body', attributes: {'start': '0', 'end': '4'}),
                ],
              ),
              XMLNode.xmlns(
                tag: 'replace',
                xmlns: lmcXmlns,
                attributes: {'id': 'edit'},
              ),
              XMLNode.xmlns(tag: 'thread', xmlns: stanzaXmlns, text: 'topic'),
              XMLNode.xmlns(
                tag: 'fallback',
                xmlns: fallbackIndicationXmlns,
                attributes: {'for': 'other'},
              ),
              XMLNode(tag: 'subject', text: 'private subject'),
            ],
          ),
          awaitable: false,
          forceEncryption: true,
          bypassQueue: true,
        ),
      );
      final xml = socket.messages.single;
      expect(xml, isNot(contains('private')));
      final node = XMLNode.fromString(xml);
      expect(node.firstTag('reply')?.attributes['id'], 'ref');
      expect(node.firstTag('replace')?.attributes['id'], 'edit');
      expect(node.firstTag('thread')?.innerText(), 'topic');
      expect(
        node.children
            .where((c) => c.tag == 'fallback')
            .single
            .attributes['for'],
        replyXmlns,
      );
    },
  );

  test(
    'a failed OMEMO initialization cancels the send before writing',
    () async {
      await register(
        OmemoManager(
          () async => throw StateError('device unavailable'),
          (_, _) async => true,
        ),
      );
      final events = <StanzaSendingCancelledEvent>[];
      final sub = connection
          .asBroadcastStream()
          .where((e) => e is StanzaSendingCancelledEvent)
          .cast<StanzaSendingCancelledEvent>()
          .listen(events.add);
      addTearDown(sub.cancel);
      await connection.sendStanza(details);
      await pumpEventQueue();
      expect(socket.messages, isEmpty);
      expect(sm.getUnackedStanzaCount(), 0);
      expect(events.single.data.stanza.id, 'm1');
    },
  );

  test('a send that opted out of OMEMO stays opted out on replay', () async {
    var checks = 0;
    await register(
      OmemoManager(() async => throw StateError('unexpected encryption'), (
        _,
        _,
      ) async {
        checks++;
        return false;
      }),
    );
    await connection.sendStanza(
      StanzaDetails(
        message,
        awaitable: false,
        bypassQueue: true,
        shouldEncrypt: false,
      ),
    );
    await sm.onXmppEvent(StreamResumedEvent(h: 0));
    await pumpEventQueue();
    expect(socket.messages, hasLength(2));
    expect(checks, 0);
  });

  test(
    'required encryption cannot silently fall back without a manager',
    () async {
      final mm = MessageManager();
      await connection.registerManagers([mm]);
      await mm.sendMessage(
        JID.fromString(peer),
        TypedMap<StanzaHandlerExtension>.fromList([
          const MessageBodyData('private text'),
        ]),
        forceEncryption: true,
      );
      await pumpEventQueue();
      expect(socket.messages, isEmpty);
    },
  );

  for (final fail in [false, true]) {
    test(
      'publication reports the PEP bundle result (failure: $fail)',
      () async {
        final manager = OmemoManager(
          () async => throw UnimplementedError(),
          (_, _) async => false,
        );
        await connection.registerManagers([manager, _Pep(fail)]);
        final device = await AxolotlDevice.generateNewDevice(
          'alice@example.org',
          preKeyCount: 1,
        );
        final result = await manager.publishBundle(await device.toBundle());
        expect(result.get<bool>(), !fail);
      },
    );
  }

  for (final content in [
    '<payload>AAAA</payload>',
    '<header sid="invalid"/>',
    '<header sid="42"/><payload>???</payload>',
    '<header sid="42"><iv>???</iv></header>',
  ]) {
    test(
      'invalid OMEMO envelope is marked as an encryption error: $content',
      () async {
        final manager = OmemoManager(
          () async => throw StateError('invalid envelope must not access keys'),
          (_, _) async => false,
        );
        await register(manager);
        final stanza = Stanza.fromXMLNode(
          XMLNode.fromString(
            '<message from="$peer"><encrypted xmlns="$emeOmemo">$content</encrypted></message>',
          ),
        );
        final handler = manager.getIncomingPreStanzaHandlers().singleWhere(
          (h) => h.matches(stanza),
        );
        final state = await handler.callback(
          stanza,
          StanzaHandlerData(false, false, stanza, TypedMap()),
        );
        expect(state.encrypted, isTrue);
        expect(state.encryptionError, isNotNull);
      },
    );
  }
}
