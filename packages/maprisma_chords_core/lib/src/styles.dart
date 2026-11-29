/// Library styles (`entry.json` `"style"`): the built-in keys, own texts, and the mapping of an
/// audio file's genre tag. Shared format with Chords (the Python app): see docs/library-groups.md.
library;

/// The built-in style keys, in the order the Style… menu lists them (stored as these keys, shown
/// translated).
const builtInStyles = <String>[
  'rock',
  'pop',
  'jazz',
  'blues',
  'folk',
  'country',
  'latin',
  'classical',
  'metal',
  'reggae',
  'soul',
  'funk',
  'flamenco',
  'singer_songwriter',
  'gospel',
  'electronic',
  'hiphop',
  'world',
  'children',
  'other',
];

/// The English name of each built-in style (the translation key the window shows).
const builtInStyleNames = <String, String>{
  'rock': 'Rock',
  'pop': 'Pop',
  'jazz': 'Jazz',
  'blues': 'Blues',
  'folk': 'Folk',
  'country': 'Country',
  'latin': 'Latin',
  'classical': 'Classical',
  'metal': 'Metal',
  'reggae': 'Reggae',
  'soul': 'Soul / R&B',
  'funk': 'Funk',
  'flamenco': 'Flamenco',
  'singer_songwriter': 'Singer-songwriter',
  'gospel': 'Gospel',
  'electronic': 'Electronic',
  'hiphop': 'Hip-hop',
  'world': 'World',
  'children': 'Children’s songs',
  'other': 'Other',
};

/// The longest own style text.
const maxStyleChars = 40;

final _control = RegExp(r'[\x00-\x1f\x7f-\x9f  ]');

bool _hasControl(String s) => _control.hasMatch(s);

/// A style value as stored: a built-in key (also when [raw] is a key or a built-in's English name
/// in any case), or the trimmed own text (1–40 characters, no control characters); `null` for
/// anything else (absent, empty, too long, not a string).
String? normalizeStyle(Object? raw) {
  if (raw is! String) return null;
  final t = raw.trim();
  if (t.isEmpty || t.runes.length > maxStyleChars || _hasControl(t)) return null;
  final low = t.toLowerCase();
  if (builtInStyles.contains(low)) return low;
  for (final e in builtInStyleNames.entries) {
    if (e.value.toLowerCase() == low) return e.key;
  }
  return t;
}

/// Whether [style] is one of the built-in keys.
bool isBuiltInStyle(String? style) => style != null && builtInStyles.contains(style);

/// The case-insensitive comparison key of a style (grouping, filtering).
String styleKey(String style) => style.trim().toLowerCase();

