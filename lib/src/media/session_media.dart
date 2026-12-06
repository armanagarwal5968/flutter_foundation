import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:file_picker/file_picker.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import '../telemetry/performance_timing.dart';
import 'storage_upload_stub.dart'
    if (dart.library.io) 'storage_upload_io.dart'
    as platform_upload;

enum SessionMediaType {
  image,
  video,
  pdf,
  youtube;

  static SessionMediaType fromName(String? value) => values.firstWhere(
    (type) => type.name == value,
    orElse: () => SessionMediaType.pdf,
  );

  IconData get icon => switch (this) {
    SessionMediaType.image => Icons.image_outlined,
    SessionMediaType.video => Icons.video_library_outlined,
    SessionMediaType.pdf => Icons.picture_as_pdf_outlined,
    SessionMediaType.youtube => Icons.play_circle_outline,
  };
}

class SessionMediaAsset {
  const SessionMediaAsset({
    required this.id,
    required this.title,
    required this.type,
    required this.storagePath,
    this.description,
    this.fileName,
    this.contentType,
    this.sizeBytes,
    this.sortOrder = 0,
    this.visibleToPatient = true,
    this.status = 'ready',
    this.version = 1,
    this.externalUrl,
    this.videoId,
  });

  factory SessionMediaAsset.fromDocument(
    DocumentSnapshot<Map<String, dynamic>> document,
  ) {
    final data = document.data() ?? const <String, dynamic>{};
    return SessionMediaAsset(
      id: document.id,
      title: data['title'] as String? ?? data['fileName'] as String? ?? 'File',
      description: data['description'] as String?,
      type: SessionMediaType.fromName(data['mediaType'] as String?),
      storagePath: data['storagePath'] as String? ?? '',
      fileName: data['fileName'] as String?,
      contentType: data['contentType'] as String?,
      sizeBytes: (data['sizeBytes'] as num?)?.toInt(),
      sortOrder: (data['sortOrder'] as num?)?.toInt() ?? 0,
      visibleToPatient: data['visibleToPatient'] as bool? ?? true,
      status: data['status'] as String? ?? 'ready',
      version: (data['version'] as num?)?.toInt() ?? 1,
      externalUrl: data['externalUrl'] as String?,
      videoId: data['videoId'] as String?,
    );
  }

  final String id;
  final String title;
  final String? description;
  final SessionMediaType type;
  final String storagePath;
  final String? fileName;
  final String? contentType;
  final int? sizeBytes;
  final int sortOrder;
  final bool visibleToPatient;
  final String status;
  final int version;
  final String? externalUrl;
  final String? videoId;

  bool get isExternal => externalUrl?.isNotEmpty == true;
}

class SessionMediaRepository {
  SessionMediaRepository({
    FirebaseFirestore? firestore,
    FirebaseStorage? storage,
    FirebaseFunctions? functions,
  }) : _firestore = firestore ?? FirebaseFirestore.instance,
       _storage = storage ?? FirebaseStorage.instance,
       _functions =
           functions ?? FirebaseFunctions.instanceFor(region: 'asia-south1');

  final FirebaseFirestore _firestore;
  final FirebaseStorage _storage;
  final FirebaseFunctions _functions;

  Stream<List<SessionMediaAsset>> watchStandardMedia(String sessionId) =>
      _combineResources(
        _firestore
            .collection('programme_sessions')
            .doc(sessionId)
            .collection('media')
            .where('status', isEqualTo: 'published')
            .orderBy('sortOrder')
            .snapshots()
            .timeFirstEvent('load_session_media')
            .map(
              (snapshot) =>
                  snapshot.docs.map(SessionMediaAsset.fromDocument).toList(),
            ),
        _firestore
            .collection('programme_sessions')
            .doc(sessionId)
            .collection('links')
            .where('status', isEqualTo: 'published')
            .orderBy('sortOrder')
            .snapshots()
            .timeFirstEvent('load_session_links')
            .map(
              (snapshot) =>
                  snapshot.docs.map(SessionMediaAsset.fromDocument).toList(),
            ),
      );

