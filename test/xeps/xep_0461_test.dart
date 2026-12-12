import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';
import '../helpers/xmpp.dart';

void main() {
  test('Test building a singleline quote', () {
    final quote = QuoteData.fromBodies('Hallo Welt', 'Hello Earth!');

    expect(quote.body, '> Hallo Welt\nHello Earth!');
    expect(quote.fallbackLength, 13);
  });

  test('Test building a multiline quote', () {
    final quote = QuoteData.fromBodies(
      'Hallo Welt\nHallo Erde',
      'How are you?',
    );

    expect(quote.body, '> Hallo Welt\n> Hallo Erde\nHow are you?');
    expect(quote.fallbackLength, 26);
  });

  test('Applying a singleline quote', () {
    const reply = ReplyData(
      '',
      start: 0,
      end: 13,
      body: '> Hallo Welt\nHello right back!',
    );

    expect(reply.withoutFallback, 'Hello right back!');
  });

  test('Applying a multiline quote', () {
    const reply = ReplyData(
      '',
      start: 0,
      end: 28,
      body: "> Hallo Welt\n> How are you?\nI'm fine.\nThank you!",
    );

    expect(reply.withoutFallback, "I'm fine.\nThank you!");
  });

  test('Test calling the message sending callback', () {
    final quote = QuoteData.fromBodies('Hello world', 'How are you doing?');
    final result = MessageRepliesManager().messageSendingCallback(
      TypedMap()..set(
        ReplyData.fromQuoteData(
          'some-random-id',
          quote,
          jid: JID.fromString('quoted-user@example.org'),
        ),
      ),
    );

    final reply = result.firstWhere((e) => e.tag == 'reply');
    final fallback = result.firstWhere((e) => e.tag == 'fallback');

    expect(reply.attributes['to'], 'quoted-user@example.org');
    // Body is MessageBodyData's job — ReplyData must not emit a second one.
    expect(result.where((e) => e.tag == 'body'), isEmpty);
    expect(fallback.children.first.attributes['start'], '0');
    expect(fallback.children.first.attributes['end'], '14');
    expect(quote.body, '> Hello world\nHow are you doing?');
  });

  test('wire offsets count Unicode code points and reject invalid ranges', () {
    final quote = QuoteData.fromBodies('🌍', '你好');
    expect(quote.fallbackLength, 4);
    expect(ReplyData.fromQuoteData('id', quote).withoutFallback, '你好');
    for (final range in [(-1, 1), (1, 0), (0, 100)]) {
      expect(
        ReplyData(
          'id',
          body: 'ok',
          start: range.$1,
          end: range.$2,
        ).withoutFallback,
        'ok',
      );
    }
  });

  for (final fallback in [false, true]) {
    test('receive reply with reference and fallback=$fallback', () async {
      final settings = ConnectionSettings(
        jid: JID.fromString('user@test.server'),
        password: 'test',
      );
      final socket = StubTCPSocket(
        buildAuthenticatedPlay(settings).take(4).toList(),
      );
      final conn = XmppConnection(
        TestingReconnectionPolicy(),
        AlwaysConnectedConnectivityManager(),
        ClientToServerNegotiator(),
        socket,
      )..connectionSettings = settings;
      await conn.registerManagers([MessageManager(), MessageRepliesManager()]);
      await conn.registerFeatureNegotiators([
        SaslPlainNegotiator(),
        ResourceBindingNegotiator(),
      ]);
      await conn.connect(waitUntilLogin: true);
      final event = conn.asBroadcastStream().firstWhere(
        (e) => e is MessageEvent,
      );
      final prefix = fallback ? '> 🌍\n' : '';
      socket.injectRawXml('''
<message from="anna@example.com/tablet" type="chat">
  <body>${prefix}Great idea!</body>
  <reply to="anna@example.com/tablet" id="message-id1" xmlns="$replyXmlns"/>
  <fallback xmlns="$fallbackIndicationXmlns" for="unrelated"><body start="0" end="1"/></fallback>
  ${fallback ? '<fallback xmlns="$fallbackIndicationXmlns" for="$replyXmlns"><body start="0" end="4"/></fallback>' : ''}
</message>''');
      final reply = (await event as MessageEvent).extensions.get<ReplyData>()!;
      expect(reply.withoutFallback, 'Great idea!');
      expect(reply.id, 'message-id1');
      expect(reply.jid, JID.fromString('anna@example.com/tablet'));
      expect(reply.start, fallback ? 0 : null);
      expect(reply.end, fallback ? 4 : null);
    });
  }
}
