// Copyright (C) 2026 ResonChat contributors.
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Incoming RFC 6121 `<thread/>` → [ThreadData] on the message event.

import 'package:moxxmpp/src/managers/base.dart';
import 'package:moxxmpp/src/managers/data.dart';
import 'package:moxxmpp/src/managers/handlers.dart';
import 'package:moxxmpp/src/managers/namespaces.dart';
import 'package:moxxmpp/src/managers/priorities.dart';
import 'package:moxxmpp/src/namespaces.dart';
import 'package:moxxmpp/src/stanza.dart';
import 'package:moxxmpp/src/stringxml.dart';
import 'package:moxxmpp/src/util/typed_map.dart';

/// Parsed / outbound thread metadata carried on a message.
class ThreadData implements StanzaHandlerExtension {
  const ThreadData({required this.id, this.parent = ''});

  /// Thread identifier supplied by the sender.
  final String id;

  /// Parent thread id when forking, else empty.
  final String parent;
}

/// Builds a RFC 6121 `<thread/>` element.
XMLNode threadNode({required String id, String parent = ''}) {
  return XMLNode(
    tag: 'thread',
    attributes: {'xmlns': stanzaXmlns, if (parent.isNotEmpty) 'parent': parent},
    text: id,
  );
}

/// Reads `<thread/>` from a message stanza (or SCE-injected children).
ThreadData? threadDataFromStanza(XMLNode stanza) {
  final el = stanza
      .findTags('thread')
      .where((node) => node.xmlns == null || node.xmlns == stanzaXmlns)
      .firstOrNull;
  if (el == null) return null;
  final id = el.innerText().trim();
  if (id.isEmpty) return null;
  final parent = (el.attributes['parent'] ?? '').toString().trim();
  return ThreadData(id: id, parent: parent);
}

/// Parses `<thread/>` on inbound messages (before the message manager).
class ThreadManager extends XmppManagerBase {
  ThreadManager() : super(threadManagerId);

  @override
  Future<bool> isSupported() async => true;

  @override
  List<StanzaHandler> getIncomingStanzaHandlers() => [
    StanzaHandler(
      stanzaTag: 'message',
      tagName: 'thread',
      callback: _onMessage,
      priority: messageExtensionPriority,
    ),
  ];

  Future<StanzaHandlerData> _onMessage(
    Stanza stanza,
    StanzaHandlerData state,
  ) async {
    final parsed = threadDataFromStanza(state.stanza);
    if (parsed != null) {
      state.extensions.set(parsed);
    }
    return state;
  }
}

/// MessageManager send callback: emit `<thread/>` when [ThreadData] is set.
List<XMLNode> threadSendingCallback(
  TypedMap<StanzaHandlerExtension> extensions,
) {
  final data = extensions.get<ThreadData>();
  if (data == null || data.id.isEmpty) return const [];
  return [threadNode(id: data.id, parent: data.parent)];
}
