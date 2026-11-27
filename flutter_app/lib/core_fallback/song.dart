// Stand-in for the core's Song model, ChordPro and chords-over-lyrics (plan §2).
import 'dart:convert';

import 'theory.dart';

/// A chord at a character [offset] of its line's lyrics.
class ChordAt {
  const ChordAt(this.offset, this.chord);
  final int offset;
  final Chord chord;
}

/// One line: its lyrics (maybe empty: a bar line of chords only) and the chords over it.
class SongLine {
  const SongLine({this.lyrics = '', this.chords = const [], this.comment});
  final String lyrics;
  final List<ChordAt> chords;

  /// A `{c: …}` comment line instead of lyrics.
  final String? comment;

  bool get hasLyrics => lyrics.trim().isNotEmpty;

  SongLine mapChords(Chord Function(Chord) f) =>
      SongLine(lyrics: lyrics, comment: comment, chords: [for (final c in chords) ChordAt(c.offset, f(c.chord))]);
}

class SongSection {
  const SongSection({this.name = '', this.lines = const []});
  final String name;
  final List<SongLine> lines;
}

/// A chord from the engine's timeline (seconds).
class TimedChord {
  const TimedChord({required this.start, required this.end, required this.chord});
  final double start, end;

  /// Null: no chord ("N").
  final Chord? chord;
  double get length => end - start;
}

class Song {
  const Song({
    this.title = '',
    this.artist = '',
    this.key,
    this.capo = 0,
    this.tempo,
    this.sections = const [],
    this.timeline = const [],
    this.beats = const [],
  });

  final String title, artist;

  /// "G", "Em": the written key, null when unknown.
  final String? key;
  final int capo;
  final double? tempo;
  final List<SongSection> sections;
  final List<TimedChord> timeline;

  /// Beat times (seconds) from the engine; empty without audio.
  final List<double> beats;

  bool get hasLyrics => sections.any((s) => s.lines.any((l) => l.hasLyrics));

  /// Every chord once, in the order they first appear.
  List<Chord> get distinctChords {
    final seen = <Chord>{};
    final out = <Chord>[];
    for (final s in sections) {
      for (final l in s.lines) {
        for (final c in l.chords) {
          if (seen.add(c.chord)) out.add(c.chord);
        }
      }
    }
    if (out.isEmpty) {
      for (final t in timeline) {
        if (t.chord != null && seen.add(t.chord!)) out.add(t.chord!);
      }
    }
    return out;
  }

  /// All chords in order (for a practice timeline without audio).
  List<Chord> get chordSequence => [
    for (final s in sections)
      for (final l in s.lines)
        for (final c in l.chords) c.chord,
  ];

  Song copyWith({String? title, String? artist, String? key, bool clearKey = false, int? capo, double? tempo, List<SongSection>? sections, List<TimedChord>? timeline, List<double>? beats}) => Song(
    title: title ?? this.title,
    artist: artist ?? this.artist,
    key: clearKey ? null : key ?? this.key,
    capo: capo ?? this.capo,
    tempo: tempo ?? this.tempo,
    sections: sections ?? this.sections,
    timeline: timeline ?? this.timeline,
    beats: beats ?? this.beats,
  );

  Song mapChords(Chord Function(Chord) f) => copyWith(
    sections: [
      for (final s in sections) SongSection(name: s.name, lines: [for (final l in s.lines) l.mapChords(f)]),
    ],
    timeline: [for (final t in timeline) TimedChord(start: t.start, end: t.end, chord: t.chord == null ? null : f(t.chord!))],
  );

  /// The song [semitones] higher, spelled for its new key.
  Song transposed(int semitones) {
    if (semitones % 12 == 0) return this;
    final k = key == null ? null : Chord.tryParse(key!);
    final newKey = k?.transpose(semitones);
    final flats = newKey == null ? null : Note.keyUsesFlats(newKey.root, minor: newKey.isMinor);
    return mapChords((c) => c.transpose(semitones, flats: flats)).copyWith(key: newKey == null ? key : newKey.transpose(0, flats: flats).toString());
  }

  Map<String, Object?> toJson() => {
    'title': title,
    'artist': artist,
    'key': key,
    'capo': capo,
    'tempo': tempo,
    'sections': [
      for (final s in sections)
        {
          'name': s.name,
          'lines': [
            for (final l in s.lines)
              {
                'lyrics': l.lyrics,
                'comment': ?l.comment,
                'chords': [for (final c in l.chords) {'at': c.offset, 'chord': '${c.chord}'}],
              },
          ],
        },
    ],
    'timeline': [for (final t in timeline) {'start': t.start, 'end': t.end, 'chord': t.chord?.toString() ?? 'N'}],
    'beats': beats,
  };

