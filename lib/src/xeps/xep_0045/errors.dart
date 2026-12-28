import 'package:moxxmpp/src/namespaces.dart';
import 'package:moxxmpp/src/stringxml.dart';

/// Represents an error related to Multi-User Chat (MUC).
abstract class MUCError {}

/// Error indicating an invalid (non-supported) stanza received while going
/// through normal operation/flow of an MUC.
class InvalidStanzaFormat extends MUCError {}

/// Represents an error indicating an abnormal condition while parsing
/// the DiscoInfo response stanza in Multi-User Chat (MUC).
class InvalidDiscoInfoResponse extends MUCError {}

/// Returned when no nickname was specified from the client side while trying to
/// perform some actions on the MUC, such as joining the room.
class NoNicknameSpecified extends MUCError {}

/// This error occurs when a user attempts to perform an action that requires
/// them to be a member of a room, but they are not currently joined to
/// that room.
class RoomNotJoinedError extends MUCError {}

/// The standard stanza condition and optional human-readable server text.
class MUCRequestException implements Exception {
  MUCRequestException(this.condition, [this.text]);

  factory MUCRequestException.fromStanza(XMLNode stanza) {
    final error = stanza.firstTag('error');
    final tags = error?.findTagsByXmlns(fullStanzaXmlns);
    final condition = tags
        ?.where((node) => node.tag != 'text')
        .firstOrNull
        ?.tag;
    final text = error?.firstTag('text', xmlns: fullStanzaXmlns)?.innerText();
    return MUCRequestException(condition, text);
  }

  final String? condition;
  final String? text;

  @override
  String toString() => condition ?? 'MUC request failed';
}

class MUCJoinError extends MUCRequestException implements MUCError {
  MUCJoinError(super.condition, [super.text]);
}

class JoinForbiddenError extends MUCJoinError {
  JoinForbiddenError([String? text]) : super('not-allowed', text);
}

class PasswordRequiredError extends MUCJoinError {
  PasswordRequiredError([String? text]) : super('not-authorized', text);
}

class NicknameTakenError extends MUCJoinError {
  NicknameTakenError([String? text]) : super('conflict', text);
}

class BannedFromRoomError extends MUCJoinError {
  BannedFromRoomError([String? text]) : super('forbidden', text);
}

class RoomFullError extends MUCJoinError {
  RoomFullError([String? text]) : super('service-unavailable', text);
}

class RoomNotFoundError extends MUCJoinError {
  RoomNotFoundError([String? text]) : super('item-not-found', text);
}

class MUCUnspecificError extends MUCJoinError {
  MUCUnspecificError([super.condition, super.text]);
}
