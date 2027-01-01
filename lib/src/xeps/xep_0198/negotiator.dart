import 'package:collection/collection.dart';
import 'package:logging/logging.dart';

import 'package:moxxmpp/src/events.dart';
import 'package:moxxmpp/src/managers/namespaces.dart';
import 'package:moxxmpp/src/namespaces.dart';
import 'package:moxxmpp/src/negotiators/namespaces.dart';
import 'package:moxxmpp/src/negotiators/negotiator.dart';
import 'package:moxxmpp/src/stringxml.dart';
import 'package:moxxmpp/src/util/result.dart';
import 'package:moxxmpp/src/xeps/xep_0198/errors.dart';
import 'package:moxxmpp/src/xeps/xep_0198/nonzas.dart';
import 'package:moxxmpp/src/xeps/xep_0198/xep_0198.dart';
import 'package:moxxmpp/src/xeps/xep_0352.dart';
import 'package:moxxmpp/src/xeps/xep_0386.dart';
import 'package:moxxmpp/src/xeps/xep_0388/negotiators.dart';
import 'package:moxxmpp/src/xeps/xep_0388/xep_0388.dart';

enum _StreamManagementNegotiatorState {
  // We have not done anything yet
  ready,
  // The SM resume has been requested
  resumeRequested,
  // The SM enablement has been requested
  enableRequested,
}

