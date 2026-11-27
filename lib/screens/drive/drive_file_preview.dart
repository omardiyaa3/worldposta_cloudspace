// drive_file_preview.dart — file preview for the new Drive.
//
// Renders images, text, PDFs, and audio inline; anything else downloads and
// opens with the system app. Content streams via the active account's DriveApi.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:audioplayers/audioplayers.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:open_filex/open_filex.dart';
import 'package:provider/provider.dart';
import 'package:syncfusion_flutter_pdfviewer/pdfviewer.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:video_player/video_player.dart';

import '../../config/theme.dart';
import '../../models/drive_file.dart';
import '../../services/drive/account_temp_files.dart';
import '../../services/drive/drive_account_manager.dart';
import '../../services/drive/drive_api.dart';
import '../../services/drive/drive_cache.dart';
import '../../services/drive/drive_client.dart';
import '../../services/drive/drive_offline_store.dart';
import '../../services/drive/safe_paths.dart';
import 'drive_office_editor.dart';
import 'drive_open_file.dart' show driveOfficeExtensions;

/// The link to open for [raw] (a link in a PDF), or null when it must not be
/// opened: only https:// with a host, and mailto:. Everything else — file:,
/// smb:, search-ms:, ms-*, javascript:, data:, http:, … — is refused.
Uri? allowedPdfLink(String raw) {
  final s = raw.trim();
  final u = Uri.tryParse(s);
  if (u == null) return null;
  if (s.runes.any((r) => r < 0x20 || r == 0x7F)) return null;
  switch (u.scheme.toLowerCase()) {
    case 'https':
      return u.host.isEmpty ? null : u;
    case 'mailto':
      return u.path.isEmpty ? null : u;
    default:
      return null;
  }
}

class DriveFilePreview extends StatefulWidget {
  final DriveFile file;
  const DriveFilePreview({super.key, required this.file});

  @override
  State<DriveFilePreview> createState() => _DriveFilePreviewState();
}

class _DriveFilePreviewState extends State<DriveFilePreview> {
  Uint8List? _bytes;
  bool _loading = true;
  String? _error;
  /// Showing the copy kept on this device because there's no connection
  /// (it may be older than the file in Drive).
  bool _fromDevice = false;
  AudioPlayer? _audio;
  Duration _dur = Duration.zero;
  Duration _pos = Duration.zero;
  bool _playing = false;

  // Text editing (mirrors the Drive's CodeMirror editor: load content, edit,
  // PUT /content on save → new version; edit-in-place, no autosave spam).
  bool _editing = false;
  bool _saving = false;
  TextEditingController? _textCtrl;
  String _originalText = '';
  static const _textEditMaxBytes = 5 * 1024 * 1024; // matches the Drive's 5 MB cap
  bool get _dirty => _textCtrl != null && _textCtrl!.text != _originalText;
  bool get _canEditText => _isText && widget.file.writable && (_bytes == null || _bytes!.length <= _textEditMaxBytes);

  static const _image = {'png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp', 'ico'};
  static const _text = {
    'txt', 'md', 'json', 'xml', 'yaml', 'yml', 'log', 'tsv', 'html', 'htm',
    'css', 'js', 'ts', 'dart', 'py', 'java', 'c', 'cpp', 'h', 'sh', 'sql', 'go', 'rs', 'svg',
  };
  static const _audioExt = {'mp3', 'wav', 'aac', 'ogg', 'flac', 'm4a', 'opus'};
  // Videos the platform's own player plays (AVPlayer on Apple, ExoPlayer on
  // Android). Windows/Linux have no video_player implementation: "Open with".
  static const _videoApple = {'mp4', 'mov', 'm4v'};
  static const _videoAndroid = {'mp4', 'mov', 'm4v', 'webm', 'mkv', '3gp'};

  String get _ext => widget.file.extension;
  bool get _isImage => _image.contains(_ext);
  bool get _isText => _text.contains(_ext);
  bool get _isPdf => _ext == 'pdf';
  bool get _isAudio => _audioExt.contains(_ext);
  bool get _isVideo => (Platform.isIOS || Platform.isMacOS)
      ? _videoApple.contains(_ext)
      : Platform.isAndroid && _videoAndroid.contains(_ext);
  bool get _isOffice => driveOfficeExtensions.contains(_ext);
  bool get _inlineable => _isImage || _isText || _isPdf || _isAudio;

