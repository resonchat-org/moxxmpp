import 'dart:async';
import 'dart:collection';

import 'package:meta/meta.dart';
import 'package:synchronized/synchronized.dart';

import 'package:moxxmpp/src/connection.dart';
import 'package:moxxmpp/src/events.dart';
import 'package:moxxmpp/src/managers/base.dart';
import 'package:moxxmpp/src/managers/data.dart';
import 'package:moxxmpp/src/managers/handlers.dart';
import 'package:moxxmpp/src/managers/namespaces.dart';
import 'package:moxxmpp/src/managers/priorities.dart';
import 'package:moxxmpp/src/namespaces.dart';
import 'package:moxxmpp/src/negotiators/namespaces.dart';
import 'package:moxxmpp/src/stanza.dart';
import 'package:moxxmpp/src/stringxml.dart';
import 'package:moxxmpp/src/util/typed_map.dart';
import 'package:moxxmpp/src/xeps/xep_0198/errors.dart';
import 'package:moxxmpp/src/xeps/xep_0198/negotiator.dart';
import 'package:moxxmpp/src/xeps/xep_0198/nonzas.dart';
import 'package:moxxmpp/src/xeps/xep_0198/state.dart';
import 'package:moxxmpp/src/xeps/xep_0198/types.dart';

const xmlUintMax = 4294967296; // 2**32

/// XEP-0198 uses an unsigned 32-bit decimal counter.
int? handledCount(XMLNode node) {
  final raw = node.attributes['h'];
  if (raw is! String) return null;
  final h = int.tryParse(raw, radix: 10);
  return h != null && h >= 0 && h < xmlUintMax ? h : null;
}

typedef StanzaAckedCallback = bool Function(Stanza stanza);

class StreamManagementManager extends XmppManagerBase {
  StreamManagementManager({this.ackTimeout = const Duration(seconds: 30)})
    : super(smManager);

  /// The queue of stanzas that are not (yet) acked
  final Map<int, SMQueueEntry> _unackedStanzas = {};

  /// Commitable state of the StreamManagementManager
  StreamManagementState _state = const StreamManagementState(0, 0);

  /// Mutex lock for _state
  final Lock _stateLock = Lock();

  /// If the have enabled SM on the stream yet
  bool _streamManagementEnabled = false;

  /// If the current stream has been resumed;
  bool _streamResumed = false;

  /// The time in which the response to an ack is still valid. Counts as a timeout
  /// otherwise
  @internal
  final Duration ackTimeout;

  /// The time at which the last ack has been received
  int _lastAckTimestamp = -1;

  /// The timer to see if the connection timed out
  Timer? _ackTimer;

  // An IQ or presence increments c2s without requesting an ack. Track only
  // the sequence numbers for which we actually sent <r/>.
  final Queue<int> _pendingAcks = Queue<int>();

  /// Functions for testing
  @visibleForTesting
  Map<int, SMQueueEntry> getUnackedStanzas() => _unackedStanzas;

  @visibleForTesting
  Future<int> getPendingAcks() async => _pendingAcks.length;

  @override
  Future<void> onData() async {
    if (_pendingAcks.isNotEmpty) _resetAckTimer();
  }

  /// Called when a stanza has been acked to decide whether we should trigger a
  /// StanzaAckedEvent.
  ///
  /// Return true when the stanza should trigger this event. Return false if not.
  @visibleForOverriding
  bool shouldTriggerAckedEvent(Stanza stanza) {
    return false;
  }

  @override
  Future<bool> isSupported() async {
    return getAttributes()
        .getNegotiatorById<StreamManagementNegotiator>(
          streamManagementNegotiator,
        )!
        .isSupported;
  }

  /// Returns the amount of stanzas waiting to get acked
  int getUnackedStanzaCount() => _unackedStanzas.length;

  /// May be overwritten by a subclass. Should save [state] so that it can be loaded again
  /// with [this.loadState].
  Future<void> commitState() async {}
  Future<void> loadState() async {}

  Future<void> setState(StreamManagementState state) async {
    await _stateLock.synchronized(() async {
      _state = state;
      await commitState();
    });
  }

  /// Release local replay ownership after pending counter writes have settled.
  /// A replacement connection can load the saved session unless we logged out.
  Future<void> resetState({bool preserveResumption = false}) async {
    _disableStreamManagement();
    _streamResumed = false;
    await _stateLock.synchronized(() async {
      _unackedStanzas.clear();
      if (preserveResumption) return;
      _state = const StreamManagementState(0, 0);
      await commitState();
    });
  }

  StreamManagementState get state => _state;

  bool get streamResumed => _streamResumed;

