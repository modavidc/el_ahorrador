import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:el_ahorrador/core/database/app_database.dart';
import 'package:el_ahorrador/core/format/fmt.dart';
import 'package:el_ahorrador/features/accounts/data/account_repository.dart';
import 'package:el_ahorrador/features/capture/data/drift_capture_records.dart';
import 'package:el_ahorrador/features/capture/data/drift_capture_rule_repository.dart';
import 'package:el_ahorrador/features/capture/domain/capture_models.dart';
import 'package:el_ahorrador/features/capture/domain/capture_service.dart';
import 'package:el_ahorrador/features/capture/domain/receipt_reader.dart';
import 'package:el_ahorrador/features/ledger/data/drift_ledger_repository.dart';
import 'package:el_ahorrador/features/ledger/domain/entities.dart';
import 'package:el_ahorrador/features/ledger/domain/month_summary.dart';

import 'support/capture_fakes.dart';

/// Realistic OCR / notification texts used only in this suite.
const yapeComma = '''
¡Yapeaste!
S/ 23,50
Bodega Don Lucho
27 set. 2026 | 09:38 p. m.
Nro. de operación
04718822
''';

const bcpSaldoThenConsumo = '''
BCP
Saldo disponible
S/ 1,500.00
Consumo con tu tarjeta
S/ 45.90
Metro
27/09/2026 18:20
''';

const yapeNotificationSent = '''
Yape
Yape
Yapeaste S/ 25.00 a Rosa Quispe
''';

const yapeScreenshotRosa = '''
¡Yapeaste!
S/ 25.00
Rosa Quispe*
27 set. 2026 | 09:35 p. m.
Nro. de operación
05550077
''';

const bbvaEnviaste = '''
BBVA
Operación exitosa
S/ 80.00
Enviaste a JUAN PEREZ
27/09/2026 19:10
Número de operación
99887766
''';

const bbvaRecibida = '''
BBVA
Transferencia recibida
S/ 200.00
De MARIA LOPEZ
27/09/2026 11:05
''';

const yapeBodegaNotice = '''
Yape
Yape
Yapeaste S/ 23.50 a Bodega Don Lucho
''';

