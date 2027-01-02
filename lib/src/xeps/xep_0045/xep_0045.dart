import 'dart:async';

import 'package:collection/collection.dart';
import 'package:synchronized/synchronized.dart';

import 'package:moxxmpp/src/events.dart';
import 'package:moxxmpp/src/jid.dart';
import 'package:moxxmpp/src/managers/base.dart';
import 'package:moxxmpp/src/managers/data.dart';
import 'package:moxxmpp/src/managers/handlers.dart';
import 'package:moxxmpp/src/managers/namespaces.dart';
import 'package:moxxmpp/src/managers/priorities.dart';
import 'package:moxxmpp/src/namespaces.dart';
import 'package:moxxmpp/src/presence.dart';
import 'package:moxxmpp/src/stanza.dart';
import 'package:moxxmpp/src/stringxml.dart';
import 'package:moxxmpp/src/util/result.dart';
import 'package:moxxmpp/src/xeps/xep_0030/types.dart';
import 'package:moxxmpp/src/xeps/xep_0030/xep_0030.dart';
import 'package:moxxmpp/src/xeps/xep_0045/errors.dart';
import 'package:moxxmpp/src/xeps/xep_0045/events.dart';
import 'package:moxxmpp/src/xeps/xep_0045/invitation.dart';
import 'package:moxxmpp/src/xeps/xep_0045/status_codes.dart';
import 'package:moxxmpp/src/xeps/xep_0045/types.dart';
import 'package:moxxmpp/src/xeps/xep_0297.dart';
import 'package:moxxmpp/src/xeps/xep_0359.dart';
import 'package:moxxmpp/src/xeps/xep_0421.dart';

/// XEP-0045 private traffic uses the occupant's full JID, not a room
/// broadcast. A roster snapshot is only meaningful for live delivery.
class MucPrivateMessageData implements StanzaHandlerExtension {
  const MucPrivateMessageData(this.sender);

  final RoomMember? sender;

  static XMLNode marker() => XMLNode.xmlns(tag: 'x', xmlns: mucUserXmlns);
}

/// (Room JID, nickname)
typedef MUCRoomJoin = (JID, String);

class MUCManager extends XmppManagerBase {
  MUCManager() : super(mucManager);

  @override
  Future<bool> isSupported() async => true;

  /// Map a room's JID to its RoomState
  final Map<JID, RoomState> _mucRoomCache = {};

  /// A pending join and whether self-presence alone can confirm occupancy.
  final _joins =
      <JID, ({Completer<Result<bool, MUCError>> result, bool resume})>{};

  /// Cache lock
  final Lock _cacheLock = Lock();

  /// Flag indicating whether we joined the rooms added to the room list with
  /// [prepareRoomList].
  bool _joinedPreparedRooms = true;

  @override
  List<StanzaHandler> getIncomingStanzaHandlers() => [
    StanzaHandler(
      stanzaTag: 'message',
      callback: _onMessage,
      // Before the message handler
      priority: messageExtensionPriority,
    ),
    StanzaHandler(
      stanzaTag: 'presence',
      callback: _onPresence,
      tagName: 'x',
      tagXmlns: mucUserXmlns,
      // Before the PresenceManager
      priority: presenceExtensionPriority,
    ),
    // A refusal is a presence *error*, and an error presence carries no
    // <x xmlns='http://jabber.org/protocol/muc#user'/> — it carries an
    // <error/> instead. So the handler above never sees it, the join's
    // completer is never completed, and every refusal (nickname taken,
    // password required, banned, room full) looks exactly like a service
    // that simply did not answer. Those are very different things to show a
    // user, so errors get their own handler.
    StanzaHandler(
      stanzaTag: 'presence',
      callback: _onPresenceError,
      tagName: 'error',
      priority: presenceExtensionPriority,
    ),
  ];

  @override
  List<StanzaHandler> getOutgoingPreStanzaHandlers() => [
    StanzaHandler(stanzaTag: 'message', callback: _onMessageSent),
  ];