  @override
  List<NonzaHandler> getNonzaHandlers() => [
    NonzaHandler(
      nonzaTag: 'r',
      nonzaXmlns: smXmlns,
      callback: _handleAckRequest,
    ),
    NonzaHandler(
      nonzaTag: 'a',
      nonzaXmlns: smXmlns,
      callback: _handleAckResponse,
    ),
  ];

  @override
  List<StanzaHandler> getIncomingPreStanzaHandlers() => [
    StanzaHandler(
      callback: _onServerStanzaReceived,
      priority: streamManagementPriority,
    ),
  ];

  @override
  List<StanzaHandler> getOutgoingPostStanzaHandlers() => [
    StanzaHandler(callback: _onClientStanzaSent),
  ];

  @override
  Future<void> onXmppEvent(XmppEvent event) async {
    if (event is StreamResumedEvent) {
      _enableStreamManagement();

      await onStreamResumed(event.h);
    } else if (event is StreamResumeFailedEvent) {
      final h = event.h;
      if (h != null) await _acknowledge(h);
      await setState(const StreamManagementState(0, 0));
    } else if (event is StreamManagementEnabledEvent) {
      _enableStreamManagement();

      await setState(
        StreamManagementState(
          0,
          0,
          resource: event.resource,
          streamResumptionId: event.id,
          streamResumptionLocation: event.location,
        ),
      );
    } else if (event is ConnectingEvent) {
      _disableStreamManagement();
      _streamResumed = false;
    } else if (event is ConnectionStateChangedEvent) {
      switch (event.state) {
        case XmppConnectionState.connected:
          // Push out all pending stanzas
          if (!_streamResumed) {
            await _resendStanzas(resumed: false);
          }
        case XmppConnectionState.error:
        case XmppConnectionState.notConnected:
        case XmppConnectionState.connecting:
          _disableStreamManagement();
      }
    }
  }

  /// Starts the timer to detect timeouts based on ack responses, if the timer
  /// is not already running.
  void _startAckTimer() {
    if (_ackTimer != null) return;

    logger.fine('Starting ack timer');
    _ackTimer = Timer.periodic(ackTimeout, _ackTimerCallback);
  }

  /// Stops the timer, if it is running.
  void _stopAckTimer() {
    logger.fine('Stopping ack timer');
    _ackTimer?.cancel();
    _ackTimer = null;
  }

  /// Resets the ack timer.
  void _resetAckTimer() {
    _stopAckTimer();
    _startAckTimer();
  }

  @visibleForTesting
  Future<void> handleAckTimeout() async {
    _stopAckTimer();
    await getAttributes().getConnection().handleError(
      StreamManagementAckTimeoutError(),
    );
  }

  /// Timer callback that checks if all acks have been answered. If not and the last
  /// response has been more that [ackTimeout] in the past, declare the session dead.
  Future<void> _ackTimerCallback(Timer timer) async {
    logger.finest('Ack timer callback called');
    final shouldTimeout =
        timer == _ackTimer &&
        _pendingAcks.isNotEmpty &&
        DateTime.now().millisecondsSinceEpoch - _lastAckTimestamp >=
            ackTimeout.inMilliseconds;
    if (shouldTimeout) {
      await handleAckTimeout();
    }
  }

  /// Wrapper around sending an <r /> nonza that starts the ack timeout timer.
  void _sendAckRequest(int sequence) {
    if (!_streamManagementEnabled) return;
    _pendingAcks.add(sequence);
    _startAckTimer();
    getAttributes().sendNonza(StreamManagementRequestNonza());
  }

  /// Resets the enablement of stream management, but __NOT__ the internal state.
  /// This is to prevent ack requests being sent before we resume or re-enable
  /// stream management.
  void _disableStreamManagement() {
    _streamManagementEnabled = false;
    _stopAckTimer();
    _pendingAcks.clear();
    logger.finest('Stream Management disabled');
  }

  /// Enables support for XEP-0198 stream management
  void _enableStreamManagement() {
    _stopAckTimer();
    _pendingAcks.clear();
    _streamManagementEnabled = true;
    logger.finest('Stream Management enabled');
  }

  /// Returns whether XEP-0198 stream management is enabled
  bool isStreamManagementEnabled() => _streamManagementEnabled;

  /// To be called when receiving a <r /> nonza.
  Future<bool> _handleAckRequest(XMLNode nonza) async {
    if (!_streamManagementEnabled) return false;
    final attrs = getAttributes();
    logger.finest('Sending ack response');
    await _stateLock.synchronized(() async {
      attrs.sendNonza(StreamManagementAckNonza(_state.s2c));
    });

    return true;
  }

