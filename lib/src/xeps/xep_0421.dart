import 'dart:async';

import 'package:moxxmpp/src/managers/base.dart';
import 'package:moxxmpp/src/managers/data.dart';
import 'package:moxxmpp/src/managers/handlers.dart';
import 'package:moxxmpp/src/managers/namespaces.dart';
import 'package:moxxmpp/src/managers/priorities.dart';
import 'package:moxxmpp/src/namespaces.dart';
import 'package:moxxmpp/src/stanza.dart';
import 'package:moxxmpp/src/stringxml.dart';

/// Representation of a <occupant-id /> element.
class OccupantIdData implements StanzaHandlerExtension {
  const OccupantIdData(this.id);

  /// The unique occupant id.
  final String id;

  /// The id belongs to the extension, not the enclosing stanza. Duplicate
  /// elements cannot identify a unique occupant.
  static OccupantIdData? parse(Stanza stanza) {
    final elements = stanza.findTags('occupant-id', xmlns: occupantIdXmlns);
    if (elements.length != 1) return null;
    final id = elements.single.attributes['id'];
    return id is String && id.trim().isNotEmpty ? OccupantIdData(id) : null;
  }

  XMLNode toXML() {
    return XMLNode.xmlns(
      tag: 'occupant-id',
      xmlns: occupantIdXmlns,
      attributes: {'id': id},
    );
  }
}

class OccupantIdManager extends XmppManagerBase {
  OccupantIdManager() : super(occupantIdManager);

  @override
  List<String> getDiscoFeatures() => [occupantIdXmlns];

  @override
  List<StanzaHandler> getIncomingStanzaHandlers() => [
    StanzaHandler(
      stanzaTag: 'message',
      tagName: 'occupant-id',
      tagXmlns: occupantIdXmlns,
      callback: _onMessage,
      // Before the MessageManager
      priority: messageExtensionPriority,
    ),
  ];

  @override
  Future<bool> isSupported() async => true;

  Future<StanzaHandlerData> _onMessage(
    Stanza stanza,
    StanzaHandlerData state,
  ) async {
    final data = OccupantIdData.parse(stanza);
    if (data != null) state.extensions.set(data);
    return state;
  }
}
