// Two desktop services over D-Bus, without starting any program: the XDG desktop portal's file
// chooser (org.freedesktop.portal.FileChooser.OpenFile, as open_uri.dart opens links) and a
// desktop notification (org.freedesktop.Notifications.Notify) for an import that ends while the
// window is hidden.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:dbus/dbus.dart';

/// A file filter of the chooser: its name and glob patterns (`*.mp3`).
typedef FileFilter = ({String name, List<String> patterns});

/// The desktop has no file chooser portal (or it refused).
class FileChooserUnavailable implements Exception {
  const FileChooserUnavailable(this.reason);
  final String reason;
  @override
  String toString() => reason;
}

/// Asks the user for one file; null: cancelled. Throws [FileChooserUnavailable] without a portal.
typedef FileChooser = Future<String?> Function({required String title, required List<FileFilter> filters, String? folder, String? acceptLabel});

/// Shows a desktop notification; false: no notification service.
typedef DesktopNotifier = Future<bool> Function(String summary, String body);

const _portal = 'org.freedesktop.portal.Desktop';

/// A random `handle_token` (no other program on the bus can guess the request path from it).
String portalToken([math.Random? random]) {
  final r = random ?? math.Random.secure();
  return 'chords_${[for (var i = 0; i < 16; i++) r.nextInt(256).toRadixString(16).padLeft(2, '0')].join()}';
}

/// The portal's request object for [token] asked by the connection [uniqueName] (`:1.42` →
/// `/org/freedesktop/portal/desktop/request/1_42/<token>`), as the Request interface defines it.
String portalRequestPath(String uniqueName, String token) =>
    '/org/freedesktop/portal/desktop/request/${uniqueName.replaceFirst(':', '').replaceAll('.', '_')}/$token';

/// The XDG desktop portal's file chooser. The answer (the Request's `Response` signal) is
/// listened for on the request path computed from a random token BEFORE OpenFile is called (a
/// fast answer is never missed), only from the portal's own connection (no other program can
/// answer for it), and a request the portal moved to another path (old portals) is followed.
/// [bus] opens the connection (tests: a private bus); [wait] is how long the dialog may stay
/// open: then it is closed and null comes back.
Future<String?> chooseFileWithPortal({
  required String title,
  required List<FileFilter> filters,
  String? folder,
  String? acceptLabel,
  DBusClient Function()? bus,
  Duration wait = const Duration(hours: 1),
}) async {
  DBusClient? client;
  StreamSubscription<DBusSignal>? sub;
  String? rule;
  DBusObjectPath? request;
  String? portalOwner; // the portal instance the request went to (for Close)
  var answered = false;
  try {
    final String owner;
    try {
      // the address is parsed here: a broken DBUS_SESSION_BUS_ADDRESS is "no portal" too
      client = (bus ?? DBusClient.session)();
      var found = await client.getNameOwner(_portal).timeout(const Duration(seconds: 10));
      if (found == null || found.isEmpty) {
        // the portal is started on demand (D-Bus activation); GetNameOwner never starts it
        await client.startServiceByName(_portal).timeout(const Duration(seconds: 10));
        found = await client.getNameOwner(_portal).timeout(const Duration(seconds: 10));
      }
      if (found == null || found.isEmpty) throw const FileChooserUnavailable('no desktop portal');
      owner = found;
      portalOwner = found;
    } on FileChooserUnavailable {
      rethrow;
    } on Object catch (e) {
      throw FileChooserUnavailable('$e');
    }
    final token = portalToken();
    final expected = DBusObjectPath(portalRequestPath(client.uniqueName, token));
    final paths = <DBusObjectPath>{expected};
    final answer = Completer<String?>();
    final early = <DBusSignal>[];
    var replied = false;
    void take(DBusSignal signal) {
      if (answer.isCompleted) return;
      if (signal.sender != owner) return; // only the portal answers
      if (!paths.contains(signal.path)) {
        // maybe the path an old portal hands back: decided when OpenFile replies
        if (!replied && early.length < 8) early.add(signal);
        return;
      }
      if (signal.values.length < 2) return;
      final code = signal.values[0];
      final results = signal.values[1];
      if (code is! DBusUint32 || code.value != 0 || results is! DBusDict) {
        answer.complete(null);
        return;
      }
      final uris = results.children[const DBusString('uris')];
      final list = uris is DBusVariant ? uris.value : uris;
      final first = list is DBusArray ? list.children.whereType<DBusString>().map((s) => s.value).firstOrNull : null;
      answer.complete(first == null ? null : localFilePath(first));
    }

    sub = DBusSignalStream(client, sender: owner, interface: 'org.freedesktop.portal.Request', name: 'Response').listen(
      take,
      onError: (Object _) {
        if (!answer.isCompleted) answer.complete(null);
      },
      onDone: () {
        if (!answer.isCompleted) answer.complete(null);
      },
    );
    final options = <String, DBusValue>{
      'handle_token': DBusString(token),
      'modal': const DBusBoolean(true),
      'multiple': const DBusBoolean(false),
      if (acceptLabel != null) 'accept_label': DBusString(acceptLabel),
      if (filters.isNotEmpty)
        'filters': DBusArray(DBusSignature('(sa(us))'), [
          for (final f in filters)
            DBusStruct([
              DBusString(f.name),
              DBusArray(DBusSignature('(us)'), [
                for (final g in f.patterns) DBusStruct([const DBusUint32(0), DBusString(g)]),
              ]),
            ]),
        ]),
      if (folder != null) 'current_folder': DBusArray.byte([...utf8.encode(folder), 0]),
    };
    DBusMethodSuccessResponse reply;
    try {
      // the subscription is in place on the bus before the portal hears of the request (the bus
      // handles one connection's messages in order; this AddMatch is answered first)
      final match = "type='signal',sender='$owner',interface='org.freedesktop.portal.Request',member='Response'";
      await client
          .callMethod(destination: 'org.freedesktop.DBus', path: DBusObjectPath('/org/freedesktop/DBus'), interface: 'org.freedesktop.DBus', name: 'AddMatch', values: [DBusString(match)], replySignature: DBusSignature(''))
          .timeout(const Duration(seconds: 10));
      rule = match; // only a rule the bus accepted is removed again
      request = expected;
      reply = await client
          .callMethod(
            destination: owner, // the same portal instance the Response filter listens to
            path: DBusObjectPath('/org/freedesktop/portal/desktop'),
            interface: 'org.freedesktop.portal.FileChooser',
            name: 'OpenFile',
            values: [const DBusString(''), DBusString(title), DBusDict.stringVariant(options)],
            replySignature: DBusSignature('o'),
          )
          .timeout(const Duration(seconds: 10));
    } on Object catch (e) {
      if (answer.isCompleted) {
        answered = true; // the portal answered already: nothing to close
        return await answer.future;
      }
      throw FileChooserUnavailable('$e');
    }
    final handle = reply.returnValues.first as DBusObjectPath;
    replied = true;
    if (handle != expected) {
      paths.add(handle);
      request = handle;
      for (final s in early) {
        take(s);
      }
    }
    early.clear();
    // the dialog waits for the user, [wait] at most
    final picked = await answer.future.timeout(wait, onTimeout: () => null);
    answered = answer.isCompleted;
    return picked;
  } on FileChooserUnavailable {
    rethrow;
  } on Object {
    return null;
  } finally {
    final c = client;
    if (c != null) {
      // never answered (timed out, cancelled): the portal closes its dialog
      if (!answered && request != null) {
        try {
          await c.callMethod(destination: portalOwner ?? _portal, path: request, interface: 'org.freedesktop.portal.Request', name: 'Close', replySignature: DBusSignature('')).timeout(const Duration(seconds: 2));
        } on Object {
          // gone already
        }
      }
      try {
        await sub?.cancel().timeout(const Duration(seconds: 2));
      } on Object {
        // the bus is gone
      }
      if (rule != null) {
        try {
          await c.callMethod(destination: 'org.freedesktop.DBus', path: DBusObjectPath('/org/freedesktop/DBus'), interface: 'org.freedesktop.DBus', name: 'RemoveMatch', values: [DBusString(rule)], replySignature: DBusSignature('')).timeout(const Duration(seconds: 2));
        } on Object {
          // the bus is gone
        }
      }
      try {
        await c.close();
      } on Object {
        // closed
      }
    }
  }
}

