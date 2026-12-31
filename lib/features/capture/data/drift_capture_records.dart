import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import 'package:el_ahorrador/core/database/app_database.dart';
import 'package:el_ahorrador/features/capture/domain/capture_models.dart';
import 'package:el_ahorrador/features/capture/domain/capture_ports.dart';
import 'package:el_ahorrador/features/ledger/domain/entities.dart';

/// [CaptureRecords] on the `captures` table. What was read lives in
/// `meta_json`: `{origin, operation, draft, unreviewed, merged}`.
class DriftCaptureRecords implements CaptureRecords {
  DriftCaptureRecords(this._db);

  final AppDatabase _db;

  static const _status = {
    CaptureRecordStatus.processing: 'PROCESSING',
    CaptureRecordStatus.processed: 'PROCESSED',
    CaptureRecordStatus.review: 'REVIEW',
    CaptureRecordStatus.discarded: 'DISCARDED',
    CaptureRecordStatus.failed: 'FAILED',
  };

  @override
  Future<CaptureRecord?> findActive({
    String? hash,
    String? operation,
    String? except,
  }) async {
    final review = _status[CaptureRecordStatus.review]!;
    final query = _db.select(_db.captures)
      ..where(
        (c) => c.status.isIn([_status[CaptureRecordStatus.processed]!, review]),
      );
    if (hash != null) {
      query.where(
        (c) => c.hash.equals(hash) | c.metaJson.like('%"merged":"$hash"%'),
      );
    }
    if (operation != null) {
      query.where((c) => c.metaJson.like('%"operation":"$operation"%'));
    }
    if (except != null) query.where((c) => c.id.equals(except).not());
    for (final row in await query.get()) {
      final movementId = await _movementOf(row.id);
      // A registered capture whose movement was deleted no longer counts.
      if (row.status == review || movementId != null) {
        return _recordOf(row, movementId);
      }
    }
    return null;
  }

  @override
  Future<CaptureRecord?> findSimilarPayment({
    required int amountCents,
    required MovementType type,
    required DateTime at,
    required bool fromText,
    String? counterpart,
    String? operation,
    String? except,
    Duration window = const Duration(minutes: 10),
  }) async {
    final processed = _status[CaptureRecordStatus.processed]!;
    final review = _status[CaptureRecordStatus.review]!;
    final rows = await (_db.select(
      _db.captures,
    )..where((c) => c.status.isIn([processed, review]))).get();
    for (final row in rows) {
      if (except != null && row.id == except) continue;
      final otherText = (row.hash ?? '').startsWith('text:');
      if (otherText == fromText) continue;
      final meta = _meta(row);
      if (meta['merged'] != null) continue;
      final draft = _draftOf(row);
      if (draft == null) continue;
      if (draft.amountCents != amountCents || draft.type != type) continue;
      final movementId = await _movementOf(row.id);
      if (row.status == processed && movementId == null) continue;
      final otherOp = draft.details.operation ?? meta['operation'] as String?;
      if (operation != null && otherOp != null && operation != otherOp) {
        continue;
      }
      if (!_withinWindow(draft.at, at, window) &&
          !_withinWindow(
            DateTime.fromMillisecondsSinceEpoch(row.createdAt),
            at,
            window,
          )) {
        continue;
      }
      if (!_sameCounterpart(draft.details.counterpart, counterpart)) continue;
      return _recordOf(row, movementId);
    }
    return null;
  }

  @override
  Future<String?> movementOf(String captureId) => _movementOf(captureId);

  @override
  Future<void> markReviewed(String captureId) async {
    final row = await (_db.select(
      _db.captures,
    )..where((c) => c.id.equals(captureId))).getSingleOrNull();
    if (row == null) return;
    final meta = Map<String, dynamic>.from(_meta(row))..['unreviewed'] = false;
    await (_db.update(
      _db.captures,
    )..where((c) => c.id.equals(captureId))).write(
      CapturesCompanion(
        status: Value(_status[CaptureRecordStatus.processed]!),
        metaJson: Value(jsonEncode(meta)),
      ),
    );
  }

  @override
  Future<void> markMerged(String captureId, String mergedId) async {
    Future<Capture?> find(String id) => (_db.select(
      _db.captures,
    )..where((c) => c.id.equals(id))).getSingleOrNull();
    final row = await find(captureId);
    final merged = await find(mergedId);
    if (row == null || merged == null) return;
    final meta = {..._meta(row), 'merged': merged.hash ?? ''};
    await (_db.update(_db.captures)..where((c) => c.id.equals(captureId)))
        .write(CapturesCompanion(metaJson: Value(jsonEncode(meta))));
  }

  @override
  Future<void> rememberOperation(String captureId, String operation) async {
    final row = await (_db.select(
      _db.captures,
    )..where((c) => c.id.equals(captureId))).getSingleOrNull();
    if (row == null) return;
    final meta = Map<String, dynamic>.from(_meta(row))
      ..['operation'] = operation;
    final draft = meta['draft'];
    if (draft is Map<String, dynamic>) {
      final details = Map<String, dynamic>.from(
        draft['details'] as Map? ?? const {},
      )..['operation'] = operation;
      meta['draft'] = {...draft, 'details': details};
    }
    await (_db.update(_db.captures)..where((c) => c.id.equals(captureId)))
        .write(CapturesCompanion(metaJson: Value(jsonEncode(meta))));
  }

  @override
  Future<String> create({
    required String imagePath,
    required String hash,
  }) async {
    final id = const Uuid().v4();
    await _db
        .into(_db.captures)
        .insert(
          CapturesCompanion.insert(
            id: id,
            createdAt: DateTime.now().millisecondsSinceEpoch,
            imagePath: imagePath,
            hash: Value(hash),
            status: _status[CaptureRecordStatus.processing]!,
          ),
        );
    return id;
  }