  @override
  Future<void> onXmppEvent(XmppEvent event) async {
    if (event is! StreamNegotiationsDoneEvent) {
      return;
    }

    // Only attempt rejoining if we did not resume the stream and all
    // prepared rooms are already joined.
    if (event.resumed && _joinedPreparedRooms) {
      return;
    }

    final mucJoins = List<MUCRoomJoin>.empty(growable: true);
    await _cacheLock.synchronized(() async {
      // Mark all groupchats as not joined.
      for (final jid in _mucRoomCache.keys) {
        _mucRoomCache[jid]!
          ..joined = false
          ..created = false
          ..members.clear();
        _joins[jid] = (
          result: _joins[jid]?.result ?? Completer(),
          resume: false,
        );

        // Re-join all MUCs.
        final state = _mucRoomCache[jid]!;
        mucJoins.add((jid, state.nick!));
      }
    });

    for (final join in mucJoins) {
      final (jid, nick) = join;
      await _sendMucJoin(jid, nick, 0);
    }
    _joinedPreparedRooms = true;
  }

  /// Prepares the internal room list to ensure that the rooms
  /// [rooms] are joined once we are connected.
  Future<void> prepareRoomList(List<MUCRoomJoin> rooms) async {
    assert(rooms.isNotEmpty, 'The room list should not be empty');

    await _cacheLock.synchronized(() {
      _joinedPreparedRooms = false;
      for (final room in rooms) {
        final (roomJid, nick) = room;
        _mucRoomCache[roomJid] = RoomState(
          roomJid: roomJid,
          nick: nick,
          joined: false,
        );
      }
    });
  }

  /// Queries the information of a Multi-User Chat room.
  ///
  /// Retrieves the information about the specified MUC room by performing a
  /// disco info query. Returns a [Result] with the [RoomInformation] on success
  /// or an appropriate [MUCError] on failure.
  Future<Result<RoomInformation, MUCError>> queryRoomInformation(
    JID roomJID,
  ) async {
    // Room features can change as soon as we join or submit the owner form.
    // Do not cache the pre-join policy for the lifetime of the connection.
    final result = await getAttributes()
        .getManagerById<DiscoManager>(discoManager)!
        .discoInfoQuery(roomJID, shouldCache: false);
    if (result.isType<StanzaError>()) {
      return Result(InvalidStanzaFormat());
    }
    try {
      final roomInformation = RoomInformation.fromDiscoInfo(
        discoInfo: result.get<DiscoInfo>(),
      );
      return Result(roomInformation);
    } catch (e) {
      logger.warning('Invalid disco information: $e');
      return Result(InvalidDiscoInfoResponse());
    }
  }

  /// Joins a Multi-User Chat room.
  ///
  /// Joins the specified MUC room using the provided nickname. Sends a presence
  /// stanza with the appropriate attributes to join the room. Returns a [Result]
  /// with a boolean value indicating success or failure, or an [MUCError]
  /// if applicable.
  ///
  /// With [resume], an existing occupant may receive only self-presence
  /// after stream resumption. The room need not send its subject again.
  Future<Result<bool, MUCError>> joinRoom(
    JID roomJid,
    String nick, {
    int? maxHistoryStanzas,
    bool resume = false,
  }) async {
    if (nick.isEmpty) {
      return Result(NoNicknameSpecified());
    }

    final completer = await _cacheLock
        .synchronized<Completer<Result<bool, MUCError>>>(() {
          _joins.remove(roomJid)?.result.complete(Result(RoomNotJoinedError()));
          _mucRoomCache[roomJid] = RoomState(
            roomJid: roomJid,
            nick: nick,
            joined: false,
          );

          final completer = Completer<Result<bool, MUCError>>();
          _joins[roomJid] = (result: completer, resume: resume);
          return completer;
        });

    await _sendMucJoin(roomJid, nick, maxHistoryStanzas);
    return completer.future;
  }

