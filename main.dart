import 'dart:convert';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';
import 'package:sqflite/sqflite.dart';

const schemaSql = r"""
CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT NOT NULL)
--;
CREATE TABLE users(id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE, salt TEXT NOT NULL, pin_hash TEXT NOT NULL, role TEXT NOT NULL CHECK(role IN('admin','cashier')), active INTEGER NOT NULL DEFAULT 1)
--;
CREATE TABLE accounts(code TEXT PRIMARY KEY, name TEXT NOT NULL, type TEXT NOT NULL CHECK(type IN('asset','liability','equity','income','expense')))
--;
CREATE TABLE parties(id INTEGER PRIMARY KEY, kind TEXT NOT NULL CHECK(kind IN('customer','supplier')), name TEXT NOT NULL, phone TEXT NOT NULL DEFAULT '')
--;
CREATE TABLE items(id INTEGER PRIMARY KEY, name TEXT NOT NULL, category TEXT NOT NULL DEFAULT '', barcode TEXT UNIQUE, unit TEXT NOT NULL DEFAULT 'قطعة',
 big_unit TEXT NOT NULL DEFAULT '', factor INTEGER NOT NULL DEFAULT 1 CHECK(factor>0), price INTEGER NOT NULL DEFAULT 0 CHECK(price>=0), wholesale INTEGER NOT NULL DEFAULT 0 CHECK(wholesale>=0),
 min_qty INTEGER NOT NULL DEFAULT 0, stock_qty INTEGER NOT NULL DEFAULT 0 CHECK(stock_qty>=0), stock_value INTEGER NOT NULL DEFAULT 0 CHECK(stock_value>=0))
--;
CREATE TABLE shifts(id INTEGER PRIMARY KEY, user_id INTEGER NOT NULL REFERENCES users(id), opened_at TEXT NOT NULL, opening INTEGER NOT NULL, closed_at TEXT, expected INTEGER, counted INTEGER)
--;
CREATE UNIQUE INDEX one_open_shift ON shifts((closed_at IS NULL)) WHERE closed_at IS NULL
--;
CREATE TABLE documents(id INTEGER PRIMARY KEY, type TEXT NOT NULL, number INTEGER NOT NULL, date TEXT NOT NULL, party_id INTEGER REFERENCES parties(id),
 subtotal INTEGER NOT NULL DEFAULT 0, discount INTEGER NOT NULL DEFAULT 0, tax INTEGER NOT NULL DEFAULT 0, total INTEGER NOT NULL, paid INTEGER NOT NULL DEFAULT 0,
 ref_id INTEGER UNIQUE REFERENCES documents(id), shift_id INTEGER REFERENCES shifts(id), user_id INTEGER NOT NULL REFERENCES users(id), note TEXT NOT NULL DEFAULT '', UNIQUE(type,number))
--;
CREATE TABLE doc_lines(id INTEGER PRIMARY KEY, doc_id INTEGER NOT NULL REFERENCES documents(id), item_id INTEGER NOT NULL REFERENCES items(id),
 qty INTEGER NOT NULL CHECK(qty>0), unit TEXT NOT NULL, factor INTEGER NOT NULL, price INTEGER NOT NULL, total INTEGER NOT NULL, cost INTEGER NOT NULL)
--;
CREATE TABLE stock_moves(id INTEGER PRIMARY KEY, doc_id INTEGER NOT NULL REFERENCES documents(id), item_id INTEGER NOT NULL REFERENCES items(id), qty INTEGER NOT NULL, value INTEGER NOT NULL, date TEXT NOT NULL)
--;
CREATE TABLE journal(id INTEGER PRIMARY KEY, doc_id INTEGER REFERENCES documents(id), shift_id INTEGER REFERENCES shifts(id), date TEXT NOT NULL, memo TEXT NOT NULL, posted INTEGER NOT NULL DEFAULT 0)
--;
CREATE TABLE journal_lines(id INTEGER PRIMARY KEY, journal_id INTEGER NOT NULL REFERENCES journal(id), account TEXT NOT NULL REFERENCES accounts(code), party_id INTEGER REFERENCES parties(id),
 debit INTEGER NOT NULL DEFAULT 0 CHECK(debit>=0), credit INTEGER NOT NULL DEFAULT 0 CHECK(credit>=0), CHECK((debit=0)<>(credit=0)))
--;
CREATE TABLE audit_log(id INTEGER PRIMARY KEY, date TEXT NOT NULL, user_id INTEGER, action TEXT NOT NULL)
--;
CREATE TRIGGER journal_insert BEFORE INSERT ON journal WHEN NEW.posted<>0 BEGIN SELECT RAISE(ABORT,'القيد يرحل بعد إدخال أسطره'); END
--;
CREATE TRIGGER journal_post BEFORE UPDATE ON journal BEGIN
 SELECT RAISE(ABORT,'لا يمكن تعديل قيد مرحل') WHERE OLD.posted=1;
 SELECT RAISE(ABORT,'القيد غير متوازن') WHERE NEW.posted=1 AND (SELECT COALESCE(SUM(debit),0)<>COALESCE(SUM(credit),0) OR COUNT(*)<2 FROM journal_lines WHERE journal_id=OLD.id);
END
--;
CREATE TRIGGER jl_insert BEFORE INSERT ON journal_lines WHEN (SELECT posted FROM journal WHERE id=NEW.journal_id)=1 BEGIN SELECT RAISE(ABORT,'القيد مرحل'); END
--;
CREATE TRIGGER jl_update BEFORE UPDATE ON journal_lines BEGIN SELECT RAISE(ABORT,'ممنوع التعديل'); END
--;
CREATE TRIGGER jl_delete BEFORE DELETE ON journal_lines BEGIN SELECT RAISE(ABORT,'ممنوع الحذف'); END
--;
CREATE TRIGGER journal_delete BEFORE DELETE ON journal BEGIN SELECT RAISE(ABORT,'ممنوع الحذف'); END
--;
CREATE TRIGGER doc_delete BEFORE DELETE ON documents BEGIN SELECT RAISE(ABORT,'ممنوع حذف المستندات'); END
--;
CREATE TRIGGER doc_update BEFORE UPDATE ON documents BEGIN SELECT RAISE(ABORT,'ممنوع تعديل المستندات'); END
--;
INSERT INTO accounts VALUES('1100','الصندوق','asset'),('1200','المصرف / المحفظة','asset'),('1300','الزبائن','asset'),('1400','المخزون','asset'),
('2100','الموردون','liability'),('2200','الضريبة المستحقة','liability'),('3000','رأس المال','equity'),('3100','الأرصدة الافتتاحية','equity'),
('4100','المبيعات','income'),('5100','كلفة البضاعة المباعة','expense'),('5200','المصاريف','expense'),('5300','فروقات وتالف المخزون','expense'),('5400','عجز وزيادة الصندوق','expense')""";

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final db = await openDatabase(
    p.join(await getDatabasesPath(), 'pos.db'),
    version: 1,
    onConfigure: (d) => d.execute('PRAGMA foreign_keys=ON'),
    onCreate: (d, _) => createSchema(d, schemaSql.replaceAll('\r\n', '\n')),
  );
  runApp(App(Ledger(db)));
}

