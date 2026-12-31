import 'package:moxxmpp/src/events.dart';
import 'package:moxxmpp/src/jid.dart';
import 'package:moxxmpp/src/managers/base.dart';
import 'package:moxxmpp/src/managers/data.dart';
import 'package:moxxmpp/src/managers/handlers.dart';
import 'package:moxxmpp/src/managers/namespaces.dart';
import 'package:moxxmpp/src/managers/priorities.dart';
import 'package:moxxmpp/src/message.dart';
import 'package:moxxmpp/src/namespaces.dart';
import 'package:moxxmpp/src/stanza.dart';
import 'package:moxxmpp/src/stringxml.dart';
import 'package:moxxmpp/src/util/typed_map.dart';
import 'package:moxxmpp/src/xeps/xep_0313.dart';

class MessageDeliveryReceiptData implements StanzaHandlerExtension {
  const MessageDeliveryReceiptData(this.receiptRequested);

  /// Indicates whether a delivery receipt is requested or not.
  final bool receiptRequested;

  XMLNode toXML() {
    assert(
      receiptRequested,
      'This method makes little sense with receiptRequested == false',
    );
    return XMLNode.xmlns(tag: 'request', xmlns: deliveryXmlns);
  }
}

class MessageDeliveryReceivedData implements StanzaHandlerExtension {
  const MessageDeliveryReceivedData(this.id);

  /// The stanza id of the message we received.
  final String id;

  XMLNode toXML() {
    return XMLNode.xmlns(
      tag: 'received',
      xmlns: deliveryXmlns,
      attributes: {'id': id},
    );
  }
}

class MessageDeliveryReceiptManager extends XmppManagerBase {
  MessageDeliveryReceiptManager() : super(messageDeliveryReceiptManager);

  @override
  List<String> getDiscoFeatures() => [deliveryXmlns];

  @override
  List<StanzaHandler> getIncomingStanzaHandlers() => [
    StanzaHandler(
      stanzaTag: 'message',
      tagName: 'received',
      tagXmlns: deliveryXmlns,
      callback: _onDeliveryReceiptReceived,
      // Before the message handler
      priority: messageExtensionPriority,
    ),
    StanzaHandler(
      stanzaTag: 'message',
      tagName: 'request',
      tagXmlns: deliveryXmlns,
      callback: _onDeliveryRequestReceived,
      // Before the message handler
      priority: messageExtensionPriority,
    ),
  ];

  @override
  Future<bool> isSupported() async => true;

  Future<StanzaHandlerData> _onDeliveryRequestReceived(
    Stanza message,
    StanzaHandlerData state,
  ) async {
    return state..extensions.set(const MessageDeliveryReceiptData(true));
  }

  Future<StanzaHandlerData> _onDeliveryReceiptReceived(
    Stanza message,
    StanzaHandlerData state,
  ) async {
    final id = message
        .firstTag('received', xmlns: deliveryXmlns)
        ?.attributes['id'];
    final from = message.from;
    final to = message.to;
    if (message.type == 'error' ||
        from == null ||
        from.isEmpty ||
        id is! String ||
        id.isEmpty) {
      return state;
    }
    final deliver =
        state.extensions.get<MAMData>()?.onResult ?? getAttributes().sendEvent;
    deliver(
      DeliveryReceiptReceivedEvent(
        from: JID.fromString(from),
        to: to == null || to.isEmpty ? null : JID.fromString(to),
        id: id,
        authenticated: state.authenticated,
      ),
    );
    // A receipt can accompany a reply or a chat marker.
    if (message.firstTag('body') != null ||
        message.firstTagByXmlns(chatMarkersXmlns) != null) {
      return state;
    }
    return state..done = true;
  }

  List<XMLNode> _messageSendingCallback(
    TypedMap<StanzaHandlerExtension> extensions,
  ) {
    final nodes = <XMLNode>[];
    final received = extensions.get<MessageDeliveryReceivedData>();
    if (received != null) {
      nodes.add(received.toXML());
    }
    // Outgoing `<request/>` (Conversations MessageGenerator.preparePacket).
    final request = extensions.get<MessageDeliveryReceiptData>();
    if (request != null && request.receiptRequested) {
      nodes.add(request.toXML());
    }
    return nodes;
  }

  @override
  Future<void> postRegisterCallback() async {
    await super.postRegisterCallback();

    // Register the sending callback
    getAttributes()
        .getManagerById<MessageManager>(messageManager)
        ?.registerMessageSendingCallback(_messageSendingCallback);
  }
}
