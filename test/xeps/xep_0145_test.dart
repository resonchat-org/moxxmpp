import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';
import '../helpers/manager.dart';

void main() {
  final alice = JID.fromString('alice@test/mobile');
  final bob = JID.fromString('bob@test');
  late AnnotationsManager manager;
  late TestingManagerHolder holder;
  Map<String, String> snapshot() =>
      (holder.sentEvents.last as AnnotationsUpdatedEvent).notes;
  late XMLNode storage;
  late int writes;
  late int reads;
  var refuse = false;
  setUp(() async {
    storage = XMLNode.fromString("""
      <storage xmlns='storage:rosternotes'>
        <note jid='alice@test' cdate='2020-01-01T00:00:00Z'>old</note>
        <note jid='bob@test'>keep</note>
      </storage>""");
    writes = reads = 0;
    refuse = false;
    manager = AnnotationsManager();
    holder = TestingManagerHolder(
      sendStanza: (request) async {
        expect(request.shouldEncrypt, isFalse);
        final iq = request.stanza;
        expect(iq.to, isNull);
        final data = iq
            .firstTag('query', xmlns: 'jabber:iq:private')!
            .firstTag('storage', xmlns: 'storage:rosternotes')!;
        if (iq.type == 'get') {
          reads++;
          return Stanza.iq(
            type: 'result',
            children: [
              XMLNode.xmlns(
                tag: 'query',
                xmlns: 'jabber:iq:private',
                children: [storage],
              ),
            ],
          );
        }
        expect(iq.type, 'set');
        if (refuse) return Stanza.iq(type: 'error');
        writes++;
        storage = XMLNode.fromString(data.toXml());
        return Stanza.iq(type: 'result');
      },
    );
    await holder.register([manager]);
  });

  test('concurrent lookups share a document until an explicit fetch', () async {
    await manager.onXmppEvent(StreamNegotiationsDoneEvent(false));
    expect(reads, 0);
    expect(await Future.wait([manager.load(alice), manager.load(bob)]), [
      'old',
      'keep',
    ]);
    expect(reads, 1);
    expect(snapshot(), {'alice@test': 'old', 'bob@test': 'keep'});
    storage = XMLNode.fromString("<storage xmlns='storage:rosternotes'/>");
    expect(await manager.fetch(), isEmpty);
    expect(await manager.load(alice), isEmpty);
    expect(snapshot(), isEmpty);
    expect(reads, 2);
  });

  test('preserves other annotations and creation time across edits', () async {
    expect(await manager.load(alice), 'old');
    await manager.update(alice, (_) => '<&>\nsecond line');
    expect(await manager.load(alice), '<&>\nsecond line');
    final attrs = storage.children.last.attributes;
    expect(attrs['jid'], 'alice@test');
    expect(attrs['cdate'], '2020-01-01T00:00:00Z');
    expect(DateTime.parse(attrs['mdate'] as String).isUtc, isTrue);
    await manager.update(alice, (_) => '');
    expect(snapshot(), {'bob@test': 'keep'});
    expect(await manager.load(alice), isEmpty);
    expect(storage.children, hasLength(1));
    expect(await manager.load(bob), 'keep');
  });

  test(
    'serializes changes, preserves new contacts and skips unchanged writes',
    () async {
      final carol = JID.fromString('carol@test');
      await Future.wait([
        manager.update(alice, (_) => 'one'),
        manager.update(carol, (_) => 'two'),
      ]);
      await manager.update(alice, (value) => value);
      expect(writes, 2);
      expect(await manager.load(alice), 'one');
      expect(await manager.load(carol), 'two');
    },
  );

  test(
    'never overwrites an unreadable document or reports rejected edits as saved',
    () async {
      refuse = true;
      await expectLater(manager.update(alice, (_) => 'new'), throwsStateError);
      expect(snapshot()['alice@test'], 'old');
      expect(await manager.load(alice), 'old');
      refuse = false;
      storage = XMLNode(tag: 'invalid');
      await expectLater(
        manager.update(alice, (_) => 'new'),
        throwsFormatException,
      );
      expect(writes, 0);
    },
  );
}
