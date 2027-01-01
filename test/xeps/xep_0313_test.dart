import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';
import '../helpers/manager.dart';

/// Fallback body left on the wire when OMEMO encrypts (Conversations / moxxmpp).
const _axolotlFallback =
    "I sent you an OMEMO encrypted message but your client doesn't seem to "
    'support that. Find more information on https://conversations.im/omemo';

void main() {
  final archive = TestingManagerHolder.jid.toBare();

  Future<StanzaHandlerData> deliver(
    MessageArchiveManagementManager mam,
    String query, {
    String stamp = '2025-01-01T00:00:00Z',
  }) {
    final stanza = Stanza.fromXMLNode(
      XMLNode.fromString('''
<message from="$archive"><result xmlns="$mamXmlns" queryid="$query" id="r">
  <forwarded xmlns="$forwardedXmlns">
    <delay xmlns="$delayedDeliveryXmlns" stamp="$stamp"/>
    <message xmlns="$stanzaXmlns" from="bob@example.org"><body>x</body></message>
  </forwarded>
</result></message>'''),
    );
    return mam.getIncomingPreStanzaHandlers().single.callback(
      stanza,
      StanzaHandlerData(false, false, stanza, TypedMap()),
    );
  }

  for (final complete in ['false', '1']) {
    test('a server-capped page follows fin complete=$complete', () async {
      final mam = MessageArchiveManagementManager();
      final holder = TestingManagerHolder(
        sendStanza: (details) async {
          expect(details.responseBypassesQueue, isFalse);
          final query = details.stanza.firstTag('query')!;
          final id = query.attributes['queryid']! as String;
          expect(query.firstTag('set')?.firstTag('after')?.innerText(), 'r0');
          await deliver(mam, id);
          return XMLNode.fromString('''
<iq type="result"><fin xmlns="$mamXmlns" complete="$complete">
  <set xmlns="$rsmXmlns"><first>r1</first><last>r1</last></set>
</fin></iq>''');
        },
      );
      await holder.register([mam]);
      final result = await mam.requestMessages(
        archive,
        pageSize: complete == '1' ? 1 : 30,
        rsmAfter: 'r0',
      );
      final page = result.get<MamQueryResult>();
      expect(page.count, 1);
      expect(page.last, 'r1');
      expect(page.complete, complete == '1');
    });
  }

  test(
    'a fin with missing results cannot complete a page or expose its cursor',
    () async {
      final mam = MessageArchiveManagementManager();
      final holder = TestingManagerHolder(
        sendStanza: (details) async {
          expect((await deliver(mam, 'previous-query')).skip, isTrue);
          return XMLNode.fromString(
            "<iq type='result'><fin xmlns='$mamXmlns' complete='true'> "
            "<set xmlns='$rsmXmlns'><last>lost</last></set></fin></iq>",
          );
        },
      );
      await holder.register([mam]);
      final result = await mam.requestMessages(archive, rsmAfter: 'safe');
      expect(result.isType<MAMError>(), isTrue);
    },
  );

  test('send failure retires the MAM query before a delayed result', () async {
    final mam = MessageArchiveManagementManager();
    late String id;
    final holder = TestingManagerHolder(
      sendStanza: (details) async {
        id = details.stanza.firstTag('query')!.attributes['queryid']! as String;
        throw StateError('transport closed');
      },
    );
    await holder.register([mam]);
    await expectLater(mam.requestMessages(archive), throwsStateError);
    expect((await deliver(mam, id)).skip, isTrue);
  });

  test('absent outer from is scoped to a pending account query only', () async {
    final mam = MessageArchiveManagementManager();
    await TestingManagerHolder().register([mam]);
    await mam.registerPendingQueryForTest(archive, 'account');
    await mam.registerPendingQueryForTest(
      JID.fromString('room@example.org'),
      'room',
    );
    final chat = 'from="bob@example.org" to="$archive" type="chat"';
    for (final (outer, query, inner, accepted) in [
      ('to="${TestingManagerHolder.jid}"', 'account', chat, true),
      ('', 'account', 'from="$archive/pc" to="bob@example.org"', true),
      (
        '',
        'account',
        'from="room@example.org/bob" to="$archive" type="groupchat"',
        false,
      ),
      ('', 'account', 'from="bob@example.org" to="other@example.org"', false),
      ('', 'account', 'from="bob@example.org"', false),
      ('', 'room', chat, false),
      ('', 'unknown', chat, false),
      ('from=""', 'account', chat, false),
      ('to="other@example.org"', 'account', chat, false),
      ('from="other@example.org"', 'account', chat, false),
    ]) {
      final stanza = Stanza.fromXMLNode(
        XMLNode.fromString('''
<message $outer><result xmlns="$mamXmlns" queryid="$query" id="r">
  <forwarded xmlns="$forwardedXmlns">
    <delay xmlns="$delayedDeliveryXmlns" stamp="2025-01-01T00:00:00Z"/>
    <message xmlns="$stanzaXmlns" $inner/>
  </forwarded>
</result></message>'''),
      );
      final state = await mam.getIncomingPreStanzaHandlers().single.callback(
        stanza,
        StanzaHandlerData(false, false, stanza, TypedMap()),
      );
      expect(state.skip, !accepted);
      expect(
        state.extensions.get<MAMData>()?.delay.from,
        accepted ? archive : null,
      );
    }
  });

  test(
    'message, receipt and marker go only to the matching query before fin',
    () async {
      final mam = MessageArchiveManagementManager();
      final messages = MessageManager();
      final receipts = MessageDeliveryReceiptManager();
      final markers = ChatMarkerManager();
      final events = <XmppEvent>[];
      late String query;
      final holder = TestingManagerHolder(
        sendStanza: (details) async {
          query =
              details.stanza.firstTag('query')!.attributes['queryid']!
                  as String;
          final state = await deliver(mam, query);
          state.stanza.children.addAll([
            const MessageDeliveryReceivedData('receipt').toXML(),
            const ChatMarkerData(ChatMarker.displayed, 'marker').toXML(),
          ]);
          for (final manager in [receipts, markers, messages]) {
            for (final h in manager.getIncomingStanzaHandlers()) {
              if (h.matches(state.stanza)) {
                await h.callback(state.stanza, state);
              }
            }
          }
          expect(
            events.whereType<DeliveryReceiptReceivedEvent>().single.id,
            'receipt',
          );
          expect(events.whereType<ChatMarkerEvent>().single.id, 'marker');
          expect(
            events.whereType<MessageEvent>().single.get<MAMData>()?.queryId,
            query,
          );
          return XMLNode.fromString(
            '<iq type="result"><fin xmlns="$mamXmlns" complete="true"/></iq>',
          );
        },
      );
      await holder.register([mam, messages, receipts, markers]);
      final result = await mam.requestMessages(archive, onResult: events.add);
      expect(result.get<MamQueryResult>().count, 1);
      expect(holder.sentEvents, isEmpty);
      expect((await deliver(mam, query)).skip, isTrue);
    },
  );

  test(
    'a query cannot unwrap another account, room or nested carbon',
    () async {
      final mam = MessageArchiveManagementManager();
      await TestingManagerHolder().register([mam]);
      final room = JID.fromString('room@example.org');
      await mam.registerPendingQueryForTest(archive, 'account');
      await mam.registerPendingQueryForTest(room, 'room');
      for (final (source, query, from, to, type, payload) in [
        (room, 'account', '$room/bob', '$archive', 'groupchat', ''),
        (room, 'room', 'bob@example.org', '$archive', 'chat', ''),
        (room, 'room', 'other@example.org/bob', '$archive', 'groupchat', ''),
        (
          archive,
          'account',
          'bob@example.org',
          'other@example.org',
          'chat',
          '',
        ),
        (
          archive,
          'account',
          '$archive',
          'bob@example.org',
          'chat',
          '<sent xmlns="$carbonsXmlns"/>',
        ),
      ]) {
        final stanza = Stanza.fromXMLNode(
          XMLNode.fromString('''
<message from="$source"><result xmlns="$mamXmlns" queryid="$query" id="r">
  <forwarded xmlns="$forwardedXmlns">
    <delay xmlns="$delayedDeliveryXmlns" stamp="2025-01-01T00:00:00Z"/>
    <message xmlns="$stanzaXmlns" from="$from" to="$to" type="$type">$payload</message>
  </forwarded>
</result></message>'''),
        );
        final state = await mam.getIncomingPreStanzaHandlers().single.callback(
          stanza,
          StanzaHandlerData(false, false, stanza, TypedMap()),
        );
        expect(state.skip, isTrue);
        expect(state.extensions.get<MAMData>(), isNull);
      }
    },
  );

  test(
    'a malformed delay is skipped without inflating the page count',
    () async {
      final mam = MessageArchiveManagementManager();
      final holder = TestingManagerHolder(
        sendStanza: (details) async {
          final id =
              details.stanza.firstTag('query')!.attributes['queryid']!
                  as String;
          expect((await deliver(mam, id, stamp: 'bad')).skip, isTrue);
          await deliver(mam, id);
          return XMLNode.fromString(
            '<iq type="result"><fin xmlns="$mamXmlns" complete="true"/></iq>',
          );
        },
      );
      await holder.register([mam]);
      final result = await mam.requestMessages(archive);
      expect(result.get<MamQueryResult>().count, 1);
    },
  );
  test('MAM unwrap is a pre-handler ahead of OMEMO/PQ decrypt', () {
    // Regression: post-handler unwrap (-98) ran after decrypt (0 / 200), so
    // archive pulls stored the cleartext fallback as the message body.
    final mam = MessageArchiveManagementManager();
    expect(mam.getIncomingStanzaHandlers(), isEmpty);
    final pre = mam.getIncomingPreStanzaHandlers();
    expect(pre, hasLength(1));
    expect(pre.single.priority, stanzaUnwrapPriority);
    expect(pre.single.priority, greaterThan(pqDecryptPriority));
    expect(pre.single.priority, greaterThan(omemoIncomingDecryptPriority));
  });

  test('MAM-wrapped encrypted stanza is visible to a later decrypt handler', () async {
    // Mirrors monocles MessageParser: unwrap <result/>, then see <encrypted/>.
    final holder = TestingManagerHolder();
    final mam = MessageArchiveManagementManager();
    await holder.register([mam]);

    const queryId = 'q-1';
    final archive = TestingManagerHolder.jid.toBare();
    await mam.registerPendingQueryForTest(archive, queryId);

    // Build from wire XML so the inner <message xmlns='jabber:client'/> matches
    // what servers put in MAM forwards (Stanza.message() omits xmlns by default).
    final wrapper = Stanza.fromXMLNode(
      XMLNode.fromString('''
<message from="$archive" xmlns="jabber:client">
  <result xmlns="$mamXmlns" queryid="$queryId" id="archive-1">
    <forwarded xmlns="$forwardedXmlns">
      <delay xmlns="$delayedDeliveryXmlns" stamp="2024-01-01T00:00:00Z"/>
      <message xmlns="jabber:client"
               from="alice@example.org/phone"
               to="$archive"
               id="inner-1"
               type="chat">
        <body>$_axolotlFallback</body>
        <encrypted xmlns="$emeOmemo">
          <header sid="1">
            <key rid="2">YQ==</key>
            <iv>YQ==</iv>
          </header>
          <payload>YQ==</payload>
        </encrypted>
      </message>
    </forwarded>
  </result>
</message>'''),
    );
    final mamHandler = mam.getIncomingPreStanzaHandlers().single;
    var sawEncrypted = false;
    final decryptHandler = StanzaHandler(
      stanzaTag: 'message',
      tagName: 'encrypted',
      tagXmlns: emeOmemo,
      callback: (stanza, state) async {
        sawEncrypted = true;
        // Replace fallback the way OmemoManager would after a successful decrypt.
        final kept = stanza.children.where((c) => c.tag != 'body').toList();
        return state
          ..encrypted = true
          ..stanza = stanza.copyWith(
            children: [
              XMLNode(tag: 'body', text: 'secret from archive'),
              ...kept.where(
                (c) =>
                    !(c.tag == 'encrypted' &&
                        c.attributes['xmlns'] == emeOmemo),
              ),
            ],
          );
      },
    );

    // Highest priority first — same sort as XmppConnection.registerManagers.
    final handlers = [mamHandler, decryptHandler]
      ..sort(stanzaHandlerSortComparator);

    var state = StanzaHandlerData(
      false,
      false,
      wrapper,
      TypedMap<StanzaHandlerExtension>(),
    );
    for (final handler in handlers) {
      if (handler.matches(state.stanza)) {
        state = await handler.callback(state.stanza, state);
      }
    }

    expect(
      sawEncrypted,
      isTrue,
      reason: 'decrypt must run on unwrapped stanza',
    );
    expect(state.extensions.get<MAMData>()?.archiveId, 'archive-1');
    expect(state.encrypted, isTrue);
    expect(state.stanza.firstTag('body')?.innerText(), 'secret from archive');
    expect(state.stanza.toXml(), isNot(contains(_axolotlFallback)));
  });
}
