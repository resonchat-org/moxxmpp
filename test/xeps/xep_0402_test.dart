import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';
import '../helpers/manager.dart';

class _BookmarkDisco extends DiscoManager {
  _BookmarkDisco({this.native = false}) : super([]);
  final bool native;
  @override
  Future<bool> supportsFeature(JID entity, String feature) async =>
      feature == bookmarksConversionXmlns ||
      native && feature == bookmarks2CompatXmlns;
}

class _LegacyPubSub extends PubSubManager {
  bool reject = true;
  PubSubError failure = PubSubServiceUnavailableError();

  @override
  Future<Result<PubSubError, PubSubItem>> getItem(
    JID jid,
    String node,
    String id,
  ) async => Result(failure);

  @override
  Future<Result<PubSubError, bool>> publish(
    JID jid,
    String node,
    XMLNode payload, {
    String? id,
    PubSubPublishOptions? options,
  }) async => reject ? Result(UnknownPubSubError()) : const Result(true);
}

void main() {
  const saved = ConferenceBookmark(jid: 'saved@test');
  final owner = TestingManagerHolder.jid.toBare().toString();
  test('only the account PEP service can change personal bookmarks', () async {
    final holder = TestingManagerHolder();
    final manager = BookmarksManager()..seedCache([saved]);
    await holder.register([manager]);
    for (final from in ['other@test', TestingManagerHolder.jid.toString()]) {
      await manager.onXmppEvent(
        PubSubNotificationEvent(
          from: from,
          item: PubSubItem(
            id: 'second@test',
            node: bookmarks2Xmlns,
            payload: saved.toNativeXml(),
          ),
        ),
      );
      await manager.onXmppEvent(
        PubSubRetractEvent(from: from, node: bookmarks2Xmlns, id: saved.jid),
      );
      await manager.onXmppEvent(
        PubSubNodePurgedEvent(from: from, node: bookmarks2Xmlns),
      );
      await manager.onXmppEvent(
        PubSubNodeDeletedEvent(from: from, node: bookmarksXmlns),
      );
    }
    expect(manager.bookmarks, [saved]);
    expect(holder.sentEvents, isEmpty);
    await manager.onXmppEvent(
      PubSubRetractEvent(from: owner, node: bookmarks2Xmlns, id: saved.jid),
    );
    expect(manager.bookmarks, isEmpty);
  });

  test(
    'native retraction notifies peers and accepts only confirmed absence',
    () async {
      XMLNode? reply;
      final holder = TestingManagerHolder(
        sendStanza: (details) async {
          final retract = details.stanza
              .firstTag('pubsub')!
              .firstTag('retract')!;
          expect(retract.attributes['notify'], 'true');
          expect(retract.firstTag('item')!.attributes['id'], saved.jid);
          return reply;
        },
      );
      final manager = BookmarksManager()..seedCache([saved]);
      await holder.register([
        _BookmarkDisco(native: true),
        PubSubManager(),
        manager,
      ]);
      expect((await manager.retract(saved.jid)).isType<PubSubError>(), isTrue);
      reply = XMLNode.fromString(
        '<iq type="error"><error><forbidden/></error></iq>',
      );
      expect((await manager.retract(saved.jid)).isType<PubSubError>(), isTrue);
      expect(manager.bookmarks, [saved]);
      expect(holder.sentEvents, isEmpty);
      reply = XMLNode.fromString(
        '<iq type="error"><error><item-not-found/></error></iq>',
      );
      expect((await manager.retract(saved.jid)).get<bool>(), isTrue);
      expect(manager.bookmarks, isEmpty);
      expect(holder.sentEvents, hasLength(1));
    },
  );

  test('native snapshot is atomic and confirmed node absence clears it', () async {
    var reply = XMLNode.fromString('''
      <iq type="result"><pubsub xmlns="$pubsubXmlns"><items node="$bookmarks2Xmlns">
        <item id="room@test"><conference xmlns="$bookmarks2Xmlns"/></item>
        <item id="room@test/occupant"><conference xmlns="$bookmarks2Xmlns"/></item>
      </items></pubsub></iq>''');
    final holder = TestingManagerHolder(sendStanza: (_) async => reply);
    final manager = BookmarksManager()..seedCache([saved]);
    await holder.register([
      _BookmarkDisco(native: true),
      PubSubManager(),
      manager,
    ]);
    expect((await manager.fetch()).isType<MalformedResponseError>(), isTrue);
    expect(manager.bookmarkFor('Saved@Test/nick'), same(saved));
    expect(holder.sentEvents, isEmpty);
    reply = XMLNode.fromString(
      '<iq type="result"><pubsub xmlns="$pubsubXmlns"><items node="$bookmarks2Xmlns"> '
      '<item id="room@test"><conference xmlns="$bookmarks2Xmlns" name="Room"/></item> '
      '</items></pubsub></iq>',
    );
    await manager.fetch(notify: false);
    expect(manager.bookmarks.single.name, 'Room');
    reply = XMLNode.fromString(
      '<iq type="error"><error><item-not-found/></error></iq>',
    );
    await manager.fetch();
    expect(manager.bookmarks, isEmpty);
    expect(holder.sentEvents, hasLength(1));
  });

  test('invalid legacy notifications keep the last good snapshot', () async {
    final holder = TestingManagerHolder();
    final manager = BookmarksManager()..seedCache([saved]);
    await holder.register([manager]);
    for (final raw in [
      '<storage xmlns="other"/>',
      '<storage xmlns="$bookmarksXmlns"><conference/></storage>',
    ]) {
      await manager.onXmppEvent(
        PubSubNotificationEvent(
          from: owner,
          item: PubSubItem(
            node: bookmarksXmlns,
            id: 'current',
            payload: XMLNode.fromString(raw),
          ),
        ),
      );
    }
    expect(manager.bookmarks, [saved]);
    expect(holder.sentEvents, isEmpty);
  });

  test('native bookmarks ignore legacy conversion notifications', () async {
    final holder = TestingManagerHolder();
    final manager = BookmarksManager()..seedCache([saved]);
    await holder.register([_BookmarkDisco(native: true), manager]);
    await manager.isSupported();
    await manager.onXmppEvent(
      PubSubNodePurgedEvent(from: owner, node: bookmarksXmlns),
    );
    expect(manager.bookmarks, [saved]);
    expect(holder.sentEvents, isEmpty);
  });

  test('only retracting the current legacy item clears the snapshot', () async {
    final holder = TestingManagerHolder();
    final manager = BookmarksManager()..seedCache([saved]);
    await holder.register([_BookmarkDisco(), manager]);
    await manager.isSupported();
    for (final id in ['old', 'current']) {
      await manager.onXmppEvent(
        PubSubRetractEvent(from: owner, node: bookmarksXmlns, id: id),
      );
      expect(manager.bookmarks, id == 'old' ? [saved] : isEmpty);
    }
    expect(holder.sentEvents, hasLength(1));
  });

  test(
    'failed fetch keeps cached bookmarks, confirmed absence clears them',
    () async {
      final holder = TestingManagerHolder();
      final manager = BookmarksManager();
      final pubsub = _LegacyPubSub();
      await holder.register([_BookmarkDisco(), pubsub, manager]);
      manager.seedCache([saved]);
      expect((await manager.fetch()).isType<PubSubError>(), isTrue);
      expect(manager.bookmarks, [saved]);
      pubsub.failure = ItemNotFoundError();
      await manager.fetch(notify: false);
      expect(manager.bookmarks, isEmpty);
      expect(holder.sentEvents.whereType<BookmarksUpdatedEvent>(), isEmpty);
      await manager.fetch();
      expect(
        holder.sentEvents.whereType<BookmarksUpdatedEvent>(),
        hasLength(1),
      );
    },
  );

  test(
    'rejected legacy writes never become visible or contaminate the next write',
    () async {
      final holder = TestingManagerHolder();
      final manager = BookmarksManager();
      final pubsub = _LegacyPubSub();
      await holder.register([_BookmarkDisco(), pubsub, manager]);
      manager.seedCache([saved]);
      await manager.publish(const ConferenceBookmark(jid: 'failed@test'));
      await manager.retract(saved.jid);
      expect(manager.bookmarks, [saved]);
      expect(holder.sentEvents.whereType<BookmarksUpdatedEvent>(), isEmpty);
      pubsub.reject = false;
      await manager.publish(const ConferenceBookmark(jid: 'added@test'));
      expect(manager.bookmarks.map((b) => b.jid), ['saved@test', 'added@test']);
      expect(
        holder.sentEvents.whereType<BookmarksUpdatedEvent>(),
        hasLength(1),
      );
    },
  );

  group('ConferenceBookmark native XML', () {
    test('round-trips fields', () {
      const original = ConferenceBookmark(
        jid: 'room@conference.example.org',
        name: 'Room',
        nick: 'alice',
        password: 's3cret',
        autoJoin: true,
      );
      final xml = original.toNativeXml();
      expect(xml.attributes['xmlns'], bookmarks2Xmlns);
      expect(xml.attributes['autojoin'], 'true');
      expect(xml.attributes['name'], 'Room');

      final parsed = ConferenceBookmark.fromNativeItem(
        'room@conference.example.org',
        xml,
      );
      expect(parsed, isNotNull);
      expect(parsed!.jid, 'room@conference.example.org');
      expect(parsed.name, 'Room');
      expect(parsed.nick, 'alice');
      expect(parsed.password, 's3cret');
      expect(parsed.autoJoin, isTrue);
    });

    test('preserves extension children', () {
      final original = ConferenceBookmark(
        jid: 'room@conference.example.org',
        extensions: [
          XMLNode(tag: 'foo', attributes: {'xmlns': 'urn:ex'}),
        ],
      );
      final parsed = ConferenceBookmark.fromNativeItem(
        'room@conference.example.org',
        original.toNativeXml(),
      );
      expect(parsed!.extensions, hasLength(1));
      expect(parsed.extensions.single.tag, 'foo');
    });
  });

  group('ConferenceBookmark legacy XML', () {
    test('round-trips via storage conference', () {
      const original = ConferenceBookmark(
        jid: 'room@conference.example.org',
        name: 'Room',
        nick: 'bob',
        autoJoin: true,
      );
      final parsed = ConferenceBookmark.fromLegacyConference(
        original.toLegacyXml(),
      );
      expect(parsed!.jid, 'room@conference.example.org');
      expect(parsed.name, 'Room');
      expect(parsed.nick, 'bob');
      expect(parsed.autoJoin, isTrue);
    });
  });
}
