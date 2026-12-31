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
import 'package:moxxmpp/src/xeps/xep_0045/types.dart';
import 'package:moxxmpp/src/xeps/xep_0045/xep_0045.dart';
import 'package:moxxmpp/src/xeps/xep_0280.dart';
import 'package:moxxmpp/src/xeps/xep_0297.dart';
import 'package:moxxmpp/src/xeps/xep_0313.dart';

enum ChatMarker {
  received,
  displayed,
  acknowledged;

  factory ChatMarker.fromName(String name) =>
      _parse(name) ?? (throw Exception('Invalid chat marker $name'));

  static ChatMarker? _parse(String name) =>
      values.where((marker) => marker.name == name).firstOrNull;

  XMLNode toXML() => XMLNode.xmlns(tag: name, xmlns: chatMarkersXmlns);
}

class MarkableData implements StanzaHandlerExtension {
  const MarkableData(this.isMarkable);

  /// Indicates whether the message can be replied to with a chat marker.
  final bool isMarkable;

  XMLNode toXML() {
    assert(isMarkable, '');

    return XMLNode.xmlns(tag: 'markable', xmlns: chatMarkersXmlns);
  }
}

class ChatMarkerData implements StanzaHandlerExtension {
  const ChatMarkerData(this.marker, this.id, {this.sender});

  /// Full room/nick when the room did not assign an XEP-0359 id.
  final JID? sender;

  /// The actual chat state
  final ChatMarker marker;

  /// The ID the chat marker applies to
  final String id;

  XMLNode toXML() {
    return XMLNode.xmlns(
      tag: marker.name,
      xmlns: chatMarkersXmlns,
      attributes: {'id': id, if (sender != null) 'sender': sender.toString()},
    );
  }
}

class ChatMarkerManager extends XmppManagerBase {
  ChatMarkerManager() : super(chatMarkerManager);

  @override
  List<String> getDiscoFeatures() => [chatMarkersXmlns];

  @override
  List<StanzaHandler> getIncomingStanzaHandlers() => [
    StanzaHandler(
      stanzaTag: 'message',
      tagXmlns: chatMarkersXmlns,
      callback: _onMessage,
      // Before the message handler
      priority: messageExtensionPriority,
    ),
  ];

  @override
  Future<bool> isSupported() async => true;

  Future<StanzaHandlerData> _onMessage(
    Stanza message,
    StanzaHandlerData state,
  ) async {
    if (message.type == 'error' || state.encryptionError != null) return state;
    final markers = message.findTagsByXmlns(chatMarkersXmlns);
    if (markers.length != 1) return state;
    final element = markers.single;

    // Handle the <markable /> explicitly
    if (element.tag == 'markable') {
      return state..extensions.set(const MarkableData(true));
    }

    final from = forwardedAddress(message.from);
    final to = forwardedAddress(message.to);
    final id = element.attributes['id'];
    if (from == null ||
        (message.to != null && to == null) ||
        id is! String ||
        id.trim().isEmpty) {
      return state;
    }
    final marker = ChatMarker._parse(element.tag);
    if (marker == null) return state;
    final rawSender = element.attributes['sender'] as String?;
    final sender = forwardedAddress(rawSender);
    if (rawSender != null &&
        (message.type != 'groupchat' ||
            sender == null ||
            !sender.isFull() ||
            !from.bareCompare(sender))) {
      return state;
    }
    final mam = state.extensions.get<MAMData>();
    final carbon = state.extensions.get<CarbonsData>();
    final deliver = mam?.onResult ?? getAttributes().sendEvent;
    deliver(
      ChatMarkerEvent(
        from,
        marker,
        id,
        to: to,
        messageType: message.type,
        sender: sender,
        carbonDirection: carbon?.direction,
        archive: mam?.delay.from,
        roomReader: message.type == 'groupchat' && from.isFull()
            ? await _roomReader(message, from, mam)
            : null,
        authenticated: state.authenticated,
      ),
    );
    if (message.firstTag('body') != null ||
        message.firstTag('received', xmlns: deliveryXmlns) != null) {
      return state;
    }
    return state..done = true;
  }

  Future<JID?> _roomReader(Stanza message, JID from, MAMData? mam) async {
    if (mam != null) {
      if (mam.delay.from != from.toBare()) return null;
      final users = message.findTags('x', xmlns: mucUserXmlns);
      if (users.length != 1) return null;
      final items = users.single.findTags('item');
      if (items.length != 1) return null;
      return forwardedAddress(
        items.single.attributes['jid'] as String?,
      )?.toBare();
    }
    if (message.firstTag('delay', xmlns: delayedDeliveryXmlns) != null) {
      return null;
    }
    final attrs = getAttributes();
    final room = await attrs
        .getManagerById<MUCManager>(mucManager)
        ?.getRoomState(from.toBare());
    if (room == null || !room.joined || room.roomJid != from.toBare()) {
      return null;
    }
    if (room.nick == from.resource) return attrs.getFullJID().toBare();
    final member = room.members[from.resource];
    if (member == null ||
        member.nick != from.resource ||
        member.role == Role.none ||
        !const {
          Affiliation.member,
          Affiliation.admin,
          Affiliation.owner,
        }.contains(member.affiliation)) {
      return null;
    }
    return member.realJid?.toBare();
  }

  List<XMLNode> _messageSendingCallback(
    TypedMap<StanzaHandlerExtension> extensions,
  ) {
    final children = List<XMLNode>.empty(growable: true);
    final marker = extensions.get<ChatMarkerData>();
    if (marker != null) {
      children.add(marker.toXML());
    }

    final markable = extensions.get<MarkableData>();
    if (markable != null) {
      children.add(markable.toXML());
    }

    return children;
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