class App extends StatefulWidget {
  const App(this.ledger, {super.key});
  final Ledger ledger;
  @override
  State<App> createState() => _AppState();
}

class _AppState extends State<App> with WidgetsBindingObserver {
  final nav = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // قفل التطبيق عند خروجه للخلفية
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused && widget.ledger.userId != 0) {
      widget.ledger.userId = 0;
      nav.currentState?.pushAndRemoveUntil(MaterialPageRoute(builder: (_) => Login(widget.ledger)), (_) => false);
    }
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
        navigatorKey: nav,
        title: 'ميزان',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(colorSchemeSeed: Colors.teal, useMaterial3: true),
        locale: const Locale('ar'),
        supportedLocales: const [Locale('ar')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        home: Login(widget.ledger),
      );
}

class Login extends StatefulWidget {
  const Login(this.ledger, {super.key});
  final Ledger ledger;
  @override
  State<Login> createState() => _LoginState();
}

class _LoginState extends State<Login> {
  final name = TextEditingController(), pin = TextEditingController();
  bool? first;
  int fails = 0;
  DateTime? blockedUntil;

  @override
  void initState() {
    super.initState();
    widget.ledger.hasUsers().then((v) => setState(() => first = !v));
  }

  Future<void> submit() => guard(context, () async {
        final l = widget.ledger;
        if (blockedUntil != null && DateTime.now().isBefore(blockedUntil!)) {
          throw AppError('محاولات كثيرة، انتظر قليلاً');
        }
        if (first == true) await l.addUser(name.text, normalizeDigits(pin.text), 'admin');
        if (!await l.login(name.text, normalizeDigits(pin.text))) {
          if (++fails >= 5) {
            fails = 0;
            blockedUntil = DateTime.now().add(const Duration(minutes: 1));
          }
          throw AppError('اسم أو رمز خاطئ');
        }
        if (mounted) Navigator.pushReplacement(context, MaterialPageRoute(builder: (_) => Home(l)));
      });

  @override
  Widget build(BuildContext context) => Scaffold(
        body: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(32),
            child: Column(children: [
              Text(first == true ? 'إنشاء حساب المدير' : 'تسجيل الدخول', style: Theme.of(context).textTheme.headlineSmall),
              TextField(controller: name, decoration: const InputDecoration(labelText: 'اسم المستخدم')),
              TextField(controller: pin, obscureText: true, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'الرمز السري'), onSubmitted: (_) => submit()),
              const SizedBox(height: 16),
              FilledButton(onPressed: first == null ? null : submit, child: const Text('دخول')),
            ]),
          ),
        ),
      );
}

class AppError implements Exception {
  AppError(this.message);
  final String message;
  @override
  String toString() => message;
}

Future<void> createSchema(Database db, String sql) async {
  for (final s in sql.split('\n--;\n')) {
    await db.execute(s);
  }
}

/// سطر فاتورة. الكمية بالألف (1000 = وحدة واحدة) والمبالغ دنانير صحيحة.
class Line {
  Line(this.itemId, this.name, this.qty, this.unit, this.factor, this.price);
  final int itemId;
  final String name;
  int qty;
  String unit;
  int factor;
  int price;
  int get total => (qty * price / 1000).round();
  int get baseQty => qty * factor;
}

class Ledger {
  Ledger(this.db);
  final Database db;
  int userId = 0;
  String role = 'cashier';
  bool get isAdmin => role == 'admin';

  String _now() => DateTime.now().toIso8601String();
  String _hash(String salt, String pin) {
    var h = utf8.encode('$salt:$pin');
    for (var i = 0; i < 20000; i++) {
      h = sha256.convert(h).bytes;
    }
    return base64.encode(h);
  }

  Future<bool> hasUsers() async => (await db.query('users', limit: 1)).isNotEmpty;

  Future<void> addUser(String name, String pin, String role) async {
    if (name.trim().isEmpty || pin.length < 4) {
      throw AppError('الاسم مطلوب والرمز 4 أرقام على الأقل');
    }
    final r = Random.secure();
    final salt = base64.encode(List.generate(16, (_) => r.nextInt(256)));
    await db.insert('users', {'name': name.trim(), 'salt': salt, 'pin_hash': _hash(salt, pin), 'role': role});
  }

  Future<bool> login(String name, String pin) async {
    final u = await db.query('users', where: 'name=? AND active=1', whereArgs: [name.trim()]);
    if (u.isEmpty || _hash(u.first['salt'] as String, pin) != u.first['pin_hash']) return false;
    userId = u.first['id'] as int;
    role = u.first['role'] as String;
    return true;
  }

  Future<String> setting(String key, [String def = '']) async {
    final r = await db.query('settings', where: 'key=?', whereArgs: [key]);
    return r.isEmpty ? def : r.first['value'] as String;
  }