  @override
  void initState() {
    super.initState();
    if (_isVideo) {
      _loading = false;
      _initVideo();
    } else if (_inlineable) {
      _load();
    } else {
      _loading = false;
    }
  }

  @override
  void dispose() {
    _video?.dispose();
    _audio?.dispose();
    _textCtrl?.dispose();
    super.dispose();
  }

  void _enterEdit() {
    setState(() {
      _textCtrl ??= TextEditingController(text: _originalText);
      _textCtrl!.text = _originalText;
      _editing = true;
    });
  }

  Future<void> _exitEdit() async {
    if (_dirty) await _saveText(); // mirror the Drive's save-on-blur
    if (mounted) setState(() => _editing = false);
  }

  Future<void> _saveText() async {
    if (_textCtrl == null || _saving || !_dirty) return;
    setState(() => _saving = true);
    try {
      final text = _textCtrl!.text;
      final bytes = utf8.encode(text);
      // Same request the Drive makes: PUT /files/{id}/content, mime = file's
      // own type (fallback text/plain). Creates a new version server-side.
      await _api.replaceContent(widget.file.id, bytes, contentType: widget.file.mimeType ?? 'text/plain');
      if (mounted) {
        setState(() {
          _originalText = text;
          _bytes = Uint8List.fromList(bytes);
          _saving = false;
        });
        _snack('Saved');
      }
    } catch (e) {
      if (mounted) {
        setState(() => _saving = false);
        _snack('Save failed: ${friendlyError(e)}', err: true);
      }
    }
  }

  DriveCache? get _cache {
    try {
      return context.read<DriveCache>();
    } catch (_) {
      return null;
    }
  }

  void _show(Uint8List bytes, {bool fromDevice = false}) {
    if (!mounted) return;
    if (_isText) _originalText = utf8.decode(bytes, allowMalformed: true);
    setState(() { _bytes = bytes; _fromDevice = fromDevice; _loading = false; });
    if (_isAudio) _initAudio(bytes);
  }

  static const _notSavedOffline =
      'You’re offline, and this file isn’t saved on this device. Files you open are kept for offline use.';

  /// The file's bytes: the device copy when it's the current version (no
  /// download), else the server's (kept on the device for next time), else —
  /// offline — whatever copy the device has. Used by the preview, "Open
  /// with…" and Download, so all of them work offline.
  Future<({Uint8List bytes, bool fromDevice})> _fetch() async {
    final cache = _cache;
    final store = cache?.offline;
    final f = widget.file;
    final api = context.read<DriveAccountManager>().activeApi!;
    final current = await store?.get(f, currentOnly: true);
    if (current != null) return (bytes: current, fromDevice: false);
    try {
      final bytes = await api.download(f.id);
      cache?.noteResult(null);
      if (store != null) unawaited(store.put(f, bytes).then((_) => cache?.refreshKeptIds()));
      return (bytes: bytes, fromDevice: false);
    } catch (e) {
      cache?.noteResult(e);
      if (isOfflineError(e)) {
        final saved = await store?.get(f);
        if (saved != null) return (bytes: saved, fromDevice: true);
        throw const _OfflineNotSaved();
      }
      rethrow;
    }
  }

  /// Bytes for "Open with…"/Download: already loaded, else [_fetch].
  Future<Uint8List> _ensureBytes() async {
    if (_bytes != null) return _bytes!;
    final r = await _fetch();
    _bytes = r.bytes;
    if (r.fromDevice && mounted) setState(() => _fromDevice = true);
    return r.bytes;
  }

  String _errorText(Object e) => e is _OfflineNotSaved ? _notSavedOffline : friendlyError(e);

  Future<void> _load() async {
    try {
      final r = await _fetch();
      _show(r.bytes, fromDevice: r.fromDevice);
    } catch (e) {
      if (mounted) setState(() { _error = _errorText(e); _loading = false; });
    }
  }

  Future<void> _initAudio(Uint8List bytes) async {
    try {
      final f = await AccountTempFiles.file(_accountId, widget.file.name);
      await f.writeAsBytes(bytes);
      final p = AudioPlayer();
      p.onDurationChanged.listen((d) { if (mounted) setState(() => _dur = d); });
      p.onPositionChanged.listen((d) { if (mounted) setState(() => _pos = d); });
      p.onPlayerStateChanged.listen((s) { if (mounted) setState(() => _playing = s == PlayerState.playing); });
      await p.setSourceDeviceFile(f.path);
      _audio = p;
    } catch (_) {}
  }