  Stream<List<SessionMediaAsset>> watchAllStandardMedia(String sessionId) =>
      _combineResources(
        _firestore
            .collection('programme_sessions')
            .doc(sessionId)
            .collection('media')
            .orderBy('sortOrder')
            .snapshots()
            .timeFirstEvent('load_session_media_all')
            .map(
              (snapshot) =>
                  snapshot.docs.map(SessionMediaAsset.fromDocument).toList(),
            ),
        _firestore
            .collection('programme_sessions')
            .doc(sessionId)
            .collection('links')
            .orderBy('sortOrder')
            .snapshots()
            .timeFirstEvent('load_session_links_all')
            .map(
              (snapshot) =>
                  snapshot.docs.map(SessionMediaAsset.fromDocument).toList(),
            ),
      );

  Stream<List<SessionMediaAsset>> _combineResources(
    Stream<List<SessionMediaAsset>> media,
    Stream<List<SessionMediaAsset>> links,
  ) {
    late final StreamController<List<SessionMediaAsset>> controller;
    StreamSubscription<List<SessionMediaAsset>>? mediaSubscription;
    StreamSubscription<List<SessionMediaAsset>>? linkSubscription;
    var mediaAssets = const <SessionMediaAsset>[];
    var linkAssets = const <SessionMediaAsset>[];
    void emit() {
      final combined = [...mediaAssets, ...linkAssets]
        ..sort((left, right) => left.sortOrder.compareTo(right.sortOrder));
      controller.add(combined);
    }

    controller = StreamController<List<SessionMediaAsset>>(
      onListen: () {
        mediaSubscription = media.listen((assets) {
          mediaAssets = assets;
          emit();
        }, onError: controller.addError);
        linkSubscription = links.listen((assets) {
          linkAssets = assets;
          emit();
        }, onError: controller.addError);
      },
      onCancel: () async {
        await mediaSubscription?.cancel();
        await linkSubscription?.cancel();
      },
    );
    return controller.stream;
  }

  Stream<List<SessionMediaAsset>> watchPatientMedia({
    required String patientId,
    required String sessionId,
    bool onlyPatientVisible = false,
  }) {
    Query<Map<String, dynamic>> query = _firestore
        .collection('patient_records')
        .doc(patientId)
        .collection('sessions')
        .doc(sessionId)
        .collection('attachments')
        .where('status', isEqualTo: 'ready');
    if (onlyPatientVisible) {
      query = query.where('visibleToPatient', isEqualTo: true);
    }
    return query
        .orderBy('createdAt')
        .snapshots()
        .timeFirstEvent('load_patient_media')
        .map(
          (snapshot) =>
              snapshot.docs.map(SessionMediaAsset.fromDocument).toList(),
        );
  }

  Future<void> uploadStandardMedia({
    required String sessionId,
    required String title,
    required SessionMediaType type,
    String? description,
    int sortOrder = 0,
    void Function(double progress)? onProgress,
  }) async {
    if (type == SessionMediaType.youtube) {
      throw ArgumentError('Use addStandardYoutubeLink for YouTube resources.');
    }
    final mediaId =
        _firestore
            .collection('programme_sessions')
            .doc(sessionId)
            .collection('media')
            .doc()
            .id;
    final picked = await _pick(type);
    if (picked == null) return;
    final timing = _startUploadTiming('media_upload_standard', type, picked);
    final path = 'standard_session_media/$sessionId/$mediaId/${picked.name}';
    try {
      await _upload(path, picked, onProgress);
    } on Object {
      timing.stop(outcome: 'error');
      rethrow;
    }
    timing.step('storage_upload');
    try {
      await _functions.callTimed('registerStandardSessionMedia', {
        'sessionId': sessionId,
        'mediaId': mediaId,
        'title': title.trim(),
        'description': description?.trim(),
        'mediaType': type.name,
        'storagePath': path,
        'fileName': picked.name,
        'contentType': _contentType(type, picked.extension),
        'sizeBytes': picked.size,
        'sortOrder': sortOrder,
      });
      timing.step('register');
      timing.stop();
    } catch (_) {
      timing.stop(outcome: 'error');
      await _storage.ref(path).delete().catchError((_) {});
      rethrow;
    }
  }

  Future<void> addStandardYoutubeLink({
    required String sessionId,
    required String title,
    required String url,
    String? description,
    int sortOrder = 0,
  }) async {
    final linkId =
        _firestore
            .collection('programme_sessions')
            .doc(sessionId)
            .collection('links')
            .doc()
            .id;
    await _functions.callTimed('registerStandardSessionLink', {
      'sessionId': sessionId,
      'linkId': linkId,
      'title': title.trim(),
      'description': description?.trim(),
      'url': url.trim(),
      'sortOrder': sortOrder,
    });
  }

