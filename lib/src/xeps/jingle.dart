// SPDX-License-Identifier: GPL-3.0-or-later

import 'dart:async';

import 'package:moxxmpp/src/managers/base.dart';
import 'package:moxxmpp/src/managers/data.dart';
import 'package:moxxmpp/src/managers/handlers.dart';
import 'package:moxxmpp/src/stanza.dart';
import 'package:moxxmpp/src/stringxml.dart';
import 'package:moxxmpp/src/xeps/xep_0313.dart';

part 'jingle_sdp.dart';

// The spelling "dlts" is part of the Conversations wire format.
const omemoDtlsNs =
    'http://gultsch.de/xmpp/drafts/omemo/dlts-srtp-verification';
const jingleNs = 'urn:xmpp:jingle:1';
const jmiNs = 'urn:xmpp:jingle-message:0';
const rtpNs = 'urn:xmpp:jingle:apps:rtp:1';
const rtpAudioNs = 'urn:xmpp:jingle:apps:rtp:audio';
const rtpVideoNs = 'urn:xmpp:jingle:apps:rtp:video';
const rtpInfoNs = 'urn:xmpp:jingle:apps:rtp:info:1';
const iceNs = 'urn:xmpp:jingle:transports:ice-udp:1';
const dtlsNs = 'urn:xmpp:jingle:apps:dtls:0';
const _ext = 'urn:xmpp:extdisco:2';
const _group = 'urn:xmpp:jingle:apps:grouping:0';
const _feedback = 'urn:xmpp:jingle:apps:rtp:rtcp-fb:0';
const _headers = 'urn:xmpp:jingle:apps:rtp:rtp-hdrext:0';
const _ssma = 'urn:xmpp:jingle:apps:rtp:ssma:0';

/// XEP-0167 ringing indication for a session-info action.
XMLNode jingleRinging() => XMLNode.xmlns(tag: 'ringing', xmlns: rtpInfoNs);

/// XEP-0176 transport update carrying only ICE credentials and candidates.
XMLNode jingleTransportInfo(
  XMLNode content, {
  List<XMLNode> candidates = const [],
}) {
  final transport = content.firstTag('transport');
  if (transport == null) {
    throw const FormatException('Missing Jingle transport');
  }
  return XMLNode(
    tag: 'content',
    attributes: content.attributes,
    children: [
      XMLNode(
        tag: 'transport',
        attributes: transport.attributes,
        children: candidates,
      ),
    ],
  );
}

/// XEP-0166 session-terminate reason.
XMLNode jingleReason(String condition) => XMLNode(
  tag: 'reason',
  children: [XMLNode(tag: condition)],
);

enum IceDiscoveryFailure { authentication, unavailable, unsupported }

IceDiscoveryFailure? iceDiscoveryFailure(XMLNode? result) {
  if (result?.attributes['type'] == 'result') return null;
  final error = result?.firstTag('error');
  if (error?.firstTag('forbidden') != null ||
      error?.firstTag('not-authorized') != null) {
    return IceDiscoveryFailure.authentication;
  }
  if (error?.firstTag('feature-not-implemented') != null ||
      error?.firstTag('service-unavailable') != null) {
    return IceDiscoveryFailure.unsupported;
  }
  return IceDiscoveryFailure.unavailable;
}

class JingleManager extends XmppManagerBase {
  JingleManager(this.enabled, this.receive) : super('jingle-audio');
  static const features = [
    jingleNs,
    jmiNs,
    rtpNs,
    rtpAudioNs,
    rtpVideoNs,
    iceNs,
    dtlsNs,
    omemoDtlsNs,
    _group,
    _feedback,
    _headers,
    _ssma,
  ];
  final bool Function() enabled;
  final FutureOr<bool> Function(String from, XMLNode node) receive;
  String get fullJid => getAttributes().getFullJID().toString();
  @override
  Future<bool> isSupported() async => enabled();
  @override
  List<String> getDiscoFeatures() => enabled() ? features : [];
  @override
  List<StanzaHandler> getIncomingStanzaHandlers() => [
    StanzaHandler(stanzaTag: 'message', callback: _message, priority: 90),
    StanzaHandler(
      stanzaTag: 'iq',
      tagName: 'jingle',
      tagXmlns: jingleNs,
      callback: _iq,
    ),
  ];
  Future<StanzaHandlerData> _message(
    Stanza stanza,
    StanzaHandlerData state,
  ) async {
    if (stanza.attributes['type'] != 'chat') return state;
    final node = stanza.findTagsByXmlns(jmiNs).firstOrNull;
    if (node == null) return state;
    final from = stanza.attributes['from'];
    if (enabled() &&
        from is String &&
        state.extensions.get<MAMData>() == null &&
        stanza.firstTag('delay', xmlns: 'urn:xmpp:delay') == null) {
      await receive(from, node);
    }
    return state..done = true;
  }

