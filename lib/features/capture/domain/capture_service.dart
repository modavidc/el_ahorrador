import 'package:el_ahorrador/features/capture/domain/capture_models.dart';
import 'package:el_ahorrador/features/capture/domain/capture_ports.dart';
import 'package:el_ahorrador/features/capture/domain/capture_rule.dart';
import 'package:el_ahorrador/features/capture/domain/receipt_reader.dart';
import 'package:el_ahorrador/features/capture/domain/ticket_reader.dart';
import 'package:el_ahorrador/features/ledger/domain/entities.dart';
import 'package:el_ahorrador/features/ledger/domain/entry_interpreter.dart';
import 'package:el_ahorrador/features/ledger/domain/ledger_repository.dart';

/// Turns a shared image into a movement: OCR, receipt reading, capture
/// rules, duplicate check, and Por revisar when a datum is missing.
class CaptureService {
  CaptureService({
    required OcrEngine ocr,
    required CaptureImageStore images,
    required CaptureRecords records,
    required CaptureRuleRepository rules,
    required LedgerRepository ledger,
    DateTime Function()? now,
  }) : _ocr = ocr,
       _images = images,
       _records = records,
       _rules = rules,
       _ledger = ledger,
       _now = now ?? DateTime.now;

  final OcrEngine _ocr;
  final CaptureImageStore _images;
  final CaptureRecords _records;
  final CaptureRuleRepository _rules;
  final LedgerRepository _ledger;
  final DateTime Function() _now;

  Future<CaptureOutcome> process(
    String path, {
    MovementOrigin origin = MovementOrigin.shared,
  }) async {
    final fileName = path.split(RegExp(r'[/\\]')).last;
    String? captureId;
    try {
      final hash = await _images.hash(path);
      final sameImage = await _records.findActive(hash: hash);
      if (sameImage != null) {
        return CaptureOutcome(
          status: CaptureStatus.duplicate,
          fileName: fileName,
          originalMovementId: sameImage.movementId,
          draft: sameImage.draft,
        );
      }

      final ocrFuture = _ocr.run(path);
      final stored = await _images.persist(path);
      captureId = await _records.create(imagePath: stored, hash: hash);
      return await _read(
        captureId,
        await ocrFuture,
        fileName,
        origin,
        fromText: false,
      );
    } on Object {
      if (captureId != null) {
        await _records.setStatus(captureId, CaptureRecordStatus.failed);
      }
      return CaptureOutcome(status: CaptureStatus.failed, fileName: fileName);
    }
  }

  /// A payment notification (Yape, Plin, bank) read by the background
  /// service: the same flow as an image, without OCR.
  Future<CaptureOutcome> processText(
    String text, {
    required String sourceLabel,
    MovementOrigin origin = MovementOrigin.screenshot,
  }) async {
    String? captureId;
    try {
      final hash = 'text:${_fingerprint(text)}';
      final same = await _records.findActive(hash: hash);
      if (same != null) {
        return CaptureOutcome(
          status: CaptureStatus.duplicate,
          fileName: sourceLabel,
          originalMovementId: same.movementId,
          draft: same.draft,
        );
      }
      captureId = await _records.create(imagePath: '', hash: hash);
      return await _read(
        captureId,
        OcrResult(text, confidence: 100),
        sourceLabel,
        origin,
        fromText: true,
      );
    } on Object {
      if (captureId != null) {
        await _records.setStatus(captureId, CaptureRecordStatus.failed);
      }
      return CaptureOutcome(
        status: CaptureStatus.failed,
        fileName: sourceLabel,
      );
    }
  }