  Future<void> setSetting(String key, String value) =>
      db.insert('settings', {'key': key, 'value': value}, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<Map<String, Object?>?> openShift([DatabaseExecutor? x]) async {
    final r = await (x ?? db).query('shifts', where: 'closed_at IS NULL');
    return r.isEmpty ? null : r.first;
  }

  Future<int> _shiftId(DatabaseExecutor t) async {
    final s = await openShift(t);
    if (s == null) throw AppError('افتح الوردية أولاً');
    return s['id'] as int;
  }

  Future<void> startShift(int opening) async {
    if (opening < 0) throw AppError('رصيد غير صحيح');
    if (await openShift() != null) throw AppError('توجد وردية مفتوحة');
    await db.insert('shifts', {'user_id': userId, 'opened_at': _now(), 'opening': opening});
  }

  Future<int> expectedCash([DatabaseExecutor? x]) async {
    final e = x ?? db;
    final s = await openShift(e);
    if (s == null) throw AppError('لا توجد وردية مفتوحة');
    final r = await e.rawQuery(
        "SELECT COALESCE(SUM(l.debit-l.credit),0) v FROM journal_lines l JOIN journal j ON j.id=l.journal_id WHERE l.account='1100' AND j.shift_id=?",
        [s['id']]);
    return (s['opening'] as int) + (r.first['v'] as int);
  }

  /// يغلق الوردية ويرحل العجز أو الزيادة. يعيد الفرق.
  Future<int> closeShift(int counted) => db.transaction((t) async {
        if (counted < 0) throw AppError('مبلغ غير صحيح');
        final id = await _shiftId(t);
        final expected = await expectedCash(t);
        final diff = counted - expected;
        await _post(t, null, id, 'فرق صندوق الوردية $id', [
          _dr('1100', max(diff, 0)), _cr('5400', max(diff, 0)),
          _dr('5400', max(-diff, 0)), _cr('1100', max(-diff, 0)),
        ]);
        await t.update('shifts', {'closed_at': _now(), 'expected': expected, 'counted': counted}, where: 'id=?', whereArgs: [id]);
        await _audit(t, 'إغلاق وردية $id بفرق $diff');
        return diff;
      });

  Map<String, Object?> _dr(String a, int v, [int? party]) => {'account': a, 'debit': v, 'credit': 0, 'party_id': party};
  Map<String, Object?> _cr(String a, int v, [int? party]) => {'account': a, 'debit': 0, 'credit': v, 'party_id': party};

  Future<void> _post(DatabaseExecutor t, int? doc, int? shift, String memo, List<Map<String, Object?>> lines) async {
    final used = lines.where((l) => l['debit'] != 0 || l['credit'] != 0).toList();
    if (used.isEmpty) return;
    final j = await t.insert('journal', {'doc_id': doc, 'shift_id': shift, 'date': _now(), 'memo': memo});
    for (final l in used) {
      await t.insert('journal_lines', {...l, 'journal_id': j});
    }
    await t.update('journal', {'posted': 1}, where: 'id=?', whereArgs: [j]);
  }

  Future<void> _audit(DatabaseExecutor t, String action) =>
      t.insert('audit_log', {'date': _now(), 'user_id': userId, 'action': action});

  Future<int> _doc(DatabaseExecutor t, String type, Map<String, Object?> values) async {
    final r = await t.rawQuery('SELECT COALESCE(MAX(number),0)+1 n FROM documents WHERE type=?', [type]);
    final id = await t.insert('documents', {...values, 'type': type, 'number': r.first['n'], 'date': _now(), 'user_id': userId});
    await _audit(t, '$type رقم ${r.first['n']}');
    return id;
  }

  Future<Map<String, Object?>> _item(DatabaseExecutor t, int id) async =>
      (await t.query('items', where: 'id=?', whereArgs: [id])).first;

  Future<void> _move(DatabaseExecutor t, int doc, int item, int qty, int value) async {
    final i = await _item(t, item);
    final q = (i['stock_qty'] as int) + qty;
    final v = (i['stock_value'] as int) + value;
    if (q < 0) throw AppError('الرصيد لا يكفي: ${i['name']}');
    await t.update('items', {'stock_qty': q, 'stock_value': v}, where: 'id=?', whereArgs: [item]);
    await t.insert('stock_moves', {'doc_id': doc, 'item_id': item, 'qty': qty, 'value': value, 'date': _now()});
  }

  /// كلفة الكمية الخارجة بالمتوسط المرجح.
  int _costOf(Map<String, Object?> item, int qty) {
    final q = item['stock_qty'] as int;
    final v = item['stock_value'] as int;
    if (qty > q) throw AppError('الرصيد لا يكفي: ${item['name']}');
    return qty == q ? v : (v * qty / q).round();
  }

  void _check(List<Line> lines, int subtotal, int discount, int tax, int paid, int? partyId) {
    if (lines.isEmpty) throw AppError('السلة فارغة');
    if (lines.any((l) => l.qty <= 0 || l.price < 0)) throw AppError('كمية أو سعر غير صحيح');
    if (discount < 0 || discount > subtotal || tax < 0) throw AppError('خصم أو ضريبة غير صحيحة');
    final total = subtotal - discount + tax;
    if (paid < 0 || paid > total) throw AppError('المبلغ المدفوع غير صحيح');
    if (paid < total && partyId == null) throw AppError('البيع أو الشراء الآجل يحتاج اختيار الاسم');
  }

  Future<int> sale(List<Line> lines, {int? customerId, int discount = 0, int tax = 0, required int paid, String cashAccount = '1100'}) =>
      db.transaction((t) async {
        final sub = lines.fold<int>(0, (a, l) => a + l.total);
        _check(lines, sub, discount, tax, paid, customerId);
        final total = sub - discount + tax;
        final shift = await _shiftId(t);
        final doc = await _doc(t, 'sale', {'party_id': customerId, 'subtotal': sub, 'discount': discount, 'tax': tax, 'total': total, 'paid': paid, 'shift_id': shift});
        var cogs = 0;
        for (final l in lines) {
          final cost = _costOf(await _item(t, l.itemId), l.baseQty);
          cogs += cost;
          await t.insert('doc_lines', {'doc_id': doc, 'item_id': l.itemId, 'qty': l.qty, 'unit': l.unit, 'factor': l.factor, 'price': l.price, 'total': l.total, 'cost': cost});
          await _move(t, doc, l.itemId, -l.baseQty, -cost);
        }
        await _post(t, doc, shift, 'فاتورة بيع', [
          _dr(cashAccount, paid), _dr('1300', total - paid, customerId),
          _cr('4100', sub - discount), _cr('2200', tax),
          _dr('5100', cogs), _cr('1400', cogs),
        ]);
        return doc;
      });

  Future<int> purchase(List<Line> lines, {int? supplierId, int discount = 0, int tax = 0, required int paid, String cashAccount = '1100'}) =>
      db.transaction((t) async {
        if (!isAdmin) throw AppError('صلاحية المدير مطلوبة');
        final sub = lines.fold<int>(0, (a, l) => a + l.total);
        _check(lines, sub, discount, tax, paid, supplierId);
        final total = sub - discount + tax;
        final shift = await _shiftId(t);
        final doc = await _doc(t, 'purchase', {'party_id': supplierId, 'subtotal': sub, 'discount': discount, 'tax': tax, 'total': total, 'paid': paid, 'shift_id': shift});
        var left = total;
        for (var i = 0; i < lines.length; i++) {
          final l = lines[i];
          // توزيع الخصم والضريبة على كلفة الأسطر، والباقي على آخر سطر
          final cost = i == lines.length - 1 ? left : (sub == 0 ? 0 : total * l.total ~/ sub);
          left -= cost;
          await t.insert('doc_lines', {'doc_id': doc, 'item_id': l.itemId, 'qty': l.qty, 'unit': l.unit, 'factor': l.factor, 'price': l.price, 'total': l.total, 'cost': cost});
          await _move(t, doc, l.itemId, l.baseQty, cost);
        }
        await _post(t, doc, shift, 'فاتورة شراء', [
          _dr('1400', total), _cr(cashAccount, paid), _cr('2100', total - paid, supplierId),
        ]);
        return doc;
      });

  /// مرتجع كامل لفاتورة بيع أو شراء دون حذف الأصلية.
  Future<int> reverse(int docId) => db.transaction((t) async {
        if (!isAdmin) throw AppError('صلاحية المدير مطلوبة');
        final o = (await t.query('documents', where: 'id=?', whereArgs: [docId])).first;
        final type = o['type'] as String;
        if (type != 'sale' && type != 'purchase') throw AppError('لا يمكن إرجاع هذا المستند');
        if ((await t.query('documents', where: 'ref_id=?', whereArgs: [docId])).isNotEmpty) throw AppError('تم إرجاعها سابقاً');
        final shift = await _shiftId(t);
        final doc = await _doc(t, '${type}_return', {
          for (final k in ['party_id', 'subtotal', 'discount', 'tax', 'total', 'paid']) k: o[k],
          'ref_id': docId, 'shift_id': shift,
        });
        var diff = 0; // فرق متوسط الكلفة في مرتجع الشراء
        for (final l in await t.query('doc_lines', where: 'doc_id=?', whereArgs: [docId])) {
          final item = l['item_id'] as int;
          final qty = (l['qty'] as int) * (l['factor'] as int);
          final cost = l['cost'] as int;
          if (type == 'sale') {
            await _move(t, doc, item, qty, cost);
          } else {
            final avg = _costOf(await _item(t, item), qty);
            diff += cost - avg;
            await _move(t, doc, item, -qty, -avg);
          }
        }
        final orig = await t.rawQuery('SELECT l.* FROM journal_lines l JOIN journal j ON j.id=l.journal_id WHERE j.doc_id=?', [docId]);
        await _post(t, doc, shift, 'مرتجع', [
          for (final l in orig)
            {'account': l['account'], 'party_id': l['party_id'], 'debit': l['credit'], 'credit': l['debit']},
          _dr('1400', max(diff, 0)), _cr('5300', max(diff, 0)),
          _dr('5300', max(-diff, 0)), _cr('1400', max(-diff, 0)),
        ]);
        return doc;
      });

  /// receipt: قبض من زبون، payment: دفع لمورد، expense: مصروف.
  Future<int> voucher(String type, int amount, {int? partyId, String note = '', String cashAccount = '1100'}) => db.transaction((t) async {
        if (amount <= 0) throw AppError('المبلغ يجب أن يكون أكبر من صفر');
        if (type != 'receipt' && !isAdmin) throw AppError('صلاحية المدير مطلوبة');
        if (type != 'expense' && partyId == null) throw AppError('اختر الاسم');
        final shift = await _shiftId(t);
        final doc = await _doc(t, type, {'party_id': partyId, 'total': amount, 'paid': amount, 'shift_id': shift, 'note': note});
        await _post(t, doc, shift, note.isEmpty ? type : note, switch (type) {
          'receipt' => [_dr(cashAccount, amount), _cr('1300', amount, partyId)],
          'payment' => [_dr('2100', amount, partyId), _cr(cashAccount, amount)],
          'expense' => [_dr('5200', amount), _cr(cashAccount, amount)],
          _ => throw AppError('نوع غير معروف'),
        });
        return doc;
      });

  /// رصيد افتتاحي نقدي أو لزبون أو مورد.
  Future<void> opening(String account, int amount, {int? partyId}) => db.transaction((t) async {
        if (!isAdmin) throw AppError('صلاحية المدير مطلوبة');
        if (amount <= 0) throw AppError('مبلغ غير صحيح');
        final doc = await _doc(t, 'opening', {'party_id': partyId, 'total': amount});
        final supplier = account == '2100';
        await _post(t, doc, null, 'رصيد افتتاحي', [
          supplier ? _dr('3100', amount) : _dr(account, amount, partyId),
          supplier ? _cr('2100', amount, partyId) : _cr('3100', amount),
        ]);
      });

  Future<void> openingStock(int itemId, int qty, int value) => db.transaction((t) async {
        if (!isAdmin) throw AppError('صلاحية المدير مطلوبة');
        if (qty <= 0 || value < 0) throw AppError('كمية أو كلفة غير صحيحة');
        final doc = await _doc(t, 'opening', {'total': value});
        await _move(t, doc, itemId, qty, value);
        await _post(t, doc, null, 'بضاعة أول المدة', [_dr('1400', value), _cr('3100', value)]);
      });

  /// جرد: الكمية الفعلية بالوحدة الأساسية (بالألف).
  Future<void> stockCount(int itemId, int counted, String reason) => db.transaction((t) async {
        if (!isAdmin) throw AppError('صلاحية المدير مطلوبة');
        if (counted < 0) throw AppError('كمية غير صحيحة');
        final i = await _item(t, itemId);
        final old = i['stock_qty'] as int;
        final diff = counted - old;
        if (diff == 0) return;
        if (diff > 0 && old == 0) throw AppError('لا توجد كلفة للمادة، أدخلها بفاتورة شراء');
        final value = diff < 0 ? -_costOf(i, -diff) : ((i['stock_value'] as int) * diff / old).round();
        final doc = await _doc(t, 'count', {'total': value.abs(), 'note': reason});
        await _move(t, doc, itemId, diff, value);
        await _post(t, doc, null, 'جرد: $reason', [
          _dr('1400', max(value, 0)), _cr('5300', max(value, 0)),
          _dr('5300', max(-value, 0)), _cr('1400', max(-value, 0)),
        ]);
      });

  Future<int> partyBalance(int id) async {
    final r = await db.rawQuery(
        "SELECT COALESCE(SUM(CASE WHEN p.kind='customer' THEN l.debit-l.credit ELSE l.credit-l.debit END),0) v FROM journal_lines l JOIN parties p ON p.id=l.party_id WHERE p.id=?",
        [id]);
    return r.first['v'] as int;
  }

  Future<List<Map<String, Object?>>> parties(String kind) => db.rawQuery(
      "SELECT p.*, COALESCE(SUM(CASE WHEN p.kind='customer' THEN l.debit-l.credit ELSE l.credit-l.debit END),0) balance FROM parties p LEFT JOIN journal_lines l ON l.party_id=p.id WHERE p.kind=? GROUP BY p.id ORDER BY p.name",
      [kind]);

  Future<List<Map<String, Object?>>> trialBalance() => db.rawQuery(
      'SELECT a.code,a.name,a.type,COALESCE(SUM(l.debit),0) debit,COALESCE(SUM(l.credit),0) credit FROM accounts a LEFT JOIN journal_lines l ON l.account=a.code GROUP BY a.code ORDER BY a.code');

  Future<int> profit() async {
    final r = await db.rawQuery("SELECT COALESCE(SUM(l.credit-l.debit),0) v FROM journal_lines l JOIN accounts a ON a.code=l.account WHERE a.type IN('income','expense')");
    return r.first['v'] as int;
  }
}

String normalizeDigits(String s) {
  const ar = '٠١٢٣٤٥٦٧٨٩', fa = '۰۱۲۳۴۵۶۷۸۹';
  for (var i = 0; i < 10; i++) {
    s = s.replaceAll(ar[i], '$i').replaceAll(fa[i], '$i');
  }
  return s.replaceAll('٫', '.').replaceAll('٬', '').replaceAll(',', '').trim();
}

/// مبلغ صحيح؛ الحقل الفارغ صفر، والنص غير الصالح -1 فيرفضه النظام.
int parseMoney(String s) {
  final t = normalizeDigits(s);
  return t.isEmpty ? 0 : int.tryParse(t) ?? -1;
}

int parseQty(String s) {
  final v = double.tryParse(normalizeDigits(s));
  return v == null ? -1 : (v * 1000).round();
}

String money(int v) {
  final s = v.abs().toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ',');
  return v < 0 ? '-$s' : s;
}

