import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:maprisma_ui/voice.dart';

import 'app_look.dart';
import 'core_bridge.dart';
import 'home.dart' show Section, askText;
import 'labels.dart';
import 'model.dart';
import 'pdf_export.dart';
import 'theme.dart';

/// The start page: the drop zone (files, links, Ctrl+V), Ask AI for a song, the running import
/// with Cancel, and every saved song with search, sort, filters and a menu; disk usage below.
class LibraryPage extends StatefulWidget {
  const LibraryPage({super.key, required this.model, required this.settings, required this.askField, required this.onOpen, required this.onPaste, required this.onSetting});
  final ChordsModel model;
  final void Function(String key, Object? value) onSetting;
  final Map<String, dynamic> settings;
  final TextEditingController askField;
  final Future<void> Function(String id, Section page) onOpen;
  final Future<void> Function() onPaste;

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  late final search = TextEditingController(text: widget.model.query);
  final askFocus = FocusNode(debugLabel: 'ask-field');
  ChordsModel get model => widget.model;

  @override
  void dispose() {
    search.dispose();
    askFocus.dispose();
    super.dispose();
  }

  void _ask() {
    final words = widget.askField.text.trim();
    if (words.isEmpty || model.busy) return;
    unawaited(model.askAiForSong(words));
  }