  /// Escanear boleta: reads the photo of a ticket without registering it,
  /// so the user can check category and account before "Guardar".
  ///
  /// Throws [ScanException] when the ticket was already registered or has
  /// no readable total.
  Future<ReceiptScan> scan(String path) async {
    final hash = await _images.hash(path);
    final same = await _records.findActive(hash: hash);
    if (same != null) {
      throw ScanException(
        'Esta boleta ya está registrada',
        originalMovementId: same.movementId,
      );
    }
    final ocrFuture = _ocr.run(path);
    final stored = await _images.persist(path);
    final captureId = await _records.create(imagePath: stored, hash: hash);
    try {
      final ocr = await ocrFuture;
      final reading = TicketReader.read(ocr.text, now: _now());
      if (!reading.isReceipt) {
        await _records.setStatus(captureId, CaptureRecordStatus.failed);
        throw const ScanException(
          'No encontramos el total. Acerca la boleta y vuelve a intentar.',
        );
      }
      final draft = await _draft(reading, ocr.confidence);
      await _records.saveReading(
        captureId,
        text: ocr.text,
        origin: MovementOrigin.receipt,
        confidence: ocr.confidence,
        sourceApp: reading.source.label,
        draft: draft,
      );
      return ReceiptScan(captureId: captureId, draft: draft);
    } on ScanException {
      rethrow;
    } on Object {
      await _records.setStatus(captureId, CaptureRecordStatus.failed);
      throw const ScanException('No se pudo leer la foto. Intenta otra vez.');
    }
  }

  /// "Guardar" of Escanear boleta, with what the user changed.
  Future<String> saveScan(
    ReceiptScan scan, {
    required String category,
    required String account,
    int? amountCents,
    String? note,
  }) {
    final d = scan.draft;
    final amount = amountCents ?? d.amountCents;
    if (amount == null || amount <= 0) throw ArgumentError('Falta el monto');
    return _register(
      scan.captureId,
      CaptureDraft(
        note: note == null || note.trim().isEmpty ? d.note : note.trim(),
        type: d.type,
        account: account,
        at: d.at,
        amountCents: amount,
        category: category,
        ocrPercent: d.ocrPercent,
        details: d.details,
      ),
      ReceiptSource.other,
    );
  }

  /// The scan screen was closed without saving.
  Future<void> cancelScan(ReceiptScan scan) =>
      _records.setStatus(scan.captureId, CaptureRecordStatus.discarded);

  /// FNV-1a of the text: the same notification twice is one payment.
  static String _fingerprint(String text) {
    var hash = 0x811c9dc5;
    for (final unit in text.codeUnits) {
      hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
    }
    return hash.toRadixString(16);
  }

  /// Everything after the text is known: receipt, duplicates, rules and
  /// the outcome.
  Future<CaptureOutcome> _read(
    String captureId,
    OcrResult ocr,
    String fileName,
    MovementOrigin origin, {
    required bool fromText,
  }) async {
    final reading = ReceiptReader.read(ocr.text, now: _now());

    if (!reading.isReceipt) {
      await _records.saveReading(
        captureId,
        text: ocr.text,
        origin: origin,
        confidence: ocr.confidence,
      );
      await _records.setStatus(captureId, CaptureRecordStatus.failed);
      return CaptureOutcome(
        status: CaptureStatus.notReceipt,
        fileName: fileName,
        captureId: captureId,
      );
    }

    if (reading.operation != null) {
      final sameOperation = await _records.findActive(
        operation: reading.operation,
        except: captureId,
      );
      if (sameOperation != null) {
        await _records.setStatus(captureId, CaptureRecordStatus.failed);
        return CaptureOutcome(
          status: CaptureStatus.duplicate,
          fileName: fileName,
          captureId: captureId,
          originalMovementId: sameOperation.movementId,
          draft: sameOperation.draft,
        );
      }
    }

    final draft = await _draft(reading, ocr.confidence);
    final type = draft.type;
    if (draft.amountCents != null) {
      final similar = await _records.findSimilarPayment(
        amountCents: draft.amountCents!,
        type: type,
        at: draft.at,
        fromText: fromText,
        counterpart: draft.details.counterpart,
        operation: reading.operation,
        except: captureId,
      );
      if (similar != null) {
        await _mergeInto(similar, draft, reading);
        await _records.markMerged(similar.id, captureId);
        await _records.setStatus(captureId, CaptureRecordStatus.failed);
        return CaptureOutcome(
          status: CaptureStatus.duplicate,
          fileName: fileName,
          captureId: captureId,
          originalMovementId: similar.movementId,
          draft: similar.draft ?? draft,
        );
      }
    }

    final missingAmount = draft.amountCents == null;
    final unreviewed = !missingAmount && draft.category == null;
    final toSave = unreviewed
        ? CaptureDraft(
            note: draft.note,
            type: draft.type,
            account: draft.account,
            at: draft.at,
            amountCents: draft.amountCents,
            category: 'Otros',
            ocrPercent: draft.ocrPercent,
            ruleLabel: draft.ruleLabel,
            why: 'Confirma la categoría',
            details: draft.details,
          )
        : draft;

    await _records.saveReading(
      captureId,
      text: ocr.text,
      origin: origin,
      confidence: ocr.confidence,
      operation: reading.operation,
      sourceApp: reading.source.label,
      draft: toSave,
      unreviewed: unreviewed,
    );

    if (missingAmount) {
      await _records.setStatus(captureId, CaptureRecordStatus.review);
      return CaptureOutcome(
        status: CaptureStatus.review,
        fileName: fileName,
        captureId: captureId,
        draft: toSave,
      );
    }
    final movementId = await _register(captureId, toSave, reading.source);
    return CaptureOutcome(
      status: CaptureStatus.registered,
      fileName: fileName,
      captureId: captureId,
      movementId: movementId,
      draft: toSave,
    );
  }

