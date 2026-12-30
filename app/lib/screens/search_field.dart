// The app's one search bar (owner decision: every search looks and works the same). [SearchField] is the field, a pill
// of glass with the magnifier, and Clear or Android's mic at its end. [SearchRow] sets it on a page with its buttons
// beside it. [SearchLayout] is a section with its search: the row on top (at the bottom for one-hand use), over the
// picture on phones, and the results in the section's place while there are any.
//
// Debugging: a field that loses the focus while typing was remounted: it must keep its place in the tree whether or
// not results show.

import 'package:material_ui/material_ui.dart';

import '../glass.dart';
import '../l10n/gen/app_localizations.dart';
import '../services/session.dart';
import '../theme.dart';
import 'phone_hero.dart' show HeroScaffold, phoneBarHeight;

class SearchField extends StatefulWidget {
  const SearchField({
    super.key,
    required this.fieldKey,
    required this.hint,
    this.session,
    this.controller,
    this.focus,
    this.autofocus = false,
    this.onChanged,
    this.onSubmitted,
  });

  /// The text field's own key: tests type into it.
  final Key fieldKey;
  final String hint;

  /// For the mic; null: none.
  final Session? session;

  /// Null: the field keeps its own text, and [onChanged] says what it is.
  final TextEditingController? controller;
  final FocusNode? focus;
  final bool autofocus;

  /// Every change, Clear and the mic included.
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;

  @override
  State<SearchField> createState() => _SearchFieldState();
}

class _SearchFieldState extends State<SearchField> {
  late final _text = widget.controller ?? TextEditingController();

  @override
  void dispose() {
    if (widget.controller == null) _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    OutlineInputBorder pill(BorderSide side) => OutlineInputBorder(
      borderRadius: BorderRadius.circular(999),
      borderSide: side,
    );
    return Glass(
      borderRadius: Glass.pill,
      shadow: false,
      child: TextField(
        key: widget.fieldKey,
        controller: _text,
        focusNode: widget.focus,
        autofocus: widget.autofocus,
        textInputAction: TextInputAction.search,
        textAlignVertical: TextAlignVertical.center,
        decoration: InputDecoration(
          prefixIcon: const Icon(Icons.search),
          hintText: widget.hint,
          // The pane around it is the fill.
          filled: true,
          fillColor: Colors.transparent,
          border: pill(BorderSide.none),
          enabledBorder: pill(BorderSide.none),
          focusedBorder: pill(
            BorderSide(color: Theme.of(context).colorScheme.primary, width: 2),
          ),
          suffixIcon: _Suffix(
            session: widget.session,
            controller: _text,
            prompt: widget.hint,
            onChanged: widget.onChanged,
          ),
          // No width when it shows neither button.
          suffixIconConstraints: const BoxConstraints(),
        ),
        onChanged: widget.onChanged,
        onSubmitted: widget.onSubmitted,
      ),
    );
  }
}

/// [field] with its margins and the page's buttons beside it, as high as a phone's bar there.
class SearchRow extends StatelessWidget {
  const SearchRow({super.key, required this.field, this.action});
  final Widget field;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final phone = phoneLayout(context);
    final top = phone ? 0.0 : Tokens.space;
    // A phone's field starts where the headings and tiles below it do, and ends there without a button beside it.
    final edge = phone ? Tokens.space * 2 : Tokens.space;
    final row = Row(
      children: [
        Expanded(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              edge,
              top,
              action == null ? edge : Tokens.space,
              0,
            ),
            child: field,
          ),
        ),
        if (action case final action?)
          Padding(
            padding: EdgeInsets.fromLTRB(0, top, Tokens.space, 0),
            child: action,
          ),
      ],
    );
    return phone ? SizedBox(height: phoneBarHeight(context), child: row) : row;
  }
}

/// A section and its search.
class SearchLayout extends StatelessWidget {
  const SearchLayout({
    super.key,
    required this.field,
    this.action,
    this.over = false,
    this.bodyFocus,
    this.results,
    required this.child,
  });
  final Widget field;

