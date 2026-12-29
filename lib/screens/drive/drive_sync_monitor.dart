// drive_sync_monitor.dart — live sync status, counters, and log.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../config/theme.dart';
import '../../services/drive/drive_sync_service.dart';

/// Saves the whole sync log as a .txt file where the user picks.
Future<void> exportSyncLog(BuildContext context, DriveSyncService s) async {
  final messenger = ScaffoldMessenger.of(context);
  try {
    final text = await s.exportLog();
    final bytes = Uint8List.fromList(utf8.encode(text));
    final n = DateTime.now();
    String two(int x) => x.toString().padLeft(2, '0');
    final name = 'Posta Drive sync log ${n.year}-${two(n.month)}-${two(n.day)} ${two(n.hour)}${two(n.minute)}.txt';
    final mobile = Platform.isIOS || Platform.isAndroid;
    final path = await FilePicker.platform.saveFile(dialogTitle: 'Save sync log', fileName: name, bytes: mobile ? bytes : null);
    if (path == null) return;
    if (!mobile) await File(path).writeAsBytes(bytes, flush: true);
    messenger.showSnackBar(const SnackBar(content: Text('Sync log saved')));
  } catch (e) {
    messenger.showSnackBar(SnackBar(content: Text('Couldn\'t save the sync log: $e')));
  }
}

class DriveSyncMonitor extends StatelessWidget {
  const DriveSyncMonitor({super.key});