  /// Folds a second source into the payment already saved: category,
  /// counterpart and operation number when the first source lacked them.
  /// What the user already changed by hand stays.
  Future<void> _mergeInto(
    CaptureRecord original,
    CaptureDraft incoming,
    ReceiptReading reading,
  ) async {
    final movementId = original.movementId;
    if (movementId == null) return;
    final current = original.draft;
    final movement = await _ledger.findById(movementId);
    if (movement == null) return;
    final betterCategory =
        incoming.category != null &&
        original.unreviewed &&
        movement.category == current?.category;
    final betterNote =
        incoming.details.counterpart != null &&
        current?.details.counterpart == null &&
        movement.note == current?.note;
    await _ledger.attachReceipt(
      movementId,
      category: betterCategory ? incoming.category : null,
      note: betterNote ? incoming.note : null,
      details: incoming.details.isEmpty ? null : incoming.details,
    );
    if (reading.operation != null) {
      await _records.rememberOperation(original.id, reading.operation!);
    }
    if (betterCategory) await _records.markReviewed(original.id);
  }

  /// Payments waiting in Por revisar, newest first.
  Stream<List<InboxItem>> watchInbox() => _records.watchInbox();

  /// Registers an inbox payment once its missing datum is filled.
  Future<String> approve(
    InboxItem item, {
    String? category,
    int? amountCents,
  }) async {
    final d = item.draft;
    final draft = CaptureDraft(
      note: d.note,
      type: d.type,
      account: d.account,
      at: d.at,
      amountCents: amountCents ?? d.amountCents,
      category: category ?? d.category,
      ocrPercent: d.ocrPercent,
      ruleLabel: d.ruleLabel,
      details: d.details,
    );
    if ((draft.amountCents ?? 0) <= 0) {
      throw ArgumentError('Falta un dato');
    }
    final chosen = draft.category ?? 'Otros';
    final confirmed = CaptureDraft(
      note: draft.note,
      type: draft.type,
      account: draft.account,
      at: draft.at,
      amountCents: draft.amountCents,
      category: chosen,
      ocrPercent: draft.ocrPercent,
      ruleLabel: draft.ruleLabel,
      details: draft.details,
    );
    final existing = await _records.movementOf(item.captureId);
    if (existing != null) {
      final movement = await _ledger.findById(existing);
      if (movement != null) await _ledger.setCategory(movement, chosen);
      await _records.markReviewed(item.captureId);
      return existing;
    }
    return _register(
      item.captureId,
      confirmed,
      await _sourceOf(item.captureId),
    );
  }

  Future<ReceiptSource> _sourceOf(String captureId) async {
    final label = await _records.sourceApp(captureId);
    return ReceiptSource.values.firstWhere(
      (s) => s.label == label,
      orElse: () => ReceiptSource.other,
    );
  }

