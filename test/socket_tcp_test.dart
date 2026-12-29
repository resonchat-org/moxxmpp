import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';
import 'package:moxxmpp/socket_tcp.dart';

/// Keep read EOF and completion of the write side independently controllable.
class _Socket extends Stream<Uint8List> implements SecureSocket {
  final input = StreamController<Uint8List>();
  final output = Completer<void>();
  bool destroyed = false;

  @override
  void destroy() => destroyed = true;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => input.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  Future<void> get done => output.future;

  @override
  Future<void> close() => done;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _Socket socket;
  late TCPSocketWrapper tcp;
  late List<XmppSocketEvent> events;

  setUp(() async {
    socket = _Socket();
    tcp = TCPSocketWrapper(
      false,
      connectSocket: (_, _, {timeout}) async => socket,
      secureSocket: (_, {host, supportedProtocols, onBadCertificate}) async =>
          socket,
    );
    events = [];
    final sub = tcp.getEventStream().listen(events.add);
    addTearDown(sub.cancel);
    addTearDown(tcp.destroy);
    await tcp.connect('example.org');
  });

  test('close invalidates a pending dial and rejects further writes', () async {
    final pending = Completer<Socket>();
    final wrapper = TCPSocketWrapper(
      false,
      connectSocket: (_, _, {timeout}) => pending.future,
    );
    final connecting = wrapper.connect(
      'example.org',
      host: 'example.org',
      port: 5222,
    );
    wrapper.close();
    final late = _Socket();
    pending.complete(late);
    expect(await connecting, isFalse);
    expect(late.destroyed, isTrue);
    expect(late.input.hasListener, isFalse);
    expect(wrapper.write('late'), isFalse);
    tcp.close();
    expect(tcp.write('closed'), isFalse);
  });

  test('TCP chunks can split UTF-8 anywhere in a stanza', () async {
    const xml = '<message><body>中文 🌍 &amp; é</body></message>';
    final received = <String>[];
    final sub = tcp.getDataStream().listen(received.add);
    addTearDown(sub.cancel);
    for (final byte in utf8.encode(xml)) {
      socket.input.add(Uint8List.fromList([byte]));
    }
    await pumpEventQueue();
    expect(received.join(), xml);
    expect(events, isEmpty);
  });

  test('read EOF ends the session even before the write sink closes', () async {
    await socket.input.close();
    await pumpEventQueue();
    expect((events.single as XmppSocketClosureEvent).expected, isFalse);
    socket.output.complete();
    await pumpEventQueue();
    expect(events, hasLength(1));
  });

  test(
    'a delayed close from an old socket cannot disconnect a new one',
    () async {
      final old = socket;
      tcp.close();
      socket = _Socket();
      await tcp.connect('example.org');
      old.output.complete();
      await pumpEventQueue();
      expect(
        events.whereType<XmppSocketClosureEvent>().where((e) => !e.expected),
        isEmpty,
      );
    },
  );

  test('STARTTLS does not suppress a subsequent remote close', () async {
    final plain = socket;
    socket = _Socket();
    expect(await tcp.secure('example.org'), isTrue);
    expect(plain.input.hasListener, isTrue);
    socket.output.complete();
    await pumpEventQueue();
    expect((events.single as XmppSocketClosureEvent).expected, isFalse);
  });

  test('a socket error reported by both streams is delivered once', () async {
    const error = SocketException('closed');
    socket.input.addError(error);
    socket.output.completeError(error);
    await socket.input.close();
    await pumpEventQueue();
    expect((events.single as XmppSocketErrorEvent).error, same(error));
  });
}
