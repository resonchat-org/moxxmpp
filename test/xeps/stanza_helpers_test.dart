import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';

void main() {
  test('room requests preserve language, operation and query namespace', () {
    final get = mucRequest(
      'room@test',
      mucOwnerGetQuery(),
      read: true,
      language: 'zh',
    );
    expect(get.shouldEncrypt, isFalse);
    expect(get.stanza.to, 'room@test');
    expect(get.stanza.type, 'get');
    expect(get.stanza.attributes['xml:lang'], 'zh');
    expect(get.stanza.firstTag('query')!.xmlns, mucOwnerXmlns);
    final set = mucRequest(
      'room@test',
      mucAdminSetAffiliationQuery(
        userBareJid: 'a@test',
        affiliation: 'outcast',
        reason: '<spam>',
      ),
    );
    expect(set.stanza.type, 'set');
    final item = mucAdminItems(XMLNode.fromString(set.stanza.toXml())).single;
    expect(item.attributes['affiliation'], 'outcast');
    expect(item.firstTag('reason')!.innerText(), '<spam>');
  });

  test(
    'Jingle transport updates exclude original candidates and description',
    () {
      final source = XMLNode.fromString("""
      <content name='audio'><description/><transport xmlns='urn:xmpp:jingle:transports:ice-udp:1'
        ufrag='abc'><candidate id='old'/></transport></content>""");
      final restart = jingleTransportInfo(source);
      expect(restart.children.single.attributes['ufrag'], 'abc');
      expect(restart.children.single.children, isEmpty);
      final next = XMLNode(tag: 'candidate', attributes: {'id': 'new'});
      expect(
        jingleTransportInfo(
          source,
          candidates: [next],
        ).children.single.children,
        [next],
      );
      expect(
        source.firstTag('transport')!.children.single.attributes['id'],
        'old',
      );
    },
  );

  test('delay without a sender still marks the message', () async {
    final stanza = Stanza.message(
      children: [
        XMLNode.xmlns(
          tag: 'delay',
          xmlns: delayedDeliveryXmlns,
          attributes: {'stamp': '2026-01-01T00:00:00Z'},
        ),
      ],
    );
    final handler = DelayedDeliveryManager().getIncomingStanzaHandlers().single;
    final state = await handler.callback(
      stanza,
      StanzaHandlerData(false, false, stanza, TypedMap()),
    );
    expect(
      state.extensions.get<DelayedMessage>()?.timestamp,
      DateTime.utc(2026),
    );
    expect(state.extensions.get<DelayedDeliveryData>(), isNull);
  });

  test('display time uses the earliest valid delay across hops', () async {
    final stanza = Stanza.message(
      children: [
        for (final stamp in [
          'invalid',
          '2026-03-01T00:00:00Z',
          '2026-01-01T00:00:00Z',
          '2026-02-01T00:00:00Z',
        ])
          XMLNode.xmlns(
            tag: 'delay',
            xmlns: delayedDeliveryXmlns,
            attributes: {'stamp': stamp},
          ),
      ],
    );
    final handler = DelayedDeliveryManager().getIncomingStanzaHandlers().single;
    final state = await handler.callback(
      stanza,
      StanzaHandlerData(false, false, stanza, TypedMap()),
    );
    expect(
      state.extensions.get<DelayedMessage>()?.timestamp,
      DateTime.utc(2026),
    );
  });

  test('ping uses an unencrypted server IQ', () {
    final ping = pingRequest('example.org');
    expect(ping.shouldEncrypt, isFalse);
    expect(ping.stanza.to, 'example.org');
    expect(ping.stanza.firstTag('ping')!.xmlns, 'urn:xmpp:ping');
  });
}