  /// Called when we receive an <a /> nonza from the server.
  /// This is a response to the question "How many of my stanzas have you handled".
  Future<bool> _handleAckResponse(XMLNode nonza) async {
    if (!_streamManagementEnabled) return false;
    final h = handledCount(nonza);
    if (h != null) await _acknowledge(h);
    return true;
  }

  Future<void> _acknowledge(int h, {bool resuming = false}) async {
    // Sequence numbers wrap. Within the outstanding window, a small positive
    // modular distance means h follows the sequence, even across zero.
    bool acknowledged(int sequence) =>
        (h - sequence) % xmlUintMax < xmlUintMax ~/ 2;

    await _stateLock.synchronized(() async {
      _lastAckTimestamp = DateTime.now().millisecondsSinceEpoch;
      while (_pendingAcks.isNotEmpty && acknowledged(_pendingAcks.first)) {
        _pendingAcks.removeFirst();
      }
      if (_pendingAcks.isEmpty) {
        _stopAckTimer();
      } else {
        _resetAckTimer();
      }

      // Insertion order is wire order, including at rollover. Only visit
      // the acknowledged prefix instead of sorting the whole backlog.
      final handled = _unackedStanzas.keys.takeWhile(acknowledged).toList();
      for (final sequence in handled) {
        final entry = _unackedStanzas.remove(sequence)!;
        if (shouldTriggerAckedEvent(entry.stanza)) {
          getAttributes().sendEvent(StanzaAckedEvent(entry.stanza));
        }
      }

      // A replacement manager restores counters but has no replay queue.
      // Start after the last stanza the server actually handled, not after
      // writes lost with the old transport. Ordinary acks never rewind.
      if (h != _state.c2s &&
          (acknowledged(_state.c2s) || (resuming && _unackedStanzas.isEmpty))) {
        _state = _state.copyWith(c2s: h);
        await commitState();
      }
    });
  }

  /// Called whenever we receive a stanza from the server.
  Future<StanzaHandlerData> _onServerStanzaReceived(
    Stanza stanza,
    StanzaHandlerData state,
  ) async {
    if (!_streamManagementEnabled) return state;
    await _stateLock.synchronized(() async {
      _state = _state.copyWith(s2c: (_state.s2c + 1) % xmlUintMax);
      await commitState();
    });
    return state;
  }

  /// Called whenever we send a stanza.
  Future<StanzaHandlerData> _onClientStanzaSent(
    Stanza stanza,
    StanzaHandlerData state,
  ) async {
    if (!_streamManagementEnabled) return state;
    final smData = state.extensions.get<StreamManagementData>();
    await _stateLock.synchronized(() async {
      // Allocate the number and insert the packet in the same critical
      // section. Another send can arrive while commitState is doing I/O.
      final count = smData?.shouldCountStanza ?? true;
      if (count) {
        _state = _state.copyWith(c2s: (_state.c2s + 1) % xmlUintMax);
      }
      if (!(smData?.exclude ?? false)) {
        final sequence = smData?.queueId ?? _state.c2s;
        _unackedStanzas[sequence] = SMQueueEntry(stanza, state.encrypted);
        if (stanza.tag == 'message' && stanza.id != null) {
          _sendAckRequest(sequence);
        }
      }
      if (count) await commitState();
    });
    return state;
  }

  Future<void> _resendStanzas({required bool resumed}) async {
    final queueCopy = _unackedStanzas.entries.toList();
    // After a failed resume, the new stream starts its own sequence at 1.
    if (!resumed) _unackedStanzas.clear();
    for (final entry in queueCopy) {
      // IQ actions and presence belong to the previous binding. Only
      // messages can be retried as part of a newly bound stream.
      if (!resumed && entry.value.stanza.tag != 'message') continue;
      logger.finest(
        'Resending ${entry.value.stanza.tag} with id ${entry.value.stanza.attributes["id"]}',
      );
      await getAttributes().sendStanza(
        StanzaDetails(
          entry.value.stanza,
          postSendExtensions: TypedMap<StanzaHandlerExtension>.fromList([
            StreamManagementData(false, resumed ? entry.key : null),
          ]),
          awaitable: false,
          addId: false,
          // Prevent an E2EE message being encrypted again
          encrypted: entry.value.encrypted,
          shouldEncrypt: false,
        ),
      );
    }
  }

  /// To be called when the stream has been resumed
  @visibleForTesting
  Future<void> onStreamResumed(int h) async {
    _streamResumed = true;
    await _acknowledge(h, resuming: true);

    // Retransmit the rest of the queue
    await _resendStanzas(resumed: true);
  }

  /// Pings the connection open by send an ack request
  void sendAckRequestPing() {
    _sendAckRequest(_state.c2s);
  }
}
