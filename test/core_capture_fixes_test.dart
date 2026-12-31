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

  group('ReceiptReader: el saldo no tapa el monto', () {
    const cases = <String, (String, int?)>{
      'aviso en una línea con el saldo al final': (
        'BCP\nBCP\nConsumo de S/ 45.90 en Metro. Saldo disponible: S/ 1,500.00',
        4590,
      ),
      'aviso en una línea con el saldo al inicio': (
        'BCP\nSaldo disponible: S/ 1,500.00. Consumo de S/ 45.90 en Metro',
        4590,
      ),
      'saldo debajo, con el valor en otra línea': (
        'BCP\nConsumo con tu tarjeta\nS/ 45.90\nSaldo disponible\nS/ 1,500.00',
        4590,
      ),
      'saldo con su valor en la línea de arriba': (
        'BCP\nSaldo disponible S/ 1,500.00\nS/ 45.90\nMetro',
        4590,
      ),
      'monto y saldo etiquetado en la línea de abajo': (
        'BCP\nS/ 45.90\nSaldo disponible S/ 1,500.00',
        4590,
      ),
      'T.C. es tarjeta de crédito': (
        'BBVA\nConsumo con tu T.C. por S/ 45.90 en Metro',
        4590,
      ),
      'tipo de cambio antes del consumo': (
        'BBVA\nT.C. S/ 3.75\nConsumo S/ 45.90\nMetro',
        4590,
      ),
      'puntos ganados': (
        'Interbank\nPagaste S/ 45.90 en Metro y ganaste 45 puntos',
        4590,
      ),
      'miles con espacio': ('BCP\nConsumo\nS/ 1 234.50\nSaga', 123450),
      'miles con espacio sin céntimos': (
        'BCP\nConsumo\nS/ 1 234\nSaga',
        123400,
      ),
      'celular en la misma línea': ('Yape\nYapeaste S/ 25 938 804 597', 2500),
      'miles sin separador': ('BCP\nConsumo\nS/ 1500\nSaga', 150000),
      'solo hay saldo': ('BCP\nSaldo disponible\nS/ 1,500.00', null),
      'no se sabe cuál es el saldo': (
        'BCP\nS/ 45.90\nSaldo disponible\nS/ 1,500.00',
        null,
      ),
    };
    for (final MapEntry(key: name, value: (text, cents)) in cases.entries) {
      test(name, () {
        expect(ReceiptReader.read(text, now: now).amountCents, cents);
      });
    }

    test('un envío que dice "Monto recibido" sigue siendo un envío', () {
      ReceiptDirection of(String text) =>
          ReceiptReader.read(text, now: now).direction;
      expect(
        of('BCP\nEnviaste S/ 50.00\nMonto recibido S/ 50.00'),
        ReceiptDirection.sent,
      );
      expect(
        of('BCP\nTransferencia exitosa\nMonto recibido S/ 50.00'),
        isNot(ReceiptDirection.received),
      );
      expect(
        of('BBVA\nOperación exitosa\nTransferencia recibida\nS/ 50.00'),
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
          'rosaBus': yapeScreenshotRosa.replaceFirst(
            'Nro. de',
            'pasaje bus\nCÓDIGO DE SEGURIDAD\n1 2 3\nNro. de',
          ),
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

    Future<CaptureOutcome> notice(String text) =>
        service.processText(text, sourceLabel: 'Aviso de Yape');

    test(
      'Deshacer un descarte devuelve el gasto y lo deja por revisar',
      () async {
        await service.process('person');
        final item = (await service.watchInbox().first).single;
        await service.discard(item);
        expect(await movements(), isEmpty);
        expect(await service.watchInbox().first, isEmpty);

        await service.restore(item);
        expect((await movements()).single.amountCents, 3500);
        expect(await service.watchInbox().first, hasLength(1));
      },
    );

    test('Deshacer un descarte sin monto lo devuelve a Por revisar', () async {
      await service.process('blurry');
      final item = (await service.watchInbox().first).single;
      await service.discard(item);
      await service.restore(item);
      expect(await service.watchInbox().first, hasLength(1));
      expect(await movements(), isEmpty);
    });

    test('un segundo pago igual no se une a uno ya completo', () async {
      await service.process('sent');
      expect((await notice(yapeBodegaNotice)).status, CaptureStatus.duplicate);
      final second = await notice(
        'Yape\nYape\n¡Yapeaste! S/ 23.50 a Bodega Don Lucho',
      );
      expect(second.status, CaptureStatus.registered);
      expect(await movements(), hasLength(2));
    });

    test(
      'el mismo aviso repetido tras unirse sigue siendo duplicado',
      () async {
        await service.process('sent');
        await notice(yapeBodegaNotice);
        expect(
          (await notice(yapeBodegaNotice)).status,
          CaptureStatus.duplicate,
        );
        expect(await movements(), hasLength(1));
      },
    );

    test('la captura completa la categoría provisional del aviso', () async {
      await notice(yapeNotificationSent);
      expect((await movements()).single.category, 'Otros');
      expect(
        (await service.process('rosaBus')).status,
        CaptureStatus.duplicate,
      );
      expect((await movements()).single.category, 'Transporte');
      expect(await service.watchInbox().first, isEmpty);
    });

    test('la captura no pisa la categoría elegida a mano', () async {
      await notice(yapeNotificationSent);
      await DriftLedgerRepository(
        db,
      ).setCategory((await movements()).single, 'Mercado');
      await service.process('rosaBus');
      expect((await movements()).single.category, 'Mercado');
    });

    test('la captura no pisa un Otros ya confirmado', () async {
      await notice(yapeNotificationSent);
      final item = (await service.watchInbox().first).single;
      await service.approve(item, category: 'Otros');
      await service.process('rosaBus');
      expect((await movements()).single.category, 'Otros');
    });

    test(
      'cambiar la categoría en Movimientos lo saca de Por revisar',
      () async {
        await service.process('person');
        final counts = expectLater(
          service.watchInbox().map((items) => items.length),
          emitsInOrder([1, 0]),
        );
        await pumpEventQueue();
        await DriftLedgerRepository(
          db,
        ).setCategory((await movements()).single, 'Comida');
        await counts;
      },
    );
  });
}