String qtyText(int q) => q % 1000 == 0 ? '${q ~/ 1000}' : (q / 1000).toStringAsFixed(3);

const docNames = {
  'sale': 'بيع', 'purchase': 'شراء', 'sale_return': 'مرتجع بيع', 'purchase_return': 'مرتجع شراء',
  'receipt': 'سند قبض', 'payment': 'سند صرف', 'expense': 'مصروف', 'opening': 'افتتاحي', 'count': 'جرد',
};

void toast(BuildContext c, Object message) =>
    ScaffoldMessenger.of(c).showSnackBar(SnackBar(content: Text('$message')));

/// ينفذ عملية ويعرض رسالة الخطأ بدل انهيار التطبيق.
Future<bool> guard(BuildContext c, Future<void> Function() run) async {
  try {
    await run();
    return true;
  } catch (e) {
    if (c.mounted) toast(c, e);
    return false;
  }
}

/// نموذج إدخال بسيط؛ يعيد القيم أو null عند الإلغاء.
Future<List<String>?> ask(BuildContext c, String title, List<String> labels, [List<String>? initial]) {
  final ctl = List.generate(labels.length, (i) => TextEditingController(text: initial?[i] ?? ''));
  return showDialog<List<String>>(
    context: c,
    builder: (d) => AlertDialog(
      title: Text(title),
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          for (var i = 0; i < labels.length; i++)
            TextField(controller: ctl[i], obscureText: labels[i].contains('الرمز السري'), decoration: InputDecoration(labelText: labels[i])),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(d), child: const Text('إلغاء')),
        FilledButton(onPressed: () => Navigator.pop(d, [for (final t in ctl) t.text]), child: const Text('حفظ')),
      ],
    ),
  );
}

