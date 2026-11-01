import 'package:moxxmpp/src/managers/base.dart';
import 'package:moxxmpp/src/managers/data.dart';
import 'package:moxxmpp/src/managers/handlers.dart';
import 'package:moxxmpp/src/managers/namespaces.dart';
import 'package:moxxmpp/src/managers/priorities.dart';
import 'package:moxxmpp/src/message.dart';
import 'package:moxxmpp/src/namespaces.dart';
import 'package:moxxmpp/src/stanza.dart';
import 'package:moxxmpp/src/stringxml.dart';

/// Primary language subtag of [tag] (`zh-Hans` → `zh`), lowercased.
///
/// RFC 5646 tags are compared case-insensitively. Regional variants of the
/// same language match; this does not treat `zh` and `yue` as the same.
String xmppLanguagePrimary(String tag) {
  final trimmed = tag.trim().toLowerCase().replaceAll('_', '-');
  if (trimmed.isEmpty) return '';
  return trimmed.split('-').first;
}

/// Whether [a] and [b] are the same language for XEP-0171 body selection.
bool xmppLanguageTagsMatch(String a, String b) {
  final left = xmppLanguagePrimary(a);
  final right = xmppLanguagePrimary(b);
  return left.isNotEmpty && left == right;
}

/// One translation a remote entity already wrote onto a message.
///
/// The text lives in the `<body xml:lang='destination_lang'>`, not in the
/// `<translation/>` hint. This client does not write these elements.
class LanguageTranslation {
  const LanguageTranslation({
    required this.destinationLang,
    required this.text,
    this.sourceLang,
    this.engine,
    this.dictionary,
    this.charset,
    this.reviewed = false,
  });

  /// `destination_lang`. Required by the schema.
  final String destinationLang;

  /// The translated `<body xml:lang='destination_lang'>` text.
  final String text;

  final String? sourceLang;
  final String? engine;
  final String? dictionary;
  final String? charset;

  /// `reviewed='true'`: machine translation a human has checked.
  final bool reviewed;
}

/// XEP-0171 Direct Translation payload read from an incoming message.
///
/// [sourceBody] is the original text (the body that is not a destination
/// language). Nothing here is written onto a stanza this client sends.
///
/// IQ discovery / request / response (§4.2–4.3) are not implemented.
class LangTransData implements StanzaHandlerExtension {
  const LangTransData({
    required this.translations,
    this.sourceLang,
    this.sourceBody,
  });

  final List<LanguageTranslation> translations;

  /// Language of the original body, when known.
  final String? sourceLang;

  /// Original body text, when this was parsed from a stanza.
  final String? sourceBody;

  /// Reads `<x xmlns='urn:xmpp:langtrans'/>` and the matching bodies.
  ///
  /// Returns null when the element is absent or names no destination that
  /// has a body.
  static LangTransData? fromStanza(XMLNode stanza) {
    final x = stanza.firstTag('x', xmlns: langtransXmlns);
    if (x == null) return null;

    final hints = <_Hint>[];
    for (final child in x.children) {
      if (child.tag != 'translation') continue;
      final dest = _attr(child, 'destination_lang');
      if (dest == null) continue;
      hints.add(
        _Hint(
          destinationLang: dest,
          sourceLang: _attr(child, 'source_lang'),
          engine: _attr(child, 'engine'),
          dictionary: _attr(child, 'dictionary'),
          charset: _attr(child, 'charset'),
          reviewed: _flag(child.attributes['reviewed']),
        ),
      );
    }
    if (hints.isEmpty) return null;

    final bodies = stanza.findTags('body');
    final destinations = [for (final h in hints) h.destinationLang];
    final sourceBody = _sourceBody(bodies, hints, destinations);
    final items = <LanguageTranslation>[];
    for (final hint in hints) {
      final text = _bodyFor(bodies, hint.destinationLang);
      if (text == null || text.isEmpty) continue;
      items.add(
        LanguageTranslation(
          destinationLang: xmppLanguagePrimary(hint.destinationLang),
          text: text,
          sourceLang: hint.sourceLang == null
              ? null
              : xmppLanguagePrimary(hint.sourceLang!),
          engine: hint.engine,
          dictionary: hint.dictionary,
          charset: hint.charset,
          reviewed: hint.reviewed,
        ),
      );
    }
    if (items.isEmpty) return null;

    final sourceLang =
        _sharedSource(hints) ?? _sourceLangOf(bodies, destinations);
    return LangTransData(
      translations: items,
      sourceLang: sourceLang == null || sourceLang.isEmpty
          ? null
          : xmppLanguagePrimary(sourceLang),
      sourceBody: sourceBody,
    );
  }
}