  Future<void> uploadPatientMedia({
    required String patientId,
    required String sessionId,
    required String title,
    required SessionMediaType type,
    String? description,
    bool visibleToPatient = true,
    void Function(double progress)? onProgress,
  }) async {
    if (type == SessionMediaType.youtube) {
      throw ArgumentError('YouTube links are standard session resources only.');
    }
    final attachmentId =
        _firestore
            .collection('patient_records')
            .doc(patientId)
            .collection('sessions')
            .doc(sessionId)
            .collection('attachments')
            .doc()
            .id;
    final picked = await _pick(type);
    if (picked == null) return;
    final timing = _startUploadTiming('media_upload_patient', type, picked);
    final path =
        'patient_session_media/$patientId/$sessionId/$attachmentId/${picked.name}';
    try {
      await _upload(path, picked, onProgress);
    } on Object {
      timing.stop(outcome: 'error');
      rethrow;
    }
    timing.step('storage_upload');
    try {
      await _functions.callTimed('registerPatientSessionMedia', {
        'patientId': patientId,
        'sessionId': sessionId,
        'attachmentId': attachmentId,
        'title': title.trim(),
        'description': description?.trim(),
        'mediaType': type.name,
        'storagePath': path,
        'fileName': picked.name,
        'contentType': _contentType(type, picked.extension),
        'sizeBytes': picked.size,
        'visibleToPatient': visibleToPatient,
      });
      timing.step('register');
      timing.stop();
    } catch (_) {
      timing.stop(outcome: 'error');
      await _storage.ref(path).delete().catchError((_) {});
      rethrow;
    }
  }

  Future<void> archiveStandardMedia({
    required String sessionId,
    required String mediaId,
    bool external = false,
  }) => _functions.callTimed(
    external ? 'archiveStandardSessionLink' : 'archiveStandardSessionMedia',
    {'sessionId': sessionId, external ? 'linkId' : 'mediaId': mediaId},
  );

  Future<void> updateStandardMedia({
    required String sessionId,
    required String mediaId,
    required String title,
    required int sortOrder,
    String? description,
    bool published = true,
    bool external = false,
  }) => _functions.callTimed(
    external ? 'updateStandardSessionLink' : 'updateStandardSessionMedia',
    {
      'sessionId': sessionId,
      external ? 'linkId' : 'mediaId': mediaId,
      'title': title,
      'description': description,
      'sortOrder': sortOrder,
      'published': published,
    },
  );

  Future<void> archivePatientMedia({
    required String patientId,
    required String sessionId,
    required String attachmentId,
  }) => _functions.callTimed('archivePatientSessionMedia', {
    'patientId': patientId,
    'sessionId': sessionId,
    'attachmentId': attachmentId,
  });

  Future<String> downloadUrl(SessionMediaAsset asset) async {
    if (asset.isExternal) return asset.externalUrl!;
    final result = await _functions.callTimed('getSessionMediaUrl', {
      'storagePath': asset.storagePath,
    });
    final data = Map<String, dynamic>.from(result.data as Map);
    return data['url'] as String;
  }

  /// Starts after the file picker closes so time spent choosing a file is
  /// not counted. Size is bucketed so traces can be compared by file size.
  TimedOperation _startUploadTiming(
    String name,
    SessionMediaType type,
    PlatformFile file,
  ) {
    final megabytes = file.size / (1024 * 1024);
    final sizeBucket =
        megabytes < 1
            ? 'lt_1mb'
            : megabytes < 10
            ? '1_10mb'
            : megabytes < 50
            ? '10_50mb'
            : 'gt_50mb';
    return PerformanceTiming.instance.start(
      name,
      attributes: {'media_type': type.name, 'size_bucket': sizeBucket},
    );
  }