Future<bool> confirm(BuildContext c, String text) async =>
    await showDialog<bool>(
      context: c,
      builder: (d) => AlertDialog(
        content: Text(text),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('لا')),
          FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('نعم')),
        ],
      ),
    ) ??
    false;

class Home extends StatelessWidget {
  const Home(this.l, {super.key});
  final Ledger l;

  @override
  Widget build(BuildContext context) {
    final tiles = <(String, IconData, Widget, bool)>[
      ('نقطة البيع', Icons.point_of_sale, Invoice(l, sale: true), false),
      ('الشراء', Icons.local_shipping, Invoice(l, sale: false), true),
      ('المواد', Icons.inventory_2, Items(l), true),
      ('الزبائن', Icons.people, Parties(l, 'customer'), false),
      ('الموردون', Icons.store, Parties(l, 'supplier'), true),
      ('السندات', Icons.payments, Vouchers(l), false),
      ('الفواتير', Icons.receipt_long, Documents(l), false),
      ('الوردية', Icons.schedule, Shift(l), false),
      ('التقارير', Icons.bar_chart, Reports(l), true),
      ('الإعدادات', Icons.settings, Settings(l), true),
    ];
    return Scaffold(
      appBar: AppBar(title: const Text('ميزان')),
      body: GridView.count(
        crossAxisCount: 2,
        padding: const EdgeInsets.all(12),
        children: [
          for (final t in tiles)
            if (l.isAdmin || !t.$4)
              Card(
                child: InkWell(
                  onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => t.$3)),
                  child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                    Icon(t.$2, size: 48),
                    const SizedBox(height: 8),
                    Text(t.$1, style: const TextStyle(fontSize: 18)),
                  ]),
                ),
              ),
        ],
      ),
    );
  }
}

Future<String> invoiceText(Ledger l, int docId) async {
  final d = (await l.db.query('documents', where: 'id=?', whereArgs: [docId])).first;
  final lines = await l.db.rawQuery('SELECT d.*, i.name FROM doc_lines d JOIN items i ON i.id=d.item_id WHERE doc_id=?', [docId]);
  final b = StringBuffer()
    ..writeln(await l.setting('shop', 'المتجر'))
    ..writeln('${docNames[d['type']]} رقم ${d['number']} - ${(d['date'] as String).substring(0, 16).replaceAll('T', ' ')}');
  for (final r in lines) {
    b.writeln('${r['name']}: ${qtyText(r['qty'] as int)} ${r['unit']} × ${money(r['price'] as int)} = ${money(r['total'] as int)}');
  }
  if ((d['discount'] as int) > 0) b.writeln('الخصم: ${money(d['discount'] as int)}');
  if ((d['tax'] as int) > 0) b.writeln('الضريبة: ${money(d['tax'] as int)}');
  b.writeln('الإجمالي: ${money(d['total'] as int)}');
  b.writeln('المدفوع: ${money(d['paid'] as int)}');
  b.writeln('المتبقي: ${money((d['total'] as int) - (d['paid'] as int))}');
  return b.toString();
}

/// شاشة البيع والشراء.
class Invoice extends StatefulWidget {
  const Invoice(this.l, {super.key, required this.sale});
  final Ledger l;
  final bool sale;
  @override
  State<Invoice> createState() => _InvoiceState();
}

class _InvoiceState extends State<Invoice> {
  final search = TextEditingController();
  final focus = FocusNode();
  final cart = <Line>[];
  Map<String, Object?>? party;
  List<Map<String, Object?>> found = [];
  bool wholesale = false, busy = false;

  int get subtotal => cart.fold(0, (a, l) => a + l.total);

  Future<void> find(String q) async {
    final t = normalizeDigits(q);
    final r = t.isEmpty
        ? <Map<String, Object?>>[]
        : await widget.l.db.query('items', where: 'name LIKE ? OR barcode=?', whereArgs: ['%$t%', t], limit: 20);
    if (mounted && search.text == q) setState(() => found = r);
  }