/// A local path from a `file://` URI (also `file://localhost/…`); null for anything else: another
/// host, a relative path (`file:song.mp3`), a query, fragment, port or user, or a NUL byte.
String? localFilePath(String uri) {
  final text = uri.trim();
  // `file:song.mp3` is relative (Dart's Uri would make it `/song.mp3`)
  if (!text.toLowerCase().startsWith('file:/')) return null;
  final u = Uri.tryParse(text);
  if (u == null || u.scheme != 'file' || (u.host.isNotEmpty && u.host != 'localhost')) return null;
  if (!u.hasAbsolutePath || u.hasQuery || u.hasFragment || u.hasPort || u.userInfo.isNotEmpty) return null;
  try {
    final path = Uri(scheme: 'file', path: u.path).toFilePath();
    if (path.contains('\x00') || !path.startsWith('/')) return null;
    return path;
  } on Object {
    return null;
  }
}

/// [text] for a desktop notification: notification daemons may read the body (and some the
/// summary) as markup, and both can carry untrusted text (a file name, a helper's output, an
/// engine error), so `&`, `<` and `>` are escaped, control characters become spaces and the
/// text is cut to [max] characters.
String notificationText(String text, {int max = 400}) {
  final plain = text.replaceAll(RegExp(r'[\x00-\x1f\x7f-\x9f]'), ' ');
  final runes = plain.runes.toList();
  final cut = runes.length > max ? '${String.fromCharCodes(runes.take(max))}…' : plain;
  return cut.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');
}

Future<bool> notifyWithDbus(String summary, String body, {DBusClient Function()? bus}) async {
  DBusClient? client;
  try {
    // inside the try: a broken DBUS_SESSION_BUS_ADDRESS throws while it is parsed
    client = (bus ?? DBusClient.session)();
    await client
        .callMethod(
          destination: 'org.freedesktop.Notifications',
          path: DBusObjectPath('/org/freedesktop/Notifications'),
          interface: 'org.freedesktop.Notifications',
          name: 'Notify',
          values: [
            const DBusString('Maprisma Chords'),
            const DBusUint32(0),
            const DBusString('com.maprisma.Chords'),
            DBusString(notificationText(summary, max: 200)),
            DBusString(notificationText(body)),
            DBusArray.string(const []),
            DBusDict.stringVariant({'desktop-entry': const DBusString('com.maprisma.Chords')}),
            const DBusInt32(-1),
          ],
          replySignature: DBusSignature('u'),
        )
        .timeout(const Duration(seconds: 5));
    return true;
  } on Object {
    return false;
  } finally {
    try {
      await client?.close();
    } on Object {
      // closed
    }
  }
}
