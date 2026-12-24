import 'package:moxxmpp/src/namespaces.dart';
import 'package:moxxmpp/src/stanza.dart';
import 'package:moxxmpp/src/stringxml.dart';

/// Formats a UTC offset for XEP-0202.
String formatOffset(Duration zone) {
  final minutes = zone.inMinutes.abs();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${zone.isNegative ? '-' : '+'}${two(minutes ~/ 60)}:${two(minutes % 60)}';
}

/// Parses an XML Schema time zone within ±14 hours.
Duration? parseOffset(String? raw) {
  if (raw == 'Z') return Duration.zero;
  if (raw == null || !RegExp(r'^[+-]\d\d:[0-5]\d$').hasMatch(raw)) return null;
  final minutes =
      int.parse(raw.substring(1, 3)) * 60 + int.parse(raw.substring(4));
  if (minutes > 840) return null;
  return Duration(minutes: raw.startsWith('-') ? -minutes : minutes);
}

/// Queries one XMPP entity for its local time.
StanzaDetails entityTimeRequest(String to) => StanzaDetails(
  Stanza.iq(
    to: to,
    type: 'get',
    children: [XMLNode.xmlns(tag: 'time', xmlns: entityTimeNamespace)],
  ),
  shouldEncrypt: false,
);

/// Builds a time response using the offset at [now].
XMLNode entityTimePayload(DateTime now) => XMLNode.xmlns(
  tag: 'time',
  xmlns: entityTimeNamespace,
  children: [
    XMLNode(tag: 'tzo', text: formatOffset(now.timeZoneOffset)),
    XMLNode(tag: 'utc', text: now.toUtc().toIso8601String()),
  ],
);

/// Reads the offset from a successful time IQ.
Duration? entityTimeOffset(XMLNode? result) {
  if (result == null || result.attributes['type'] != 'result') return null;
  final time = result.firstTag('time', xmlns: entityTimeNamespace);
  final zone = time?.firstTag('tzo');
  if (zone?.xmlns != null && zone?.xmlns != entityTimeNamespace) return null;
  return parseOffset(zone?.innerText());
}
