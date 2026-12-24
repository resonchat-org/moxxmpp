import 'package:moxxmpp/src/namespaces.dart';
import 'package:moxxmpp/src/stanza.dart';
import 'package:moxxmpp/src/stringxml.dart';

/// Builds an XEP-0199 ping addressed to a server or client.
StanzaDetails pingRequest(String to) => StanzaDetails(
  Stanza.iq(
    to: to,
    type: 'get',
    children: [XMLNode.xmlns(tag: 'ping', xmlns: pingXmlns)],
  ),
  shouldEncrypt: false,
);