  Future<StanzaHandlerData> _iq(Stanza stanza, StanzaHandlerData state) async {
    if (stanza.attributes['type'] != 'set') return state;
    final from = stanza.attributes['from'];
    final ok =
        enabled() &&
        from is String &&
        await receive(from, stanza.firstTag('jingle', xmlns: jingleNs)!);
    await reply(state, ok ? 'result' : 'error', [
      if (!ok)
        XMLNode(
          tag: 'error',
          attributes: {'type': 'cancel'},
          children: [
            XMLNode.xmlns(
              tag: 'service-unavailable',
              xmlns: 'urn:ietf:params:xml:ns:xmpp-stanzas',
            ),
          ],
        ),
    ]);
    return state..done = true;
  }

  Future<void> message(
    String to,
    String id,
    String action, {
    int? device,
    List<String> media = const ['audio'],
  }) async {
    if (!enabled()) return;
    if (media.any((m) => m != 'audio' && m != 'video')) {
      throw ArgumentError.value(media, 'media', 'Unsupported Jingle media');
    }
    await getAttributes().sendStanza(
      StanzaDetails(
        Stanza.message(
          to: to,
          type: 'chat',
          children: [
            XMLNode.xmlns(
              tag: action,
              xmlns: jmiNs,
              attributes: {'id': id},
              children: [
                if (action == 'proceed' && device != null)
                  XMLNode.xmlns(
                    tag: 'device',
                    xmlns: omemoDtlsNs,
                    attributes: {'id': '$device'},
                  ),
                if (action == 'propose')
                  for (final kind in media)
                    XMLNode.xmlns(
                      tag: 'description',
                      xmlns: rtpNs,
                      attributes: {'media': kind},
                    ),
                if (action == 'retract' || action == 'reject')
                  XMLNode.xmlns(tag: 'description', xmlns: rtpNs),
              ],
            ),
            XMLNode.xmlns(tag: 'store', xmlns: 'urn:xmpp:hints'),
          ],
        ),
        awaitable: false,
        shouldEncrypt: false,
        bypassQueue: true,
      ),
    );
  }

  Future<void> send(
    String to,
    String id,
    String action,
    List<XMLNode> children,
  ) async {
    if (!enabled()) return;
    final result = await getAttributes()
        .sendStanza(
          StanzaDetails(
            Stanza.iq(
              to: to,
              type: 'set',
              children: [
                XMLNode.xmlns(
                  tag: 'jingle',
                  xmlns: jingleNs,
                  attributes: {
                    'sid': id,
                    'action': action,
                    if (action == 'session-initiate') 'initiator': fullJid,
                    if (action == 'session-accept') 'responder': fullJid,
                  },
                  children: children,
                ),
              ],
            ),
            shouldEncrypt: false,
            bypassQueue: true,
          ),
        )
        .timeout(const Duration(seconds: 15));
    if (result?.attributes['type'] != 'result') {
      throw StateError('Jingle IQ failed');
    }
  }

  Future<List<Map<String, dynamic>>> iceServers({
    void Function(IceDiscoveryFailure)? onFailure,
  }) async {
    if (!enabled()) return [];
    final result = await getAttributes()
        .sendStanza(
          StanzaDetails(
            Stanza.iq(
              to: getAttributes().getFullJID().domain,
              type: 'get',
              children: [XMLNode.xmlns(tag: 'services', xmlns: _ext)],
            ),
            shouldEncrypt: false,
            bypassQueue: true,
          ),
        )
        .timeout(const Duration(seconds: 5), onTimeout: () => null);
    if (!enabled()) return [];
    final failure = iceDiscoveryFailure(result);
    if (failure != null) {
      onFailure?.call(failure);
      return [];
    }
    final servers = <Map<String, dynamic>>[];
    for (final entry
        in result?.firstTag('services', xmlns: _ext)?.findTags('service') ??
            <XMLNode>[]) {
      final a = entry.attributes;
      final type = a['type'];
      final host = a['host'];
      final port = a['port'];
      final transport = a['transport'];
      if (!const ['stun', 'turn', 'turns'].contains(type) ||
          host is! String ||
          !RegExp(r'^[a-zA-Z0-9.:-]+$').hasMatch(host)) {
        continue;
      }
      var url = '$type:${host.contains(':') ? '[$host]' : host}';
      if (port != null && int.tryParse('$port') != null) url += ':$port';
      if (type != 'stun' && (transport == 'udp' || transport == 'tcp')) {
        url += '?transport=$transport';
      }
      servers.add({
        'urls': [url],
        if (a['username'] != null) 'username': a['username'],
        if (a['password'] != null) 'credential': a['password'],
      });
    }
    return servers;
  }
}