  // قارئ الباركود HID يكتب الرمز ثم يضغط Enter
  Future<void> scan(String q) async {
    final r = await widget.l.db.query('items', where: 'barcode=?', whereArgs: [normalizeDigits(q)]);
    if (r.isNotEmpty) {
      add(r.first);
    } else {
      await find(q);
    }
    focus.requestFocus();
  }

  void add(Map<String, Object?> i) {
    final price = !widget.sale ? 0 : i[wholesale ? 'wholesale' : 'price'] as int;
    setState(() {
      final same = cart.where((l) => l.itemId == i['id'] && l.factor == 1);
      if (same.isNotEmpty) {
        same.first.qty += 1000;
      } else {
        cart.add(Line(i['id'] as int, i['name'] as String, 1000, i['unit'] as String, 1, price));
      }
      search.clear();
      found = [];
    });
    if (!widget.sale) edit(cart.lastWhere((l) => l.itemId == i['id']));
  }

  Future<void> edit(Line line) async {
    final i = (await widget.l.db.query('items', where: 'id=?', whereArgs: [line.itemId])).first;
    if (!mounted) return;
    final big = i['big_unit'] as String;
    final labels = ['الكمية', 'سعر الوحدة', if (big.isNotEmpty) 'بوحدة $big؟ (1 نعم / 0 لا)'];
    final v = await ask(context, line.name, labels, [qtyText(line.qty), '${line.price}', if (big.isNotEmpty) line.factor > 1 ? '1' : '0']);
    if (v == null || !mounted) return;
    final q = parseQty(v[0]);
    var price = parseMoney(v[1]);
    if (q <= 0 || price < 0) return toast(context, 'قيمة غير صحيحة');
    setState(() {
      if (big.isNotEmpty) {
        final factor = normalizeDigits(v[2]) == '1' ? i['factor'] as int : 1;
        // إذا تغيرت الوحدة ولم يغير المستخدم السعر نحوله تلقائياً
        if (factor != line.factor && price == line.price) price = price * factor ~/ line.factor;
        line.factor = factor;
        line.unit = factor > 1 ? big : i['unit'] as String;
      }
      line.qty = q;
      line.price = price;
    });
  }

  Future<void> pickParty() async {
    final list = await widget.l.parties(widget.sale ? 'customer' : 'supplier');
    if (!mounted) return;
    final r = await showModalBottomSheet<Map<String, Object?>>(
      context: context,
      builder: (c) => ListView(children: [
        ListTile(title: const Text('نقدي (بدون اسم)'), onTap: () => Navigator.pop(c, <String, Object?>{})),
        for (final p in list)
          ListTile(title: Text('${p['name']}'), subtitle: Text('الرصيد: ${money(p['balance'] as int)}'), onTap: () => Navigator.pop(c, p)),
      ]),
    );
    if (r != null) setState(() => party = r.isEmpty ? null : r);
  }

  Future<void> checkout() async {
    if (cart.isEmpty || busy) return;
    final v = await ask(context, 'الدفع (المجموع ${money(subtotal)})',
        ['الخصم', 'الضريبة (مبلغ)', 'المدفوع (فارغ = كامل المبلغ)', 'إلى المصرف؟ (1 نعم / 0 لا)'], ['0', '0', '', '0']);
    if (v == null || !mounted) return;
    final discount = parseMoney(v[0]), tax = parseMoney(v[1]);
    final total = subtotal - discount + tax;
    final received = v[2].trim().isEmpty ? total : parseMoney(v[2]);
    final paid = received > total ? total : received;
    final account = normalizeDigits(v[3]) == '1' ? '1200' : '1100';
    setState(() => busy = true);
    var id = 0;
    final ok = await guard(context, () async {
      final pid = party?['id'] as int?;
      id = widget.sale
          ? await widget.l.sale(cart, customerId: pid, discount: discount, tax: tax, paid: paid, cashAccount: account)
          : await widget.l.purchase(cart, supplierId: pid, discount: discount, tax: tax, paid: paid, cashAccount: account);
    });
    if (!mounted) return;
    setState(() {
      busy = false;
      if (ok) {
        cart.clear();
        party = null;
      }
    });
    if (!ok) return;
    final text = await invoiceText(widget.l, id);
    if (!mounted) return;
    final change = received > total ? '\nالباقي للزبون: ${money(received - total)}' : '';
    if (await confirm(context, 'تم الحفظ$change\nمشاركة الفاتورة (واتساب)؟')) await Share.share(text);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(widget.sale ? 'نقطة البيع' : 'فاتورة شراء'), actions: [
          if (widget.sale)
            TextButton(onPressed: () => setState(() => wholesale = !wholesale), child: Text(wholesale ? 'جملة' : 'مفرد')),
          IconButton(onPressed: pickParty, icon: const Icon(Icons.person)),
        ]),
        body: Column(children: [
          if (party != null) ListTile(title: Text('${party!['name']}'), subtitle: Text('الرصيد السابق: ${money(party!['balance'] as int)}')),
          Padding(
            padding: const EdgeInsets.all(8),
            child: TextField(controller: search, focusNode: focus, autofocus: true, onChanged: find, onSubmitted: scan, decoration: const InputDecoration(labelText: 'باركود أو اسم المادة', border: OutlineInputBorder())),
          ),
          Expanded(
            child: found.isNotEmpty
                ? ListView(children: [
                    for (final i in found)
                      ListTile(title: Text('${i['name']}'), subtitle: Text('المتوفر: ${qtyText(i['stock_qty'] as int)} - السعر: ${money(i['price'] as int)}'), onTap: () => add(i)),
                  ])
                : ListView(children: [
                    for (final line in cart)
                      ListTile(
                        title: Text(line.name),
                        subtitle: Text('${qtyText(line.qty)} ${line.unit} × ${money(line.price)} = ${money(line.total)}'),
                        onTap: () => edit(line),
                        trailing: IconButton(icon: const Icon(Icons.close), onPressed: () => setState(() => cart.remove(line))),
                      ),
                  ]),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                onPressed: busy ? null : checkout,
                child: Text('دفع ${money(subtotal)}'),
              ),
            ),
          ),
        ]),
      );
}

class Items extends StatefulWidget {
  const Items(this.l, {super.key});
  final Ledger l;
  @override
  State<Items> createState() => _ItemsState();
}

