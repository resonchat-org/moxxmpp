import 'package:uuid/uuid.dart';

import 'package:moxxmpp/src/jid.dart';
import 'package:moxxmpp/src/managers/namespaces.dart';
import 'package:moxxmpp/src/namespaces.dart';
import 'package:moxxmpp/src/negotiators/namespaces.dart';
import 'package:moxxmpp/src/negotiators/negotiator.dart';
import 'package:moxxmpp/src/stringxml.dart';
import 'package:moxxmpp/src/util/result.dart';
import 'package:moxxmpp/src/xeps/xep_0198/xep_0198.dart';

class ResourceBindingFailedError extends NegotiatorError {
  @override
  bool isRecoverable() => true;
}

/// A negotiator that implements resource binding against a random server-provided
/// resource.
class ResourceBindingNegotiator extends XmppFeatureNegotiatorBase {
  ResourceBindingNegotiator()
    : super(0, false, bindXmlns, resourceBindingNegotiator);

  String? _requestId;

  @override
  bool matchesFeature(List<XMLNode> features) {
    final sm = attributes.getManagerById<StreamManagementManager>(smManager);
    return super.matchesFeature(features) &&
        !(sm?.streamResumed ?? false) &&
        attributes.isAuthenticated() &&
        attributes.getConnection().resource.isEmpty;
  }

  @override
  Future<Result<NegotiatorState, NegotiatorError>> negotiate(
    XMLNode nonza,
  ) async {
    if (_requestId == null) {
      _requestId = const Uuid().v4();
      final stanza = XMLNode.xmlns(
        tag: 'iq',
        xmlns: stanzaXmlns,
        attributes: {'type': 'set', 'id': _requestId!},
        children: [XMLNode.xmlns(tag: 'bind', xmlns: bindXmlns)],
      );

      attributes.sendNonza(stanza);
      return const Result(NegotiatorState.ready);
    }

    final rawJid = nonza
        .firstTag('bind', xmlns: bindXmlns)
        ?.firstTag('jid')
        ?.innerText();
    if (nonza.tag != 'iq' ||
        nonza.attributes['type'] != 'result' ||
        nonza.attributes['id'] != _requestId ||
        rawJid == null ||
        rawJid.startsWith('@') ||
        rawJid.indexOf('/') == rawJid.length - 1) {
      return Result(ResourceBindingFailedError());
    }
    final assigned = JID.fromString(rawJid);
    if (assigned.isBare() ||
        assigned.local.isEmpty ||
        assigned.domain.toLowerCase() !=
            attributes.getConnectionSettings().jid.domain.toLowerCase()) {
      return Result(ResourceBindingFailedError());
    }
    attributes.setResource(assigned.resource);
    return const Result(NegotiatorState.done);
  }

  @override
  void reset() {
    _requestId = null;

    super.reset();
  }
}
