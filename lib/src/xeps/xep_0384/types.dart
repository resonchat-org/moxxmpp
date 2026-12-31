import 'package:omemo_dart/omemo_dart.dart';

import 'package:moxxmpp/src/managers/data.dart';

/// A simple wrapper class for defining elements that should not be encrypted.
class DoNotEncrypt {
  const DoNotEncrypt(this.tag, this.xmlns);

  /// The tag of the element.
  final String tag;

  /// The xmlns attribute of the element.
  final String xmlns;
}

/// An encryption error caused by OMEMO.
class OmemoEncryptionError {
  const OmemoEncryptionError(this.deviceEncryptionErrors);

  /// See omemo_dart's EncryptionResult for info on this field.
  final Map<String, List<EncryptToJidError>> deviceEncryptionErrors;
}

/// Local-only recipient restriction, never serialized into the message.
class OmemoReviewedDevices extends StanzaHandlerExtension {
  OmemoReviewedDevices(Map<String, Map<int, String>> devices)
    : devices = Map.unmodifiable({
        for (final e in devices.entries)
          e.key: Map<int, String>.unmodifiable(e.value),
      });
  final Map<String, Map<int, String>> devices;
}

class OmemoData extends StanzaHandlerExtension {
  OmemoData(this.newRatchets, this.replacedRatchets);

  final Map<String, List<int>> newRatchets;

  final Map<String, List<int>> replacedRatchets;
}