// known genre names (lower case, `&` written as `and`, `-`/`_` as spaces) → built-in key
const _genreToStyle = <String, String>{
  // rock
  'rock': 'rock', 'hard rock': 'rock', 'classic rock': 'rock', 'soft rock': 'rock',
  'alternative': 'rock', 'alternative rock': 'rock', 'alt rock': 'rock', 'indie': 'rock',
  'indie rock': 'rock', 'punk': 'rock', 'punk rock': 'rock', 'pop punk': 'rock', 'grunge': 'rock',
  'progressive rock': 'rock', 'prog rock': 'rock', 'psychedelic rock': 'rock', 'garage rock': 'rock',
  'rock and roll': 'rock', 'rock n roll': 'rock', 'rock n\' roll': 'rock', 'rockabilly': 'rock',
  'blues rock': 'rock', 'southern rock': 'rock', 'art rock': 'rock', 'glam rock': 'rock',
  'post rock': 'rock', 'new wave': 'rock', 'britpop': 'rock', 'krautrock': 'rock', 'deutschrock': 'rock',
  // pop
  'pop': 'pop', 'pop rock': 'pop', 'dance pop': 'pop', 'synthpop': 'pop', 'synth pop': 'pop',
  'indie pop': 'pop', 'k pop': 'pop', 'kpop': 'pop', 'j pop': 'pop', 'jpop': 'pop', 'europop': 'pop',
  'teen pop': 'pop', 'schlager': 'pop', 'chanson pop': 'pop', 'easy listening': 'pop', 'top 40': 'pop',
  'oldies': 'pop', 'ballad': 'pop', 'power pop': 'pop',
  // jazz
  'jazz': 'jazz', 'smooth jazz': 'jazz', 'bebop': 'jazz', 'swing': 'jazz', 'big band': 'jazz',
  'jazz fusion': 'jazz', 'fusion': 'jazz', 'acid jazz': 'jazz', 'vocal jazz': 'jazz', 'cool jazz': 'jazz',
  'free jazz': 'jazz', 'gypsy jazz': 'jazz', 'jazz manouche': 'jazz', 'dixieland': 'jazz', 'ragtime': 'jazz',
  // blues
  'blues': 'blues', 'delta blues': 'blues', 'chicago blues': 'blues', 'electric blues': 'blues',
  'acoustic blues': 'blues', 'country blues': 'blues',
  // folk
  'folk': 'folk', 'folk rock': 'folk', 'indie folk': 'folk', 'contemporary folk': 'folk',
  'traditional folk': 'folk', 'acoustic': 'folk', 'celtic': 'folk', 'irish folk': 'folk', 'folk pop': 'folk',
  'volksmusik': 'folk', 'sea shanty': 'folk',
  // country
  'country': 'country', 'bluegrass': 'country', 'americana': 'country', 'country rock': 'country',
  'alt country': 'country', 'western': 'country', 'country and western': 'country', 'honky tonk': 'country',
  // latin
  'latin': 'latin', 'bossa nova': 'latin', 'samba': 'latin', 'salsa': 'latin', 'tango': 'latin',
  'reggaeton': 'latin', 'cumbia': 'latin', 'bachata': 'latin', 'merengue': 'latin', 'latin pop': 'latin',
  'mpb': 'latin', 'son': 'latin', 'bolero': 'latin', 'mambo': 'latin', 'cha cha': 'latin', 'latin jazz': 'latin',
  // classical
  'classical': 'classical', 'classic': 'classical', 'baroque': 'classical', 'opera': 'classical',
  'orchestral': 'classical', 'chamber music': 'classical', 'symphony': 'classical',
  'contemporary classical': 'classical', 'romantic': 'classical', 'classical guitar': 'classical',
  'early music': 'classical', 'renaissance': 'classical',
  // metal
  'metal': 'metal', 'heavy metal': 'metal', 'death metal': 'metal', 'black metal': 'metal',
  'thrash metal': 'metal', 'power metal': 'metal', 'metalcore': 'metal', 'doom metal': 'metal',
  'nu metal': 'metal', 'progressive metal': 'metal', 'speed metal': 'metal', 'symphonic metal': 'metal',
  // reggae
  'reggae': 'reggae', 'ska': 'reggae', 'dub': 'reggae', 'dancehall': 'reggae', 'roots reggae': 'reggae',
  'rocksteady': 'reggae',
  // soul / r&b
  'soul': 'soul', 'r and b': 'soul', 'randb': 'soul', 'rnb': 'soul', 'rhythm and blues': 'soul',
  'neo soul': 'soul', 'motown': 'soul', 'contemporary r and b': 'soul', 'northern soul': 'soul',
  // funk
  'funk': 'funk', 'disco': 'funk', 'p funk': 'funk', 'funk rock': 'funk', 'jazz funk': 'funk',
  // flamenco
  'flamenco': 'flamenco', 'nuevo flamenco': 'flamenco', 'rumba flamenca': 'flamenco',
  'flamenco guitar': 'flamenco',
  // singer-songwriter
  'singer songwriter': 'singer_songwriter', 'singer/songwriter': 'singer_songwriter',
  'singersongwriter': 'singer_songwriter', 'liedermacher': 'singer_songwriter', 'chanson': 'singer_songwriter',
  'cantautore': 'singer_songwriter', 'cantautor': 'singer_songwriter',
  // gospel
  'gospel': 'gospel', 'christian': 'gospel', 'worship': 'gospel', 'praise and worship': 'gospel',
  'spiritual': 'gospel', 'spirituals': 'gospel', 'ccm': 'gospel', 'christian rock': 'gospel',
  'contemporary christian': 'gospel', 'hymns': 'gospel',
  // electronic
  'electronic': 'electronic', 'electronica': 'electronic', 'edm': 'electronic', 'house': 'electronic',
  'techno': 'electronic', 'trance': 'electronic', 'dance': 'electronic', 'ambient': 'electronic',
  'drum and bass': 'electronic', 'dubstep': 'electronic', 'electro': 'electronic', 'idm': 'electronic',
  'synthwave': 'electronic', 'downtempo': 'electronic', 'trip hop': 'electronic', 'chillout': 'electronic',
  'lo fi': 'electronic', 'lofi': 'electronic', 'industrial': 'electronic',
  // hip-hop
  'hip hop': 'hiphop', 'hiphop': 'hiphop', 'rap': 'hiphop', 'trap': 'hiphop', 'gangsta rap': 'hiphop',
  'gangsta': 'hiphop', 'grime': 'hiphop',
  // world
  'world': 'world', 'world music': 'world', 'african': 'world', 'afrobeat': 'world', 'afrobeats': 'world',
  'indian': 'world', 'bollywood': 'world', 'arabic': 'world', 'klezmer': 'world', 'fado': 'world',
  'ethnic': 'world', 'world fusion': 'world', 'balkan': 'world', 'highlife': 'world',
  // children
  'children\'s': 'children', 'children': 'children', 'childrens': 'children', 'children\'s music': 'children',
  'childrens music': 'children', 'kids': 'children', 'kids music': 'children', 'kinderlieder': 'children',
  'kindermusik': 'children', 'nursery rhymes': 'children',
  // other
  'other': 'other', 'misc': 'other', 'miscellaneous': 'other',
};

