import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';

void main() {
  test('reads only vCard4 property values in the correct namespace', () {
    final card = VCard4(
      XMLNode.fromString("""
      <vcard xmlns='urn:ietf:params:xml:ns:vcard-4.0'>
        <fn xmlns='foreign'><text>fake</text></fn>
        <fn><text xmlns='foreign'>fake</text><text>Alice</text></fn>
        <tz><utc-offset>+05:45</utc-offset></tz>
      </vcard>"""),
    );
    expect(card.values('fn'), ['Alice']);
    expect(card.timeZones, ['+05:45']);
    expect(() => VCard4(XMLNode(tag: 'vcard')), throwsFormatException);
  });
}