  Future<void> _sendMucJoin(
    JID roomJid,
    String nick,
    int? maxHistoryStanzas,
  ) async {
    // Always include <history/>: omitting it lets the MUC push its default
    // discussion history. Conversations uses maxstanzas=0 when MAM is used;
    // Gajim always sends maxchars=0. null → maxchars=0 (empty declaration).
    final historyAttrs = maxHistoryStanzas != null
        ? <String, String>{'maxstanzas': maxHistoryStanzas.toString()}
        : <String, String>{'maxchars': '0'};
    await getAttributes().sendStanza(
      StanzaDetails(
        Stanza.presence(
          to: roomJid.withResource(nick).toString(),
          children: [
            XMLNode.xmlns(
              tag: 'x',
              xmlns: mucXmlns,
              children: [XMLNode(tag: 'history', attributes: historyAttrs)],
            ),
          ],
        ),
        awaitable: false,
      ),
    );
  }

  /// Leaves a Multi-User Chat room.
  ///
  /// Leaves the specified MUC room by sending an 'unavailable' presence stanza.
  /// Removes the corresponding room entry from the cache. Returns a [Result]
  /// with a boolean value indicating success or failure, or an [MUCError]
  /// if applicable.
  Future<Result<bool, MUCError>> leaveRoom(JID roomJid) async {
    final nick = await _cacheLock.synchronized(() {
      final nick = _mucRoomCache[roomJid]?.nick;
      _mucRoomCache.remove(roomJid);
      _joins.remove(roomJid)?.result.complete(Result(RoomNotJoinedError()));
      return nick;
    });
    if (nick == null) {
      return Result(RoomNotJoinedError());
    }
    await getAttributes().sendStanza(
      StanzaDetails(
        Stanza.presence(
          to: roomJid.withResource(nick).toString(),
          type: 'unavailable',
        ),
        awaitable: false,
      ),
    );
    return const Result(true);
  }

  Future<RoomState?> getRoomState(JID roomJid) async {
    return _cacheLock.synchronized(() => _mucRoomCache[roomJid]);
  }

  /// Ask the room to invite [invitee] (XEP-0045 mediated invite).
  ///
  /// The room relays the stanza; this does not check whether the caller is
  /// allowed to invite. Members-only rooms still need the invitee's
  /// affiliation raised separately, or the invite arrives at someone the
  /// room will not let in.
  Future<void> invite(JID roomJid, JID invitee) async {
    await getAttributes().sendStanza(
      StanzaDetails(
        mediatedMucInviteMessage(room: roomJid, invitee: invitee),
        awaitable: false,
        shouldEncrypt: false,
      ),
    );
  }

  /// Refuse a mediated invite (XEP-0045 `<decline/>`).
  ///
  /// [inviter] is who the room should tell. Pass null when the invite did
  /// not name them.
  Future<void> declineInvitation(JID roomJid, {JID? inviter}) async {
    await getAttributes().sendStanza(
      StanzaDetails(
        mediatedMucDeclineMessage(room: roomJid, inviter: inviter),
        awaitable: false,
        shouldEncrypt: false,
      ),
    );
  }

  /// Sets the room subject (Conversations `MultiUserChatManager.setSubject`).
  ///
  /// Sends a `groupchat` message with a `<subject/>` child and no body.
  /// Encryption is disabled: subject is room metadata, not chat content.
  Future<void> setSubject(JID roomJid, String subject) async {
    await getAttributes().sendStanza(
      StanzaDetails(
        Stanza.message(
          to: roomJid.toBare().toString(),
          type: 'groupchat',
          children: [XMLNode(tag: 'subject', text: subject)],
        ),
        awaitable: false,
        shouldEncrypt: false,
      ),
    );
  }

