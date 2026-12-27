import 'package:moxxmpp/src/events.dart';
import 'package:moxxmpp/src/jid.dart';
import 'package:moxxmpp/src/xeps/xep_0045/invitation.dart';
import 'package:moxxmpp/src/xeps/xep_0045/types.dart';

/// The service ended our occupancy, including a kick or room destruction.
class MucRoomLeftEvent extends XmppEvent {
  MucRoomLeftEvent(this.roomJid);
  final JID roomJid;
}

/// The cached owner/admin/member lists need to be fetched again.
class MucAffiliationsChangedEvent extends XmppEvent {
  MucAffiliationsChangedEvent(this.roomJid);
  final JID roomJid;
}

/// Triggered when the MUC changes our nickname.
class OwnDataChangedEvent extends XmppEvent {
  OwnDataChangedEvent(this.roomJid, this.nick, this.affiliation, this.role);

  /// The JID of the room.
  final JID roomJid;

  /// Our nickname.
  final String nick;

  /// Our affiliation.
  final Affiliation affiliation;

  /// Our role.
  final Role role;
}

/// Triggered when an entity joins the MUC.
class MemberJoinedEvent extends XmppEvent {
  MemberJoinedEvent(this.roomJid, this.member);

  /// The JID of the room.
  final JID roomJid;

  /// The new member.
  final RoomMember member;
}

/// Triggered when an entity changes their presence in the MUC.
class MemberChangedEvent extends XmppEvent {
  MemberChangedEvent(this.roomJid, this.member);

  /// The JID of the room.
  final JID roomJid;

  /// The new member.
  final RoomMember member;
}

/// Triggered when an entity leaves the MUC.
class MemberLeftEvent extends XmppEvent {
  MemberLeftEvent(this.roomJid, this.nick);

  /// The JID of the room.
  final JID roomJid;

  /// The nick of the user who left.
  final String nick;
}

/// Triggered when an entity changes their nick.
class MemberChangedNickEvent extends XmppEvent {
  MemberChangedNickEvent(this.roomJid, this.oldNick, this.newNick);

  /// The JID of the room.
  final JID roomJid;

  /// The original nick.
  final String oldNick;

  /// The new nick.
  final String newNick;
}

/// Triggered when the room subject changes (XEP-0045).
class RoomSubjectChangedEvent extends XmppEvent {
  RoomSubjectChangedEvent(this.roomJid, this.subject);

  /// The JID of the room.
  final JID roomJid;

  /// The new subject text (may be empty when cleared).
  final String subject;
}

/// A MUC invitation arrived (XEP-0045 mediated or XEP-0249 direct).
///
/// The stanza is consumed by the manager that parsed it: an invitation is
/// not a chat message, and handing it to the message pipeline stores an
/// empty bubble.
class MucInvitationReceivedEvent extends XmppEvent {
  MucInvitationReceivedEvent(this.invitation);

  final MucInvitation invitation;
}