  @override
  Future<void> saveReading(
    String id, {
    required String text,
    required MovementOrigin origin,
    int? confidence,
    String? operation,
    String? sourceApp,
    CaptureDraft? draft,
    bool unreviewed = false,
  }) => (_db.update(_db.captures)..where((c) => c.id.equals(id))).write(
    CapturesCompanion(
      ocrText: Value(text),
      ocrConfidence: Value(confidence?.toString()),
      sourceApp: Value(sourceApp),
      metaJson: Value(
        jsonEncode({
          'origin': origin.key,
          'operation': operation,
          'unreviewed': unreviewed,
          if (draft != null) 'draft': _draftToJson(draft),
        }),
      ),
    ),
  );

  @override
  Future<void> setStatus(String id, CaptureRecordStatus status) =>
      (_db.update(_db.captures)..where((c) => c.id.equals(id))).write(
        CapturesCompanion(status: Value(_status[status]!)),
      );

  @override
  Future<String?> sourceApp(String id) async => (await (_db.select(
    _db.captures,
  )..where((c) => c.id.equals(id))).getSingleOrNull())?.sourceApp;

  /// Payments missing a datum, and those saved with a provisional category
  /// the user has not touched yet, here or in Movimientos.
  @override
  Stream<List<InboxItem>> watchInbox() {
    final review = _status[CaptureRecordStatus.review]!;
    final processed = _status[CaptureRecordStatus.processed]!;
    final query =
        _db.select(_db.captures).join([
            leftOuterJoin(
              _db.expenses,
              _db.expenses.captureId.equalsExp(_db.captures.id),
            ),
            leftOuterJoin(
              _db.categories,
              _db.categories.id.equalsExp(_db.expenses.categoryId),
            ),
          ])
          ..where(
            _db.captures.status.equals(review) |
                (_db.captures.status.equals(processed) &
                    _db.captures.metaJson.like('%"unreviewed":true%') &
                    _db.expenses.id.isNotNull()),
          )
          ..orderBy([OrderingTerm.desc(_db.captures.createdAt)]);
    return query.watch().map((rows) {
      final items = <String, InboxItem>{};
      for (final joined in rows) {
        final row = joined.readTable(_db.captures);
        final draft = _draftOf(row);
        if (draft == null) continue;
        if (row.status == processed) {
          final category = joined.readTableOrNull(_db.categories)?.name;
          if (category != draft.category) continue;
        }
        items[row.id] = InboxItem(
          captureId: row.id,
          draft: draft,
          origin: MovementOrigin.fromKey(_meta(row)['origin'] as String?),
          receivedAt: DateTime.fromMillisecondsSinceEpoch(row.createdAt),
        );
      }
      return items.values.toList();
    });
  }

  Future<String?> _movementOf(String captureId) async => (await (_db.select(
    _db.expenses,
  )..where((e) => e.captureId.equals(captureId))).get()).firstOrNull?.id;

  CaptureRecord _recordOf(Capture row, String? movementId) => CaptureRecord(
    id: row.id,
    draft: _draftOf(row),
    movementId: movementId,
    fromText: (row.hash ?? '').startsWith('text:'),
    unreviewed: _meta(row)['unreviewed'] == true,
  );

  static bool _withinWindow(DateTime a, DateTime b, Duration window) =>
      a.difference(b).abs() <= window;

  /// Empty names do not block a merge; two different names do.
  static bool _sameCounterpart(String? a, String? b) {
    final left = _normName(a);
    final right = _normName(b);
    if (left == null || right == null) return true;
    return left == right || left.contains(right) || right.contains(left);
  }

  static String? _normName(String? name) {
    final n = name
        ?.toLowerCase()
        .replaceAll(RegExp(r'[^a-záéíóúüñ0-9]+'), ' ')
        .trim();
    return n == null || n.isEmpty ? null : n;
  }

  static Map<String, dynamic> _meta(Capture row) {
    try {
      final m = jsonDecode(row.metaJson ?? '{}');
      return m is Map<String, dynamic> ? m : const {};
    } on FormatException {
      return const {};
    }
  }

  static CaptureDraft? _draftOf(Capture row) {
    final d = _meta(row)['draft'];
    return d is Map<String, dynamic> ? _draftFromJson(d) : null;
  }

  static Map<String, Object?> _draftToJson(CaptureDraft d) => {
    'note': d.note,
    'type': d.type.name,
    'account': d.account,
    'at': d.at.millisecondsSinceEpoch,
    'amountCents': d.amountCents,
    'category': d.category,
    'ocrPercent': d.ocrPercent,
    'rule': d.ruleLabel,
    'why': d.why,
    if (!d.details.isEmpty)
      'details': {
        'counterpart': d.details.counterpart,
        'phone': d.details.counterpartPhone,
        'message': d.details.message,
        'operation': d.details.operation,
      },
  };

  static CaptureDraft _draftFromJson(Map<String, dynamic> j) => CaptureDraft(
    note: j['note'] as String,
    type: MovementType.values.byName(j['type'] as String),
    account: j['account'] as String,
    at: DateTime.fromMillisecondsSinceEpoch(j['at'] as int),
    amountCents: j['amountCents'] as int?,
    category: j['category'] as String?,
    ocrPercent: j['ocrPercent'] as int?,
    ruleLabel: j['rule'] as String?,
    why: j['why'] as String?,
    details: switch (j['details']) {
      final Map<String, dynamic> d => PaymentDetails(
        counterpart: d['counterpart'] as String?,
        counterpartPhone: d['phone'] as String?,
        message: d['message'] as String?,
        operation: d['operation'] as String?,
      ),
      _ => const PaymentDetails(),
    },
  );
}