  /// Handles a presence *error* from a room we are trying to join.
  ///
  /// Split out of `_onPresence` because the error presence has no muc#user
  /// `<x/>`, so the handler registered for that tag never sees it. Keeping the
  /// branch inside that handler meant it was dead code, and a dead branch here
  /// is not a warning: every refusal silently became a join that never
  /// completes.
  Future<StanzaHandlerData> _onPresenceError(
    Stanza presence,
    StanzaHandlerData state,
  ) async {
    final from = presence.from;
    if (from == null) return state;
    final bareFrom = JID.fromString(from).toBare();
    return _cacheLock.synchronized(() {
      // Only failures of a join we are waiting on matter. Presence errors from
      // elsewhere on the server are not ours to resolve.
      if (_mucRoomCache[bareFrom] == null) return state;
      final completer = _joins[bareFrom]?.result;
      if (completer == null || completer.isCompleted) return state;

      final MUCRequestException(:condition, :text) =
          MUCRequestException.fromStanza(presence);
      final result = Result<bool, MUCError>(switch (condition) {
        'not-allowed' => JoinForbiddenError(text),
        'not-authorized' => PasswordRequiredError(text),
        'conflict' => NicknameTakenError(text),
        'forbidden' => BannedFromRoomError(text),
        'service-unavailable' => RoomFullError(text),
        'item-not-found' => RoomNotFoundError(text),
        _ => MUCUnspecificError(condition, text),
      });

      _mucRoomCache.remove(bareFrom);
      completer.complete(result);
      _joins.remove(bareFrom);
      return StanzaHandlerData(true, false, presence, state.extensions);
    });
  }

  void _completeJoin(RoomState room) {
    room.joined = true;
    _joins.remove(room.roomJid)?.result.complete(const Result(true));
    logger.finest('${room.roomJid} is now joined');
  }

