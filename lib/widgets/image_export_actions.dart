import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import '../models/generation_models.dart';
import '../services/library_repository.dart';

typedef PickDirectoryCallback = Future<Uri?> Function({String? dialogTitle});

String _formatExportDestinationLabel(Uri uri, {required bool isSingleFile}) {
  if (uri.isScheme('file')) {
    final path = uri.toFilePath();
    if (path.isNotEmpty) return path;
  }
  return isSingleFile ? '選択した保存先' : '選択したフォルダ';
}

/// Saves a single generated image using the platform save dialog (Downloads on
/// desktop, Storage Access Framework on Android) and reports status via SnackBar.
Future<bool> saveSingleGeneratedImage(
  BuildContext context,
  WorkspaceController controller,
  GeneratedImageRecord record, {
  String? dialogTitle,
}) async {
  try {
    final savedUri = await controller.saveGeneratedImage(
      record,
      dialogTitle: dialogTitle,
    );
    if (savedUri == null) return false;
    if (!context.mounted) return true;
    final label = _formatExportDestinationLabel(savedUri, isSingleFile: true);
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text('画像を保存しました ($label)')),
    );
    return true;
  } catch (e) {
    if (!context.mounted) return false;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text('画像の保存に失敗しました: $e')),
    );
    return false;
  }
}

Future<int> _runDirectoryExportWithPicker(
  BuildContext context, {
  required String dialogTitle,
  required Future<int> Function(String directoryPath) onFileDirectory,
  required Future<int> Function(Uri treeUri) onSafTreeUri,
  required String Function(int count, String destinationLabel) successMessage,
  required String errorPrefix,
  PickDirectoryCallback? pickDirectoryOverride,
}) async {
  try {
    final dirUri = await (pickDirectoryOverride != null
        ? pickDirectoryOverride(dialogTitle: dialogTitle)
        : FilePicker.pickDirectory(dialogTitle: dialogTitle));
    if (!context.mounted || dirUri == null) return 0;

    final int count;
    final String destinationLabel;
    if (dirUri.isScheme('file')) {
      final dirPath = dirUri.toFilePath();
      if (dirPath.isEmpty) return 0;
      count = await onFileDirectory(dirPath);
      destinationLabel = dirPath;
    } else if (dirUri.isScheme('content')) {
      count = await onSafTreeUri(dirUri);
      destinationLabel = '選択したフォルダ';
    } else {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('未対応の出力先スキームです: ${dirUri.scheme}')),
      );
      return 0;
    }

    if (!context.mounted) return count;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(
          count > 0
              ? successMessage(count, destinationLabel)
              : '対象の画像がありませんでした。',
        ),
      ),
    );
    return count;
  } catch (e) {
    if (!context.mounted) return 0;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text('$errorPrefix: $e')),
    );
    return 0;
  }
}

Future<GenerationSession> _resolveFreshSession(
  WorkspaceController controller,
  String sessionId, {
  required bool pickedOnly,
}) async {
  if (controller.library.isSessionDeleted(sessionId)) {
    throw StateError('対象のセッションは既に削除されています。');
  }
  var latestSession = controller.findSessionById(sessionId);
  latestSession ??= await controller.loadSessionById(sessionId);
  if (controller.library.isSessionDeleted(sessionId) || latestSession == null) {
    throw StateError('対象のセッションは既に削除されています。');
  }
  if (pickedOnly && latestSession.pickedCount == 0) {
    throw StateError('採用ステータスの画像がありません。');
  }
  return latestSession;
}

Future<({GenerationSession session, List<GeneratedImageRecord> records})>
_resolveFreshRecords(
  WorkspaceController controller,
  String sessionId,
  Set<String> targetIds,
) async {
  final latestSession = await _resolveFreshSession(
    controller,
    sessionId,
    pickedOnly: false,
  );
  final liveRecords = latestSession.images
      .where((img) => targetIds.contains(img.id))
      .toList(growable: false);
  if (liveRecords.isEmpty) {
    throw StateError('対象の画像が見つかりませんでした。');
  }
  return (session: latestSession, records: liveRecords);
}

/// Exports one [GenerationSession] to a user-selected directory or SAF tree.
Future<int> exportSessionWithPicker(
  BuildContext context,
  WorkspaceController controller,
  GenerationSession session, {
  required bool pickedOnly,
  PickDirectoryCallback? pickDirectoryOverride,
  SafFileWriter? safWriterOverride,
}) async {
  if (pickedOnly && session.pickedCount == 0) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(content: Text('採用ステータスの画像がありません。')),
    );
    return 0;
  }
  if (!pickedOnly && session.images.isEmpty) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(content: Text('エクスポート対象の画像がありません。')),
    );
    return 0;
  }

  return _runDirectoryExportWithPicker(
    context,
    dialogTitle: pickedOnly ? '採用画像の出力先フォルダを選択' : '全画像の出力先フォルダを選択',
    pickDirectoryOverride: pickDirectoryOverride,
    onFileDirectory: (dirPath) async {
      final latestSession = await _resolveFreshSession(
        controller,
        session.id,
        pickedOnly: pickedOnly,
      );
      return controller.exportSession(
        session: latestSession,
        targetDirectoryPath: dirPath,
        pickedOnly: pickedOnly,
      );
    },
    onSafTreeUri: (treeUri) async {
      final latestSession = await _resolveFreshSession(
        controller,
        session.id,
        pickedOnly: pickedOnly,
      );
      return controller.exportSessionToSaf(
        session: latestSession,
        treeUri: treeUri,
        pickedOnly: pickedOnly,
        safWriter: safWriterOverride,
      );
    },
    successMessage: (count, destinationLabel) =>
        '$count 枚の画像とメタデータを書き出しました ($destinationLabel)',
    errorPrefix: 'エクスポートに失敗しました',
  );
}

