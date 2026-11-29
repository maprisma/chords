// "Export notes PDF…" on the Sheet and in the Library's ⋮ menu: pick one of the open song's
// instruments that has notes (or the lead line), then notes_pdf.dart writes the sheet music
// (and tab) into ~/Documents/Maprisma Chords.
import 'package:flutter/material.dart';

import 'core_bridge.dart';
import 'model.dart';
import 'notes_pdf.dart';

/// The open song's instruments with notes, as a dialog; the chosen one is exported. Returns the
/// saved PDF's path (null: nothing to export, cancelled or failed; the reason is a notice).
Future<String?> chooseNotesInstrument(BuildContext context, ChordsModel model, Map<String, dynamic> settings) async {
  final choices = notesInstruments(model);
  if (choices.isEmpty) {
    model.notice(tr('No notes found for this instrument.'));
    return null;
  }
  final picked = await showDialog<String>(
    context: context,
    builder: (context) => SimpleDialog(
      key: const ValueKey('notes-pdf-dialog'),
      title: Text(tr('Export notes PDF…')),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
          child: Text(
            tr('The notes of one instrument as sheet music (and tab), quantised to the beat'),
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
        ),
        for (final (id, label) in choices)
          SimpleDialogOption(
            key: ValueKey('notes-pdf-$id'),
            onPressed: () => Navigator.pop(context, id),
            child: Text(label),
          ),
      ],
    ),
  );
  if (picked == null) return null;
  // notes_pdf says where it went (or why not)
  return exportNotesPdf(model, picked, settings);
}
