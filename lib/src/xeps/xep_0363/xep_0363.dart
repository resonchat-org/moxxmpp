import 'package:collection/collection.dart';
import 'package:meta/meta.dart';

import 'package:moxxmpp/src/managers/base.dart';
import 'package:moxxmpp/src/managers/namespaces.dart';
import 'package:moxxmpp/src/namespaces.dart';
import 'package:moxxmpp/src/stanza.dart';
import 'package:moxxmpp/src/stringxml.dart';
import 'package:moxxmpp/src/util/result.dart';
import 'package:moxxmpp/src/xeps/xep_0030/types.dart';
import 'package:moxxmpp/src/xeps/xep_0030/xep_0030.dart';
import 'package:moxxmpp/src/xeps/xep_0363/errors.dart';

const allowedHTTPHeaders = ['authorization', 'cookie', 'expires'];

class HttpFileUploadSlot {
  const HttpFileUploadSlot(this.putUrl, this.getUrl, this.headers);
  final String putUrl;
  final String getUrl;
  final Map<String, String> headers;
}

/// Strips out all newlines from [value].
String _stripNewlinesFromString(String value) {
  return value.replaceAll('\n', '').replaceAll('\r', '');
}

/// Prepares a list of headers by removing newlines from header names and values
/// and also removes any headers that are not allowed by the XEP.
@visibleForTesting
Map<String, String> prepareHeaders(Map<String, String> headers) {
  return headers.map((key, value) {
    return MapEntry(
      _stripNewlinesFromString(key),
      _stripNewlinesFromString(value),
    );
  })..removeWhere((key, _) => !allowedHTTPHeaders.contains(key.toLowerCase()));
}

class HttpFileUploadManager extends XmppManagerBase {
  HttpFileUploadManager() : super(httpFileUploadManager);

  /// Returns whether the entity provided an identity that tells us that we can ask it
  /// for an HTTP upload slot.
  bool _containsFileUploadIdentity(DiscoInfo info) {
    return info.identities.any(
      (id) => id.category == 'store' && id.type == 'file',
    );
  }

  /// Extract the maximum filesize in octets from the disco response. Returns null
  /// if none was specified.
  int? _getMaxFileSize(DiscoInfo info) {
    for (final form in info.extendedInfo) {
      for (final field in form.fields) {
        if (field.varAttr == 'max-file-size') {
          final value = field.values.firstOrNull;
          final size = value == null ? null : int.tryParse(value);
          if (size != null && size >= 0) return size;
        }
      }
    }

    return null;
  }

  // Discovery owns the stream cache. An explicit refresh may remove or
  // replace a previously advertised upload service.
  Future<DiscoInfo?> _service() async {
    final disco = getAttributes().getManagerById<DiscoManager>(discoManager)!;
    DiscoInfo? find() => disco.serverItems.values.firstWhereOrNull(
      (info) =>
          info.jid != null &&
          _containsFileUploadIdentity(info) &&
          info.features.contains(httpFileUploadXmlns),
    );
    final known = find();
    if (known != null) return known;
    await disco.ensureDiscoSweep();
    return find();
  }

  @override
  Future<bool> isSupported() async => await _service() != null;

  /// Request a slot to upload a file to. [filename] is the file's name and [filesize] is
  /// the file's size in octets. [contentType] is optional and refers to the file's
  /// Mime type.
  /// Returns an [HttpFileUploadSlot] or an [HttpFileUploadError].
  Future<Result<HttpFileUploadSlot, HttpFileUploadError>> requestUploadSlot(
    String filename,
    int filesize, {
    String? contentType,
  }) async {
    final service = await _service();
    if (service == null) return Result(NoEntityKnownError());
    final limit = _getMaxFileSize(service);
    if (limit != null && filesize > limit) {
      logger.warning(
        'Attempted to request HTTP File Upload slot for a file that exceeds the filesize limit',
      );
      return Result(FileTooBigError());
    }

    final attrs = getAttributes();
    final response = await attrs.sendStanza(
      StanzaDetails(
        Stanza.iq(
          to: service.jid.toString(),
          type: 'get',
          children: [
            XMLNode.xmlns(
              tag: 'request',
              xmlns: httpFileUploadXmlns,
              attributes: {
                'filename': filename,
                'size': filesize.toString(),
                if (contentType != null) 'content-type': contentType,
              },
            ),
          ],
        ),
      ),
    );

    if (response == null || response.attributes['type'] != 'result') {
      return Result(UnknownHttpFileUploadError());
    }
    final slot = response.firstTag('slot', xmlns: httpFileUploadXmlns);
    final put = slot?.firstTag('put');
    final putUrl = put?.attributes['url'];
    final getUrl = slot?.firstTag('get')?.attributes['url'];
    bool validUrl(String value) {
      final uri = Uri.tryParse(value);
      return uri != null &&
          uri.host.isNotEmpty &&
          (uri.scheme == 'https' || uri.scheme == 'http');
    }

    if (put == null ||
        putUrl is! String ||
        getUrl is! String ||
        !validUrl(putUrl) ||
        !validUrl(getUrl)) {
      return Result(UnknownHttpFileUploadError());
    }
    final headers = <String, String>{};
    for (final header in put.findTags('header')) {
      final name = header.attributes['name'];
      if (name is String) headers[name] = header.innerText();
    }
    return Result(HttpFileUploadSlot(putUrl, getUrl, prepareHeaders(headers)));
  }
}