// a word inside a longer genre name, checked in this order ("Thrash Metal Rock" → metal first)
const _genreWords = <(String, String)>[
  ('metal', 'metal'),
  ('flamenco', 'flamenco'),
  ('gospel', 'gospel'),
  ('reggae', 'reggae'),
  ('hip hop', 'hiphop'),
  ('rap', 'hiphop'),
  ('jazz', 'jazz'),
  ('blues', 'blues'),
  ('soul', 'soul'),
  ('funk', 'funk'),
  ('country', 'country'),
  ('folk', 'folk'),
  ('latin', 'latin'),
  ('classical', 'classical'),
  ('electro', 'electronic'),
  ('house', 'electronic'),
  ('techno', 'electronic'),
  ('punk', 'rock'),
  ('rock', 'rock'),
  ('pop', 'pop'),
];

String _genreForm(String s) => s
    .toLowerCase()
    .replaceAll('&', ' and ')
    .replaceAll(RegExp(r"[-_.]"), ' ')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// The style for an audio file's genre tag: a built-in key when it is a known genre name (any case,
/// e.g. "Rock", "Hard Rock" → `rock`, "R&B" / "Soul" → `soul`; a tag listing several, "Rock; Pop",
/// uses the first known one), else the tag itself as own text when it is short and printable;
/// `null` when there is no usable tag.
String? styleFromGenre(String? genre) {
  if (genre == null) return null;
  final parts = [
    for (final part in genre.split(RegExp(r'[;,\x00]')))
      if (part.trim().isNotEmpty) part.trim(),
  ];
  if (parts.isEmpty) return null;
  for (final part in parts) {
    final known = _genreToStyle[_genreForm(part)];
    if (known != null) return known;
  }
  for (final part in parts) {
    final words = ' ${_genreForm(part)} ';
    for (final (word, style) in _genreWords) {
      if (words.contains(' $word ')) return style;
    }
  }
  // ID3v1 numbers that were not resolved ("(17)") are no style
  if (RegExp(r'^\(?\d+\)?$').hasMatch(parts.first)) return null;
  return normalizeStyle(parts.first);
}