  static Song fromJson(Object? v) {
    if (v is! Map) return const Song();
    double? d(Object? x) => x is num ? x.toDouble() : null;
    final sections = <SongSection>[];
    for (final s in (v['sections'] as List? ?? const [])) {
      if (s is! Map) continue;
      final lines = <SongLine>[];
      for (final l in (s['lines'] as List? ?? const [])) {
        if (l is! Map) continue;
        lines.add(SongLine(
          lyrics: l['lyrics'] is String ? l['lyrics'] as String : '',
          comment: l['comment'] is String ? l['comment'] as String : null,
          chords: [
            for (final c in (l['chords'] as List? ?? const []))
              if (c is Map && c['at'] is int && Chord.tryParse('${c['chord']}') != null) ChordAt(c['at'] as int, Chord.parse('${c['chord']}')),
          ],
        ));
      }
      sections.add(SongSection(name: s['name'] is String ? s['name'] as String : '', lines: lines));
    }
    return Song(
      title: v['title'] is String ? v['title'] as String : '',
      artist: v['artist'] is String ? v['artist'] as String : '',
      key: v['key'] is String ? v['key'] as String : null,
      capo: v['capo'] is int ? (v['capo'] as int).clamp(0, 12) : 0,
      tempo: d(v['tempo']),
      sections: sections,
      timeline: [
        for (final t in (v['timeline'] as List? ?? const []))
          if (t is Map && d(t['start']) != null && d(t['end']) != null) TimedChord(start: d(t['start'])!, end: d(t['end'])!, chord: Chord.tryParse('${t['chord']}')),
      ],
      beats: [for (final b in (v['beats'] as List? ?? const [])) ?d(b)],
    );
  }

  String encode() => jsonEncode(toJson());
}

enum SheetFormat { chordPro, chordsOverLyrics, unknown }

/// What kind of chord sheet [text] is.
SheetFormat detectFormat(String text) {
  final lines = text.split('\n').take(400).toList();
  if (lines.any((l) => RegExp(r'^\s*\{\s*(title|t|artist|start_of_\w+|so[vcbt]|c|comment)\s*[:}]').hasMatch(l)) ||
      RegExp(r'\[[A-H][#b]?[^\]\s]{0,8}\]').allMatches(text).length >= 2) {
    return SheetFormat.chordPro;
  }
  final chordLines = lines.where(ChordsOverLyrics.isChordLine).length;
  return chordLines >= 2 ? SheetFormat.chordsOverLyrics : SheetFormat.unknown;
}

abstract final class ChordPro {
  static final _directive = RegExp(r'^\s*\{\s*([a-z_]+)\s*(?::\s*(.*?))?\s*\}\s*$', caseSensitive: false);
  static final _inline = RegExp(r'\[([^\]]{1,16})\]');

  static Song parse(String text) {
    var title = '', artist = '';
    String? key;
    var capo = 0;
    double? tempo;
    final sections = <SongSection>[];
    var name = '';
    var lines = <SongLine>[];
    void close() {
      if (lines.isNotEmpty || name.isNotEmpty) sections.add(SongSection(name: name, lines: lines));
      lines = [];
      name = '';
    }

    for (final raw in text.replaceAll('\r', '').split('\n')) {
      final d = _directive.firstMatch(raw);
      if (d != null) {
        final word = d[1]!.toLowerCase();
        final value = (d[2] ?? '').trim();
        switch (word) {
          case 'title' || 't':
            title = value;
          case 'artist' || 'subtitle' || 'st':
            if (artist.isEmpty) artist = value;
          case 'key':
            key = value.isEmpty ? null : value;
          case 'capo':
            capo = (int.tryParse(value) ?? 0).clamp(0, 12);
          case 'tempo':
            tempo = double.tryParse(value);
          case 'c' || 'comment' || 'ci' || 'comment_italic':
            lines.add(SongLine(comment: value));
          default:
            if (word.startsWith('start_of_') || const {'sov', 'soc', 'sob', 'sot'}.contains(word)) {
              close();
              final kind = switch (word) {
                'sov' => 'verse',
                'soc' => 'chorus',
                'sob' => 'bridge',
                'sot' => 'tab',
                _ => word.substring('start_of_'.length),
              };
              name = value.isNotEmpty ? value : _cap(kind);
            } else if (word.startsWith('end_of_') || const {'eov', 'eoc', 'eob', 'eot'}.contains(word)) {
              close();
            }
        }
        continue;
      }
      if (raw.trim().startsWith('#')) continue;
      if (raw.trim().isEmpty) {
        if (lines.isNotEmpty && name.isEmpty) close();
        continue;
      }
      lines.add(_line(raw));
    }
    close();
    return Song(title: title, artist: artist, key: key, capo: capo, tempo: tempo, sections: sections);
  }

  static String _cap(String s) => s.isEmpty ? s : s[0].toUpperCase() + s.substring(1);

