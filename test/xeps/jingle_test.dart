// SPDX-License-Identifier: GPL-3.0-or-later

import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';

void main() {
  const sdp =
      'v=0\r\n'
      'm=audio 9 UDP/TLS/RTP/SAVPF 111 0\r\n'
      'a=mid:audio\r\na=ice-ufrag:abc\r\na=ice-pwd:password\r\n'
      'a=fingerprint:sha-256 AA:BB\r\na=setup:actpass\r\n'
      'a=rtpmap:111 opus/48000/2\r\na=fmtp:111 minptime=10;useinbandfec=1\r\n'
      'a=rtcp-fb:111 transport-cc\r\na=rtpmap:0 PCMU/8000\r\n'
      'a=extmap:1 urn:ietf:params:rtp-hdrext:ssrc-audio-level\r\n'
      'a=ssrc:42 cname:audio\r\n'
      'a=candidate:1 1 udp 123 192.0.2.1 4300 typ host generation 0\r\n';
  test('audio payloads and transport survive the XML wire', () {
    final node = XMLNode.xmlns(
      tag: 'jingle',
      xmlns: jingleNs,
      children: JingleSdp.encode(sdp),
    );
    final result = JingleSdp.decode(XMLNode.fromString(node.toXml()));
    for (final line in sdp.trim().split('\r\n')) {
      expect(result, contains('$line\r\n'));
    }
  });
  test('rejects a second media section and SDP line injection', () {
    final nodes = JingleSdp.encode(sdp);
    expect(
      () => JingleSdp.decode(
        XMLNode(tag: 'jingle', children: [...nodes, nodes.first]),
      ),
      throwsStateError,
    );
    nodes.first.firstTag('transport')!.attributes['pwd'] =
        'abc\r\na=setup:passive';
    expect(
      () => JingleSdp.decode(XMLNode(tag: 'jingle', children: nodes)),
      throwsFormatException,
    );
  });
  test(
    'ICE restart preserves the negotiated identity and replaces old candidates',
    () {
      final transport = XMLNode.xmlns(
        tag: 'transport',
        xmlns: iceNs,
        attributes: {'ufrag': 'next', 'pwd': 'newpwd'},
        children: [XMLNode(tag: 'fingerprint', text: 'invalid')],
      );
      final updated = JingleSdp.restart(sdp, transport, setup: 'active');
      expect(updated, contains('a=ice-ufrag:next\r\na=ice-pwd:newpwd'));
      expect(
        updated,
        contains('a=fingerprint:sha-256 AA:BB\r\na=setup:active'),
      );
      expect(updated, isNot(contains('candidate:')));
      transport.attributes['pwd'] = 'bad\r\na=setup:passive';
      expect(
        () => JingleSdp.restart(sdp, transport, setup: 'active'),
        throwsFormatException,
      );
    },
  );

  test('trickled relay and TCP candidates round trip', () {
    for (final c in [
      'candidate:1 1 udp 12 192.0.2.2 444 typ relay raddr 192.0.2.3 rport 34 generation 0',
      'candidate:2 1 tcp 30 2001:db8::1 9 typ host tcptype active generation 0',
    ]) {
      expect(JingleSdp.candidateLine(JingleSdp.candidate(c)), c);
    }
  });
  test(
    'service discovery distinguishes denial, timeout and missing support',
    () {
      XMLNode error(String reason) =>
          XMLNode.fromString("<iq type='error'><error><$reason/></error></iq>");
      expect(
        iceDiscoveryFailure(error('forbidden')),
        IceDiscoveryFailure.authentication,
      );
      expect(
        iceDiscoveryFailure(error('not-authorized')),
        IceDiscoveryFailure.authentication,
      );
      expect(iceDiscoveryFailure(null), IceDiscoveryFailure.unavailable);
      expect(
        iceDiscoveryFailure(error('feature-not-implemented')),
        IceDiscoveryFailure.unsupported,
      );
      expect(
        iceDiscoveryFailure(XMLNode.fromString("<iq type='result'/>")),
        isNull,
      );
    },
  );
  test('disabled and delayed messages never reach the call service', () async {
    var enabled = false;
    var count = 0;
    final manager = JingleManager(() => enabled, (from, node) {
      count++;
      return true;
    });
    Future<void> invite(bool delayed) async {
      final stanza = Stanza.message(
        type: 'chat',
        from: 'a@example.org/phone',
        children: [
          XMLNode.xmlns(tag: 'propose', xmlns: jmiNs),
          if (delayed) XMLNode.xmlns(tag: 'delay', xmlns: 'urn:xmpp:delay'),
        ],
      );
      await manager.getIncomingStanzaHandlers().first.callback(
        stanza,
        StanzaHandlerData(
          false,
          false,
          stanza,
          TypedMap<StanzaHandlerExtension>(),
        ),
      );
    }

    expect(manager.getDiscoFeatures(), isEmpty);
    await invite(false);
    expect(await manager.iceServers(), isEmpty);
    enabled = true;
    expect(manager.getDiscoFeatures(), contains(jmiNs));
    await invite(true);
    expect(count, 0);
    await invite(false);
    expect(count, 1);
  });
}
