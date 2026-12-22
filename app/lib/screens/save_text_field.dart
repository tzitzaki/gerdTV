// A setting that is typed in (an API key, an address) with its own Save button next to it.
//
// Why: these fields used to save only on Enter, which nothing on screen said; a phone's or TV's Done key and leaving
// the field did nothing, so a pasted key looked saved but wasn't. One widget for every such field (owner rule: shared
// logic lives once): Save is enabled only while the text differs from what is stored, and shows "Saved" with a check
// right after a save until the text changes again. Enter still saves. Fields whose screen already has an action that
// stores them (the provider form's Connect, Link, Add) don't use it.

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../theme.dart';

class SaveTextField extends StatefulWidget {
  const SaveTextField({
    super.key,
    required this.id,
    required this.saved,
    required this.onSave,
    required this.decoration,
    this.obscureText = false,
    this.keyboardType,
  });

  /// The field's key (`Key(id)`); the button's is `Key('$id.save')`.
  final String id;

  /// What is stored now (the field starts with it; Save stays off while the text equals it).
  final String saved;

  /// Stores the trimmed text; returns an error to show under the field, or null when it was stored.
  final FutureOr<String?> Function(String) onSave;
  final InputDecoration decoration;
  final bool obscureText;
  final TextInputType? keyboardType;

  @override
  State<SaveTextField> createState() => _SaveTextFieldState();
}

class _SaveTextFieldState extends State<SaveTextField> {
  late final _text = TextEditingController(text: widget.saved);
  late String _saved = widget.saved;
  String? _error;

  /// True right after a save, until the text changes again: the button says "Saved".
  bool _justSaved = false;

  bool get _changed => _text.text.trim() != _saved;

  /// The stored value came after the field was built (the keychain is slow at a start): shown unless something was
  /// typed meanwhile.
  @override
  void didUpdateWidget(SaveTextField old) {
    super.didUpdateWidget(old);
    if (old.saved == widget.saved || widget.saved == _saved || _changed) return;
    _saved = _text.text = widget.saved;
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final v = _text.text.trim();
    final error = await widget.onSave(v);
    if (!mounted) return;
    setState(() {
      _error = error;
      if (error == null) {
        _saved = v;
        _justSaved = true;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: TextField(
            key: Key(widget.id),
            controller: _text,
            obscureText: widget.obscureText,
            autocorrect: false,
            keyboardType: widget.keyboardType,
            decoration: widget.decoration.copyWith(errorText: _error),
            onChanged: (_) => setState(() => _justSaved = false),
            onSubmitted: (_) => _save(),
          ),
        ),
        const SizedBox(width: Tokens.space),
        // Top-aligned with the field's box (its helper text hangs below it).
        Padding(
          padding: const EdgeInsets.only(top: Tokens.space),
          child: _justSaved && !_changed
              ? TextButton.icon(
                  key: Key('${widget.id}.save'),
                  onPressed: null,
                  icon: const Icon(Icons.check),
                  label: Text(l10n.saved),
                )
              : FilledButton.tonal(
                  key: Key('${widget.id}.save'),
                  onPressed: _changed ? _save : null,
                  child: Text(l10n.save),
                ),
        ),
      ],
    );
  }
}
