// Copyright (C) 2026 ResonChat contributors.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:test/test.dart';

import 'package:moxxmpp/moxxmpp.dart';

class _Responder extends SoftwareVersionManager {
  _Responder()
    : super(
        enabled: () => active,
        operatingSystem: () => os,
        allowed: (bare) async => bare == 'friend@test',
        software: () async => (name: 'Client', version: '1.2.3'),
      );
  static bool active = false;
  static String? os;
  String? response;
  late List<XMLNode> payload;
  @override
  Future<void> reply(
    StanzaHandlerData data,
    String type,
    List<XMLNode> children,
  ) async {
    response = type;
    payload = children;
  }
}

void main() {
  test(
    'only authorized contacts receive the name and version while enabled',
    () async {
      final manager = _Responder();
      final query = XMLNode.xmlns(tag: 'query', xmlns: 'jabber:iq:version');
      final handler = manager.getIncomingStanzaHandlers().single;
      Future<void> request(String from) async {
        final iq = Stanza.iq(type: 'get', from: from, children: [query]);
        expect(handler.matches(iq), isTrue);
        final state = await handler.callback(
          iq,
          StanzaHandlerData(false, false, iq, TypedMap()),
        );
        expect(state.done, isTrue);
      }

      expect(manager.getDiscoFeatures(), isEmpty);
      await request('friend@test/mobile');
      expect(manager.response, 'error');
      _Responder.active = true;
      expect(manager.getDiscoFeatures(), ['jabber:iq:version']);
      await request('other@test');
      expect(manager.response, 'error');
      await request('friend@test/mobile');
      expect(manager.response, 'result');
      final result = manager.payload.single;
      expect(result.xmlns, 'jabber:iq:version');
      expect(result.children.map((node) => node.tag), ['name', 'version']);
      expect(result.firstTag('name')!.innerText(), 'Client');
      expect(result.firstTag('version')!.innerText(), '1.2.3');
      _Responder.os = 'Linux';
      await request('friend@test/mobile');
      final withOs = manager.payload.single;
      expect(withOs.firstTag('os')?.innerText(), 'Linux');
      _Responder.os = null;
      final stale = Stanza.iq(
        type: 'result',
        to: 'friend@test/mobile',
        children: [withOs],
      );
      final checked = await manager
          .getOutgoingPreStanzaHandlers()
          .single
          .callback(stale, StanzaHandlerData(false, false, stale, TypedMap()));
      expect(checked.cancel, isTrue);
      final queued = Stanza.iq(
        type: 'result',
        to: 'friend@test/mobile',
        children: [result],
      );
      _Responder.active = false;
      final outgoing = manager.getOutgoingPreStanzaHandlers().single;
      final state = await outgoing.callback(
        queued,
        StanzaHandlerData(false, false, queued, TypedMap()),
      );
      expect(state.cancel, isTrue);
    },
  );
}