  @override
  Widget build(BuildContext context) {
    DriveSyncService? sync;
    try {
      sync = context.watch<DriveSyncService>();
    } catch (_) {
      return const Scaffold(body: Center(child: Text('Sync not available')));
    }
    final s = sync;
    return Scaffold(
      backgroundColor: AppColors.grey98,
      appBar: AppBar(
        title: const Text('Sync Monitor', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        backgroundColor: AppColors.white,
        foregroundColor: AppColors.heading,
        elevation: 0,
        actions: [
          if (s.isSyncing)
            const Padding(padding: EdgeInsets.all(16), child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.green700)))
          else if (s.syncFolder != null)
            IconButton(icon: const Icon(Icons.sync, color: AppColors.green700), tooltip: 'Sync now', onPressed: () { if (!s.isEnabled) s.start(); s.syncNow(); }),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          _card(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Icon(s.isSyncing ? Icons.sync : Icons.cloud_done, color: s.isSyncing ? AppColors.green700 : AppColors.azure65, size: 20),
              const SizedBox(width: 8),
              Expanded(child: Text(s.status, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: AppColors.heading))),
            ]),
            if (s.syncFolder != null) ...[
              const SizedBox(height: 4),
              Text(s.syncFolder!, style: const TextStyle(fontSize: 12, color: AppColors.body), overflow: TextOverflow.ellipsis),
            ],
            if (s.isEnabled && !s.isPeriodic) ...[
              const SizedBox(height: 6),
              Row(children: [
                Icon(Icons.circle, size: 8, color: s.liveUpdates ? AppColors.green700 : AppColors.muted),
                const SizedBox(width: 6),
                Expanded(child: Text(
                  s.liveUpdates ? 'Live updates on: Drive changes sync within seconds' : 'Live updates reconnecting: checking every ${s.tickEvery.inSeconds} s',
                  style: const TextStyle(fontSize: 12, color: AppColors.body),
                )),
              ]),
            ],
            if (s.isSyncing && s.currentFile.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text('Working on: ${s.currentFile}', style: const TextStyle(fontSize: 12, fontFamily: 'monospace', color: AppColors.green800), overflow: TextOverflow.ellipsis),
            ],
          ])),
          const SizedBox(height: 12),
          _card(child: Row(children: [
            _stat(Icons.download, '${s.downloaded}', 'Down', AppColors.green700),
            _stat(Icons.upload, '${s.uploaded}', 'Up', AppColors.azure47),
            _stat(Icons.delete_outline, '${s.deleted}', 'Removed', AppColors.away),
            _stat(Icons.merge_type, '${s.conflicts}', 'Conflicts', AppColors.away),
            _stat(Icons.error_outline, '${s.errors}', 'Errors', AppColors.filePdf),
          ])),
          if (s.conflicts > 0) ...[
            const SizedBox(height: 12),
            _card(child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Icon(Icons.warning_amber_rounded, color: AppColors.away, size: 20),
              const SizedBox(width: 10),
              Expanded(child: Text(
                '${s.conflicts} file${s.conflicts == 1 ? '' : 's'} changed on both this device and the Drive since the last sync. '
                'Your conflict setting ("Keep this device\'s version" or "Keep the Drive\'s version") decided which copy to '
                'keep; the other copy was overwritten. See the Sync Log below for which files.',
                style: const TextStyle(fontSize: 12, color: AppColors.body),
              )),
            ])),
          ],
          const SizedBox(height: 12),
          _card(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              const Expanded(child: Text('Sync Log', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.heading))),
              TextButton.icon(
                onPressed: () => exportSyncLog(context, s),
                icon: const Icon(Icons.ios_share, size: 16),
                label: const Text('Export'),
                style: TextButton.styleFrom(foregroundColor: AppColors.green800, visualDensity: VisualDensity.compact),
              ),
            ]),
            const SizedBox(height: 4),
            Container(
              height: 320,
              decoration: BoxDecoration(color: AppColors.grey96, borderRadius: BorderRadius.circular(8)),
              child: s.log.isEmpty
                  ? const Center(child: Text('No log entries yet.', style: TextStyle(color: AppColors.muted, fontSize: 13)))
                  : ListView.builder(
                      padding: const EdgeInsets.all(8),
                      itemCount: s.log.length,
                      itemBuilder: (_, i) => Padding(
                        padding: const EdgeInsets.symmetric(vertical: 1),
                        child: Text(s.log[i], style: TextStyle(fontSize: 11, fontFamily: 'monospace', color: s.log[i].contains('FAIL') || s.log[i].contains('ERROR') ? AppColors.filePdf : s.log[i].startsWith('download') || s.log[i].startsWith('upload') ? AppColors.green800 : AppColors.body)),
                      ),
                    ),
            ),
          ])),
          const SizedBox(height: 16),
          Row(children: [
            // Dimmed while a sync runs: another tap would do nothing.
            Expanded(child: ElevatedButton.icon(
              onPressed: s.syncFolder != null && !s.isSyncing ? () { if (!s.isEnabled) s.start(); s.syncNow(); } : null,
              icon: s.isSyncing
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.muted))
                  : const Icon(Icons.sync, size: 18),
              label: Text(s.isSyncing ? 'Syncing…' : 'Sync Now'),
              style: ElevatedButton.styleFrom(backgroundColor: AppColors.green800, foregroundColor: AppColors.white, padding: const EdgeInsets.symmetric(vertical: 12)),
            )),
            const SizedBox(width: 12),
            Expanded(child: OutlinedButton.icon(
              onPressed: s.isEnabled ? () => s.stop() : null,
              icon: const Icon(Icons.stop, size: 18),
              label: const Text('Stop Sync'),
              style: OutlinedButton.styleFrom(foregroundColor: AppColors.filePdf, side: const BorderSide(color: AppColors.filePdf), padding: const EdgeInsets.symmetric(vertical: 12)),
            )),
          ]),
        ]),
      ),
    );
  }

  Widget _card({required Widget child}) => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(color: AppColors.white, borderRadius: BorderRadius.circular(12), border: Border.all(color: AppColors.grey91)),
        child: child,
      );

  Widget _stat(IconData icon, String value, String label, Color color) => Expanded(
        child: Column(children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(height: 2),
          Text(value, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: color)),
          Text(label, style: const TextStyle(fontSize: 10, color: AppColors.body)),
        ]),
      );
}
