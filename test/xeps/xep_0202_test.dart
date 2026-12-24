import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';

void main() {
  test('time offsets support fractional hours and reject malformed values', () {
    for (final m in [-720, -210, -30, 0, 345, 840]) {
      final duration = Duration(minutes: m);
      expect(parseOffset(formatOffset(duration)), duration);
    }
    expect(parseOffset('Z'), Duration.zero);
    for (final raw in ['14:00', '+14:01', '-03:60', '+8:30', '-99:00', null]) {
      expect(parseOffset(raw), isNull);
    }
  });
  test('entity time addresses a full resource and returns UTC and offset', () {
    final request = entityTimeRequest('a@test/desk');
    expect(request.stanza.to, 'a@test/desk');
    expect(request.stanza.firstTag('time')!.xmlns, 'urn:xmpp:time');
    final now = DateTime.utc(2026);
    final time = entityTimePayload(now);
    expect(time.firstTag('utc')!.innerText(), now.toIso8601String());
    expect(
      entityTimeOffset(Stanza.iq(type: 'result', children: [time])),
      Duration.zero,
    );
    expect(
      entityTimeOffset(Stanza.iq(type: 'error', children: [time])),
      isNull,
    );
  });
}
