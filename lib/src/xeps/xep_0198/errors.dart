import 'package:moxxmpp/src/errors.dart';
import 'package:moxxmpp/src/negotiators/negotiator.dart';

/// The server claimed to resume a different stream or omitted its counter.
class InvalidStreamResumptionError extends NegotiatorError {
  @override
  bool isRecoverable() => true;
}

/// Triggered by the StreamManagementManager when an ack request times out.
class StreamManagementAckTimeoutError extends XmppError {
  @override
  bool isRecoverable() => true;
}