/// Exports specific captured [records] belonging to [session] to a user-selected
/// directory or SAF tree.
Future<int> exportRecordsWithPicker(
  BuildContext context,
  WorkspaceController controller,
  GenerationSession session,
  List<GeneratedImageRecord> records, {
  PickDirectoryCallback? pickDirectoryOverride,
  SafFileWriter? safWriterOverride,
}) async {
  if (records.isEmpty) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(content: Text('エクスポート対象の画像がありません。')),
    );
    return 0;
  }
  final targetIds = {for (final r in records) r.id};

  return _runDirectoryExportWithPicker(
    context,
    dialogTitle: '回収画像の保存先フォルダを選択 (${records.length}枚)',
    pickDirectoryOverride: pickDirectoryOverride,
    onFileDirectory: (dirPath) async {
      final fresh = await _resolveFreshRecords(
        controller,
        session.id,
        targetIds,
      );
      return controller.exportImageRecords(
        session: fresh.session,
        records: fresh.records,
        targetDirectoryPath: dirPath,
      );
    },
    onSafTreeUri: (treeUri) async {
      final fresh = await _resolveFreshRecords(
        controller,
        session.id,
        targetIds,
      );
      return controller.exportImageRecordsToSaf(
        session: fresh.session,
        records: fresh.records,
        treeUri: treeUri,
        safWriter: safWriterOverride,
      );
    },
    successMessage: (count, destinationLabel) =>
        '$count 枚の回収画像とメタデータを保存しました ($destinationLabel)',
    errorPrefix: '保存に失敗しました',
  );
}

/// Exports multiple [sessions] to a user-selected directory or SAF tree.
Future<int> exportMultipleSessionsWithPicker(
  BuildContext context,
  WorkspaceController controller,
  List<GenerationSession> sessions, {
  required bool pickedOnly,
  PickDirectoryCallback? pickDirectoryOverride,
  SafFileWriter? safWriterOverride,
}) async {
  final eligibleImageCount = sessions.fold<int>(
    0,
    (sum, s) => sum + (pickedOnly ? s.pickedCount : s.images.length),
  );
  if (sessions.isEmpty || eligibleImageCount == 0) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(
          pickedOnly ? '書き出し対象の採用画像がありません。' : '書き出し対象の画像がありません。',
        ),
      ),
    );
    return 0;
  }

  List<GenerationSession> resolveFreshSessions() {
    final fresh = <GenerationSession>[];
    for (final s in sessions) {
      if (controller.library.isSessionDeleted(s.id)) continue;
      final latest = controller.findSessionById(s.id) ?? s;
      final count = pickedOnly ? latest.pickedCount : latest.images.length;
      if (count > 0) {
        fresh.add(latest);
      }
    }
    return fresh;
  }

  var exportedSessionCount = sessions
      .where((s) => (pickedOnly ? s.pickedCount : s.images.length) > 0)
      .length;

  return _runDirectoryExportWithPicker(
    context,
    dialogTitle: pickedOnly
        ? '一括書き出し（採用画像）の出力先を選択'
        : '一括書き出し（全画像）の出力先を選択',
    pickDirectoryOverride: pickDirectoryOverride,
    onFileDirectory: (dirPath) {
      final freshSessions = resolveFreshSessions();
      exportedSessionCount = freshSessions.length;
      if (freshSessions.isEmpty) {
        throw StateError(
          pickedOnly ? '書き出し対象の採用画像がありません。' : '書き出し対象の画像がありません。',
        );
      }
      return controller.exportMultipleSessions(
        sessions: freshSessions,
        targetDirectoryPath: dirPath,
        pickedOnly: pickedOnly,
      );
    },
    onSafTreeUri: (treeUri) {
      final freshSessions = resolveFreshSessions();
      exportedSessionCount = freshSessions.length;
      if (freshSessions.isEmpty) {
        throw StateError(
          pickedOnly ? '書き出し対象の採用画像がありません。' : '書き出し対象の画像がありません。',
        );
      }
      return controller.exportMultipleSessionsToSaf(
        sessions: freshSessions,
        treeUri: treeUri,
        pickedOnly: pickedOnly,
        safWriter: safWriterOverride,
      );
    },
    successMessage: (count, destinationLabel) =>
        '$exportedSessionCountセッションから $count 枚の画像を書き出しました ($destinationLabel)',
    errorPrefix: '一括書き出しに失敗しました',
  );
}