/// NOTE: The stream management negotiator requires that loadState has been called on the
///       StreamManagementManager at least once before connecting, if stream resumption
///       is wanted.
class StreamManagementNegotiator extends Sasl2FeatureNegotiator
    implements Bind2FeatureNegotiatorInterface {
  StreamManagementNegotiator()
    : super(10, false, smXmlns, streamManagementNegotiator);

  /// Stream Management negotiation state.
  _StreamManagementNegotiatorState _state =
      _StreamManagementNegotiatorState.ready;

  /// Flag indicating whether the resume failed (true) or succeeded (false).
  bool _resumeFailed = false;
  bool get resumeFailed => _resumeFailed;

  /// Flag indicating whether the current stream is resumed (true) or not (false).
  bool _isResumed = false;
  bool get isResumed => _isResumed;

  /// Flag indicating that stream enablement failed
  bool _streamEnablementFailed = false;
  bool get streamEnablementFailed => _streamEnablementFailed;

  /// Logger
  final Logger _log = Logger('StreamManagementNegotiator');

  /// True if Stream Management is supported on this stream.
  bool _supported = false;
  bool get isSupported => _supported;

  /// True if we requested stream enablement inline
  bool _inlineStreamEnablementRequested = false;

  /// Cached resource for stream resumption
  String resource = '';

  @override
  bool canInlineFeature(List<XMLNode> features) {
    final sm = attributes.getManagerById<StreamManagementManager>(smManager)!;

    // We do not check here for authentication as enabling/resuming happens inline
    // with the authentication.
    if (sm.state.streamResumptionId != null && !_resumeFailed) {
      // We can try to resume the stream or enable the stream
      return features.firstWhereOrNull((child) => child.xmlns == smXmlns) !=
          null;
    } else {
      // We can try to enable SM
      return features.firstWhereOrNull(
            (child) => child.tag == 'enable' && child.xmlns == smXmlns,
          ) !=
          null;
    }
  }

  @override
  Future<void> onXmppEvent(XmppEvent event) async {
    if (event is ResourceBoundEvent) {
      resource = event.resource;
    }
  }

  @override
  bool matchesFeature(List<XMLNode> features) {
    final sm = attributes.getManagerById<StreamManagementManager>(smManager)!;

    if (sm.state.streamResumptionId != null && !_resumeFailed) {
      // We could do Stream resumption
      return super.matchesFeature(features) &&
          attributes.isAuthenticated() &&
          resource.isNotEmpty;
    } else {
      // We cannot do a stream resumption
      return super.matchesFeature(features) &&
          attributes.getConnection().resource.isNotEmpty &&
          attributes.isAuthenticated();
    }
  }

  Future<void> _onStreamResumptionFailed(XMLNode? failed) async {
    final h =
        failed != null && failed.tag == 'failed' && failed.xmlns == smXmlns
        ? handledCount(failed)
        : null;
    await attributes.sendEvent(StreamResumeFailedEvent(h: h));
    _resumeFailed = true;
    _isResumed = false;
    _state = _StreamManagementNegotiatorState.ready;
    resource = '';
    attributes.setResource('', triggerEvent: false);
  }

  Future<bool> _resume(XMLNode resumed) async {
    final sm = attributes.getManagerById<StreamManagementManager>(smManager)!;
    final id = sm.state.streamResumptionId;
    final h = handledCount(resumed);
    if (id == null ||
        resumed.xmlns != smXmlns ||
        resumed.attributes['previd'] != id ||
        h == null ||
        resource.isEmpty) {
      // The server considers the stream resumed. Stop negotiation and use a
      // fresh bind on the next connection, preserving unconfirmed messages.
      await _onStreamResumptionFailed(null);
      return false;
    }
    await attributes.sendEvent(StreamResumedEvent(h: h));

    _resumeFailed = false;
    _isResumed = true;
    attributes.setResource(resource);
    return true;
  }

  Future<void> _onStreamEnablementSuccessful(XMLNode enabled) async {
    assert(enabled.tag == 'enabled', 'The correct element must be used');
    assert(enabled.xmlns == smXmlns, 'The correct element must be used');

    final resumable = const [
      'true',
      '1',
    ].contains(enabled.attributes['resume']);
    final id = resumable ? enabled.attributes['id'] as String? : null;
    await attributes.sendEvent(
      StreamManagementEnabledEvent(
        resource: resource,
        id: id,
        location: id == null ? null : enabled.attributes['location'] as String?,
      ),
    );
  }

  void _onStreamEnablementFailed() {
    _streamEnablementFailed = true;
  }

  @override
  Future<Result<NegotiatorState, NegotiatorError>> negotiate(
    XMLNode nonza,
  ) async {
    // negotiate is only called when we matched the stream feature, so we know
    // that the server advertises it.
    _supported = true;

    // Stanzas may already arrive after binding. Only the matching XEP-0198
    // response ends the wait; dispatch intervening traffic before enabling
    // counting, in wire order.
    final expected = switch (_state) {
      _StreamManagementNegotiatorState.ready => null,
      _StreamManagementNegotiatorState.enableRequested => 'enabled',
      _StreamManagementNegotiatorState.resumeRequested => 'resumed',
    };
    if (expected != null &&
        (nonza.xmlns != smXmlns ||
            (nonza.tag != expected && nonza.tag != 'failed'))) {
      await attributes.getConnection().handleStanza(nonza);
      return const Result(NegotiatorState.ready);
    }

    switch (_state) {
      case _StreamManagementNegotiatorState.ready:
        final sm = attributes.getManagerById<StreamManagementManager>(
          smManager,
        )!;
        final srid = sm.state.streamResumptionId;
        final h = sm.state.s2c;

        // Attempt stream resumption first
        if (srid != null) {
          _log.finest(
            'Found stream resumption Id. Attempting to perform stream resumption',
          );
          _state = _StreamManagementNegotiatorState.resumeRequested;
          attributes.sendNonza(StreamManagementResumeNonza(srid, h));
        } else {
          _log.finest('Attempting to enable stream management');
          _state = _StreamManagementNegotiatorState.enableRequested;
          attributes.sendNonza(StreamManagementEnableNonza());
        }

        return const Result(NegotiatorState.ready);
      case _StreamManagementNegotiatorState.resumeRequested:
        if (nonza.tag == 'resumed') {
          if (!await _resume(nonza)) {
            return Result(InvalidStreamResumptionError());
          }
          attributes.getManagerById<CSIManager>(csiManager)?.restoreCSIState();
          return const Result(NegotiatorState.skipRest);
        } else {
          _log.info('Stream resumption failed. Proceeding with new stream...');
          await _onStreamResumptionFailed(nonza);
          return const Result(NegotiatorState.retryLater);
        }
      case _StreamManagementNegotiatorState.enableRequested:
        if (nonza.tag == 'enabled') {
          _log.finest('Stream Management enabled');
          await _onStreamEnablementSuccessful(nonza);

          return const Result(NegotiatorState.done);
        } else {
          _log.warning('Stream Management enablement failed');
          _onStreamEnablementFailed();
          return const Result(NegotiatorState.done);
        }
    }
  }

  @override
  void reset() {
    _state = _StreamManagementNegotiatorState.ready;
    _supported = false;
    _resumeFailed = false;
    _isResumed = false;
    _inlineStreamEnablementRequested = false;
    _streamEnablementFailed = false;

    super.reset();
  }

  @override
  Future<List<XMLNode>> onBind2FeaturesReceived(
    List<String> bind2Features,
  ) async {
    if (!bind2Features.contains(smXmlns)) {
      return [];
    }

    _inlineStreamEnablementRequested = true;
    return [StreamManagementEnableNonza()];
  }

  @override
  Future<void> onBind2Success(XMLNode response) async {}

  @override
  Future<List<XMLNode>> onSasl2FeaturesReceived(XMLNode sasl2Features) async {
    final inline = sasl2Features.firstTag('inline')!;
    final resume = inline.firstTag('resume', xmlns: smXmlns);

    if (resume == null) {
      return [];
    }

    final sm = attributes.getManagerById<StreamManagementManager>(smManager)!;
    final srid = sm.state.streamResumptionId;
    final h = sm.state.s2c;
    if (srid == null) {
      _log.finest('No srid');
      return [];
    }

    _state = _StreamManagementNegotiatorState.resumeRequested;
    return [StreamManagementResumeNonza(srid, h)];
  }

  @override
  Future<Result<bool, NegotiatorError>> onSasl2Success(XMLNode response) async {
    final resumed = response.firstTag('resumed', xmlns: smXmlns);
    if (resumed != null) {
      if (!await _resume(resumed)) {
        return Result(InvalidStreamResumptionError());
      }
      state = NegotiatorState.skipRest;
      attributes.removeNegotiatingFeature(smXmlns);
      attributes.removeNegotiatingFeature(bindXmlns);
      return const Result(true);
    }

    // A single SASL2 response can acknowledge the old stream and enable a
    // new one. Apply the old counter before starting the new sequence.
    if (_state == _StreamManagementNegotiatorState.resumeRequested) {
      await _onStreamResumptionFailed(
        response.firstTag('failed', xmlns: smXmlns),
      );
    }
    if (_inlineStreamEnablementRequested) {
      final enabled = response
          .firstTag('bound', xmlns: bind2Xmlns)
          ?.firstTag('enabled', xmlns: smXmlns);
      if (enabled != null) {
        await _onStreamEnablementSuccessful(enabled);
      } else {
        _onStreamEnablementFailed();
      }
    }
    state = NegotiatorState.done;
    return const Result(true);
  }

  @override
  Future<void> postRegisterCallback() async {
    final sm = attributes.getManagerById<StreamManagementManager>(smManager);
    if (sm?.state.streamResumptionId != null) {
      resource = sm!.state.resource ?? resource;
    }
    attributes
        .getNegotiatorById<Sasl2Negotiator>(sasl2Negotiator)
        ?.registerNegotiator(this);
    attributes
        .getNegotiatorById<Bind2Negotiator>(bind2Negotiator)
        ?.registerNegotiator(this);
  }
}