void main() {
  final now = DateTime(2026, 9, 27, 21, 40);

  group('Fmt.parseCents peruano', () {
    test('lee coma decimal, miles con punto y formatos mixtos', () {
      expect(Fmt.parseCents('2400,50'), 240050);
      expect(Fmt.parseCents('2.400'), 240000);
      expect(Fmt.parseCents('1,234.56'), 123456);
      expect(Fmt.parseCents('1.234,56'), 123456);
      expect(Fmt.parseCents('1,234.5'), 123450);
      expect(Fmt.parseCents('23,50'), 2350);
      expect(Fmt.parseCents('3.000'), 300000);
    });
  });

  group('ReceiptReader casos peruanos', () {
    test('S/ 23,50 y S/ 23.50 son 2350 céntimos', () {
      expect(ReceiptReader.read(yapeComma, now: now).amountCents, 2350);
      expect(
        ReceiptReader.read(
          yapeComma.replaceFirst('23,50', '23.50'),
          now: now,
        ).amountCents,
        2350,
      );
      expect(
        ReceiptReader.read(
          'BCP\nConsumo con tu tarjeta\nS/ 1,234.50\nSaga Falabella\n15/09/2026 18:20',
          now: now,
        ).amountCents,
        123450,
      );
    });

    test('salta el saldo y toma el consumo', () {
      final r = ReceiptReader.read(bcpSaldoThenConsumo, now: now);
      expect(r.source, ReceiptSource.bcp);
      expect(r.amountCents, 4590);
      expect(r.counterpart, 'Metro');
      expect(
        ReceiptReader.read(
          'BCP\nConsumo con tu tarjeta\nS/ 45.90\nMetro\nSaldo disponible S/ 1,500.00\n27/09/2026 18:20',
          now: now,
        ).amountCents,
        4590,
      );
      expect(
        ReceiptReader.read(
          'BCP\nS/ 1,500.00\nSaldo disponible\nConsumo con tu tarjeta\nS/ 45.90\nMetro',
          now: now,
        ).amountCents,
        4590,
      );
    });

    test('lee el destinatario en la misma línea del aviso Yape', () {
      final r = ReceiptReader.read(yapeNotificationSent, now: now);
      expect(r.direction, ReceiptDirection.sent);
      expect(r.amountCents, 2500);
      expect(r.counterpart, 'Rosa Quispe');
      expect(r.note, 'Yapeaste a Rosa Quispe');
    });

    test('BBVA Enviaste a lee el nombre', () {
      final r = ReceiptReader.read(bbvaEnviaste, now: now);
      expect(r.source, ReceiptSource.bbva);
      expect(r.direction, ReceiptDirection.sent);
      expect(r.amountCents, 8000);
      expect(r.counterpart, 'Juan Perez');
      expect(
        ReceiptReader.read(
          'BBVA\nOperación exitosa\nS/ 80.00\nEnviaste a:\nJUAN PEREZ\n27/09/2026 19:10',
          now: now,
        ).counterpart,
        'Juan Perez',
      );
      expect(
        ReceiptReader.read(
          'BCP\n¡Operación exitosa!\nS/ 1.00\nEnviado a LUCIA FERNANDA PAZ ROJAS\nPLIN',
          now: now,
        ).counterpart,
        'Lucia Fernanda Paz Rojas',
      );
    });

    test('un Yape de varias líneas sigue leyendo al destinatario', () {
      final r = ReceiptReader.read(yapeSent, now: now);
      expect(r.counterpart, 'Bodega Don Lucho');
    });

    test('transferencia recibida es ingreso', () {
      final r = ReceiptReader.read(bbvaRecibida, now: now);
      expect(r.direction, ReceiptDirection.received);
      expect(r.amountCents, 20000);
    });

    test('te yapeó, recibiste, abono y te envió son ingreso', () {
      expect(
        ReceiptReader.read(
          'Yape\nJuan Pérez te yapeó S/ 50.00',
          now: now,
        ).direction,
        ReceiptDirection.received,
      );
      expect(
        ReceiptReader.read(
          'BCP\nRecibiste S/ 10.00 de Ana',
          now: now,
        ).direction,
        ReceiptDirection.received,
      );
      expect(
        ReceiptReader.read('Interbank\nAbono S/ 80.00', now: now).direction,
        ReceiptDirection.received,
      );
      expect(
        ReceiptReader.read('Plin\nLuis te envió S/ 15.00', now: now).direction,
        ReceiptDirection.received,
      );
    });
  });

  group('CaptureService núcleo', () {
    late AppDatabase db;
    late CaptureService service;

    setUp(() async {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      await AccountRepository(
        db,
      ).create(name: 'Yape', groupId: AppDatabase.defaultAccountGroupId);
      service = CaptureService(
        ocr: FakeOcr({
          ...receipts,
          'comma': yapeComma,
          'saldo': bcpSaldoThenConsumo,
          'rosaShot': yapeScreenshotRosa,
          'sameAmount': '''
¡Yapeaste!
S/ 23.50
Otra Bodega
27 set. 2026 | 09:39 p. m.
Nro. de operación
04719999
''',
        }),
        images: FakeStorage(),
        records: DriftCaptureRecords(db),
        rules: DriftCaptureRuleRepository(db),
        ledger: DriftLedgerRepository(db),
        now: () => now,
      );
    });
    tearDown(() => db.close());

    Future<List<Movement>> movements() =>
        DriftLedgerRepository(db).watchMovements().first;

    test('un Yape a persona se guarda y baja el presupuesto de hoy', () async {
      final out = await service.process('person');
      expect(out.status, CaptureStatus.registered);
      final list = await movements();
      expect(list, hasLength(1));
      expect(list.single.amountCents, 3500);
      expect(list.single.category, 'Otros');
      expect(await service.watchInbox().first, hasLength(1));

      final summary = MonthSummary(
        movements: list,
        budgetCents: 240000,
        today: now,
      );
      expect(summary.spentCents, 3500);
      expect(summary.leftCents, 236500);
    });

    test('aviso y captura del mismo Yape quedan en un solo gasto', () async {
      final notice = await service.processText(
        yapeBodegaNotice,
        sourceLabel: 'Aviso de Yape',
      );
      expect(notice.status, CaptureStatus.registered);
      final shot = await service.process('sent');
      expect(shot.status, CaptureStatus.duplicate);
      expect(await movements(), hasLength(1));
      expect((await movements()).single.amountCents, 2350);
    });

    test('captura y luego aviso del mismo Yape también se unen', () async {
      final shot = await service.process('sent');
      expect(shot.status, CaptureStatus.registered);
      final notice = await service.processText(
        yapeBodegaNotice,
        sourceLabel: 'Aviso de Yape',
      );
      expect(notice.status, CaptureStatus.duplicate);
      expect(await movements(), hasLength(1));
    });

    test(
      'dos operaciones distintas no se fusionan aunque el monto coincida',
      () async {
        await service.process('sent');
        final other = await service.process('sameAmount');
        expect(other.status, CaptureStatus.registered);
        expect(await movements(), hasLength(2));
      },
    );

    test('dos pagos distintos del mismo monto no se fusionan', () async {
      await service.processText(
        'Yape\nYape\nYapeaste S/ 25.00 a Rosa Quispe',
        sourceLabel: 'Aviso de Yape',
      );
      await service.processText(
        'Yape\nYape\nYapeaste S/ 25.00 a Luis Paz',
        sourceLabel: 'Aviso de Yape',
      );
      expect(await movements(), hasLength(2));
    });

    test('una transferencia recibida es ingreso y no baja el gasto', () async {
      final out = await service.processText(
        'BBVA\nTransferencia recibida\nS/ 200.00\nDe MARIA LOPEZ',
        sourceLabel: 'Aviso de BBVA',
      );
      expect(out.status, CaptureStatus.registered);
      final m = (await movements()).single;
      expect(m.type, MovementType.income);
      expect(m.amountCents, 20000);
      final summary = MonthSummary(
        movements: await movements(),
        budgetCents: 240000,
        today: now,
      );
      expect(summary.spentCents, 0);
    });

    test('el saldo del BCP no se registra como gasto', () async {
      final out = await service.process('saldo');
      expect(out.draft!.amountCents, 4590);
      expect((await movements()).single.amountCents, 4590);
    });
  });
}