  Future<StanzaHandlerData> _onPresence(
    Stanza presence,
    StanzaHandlerData state,
  ) async {
    if (presence.from == null) {
      logger.finest('Ignoring presence as it has no from attribute');
      return state;
    }

    final from = JID.fromString(presence.from!);
    final bareFrom = from.toBare();
    return _cacheLock.synchronized(() {
      logger.finest('Lock aquired for presence from ${presence.from}');
      final room = _mucRoomCache[bareFrom];
      if (room == null) {
        logger.finest('Ignoring presence as it does not belong to a room');
        return state;
      }

      if (from.resource.isEmpty) {
        // TODO(Unknown): Handle presence from the room itself.
        logger.finest('Ignoring presence as it has no resource');
        return state;
      }

      final x = presence.firstTag('x', xmlns: mucUserXmlns)!;
      final unavailable = presence.attributes['type'] == 'unavailable';
      final statuses = x
          .findTags('status')
          .map((s) => s.attributes['code'])
          .toSet();
      final self = statuses.contains(selfPresenceStatus);
      final item = x.firstTag('item');
      // Some services announce the previous connection leaving under our
      // nick immediately before the new self-presence. This is not a kick
      // or a refusal of the pending join. Never mask an explicit removal.
      if (unavailable &&
          self &&
          from.resource == room.nick &&
          _joins.containsKey(bareFrom) &&
          x.firstTag('destroy') == null &&
          statuses.every(
            (code) => code == selfPresenceStatus || code == '333',
          )) {
        final reasons = [
          ...presence.findTags('status'),
          ...?item?.findTags('reason'),
        ];
        if (reasons.any(
          (node) =>
              node.innerText().trim().toLowerCase() ==
              'replaced by new connection',
        )) {
          return StanzaHandlerData(true, false, presence, state.extensions);
        }
      }

      // A nick change is also announced by unavailable presence. It does not
      // end membership. Other occupants may leave during the initial roster.
      if (unavailable &&
          from.resource == room.nick &&
          (x.firstTag('destroy') != null ||
              (self && !statuses.contains(nicknameChangedStatus)))) {
        _mucRoomCache.remove(bareFrom);
        _joins.remove(bareFrom)?.result.complete(Result(RoomNotJoinedError()));
        getAttributes().sendEvent(MucRoomLeftEvent(bareFrom));
        return StanzaHandlerData(true, false, presence, state.extensions);
      }
      if (item == null) return state;
      final role = Role.values.firstWhereOrNull(
        (r) => r.value == item.attributes['role'],
      );
      final affiliation = Affiliation.values.firstWhereOrNull(
        (a) => a.value == item.attributes['affiliation'],
      );
      if (role == null || affiliation == null) return state;
      final previous = room.members[from.resource];
      if (room.joined &&
          !statuses.contains(nicknameChangedStatus) &&
          ((previous != null && previous.affiliation != affiliation) ||
              statuses.contains('301') ||
              statuses.contains('321'))) {
        getAttributes().sendEvent(MucAffiliationsChangedEvent(bareFrom));
      }

      final show = unavailable
          ? null
          : PresenceShow.parse(presence.firstTag('show')?.innerText());
      final occupantId = OccupantIdData.parse(presence)?.id;

      if (self && !unavailable) {
        if (room.joined) {
          if (room.nick != from.resource ||
              room.affiliation != affiliation ||
              room.role != role) {
            // Notify us of the changed data.
            getAttributes().sendEvent(
              OwnDataChangedEvent(bareFrom, from.resource, affiliation, role),
            );
          }
        }

        // Set the data to make sure we're in sync with the MUC.
        room
          ..nick = from.resource
          ..affiliation = affiliation
          ..role = role;
        // Keep self in the roster (with show) like other clients.
        final selfMember = RoomMember(
          from.resource,
          affiliation,
          role,
          realJid: _realJidOf(item),
          occupantId: occupantId,
          show: show,
        );
        room.members[from.resource] = selfMember;
        if (room.joined) {
          getAttributes().sendEvent(MemberChangedEvent(bareFrom, selfMember));
        }
        // A new room may withhold the subject until configured.
        final join = _joins[bareFrom];
        if (role != Role.none && join != null) {
          room.created = statuses.contains(roomCreatedStatus);
          if (room.created || join.resume) _completeJoin(room);
        }
        logger.finest('Self-presence handled');
        return StanzaHandlerData(true, false, presence, state.extensions);
      }

      if (unavailable) {
        if (!statuses.contains(nicknameChangedStatus)) {
          room.members.remove(from.resource);
          if (room.joined) {
            getAttributes().sendEvent(MemberLeftEvent(bareFrom, from.resource));
          }
        } else {
          final newNick = item.attributes['nick'];
          if (newNick is! String || newNick.isEmpty) return state;
          final member = RoomMember(
            newNick,
            affiliation,
            role,
            realJid: _realJidOf(item),
            occupantId: occupantId,
            show: show,
          );

          // Remove the old member.
          room.members.remove(from.resource);

          // Add the "new" member".
          room.members[newNick] = member;

          // Trigger an event.
          getAttributes().sendEvent(
            MemberChangedNickEvent(bareFrom, from.resource, newNick),
          );
        }
      } else {
        final member = RoomMember(
          from.resource,
          affiliation,
          role,
          realJid: _realJidOf(item),
          occupantId: occupantId,
          show: show,
        );
        logger.finest('Got presence from ${from.resource} in $bareFrom');
        if (room.joined) {
          if (room.members.containsKey(from.resource)) {
            getAttributes().sendEvent(MemberChangedEvent(bareFrom, member));
          } else {
            getAttributes().sendEvent(MemberJoinedEvent(bareFrom, member));
          }
        }

        room.members[from.resource] = member;
        logger.finest('${from.resource} added to the member list');
      }

      logger.finest('Ran through');
      return StanzaHandlerData(true, false, presence, state.extensions);
    });
  }

  Future<StanzaHandlerData> _onMessageSent(
    Stanza message,
    StanzaHandlerData state,
  ) async {
    if (message.to == null) {
      return state;
    }
    final toJid = JID.fromString(message.to!);

    return _cacheLock.synchronized(() {
      if (!_mucRoomCache.containsKey(toJid)) {
        return state;
      }

      _mucRoomCache[toJid]!.pendingMessages.add((
        message.id!,
        state.extensions.get<StableIdData>()?.originId,
      ));
      return state;
    });
  }