class _Hint {
  const _Hint({
    required this.destinationLang,
    this.sourceLang,
    this.engine,
    this.dictionary,
    this.charset,
    this.reviewed = false,
  });

  final String destinationLang;
  final String? sourceLang;
  final String? engine;
  final String? dictionary;
  final String? charset;
  final bool reviewed;
}

String? _attr(XMLNode node, String name) {
  final raw = node.attributes[name];
  if (raw == null) return null;
  final text = raw.toString().trim();
  return text.isEmpty ? null : text;
}

bool _flag(Object? raw) {
  final text = raw?.toString().trim().toLowerCase();
  return text == 'true' || text == '1';
}

String? _bodyFor(List<XMLNode> bodies, String lang) {
  for (final body in bodies) {
    final tag = _attr(body, 'xml:lang');
    if (tag != null && xmppLanguageTagsMatch(tag, lang)) {
      return body.innerText();
    }
  }
  return null;
}

/// Body that is the original: matching `source_lang`, else a body whose
/// language is not a destination, else a body with no `xml:lang`.
String? _sourceBody(
  List<XMLNode> bodies,
  List<_Hint> hints,
  List<String> destinations,
) {
  final sources = {
    for (final hint in hints)
      if (hint.sourceLang != null) hint.sourceLang!,
  };
  for (final source in sources) {
    final text = _bodyFor(bodies, source);
    if (text != null) return text;
  }
  for (final body in bodies) {
    final tag = _attr(body, 'xml:lang');
    if (tag == null) return body.innerText();
    final isDestination = destinations.any(
      (dest) => xmppLanguageTagsMatch(dest, tag),
    );
    if (!isDestination) return body.innerText();
  }
  return bodies.isEmpty ? null : bodies.first.innerText();
}

String? _sharedSource(List<_Hint> hints) {
  String? source;
  for (final hint in hints) {
    final lang = hint.sourceLang;
    if (lang == null) continue;
    if (source == null) {
      source = lang;
      continue;
    }
    if (!xmppLanguageTagsMatch(source, lang)) return source;
  }
  return source;
}

String? _sourceLangOf(List<XMLNode> bodies, List<String> destinations) {
  for (final body in bodies) {
    final tag = _attr(body, 'xml:lang');
    if (tag == null) continue;
    final isDestination = destinations.any(
      (dest) => xmppLanguageTagsMatch(dest, tag),
    );
    if (!isDestination) return tag;
  }
  return null;
}

/// Parses XEP-0171 Direct Translation on incoming messages.
///
/// Does not advertise as a provider, does not answer translation IQs, and
/// does not send discovery or translation requests.
class LanguageTranslationManager extends XmppManagerBase {
  LanguageTranslationManager() : super(languageTranslationManager);

  @override
  List<StanzaHandler> getIncomingStanzaHandlers() => [
    StanzaHandler(
      stanzaTag: 'message',
      tagName: 'x',
      tagXmlns: langtransXmlns,
      callback: _onMessage,
      priority: messageExtensionPriority,
    ),
  ];

  @override
  Future<bool> isSupported() async => true;

  Future<StanzaHandlerData> _onMessage(
    Stanza stanza,
    StanzaHandlerData state,
  ) async {
    final parsed = LangTransData.fromStanza(stanza);
    if (parsed == null) return state;
    state.extensions.set(parsed);
    final source = parsed.sourceBody;
    if (source != null) {
      state.extensions.set(MessageBodyData(source, xmlLang: parsed.sourceLang));
    }
    return state;
  }
}
