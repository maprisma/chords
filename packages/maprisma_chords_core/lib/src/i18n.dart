// The window's interface languages (the family's 8). The catalogs come from translations/*.json
// through tools/gen-translations (translations_generated.dart). When the core package lands
// with its own i18n (plan §2), this file can re-export the core's tr/trf instead.
import 'dart:io';

import 'translations_generated.dart';

const languageNames = <String, String>{
  'en': 'English', 'de': 'Deutsch', 'fr': 'Français', 'es': 'Español',
  'it': 'Italiano', 'pt': 'Português', 'nl': 'Nederlands', 'pl': 'Polski',
};

String systemLanguage(Map<String, String> environment) {
  final locale = ['LC_ALL', 'LC_MESSAGES', 'LANG']
      .map((key) => environment[key] ?? '')
      .firstWhere((value) => value.isNotEmpty, orElse: () => 'en');
  final code = locale.split(RegExp('[_ .@-]')).first.toLowerCase();
  return languageNames.containsKey(code) ? code : 'en';
}

String currentLanguage = 'en';

void configureLanguage(String? setting, [Map<String, String>? environment]) {
  currentLanguage = setting != null && languageNames.containsKey(setting) ? setting : systemLanguage(environment ?? Platform.environment);
}

/// [english] in the current language (the English text is the key).
String tr(String english) => catalogs[currentLanguage]?[english] ?? english;

/// [tr] with {0}, {1}, … filled in.
String trf(String english, List<Object?> values) => tr(english).replaceAllMapped(RegExp(r'\{(\d+)\}'), (match) {
  final index = int.parse(match[1]!);
  return index < values.length ? '${values[index]}' : match[0]!;
});

/// One language's catalog (tests check that every text is in it).
Map<String, String> catalogFor(String code) => catalogs[code] ?? const {};
