import 'dart:async';

import 'package:test/test.dart';

import 'package:moxxmpp/src/parser.dart';

void main() {
  const header = '<stream:stream id="abc123">';
  const stanzas =
      '<presence/><message><body>A &amp; B &#x1F600;</body></message><iq/>';
  const xml = '$header$stanzas</stream:stream>';

  for (final chunks in [
    [xml],
    xml.split(''),
  ]) {
    test(
      'header, stanza order and close across ${chunks.length} chunks',
      () async {
        final stream = Stream.fromIterable(
          chunks,
        ).transform(XMPPStreamParser());
        final events = await stream
            .expand((batch) => batch)
            .toList()
            .timeout(const Duration(seconds: 2));
        expect((events.first as XMPPStreamHeader).attributes['id'], 'abc123');
        final nodes = events
            .skip(1)
            .cast<XMPPStreamElement>()
            .map((e) => e.node);
        expect(nodes.map((n) => n.tag), ['presence', 'message', 'iq']);
        expect(nodes.elementAt(1).firstTag('body')!.innerText(), 'A & B 😀');
      },
    );
  }

  test('reset drops a partial tag before the new stream header', () async {
    final parser = XMPPStreamParser();
    final input = StreamController<String>();
    final batches = StreamIterator(input.stream.transform(parser));
    addTearDown(batches.cancel);
    input.add('<stream:stream xmlns="jabber:client');
    expect(await batches.moveNext(), isTrue);
    expect(batches.current, isEmpty);

    parser.reset();
    input.add('$header<stream:features/>');
    expect(await batches.moveNext(), isTrue);
    expect(batches.current.first, isA<XMPPStreamHeader>());
    expect(
      (batches.current.last as XMPPStreamElement).node.tag,
      'stream:features',
    );
  });
}