  // ── Video: streamed, not downloaded first ─────────────────────────────────
  VideoPlayerController? _video;
  bool _videoFailed = false;

  /// Plays the video straight from the Drive: the platform player fetches it
  /// in byte ranges (the content route answers 206), so playback starts after
  /// the first few hundred KB instead of after the whole file. The device copy
  /// is used when there is one (offline). If the player can't open it, the
  /// screen falls back to "Open with…".
  Future<void> _initVideo() async {
    VideoPlayerController? c;
    try {
      final f = widget.file;
      final saved = await _cache?.offline?.get(f, currentOnly: true);
      if (saved != null) {
        final tmp = await AccountTempFiles.file(_accountId, f.name);
        await tmp.writeAsBytes(saved);
        c = VideoPlayerController.file(tmp);
      } else {
        final client = _api.client;
        c = VideoPlayerController.networkUrl(
          Uri.parse('${client.baseUrl}/api/v1/files/${Uri.encodeComponent(f.id)}/content?inline=1'),
          httpHeaders: {'Authorization': 'Bearer ${client.token}'},
        );
      }
      c.addListener(_onVideoTick);
      await c.initialize();
      if (!mounted) {
        await c.dispose();
        return;
      }
      setState(() => _video = c);
      await c.play();
    } catch (_) {
      c?.removeListener(_onVideoTick);
      await c?.dispose();
      if (mounted) setState(() => _videoFailed = true);
    }
  }

  void _onVideoTick() {
    if (mounted) setState(() {});
  }