  /// Drops a payment of Por revisar, with its movement if it already counted.
  Future<void> discard(InboxItem item) async {
    final movementId = await _records.movementOf(item.captureId);
    if (movementId != null) await _ledger.deleteById(movementId);
    await _records.setStatus(item.captureId, CaptureRecordStatus.discarded);
  }

  /// Puts a discarded payment back as it was ("Deshacer"): registered again
  /// when it already counted, otherwise only waiting in Por revisar.
  Future<void> restore(InboxItem item) async {
    final draft = item.draft;
    if ((draft.amountCents ?? 0) <= 0 || draft.category == null) {
      return _records.setStatus(item.captureId, CaptureRecordStatus.review);
    }
    await _register(item.captureId, draft, await _sourceOf(item.captureId));
  }

  // ---- internals

  Future<CaptureDraft> _draft(ReceiptReading r, int? percent) async {
    final rules = await _rules.load();
    final matched = [
      for (final rule in rules)
        if (rule.matches(r)) rule,
    ];
    final sourceRule = matched.where((x) => !x.isMerchant).firstOrNull;
    final merchantRule = matched.where((x) => x.isMerchant).firstOrNull;

    final type =
        sourceRule?.type ??
        (r.direction == ReceiptDirection.received
            ? MovementType.income
            : MovementType.expense);
    final wantedAccount =
        merchantRule?.account ?? sourceRule?.account ?? r.source.label;
    final ruleCategory = merchantRule?.category ?? sourceRule?.category;
    // The message is the user's own words: a letter ("C") decides, then a
    // rule's fixed category, then a known word ("pasaje bus"), then the
    // merchant.
    final expense = type == MovementType.expense;
    final letters = await _ledger.watchCategoryLetters().first;
    final lettered = expense ? letters.fromMessage(r.message)?.label : null;
    final said = expense && r.message != null
        ? keywordCategory(r.message!)?.label
        : null;
    final category =
        lettered ??
        (ruleCategory == null || ruleCategory == CaptureRule.automatic
            ? said ?? guessCategory(r)
            : ruleCategory);
    final label = [merchantRule, sourceRule].nonNulls.firstOrNull;

    return CaptureDraft(
      note: r.note,
      type: type,
      account: await _resolveAccount(wantedAccount, r.source),
      at: r.at,
      amountCents: r.amountCents,
      category: category,
      ocrPercent: percent,
      ruleLabel: label == null
          ? null
          : 'Regla ${label.matchLabel} → '
                '${type == MovementType.income ? 'Ingreso' : 'Gasto'} · '
                '${label.account}',
      why: r.amountCents == null
          ? 'No se leyó el monto'
          : category == null
          ? 'Confirma la categoría'
          : null,
      details: PaymentDetails(
        counterpart: r.counterpart,
        counterpartPhone: r.counterpartPhone,
        message: r.message,
        operation: r.operation,
      ),
    );
  }

  /// The user's account for a rule's account name: exact name, a name that
  /// contains it ("BCP" → "BCP Soles"), the source app, or the default.
  Future<String> _resolveAccount(String wanted, ReceiptSource source) async {
    final accounts = await _ledger.watchAccounts().first;
    String? find(String key) {
      final k = key.toLowerCase();
      final names = [for (final a in accounts) a.name];
      return names.where((n) => n.toLowerCase() == k).firstOrNull ??
          names.where((n) => n.toLowerCase().contains(k)).firstOrNull;
    }

    return find(wanted) ??
        find(source.label) ??
        accounts.where((a) => a.isDefault).firstOrNull?.name ??
        wanted;
  }

  Future<String> _register(
    String captureId,
    CaptureDraft draft,
    ReceiptSource source,
  ) async {
    final id = await _ledger.addEntry(
      type: draft.type,
      amountCents: draft.amountCents!,
      account: draft.account,
      category: draft.category,
      note: draft.note,
      at: draft.at,
      sourceApp: source.label,
      captureId: captureId,
      details: draft.details,
    );
    await _records.setStatus(captureId, CaptureRecordStatus.processed);
    return id;
  }
}