  Future<void> _pasteChords() async {
    final text = await showDialog<String>(context: context, builder: (_) => const PasteChordsDialog());
    if (text != null && text.trim().isNotEmpty) await model.importText(text);
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final count = model.entries.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(AppSpace.lg, AppSpace.md, AppSpace.lg, AppSpace.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(tr('Library'), style: text.titleLarge),
              const SizedBox(height: AppSpace.xs),
              Text(tr('Every song you import is kept here, ready to practise again.'), style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: ListView(
            key: const ValueKey('library-list'),
            padding: const EdgeInsets.all(AppSpace.lg),
            children: [
              _dropZone(context),
              const SizedBox(height: AppSpace.lg),
              _askCard(context),
              const SizedBox(height: AppSpace.lg),
              _songs(context),
            ],
          ),
        ),
        WindowFooter(
          leading: Text(
            key: const ValueKey('disk-usage'),
            count == 1 ? trf('1 song · {0} on disk', [sizeLabel(model.diskUsage)]) : trf('{0} songs · {1} on disk', [count, sizeLabel(model.diskUsage)]),
            style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant, fontFeatures: const [FontFeature.tabularFigures()]),
          ),
          children: const [],
        ),
      ],
    );
  }

  Widget _dropZone(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final job = model.job;
    return Container(
      key: const ValueKey('drop-zone'),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(corners(context)),
        border: Border.all(color: scheme.outlineVariant, width: 1.5),
      ),
      padding: const EdgeInsets.all(AppSpace.xl),
      child: job != null
          ? (job.listening ? _recording(context, job) : _progress(context, job))
          : Column(
              children: [
                Icon(Icons.queue_music, size: 40, color: scheme.primary),
                const SizedBox(height: AppSpace.md),
                Text(tr('Drop an audio file or paste a YouTube link'), style: text.titleMedium, textAlign: TextAlign.center),
                const SizedBox(height: AppSpace.xs),
                Text(tr('WAV, FLAC, MP3, OGG or M4A. Ctrl+V pastes a link or a chord sheet.'), style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant), textAlign: TextAlign.center),
                const SizedBox(height: AppSpace.lg),
                Wrap(
                  spacing: AppSpace.sm,
                  runSpacing: AppSpace.sm,
                  alignment: WrapAlignment.center,
                  children: [
                    OutlinedButton.icon(key: const ValueKey('paste-chords'), onPressed: _pasteChords, icon: const Icon(Icons.edit_note), label: Text(tr('Paste chords…'))),
                    Tooltip(
                      message: tr('Records what your desktop plays: start the song anywhere, e.g. in your browser.'),
                      child: OutlinedButton.icon(key: const ValueKey('listen'), onPressed: () => model.startListening(), icon: const Icon(Icons.hearing), label: Text(tr('Listen'))),
                    ),
                    FilledButton.icon(key: const ValueKey('paste-link'), onPressed: widget.onPaste, icon: const Icon(Icons.content_paste), label: Text(tr('Paste'))),
                  ],
                ),
                const SizedBox(height: AppSpace.md),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Checkbox(
                      key: const ValueKey('keep-audio'),
                      value: widget.settings['keep_audio'] != false,
                      onChanged: (v) => widget.onSetting('keep_audio', v ?? true),
                    ),
                    Flexible(child: Text(tr('Keep a copy of dropped audio in the library'), style: text.bodySmall)),
                  ],
                ),
              ],
            ),
    );
  }

  /// Listen: a live level meter, the time, Stop and Cancel.
  Widget _recording(BuildContext context, ImportJob job) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final level = job.silent ? 0.0 : (job.level <= 0 ? 0.0 : (1 + log(job.level) / log(1000)).clamp(0.0, 1.0));
    final tabular = const [FontFeature.tabularFigures()];
    return Column(
      key: const ValueKey('recording'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(Icons.fiber_manual_record, color: scheme.error, size: 18),
            const SizedBox(width: AppSpace.sm),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(tr('Listening to the desktop’s sound'), style: text.titleSmall),
                  Text(tr('Start the song in your browser now.'), style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
                ],
              ),
            ),
            Text(
              key: const ValueKey('recording-time'),
              '${durationLabel(job.seconds)} / ${durationLabel(maxCaptureSeconds.toDouble())}',
              style: text.titleMedium?.copyWith(fontFeatures: tabular),
            ),
          ],
        ),
        const SizedBox(height: AppSpace.md),
        Row(
          children: [
            Icon(job.silent ? Icons.volume_off_outlined : Icons.volume_up_outlined, size: 18, color: scheme.onSurfaceVariant),
            const SizedBox(width: AppSpace.sm),
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(cornerSizes(context).small),
                child: TweenAnimationBuilder<double>(
                  tween: Tween(end: level),
                  duration: const Duration(milliseconds: 180),
                  builder: (context, v, _) => LinearProgressIndicator(
                    key: const ValueKey('recording-level'),
                    value: v,
                    minHeight: 10,
                    color: v > .92 ? scheme.error : scheme.primary,
                    backgroundColor: scheme.surfaceContainerHighest,
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpace.xs),
        Text(
          job.silent ? tr('Silence: nothing is playing yet.') : tr('Recording stops by itself when the song is over.'),
          style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
        const SizedBox(height: AppSpace.md),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: AppSpace.sm,
          children: [
            OutlinedButton(key: const ValueKey('recording-cancel'), onPressed: model.cancelImport, child: Text(tr('Cancel'))),
            FilledButton.icon(key: const ValueKey('recording-stop'), onPressed: job.started ? model.stopListening : null, icon: const Icon(Icons.stop), label: Text(tr('Stop and find the chords'))),
          ],
        ),
      ],
    );
  }

  Widget _progress(BuildContext context, ImportJob job) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    return Column(
      key: const ValueKey('import-progress'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2)),
            const SizedBox(width: AppSpace.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(stageLabel(job.stage), style: text.titleSmall),
                  Text(job.label, maxLines: 1, overflow: TextOverflow.ellipsis, style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
                ],
              ),
            ),
            const SizedBox(width: AppSpace.md),
            OutlinedButton(key: const ValueKey('import-cancel'), onPressed: model.cancelImport, child: Text(tr('Cancel'))),
          ],
        ),
        const SizedBox(height: AppSpace.md),
        LinearProgressIndicator(value: job.fraction),
      ],
    );
  }

  Widget _askCard(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return SectionCard(
      title: tr('Ask AI for a song'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: const ValueKey('ask-field'),
                  controller: widget.askField,
                  focusNode: askFocus,
                  enabled: !model.busy,
                  onSubmitted: (_) => _ask(),
                  decoration: InputDecoration(
                    hintText: tr('Title and artist, e.g. “Knockin’ on Heaven’s Door – Bob Dylan”'),
                    prefixIcon: const Icon(Icons.auto_awesome_outlined, size: 18),
                    suffixIcon: MicButton(appId: 'com.maprisma.Chords', tr: tr, controller: widget.askField, focusNode: askFocus, enabled: !model.busy),
                  ),
                ),
              ),
              const SizedBox(width: AppSpace.sm),
              FilledButton(key: const ValueKey('ask-go'), onPressed: model.busy ? null : _ask, child: Text(tr('Ask AI'))),
            ],
          ),
          const SizedBox(height: AppSpace.sm),
          Text(
            tr('The AI helper chosen in Maprisma Settings › AI gives the chords and the song’s structure, no lyrics. Paste the words yourself if you want them.'),
            style: text.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  Widget _songs(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final entries = model.entries;
    final filtering = model.query.isNotEmpty || model.tag != null || model.source != null || model.favourites;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: Text(tr('Your songs'), style: text.titleSmall)),
            SizedBox(
              width: 260,
              child: TextField(
                key: const ValueKey('library-search'),
                controller: search,
                onChanged: model.setQuery,
                decoration: InputDecoration(
                  hintText: tr('Search title, artist, tags'),
                  prefixIcon: const Icon(Icons.search, size: 18),
                  suffixIcon: search.text.isEmpty
                      ? null
                      : IconButton(
                          tooltip: tr('Clear'),
                          icon: const Icon(Icons.close, size: 16),
                          onPressed: () {
                            search.clear();
                            model.setQuery('');
                          },
                        ),
                ),
              ),
            ),
            const SizedBox(width: AppSpace.sm),
            PopupMenuButton<LibrarySort>(
              key: const ValueKey('library-sort'),
              tooltip: tr('Sort'),
              initialValue: model.sort,
              onSelected: model.setSort,
              itemBuilder: (_) => [
                PopupMenuItem(value: LibrarySort.addedDesc, child: Text(tr('Newest first'))),
                PopupMenuItem(value: LibrarySort.titleAsc, child: Text(tr('By title'))),
                PopupMenuItem(value: LibrarySort.lastPlayedDesc, child: Text(tr('Last practised'))),
              ],
              icon: const Icon(Icons.sort),
            ),
          ],
        ),
        const SizedBox(height: AppSpace.sm),
        Wrap(
          spacing: AppSpace.sm,
          runSpacing: AppSpace.xs,
          children: [
            FilterChip(
              key: const ValueKey('filter-favourites'),
              avatar: const Icon(Icons.star_outline, size: 16),
              label: Text(tr('Favourites')),
              selected: model.favourites,
              onSelected: (v) => model.setFilter(favourites: v),
            ),
            for (final k in SourceKind.values)
              FilterChip(
                key: ValueKey('filter-${k.name}'),
                avatar: Icon(sourceIcon(k), size: 16),
                label: Text(sourceLabel(k)),
                selected: model.source == k,
                onSelected: (v) => v ? model.setFilter(source: k) : model.setFilter(clearSource: true),
              ),
            for (final t in model.allTags.toList()..sort())
              FilterChip(
                key: ValueKey('filter-tag-$t'),
                avatar: const Icon(Icons.sell_outlined, size: 16),
                label: Text(t),
                selected: model.tag == t,
                onSelected: (v) => v ? model.setFilter(tag: t) : model.setFilter(clearTag: true),
              ),
          ],
        ),
        const SizedBox(height: AppSpace.md),
        if (entries.isEmpty)
          Padding(
            key: const ValueKey('library-empty'),
            padding: const EdgeInsets.symmetric(vertical: AppSpace.xl),
            child: Column(
              children: [
                Text(filtering ? tr('No song matches.') : tr('No songs yet.'), style: text.bodyMedium),
                const SizedBox(height: AppSpace.xs),
                Text(
                  filtering ? tr('Clear the search or the filters to see all songs.') : tr('Drop an audio file above, paste a YouTube link or a chord sheet, or ask the AI.'),
                  style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          )
        else
          for (final e in entries) ...[
            SongRow(
              key: ValueKey('song-${e.id}'),
              entry: e,
              noteNames: namingOf(widget.settings['note_names'] as String?),
              onOpen: () => widget.onOpen(e.id, Section.sheet),
              onAction: (a) => _action(e, a),
              onFavourite: () => model.toggleFavourite(e.id),
            ),
            const SizedBox(height: AppSpace.sm),
          ],
      ],
    );
  }

  Future<void> _action(LibraryEntry e, String action) async {
    switch (action) {
      case 'open':
        await widget.onOpen(e.id, Section.sheet);
      case 'practice':
        await widget.onOpen(e.id, Section.practice);
      case 'rename':
        final r = await showDialog<(String, String)>(context: context, builder: (_) => RenameDialog(title: e.title, artist: e.artist));
        if (r != null && r.$1.trim().isNotEmpty) model.rename(e.id, r.$1, r.$2);
      case 'tags':
        if (!mounted) return;
        final t = await askText(context, title: tr('Tags'), label: tr('Tags, separated by commas'), initial: e.tags.join(', '), hint: tr('For example: campfire, easy, to learn'));
        if (t != null) model.setTags(e.id, t.split(','));
      case 'favourite':
        model.toggleFavourite(e.id);
      case 'reanalyse':
        await model.reanalyse(e.id);
      case 'remove-audio':
        model.removeAudio(e.id);
      case 'export':
        await model.open(e.id);
        if (!mounted) return;
        await exportSheet(context, model, widget.settings);
      case 'delete':
        model.delete(e.id);
    }
  }
}