class _ItemsState extends State<Items> {
  Future<void> edit([Map<String, Object?>? i]) async {
    const keys = ['name', 'category', 'barcode', 'unit', 'big_unit', 'factor', 'price', 'wholesale', 'min_qty'];
    final v = await ask(
      context,
      i == null ? 'مادة جديدة' : 'تعديل مادة',
      ['الاسم', 'الفئة', 'الباركود', 'الوحدة الأساسية', 'الوحدة الكبرى (اختياري)', 'معامل التحويل', 'سعر المفرد', 'سعر الجملة', 'حد التنبيه',
        if (i == null) 'كمية أول المدة', if (i == null) 'كلفة الوحدة أول المدة'],
      i == null
          ? ['', '', '', 'قطعة', '', '1', '0', '0', '0', '', '']
          : [for (final k in keys) k == 'min_qty' ? qtyText(i[k] as int) : '${i[k] ?? ''}'],
    );
    if (v == null || !mounted) return;
    await guard(context, () async {
      final factor = parseMoney(v[5]), price = parseMoney(v[6]), wholesale = parseMoney(v[7]), min = parseQty(v[8]);
      if (v[0].trim().isEmpty || factor < 1 || price < 0 || wholesale < 0 || min < 0) throw AppError('تحقق من القيم');
      final qty = i == null && v[9].trim().isNotEmpty ? parseQty(v[9]) : 0;
      final cost = i == null ? parseMoney(v[10]) : 0;
      if (qty < 0 || cost < 0) throw AppError('تحقق من رصيد أول المدة');
      final barcode = normalizeDigits(v[2]);
      final data = {
        'name': v[0].trim(), 'category': v[1].trim(), 'barcode': barcode.isEmpty ? null : barcode, 'unit': v[3].trim(),
        'big_unit': v[4].trim(), 'factor': factor, 'price': price, 'wholesale': wholesale, 'min_qty': min,
      };
      if (i == null) {
        final id = await widget.l.db.insert('items', data);
        if (qty > 0) await widget.l.openingStock(id, qty, (qty * cost / 1000).round());
      } else {
        await widget.l.db.update('items', data, where: 'id=?', whereArgs: [i['id']]);
      }
    });
    setState(() {});
  }

  Future<void> count(Map<String, Object?> i) async {
    final v = await ask(context, 'جرد: ${i['name']}', ['الكمية الفعلية (${i['unit']})', 'السبب (تالف، منتهي...)'], [qtyText(i['stock_qty'] as int), 'جرد']);
    if (v == null || !mounted) return;
    await guard(context, () => widget.l.stockCount(i['id'] as int, parseQty(v[0]), v[1]));
    setState(() {});
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('المواد (ضغطة مطولة للجرد)')),
        floatingActionButton: FloatingActionButton(onPressed: edit, child: const Icon(Icons.add)),
        body: FutureBuilder(
          future: widget.l.db.query('items', orderBy: 'name'),
          builder: (c, s) => ListView(children: [
            for (final i in s.data ?? <Map<String, Object?>>[])
              ListTile(
                title: Text('${i['name']}'),
                subtitle: Text('المتوفر: ${qtyText(i['stock_qty'] as int)} ${i['unit']} - السعر: ${money(i['price'] as int)}'),
                trailing: (i['stock_qty'] as int) <= (i['min_qty'] as int) ? const Icon(Icons.warning, color: Colors.orange) : null,
                onTap: () => edit(i),
                onLongPress: () => count(i),
              ),
          ]),
        ),
      );
}

class Parties extends StatefulWidget {
  const Parties(this.l, this.kind, {super.key});
  final Ledger l;
  final String kind;
  @override
  State<Parties> createState() => _PartiesState();
}

class _PartiesState extends State<Parties> {
  Future<void> add() async {
    final v = await ask(context, 'إضافة', ['الاسم', 'الهاتف', if (widget.l.isAdmin) 'رصيد افتتاحي']);
    if (v == null || !mounted) return;
    await guard(context, () async {
      if (v[0].trim().isEmpty) throw AppError('الاسم مطلوب');
      final opening = v.length > 2 ? parseMoney(v[2]) : 0;
      if (opening < 0) throw AppError('رصيد غير صحيح');
      final id = await widget.l.db.insert('parties', {'kind': widget.kind, 'name': v[0].trim(), 'phone': v[1].trim()});
      if (opening > 0) await widget.l.opening(widget.kind == 'customer' ? '1300' : '2100', opening, partyId: id);
    });
    setState(() {});
  }

  Future<void> statement(Map<String, Object?> party) async {
    final rows = await widget.l.db.rawQuery(
        'SELECT j.date,j.memo,l.debit,l.credit FROM journal_lines l JOIN journal j ON j.id=l.journal_id WHERE l.party_id=? ORDER BY j.id', [party['id']]);
    final b = StringBuffer('كشف حساب ${party['name']}\n');
    for (final r in rows) {
      b.writeln('${(r['date'] as String).substring(0, 10)} ${r['memo']}: مدين ${money(r['debit'] as int)} دائن ${money(r['credit'] as int)}');
    }
    b.writeln('الرصيد: ${money(party['balance'] as int)}');
    if (!mounted) return;
    if (await confirm(context, '$b\nمشاركة الكشف؟')) await Share.share('$b');
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(widget.kind == 'customer' ? 'الزبائن' : 'الموردون')),
        floatingActionButton: FloatingActionButton(onPressed: add, child: const Icon(Icons.add)),
        body: FutureBuilder(
          future: widget.l.parties(widget.kind),
          builder: (c, s) => ListView(children: [
            for (final x in s.data ?? <Map<String, Object?>>[])
              ListTile(title: Text('${x['name']}'), subtitle: Text('${x['phone']}'), trailing: Text(money(x['balance'] as int)), onTap: () => statement(x)),
          ]),
        ),
      );
}

class Vouchers extends StatelessWidget {
  const Vouchers(this.l, {super.key});
  final Ledger l;

  Future<void> make(BuildContext context, String type) async {
    Map<String, Object?>? party;
    if (type != 'expense') {
      final list = await l.parties(type == 'receipt' ? 'customer' : 'supplier');
      if (!context.mounted) return;
      party = await showModalBottomSheet(
        context: context,
        builder: (c) => ListView(children: [
          for (final x in list)
            ListTile(title: Text('${x['name']}'), subtitle: Text('الرصيد: ${money(x['balance'] as int)}'), onTap: () => Navigator.pop(c, x)),
        ]),
      );
      if (party == null || !context.mounted) return;
    }
    final v = await ask(context, docNames[type]!, ['المبلغ', 'البيان']);
    if (v == null || !context.mounted) return;
    if (await guard(context, () => l.voucher(type, parseMoney(v[0]), partyId: party?['id'] as int?, note: v[1])) && context.mounted) {
      toast(context, 'تم الحفظ');
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('السندات')),
        body: ListView(children: [
          for (final t in ['receipt', if (l.isAdmin) 'payment', if (l.isAdmin) 'expense'])
            ListTile(title: Text(docNames[t]!), leading: const Icon(Icons.add_card), onTap: () => make(context, t)),
        ]),
      );
}