  Future<PlatformFile?> _pick(SessionMediaType type) async {
    final extensions = switch (type) {
      SessionMediaType.image => ['jpg', 'jpeg', 'png', 'webp'],
      SessionMediaType.video => ['mp4', 'webm', 'mov'],
      SessionMediaType.pdf => ['pdf'],
      SessionMediaType.youtube => const <String>[],
    };
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: extensions,
      withData: kIsWeb,
    );
    final file = result?.files.single;
    if (file == null || (file.bytes == null && file.path == null)) return null;
    return file;
  }

  Future<void> _upload(
    String path,
    PlatformFile file,
    void Function(double progress)? onProgress,
  ) async {
    final type = SessionMediaType.fromName(
      file.extension?.toLowerCase() == 'pdf'
          ? 'pdf'
          : ['mp4', 'webm', 'mov'].contains(file.extension?.toLowerCase())
          ? 'video'
          : 'image',
    );
    final task = platform_upload.uploadPlatformFile(
      _storage.ref(path),
      file,
      SettableMetadata(contentType: _contentType(type, file.extension)),
    );
    final subscription = task.snapshotEvents.listen((snapshot) {
      if (snapshot.totalBytes > 0) {
        onProgress?.call(snapshot.bytesTransferred / snapshot.totalBytes);
      }
    });
    try {
      await task;
    } finally {
      await subscription.cancel();
    }
  }

  String _contentType(SessionMediaType type, String? extension) =>
      switch (type) {
        SessionMediaType.image =>
          extension?.toLowerCase() == 'png'
              ? 'image/png'
              : extension?.toLowerCase() == 'webp'
              ? 'image/webp'
              : 'image/jpeg',
        SessionMediaType.video =>
          extension?.toLowerCase() == 'webm' ? 'video/webm' : 'video/mp4',
        SessionMediaType.pdf => 'application/pdf',
        SessionMediaType.youtube => 'text/uri-list',
      };
}

class SessionMediaSection extends StatelessWidget {
  const SessionMediaSection({
    required this.title,
    required this.stream,
    required this.repository,
    this.emptyMessage = 'No files have been added.',
    this.onArchive,
    this.onEdit,
    super.key,
  });

  final String title;
  final Stream<List<SessionMediaAsset>> stream;
  final SessionMediaRepository repository;
  final String emptyMessage;
  final Future<void> Function(SessionMediaAsset asset)? onArchive;
  final Future<void> Function(SessionMediaAsset asset)? onEdit;

  @override
  Widget build(BuildContext context) => StreamBuilder<List<SessionMediaAsset>>(
    stream: stream,
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        return Card(
          child: ListTile(
            leading: const Icon(Icons.error_outline),
            title: Text(title),
            subtitle: Text('Unable to load files: ${snapshot.error}'),
          ),
        );
      }
      final assets = snapshot.data ?? const <SessionMediaAsset>[];
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 16),
          Text(title, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 8),
          if (!snapshot.hasData) const LinearProgressIndicator(),
          if (snapshot.hasData && assets.isEmpty)
            Card(child: ListTile(title: Text(emptyMessage))),
          for (final asset in assets)
            Card(
              child: ListTile(
                leading: Icon(asset.type.icon),
                title: Text(asset.title),
                subtitle: Text(
                  [
                    if (asset.description?.isNotEmpty == true)
                      asset.description!,
                    if (!asset.visibleToPatient) 'Staff only',
                    if (asset.status != 'ready' && asset.status != 'published')
                      asset.status,
                  ].join('\n'),
                ),
                trailing:
                    onArchive == null && onEdit == null
                        ? const Icon(Icons.open_in_new)
                        : PopupMenuButton<String>(
                          onSelected: (value) {
                            if (value == 'open') _open(context, asset);
                            if (value == 'edit') onEdit?.call(asset);
                            if (value == 'archive') onArchive?.call(asset);
                          },
                          itemBuilder:
                              (_) => [
                                const PopupMenuItem(
                                  value: 'open',
                                  child: Text('Open'),
                                ),
                                if (onEdit != null)
                                  const PopupMenuItem(
                                    value: 'edit',
                                    child: Text('Edit details'),
                                  ),
                                if (onArchive != null)
                                  const PopupMenuItem(
                                    value: 'archive',
                                    child: Text('Archive'),
                                  ),
                              ],
                        ),
                onTap:
                    onArchive == null && onEdit == null
                        ? () => _open(context, asset)
                        : null,
              ),
            ),
        ],
      );
    },
  );

  Future<void> _open(BuildContext context, SessionMediaAsset asset) async {
    try {
      final url = await repository.downloadUrl(asset);
      if (!await launchUrl(
        Uri.parse(url),
        mode: LaunchMode.externalApplication,
      )) {
        throw StateError('The file could not be opened.');
      }
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Unable to open file: $error')));
      }
    }
  }
}
