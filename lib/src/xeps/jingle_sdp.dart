// SPDX-License-Identifier: GPL-3.0-or-later

part of 'jingle.dart';

/// One bundled audio m-line. Never interpolate XML line breaks into SDP.
class JingleSdp {
  static String _safe(String value) {
    if (value.isEmpty || value.contains(RegExp(r'[\r\n\x00]'))) {
      throw const FormatException('Invalid SDP field');
    }
    return value;
  }

  static XMLNode candidate(String value) {
    final fields = value.substring(value.indexOf(':') + 1).split(' ');
    if (fields.length < 8 || fields[6] != 'typ') {
      throw const FormatException('ICE candidate');
    }
    const keys = {
      'raddr': 'rel-addr',
      'rport': 'rel-port',
      'generation': 'generation',
      'tcptype': 'tcptype',
    };
    return XMLNode(
      tag: 'candidate',
      attributes: {
        'id': fields.join().hashCode.toRadixString(16),
        'foundation': fields[0],
        'component': fields[1],
        'protocol': fields[2].toLowerCase(),
        'priority': fields[3],
        'ip': fields[4],
        'port': fields[5],
        'type': fields[7],
        'generation': '0',
        'network': '0',
        for (var i = 8; i + 1 < fields.length; i += 2)
          if (keys.containsKey(fields[i])) keys[fields[i]]!: fields[i + 1],
      },
    );
  }

  static String candidateLine(XMLNode node) {
    final a = node.attributes;
    final parts = [
      for (final key in [
        'foundation',
        'component',
        'protocol',
        'priority',
        'ip',
        'port',
      ])
        a[key] as String,
      'typ',
      a['type'] as String,
      if (a['rel-addr'] != null) ...['raddr', a['rel-addr'] as String],
      if (a['rel-port'] != null) ...['rport', a['rel-port'] as String],
      if (a['tcptype'] != null) ...['tcptype', a['tcptype'] as String],
      'generation',
      a['generation'] as String? ?? '0',
    ];
    return _safe('candidate:${parts.join(" ")}');
  }

  static List<XMLNode> encode(String sdp) {
    final lines = sdp.split(RegExp(r'\r?\n'));
    Iterable<String> all(String prefix) => lines
        .where((s) => s.startsWith(prefix))
        .map((s) => s.substring(prefix.length));
    String one(String key) => all('a=$key:').first;
    final mid = one('mid');
    final fp = one('fingerprint').split(' ');
    final payloads = <XMLNode>[];
    for (final mapping in all('a=rtpmap:')) {
      final p = mapping.split(RegExp('[ /]'));
      final params = all('a=fmtp:${p.first} ').expand((v) => v.split(';'));
      payloads.add(
        XMLNode(
          tag: 'payload-type',
          attributes: {
            'id': p.first,
            'name': p[1],
            'clockrate': p[2],
            if (p.length > 3) 'channels': p[3],
          },
          children: [
            for (final pair in params)
              XMLNode(
                tag: 'parameter',
                attributes: {
                  'name': pair.contains('=')
                      ? pair.split('=').first.trim()
                      : '',
                  'value': pair.substring(pair.indexOf('=') + 1).trim(),
                },
              ),
            for (final fb in all('a=rtcp-fb:${p.first} '))
              XMLNode.xmlns(
                tag: 'rtcp-fb',
                xmlns: _feedback,
                attributes: {
                  'type': fb.split(' ').first,
                  if (fb.contains(' ')) 'subtype': fb.split(' ').last,
                },
              ),
          ],
        ),
      );
    }
    final sources = <String, List<XMLNode>>{};
    for (final source in all('a=ssrc:')) {
      final i = source.indexOf(' ');
      final j = source.indexOf(':');
      if (i < 0 || j < i) continue;
      (sources[source.substring(0, i)] ??= []).add(
        XMLNode(
          tag: 'parameter',
          attributes: {
            'name': source.substring(i + 1, j),
            'value': source.substring(j + 1),
          },
        ),
      );
    }
    return [
      XMLNode(
        tag: 'content',
        attributes: {'name': mid, 'creator': 'initiator', 'senders': 'both'},
        children: [
          XMLNode.xmlns(
            tag: 'description',
            xmlns: rtpNs,
            attributes: {'media': 'audio'},
            children: [
              ...payloads,
              XMLNode(tag: 'rtcp-mux'),
              for (final ext in all('a=extmap:'))
                XMLNode.xmlns(
                  tag: 'rtp-hdrext',
                  xmlns: _headers,
                  attributes: {
                    'id': ext.split(' ').first.split('/').first,
                    'uri': ext.split(' ')[1],
                  },
                ),
              for (final entry in sources.entries)
                XMLNode.xmlns(
                  tag: 'source',
                  xmlns: _ssma,
                  attributes: {'ssrc': entry.key},
                  children: entry.value,
                ),
            ],
          ),
          XMLNode.xmlns(
            tag: 'transport',
            xmlns: iceNs,
            attributes: {'ufrag': one('ice-ufrag'), 'pwd': one('ice-pwd')},
            children: [
              XMLNode.xmlns(
                tag: 'fingerprint',
                xmlns: dtlsNs,
                attributes: {'hash': fp.first, 'setup': one('setup')},
                text: fp.last,
              ),
              for (final c in all('a=candidate:')) candidate('candidate:$c'),
            ],
          ),
        ],
      ),
      XMLNode.xmlns(
        tag: 'group',
        xmlns: _group,
        attributes: {'semantics': 'BUNDLE'},
        children: [
          XMLNode(tag: 'content', attributes: {'name': mid}),
        ],
      ),
    ];
  }