class Documents extends StatefulWidget {
  const Documents(this.l, {super.key});
  final Ledger l;
  @override
  State<Documents> createState() => _DocumentsState();
}

class _DocumentsState extends State<Documents> {
  Future<void> open(Map<String, Object?> d) async {
    final text = await invoiceText(widget.l, d['id'] as int);
    if (!mounted) return;
    final canReverse = widget.l.isAdmin && (d['type'] == 'sale' || d['type'] == 'purchase');
    final action = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        content: SingleChildScrollView(child: Text(text)),
        actions: [
          if (canReverse) TextButton(onPressed: () => Navigator.pop(c, 'return'), child: const Text('إرجاع كامل')),
          TextButton(onPressed: () => Navigator.pop(c, 'share'), child: const Text('مشاركة')),
        ],
      ),
    );
    if (action == 'share') await Share.share(text);
    if (action == 'return' && mounted && await confirm(context, 'تأكيد إصدار فاتورة مرتجع؟') && mounted) {
      await guard(context, () => widget.l.reverse(d['id'] as int));
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('الفواتير والمستندات')),
        body: FutureBuilder(
          future: widget.l.db.query('documents', orderBy: 'id DESC', limit: 200),
          builder: (c, s) => ListView(children: [
            for (final d in s.data ?? <Map<String, Object?>>[])
              ListTile(
                title: Text('${docNames[d['type']]} رقم ${d['number']}'),
                subtitle: Text((d['date'] as String).substring(0, 16).replaceAll('T', ' ')),
                trailing: Text(money(d['total'] as int)),
                onTap: () => open(d),
              ),
          ]),
        ),
      );
}

class Shift extends StatefulWidget {
  const Shift(this.l, {super.key});
  final Ledger l;
  @override
  State<Shift> createState() => _ShiftState();
}

class _ShiftState extends State<Shift> {
  Future<void> toggle(bool open) async {
    final v = await ask(context, open ? 'إغلاق الوردية' : 'فتح الوردية', [open ? 'النقد الفعلي المعدود' : 'رصيد الصندوق الابتدائي']);
    if (v == null || !mounted) return;
    final amount = v[0].trim().isEmpty ? -1 : parseMoney(v[0]);
    await guard(context, () async {
      if (open) {
        final diff = await widget.l.closeShift(amount);
        if (mounted) toast(context, 'أغلقت الوردية. الفرق: ${money(diff)}');
      } else {
        await widget.l.startShift(amount);
      }
    });
    setState(() {});
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('الوردية')),
        body: FutureBuilder(
          future: widget.l.openShift(),
          builder: (c, s) {
            if (s.connectionState != ConnectionState.done) return const Center(child: CircularProgressIndicator());
            final open = s.data != null;
            // المتوقع لا يعرض قبل العد حتى يكون الجرد صادقاً
            return Center(child: FilledButton(onPressed: () => toggle(open), child: Text(open ? 'إغلاق الوردية' : 'فتح الوردية')));
          },
        ),
      );
}

class Settings extends StatelessWidget {
  const Settings(this.l, {super.key});
  final Ledger l;

  Future<void> shop(BuildContext c) async {
    final v = await ask(c, 'بيانات النشاط', ['اسم المتجر'], [await l.setting('shop')]);
    if (v != null) await l.setSetting('shop', v[0].trim());
  }

  Future<void> user(BuildContext c) async {
    final v = await ask(c, 'كاشير جديد', ['الاسم', 'الرمز السري']);
    if (v == null || !c.mounted) return;
    if (await guard(c, () => l.addUser(v[0], normalizeDigits(v[1]), 'cashier')) && c.mounted) toast(c, 'تمت الإضافة');
  }

  Future<void> cash(BuildContext c) async {
    final v = await ask(c, 'رصيد نقدي افتتاحي', ['الصندوق', 'المصرف']);
    if (v == null || !c.mounted) return;
    await guard(c, () async {
      final box = parseMoney(v[0]), bank = parseMoney(v[1]);
      if (box < 0 || bank < 0) throw AppError('مبلغ غير صحيح');
      if (box > 0) await l.opening('1100', box);
      if (bank > 0) await l.opening('1200', bank);
    });
  }

  Future<void> backup(BuildContext c) async {
    if (!await confirm(c, 'النسخة غير مشفرة وتحتوي كل البيانات. احفظها في مكان خاص. متابعة؟')) return;
    await Share.shareXFiles([XFile(p.join(await getDatabasesPath(), 'pos.db'))]);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('الإعدادات')),
        body: ListView(children: [
          ListTile(title: const Text('بيانات النشاط'), onTap: () => shop(context)),
          ListTile(title: const Text('إضافة كاشير'), onTap: () => user(context)),
          ListTile(title: const Text('أرصدة نقدية افتتاحية'), onTap: () => cash(context)),
          ListTile(title: const Text('نسخة احتياطية'), onTap: () => backup(context)),
        ]),
      );
}

class Reports extends StatelessWidget {
  const Reports(this.l, {super.key});
  final Ledger l;

  Future<(int, List<Map<String, Object?>>, List<Map<String, Object?>>, List<Map<String, Object?>>)> load() async => (
        await l.profit(),
        await l.trialBalance(),
        await l.db.rawQuery(
            "SELECT u.name, COALESCE(SUM(CASE d.type WHEN 'sale' THEN d.total ELSE -d.total END),0) total FROM documents d JOIN users u ON u.id=d.user_id WHERE d.type IN('sale','sale_return') GROUP BY u.id"),
        await l.db.query('audit_log', orderBy: 'id DESC', limit: 50),
      );

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('التقارير')),
        body: FutureBuilder(
          future: load(),
          builder: (c, s) {
            if (!s.hasData) return const Center(child: CircularProgressIndicator());
            final (profit, trial, users, audit) = s.data!;
            Widget head(String t) => Padding(padding: const EdgeInsets.all(16), child: Text(t, style: Theme.of(context).textTheme.titleLarge));
            return ListView(children: [
              head('صافي الربح: ${money(profit)}'),
              head('ميزان المراجعة'),
              for (final a in trial)
                ListTile(dense: true, title: Text('${a['name']}'), trailing: Text('مدين ${money(a['debit'] as int)}\nدائن ${money(a['credit'] as int)}')),
              head('صافي مبيعات المستخدمين'),
              for (final u in users) ListTile(title: Text('${u['name']}'), trailing: Text(money(u['total'] as int))),
              head('سجل التدقيق'),
              for (final a in audit) ListTile(dense: true, title: Text('${a['action']}'), subtitle: Text((a['date'] as String).substring(0, 16))),
            ]);
          },
        ),
      );
}