  static SongLine _line(String raw) {
    final chords = <ChordAt>[];
    final lyrics = StringBuffer();
    var last = 0;
    for (final m in _inline.allMatches(raw)) {
      lyrics.write(raw.substring(last, m.start));
      final c = Chord.tryParse(m[1]!);
      if (c != null) chords.add(ChordAt(lyrics.length, c));
      last = m.end;
    }
    lyrics.write(raw.substring(last));
    var text = lyrics.toString();
    // a bar line of chords only ("[G] [D] [Em]"): no lyrics
    if (chords.isNotEmpty && text.replaceAll(RegExp(r'[\s|.]'), '').isEmpty) text = '';
    return SongLine(lyrics: text.trimRight(), chords: chords);
  }

  static String write(Song song) {
    final out = StringBuffer();
    if (song.title.isNotEmpty) out.writeln('{title: ${song.title}}');
    if (song.artist.isNotEmpty) out.writeln('{artist: ${song.artist}}');
    if (song.key != null) out.writeln('{key: ${song.key}}');
    if (song.capo > 0) out.writeln('{capo: ${song.capo}}');
    if (song.tempo != null) out.writeln('{tempo: ${song.tempo!.round()}}');
    for (final s in song.sections) {
      out.writeln();
      final kind = s.name.toLowerCase();
      final env = const {'verse', 'chorus', 'bridge', 'tab'}.contains(kind) ? kind : (s.name.isEmpty ? null : 'verse');
      if (env != null) out.writeln(s.name.toLowerCase() == env ? '{start_of_$env}' : '{start_of_$env: ${s.name}}');
      for (final l in s.lines) {
        if (l.comment != null) {
          out.writeln('{c: ${l.comment}}');
          continue;
        }
        if (!l.hasLyrics) {
          out.writeln(l.chords.map((c) => '[${c.chord}]').join(' '));
          continue;
        }
        final b = StringBuffer();
        var at = 0;
        for (final c in l.chords) {
          final o = c.offset.clamp(at, l.lyrics.length);
          b.write(l.lyrics.substring(at, o));
          b.write('[${c.chord}]');
          at = o;
        }
        b.write(l.lyrics.substring(at));
        out.writeln(b.toString().trimRight());
      }
      if (env != null) out.writeln('{end_of_$env}');
    }
    return out.toString();
  }
}

abstract final class ChordsOverLyrics {
  static final _token = RegExp(r'\S+');
  static final _section = RegExp(r'^\s*\[?\s*(intro|verse|chorus|pre-?chorus|bridge|outro|solo|interlude|refrain|strophe)[^\]]*\]?\s*:?\s*$', caseSensitive: false);

  /// A line made only of chord symbols (and bar marks).
  static bool isChordLine(String line) {
    final tokens = _token.allMatches(line).map((m) => m[0]!).where((t) => !RegExp(r'^[|/.x\-]+$').hasMatch(t) && !RegExp(r'^\(?x\d\)?$').hasMatch(t)).toList();
    return tokens.isNotEmpty && tokens.every((t) => Chord.tryParse(t) != null);
  }

  static Song parse(String text, {String title = '', String artist = ''}) {
    final raw = text.replaceAll('\r', '').replaceAll('\t', '    ').split('\n');
    final sections = <SongSection>[];
    var name = '';
    var lines = <SongLine>[];
    void close() {
      if (lines.isNotEmpty) sections.add(SongSection(name: name, lines: lines));
      lines = [];
      name = '';
    }

    List<ChordAt> chordsOf(String l) => [
      for (final m in _token.allMatches(l))
        if (Chord.tryParse(m[0]!) case final c?) ChordAt(m.start, c),
    ];

    for (var i = 0; i < raw.length; i++) {
      final l = raw[i];
      if (l.trim().isEmpty) {
        continue;
      }
      final s = _section.firstMatch(l);
      if (s != null && !isChordLine(l)) {
        close();
        name = l.trim().replaceAll(RegExp(r'^\[|\]$|:$'), '').trim();
        continue;
      }
      if (isChordLine(l)) {
        final next = i + 1 < raw.length ? raw[i + 1] : '';
        if (next.trim().isNotEmpty && !isChordLine(next) && _section.firstMatch(next) == null) {
          final lyric = next.trimRight();
          lines.add(SongLine(lyrics: lyric, chords: [for (final c in chordsOf(l)) ChordAt(c.offset.clamp(0, lyric.length), c.chord)]));
          i++;
        } else {
          lines.add(SongLine(chords: chordsOf(l)));
        }
        continue;
      }
      lines.add(SongLine(lyrics: l.trimRight()));
    }
    close();
    return Song(title: title, artist: artist, sections: sections);
  }
}

/// [text] as a song in whatever format it is in; null when it holds no chords.
Song? parseSheet(String text) {
  final song = switch (detectFormat(text)) {
    SheetFormat.chordPro => ChordPro.parse(text),
    SheetFormat.chordsOverLyrics => ChordsOverLyrics.parse(text),
    SheetFormat.unknown => null,
  };
  return song == null || song.distinctChords.isEmpty ? null : song;
}