  /// Beside the field.
  final Widget? action;

  /// On phones the row floats over [child] inside a [HeroScaffold] instead of standing above it.
  final bool over;

  /// Around what shows under the field, [child] or [results]: where a remote enters the section.
  final FocusNode? bodyFocus;

  /// Instead of [child] while there are any.
  final Widget? results;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final over = this.over && phoneLayout(context);
    final row = SearchRow(field: field, action: action);
    // Results keep clear of the bars: the phone's bottom bar and, with [over], the floating search row (the top inset
    // HeroScaffold hands down). Elsewhere the row above has taken the top inset already.
    final shown = switch (results) {
      final r? => SafeArea(top: over, child: r),
      null => child,
    };
    final body = switch (bodyFocus) {
      final f? => Focus(focusNode: f, child: shown),
      // No node of its own: a Focus without one would be a Tab stop.
      null => shown,
    };
    if (!over) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        // The field on top, or at the bottom for one-hand use (searchAndBody).
        children: searchAndBody(context, search: row, body: body),
      );
    }
    // The row stays in the same tree slot whether or not results show, so the TextField is never remounted while
    // typing starts or ends.
    final padding = MediaQuery.paddingOf(context);
    final barHeight = phoneBarHeight(context);
    if (!Reach.searchAtBottom(context)) {
      return HeroScaffold(
        bar: SafeArea(bottom: false, child: row),
        barHeight: padding.top + barHeight,
        solid: results != null,
        child: body,
      );
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        // The search row lies over the page's end: part of its bottom inset.
        MediaQuery(
          data: MediaQuery.of(context).copyWith(
            padding: padding.copyWith(bottom: padding.bottom + barHeight),
          ),
          child: HeroScaffold(
            bar: const SizedBox.shrink(),
            barHeight: padding.top,
            solid: results != null,
            child: body,
          ),
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: padding.bottom,
          // Solid like the top bar over scrolled rows: the ⋮ has no background of its own.
          child: Glass(
            borderRadius: BorderRadius.zero,
            shadow: false,
            child: row,
          ),
        ),
      ],
    );
  }
}

/// The trailing button of a search field: Clear while it has text, else Android's voice search mic when a speech
/// recognizer is installed.
class _Suffix extends StatefulWidget {
  const _Suffix({
    required this.session,
    required this.controller,
    required this.prompt,
    this.onChanged,
  });
  final Session? session;
  final TextEditingController controller;
  final String prompt;

  /// Called with the new text when Clear or voice edits [controller] (TextField's onChanged doesn't fire for
  /// controller edits; callers listening to the controller leave this null).
  final ValueChanged<String>? onChanged;

  @override
  State<_Suffix> createState() => _SuffixState();
}

class _SuffixState extends State<_Suffix> {
  bool _voice = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onText);
    widget.session?.platform.voiceAvailable.then((v) {
      if (mounted && v) setState(() => _voice = true);
    });
  }

  @override
  void didUpdateWidget(_Suffix old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      old.controller.removeListener(_onText);
      widget.controller.addListener(_onText);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onText);
    super.dispose();
  }

  void _onText() {
    if (mounted) setState(() {});
  }

  Future<void> _listen() async {
    final heard = await widget.session!.platform.listen(widget.prompt);
    if (heard == null || !mounted) return;
    widget.controller.value = TextEditingValue(
      text: heard,
      selection: TextSelection.collapsed(offset: heard.length),
    );
    widget.onChanged?.call(heard);
  }

  void _clear() {
    widget.controller.clear();
    widget.onChanged?.call('');
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    if (widget.controller.text.isNotEmpty) {
      return IconButton(
        key: const Key('search.clear'),
        icon: const Icon(Icons.clear),
        tooltip: l10n.clear,
        onPressed: _clear,
      );
    }
    if (!_voice) return const SizedBox.shrink();
    return IconButton(
      key: const Key('search.voice'),
      icon: const Icon(Icons.mic_none),
      tooltip: l10n.searchVoice,
      onPressed: _listen,
    );
  }
}
