import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';
import 'package:moxxmpp/src/awaiter.dart';

const bareJid = 'user4@example.org';
JID account() => JID.fromString('$bareJid/mobile');

void main() {
  test('Test awaiting an awaited stanza with a from attribute', () async {
    final awaiter = StanzaAwaiter(account);

    // "Send" a stanza
    final future = awaiter.addPending('user1@server.example', 'abc123', 'iq');

    // Receive the wrong answer
    final result1 = await awaiter.onData(
      XMLNode.fromString(
        '<iq from="user3@server.example" id="abc123" type="result" />',
      ),
    );
    expect(result1, false);
    final result2 = await awaiter.onData(
      XMLNode.fromString(
        '<iq from="user1@server.example" id="lol" type="result" />',
      ),
    );
    expect(result2, false);

    // Receive the correct answer
    final stanza = XMLNode.fromString(
      '<iq from="user1@server.example" id="abc123" type="result" />',
    );
    final result3 = await awaiter.onData(stanza);
    expect(result3, true);
    expect(await future, stanza);
  });

  test('Test awaiting an awaited stanza without a from attribute', () async {
    final awaiter = StanzaAwaiter(account);

    // "Send" a stanza
    final future = awaiter.addPending(null, 'abc123', 'iq');

    // Receive the wrong answer
    final result1 = await awaiter.onData(
      XMLNode.fromString('<iq id="lol" type="result" />'),
    );
    expect(result1, false);

    expect(await awaiter.onData(Stanza.message(id: 'abc123')), isFalse);
    final stanza = XMLNode.fromString('<iq id="abc123" type="result" />');
    final result2 = await awaiter.onData(stanza);
    expect(result2, true);
    expect(await future, stanza);
    expect(await awaiter.onData(stanza), isFalse);
  });

  test(
    'an IQ request with the same id cannot consume or bypass a pending IQ',
    () async {
      final awaiter = StanzaAwaiter(account);
      final pending = awaiter.addPending(null, 'abc', 'iq');
      for (final type in ['get', 'set']) {
        final request = Stanza.iq(id: 'abc', type: type);
        expect(await awaiter.isAwaited(request), (false, false));
        expect(await awaiter.onData(request), isFalse);
      }
      final error = Stanza.iq(id: 'abc', type: 'error');
      expect(await awaiter.isAwaited(error), (true, true));
      expect(await awaiter.onData(error), isTrue);
      expect(await pending, error);
    },
  );

  test('a full-JID request is specific to the addressed resource', () async {
    final awaiter = StanzaAwaiter(account);
    const peer = 'bob@example.org';
    final pending = awaiter.addPending('$peer/mobile', 'abc', 'iq');
    final wrong = Stanza.iq(from: '$peer/web', id: 'abc', type: 'result');
    expect(await awaiter.isAwaited(wrong), (false, false));
    expect(await awaiter.onData(wrong), isFalse);
    final reply = wrong.copyWith(from: '$peer/mobile');
    expect(await awaiter.onData(reply), isTrue);
    expect(await pending, reply);
  });

  test('server IQs accept only the server and this bound account', () async {
    final awaiter = StanzaAwaiter(account);
    for (final target in [null, 'example.org', bareJid]) {
      for (final origin in [null, 'example.org', bareJid, '$bareJid/mobile']) {
        final pending = awaiter.addPending(target, 'id', 'iq');
        final reply = Stanza.iq(type: 'result', id: 'id', from: origin);
        final other = reply.copyWith(from: '$bareJid/desktop');
        expect(await awaiter.isAwaited(other), (false, false));
        expect(await awaiter.onData(other), isFalse);
        expect(
          await awaiter.onData(reply),
          isTrue,
          reason: '$target -> $origin',
        );
        expect(await pending, reply);
      }
    }
  });

  test('a MUC occupant cannot answer an IQ addressed to the room', () async {
    final awaiter = StanzaAwaiter(account);
    const room = 'room@muc.example';
    final future = awaiter.addPending(room, 'cfg1', 'iq');
    final reply = Stanza.iq(from: room, id: 'cfg1', type: 'result');
    expect(
      await awaiter.onData(reply.copyWith(from: '$room/owner-nick')),
      isFalse,
    );
    expect(await awaiter.onData(reply), isTrue);
    expect(await future, reply);
  });

  test('duplicate request ids cannot strand the first caller', () async {
    final awaiter = StanzaAwaiter(account);
    final original = awaiter.addPending(null, 'abc', 'iq');
    expect(() => awaiter.addPending(null, 'abc', 'iq'), throwsStateError);
    final other = awaiter.addPending('peer@example.org', 'abc', 'iq');
    final first = Stanza.iq(id: 'abc', type: 'result');
    final second = first.copyWith(from: 'peer@example.org');
    await awaiter.onData(second);
    await awaiter.onData(first);
    expect(await original, first);
    expect(await other, second);
  });
}
