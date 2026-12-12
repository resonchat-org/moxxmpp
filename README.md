# moxxmpp

A pure-Dart XMPP library.

The TCP transport (RFC 6120 and XEP-0368) is `package:moxxmpp/socket_tcp.dart`.
It stays out of the main library because it imports `dart:io`.

Documentation is available [here](https://docs.moxxy.org/moxxmpp/index.html).

## Examples

- `example_flutter`: a Flutter example

## License

This fork includes [moxlib](https://codeberg.org/moxxy/moxlib)'s
`lib/src/util/result.dart` and ships with the [GPL-3.0 license](LICENSE).
The [upstream MIT notice](LICENSE.upstream) applies to the original moxxmpp code.
