// Copyright (C) 2026 ResonChat contributors.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:moxxmpp/src/managers/base.dart';
import 'package:moxxmpp/src/managers/handlers.dart';
import 'package:moxxmpp/src/namespaces.dart';
import 'package:moxxmpp/src/stanza.dart';
import 'package:moxxmpp/src/stringxml.dart';

/// XEP-0092 responder. The application controls disclosure to each bare JID.
class SoftwareVersionManager extends XmppManagerBase {
  SoftwareVersionManager({
    required this.enabled,
    required this.allowed,
    required this.software,
    this.operatingSystem,
  }) : super(softwareVersionXmlns);

  final String? Function()? operatingSystem;
  final bool Function() enabled;
  final Future<bool> Function(String bareJid) allowed;
  final Future<({String name, String version})?> Function() software;

  @override
  Future<bool> isSupported() async => true;

  @override
  List<String> getDiscoFeatures() => [if (enabled()) softwareVersionXmlns];

  Future<bool> _canReply(String? jid) async {
    final bare = jid?.split('/').first;
    return bare != null &&
        bare.isNotEmpty &&
        enabled() &&
        await allowed(bare) &&
        enabled();
  }

  @override
  List<StanzaHandler> getIncomingStanzaHandlers() => [
    StanzaHandler(
      stanzaTag: 'iq',
      tagName: 'query',
      tagXmlns: softwareVersionXmlns,
      callback: (stanza, state) async {
        if (stanza.type != 'get') return state;
        final info = await _canReply(stanza.from) ? await software() : null;
        if (info == null || !enabled()) {
          await reply(state, 'error', [
            buildErrorElement('cancel', 'service-unavailable'),
          ]);
        } else {
          await reply(state, 'result', [
            XMLNode.xmlns(
              tag: 'query',
              xmlns: softwareVersionXmlns,
              children: [
                XMLNode(tag: 'name', text: info.name),
                XMLNode(tag: 'version', text: info.version),
                if (operatingSystem?.call() case final os?)
                  XMLNode(tag: 'os', text: os),
              ],
            ),
          ]);
        }
        return state..done = true;
      },
    ),
  ];

  @override
  List<StanzaHandler> getOutgoingPreStanzaHandlers() => [
    StanzaHandler(
      stanzaTag: 'iq',
      tagName: 'query',
      tagXmlns: softwareVersionXmlns,
      callback: (stanza, state) async {
        // Queued replies can outlive a privacy or subscription change.
        if (stanza.type != 'result') return state;
        final os = stanza
            .firstTag('query', xmlns: softwareVersionXmlns)
            ?.firstTag('os');
        if (!await _canReply(stanza.to) ||
            (os != null && os.innerText() != operatingSystem?.call())) {
          state.cancel = true;
        }
        return state;
      },
    ),
  ];
}
