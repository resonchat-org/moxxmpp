import 'package:collection/collection.dart';

import 'package:moxxmpp/src/events.dart';
import 'package:moxxmpp/src/jid.dart';
import 'package:moxxmpp/src/managers/base.dart';
import 'package:moxxmpp/src/managers/data.dart';
import 'package:moxxmpp/src/managers/handlers.dart';
import 'package:moxxmpp/src/managers/namespaces.dart';
import 'package:moxxmpp/src/managers/priorities.dart';
import 'package:moxxmpp/src/stanza.dart';
import 'package:moxxmpp/src/stringxml.dart';
import 'package:moxxmpp/src/util/typed_map.dart';
import 'package:moxxmpp/src/xeps/xep_0066.dart';
import 'package:moxxmpp/src/xeps/xep_0313.dart';
import 'package:moxxmpp/src/xeps/xep_0447.dart';
import 'package:moxxmpp/src/xeps/xep_0449.dart';

extension StringToJid on String {
  JID toJID() {
    return JID.fromString(this);
  }
}

/// A callback that is called whenever a message is sent using
/// [MessageManager.sendMessage]. The input the typed map that is passed to
/// sendMessage.
typedef MessageSendingCallback =
    List<XMLNode> Function(TypedMap<StanzaHandlerExtension>);

/// The raw content of the <body /> element.
class MessageBodyData implements StanzaHandlerExtension {
  const MessageBodyData(this.body, {this.xmlLang});

  /// The content of the <body /> element.
  final String? body;

  /// RFC 6120 `xml:lang` on this body, when the sender knows it.
  final String? xmlLang;

  XMLNode toXML() {
    final lang = xmlLang?.trim();
    return XMLNode(
      tag: 'body',
      text: body,
      attributes: {if (lang != null && lang.isNotEmpty) 'xml:lang': lang},
    );
  }
}

/// The id attribute of the message stanza.
class MessageIdData implements StanzaHandlerExtension {
  const MessageIdData(this.id);

  /// The id attribute of the stanza.
  final String id;
}

class MessageManager extends XmppManagerBase {
  MessageManager() : super(messageManager);

  /// A list of callbacks that are called when a message is sent in order to add
  /// appropriate child elements.
  final List<MessageSendingCallback> _messageSendingCallbacks =
      List<MessageSendingCallback>.empty(growable: true);

  void registerMessageSendingCallback(MessageSendingCallback callback) {
    _messageSendingCallbacks.add(callback);
  }

  @override
  List<StanzaHandler> getIncomingStanzaHandlers() => [
    StanzaHandler(
      stanzaTag: 'message',
      callback: _onMessage,
      // Extensions must use [messageExtensionPriority] (or higher) so they
      // run before this handler terminates the pipeline.
      priority: messageHandlerPriority,
    ),
  ];

  @override
  Future<bool> isSupported() async => true;

  Future<StanzaHandlerData> _onMessage(
    Stanza stanza,
    StanzaHandlerData state,
  ) async {
    // XEP-0171 may already have chosen the source body among several
    // `<body xml:lang>` elements. Do not replace that with whichever
    // body happens to be first.
    if (state.extensions.get<MessageBodyData>() == null) {
      final body = stanza.firstTag('body');
      if (body != null) {
        state.extensions.set(MessageBodyData(body.innerText()));
      }
    }

    final deliver =
        state.extensions.get<MAMData>()?.onResult ?? getAttributes().sendEvent;
    deliver(
      MessageEvent(
        (state.stanza.attributes['from']! as String).toJID(),
        (state.stanza.attributes['to'] as String?)?.toJID(),
        state.encrypted,
        state.extensions,
        id: state.stanza.attributes['id'] as String?,
        type: state.stanza.attributes['type'] as String?,
        error: StanzaError.fromStanza(state.stanza),
        encryptionError: state.encryptionError,
      ),
    );

    return state..done = true;
  }

  /// Send an unawaitable message to [to]. [extensions] is a typed map that contains
  /// data for building the message.
  Future<void> sendMessage(
    JID to,
    TypedMap<StanzaHandlerExtension> extensions, {
    String type = 'chat',
    bool shouldEncrypt = true,
    bool forceEncryption = false,
  }) async {
    await getAttributes().sendStanza(
      StanzaDetails(
        Stanza.message(
          to: to.toString(),
          id: extensions.get<MessageIdData>()?.id,
          type: type,
          children: _messageSendingCallbacks
              .map((c) => c(extensions))
              .flattened
              .toList(),
        ),
        extensions: extensions,
        awaitable: false,
        shouldEncrypt: shouldEncrypt,
        forceEncryption: forceEncryption,
      ),
    );
  }

  List<XMLNode> _messageSendingCallback(
    TypedMap<StanzaHandlerExtension> extensions,
  ) {
    // ReplyData must not suppress the body: XEP-0461 / Conversations put the
    // quote fallback *inside* the single <body/>, with <reply/> + <fallback/>
    // beside it. (Older moxxmpp skipped MessageBodyData when ReplyData was
    // present and let MessageRepliesManager emit a second body.)
    if (extensions.get<StickersData>() != null) {
      return [];
    }
    if (extensions.get<StatelessFileSharingData>() != null) {
      return [];
    }
    if (extensions.get<OOBData>() != null) {
      return [];
    }

    final data = extensions.get<MessageBodyData>();
    return data != null ? [data.toXML()] : [];
  }

  @override
  Future<void> postRegisterCallback() async {
    await super.postRegisterCallback();

    // Register the sending callback
    registerMessageSendingCallback(_messageSendingCallback);
  }
}
