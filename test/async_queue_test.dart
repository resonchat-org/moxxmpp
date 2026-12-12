import 'dart:async';

import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';
import 'package:moxxmpp/src/awaiter.dart';
import 'package:moxxmpp/src/parser.dart';
import 'package:moxxmpp/src/util/incoming_queue.dart';
import 'package:moxxmpp/src/util/queue.dart';

void main() {
  StanzaQueueEntry message(String id) =>
      StanzaQueueEntry(StanzaDetails(Stanza.message(id: id)), null);

  test(
    'offline sends pause again if connectivity drops during a flush',
    () async {
      var online = false;
      final sent = <String>[];
      final queue = AsyncStanzaQueue((entry) async {
        sent.add(entry.details.stanza.id!);
        online = false;
      }, () async => online);
      await queue.enqueueStanza(message('1'));
      await queue.enqueueStanza(message('2'));
      expect(sent, isEmpty);
      expect(queue.queue, hasLength(2));
      online = true;
      await queue.restart();
      await pumpEventQueue();
      expect(sent, ['1']);
      expect(queue.queue, hasLength(1));
      online = true;
      await queue.restart();
      await pumpEventQueue();
      expect(sent, ['1', '2']);
      expect(queue.queue, isEmpty);
    },
  );

  test(
    'enqueue and restart cannot overtake a message waiting for encryption',
    () async {
      final release = Completer<void>();
      final sent = <String>[];
      final queue = AsyncStanzaQueue((entry) async {
        if (entry.details.stanza.id == '1') await release.future;
        sent.add(entry.details.stanza.id!);
      }, () async => true);
      await queue.enqueueStanza(message('1'));
      await queue.enqueueStanza(message('2'));
      await queue.restart();
      await pumpEventQueue();
      expect(sent, isEmpty);
      release.complete();
      await pumpEventQueue();
      expect(sent, ['1', '2']);
    },
  );

  test(
    'a key lookup IQ can run while encryption waits for its response',
    () async {
      final ready = Completer<void>();
      final sent = <String>[];
      final queue = AsyncStanzaQueue((entry) async {
        final tag = entry.details.stanza.tag;
        if (tag == 'message') await ready.future;
        sent.add(tag);
        if (tag == 'iq') ready.complete();
      }, () async => true);
      await queue.enqueueStanza(message('1'));
      await queue.enqueueStanza(
        StanzaQueueEntry(StanzaDetails(Stanza.iq(type: 'get')), null),
      );
      await pumpEventQueue();
      expect(sent, ['iq', 'message']);
    },
  );

  test('only matching replies bypass an active incoming handler', () async {
    final waiters = StanzaAwaiter(() => JID.fromString('alice@example.org'));
    final reply = waiters.addPending(null, 'lookup', 'iq');
    final received = <String>[];
    final queue = IncomingStanzaQueue((event) async {
      final node = (event as XMPPStreamElement).node;
      final id = node.attributes['id']! as String;
      if (id == 'first') await reply;
      received.add(id);
      await waiters.onData(node);
    }, waiters);
    await queue.addStanza([
      XMPPStreamElement(Stanza.message(id: 'first')),
      XMPPStreamElement(Stanza.message(id: 'second')),
    ]);
    await queue.addStanza([
      XMPPStreamElement(Stanza.iq(id: 'lookup', type: 'result')),
    ]);
    await pumpEventQueue();
    expect(received, ['lookup', 'first', 'second']);
  });

  test('incoming callback failure cannot stall the following stanza', () async {
    final received = <String>[];
    final queue = IncomingStanzaQueue((event) async {
      final node = (event as XMPPStreamElement).node;
      if (node.tag == 'bad') throw const FormatException('bad stanza');
      received.add(node.tag);
    }, StanzaAwaiter(() => JID.fromString('alice@example.org')));
    await queue.addStanza([
      XMPPStreamElement(XMLNode(tag: 'bad')),
      XMPPStreamElement(Stanza.message()),
    ]);
    await pumpEventQueue();
    expect(received, ['message']);
  });
}