  /// Reuse the negotiated media and fingerprint. A transport update may
  /// replace ICE credentials only, never codec or identity information.
  static String restart(
    String previous,
    XMLNode transport, {
    required String setup,
  }) {
    final user = _safe(transport.attributes['ufrag'] as String);
    final password = _safe(transport.attributes['pwd'] as String);
    if (!const ['actpass', 'active', 'passive'].contains(setup)) {
      throw const FormatException('Invalid DTLS role');
    }
    final lines = <String>[];
    for (final line in previous.split('\r\n')) {
      if (line.startsWith('a=candidate:') || line == 'a=end-of-candidates') {
        continue;
      }
      if (line.startsWith('o=')) {
        final fields = line.split(' ');
        fields[2] = (int.parse(fields[2]) + 1).toString();
        lines.add(fields.join(' '));
      } else if (line.startsWith('a=ice-ufrag:')) {
        lines.add('a=ice-ufrag:$user');
      } else if (line.startsWith('a=ice-pwd:')) {
        lines.add('a=ice-pwd:$password');
      } else if (line.startsWith('a=setup:')) {
        lines.add('a=setup:$setup');
      } else {
        lines.add(line);
      }
    }
    return lines.join('\r\n');
  }

  static String decode(XMLNode jingle) {
    final content = jingle.findTags('content').single;
    final desc = content.firstTag('description', xmlns: rtpNs)!;
    final transport = content.firstTag('transport', xmlns: iceNs)!;
    final fp = transport.firstTag('fingerprint', xmlns: dtlsNs)!;
    final mid = content.attributes['name'] as String;
    final payloads = desc.findTags('payload-type');
    if (desc.attributes['media'] != 'audio' ||
        payloads.isEmpty ||
        !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(mid)) {
      throw const FormatException('Expected audio');
    }
    final lines = <String>[
      'v=0',
      'o=- 1 1 IN IP4 0.0.0.0',
      's=-',
      't=0 0',
      'a=group:BUNDLE $mid',
      'a=msid-semantic: WMS *',
      'm=audio 9 UDP/TLS/RTP/SAVPF ${payloads.map((p) => p.attributes["id"]).join(" ")}',
      'c=IN IP4 0.0.0.0',
      'a=rtcp:9 IN IP4 0.0.0.0',
      'a=ice-ufrag:${transport.attributes["ufrag"]}',
      'a=ice-pwd:${transport.attributes["pwd"]}',
      'a=ice-options:trickle',
      'a=fingerprint:${fp.attributes["hash"]} ${fp.innerText().trim()}',
      'a=setup:${fp.attributes["setup"]}',
      'a=mid:$mid',
      'a=sendrecv',
      'a=rtcp-mux',
      'a=msid:audio audio0',
    ];
    for (final p in payloads) {
      final a = p.attributes;
      final id = a['id'];
      lines.add(
        'a=rtpmap:$id ${a["name"]}/${a["clockrate"]}${a["channels"] == null ? "" : "/${a['channels']}"}',
      );
      final params = p.findTags('parameter').map((node) {
        final name = node.attributes['name'] ?? '';
        return '${name == "" ? "" : "$name="}${node.attributes["value"]}';
      });
      if (params.isNotEmpty) lines.add('a=fmtp:$id ${params.join(";")}');
      for (final fb in p.findTags('rtcp-fb')) {
        lines.add(
          'a=rtcp-fb:$id ${fb.attributes["type"]} ${fb.attributes["subtype"] ?? ""}'
              .trim(),
        );
      }
    }
    for (final ext in desc.findTags('rtp-hdrext')) {
      lines.add('a=extmap:${ext.attributes["id"]} ${ext.attributes["uri"]}');
    }
    for (final source in desc.findTags('source')) {
      for (final param in source.findTags('parameter')) {
        if (param.attributes['name'] == 'cname') {
          lines.add(
            'a=ssrc:${source.attributes["ssrc"]} cname:${param.attributes["value"]}',
          );
        }
      }
    }
    for (final c in transport.findTags('candidate')) {
      lines.add('a=${candidateLine(c)}');
    }
    return '${lines.map(_safe).join("\r\n")}\r\n';
  }
}
