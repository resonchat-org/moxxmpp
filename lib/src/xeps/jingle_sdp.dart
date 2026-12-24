// SPDX-License-Identifier: GPL-3.0-or-later

part of 'jingle.dart';

/// One or more bundled RTP m-lines encoded as Jingle content elements.
/// Never interpolate XML line breaks into SDP.
class JingleSdp {
  static final _token = RegExp(r'^\S+$');
  static final _mid = RegExp(r'^[a-zA-Z0-9_-]{1,16}$');
  static final _payloadId = RegExp(r'^[0-9]+$');
  static final _hash = RegExp(r'^[a-zA-Z0-9-]+$');

  static String _safe(String value) {
    if (value.isEmpty || value.contains(RegExp(r'[\r\n\x00]'))) {
      throw const FormatException('Invalid SDP field');
    }
    return value;
  }

  static String _tokenValue(Object? value, String field) {
    if (value is! String || !_token.hasMatch(value)) {
      throw FormatException('Invalid $field');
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

  static Iterable<String> _all(Iterable<String> lines, String prefix) => lines
      .where((s) => s.startsWith(prefix))
      .map((s) => s.substring(prefix.length));

  static String _one(Iterable<String> lines, String prefix) {
    final values = _all(lines, prefix);
    if (values.length != 1) {
      throw FormatException('Expected one $prefix line');
    }
    return values.single;
  }

  static XMLNode _description(
    String media,
    Iterable<String> lines,
    List<String> payloadIds,
  ) {
    final payloads = <XMLNode>[];
    for (final mapping in _all(lines, 'a=rtpmap:')) {
      final p = mapping.split(RegExp('[ /]'));
      if (p.length < 3) throw const FormatException('Invalid rtpmap');
      final id = p[0];
      payloadIds.add(id);
      final params = _all(lines, 'a=fmtp:$id ').expand((v) => v.split(';'));
      payloads.add(
        XMLNode(
          tag: 'payload-type',
          attributes: {
            'id': id,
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
                  'value': pair.contains('=')
                      ? pair.substring(pair.indexOf('=') + 1).trim()
                      : pair.trim(),
                },
              ),
            for (final fb in _all(lines, 'a=rtcp-fb:$id '))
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
    if (payloads.isEmpty) {
      throw const FormatException('SDP section has no payload types');
    }
    final sources = <String, List<XMLNode>>{};
    for (final source in _all(lines, 'a=ssrc:')) {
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
    return XMLNode.xmlns(
      tag: 'description',
      xmlns: rtpNs,
      attributes: {'media': media},
      children: [
        ...payloads,
        XMLNode(tag: 'rtcp-mux'),
        for (final ext in _all(lines, 'a=extmap:'))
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
    );
  }

  static List<XMLNode> encode(String sdp) {
    final blocks = <List<String>>[];
    var block = <String>[];
    for (final raw in sdp.split(RegExp(r'\r?\n'))) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('m=')) {
        if (block.isNotEmpty) blocks.add(block);
        block = [line];
      } else if (block.isNotEmpty) {
        block.add(line);
      }
    }
    if (block.isNotEmpty) blocks.add(block);
    if (blocks.isEmpty) throw const FormatException('SDP has no media');

    final parsed =
        <
          ({
            String mid,
            String media,
            List<String> lines,
            String ufrag,
            String pwd,
            List<String> fingerprint,
            String setup,
          })
        >[];
    final mids = <String>{};
    for (final lines in blocks) {
      final m = lines.first.substring(2).split(' ');
      if (m.length < 4 || (m[0] != 'audio' && m[0] != 'video')) {
        throw const FormatException('Unsupported media section');
      }
      final mid = _one(lines, 'a=mid:');
      if (!_mid.hasMatch(mid) || !mids.add(mid)) {
        throw const FormatException('Invalid or duplicate mid');
      }
      final ufrag = _one(lines, 'a=ice-ufrag:');
      final pwd = _one(lines, 'a=ice-pwd:');
      final fp = _one(lines, 'a=fingerprint:').split(' ');
      if (fp.length != 2) throw const FormatException('Invalid fingerprint');
      final setup = _one(lines, 'a=setup:');
      if (!const ['actpass', 'active', 'passive'].contains(setup)) {
        throw const FormatException('Invalid setup role');
      }
      parsed.add((
        mid: mid,
        media: m[0],
        lines: lines,
        ufrag: ufrag,
        pwd: pwd,
        fingerprint: fp,
        setup: setup,
      ));
    }

    final contents = <XMLNode>[];
    for (final section in parsed) {
      contents.add(
        XMLNode(
          tag: 'content',
          attributes: {
            'name': section.mid,
            'creator': 'initiator',
            'senders': 'both',
          },
          children: [
            _description(section.media, section.lines, <String>[]),
            XMLNode.xmlns(
              tag: 'transport',
              xmlns: iceNs,
              attributes: {'ufrag': section.ufrag, 'pwd': section.pwd},
              children: [
                XMLNode.xmlns(
                  tag: 'fingerprint',
                  xmlns: dtlsNs,
                  attributes: {
                    'hash': section.fingerprint.first,
                    'setup': section.setup,
                  },
                  text: section.fingerprint.last,
                ),
                for (final c in _all(section.lines, 'a=candidate:'))
                  candidate('candidate:$c'),
              ],
            ),
          ],
        ),
      );
    }
    contents.add(
      XMLNode.xmlns(
        tag: 'group',
        xmlns: _group,
        attributes: {'semantics': 'BUNDLE'},
        children: [
          for (final section in parsed)
            XMLNode(tag: 'content', attributes: {'name': section.mid}),
        ],
      ),
    );
    return contents;
  }

  /// Reuse the negotiated media and fingerprint. A transport update may
  /// replace ICE credentials only, never codec or identity information.
  static String restart(
    String previous,
    XMLNode transport, {
    required String setup,
  }) {
    final node = transport.tag == 'transport'
        ? transport
        : transport.firstTag('transport', xmlns: iceNs);
    if (node == null) throw const FormatException('Missing Jingle transport');
    final user = _tokenValue(node.attributes['ufrag'], 'ufrag');
    final password = _tokenValue(node.attributes['pwd'], 'pwd');
    return _restart(previous, {'*': (user, password)}, setup, applyAll: true);
  }

  /// Applies bundled transport-info content updates to the matching m-lines.
  /// A content without a name applies to the first m-line.
  static String restartAll(
    String previous,
    Iterable<XMLNode> contents, {
    required String setup,
  }) {
    final updates = <String, (String, String)>{};
    for (final content in contents) {
      final transport =
          content.firstTag('transport', xmlns: iceNs) ??
          content.firstTag('transport') ??
          (content.attributes.containsKey('ufrag') ? content : null);
      if (transport == null) {
        throw const FormatException('Missing Jingle transport');
      }
      final user = _tokenValue(transport.attributes['ufrag'], 'ufrag');
      final password = _tokenValue(transport.attributes['pwd'], 'pwd');
      final mid = content.attributes['name'];
      updates[mid is String && mid.isNotEmpty ? mid : ''] = (user, password);
    }
    if (updates.isEmpty) {
      throw const FormatException('Missing Jingle transport');
    }
    return _restart(previous, updates, setup, applyAll: false);
  }

  static String _restart(
    String previous,
    Map<String, (String, String)> updates,
    String setup, {
    required bool applyAll,
  }) {
    if (!const ['actpass', 'active', 'passive'].contains(setup)) {
      throw const FormatException('Invalid DTLS role');
    }
    final header = <String>[];
    final sections = <List<String>>[];
    for (final line in previous.split('\r\n')) {
      if (line.startsWith('m=')) {
        sections.add([line]);
      } else if (sections.isEmpty) {
        header.add(line);
      } else {
        sections.last.add(line);
      }
    }
    final out = <String>[];
    for (final line in header) {
      if (line.startsWith('o=')) {
        final fields = line.split(' ');
        final version = fields.length > 2 ? int.tryParse(fields[2]) : null;
        if (version != null) {
          fields[2] = (version + 1).toString();
          out.add(fields.join(' '));
          continue;
        }
      }
      out.add(line);
    }
    for (var index = 0; index < sections.length; index++) {
      final section = sections[index];
      final mid = section
          .where((l) => l.startsWith('a=mid:'))
          .map((l) => l.substring(6))
          .firstOrNull;
      final update = applyAll
          ? updates['*'] ?? updates[mid] ?? updates['']
          : (mid != null ? updates[mid] : (index == 0 ? updates[''] : null));
      for (final line in section) {
        if (update != null &&
            (line.startsWith('a=candidate:') ||
                line == 'a=end-of-candidates')) {
          continue;
        }
        if (update != null && line.startsWith('a=ice-ufrag:')) {
          out.add('a=ice-ufrag:${update.$1}');
        } else if (update != null && line.startsWith('a=ice-pwd:')) {
          out.add('a=ice-pwd:${update.$2}');
        } else if (update != null && line.startsWith('a=setup:')) {
          out.add('a=setup:$setup');
        } else {
          out.add(line);
        }
      }
    }
    return out.join('\r\n');
  }

  static String decode(XMLNode jingle) {
    final contents = jingle.findTags('content');
    if (contents.isEmpty) throw const FormatException('Missing content');
    final mids = <String>{};
    final mediaKinds = <String>{};
    final sections = <String>[];
    for (final content in contents) {
      final mid = content.attributes['name'];
      if (mid is! String || !_mid.hasMatch(mid)) {
        throw const FormatException('Invalid content name');
      }
      if (!mids.add(mid)) {
        throw StateError('Duplicate content name');
      }
      final descriptions = content.findTags('description', xmlns: rtpNs);
      if (descriptions.length != 1) {
        throw const FormatException('Expected one RTP description');
      }
      final desc = descriptions.single;
      final media = desc.attributes['media'];
      if (media is! String || (media != 'audio' && media != 'video')) {
        throw const FormatException('Expected audio or video');
      }
      if (!mediaKinds.add(media)) {
        throw const FormatException('Duplicate media description');
      }
      final payloads = desc.findTags('payload-type');
      if (payloads.isEmpty) throw const FormatException('No payloads');
      final payloadIds = <String>[];
      for (final p in payloads) {
        final a = p.attributes;
        final id = a['id'];
        final name = a['name'];
        final clockrate = a['clockrate'];
        final channels = a['channels'];
        if (id is! String ||
            !_payloadId.hasMatch(id) ||
            name is! String ||
            clockrate is! String ||
            (channels != null && channels is! String)) {
          throw const FormatException('Invalid payload-type');
        }
        _safe(name);
        _safe(clockrate);
        if (channels is String) _safe(channels);
        payloadIds.add(id);
      }
      final transport = content.firstTag('transport', xmlns: iceNs);
      if (transport == null) throw const FormatException('Missing transport');
      final ufrag = _tokenValue(transport.attributes['ufrag'], 'ufrag');
      final pwd = _tokenValue(transport.attributes['pwd'], 'pwd');
      final fingerprint = transport.firstTag('fingerprint', xmlns: dtlsNs);
      if (fingerprint == null) {
        throw const FormatException('Missing fingerprint');
      }
      final hash = fingerprint.attributes['hash'];
      final setup = fingerprint.attributes['setup'];
      final value = fingerprint.innerText().trim();
      if (hash is! String || !_hash.hasMatch(hash)) {
        throw const FormatException('Invalid fingerprint hash');
      }
      if (setup is! String ||
          !const ['actpass', 'active', 'passive'].contains(setup)) {
        throw const FormatException('Invalid setup role');
      }
      if (value.isEmpty || !_token.hasMatch(value)) {
        throw const FormatException('Invalid fingerprint');
      }
      sections.addAll([
        'm=$media 9 UDP/TLS/RTP/SAVPF ${payloadIds.join(" ")}',
        'c=IN IP4 0.0.0.0',
        'a=rtcp:9 IN IP4 0.0.0.0',
        'a=ice-ufrag:$ufrag',
        'a=ice-pwd:$pwd',
        'a=ice-options:trickle',
        'a=fingerprint:$hash $value',
        'a=setup:$setup',
        'a=mid:$mid',
        'a=sendrecv',
        'a=rtcp-mux',
        'a=msid:$media ${media}0',
      ]);
      for (final p in payloads) {
        final a = p.attributes;
        final id = a['id'];
        final name = a['name'];
        final clockrate = a['clockrate'];
        final channels = a['channels'];
        sections.add(
          'a=rtpmap:$id $name/$clockrate${channels == null ? "" : "/$channels"}',
        );
        final params = p.findTags('parameter').map((node) {
          final paramName = node.attributes['name'];
          final paramValue = node.attributes['value'];
          if (paramName is! String || paramValue is! String) {
            throw const FormatException('Invalid fmtp parameter');
          }
          _safe(paramValue);
          return '${paramName == "" ? "" : "$paramName="}$paramValue';
        }).toList();
        if (params.isNotEmpty) {
          sections.add('a=fmtp:$id ${params.join(";")}');
        }
        for (final fb in p.findTags('rtcp-fb')) {
          final type = fb.attributes['type'];
          final subtype = fb.attributes['subtype'];
          if (type is! String || (subtype != null && subtype is! String)) {
            throw const FormatException('Invalid rtcp-fb');
          }
          _safe(type);
          if (subtype is String) _safe(subtype);
          sections.add(
            'a=rtcp-fb:$id $type${subtype == null ? "" : " $subtype"}',
          );
        }
      }
      for (final ext in desc.findTags('rtp-hdrext')) {
        final id = ext.attributes['id'];
        final uri = ext.attributes['uri'];
        if (id is! String || uri is! String) {
          throw const FormatException('Invalid rtp-hdrext');
        }
        _safe(id);
        _safe(uri);
        sections.add('a=extmap:$id $uri');
      }
      for (final source in desc.findTags('source')) {
        final ssrc = source.attributes['ssrc'];
        if (ssrc is! String || !_payloadId.hasMatch(ssrc)) {
          throw const FormatException('Invalid source');
        }
        for (final param in source.findTags('parameter')) {
          final paramName = param.attributes['name'];
          final paramValue = param.attributes['value'];
          if (paramName is! String || paramValue is! String) {
            throw const FormatException('Invalid source parameter');
          }
          _safe(paramValue);
          sections.add('a=ssrc:$ssrc $paramName:$paramValue');
        }
      }
      for (final c in transport.findTags('candidate')) {
        sections.add('a=${candidateLine(c)}');
      }
    }
    final group = jingle.firstTag('group', xmlns: _group);
    final grouped = group
        ?.findTags('content')
        .map((node) => node.attributes['name'])
        .whereType<String>()
        .toList();
    final bundle = grouped == null || grouped.isEmpty
        ? mids.toList()
        : grouped.where(mids.contains).toList();
    return '${['v=0', 'o=- 1 1 IN IP4 0.0.0.0', 's=-', 't=0 0', 'a=group:BUNDLE ${bundle.join(" ")}', 'a=msid-semantic: WMS *', ...sections].map(_safe).join("\r\n")}\r\n';
  }
}
