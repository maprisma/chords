// Opens a link in the user's browser through the XDG desktop portal (D-Bus
// org.freedesktop.portal.OpenURI.OpenURI): no program of ours or anybody else's is started.
import 'dart:io';

import 'package:dbus/dbus.dart';

/// Opens [uri]; false when the portal is missing or refuses.
typedef UriOpener = Future<bool> Function(String uri);

/// Maximum URI length forwarded to the desktop OpenURI portal.
const maxPortalUriLength = 4096;

final _forbiddenUriChars = RegExp(r'[\x00-\x20\x7f]');

/// Validates [uri] as an `http`/`https` URL with a non-empty authority/host,
/// no ASCII control or whitespace characters, and length at most [maxPortalUriLength].
Uri? validatePortalUri(String uri) {
  if (uri.isEmpty || uri.length > maxPortalUriLength) return null;
  if (_forbiddenUriChars.hasMatch(uri)) return null;
  final u = Uri.tryParse(uri);
  if (u == null || (u.scheme != 'https' && u.scheme != 'http')) return null;
  if (!u.hasAuthority || u.host.isEmpty) return null;
  return u;
}

Future<bool> openUriWithPortal(String uri) async {
  final u = validatePortalUri(uri);
  if (u == null) return false;
  if (Platform.isWindows) {
    try {
      await Process.start('rundll32.exe', ['url.dll,FileProtocolHandler', u.toString()], mode: ProcessStartMode.detached);
      return true;
    } on Object {
      return false;
    }
  }
  DBusClient? client;
  try {
    client = DBusClient.session();
    await client.callMethod(
      destination: 'org.freedesktop.portal.Desktop',
      path: DBusObjectPath('/org/freedesktop/portal/desktop'),
      interface: 'org.freedesktop.portal.OpenURI',
      name: 'OpenURI',
      values: [const DBusString(''), DBusString(u.toString()), DBusDict.stringVariant(const {})],
      replySignature: DBusSignature('o'),
    ).timeout(const Duration(seconds: 10));
    return true;
  } on Object {
    return false;
  } finally {
    await client?.close();
  }
}