  Widget _videoView() {
    final c = _video;
    if (c == null) {
      return const Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
        CircularProgressIndicator(color: AppColors.green700),
        SizedBox(height: 12),
        Text('Starting video…', style: TextStyle(color: AppColors.muted, fontSize: 13)),
      ]));
    }
    final v = c.value;
    return Container(
      color: Colors.black,
      child: Column(children: [
        Expanded(
          child: GestureDetector(
            onTap: () => v.isPlaying ? c.pause() : c.play(),
            child: Center(
              child: Stack(alignment: Alignment.center, children: [
                AspectRatio(aspectRatio: v.aspectRatio > 0 ? v.aspectRatio : 16 / 9, child: VideoPlayer(c)),
                if (v.isBuffering) const CircularProgressIndicator(color: Colors.white),
                if (!v.isPlaying && !v.isBuffering)
                  Container(
                    decoration: const BoxDecoration(color: Colors.black45, shape: BoxShape.circle),
                    child: const Icon(Icons.play_arrow, size: 64, color: Colors.white),
                  ),
              ]),
            ),
          ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 16, 8),
            child: Row(children: [
              IconButton(
                icon: Icon(v.isPlaying ? Icons.pause : Icons.play_arrow, color: Colors.white),
                tooltip: v.isPlaying ? 'Pause' : 'Play',
                onPressed: () => v.isPlaying ? c.pause() : c.play(),
              ),
              Text(_fmtDur(v.position), style: const TextStyle(fontSize: 12, color: Colors.white70)),
              const SizedBox(width: 10),
              Expanded(
                child: VideoProgressIndicator(c,
                    allowScrubbing: true,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    colors: const VideoProgressColors(playedColor: AppColors.green700, bufferedColor: Colors.white38, backgroundColor: Colors.white12)),
              ),
              const SizedBox(width: 10),
              Text(_fmtDur(v.duration), style: const TextStyle(fontSize: 12, color: Colors.white70)),
            ]),
          ),
        ),
      ]),
    );
  }

  /// True while "Open with…" / Download is fetching the file: the buttons
  /// show it and further taps are ignored (each used to start another full
  /// download of the same file).
  bool _fetching = false;

  /// [_ensureBytes] for a user action: one at a time, with the buttons
  /// showing "Downloading…" while it runs. Null when one is already running.
  Future<Uint8List?> _bytesForAction() async {
    if (_bytes != null) return _bytes;
    if (_fetching) return null;
    setState(() => _fetching = true);
    try {
      return await _ensureBytes();
    } finally {
      if (mounted) setState(() => _fetching = false);
    }
  }

  Future<void> _download() async {
    try {
      final bytes = await _bytesForAction();
      if (bytes == null) return;
      final isMobile = Platform.isIOS || Platform.isAndroid;
      final path = await FilePicker.platform.saveFile(dialogTitle: 'Save ${widget.file.name}', fileName: safeLocalFileName(widget.file.name), bytes: isMobile ? bytes : null);
      if (path == null) return;
      if (!isMobile) await File(path).writeAsBytes(bytes);
      _snack('"${widget.file.name}" saved');
    } catch (e) {
      _snack('Download failed: ${_errorText(e)}', err: true);
    }
  }

  Future<void> _openWithSystem() async {
    try {
      final bytes = await _bytesForAction();
      if (bytes == null) return;
      final f = await AccountTempFiles.file(_accountId, widget.file.name);
      await f.writeAsBytes(bytes);
      final res = await OpenFilex.open(f.path);
      if (res.type != ResultType.done) {
        _snack(res.type == ResultType.noAppToOpen
            ? 'No app on this device can open "${widget.file.name}".'
            : 'Could not open: ${res.message}', err: true);
      }
    } catch (e) {
      _snack('Could not open: ${_errorText(e)}', err: true);
    }
  }

  /// A link tapped in a PDF: only https and mailto, and only after the user
  /// has seen the full address.
  Future<void> _openPdfLink(String raw) async {
    final uri = allowedPdfLink(raw);
    if (uri == null) {
      _snack('This link can\'t be opened from the app.', err: true);
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(uri.scheme == 'mailto' ? 'Write an email?' : 'Open this link?'),
        content: SelectableText(uri.toString(), style: const TextStyle(fontSize: 13, color: AppColors.body)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Open')),
        ],
      ),
    );
    if (ok == true) {
      try {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
      } catch (_) {}
    }
  }

  void _snack(String m, {bool err = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), backgroundColor: err ? AppColors.filePdf : AppColors.green700));
  }

  DriveApi get _api => context.read<DriveAccountManager>().activeApi!;
  String get _accountId => context.read<DriveAccountManager>().activeAccount!.id;

  void _showVersions() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      builder: (ctx) => FutureBuilder<List<DriveVersion>>(
        future: _api.listVersions(widget.file.id),
        builder: (ctx, snap) => Container(
          height: MediaQuery.of(ctx).size.height * 0.6,
          padding: const EdgeInsets.all(20),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Row(children: [Icon(Icons.history, color: AppColors.green800, size: 20), SizedBox(width: 8), Text('Version history', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: AppColors.heading))]),
            const SizedBox(height: 12),
            const Divider(),
            Expanded(
              child: snap.connectionState == ConnectionState.waiting
                  ? const Center(child: CircularProgressIndicator(color: AppColors.green700))
                  : (snap.data?.isEmpty ?? true)
                      ? const Center(child: Text('No versions', style: TextStyle(color: AppColors.muted)))
                      : ListView(children: snap.data!.map((v) => ListTile(
                            dense: true,
                            leading: Icon(v.isCurrent ? Icons.check_circle : Icons.history, size: 20, color: v.isCurrent ? AppColors.green700 : AppColors.muted),
                            title: Text(v.label ?? (v.createdAt != null ? DateFormat('MMM d, y  h:mm a').format(v.createdAt!.toLocal()) : v.id.substring(0, 8)), style: const TextStyle(fontSize: 13)),
                            subtitle: Text('${(v.sizeBytes / 1024).toStringAsFixed(1)} KB${v.isCurrent ? ' · current' : ''}', style: const TextStyle(fontSize: 11, color: AppColors.muted)),
                            trailing: v.isCurrent
                                ? null
                                : TextButton(
                                    onPressed: () async {
                                      Navigator.pop(ctx);
                                      try {
                                        await _api.restoreVersion(widget.file.id, v.id);
                                        _snack('Version restored');
                                        setState(() { _loading = true; _bytes = null; });
                                        if (_inlineable) _load();
                                      } catch (e) {
                                        _snack('Restore failed: ${friendlyError(e)}', err: true);
                                      }
                                    },
                                    child: const Text('Restore'),
                                  ),
                          )).toList()),
            ),
          ]),
        ),
      ),
    );
  }

  void _showComments() {
    final ctrl = TextEditingController();
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      builder: (ctx) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
        child: StatefulBuilder(builder: (ctx, setSheet) {
          Future<List<DriveComment>> load() => _api.listComments(widget.file.id);
          var future = load();
          return SizedBox(
            height: MediaQuery.of(ctx).size.height * 0.6,
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Row(children: [Icon(Icons.comment_outlined, color: AppColors.green800, size: 20), SizedBox(width: 8), Text('Comments', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: AppColors.heading))]),
                const SizedBox(height: 8),
                const Divider(),
                Expanded(
                  child: FutureBuilder<List<DriveComment>>(
                    future: future,
                    builder: (ctx, snap) => snap.connectionState == ConnectionState.waiting
                        ? const Center(child: CircularProgressIndicator(color: AppColors.green700))
                        : (snap.data?.isEmpty ?? true)
                            ? const Center(child: Text('No comments yet', style: TextStyle(color: AppColors.muted)))
                            : ListView(children: snap.data!.map((c) => Padding(
                                  padding: const EdgeInsets.symmetric(vertical: 8),
                                  child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                    CircleAvatar(radius: 14, backgroundColor: AppColors.green700, child: Text(c.authorName.isNotEmpty ? c.authorName[0].toUpperCase() : '?', style: const TextStyle(color: AppColors.white, fontSize: 11))),
                                    const SizedBox(width: 10),
                                    Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                      Text(c.authorName, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: AppColors.heading)),
                                      Text(c.body, style: const TextStyle(fontSize: 13, color: AppColors.body)),
                                    ])),
                                  ]),
                                )).toList()),
                  ),
                ),
                Row(children: [
                  Expanded(child: TextField(controller: ctrl, decoration: InputDecoration(hintText: 'Add a comment…', filled: true, fillColor: AppColors.grey96, border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none), contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10)))),
                  const SizedBox(width: 8),
                  IconButton(
                    icon: const Icon(Icons.send, color: AppColors.green700),
                    onPressed: () async {
                      final body = ctrl.text.trim();
                      if (body.isEmpty) return;
                      ctrl.clear();
                      try {
                        await _api.addComment(widget.file.id, body);
                        setSheet(() { future = load(); });
                      } catch (e) {
                        _snack('Comment failed: ${friendlyError(e)}', err: true);
                      }
                    },
                  ),
                ]),
              ]),
            ),
          );
        }),
      ),
    );
  }

  String _fmtDur(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return d.inHours > 0 ? '${d.inHours}:$m:$s' : '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final scaffold = Scaffold(
      backgroundColor: AppColors.grey98,
      appBar: AppBar(
        title: Row(children: [
          Flexible(child: Text(widget.file.name, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis)),
          if (_editing && _dirty) const Padding(padding: EdgeInsets.only(left: 6), child: Icon(Icons.circle, size: 8, color: AppColors.away)),
        ]),
        backgroundColor: AppColors.white,
        foregroundColor: AppColors.heading,
        elevation: 0,
        actions: [
          // Text edit controls (mirror the Drive's editor).
          if (_isText && _editing)
            _saving
                ? const Padding(padding: EdgeInsets.symmetric(horizontal: 14), child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.green700)))
                : IconButton(icon: const Icon(Icons.save, color: AppColors.green700), tooltip: 'Save (⌘/Ctrl+S)', onPressed: _dirty ? _saveText : null),
          if (_canEditText)
            IconButton(
              icon: Icon(_editing ? Icons.edit_off : Icons.edit, color: _editing ? AppColors.green800 : AppColors.azure47),
              tooltip: _editing ? 'Stop editing' : 'Edit',
              onPressed: () => _editing ? _exitEdit() : _enterEdit(),
            ),
          IconButton(icon: const Icon(Icons.history, color: AppColors.azure47), tooltip: 'Version history', onPressed: _showVersions),
          IconButton(icon: const Icon(Icons.comment_outlined, color: AppColors.azure47), tooltip: 'Comments', onPressed: _showComments),
          IconButton(icon: const Icon(Icons.open_in_new, color: AppColors.azure47), tooltip: 'Open with…', onPressed: _fetching ? null : _openWithSystem),
          IconButton(icon: const Icon(Icons.download, color: AppColors.azure47), tooltip: 'Download', onPressed: _download),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator(color: AppColors.green700))
          : _error != null
              ? _errorView()
              : Column(children: [
                  if (_fromDevice)
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                      color: AppColors.grey96,
                      child: const Row(children: [
                        Icon(Icons.cloud_off, size: 16, color: AppColors.body),
                        SizedBox(width: 8),
                        Expanded(child: Text('Offline: showing the copy saved on this device. It may not have the latest changes.',
                            style: TextStyle(fontSize: 12, color: AppColors.body))),
                      ]),
                    ),
                  Expanded(child: _preview()),
                ]),
    );

    // Cmd/Ctrl+S saves while editing; guard against losing unsaved changes on back.
    return PopScope(
      canPop: !(_editing && _dirty),
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        final nav = Navigator.of(context);
        final save = await _confirmDiscard();
        if (save == null) return; // stay
        if (save) await _saveText();
        if (mounted) nav.pop();
      },
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.keyS, meta: true): () { if (_editing) _saveText(); },
          const SingleActivator(LogicalKeyboardKey.keyS, control: true): () { if (_editing) _saveText(); },
        },
        child: Focus(autofocus: false, child: scaffold),
      ),
    );
  }

  Future<bool?> _confirmDiscard() => showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Unsaved changes'),
          content: const Text('Save your changes before leaving?'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Keep editing')),
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Discard')),
            ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save')),
          ],
        ),
      );

  Widget _errorView() => Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Icon(Icons.error_outline, size: 48, color: AppColors.filePdf),
          const SizedBox(height: 16),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Text(_error!, style: const TextStyle(color: AppColors.body), textAlign: TextAlign.center),
          ),
          const SizedBox(height: 16),
          ElevatedButton(onPressed: () { setState(() { _loading = true; _error = null; }); _load(); }, child: const Text('Retry')),
        ]),
      );

  Widget _preview() {
    if (_isPdf && _bytes != null) {
      // The viewer's own link handling opens any scheme (file:, smb:,
      // search-ms:, ms-…) and skips its prompt for anything containing
      // "mailto". Its dialog is off: links come to _openPdfLink instead.
      return SfPdfViewer.memory(_bytes!,
          canShowHyperlinkDialog: false, onHyperlinkClicked: (d) => _openPdfLink(d.uri));
    }
    if (_isImage && _bytes != null) {
      return InteractiveViewer(minScale: 0.5, maxScale: 5, child: Center(child: Image.memory(_bytes!, fit: BoxFit.contain)));
    }
    if (_isText && _bytes != null) {
      const style = TextStyle(fontSize: 13, fontFamily: 'monospace', color: AppColors.heading, height: 1.5);
      if (_editing && _textCtrl != null) {
        return Container(
          color: const Color(0xFFFAFAFA),
          child: TextField(
            controller: _textCtrl,
            maxLines: null,
            expands: true,
            textAlignVertical: TextAlignVertical.top,
            keyboardType: TextInputType.multiline,
            style: style,
            onChanged: (_) => setState(() {}), // refresh dirty state
            decoration: const InputDecoration(
              border: InputBorder.none,
              filled: false,
              isDense: true,
              contentPadding: EdgeInsets.all(16),
            ),
          ),
        );
      }
      return Container(
        color: const Color(0xFFFAFAFA),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: SelectableText(utf8.decode(_bytes!, allowMalformed: true), style: style),
        ),
      );
    }
    if (_isAudio) return _audioView();
    if (_isVideo && !_videoFailed) return _videoView();
    if (_isOffice) return _officeView();
    return _unsupportedView();
  }

  Widget _officeView() => Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Container(
            width: 80,
            height: 80,
            decoration: BoxDecoration(color: AppColors.filePsd.withValues(alpha: 0.15), borderRadius: BorderRadius.circular(16)),
            child: const Icon(Icons.edit_document, size: 40, color: AppColors.filePsd),
          ),
          const SizedBox(height: 16),
          Text(widget.file.name, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: AppColors.heading), textAlign: TextAlign.center),
          const SizedBox(height: 24),
          // Offline: Office Online can't load; open the saved copy instead.
          if ((_fromDevice || (_cache?.isOffline ?? false)) && !(_cache?.keptFileIds.contains(widget.file.id) ?? false) && _bytes == null)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 32),
              child: Text(_notSavedOffline, textAlign: TextAlign.center, style: TextStyle(color: AppColors.body)),
            )
          else if (_fromDevice || (_cache?.isOffline ?? false))
            ElevatedButton.icon(
              onPressed: _fetching ? null : _openWithSystem,
              icon: const Icon(Icons.offline_pin, size: 18),
              label: const Text('Open the saved copy'),
              style: ElevatedButton.styleFrom(backgroundColor: AppColors.green800, foregroundColor: AppColors.white),
            )
          else
          ElevatedButton.icon(
            onPressed: () => Navigator.of(context).pushReplacement(MaterialPageRoute(builder: (_) => DriveOfficeEditor(file: widget.file))),
            icon: const Icon(Icons.open_in_new, size: 18),
            // Viewers get read-only Office Online (WOPI enforces it server-side) —
            // don't mislabel it "Edit".
            label: Text(widget.file.writable ? 'Edit in Office Online' : 'Open in Office Online'),
            style: ElevatedButton.styleFrom(backgroundColor: AppColors.green800, foregroundColor: AppColors.white),
          ),
        ]),
      );

  Widget _audioView() => Center(
        child: Container(
          constraints: const BoxConstraints(maxWidth: 400),
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Container(width: 120, height: 120, decoration: BoxDecoration(color: AppColors.greenActiveBg, borderRadius: BorderRadius.circular(60)), child: const Icon(Icons.music_note, size: 56, color: AppColors.green800)),
            const SizedBox(height: 24),
            Text(widget.file.name, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: AppColors.heading), textAlign: TextAlign.center),
            const SizedBox(height: 16),
            Slider(
              value: _dur.inMilliseconds > 0 ? (_pos.inMilliseconds / _dur.inMilliseconds).clamp(0.0, 1.0) : 0,
              activeColor: AppColors.green700,
              onChanged: (v) => _audio?.seek(Duration(milliseconds: (v * _dur.inMilliseconds).round())),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                Text(_fmtDur(_pos), style: const TextStyle(fontSize: 12, color: AppColors.muted)),
                Text(_fmtDur(_dur), style: const TextStyle(fontSize: 12, color: AppColors.muted)),
              ]),
            ),
            const SizedBox(height: 16),
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(color: AppColors.green800, borderRadius: BorderRadius.circular(32)),
              child: IconButton(
                icon: Icon(_playing ? Icons.pause : Icons.play_arrow, size: 32),
                color: AppColors.white,
                onPressed: () => _playing ? _audio?.pause() : _audio?.resume(),
              ),
            ),
          ]),
        ),
      );

  Widget _unsupportedView() => Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Icon(Icons.insert_drive_file, size: 64, color: AppColors.muted),
          const SizedBox(height: 16),
          Text(widget.file.name, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: AppColors.heading), textAlign: TextAlign.center),
          const SizedBox(height: 4),
          Text('${_ext.toUpperCase()} file  ·  ${widget.file.sizeFormatted}', style: const TextStyle(fontSize: 14, color: AppColors.body)),
          const SizedBox(height: 24),
          const Text('No inline preview for this type.', style: TextStyle(color: AppColors.muted, fontSize: 13)),
          const SizedBox(height: 16),
          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            ElevatedButton.icon(
                onPressed: _fetching ? null : _openWithSystem,
                icon: _fetching
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.white))
                    : const Icon(Icons.open_in_new, size: 18),
                label: Text(_fetching ? 'Downloading ${widget.file.sizeFormatted}…' : 'Open with…'),
                style: ElevatedButton.styleFrom(backgroundColor: AppColors.green800, foregroundColor: AppColors.white,
                    disabledBackgroundColor: AppColors.green800.withValues(alpha: 0.75), disabledForegroundColor: AppColors.white)),
            const SizedBox(width: 12),
            OutlinedButton.icon(onPressed: _fetching ? null : _download, icon: const Icon(Icons.download, size: 18), label: const Text('Download'), style: OutlinedButton.styleFrom(foregroundColor: AppColors.green700)),
          ]),
        ]),
      );
}

/// Offline, with no copy of the file on this device.
class _OfflineNotSaved implements Exception {
  const _OfflineNotSaved();
}