  Future<StanzaHandlerData> _onMessage(
    Stanza message,
    StanzaHandlerData state,
  ) async {
    // Before the room-cache lookup. A mediated invite arrives from a room
    // we have not joined, so it is not in [_mucRoomCache], and it is not a
    // message to store.
    final invitation = parseMediatedMucInvitation(message);
    if (invitation != null) {
      getAttributes().sendEvent(MucInvitationReceivedEvent(invitation));
      return StanzaHandlerData(true, false, message, state.extensions);
    }

    final fromJid = JID.fromString(message.from!);
    final roomJid = fromJid.toBare();
    return _cacheLock.synchronized(() {
      logger.finest('Lock aquired for message from ${message.from}');
      final roomState = _mucRoomCache[roomJid];
      if (message.type == 'chat' && fromJid.isFull() && roomState != null) {
        state.extensions.set(
          MucPrivateMessageData(
            roomState.joined ? roomState.members[fromJid.resource] : null,
          ),
        );
        return state;
      }
      if (roomState == null) {
        return state;
      }

      // Conversations MessageParser: subject without thread ends join / updates
      // topic. A subject+thread combo is not treated as the room topic.
      final subjectTag = message.firstTag('subject');
      if (message.type == 'groupchat' &&
          subjectTag != null &&
          message.firstTag('thread') == null) {
        // The room subject marks the end of the join flow.
        if (!roomState.joined) {
          _completeJoin(roomState);
        }

        final subject = subjectTag.innerText();
        if (roomState.subject != subject) {
          roomState.subject = subject;
          getAttributes().sendEvent(RoomSubjectChangedEvent(roomJid, subject));
        }

        return StanzaHandlerData(true, false, message, state.extensions);
      } else {
        if (!roomState.joined) {
          // Ignore the discussion history.
          return StanzaHandlerData(true, false, message, state.extensions);
        }

        // Check if this is the message reflection.
        if (message.id == null) {
          return state;
        }
        final pending = (
          message.id!,
          state.extensions.get<StableIdData>()?.originId,
        );
        if (fromJid.resource == roomState.nick &&
            roomState.pendingMessages.contains(pending)) {
          // Silently drop the message.
          roomState.pendingMessages.remove(pending);

          // TODO(Unknown): Maybe send an event stating that we received the reflection.
          return StanzaHandlerData(true, false, message, state.extensions);
        }
      }

      return state;
    });
  }
}

/// Resolve an occupant, never the room itself, as a group message's sender.
/// Only use a current nickname for history if XEP-0421 confirms the occupant.
Future<JID?> resolveMucMessageSender(
  Stanza message,
  MUCManager? muc, {
  required bool live,
}) async {
  final from = forwardedAddress(message.from);
  if (message.type != 'groupchat' || from == null || !from.isFull()) {
    return null;
  }
  final users = message.findTags('x', xmlns: mucUserXmlns);
  if (users.length > 1) return null;
  JID? reported;
  if (users.isNotEmpty) {
    final items = users.single.findTags('item');
    if (items.length > 1) return null;
    if (items.isNotEmpty && items.single.attributes.containsKey('jid')) {
      final item = items.single;
      if (item.xmlns != null && item.xmlns != mucUserXmlns) return null;
      reported = _realJidOf(item);
      if (reported == null ||
          reported.local.isEmpty ||
          reported.bareCompare(from)) {
        return null;
      }
    }
  }
  if (!live && reported != null) return reported;
  final room = await muc?.getRoomState(from.toBare());
  final member = room?.members[from.resource];
  final cached = member?.realJid?.toBare();
  if (cached == null) return reported;
  if (cached.local.isEmpty || cached.bareCompare(from)) return null;
  final occupantId = OccupantIdData.parse(message)?.id;
  final cachedId = member?.occupantId;
  if (!live && (occupantId == null || cachedId == null)) return null;
  // Do not start a session for either identity on conflicting live evidence.
  if (occupantId != null && cachedId != null && occupantId != cachedId) {
    return null;
  }
  if (reported != null && reported != cached) return null;
  return cached;
}

/// Real bare JID from a MUC `<item jid='…'/>`, or null when withheld.
JID? _realJidOf(XMLNode item) {
  final raw = item.attributes['jid'];
  if (raw is! String) return null;
  final jid = forwardedAddress(raw.trim())?.toBare();
  if (jid == null || jid.toString().contains(RegExp(r'\s'))) return null;
  return jid;
}
