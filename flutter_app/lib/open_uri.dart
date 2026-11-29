// Opens a link in the user's browser through the XDG desktop portal (D-Bus
// org.freedesktop.portal.OpenURI.OpenURI): no program of ours or anybody else's is started.
import 'package:dbus/dbus.dart';

/// Opens [uri]; false when the portal is missing or refuses.
typedef UriOpener = Future<bool> Function(String uri);

Future<bool> openUriWithPortal(String uri) async {
  final u = Uri.tryParse(uri);
  if (u == null || (u.scheme != 'https' && u.scheme != 'http')) return false;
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