/// One saved song: source icon, title, artist · duration · key · capo, tags, ★, menu.
class SongRow extends StatelessWidget {
  const SongRow({super.key, required this.entry, required this.noteNames, required this.onOpen, required this.onAction, required this.onFavourite});
  final LibraryEntry entry;
  final NoteNaming noteNames;
  final VoidCallback onOpen, onFavourite;
  final ValueChanged<String> onAction;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final e = entry;
    final facts = [
      if (e.artist.isNotEmpty) e.artist,
      if (e.durationSeconds != null) durationLabel(e.durationSeconds!),
      if (e.key != null) trf('Key {0}', [keyName(e.key, noteNames)]),
      if (e.capo > 0) trf('Capo {0}', [e.capo]),
      if (e.hasAudio) tr('audio kept'),
    ];
    return Material(
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(corners(context)), side: BorderSide(color: scheme.outlineVariant)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onOpen,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpace.md, vertical: AppSpace.sm),
          child: Row(
            children: [
              Tooltip(message: sourceLabel(e.source.kind), child: Icon(sourceIcon(e.source.kind), size: 28, color: scheme.primary)),
              const SizedBox(width: AppSpace.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(e.title.isEmpty ? tr('Untitled') : e.title, style: text.bodyMedium?.copyWith(fontWeight: FontWeight.w600), maxLines: 1, overflow: TextOverflow.ellipsis),
                    if (facts.isNotEmpty)
                      Text(facts.join(' · '), style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant), maxLines: 1, overflow: TextOverflow.ellipsis),
                    if (e.tags.isNotEmpty) ...[
                      const SizedBox(height: AppSpace.xs),
                      Wrap(
                        spacing: AppSpace.xs,
                        runSpacing: AppSpace.xs,
                        children: [
                          for (final t in e.tags)
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                              decoration: BoxDecoration(color: scheme.secondaryContainer, borderRadius: BorderRadius.circular(cornerSizes(context).small)),
                              child: Text(t, style: text.labelSmall),
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              IconButton(
                key: ValueKey('fav-${e.id}'),
                tooltip: e.favourite ? tr('Remove from favourites') : tr('Add to favourites'),
                icon: Icon(e.favourite ? Icons.star : Icons.star_outline, color: e.favourite ? markColors(context).fresh : null),
                onPressed: onFavourite,
              ),
              PopupMenuButton<String>(
                key: ValueKey('menu-${e.id}'),
                tooltip: tr('More'),
                onSelected: onAction,
                itemBuilder: (_) => [
                  _item('open', Icons.article_outlined, tr('Open sheet')),
                  _item('practice', Icons.play_circle_outline, tr('Practice')),
                  const PopupMenuDivider(),
                  _item('rename', Icons.drive_file_rename_outline, tr('Rename…')),
                  _item('tags', Icons.sell_outlined, tr('Tags…')),
                  _item('favourite', e.favourite ? Icons.star : Icons.star_outline, e.favourite ? tr('Remove from favourites') : tr('Add to favourites')),
                  if (e.hasAudio) _item('reanalyse', Icons.refresh, tr('Find the chords again')),
                  if (e.hasAudio) _item('remove-audio', Icons.music_off_outlined, tr('Remove audio, keep sheet')),
                  _item('export', Icons.picture_as_pdf_outlined, tr('Export PDF and ChordPro')),
                  const PopupMenuDivider(),
                  PopupMenuItem(
                    key: const ValueKey('menu-delete'),
                    value: 'delete',
                    child: Row(children: [Icon(Icons.delete_outline, size: 18, color: scheme.error), const SizedBox(width: AppSpace.sm), Flexible(child: Text(tr('Delete'), style: TextStyle(color: scheme.error)))]),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  PopupMenuItem<String> _item(String value, IconData icon, String label) => PopupMenuItem(
    key: ValueKey('menu-$value'),
    value: value,
    child: Row(children: [Icon(icon, size: 18), const SizedBox(width: AppSpace.sm), Flexible(child: Text(label, overflow: TextOverflow.ellipsis))]),
  );
}

class RenameDialog extends StatefulWidget {
  const RenameDialog({super.key, required this.title, required this.artist});
  final String title, artist;
  @override
  State<RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<RenameDialog> {
  late final title = TextEditingController(text: widget.title);
  late final artist = TextEditingController(text: widget.artist);

  @override
  void dispose() {
    title.dispose();
    artist.dispose();
    super.dispose();
  }

  void _done() => Navigator.pop(context, (title.text, artist.text));

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('Rename')),
    content: SizedBox(
      width: 400,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(key: const ValueKey('rename-title'), controller: title, autofocus: true, decoration: InputDecoration(labelText: tr('Title'))),
          const SizedBox(height: AppSpace.md),
          TextField(key: const ValueKey('rename-artist'), controller: artist, decoration: InputDecoration(labelText: tr('Artist')), onSubmitted: (_) => _done()),
        ],
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('Cancel'))),
      FilledButton(key: const ValueKey('rename-ok'), onPressed: _done, child: Text(tr('Save'))),
    ],
  );
}

/// A chord sheet pasted or typed: ChordPro or chords over lyrics.
class PasteChordsDialog extends StatefulWidget {
  const PasteChordsDialog({super.key});
  @override
  State<PasteChordsDialog> createState() => _PasteChordsDialogState();
}

class _PasteChordsDialogState extends State<PasteChordsDialog> {
  final text = TextEditingController();

  @override
  void dispose() {
    text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('Paste chords')),
    content: SizedBox(
      width: 560,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(tr('ChordPro ([G]inline chords) or chords on their own line above the words, as on chord websites.'), style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: AppSpace.md),
          TextField(
            key: const ValueKey('paste-text'),
            controller: text,
            autofocus: true,
            minLines: 10,
            maxLines: 16,
            style: TextStyle(fontFamily: monoFont(context)),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('Cancel'))),
      FilledButton(key: const ValueKey('paste-ok'), onPressed: () => Navigator.pop(context, text.text), child: Text(tr('Open in the editor'))),
    ],
  );
}
