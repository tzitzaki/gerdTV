// Settings → Streaming → Your data: export the open profile's user data (favourites, recents, reminders, manual guide mapping,
// settings; no secrets) as one JSON file, and import such a file (merged: newer entries win, a newer removal removes
// the entry; gerdtv_core::userdata). Where the file goes: macOS/Linux a save dialog, Android the Downloads folder (phone and
// TV alike; Android TV has no useful share targets), iPhone/iPad the share sheet ("Save to Files"). Import picks
// a file with the system's file picker everywhere.
// Debugging: a refused file shows the core's reason; Android's Downloads write is MainActivity.saveToDownloads.

import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../l10n/gen/app_localizations.dart';
import '../platform/platform_bridge.dart';
import '../services/session.dart';
import '../src/rust/api/diag.dart';

/// The export's file name: `gerdtv-<profile>-<YYYY-MM-DD>.json`, the profile name reduced to safe characters.
String userDataFileName(String profile, DateTime day) {
  final safe = profile.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-');
  final name = safe.replaceAll(RegExp(r'^-+|-+$'), '');
  final date = day.toIso8601String().substring(0, 10);
  return 'gerdtv-${name.isEmpty ? 'profile' : name}-$date.json';
}

const _json = XTypeGroup(
  label: 'JSON',
  extensions: ['json'],
  mimeTypes: ['application/json'],
  uniformTypeIdentifiers: ['public.json'],
);

/// Saves [text] as [name] where this platform keeps a user's files: Android's Downloads (phone and TV alike), the
/// share sheet on iPhone/iPad ("Save to Files"), a save dialog on macOS/Linux. Returns where it went, or null when
/// the share sheet took it or the user cancelled. Shared by Your data's export and About's diagnostics log.
Future<String?> saveTextFile(
  BuildContext context,
  String name,
  String text,
  XTypeGroup type,
) async {
  if (Platform.isAndroid) {
    return PlatformBridge.saveToDownloads(
      name,
      text,
      mime: type.mimeTypes!.first,
    );
  }
  if (Platform.isIOS) {
    // iPad shows the share sheet as a popover, which needs a rectangle to point at (without one share_plus throws).
    final box = context.findRenderObject() as RenderBox?;
    final origin = box == null
        ? null
        : box.localToGlobal(Offset.zero) & box.size;
    final file = File('${(await getTemporaryDirectory()).path}/$name');
    await file.writeAsString(text);
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(file.path, mimeType: type.mimeTypes!.first)],
        sharePositionOrigin: origin,
      ),
    );
    return null; // the share sheet says itself whether it was saved
  }
  final target = await getSaveLocation(
    suggestedName: name,
    acceptedTypeGroups: [type],
  );
  if (target == null) return null;
  await File(target.path).writeAsString(text);
  return target.path;
}

const _text = XTypeGroup(
  label: 'Text',
  extensions: ['txt'],
  mimeTypes: ['text/plain'],
  uniformTypeIdentifiers: ['public.plain-text'],
);

/// Settings → About → Diagnostics log: saves the core's log (crates/gerdtv-core/src/diag.rs, already redacted) as
/// `gerdtv-diagnostics-<YYYY-MM-DD>.txt` and says where it went.
Future<void> saveDiagnostics(BuildContext context) async {
  final l10n = AppLocalizations.of(context);
  final messenger = ScaffoldMessenger.maybeOf(context);
  final text = await diagText();
  if (!context.mounted) return;
  final day = DateTime.now().toIso8601String().substring(0, 10);
  try {
    final where = await saveTextFile(
      context,
      'gerdtv-diagnostics-$day.txt',
      text,
      _text,
    );
    if (where != null) {
      messenger?.showSnackBar(
        SnackBar(content: Text(l10n.userDataExportedTo(where))),
      );
    }
  } catch (e) {
    messenger?.showSnackBar(SnackBar(content: Text(l10n.userDataFailed('$e'))));
  }
}

class UserDataSettings extends StatefulWidget {
  const UserDataSettings({super.key, required this.session});
  final Session session;

  @override
  State<UserDataSettings> createState() => _UserDataSettingsState();
}

class _UserDataSettingsState extends State<UserDataSettings> {
  bool _busy = false;
  String? _result; // the last action's outcome, shown under the buttons

  Future<void> _run(Future<String?> Function() step) async {
    final l10n = AppLocalizations.of(context);
    setState(() => _busy = true);
    try {
      final r = await step();
      if (r != null) _result = r;
    } catch (e) {
      _result = l10n.userDataFailed('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Returns the line to show, or null when the user cancelled.
  Future<String?> _export() async {
    final l10n = AppLocalizations.of(context);
    final json = await widget.session.library!.exportUserData();
    if (!mounted) return null;
    final name = userDataFileName(
      widget.session.profile?.name ?? '',
      DateTime.now(),
    );
    final where = await saveTextFile(context, name, json, _json);
    return where == null ? null : l10n.userDataExportedTo(where);
  }

  Future<String?> _import() async {
    final l10n = AppLocalizations.of(context);
    final file = await openFile(acceptedTypeGroups: [_json]);
    if (file == null) return null;
    final text = utf8.decode(await file.readAsBytes(), allowMalformed: true);
    final n = await widget.session.library!.importUserData(json: text);
    widget.session.reloadWatched(); // the imported marks and resume times show
    return l10n.userDataImported(n.toInt());
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ListTile(
          key: const Key('userData.export'),
          leading: const Icon(Icons.upload_file),
          title: Text(l10n.userDataExport),
          subtitle: Text(l10n.userDataExportHint),
          enabled: !_busy,
          onTap: () => _run(_export),
        ),
        ListTile(
          key: const Key('userData.import'),
          leading: const Icon(Icons.download_for_offline_outlined),
          title: Text(l10n.userDataImport),
          subtitle: Text(l10n.userDataImportHint),
          enabled: !_busy,
          onTap: () => _run(_import),
        ),
        if (_result != null)
          ListTile(key: const Key('userData.result'), title: Text(_result!)),
      ],
    );
  }
}
