import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:local_auth/local_auth.dart';
import 'package:intl/intl.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:connectivity_plus/connectivity_plus.dart';

const String kBackendUrl = 'https://script.google.com/macros/s/AKfycby6jmx9r5SYs1b4NdwCHSHmB9ctqkLh5AgQjv5DIJlJugj05D92maiRpIsoRN3dr_5yRw/exec';
const String kOfflineQueueKey = 'ebhar_pending_offline_txns';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const EbharApp());
}

class EbharApp extends StatelessWidget {
  const EbharApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'إبحار',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.light,
        scaffoldBackgroundColor: const Color(0xFFF4F6F9),
        primaryColor: const Color(0xFF0F4C81),
        colorScheme: const ColorScheme.light(
          primary: Color(0xFF0F4C81),
          secondary: Color(0xFF007A78),
          surface: Colors.white,
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: Color(0xFF0F4C81),
          foregroundColor: Colors.white,
          elevation: 2,
        ),
        fontFamily: 'sans-serif',
      ),
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: const [Locale('ar', 'SA')],
      locale: const Locale('ar', 'SA'),
      home: const AuthGatekeeper(),
    );
  }
}

// -------------------------------------------------------------
// إدارة طابور الحركات غير المرسلة (يدعم الإدخال المفرد والمتعدد)
// -------------------------------------------------------------
class OfflineManager {
  static Future<List<Map<String, dynamic>>> getQueue() async {
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList(kOfflineQueueKey) ?? [];
    return list.map((item) => json.decode(item) as Map<String, dynamic>).toList();
  }

  static Future<void> enqueue(Map<String, dynamic> txn) async {
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList(kOfflineQueueKey) ?? [];
    list.add(json.encode(txn));
    await prefs.setStringList(kOfflineQueueKey, list);
  }

  static Future<void> enqueueAll(List<Map<String, dynamic>> txns) async {
    if (txns.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList(kOfflineQueueKey) ?? [];
    for (final txn in txns) {
      list.add(json.encode(txn));
    }
    await prefs.setStringList(kOfflineQueueKey, list);
  }

  static Future<void> removeAt(int index) async {
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList(kOfflineQueueKey) ?? [];
    if (index >= 0 && index < list.length) {
      list.removeAt(index);
      await prefs.setStringList(kOfflineQueueKey, list);
    }
  }
}

// -------------------------------------------------------------
// محرك حوكمة وتحليل الرسائل البنكية الذكي (مفرد + متعدد)
// -------------------------------------------------------------
class ParsedBankResult {
  final double? amount;
  final String description;
  final String movementType;
  final String paymentMethod;
  final String? cardLast4;
  final String? accountLast4;
  final String? bankHint;
  final String rawSnippet;

  ParsedBankResult({
    this.amount,
    required this.description,
    required this.movementType,
    required this.paymentMethod,
    this.cardLast4,
    this.accountLast4,
    this.bankHint,
    this.rawSnippet = '',
  });
}

class BankSmsGovernanceParser {
  /// تقسيم النص المنسوخ إلى رسائل بنكية مستقلة بدقة عالية دون دمج المتتالية
  static List<String> splitMultipleSms(String rawText) {
    final cleaned = rawText.trim();
    if (cleaned.isEmpty) return [];

    // 1. التقسيم الذكي عند كل بداية رسالة بنكية (يدعم الأخطاء الإملائية الشائعة مثل "فيبطاقة")
    final starterRegex = RegExp(
      r'(?:^|\n)\s*(?=(?:\[[^\]]+\]\s*)?(?:في\s*بطاقة\s*ائتمانية|فيبطاقة\s*ائتمانية|بطاقة\s*ائتمانية\s*استرجاع|شراء[\-\s]*POS|شراء\s*عبر|شراء|عملية\s*شراء|عملية\s*مدى|مدى|حوالة\s*واردة|حوالة\s*صادرة|حوالة\s*داخلية|حوالة\s*محلية|حوالة\s*سريعة|إيداع|ايداع|سداد\s*فاتورة|سداد|عكس\s*عملية|عكس\s*عمليه|استرداد|إسترداد|استرجاع|كاش\s*باك|Purchase|POS|Transfer|Refund|Reversal|Alinma|AlRajhi|SNB|AlBilad|BSF))',
      caseSensitive: false,
    );

    final parts = cleaned
        .split(starterRegex)
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty && RegExp(r'[0-9]+(?:\.[0-9]+)?').hasMatch(e))
        .toList();

    if (parts.length > 1) {
      return parts;
    }

    // 2. احتياطي: التقسيم بالأسطر الفارغة المزدوجة إن وجدت
    final doubleNewlineBlocks = cleaned
        .split(RegExp(r'\n\s*\n+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty && RegExp(r'[0-9]+(?:\.[0-9]+)?').hasMatch(e))
        .toList();

    if (doubleNewlineBlocks.length > 1) {
      return doubleNewlineBlocks;
    }

    return [cleaned];
  }

  static List<ParsedBankResult> parseBatch(String rawText) {
    final segments = splitMultipleSms(rawText);
    return segments
        .map((seg) => parse(seg))
        .where((res) => res.amount != null && res.amount! > 0)
        .toList();
  }

  static ParsedBankResult parse(String sms) {
    final text = sms.trim();
    final lowerText = text.toLowerCase();
    double? amount;
    String desc = '';
    String mType = 'مصروف';
    String pMethod = 'بطاقة مدى';
    String? cardLast4;
    String? accountLast4;
    String? bankHint;

    // 0. استنتاج البنك من نص الرسالة إن وجد
    if (text.contains('الإنماء') || text.contains('الانماء') || lowerText.contains('alinma')) {
      bankHint = 'الإنماء';
    } else if (text.contains('البلاد') || lowerText.contains('albilad')) {
      bankHint = 'البلاد';
    } else if (text.contains('الراجحي') || lowerText.contains('alrajhi')) {
      bankHint = 'الراجحي';
    } else if (text.contains('الأهلي') || text.contains('الاهلي') || lowerText.contains('snb')) {
      bankHint = 'الأهلي';
    } else if (text.contains('الفرنسي') || lowerText.contains('bsf')) {
      bankHint = 'الفرنسي';
    }

    // 1. استخراج المبلغ بدقة وتجنب التباس "الصرف المتبقي" أو "الرصيد"
    final amtRegexes = [
      RegExp(r'(?:مبلغ|بمبلغ|بقيمة)\s*[:\-]?\s*([0-9]+(?:\.[0-9]+)?)\s*(?:SAR|ر\.س)?', caseSensitive: false),
      RegExp(r'(?:^|\s)بـ?\s*([0-9]+(?:\.[0-9]+)?)\s*(?:SAR|ر\.س)', caseSensitive: false),
      RegExp(r'([0-9]+(?:\.[0-9]+)?)\s*(?:SAR|ر\.س)', caseSensitive: false),
    ];
    for (var reg in amtRegexes) {
      final match = reg.firstMatch(text);
      if (match != null) {
        amount = double.tryParse(match.group(1) ?? '');
        if (amount != null && amount > 0) break;
      }
    }

    // 2. فحص عبارات الاسترداد وعكس العمليات والكاش باك
    final bool isRefundOrCashback =
        text.contains('عكس عملية') ||
        text.contains('عكس عمليه') ||
        text.contains('استرداد') ||
        text.contains('إسترداد') ||
        text.contains('استرجاع') ||
        text.contains('مرتجع') ||
        text.contains('كاش باك') ||
        lowerText.contains('refund') ||
        lowerText.contains('reversal') ||
        lowerText.contains('cashback') ||
        lowerText.contains('credit back');

    final bool isCreditCard =
        text.contains('إئتمانية') ||
        text.contains('ائتمانية') ||
        lowerText.contains('credit') ||
        lowerText.contains('visa') ||
        lowerText.contains('mastercard');

    // 3. تحديد نوع الحركة وطريقة الدفع
    if (isRefundOrCashback) {
      mType = 'استرداد_بطاقة';
      pMethod = isCreditCard ? 'بطاقة ائتمانية' : 'بطاقة مدى';
    } else if (text.contains('حوالة واردة') ||
        text.contains('إيداع') ||
        text.contains('ايداع') ||
        text.contains('راتب')) {
      mType = 'دخل';
      pMethod = 'حوالة بنكية';
    } else if (text.contains('حوالة صادرة') ||
        text.contains('حوالة داخلية') ||
        text.contains('حوالة محلية') ||
        text.contains('حوالة سريعة') ||
        text.contains('سداد فاتورة') ||
        text.contains('سداد')) {
      mType = 'مصروف';
      pMethod = 'حوالة بنكية';
    } else if (isCreditCard) {
      mType = 'مصروف';
      pMethod = 'بطاقة ائتمانية';
    } else if (text.contains('مدى') ||
        text.contains('شراء') ||
        text.contains('POS') ||
        text.contains('نقطة بيع') ||
        text.contains('Apple Pay')) {
      mType = 'مصروف';
      pMethod = 'بطاقة مدى';
    }

    // 4. استخراج اسم المتجر أو المستفيد بدقة (بما في ذلك صيغة ل1403* جمعية البر)
    final lines = text.split(RegExp(r'[\r\n]+'));
    for (var line in lines) {
      final trimmedLine = line.trim();
      if (trimmedLine.startsWith('من ') || trimmedLine.startsWith('من:')) {
        final candidate = trimmedLine.replaceFirst(RegExp(r'^من[:\s]+'), '').trim();
        if (!candidate.startsWith('حساب') && !candidate.startsWith('بطاقة')) {
          desc = candidate;
          break;
        }
      } else if (trimmedLine.startsWith('إلى ') ||
          trimmedLine.startsWith('الى ') ||
          trimmedLine.startsWith('لـ ') ||
          trimmedLine.startsWith('لـ:') ||
          trimmedLine.startsWith('المستفيد')) {
        desc = trimmedLine.replaceFirst(RegExp(r'^(?:إلى|الى|لـ|المستفيد)[:\s]+'), '').trim();
        break;
      } else if (RegExp(r'^ل\d{4}\*+\s+').hasMatch(trimmedLine)) {
        // مثال: ل1403* جمعية البر بالأحساء
        desc = trimmedLine.replaceFirst(RegExp(r'^ل\d{4}\*+\s+'), '').trim();
        break;
      } else if (trimmedLine.startsWith('لدى ') || trimmedLine.startsWith('لدى:')) {
        desc = trimmedLine.replaceFirst(RegExp(r'^لدى[:\s]+'), '').trim();
        break;
      }
    }

    if (desc.isEmpty) {
      final transferToAccMatch = RegExp(r'(?:^|\s)ل\d{4}\*+\s+([^\n\r]+)').firstMatch(text);
      if (transferToAccMatch != null) {
        desc = transferToAccMatch.group(1)?.trim() ?? '';
      }
    }

    if (desc.isEmpty) {
      final descMatch = RegExp(
        r'(?:^|\s)(?:لدى|إلى|الى|لـ|المستفيد)\s*[:\-]?\s*([^\n\r\*]+)',
      ).firstMatch(text);
      if (descMatch != null) {
        desc = descMatch.group(1)?.trim() ?? '';
      }
    }

    if (desc.isEmpty && mType == 'دخل') {
      final fromMatch = RegExp(r'(?:^|\s)من\s+([^\n\r\*]+)').firstMatch(text);
      if (fromMatch != null) {
        final cand = fromMatch.group(1)?.trim() ?? '';
        if (!cand.startsWith('حساب') && !cand.startsWith('بطاقة')) {
          desc = cand;
        }
      }
    }

    desc = desc
        .replaceAll(
          RegExp(
            r'(?:\d{4}\*|\*\d{4}|\*|SAR|ر\.س|في\s+\d|بتاريخ|الساعة|إئتمانية|ائتمانية|مدى|مبلغ\s+\d|الرصيد|الصرف المتبقي).*',
            caseSensitive: false,
          ),
          '',
        )
        .trim();

    if (desc.isEmpty) {
      if (isRefundOrCashback) {
        desc = (text.contains('استرجاع نقدي') || text.contains('كاش باك') || lowerText.contains('cashback'))
            ? 'استرجاع نقدي (كاش باك)'
            : 'استرداد / عكس عملية';
      } else if (text.contains('حوالة صادرة')) {
        desc = 'حوالة صادرة';
      } else if (text.contains('حوالة واردة')) {
        desc = 'حوالة واردة';
      } else if (text.contains('سداد')) {
        desc = 'سداد فاتورة';
      }
    }

    // 5. استخراج آخر 4 أرقام للبطاقة والحساب بشكل مستقل
    final cardExplicit = RegExp(r'(?:بطاقة|إئتمانية|ائتمانية|Card)\s*(?:\*+|\d*\*+)?([0-9]{4})', caseSensitive: false).firstMatch(text);
    final accExplicit = RegExp(r'(?:حساب|Account|من\s*حساب)\s*(?:\*+|\d*\*+)?([0-9]{4})', caseSensitive: false).firstMatch(text);

    if (cardExplicit != null) {
      cardLast4 = cardExplicit.group(1);
    }
    if (accExplicit != null) {
      accountLast4 = accExplicit.group(1);
    }

    if (cardLast4 == null && accountLast4 == null) {
      final genericMatch1 = RegExp(r'(?:\*+)([0-9]{4})').firstMatch(text);
      final genericMatch2 = RegExp(r'(?<!ل)([0-9]{4})(?:\*+)').firstMatch(text);
      final genericDigits = genericMatch1?.group(1) ?? genericMatch2?.group(1);
      if (genericDigits != null) {
        if (pMethod == 'حوالة بنكية') {
          accountLast4 = genericDigits;
        } else {
          cardLast4 = genericDigits;
        }
      }
    }

    return ParsedBankResult(
      amount: amount,
      description: desc,
      movementType: mType,
      paymentMethod: pMethod,
      cardLast4: cardLast4,
      accountLast4: accountLast4,
      bankHint: bankHint,
      rawSnippet: text.length > 80 ? '${text.substring(0, 80)}...' : text,
    );
  }
}

// -------------------------------------------------------------
// بوابة الدخول وفحص البصمة
// -------------------------------------------------------------
class AuthGatekeeper extends StatefulWidget {
  const AuthGatekeeper({super.key});

  @override
  State<AuthGatekeeper> createState() => _AuthGatekeeperState();
}

class _AuthGatekeeperState extends State<AuthGatekeeper> {
  @override
  void initState() {
    super.initState();
    _routeUser();
  }

  Future<void> _routeUser() async {
    final prefs = await SharedPreferences.getInstance();
    final bool bioEnabled = prefs.getBool('bio_enabled') ?? false;
    final String? savedUser = prefs.getString('saved_user');
    final String? savedPass = prefs.getString('saved_pass');

    if (!mounted) return;

    if (bioEnabled && savedUser != null && savedPass != null) {
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(
          builder: (context) => BiometricPromptScreen(
            username: savedUser,
            password: savedPass,
          ),
        ),
      );
    } else {
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(builder: (context) => const FullLoginScreen()),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return const Scaffold(
      body: Center(
        child: CircularProgressIndicator(color: Color(0xFF0F4C81)),
      ),
    );
  }
}

// -------------------------------------------------------------
// 1. شاشة تسجيل الدخول الأولى
// -------------------------------------------------------------
class FullLoginScreen extends StatefulWidget {
  const FullLoginScreen({super.key});

  @override
  State<FullLoginScreen> createState() => _FullLoginScreenState();
}

class _FullLoginScreenState extends State<FullLoginScreen> {
  final _userController = TextEditingController();
  final _passwordController = TextEditingController();
  bool _enableBiometrics = true;
  bool _isLoading = false;
  String _errorMsg = '';

  Future<void> _performLogin() async {
    final username = _userController.text.trim();
    final password = _passwordController.text.trim();

    if (username.isEmpty || password.isEmpty) {
      setState(() => _errorMsg = 'يرجى إدخال اسم المستخدم وكلمة المرور');
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMsg = '';
    });

    try {
      final uri = Uri.parse(kBackendUrl).replace(queryParameters: {
        'action': 'login',
        'username': username,
        'password': password,
      });

      final res = await http.get(uri).timeout(const Duration(seconds: 10));
      final data = json.decode(res.body);

      if (data['ok'] == true) {
        final prefs = await SharedPreferences.getInstance();
        if (_enableBiometrics) {
          await prefs.setBool('bio_enabled', true);
          await prefs.setString('saved_user', username);
          await prefs.setString('saved_pass', password);
        } else {
          await prefs.remove('bio_enabled');
          await prefs.remove('saved_user');
          await prefs.remove('saved_pass');
        }

        if (!mounted) return;
        Navigator.of(context).pushReplacement(
          MaterialPageRoute(
            builder: (context) => MainDashboard(currentUser: data['data'] ?? {'username': username}),
          ),
        );
      } else {
        setState(() => _errorMsg = data['error'] ?? 'بيانات الدخول غير صحيحة');
      }
    } catch (e) {
      setState(() => _errorMsg = 'تعذر الاتصال بالخادم. تحقق من الإنترنت.');
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 26, vertical: 20),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(20),
                  child: Image.asset('assets/app_icon.png', height: 80, width: 80, fit: BoxFit.cover),
                ),
                const SizedBox(height: 10),
                const Text(
                  'إبحار',
                  style: TextStyle(fontSize: 28, fontWeight: FontWeight.bold, color: Color(0xFF0F4C81)),
                ),
                const SizedBox(height: 4),
                const Text('منظومة الإدارة والمحاسبة الذكية', style: TextStyle(fontSize: 13, color: Colors.black54, fontWeight: FontWeight.w500)),
                const SizedBox(height: 28),

                if (_errorMsg.isNotEmpty) ...[
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(color: Colors.red.shade50, borderRadius: BorderRadius.circular(8)),
                    child: Text(_errorMsg, style: const TextStyle(fontSize: 12, color: Colors.red, fontWeight: FontWeight.bold), textAlign: TextAlign.center),
                  ),
                  const SizedBox(height: 14),
                ],

                TextField(
                  controller: _userController,
                  style: const TextStyle(color: Colors.black87),
                  decoration: InputDecoration(
                    prefixIcon: const Icon(Icons.person, color: Color(0xFF0F4C81)),
                    labelText: 'اسم المستخدم',
                    filled: true,
                    fillColor: const Color(0xFFF4F6F9),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                  ),
                ),
                const SizedBox(height: 12),

                TextField(
                  controller: _passwordController,
                  obscureText: true,
                  style: const TextStyle(color: Colors.black87),
                  decoration: InputDecoration(
                    prefixIcon: const Icon(Icons.lock, color: Color(0xFF0F4C81)),
                    labelText: 'كلمة المرور',
                    filled: true,
                    fillColor: const Color(0xFFF4F6F9),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                  ),
                ),
                const SizedBox(height: 10),

                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: _enableBiometrics,
                  activeColor: const Color(0xFF0F4C81),
                  title: const Text('تفعيل الدخول السريع بالبصمة لاحقاً', style: TextStyle(fontSize: 13, color: Colors.black87)),
                  controlAffinity: ListTileControlAffinity.leading,
                  onChanged: (val) => setState(() => _enableBiometrics = val ?? true),
                ),
                const SizedBox(height: 16),

                SizedBox(
                  width: double.infinity,
                  height: 48,
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF0F4C81),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                    ),
                    onPressed: _isLoading ? null : _performLogin,
                    child: _isLoading
                        ? const CircularProgressIndicator(color: Colors.white)
                        : const Text('تسجيل الدخول والتحقق', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Colors.white)),
                  ),
                ),
                const SizedBox(height: 35),
                const Text(
                  'المالك/ فضل بن عباس القديحي',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: Color(0xFF0F4C81), letterSpacing: 0.2),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// -------------------------------------------------------------
// 2. شاشة الدخول بالبصمة
// -------------------------------------------------------------
class BiometricPromptScreen extends StatefulWidget {
  final String username;
  final String password;

  const BiometricPromptScreen({super.key, required this.username, required this.password});

  @override
  State<BiometricPromptScreen> createState() => _BiometricPromptScreenState();
}

class _BiometricPromptScreenState extends State<BiometricPromptScreen> {
  final LocalAuthentication _auth = LocalAuthentication();
  bool _isVerifying = false;

  @override
  void initState() {
    super.initState();
    Future.delayed(const Duration(milliseconds: 300), _authenticate);
  }

  Future<void> _authenticate() async {
    try {
      final bool canCheck = await _auth.canCheckBiometrics || await _auth.isDeviceSupported();
      if (!canCheck) {
        _resetToManualLogin();
        return;
      }

      final didAuth = await _auth.authenticate(
        localizedReason: 'المس مستشعر البصمة للمتابعة لحساب ${widget.username}',
        options: const AuthenticationOptions(
          biometricOnly: false,
          stickyAuth: true,
          useErrorDialogs: true,
        ),
      );

      if (didAuth && mounted) {
        _loginToServer();
      }
    } catch (_) {}
  }

  Future<void> _loginToServer() async {
    setState(() => _isVerifying = true);
    try {
      final uri = Uri.parse(kBackendUrl).replace(queryParameters: {
        'action': 'login',
        'username': widget.username,
        'password': widget.password,
      });

      final res = await http.get(uri).timeout(const Duration(seconds: 8));
      final data = json.decode(res.body);

      if (data['ok'] == true && mounted) {
        Navigator.of(context).pushReplacement(
          MaterialPageRoute(
            builder: (context) => MainDashboard(currentUser: data['data'] ?? {'username': widget.username}),
          ),
        );
      } else {
        if (!mounted) return;
        _resetToManualLogin();
      }
    } catch (_) {
      if (!mounted) return;
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(
          builder: (context) => MainDashboard(currentUser: {'username': widget.username, 'display_name': widget.username}),
        ),
      );
    } finally {
      if (mounted) setState(() => _isVerifying = false);
    }
  }

  Future<void> _resetToManualLogin() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('bio_enabled');
    await prefs.remove('saved_user');
    await prefs.remove('saved_pass');
    if (!mounted) return;
    Navigator.of(context).pushReplacement(
      MaterialPageRoute(builder: (context) => const FullLoginScreen()),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 26),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: Image.asset('assets/app_icon.png', height: 70, width: 70, fit: BoxFit.cover),
                ),
                const SizedBox(height: 8),
                const Text('إبحار', style: TextStyle(fontSize: 26, fontWeight: FontWeight.bold, color: Color(0xFF0F4C81))),
                const SizedBox(height: 8),
                Text('مرحباً ${widget.username}', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Colors.black87)),
                const SizedBox(height: 4),
                const Text('الدخول السريع عبر البصمة', style: TextStyle(color: Colors.black54)),
                const SizedBox(height: 28),

                InkWell(
                  onTap: _authenticate,
                  borderRadius: BorderRadius.circular(60),
                  child: Container(
                    padding: const EdgeInsets.all(20),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(color: const Color(0xFF0F4C81), width: 2),
                      color: const Color(0xFF0F4C81).withOpacity(0.06),
                    ),
                    child: _isVerifying
                        ? const CircularProgressIndicator(color: Color(0xFF0F4C81))
                        : const Icon(Icons.fingerprint, size: 65, color: Color(0xFF0F4C81)),
                  ),
                ),
                const SizedBox(height: 14),
                const Text('المس المستشعر لإعادة المحاولة', style: TextStyle(fontSize: 13, color: Colors.black54)),
                const SizedBox(height: 24),

                TextButton.icon(
                  onPressed: _resetToManualLogin,
                  icon: const Icon(Icons.swap_horiz, color: Color(0xFF0F4C81)),
                  label: const Text('تسجيل الدخول باسم مستخدم آخر', style: TextStyle(color: Color(0xFF0F4C81))),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// -------------------------------------------------------------
// 3. الشاشة الرئيسية مع المزامنة التلقائية الصامتة (Background Sync)
// -------------------------------------------------------------
class MainDashboard extends StatefulWidget {
  final Map<String, dynamic> currentUser;
  const MainDashboard({super.key, required this.currentUser});

  @override
  State<MainDashboard> createState() => _MainDashboardState();
}

class _MainDashboardState extends State<MainDashboard> {
  int _currentIndex = 0;
  bool _isLoading = true;
  int _pendingCount = 0;
  bool _isSyncing = false;
  bool _rapidBatchMode = false;
  StreamSubscription<ConnectivityResult>? _connSub;
  Timer? _autoSyncTimer;
  Timer? _debounceSyncTimer;

  List<Map<String, String>> _accountsList = [];
  List<Map<String, dynamic>> _cardsList = [];
  List<Map<String, String>> _categoriesList = [];
  List<Map<String, String>> _tempMapsList = [];
  List<Map<String, dynamic>> _tempSubCategoriesList = [];

  @override
  void initState() {
    super.initState();
    _fetchSystemData();
    _updatePendingCount();
    _setupAutoSync();
  }

  @override
  void dispose() {
    _connSub?.cancel();
    _autoSyncTimer?.cancel();
    _debounceSyncTimer?.cancel();
    super.dispose();
  }

  void _setupAutoSync() {
    _connSub = Connectivity().onConnectivityChanged.listen((result) {
      if (result != ConnectivityResult.none && !_rapidBatchMode) {
        _syncAllPending();
      }
    });

    _autoSyncTimer = Timer.periodic(const Duration(seconds: 15), (_) async {
      if (_rapidBatchMode) return;
      final queue = await OfflineManager.getQueue();
      if (queue.isNotEmpty && !_isSyncing) {
        _syncAllPending();
      }
    });
  }

  void _triggerOptimisticSync() {
    _updatePendingCount();
    if (_rapidBatchMode) return;

    _debounceSyncTimer?.cancel();
    _debounceSyncTimer = Timer(const Duration(seconds: 3), () {
      if (!_rapidBatchMode && !_isSyncing) {
        _syncAllPending();
      }
    });
  }

  Future<void> _updatePendingCount() async {
    final queue = await OfflineManager.getQueue();
    if (mounted) {
      setState(() => _pendingCount = queue.length);
    }
  }

  Future<void> _syncAllPending() async {
    if (_isSyncing) return;
    final queue = await OfflineManager.getQueue();
    if (queue.isEmpty) return;

    setState(() => _isSyncing = true);

    try {
      final uri = Uri.parse(kBackendUrl).replace(queryParameters: {
        'action': 'saveBatchTransactions',
        'payload': json.encode(queue),
      });

      final res = await http.get(uri).timeout(const Duration(seconds: 20));
      final data = json.decode(res.body);

      if (data['ok'] == true) {
        final count = queue.length;
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove(kOfflineQueueKey);

        if (mounted) {
          setState(() {
            _pendingCount = 0;
            _isSyncing = false;
          });

          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              backgroundColor: Colors.teal,
              content: Text(
                count == 1
                    ? 'تمت مزامنة الحركة مع السيرفر بنجاح ✓'
                    : 'تمت مزامنة $count حركات معاً وتوليد التقرير المجمّع بنجاح! 🎉',
              ),
            ),
          );
          _fetchSystemData(silent: true);
        }
      } else {
        throw Exception(data['error']);
      }
    } catch (_) {
      if (mounted) setState(() => _isSyncing = false);
    }
  }

  void _showPendingQueueSheet() async {
    final queue = await OfflineManager.getQueue();
    if (!mounted) return;

    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setSheetState) {
            return Container(
              padding: const EdgeInsets.all(16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'الحركات المجمّعة للرفع (${queue.length})',
                        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16, color: Color(0xFF0F4C81)),
                      ),
                      if (queue.isNotEmpty)
                        ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF0F4C81),
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                          ),
                          icon: _isSyncing
                              ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                              : const Icon(Icons.cloud_upload, size: 18, color: Colors.white),
                          label: const Text('إرسال الكل الآن', style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold)),
                          onPressed: _isSyncing
                              ? null
                              : () async {
                                  Navigator.pop(ctx);
                                  await _syncAllPending();
                                },
                        ),
                    ],
                  ),
                  const Divider(),
                  if (queue.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 24),
                      child: Center(child: Text('لا توجد حركات معلقة. جميع العمليات متزامنة ✓', style: TextStyle(color: Colors.green, fontWeight: FontWeight.bold))),
                    )
                  else
                    Flexible(
                      child: ListView.separated(
                        shrinkWrap: true,
                        itemCount: queue.length,
                        separatorBuilder: (_, __) => const Divider(height: 1),
                        itemBuilder: (context, idx) {
                          final item = queue[idx];
                          return ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: CircleAvatar(
                              backgroundColor: Colors.teal.shade50,
                              child: Text('${idx + 1}', style: const TextStyle(color: Color(0xFF0F4C81), fontWeight: FontWeight.bold, fontSize: 12)),
                            ),
                            title: Text(item['description']?.toString().isNotEmpty == true ? item['description'] : 'بدون بيان', style: const TextStyle(fontWeight: FontWeight.bold)),
                            subtitle: Text('${item['date']} | ${item['type'] ?? 'مصروف'} | ${item['payment_method']}'),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text('${item['amount']} ر.س', style: const TextStyle(fontWeight: FontWeight.bold, color: Colors.red)),
                                IconButton(
                                  icon: const Icon(Icons.delete_outline, color: Colors.red, size: 20),
                                  onPressed: () async {
                                    await OfflineManager.removeAt(idx);
                                    final updated = await OfflineManager.getQueue();
                                    setSheetState(() {
                                      queue.clear();
                                      queue.addAll(updated);
                                    });
                                    _updatePendingCount();
                                  },
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  String _extractName(dynamic obj) {
    if (obj is! Map) return obj.toString();
    return (obj['name'] ?? obj['bank_name'] ?? obj['card_name'] ?? obj['account_name'] ?? obj['الاسم'] ?? obj['اسم الحساب'] ?? '').toString();
  }

  String _extractId(dynamic obj, int fallbackIndex) {
    if (obj is! Map) return 'id_$fallbackIndex';
    final id = obj['id'] ?? obj['account_id'] ?? obj['card_id'] ?? obj['category_id'];
    return (id != null && id.toString().isNotEmpty) ? id.toString() : 'id_$fallbackIndex';
  }

  Future<void> _fetchSystemData({bool silent = false}) async {
    if (!silent) {
      setState(() => _isLoading = true);
    }
    final prefs = await SharedPreferences.getInstance();

    try {
      final res = await http.get(Uri.parse('$kBackendUrl?action=getInitialData')).timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (data['ok'] == true && data['data'] != null) {
          await prefs.setString('cached_initial_data', res.body);
          _parseAndPopulateData(data['data']);
          return;
        }
      }
    } catch (_) {
      final cachedStr = prefs.getString('cached_initial_data');
      if (cachedStr != null) {
        final data = json.decode(cachedStr);
        _parseAndPopulateData(data['data']);
        return;
      }
    } finally {
      if (mounted && !silent) setState(() => _isLoading = false);
    }
  }

  void _parseAndPopulateData(Map<String, dynamic> raw) {
    final rawAccounts = (raw['accounts'] as List?) ?? [];
    final rawCards = (raw['cards'] as List?) ?? [];
    final rawCategories = (raw['categories'] as List?) ?? [];
    final rawTempMaps = (raw['tempMaps'] as List?) ?? [];
    final rawTempSub = (raw['tempSubCategories'] as List?) ?? [];

    final parsedAccounts = <Map<String, String>>[];
    for (int i = 0; i < rawAccounts.length; i++) {
      final name = _extractName(rawAccounts[i]);
      if (name.isNotEmpty) parsedAccounts.add({'id': _extractId(rawAccounts[i], i), 'name': name});
    }

    final parsedCards = <Map<String, dynamic>>[];
    for (int i = 0; i < rawCards.length; i++) {
      final name = _extractName(rawCards[i]);
      final last4 = (rawCards[i]['last4'] ?? '').toString();
      final displayName = last4.isNotEmpty ? '$name (...$last4)' : name;
      final accId = (rawCards[i]['account_id'] ?? '').toString();
      if (name.isNotEmpty) parsedCards.add({'id': _extractId(rawCards[i], i), 'name': displayName, 'account_id': accId, 'last4': last4});
    }

    final parsedCategories = <Map<String, String>>[];
    for (int i = 0; i < rawCategories.length; i++) {
      final name = _extractName(rawCategories[i]);
      if (name.isNotEmpty) parsedCategories.add({'id': _extractId(rawCategories[i], i), 'name': name});
    }

    final parsedTempMaps = <Map<String, String>>[];
    for (int i = 0; i < rawTempMaps.length; i++) {
      final name = _extractName(rawTempMaps[i]);
      if (name.isNotEmpty) parsedTempMaps.add({'id': _extractId(rawTempMaps[i], i), 'name': name});
    }

    final parsedTempSub = <Map<String, dynamic>>[];
    for (int i = 0; i < rawTempSub.length; i++) {
      final name = _extractName(rawTempSub[i]);
      final mapId = (rawTempSub[i]['map_id'] ?? rawTempSub[i]['temp_map_id'] ?? '').toString();
      if (name.isNotEmpty) parsedTempSub.add({'id': _extractId(rawTempSub[i], i), 'name': name, 'map_id': mapId});
    }

    if (!mounted) return;
    setState(() {
      _accountsList = parsedAccounts;
      _cardsList = parsedCards;
      _categoriesList = parsedCategories;
      _tempMapsList = parsedTempMaps;
      _tempSubCategoriesList = parsedTempSub;
      _isLoading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final userName = widget.currentUser['display_name'] ?? widget.currentUser['username'] ?? 'المستخدم';

    return Scaffold(
      appBar: AppBar(
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: Image.asset('assets/app_icon.png', height: 26, width: 26, fit: BoxFit.cover),
            ),
            const SizedBox(width: 8),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('إبحار', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                Text(_currentIndex == 0 ? 'تسجيل حركة' : 'تحويل بنكي', style: const TextStyle(fontSize: 10, color: Colors.white70)),
              ],
            ),
          ],
        ),
        centerTitle: false,
        actions: [
          if (_isSyncing)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 8),
              child: Center(
                child: SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2, color: Colors.amberAccent),
                ),
              ),
            ),
          Stack(
            alignment: Alignment.center,
            children: [
              IconButton(
                icon: Icon(
                  _pendingCount > 0 ? Icons.cloud_upload : Icons.cloud_done,
                  color: _pendingCount > 0 ? Colors.amberAccent : Colors.white70,
                ),
                tooltip: 'الحركات المجمّعة للرفع',
                onPressed: _showPendingQueueSheet,
              ),
              if (_pendingCount > 0)
                Positioned(
                  top: 8,
                  right: 8,
                  child: Container(
                    padding: const EdgeInsets.all(4),
                    decoration: const BoxDecoration(color: Colors.red, shape: BoxShape.circle),
                    constraints: const BoxConstraints(minWidth: 16, minHeight: 16),
                    child: Text(
                      '$_pendingCount',
                      style: const TextStyle(color: Colors.white, fontSize: 9, fontWeight: FontWeight.bold),
                      textAlign: TextAlign.center,
                    ),
                  ),
                ),
            ],
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'تحديث البيانات',
            onPressed: () {
              _fetchSystemData();
              _updatePendingCount();
            },
          ),
          IconButton(
            icon: const Icon(Icons.logout),
            tooltip: 'تسجيل الخروج',
            onPressed: () async {
              final prefs = await SharedPreferences.getInstance();
              await prefs.remove('bio_enabled');
              await prefs.remove('saved_user');
              await prefs.remove('saved_pass');
              if (!mounted) return;
              Navigator.of(context).pushReplacement(
                MaterialPageRoute(builder: (context) => const FullLoginScreen()),
              );
            },
          ),
        ],
      ),
      body: _isLoading
          ? const Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  CircularProgressIndicator(color: Color(0xFF0F4C81)),
                  SizedBox(height: 14),
                  Text('جاري تحميل البيانات...', style: TextStyle(color: Colors.black54)),
                ],
              ),
            )
          : Column(
              children: [
                if (_pendingCount > 0)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                    color: _rapidBatchMode ? Colors.teal.shade50 : Colors.amber.shade100,
                    child: Row(
                      children: [
                        Icon(
                          _rapidBatchMode ? Icons.layers : Icons.sync,
                          size: 18,
                          color: _rapidBatchMode ? Colors.teal.shade800 : Colors.orange.shade900,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: InkWell(
                            onTap: _showPendingQueueSheet,
                            child: Text(
                              _rapidBatchMode
                                  ? 'تم تجميع $_pendingCount حركات (اضغط للمراجعة أو الإرسال)'
                                  : (_isSyncing
                                      ? 'جاري مزامنة $_pendingCount حركات في الخلفية...'
                                      : 'لديك $_pendingCount حركات جاهزة للإرسال'),
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                                color: _rapidBatchMode ? Colors.teal.shade900 : Colors.brown,
                              ),
                            ),
                          ),
                        ),
                        ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF0F4C81),
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                            minimumSize: const Size(0, 30),
                          ),
                          icon: const Icon(Icons.send, size: 14, color: Colors.white),
                          label: Text('إرسال ($_pendingCount)', style: const TextStyle(fontSize: 11, color: Colors.white, fontWeight: FontWeight.bold)),
                          onPressed: _isSyncing ? null : _syncAllPending,
                        ),
                      ],
                    ),
                  ),
                Expanded(
                  child: IndexedStack(
                    index: _currentIndex,
                    children: [
                      TransactionEntryScreen(
                        currentUser: userName,
                        accounts: _accountsList,
                        cards: _cardsList,
                        categories: _categoriesList,
                        tempMaps: _tempMapsList,
                        tempSubCategories: _tempSubCategoriesList,
                        rapidBatchMode: _rapidBatchMode,
                        onToggleRapidMode: (val) {
                          setState(() => _rapidBatchMode = val);
                          if (!val && _pendingCount > 0) {
                            _syncAllPending();
                          }
                        },
                        onQueued: _triggerOptimisticSync,
                        onBatchQueued: () async {
                          await _updatePendingCount();
                          if (!_rapidBatchMode) {
                            _syncAllPending();
                          }
                        },
                      ),
                      BankTransferScreen(
                        currentUser: userName,
                        accounts: _accountsList,
                        onSuccess: () => _fetchSystemData(silent: true),
                      ),
                    ],
                  ),
                ),
              ],
            ),
      bottomNavigationBar: BottomNavigationBar(
        currentIndex: _currentIndex,
        onTap: (index) => setState(() => _currentIndex = index),
        backgroundColor: Colors.white,
        selectedItemColor: const Color(0xFF0F4C81),
        unselectedItemColor: Colors.black45,
        elevation: 8,
        items: const [
          BottomNavigationBarItem(icon: Icon(Icons.receipt_long), label: 'تسجيل حركة'),
          BottomNavigationBarItem(icon: Icon(Icons.swap_horiz), label: 'تحويل بنكي'),
        ],
      ),
    );
  }
}

// -------------------------------------------------------------
// نموذج عنصر في شاشة المعاينة المتعددة (يدعم الخريطة المؤقتة + البطاقة/الحساب)
// -------------------------------------------------------------
class _BulkDraftItem {
  bool selected;
  double amount;
  String description;
  String movementType;
  String paymentMethod;
  String? accountId;
  String? cardId;
  String? categoryId;
  String? tempMapId;
  String? tempSubcatId;

  _BulkDraftItem({
    this.selected = true,
    required this.amount,
    required this.description,
    required this.movementType,
    required this.paymentMethod,
    this.accountId,
    this.cardId,
    this.categoryId,
    this.tempMapId,
    this.tempSubcatId,
  });
}

// -------------------------------------------------------------
// 4. شاشة تسجيل حركة (الإدخال السريع + اللصق المتعدد + المزامنة الفورية)
// -------------------------------------------------------------
class TransactionEntryScreen extends StatefulWidget {
  final String currentUser;
  final List<Map<String, String>> accounts;
  final List<Map<String, dynamic>> cards;
  final List<Map<String, String>> categories;
  final List<Map<String, String>> tempMaps;
  final List<Map<String, dynamic>> tempSubCategories;
  final bool rapidBatchMode;
  final ValueChanged<bool> onToggleRapidMode;
  final VoidCallback onQueued;
  final Future<void> Function() onBatchQueued;

  const TransactionEntryScreen({
    super.key,
    required this.currentUser,
    required this.accounts,
    required this.cards,
    required this.categories,
    required this.tempMaps,
    required this.tempSubCategories,
    required this.rapidBatchMode,
    required this.onToggleRapidMode,
    required this.onQueued,
    required this.onBatchQueued,
  });

  @override
  State<TransactionEntryScreen> createState() => _TransactionEntryScreenState();
}

class _TransactionEntryScreenState extends State<TransactionEntryScreen> {
  final _amountController = TextEditingController();
  final _notesController = TextEditingController();
  DateTime _selectedDate = DateTime.now();

  String _movementType = 'مصروف'; // 'مصروف' | 'دخل' | 'دين_على_الغير' | 'استرداد_بطاقة'
  String _paymentMethod = 'بطاقة مدى';
  String? _selectedTempMapId;
  String? _selectedCategoryId;
  String? _selectedAccountId;
  String? _selectedCardId;

  final List<Map<String, String>> _movementTypes = [
    {'value': 'مصروف', 'label': 'مصروف'},
    {'value': 'دخل', 'label': 'دخل'},
    {'value': 'دين_على_الغير', 'label': 'دين / ذمة'},
    {'value': 'استرداد_بطاقة', 'label': 'استرداد / كاش باك'},
  ];
  final List<String> _paymentMethods = ['بطاقة مدى', 'بطاقة ائتمانية', 'حوالة بنكية', 'نقدي (كاش)'];

  InputDecoration _fieldStyle(String label) {
    return InputDecoration(
      labelText: label,
      labelStyle: const TextStyle(fontSize: 13, color: Color(0xFF0F4C81), fontWeight: FontWeight.bold),
      filled: true,
      fillColor: Colors.white,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: Color(0xFFCBD5E1))),
      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: Color(0xFFCBD5E1))),
    );
  }

  List<Map<String, String>> _getFilteredCategoriesForMap(String? mapId) {
    if (mapId != null && mapId.isNotEmpty) {
      final filteredSub = widget.tempSubCategories
          .where((sub) => sub['map_id'].toString() == mapId)
          .map((sub) => {'id': sub['id'].toString(), 'name': sub['name'].toString()})
          .toList();

      if (filteredSub.isNotEmpty) return filteredSub;
    }
    return widget.categories;
  }

  List<Map<String, String>> _getFilteredCategories() {
    return _getFilteredCategoriesForMap(_selectedTempMapId);
  }

  String? _guessCategory(String desc, String fullText) {
    if (desc.isEmpty || widget.categories.isEmpty) return null;
    final descUpper = desc.toUpperCase();
    for (var cat in widget.categories) {
      final catName = (cat['name'] ?? '').toUpperCase();
      if ((descUpper.contains('GRO') || descUpper.contains('أسواق') || descUpper.contains('تموينات') || descUpper.contains('بنده') || descUpper.contains('العثيم')) &&
          (catName.contains('معيشة') || catName.contains('تموينات') || catName.contains('فضل'))) {
        return cat['id'];
      } else if ((descUpper.contains('GAS') || descUpper.contains('محطة') || descUpper.contains('وقود') || descUpper.contains('الدريس') || descUpper.contains('ساسكو')) &&
          (catName.contains('سيارة') || catName.contains('وقود'))) {
        return cat['id'];
      } else if ((fullText.contains('ايمان') || fullText.contains('بنات')) &&
          (catName.contains('أولاد') || catName.contains('اولاد') || catName.contains('بنات'))) {
        return cat['id'];
      }
    }
    return null;
  }

  Map<String, String?> _resolveAccountAndCard(ParsedBankResult result) {
    String? cardId;
    String? accId;
    String resolvedMethod = result.paymentMethod;
    bool cardMatched = false;

    if (result.cardLast4 != null && widget.cards.isNotEmpty) {
      final foundCard = widget.cards.firstWhere(
        (c) => c['last4'].toString().trim() == result.cardLast4!.trim() ||
               c['name'].toString().contains(result.cardLast4!),
        orElse: () => {},
      );

      if (foundCard.isNotEmpty) {
        cardMatched = true;
        cardId = foundCard['id'].toString();
        if (foundCard['account_id'] != null && foundCard['account_id'].toString().isNotEmpty) {
          accId = foundCard['account_id'].toString();
        }
        if (foundCard['name'].toString().contains('ائتمانية') ||
            foundCard['name'].toString().contains('فيزا') ||
            foundCard['name'].toString().contains('كاش باك')) {
          resolvedMethod = 'بطاقة ائتمانية';
        }
      }
    }

    if (!cardMatched && (resolvedMethod == 'بطاقة ائتمانية' || result.movementType == 'استرداد_بطاقة') && widget.cards.isNotEmpty) {
      final creditCard = widget.cards.firstWhere(
        (c) => c['name'].toString().contains('ائتمانية') ||
               c['name'].toString().contains('فيزا') ||
               c['name'].toString().contains('كاش باك') ||
               c['name'].toString().contains('بلاتينية'),
        orElse: () => widget.cards.first,
      );
      cardId = creditCard['id'].toString();
      if (creditCard['account_id'] != null && creditCard['account_id'].toString().isNotEmpty) {
        accId = creditCard['account_id'].toString();
      }
    } else if (!cardMatched && resolvedMethod == 'حوالة بنكية') {
      cardId = '';
    }

    if (result.accountLast4 != null && widget.accounts.isNotEmpty) {
      final foundAcc = widget.accounts.firstWhere(
        (a) => a['name'].toString().contains(result.accountLast4!),
        orElse: () => {},
      );
      if (foundAcc.isNotEmpty) {
        accId = foundAcc['id'];
      }
    }

    if (accId == null && result.bankHint != null && widget.accounts.isNotEmpty) {
      final foundBankAcc = widget.accounts.firstWhere(
        (a) => a['name'].toString().contains(result.bankHint!),
        orElse: () => {},
      );
      if (foundBankAcc.isNotEmpty) {
        accId = foundBankAcc['id'];
      }
    }

    if ((accId == null || accId.isEmpty) && widget.accounts.isNotEmpty) {
      final defaultAcc = widget.accounts.firstWhere(
        (a) => a['name'].toString().contains('الإنماء') || a['name'].toString().contains('الانماء'),
        orElse: () => widget.accounts.first,
      );
      accId = defaultAcc['id'];
    }

    return {
      'accountId': accId,
      'cardId': cardId,
      'paymentMethod': resolvedMethod,
    };
  }

  void _applyPastedSms(String text) {
    if (text.trim().isEmpty) return;

    final multiResults = BankSmsGovernanceParser.parseBatch(text);
    if (multiResults.length > 1) {
      _openBulkSmsModal(multiResults, text);
      return;
    }

    final result = BankSmsGovernanceParser.parse(text);
    final resolved = _resolveAccountAndCard(result);

    String? matchedCategory;
    if (_movementType != 'دين_على_الغير' && result.movementType != 'استرداد_بطاقة') {
      matchedCategory = _guessCategory(result.description, text);
    }

    setState(() {
      if (result.amount != null) {
        _amountController.text = result.amount.toString();
      }
      if (result.description.isNotEmpty) {
        _notesController.text = result.description;
      }

      if (_movementType != 'دين_على_الغير') {
        _movementType = result.movementType;
      }
      _paymentMethod = resolved['paymentMethod'] ?? result.paymentMethod;
      _selectedCardId = resolved['cardId'];
      _selectedAccountId = resolved['accountId'];

      if (_movementType == 'دين_على_الغير' || _movementType == 'استرداد_بطاقة') {
        _selectedCategoryId = null;
        _selectedTempMapId = null;
      } else if (matchedCategory != null) {
        _selectedCategoryId = matchedCategory;
      }
    });

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 2),
        backgroundColor: _movementType == 'استرداد_بطاقة' ? Colors.green.shade700 : Colors.teal,
        content: Text(
          result.amount != null
              ? 'تم استخراج: ${result.amount} ر.س | ${result.description}'
              : 'تم استخراج وتعبئة الخانات المكتشفة.',
        ),
      ),
    );
  }

  /// نافذة المعاينة والاعتماد السريع للرسائل المتعددة (تدعم الخرائط المؤقتة + البطاقة والبنك)
  void _openBulkSmsModal(List<ParsedBankResult> parsedList, String fullRawText) {
    final segments = BankSmsGovernanceParser.splitMultipleSms(fullRawText);
    final drafts = <_BulkDraftItem>[];

    for (int i = 0; i < parsedList.length; i++) {
      final res = parsedList[i];
      final segText = i < segments.length ? segments[i] : res.rawSnippet;
      final resolved = _resolveAccountAndCard(res);
      final bypassBudget = (res.movementType == 'استرداد_بطاقة');
      final catId = bypassBudget ? null : _guessCategory(res.description, segText);

      drafts.add(_BulkDraftItem(
        selected: true,
        amount: res.amount ?? 0.0,
        description: res.description,
        movementType: res.movementType,
        paymentMethod: resolved['paymentMethod'] ?? res.paymentMethod,
        accountId: resolved['accountId'],
        cardId: resolved['cardId'] ?? '',
        categoryId: catId,
        tempMapId: null,
        tempSubcatId: null,
      ));
    }

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFFF4F6F9),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setModalState) {
            final selectedCount = drafts.where((d) => d.selected).length;
            final totalSelectedAmt = drafts.where((d) => d.selected).fold<double>(0, (sum, d) => sum + d.amount);

            return DraggableScrollableSheet(
              initialChildSize: 0.88,
              minChildSize: 0.5,
              maxChildSize: 0.96,
              expand: false,
              builder: (_, scrollController) {
                return Column(
                  children: [
                    Container(
                      padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
                      decoration: const BoxDecoration(
                        color: Color(0xFF0F4C81),
                        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.auto_awesome, color: Colors.amberAccent, size: 22),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'تم اكتشاف ${drafts.length} عمليات بنكية دفعة واحدة!',
                                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 15),
                                ),
                                Text(
                                  'المحدد: $selectedCount عمليات | الإجمالي: ${totalSelectedAmt.toStringAsFixed(2)} ر.س',
                                  style: const TextStyle(color: Colors.white70, fontSize: 11.5),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.close, color: Colors.white),
                            onPressed: () => Navigator.pop(ctx),
                          ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: ListView.builder(
                        controller: scrollController,
                        padding: const EdgeInsets.all(10),
                        itemCount: drafts.length,
                        itemBuilder: (context, idx) {
                          final item = drafts[idx];
                          final isRefund = item.movementType == 'استرداد_بطاقة';
                          final isIncome = item.movementType == 'دخل';
                          final isDebt = item.movementType == 'دين_على_الغير';
                          final subCategoriesForSelectedMap = _getFilteredCategoriesForMap(item.tempMapId);

                          return Card(
                            margin: const EdgeInsets.only(bottom: 10),
                            elevation: 1.5,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                              side: BorderSide(
                                color: item.selected ? const Color(0xFF0F4C81).withOpacity(0.45) : Colors.grey.shade300,
                              ),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(10),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  // الصف 1: التحديد + البيان + المبلغ
                                  Row(
                                    children: [
                                      SizedBox(
                                        width: 32,
                                        height: 32,
                                        child: Checkbox(
                                          value: item.selected,
                                          activeColor: const Color(0xFF0F4C81),
                                          onChanged: (v) => setModalState(() => item.selected = v ?? true),
                                        ),
                                      ),
                                      Expanded(
                                        child: TextFormField(
                                          initialValue: item.description,
                                          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Colors.black87),
                                          decoration: const InputDecoration(
                                            isDense: true,
                                            labelText: 'البيان / المتجر',
                                            border: OutlineInputBorder(),
                                            contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 7),
                                          ),
                                          onChanged: (val) => item.description = val,
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                                        decoration: BoxDecoration(
                                          color: isRefund
                                              ? Colors.green.shade50
                                              : (isIncome ? Colors.teal.shade50 : Colors.red.shade50),
                                          borderRadius: BorderRadius.circular(6),
                                        ),
                                        child: Text(
                                          '${item.amount} ر.س',
                                          style: TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 12.5,
                                            color: isRefund
                                                ? Colors.green.shade800
                                                : (isIncome ? Colors.teal.shade800 : Colors.red.shade800),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 8),

                                  // الصف 2: نوع الحركة + الحساب البنكي / البطاقة (يوضح البنك ورقم البطاقة للجميع بما فيها الكاش باك)
                                  Row(
                                    children: [
                                      Expanded(
                                        flex: 4,
                                        child: DropdownButtonFormField<String>(
                                          value: item.movementType,
                                          isExpanded: true,
                                          decoration: const InputDecoration(
                                            isDense: true,
                                            labelText: 'نوع الحركة',
                                            border: OutlineInputBorder(),
                                            contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 7),
                                          ),
                                          style: const TextStyle(fontSize: 11, color: Colors.black87, fontWeight: FontWeight.bold),
                                          items: _movementTypes
                                              .map((t) => DropdownMenuItem(value: t['value'], child: Text(t['label']!, overflow: TextOverflow.ellipsis)))
                                              .toList(),
                                          onChanged: (val) {
                                            if (val != null) {
                                              setModalState(() {
                                                item.movementType = val;
                                                if (val == 'دين_على_الغير' || val == 'استرداد_بطاقة') {
                                                  item.categoryId = null;
                                                  item.tempMapId = null;
                                                  item.tempSubcatId = null;
                                                }
                                              });
                                            }
                                          },
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Expanded(
                                        flex: 6,
                                        child: DropdownButtonFormField<String>(
                                          value: widget.accounts.any((a) => a['id'] == item.accountId) ? item.accountId : null,
                                          isExpanded: true,
                                          decoration: const InputDecoration(
                                            isDense: true,
                                            labelText: 'الحساب / البنك',
                                            border: OutlineInputBorder(),
                                            contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 7),
                                          ),
                                          style: const TextStyle(fontSize: 11, color: Colors.black87),
                                          items: widget.accounts
                                              .map((a) => DropdownMenuItem(value: a['id'], child: Text(a['name'] ?? '', overflow: TextOverflow.ellipsis)))
                                              .toList(),
                                          onChanged: (val) => setModalState(() => item.accountId = val),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 8),

                                  // الصف 3: البطاقة المستخدمة (تظهر لكل العمليات وخاصة الكاش باك لتحديد رقم البطاقة واسم البنك)
                                  DropdownButtonFormField<String>(
                                    value: (item.cardId != null && (item.cardId == '' || widget.cards.any((c) => c['id'].toString() == item.cardId)))
                                        ? item.cardId
                                        : '',
                                    isExpanded: true,
                                    decoration: InputDecoration(
                                      isDense: true,
                                      labelText: isRefund ? 'البطاقة المسترد إليها المبلغ (البنك والرقم)' : 'البطاقة / الوسيلة',
                                      labelStyle: TextStyle(
                                        fontSize: 11,
                                        color: isRefund ? Colors.green.shade800 : const Color(0xFF0F4C81),
                                        fontWeight: FontWeight.bold,
                                      ),
                                      border: const OutlineInputBorder(),
                                      contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
                                    ),
                                    style: const TextStyle(fontSize: 11.5, color: Colors.black87, fontWeight: FontWeight.bold),
                                    items: [
                                      const DropdownMenuItem<String>(
                                        value: '',
                                        child: Text('بدون بطاقة (حوالة / نقدي)', style: TextStyle(color: Colors.black54, fontWeight: FontWeight.normal)),
                                      ),
                                      ...widget.cards.map((c) => DropdownMenuItem<String>(
                                            value: c['id'].toString(),
                                            child: Text(c['name'] ?? '', overflow: TextOverflow.ellipsis),
                                          )),
                                    ],
                                    onChanged: (val) {
                                      setModalState(() {
                                        item.cardId = val ?? '';
                                        if (val != null && val.isNotEmpty) {
                                          final cardObj = widget.cards.firstWhere((c) => c['id'].toString() == val, orElse: () => {});
                                          if (cardObj.isNotEmpty && (cardObj['account_id'] ?? '').toString().isNotEmpty) {
                                            item.accountId = cardObj['account_id'].toString();
                                          }
                                        }
                                      });
                                    },
                                  ),

                                  // الصف 4: الخريطة المؤقتة + البند الرئيسي/التابع (للمصروف والدخل)
                                  if (!isDebt && !isRefund) ...[
                                    const SizedBox(height: 8),
                                    Row(
                                      children: [
                                        if (widget.tempMaps.isNotEmpty) ...[
                                          Expanded(
                                            flex: 5,
                                            child: DropdownButtonFormField<String?>(
                                              value: (item.tempMapId != null && widget.tempMaps.any((m) => m['id'] == item.tempMapId))
                                                  ? item.tempMapId
                                                  : null,
                                              isExpanded: true,
                                              decoration: const InputDecoration(
                                                isDense: true,
                                                labelText: 'الخريطة المؤقتة',
                                                border: OutlineInputBorder(),
                                                contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 7),
                                              ),
                                              style: const TextStyle(fontSize: 11, color: Colors.black87),
                                              items: [
                                                const DropdownMenuItem<String?>(
                                                  value: null,
                                                  child: Text('عامة (بدون مؤقتة)', overflow: TextOverflow.ellipsis, style: TextStyle(color: Colors.teal, fontWeight: FontWeight.bold)),
                                                ),
                                                ...widget.tempMaps.map((m) => DropdownMenuItem<String?>(
                                                      value: m['id'],
                                                      child: Text(m['name'] ?? '', overflow: TextOverflow.ellipsis),
                                                    )),
                                              ],
                                              onChanged: (val) {
                                                setModalState(() {
                                                  item.tempMapId = val;
                                                  item.categoryId = null;
                                                  item.tempSubcatId = null;
                                                });
                                              },
                                            ),
                                          ),
                                          const SizedBox(width: 6),
                                        ],
                                        Expanded(
                                          flex: 5,
                                          child: DropdownButtonFormField<String>(
                                            value: subCategoriesForSelectedMap.any((c) => c['id'] == item.categoryId) ? item.categoryId : null,
                                            isExpanded: true,
                                            decoration: InputDecoration(
                                              isDense: true,
                                              labelText: item.tempMapId != null ? 'البند التابع للمؤقتة' : 'البند الرئيسي',
                                              border: const OutlineInputBorder(),
                                              contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
                                            ),
                                            hint: const Text('اختر البند...', style: TextStyle(fontSize: 11)),
                                            style: const TextStyle(fontSize: 11, color: Colors.black87),
                                            items: subCategoriesForSelectedMap
                                                .map((c) => DropdownMenuItem(value: c['id'], child: Text(c['name'] ?? '', overflow: TextOverflow.ellipsis)))
                                                .toList(),
                                            onChanged: (val) {
                                              setModalState(() {
                                                item.categoryId = val;
                                                if (item.tempMapId != null) {
                                                  item.tempSubcatId = val;
                                                }
                                              });
                                            },
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.all(14),
                      decoration: const BoxDecoration(
                        color: Colors.white,
                        boxShadow: [BoxShadow(color: Colors.black12, blurRadius: 4, offset: Offset(0, -2))],
                      ),
                      child: SafeArea(
                        top: false,
                        child: SizedBox(
                          width: double.infinity,
                          height: 46,
                          child: ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: Colors.teal.shade700,
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                            ),
                            icon: const Icon(Icons.done_all, color: Colors.white),
                            label: Text(
                              'اعتماد وحفظ ($selectedCount) عمليات دفعة واحدة',
                              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 15),
                            ),
                            onPressed: selectedCount == 0
                                ? null
                                : () async {
                                    final dateStr = DateFormat('yyyy-MM-dd').format(_selectedDate);
                                    final payloads = <Map<String, dynamic>>[];

                                    for (final d in drafts.where((e) => e.selected && e.amount > 0)) {
                                      final bypass = (d.movementType == 'دين_على_الغير' || d.movementType == 'استرداد_بطاقة');
                                      final hasTempMap = (d.tempMapId != null && d.tempMapId!.isNotEmpty);
                                      payloads.add({
                                        "date": dateStr,
                                        "amount": d.amount,
                                        "type": d.movementType,
                                        "payment_method": (d.cardId != null && d.cardId!.isNotEmpty)
                                            ? (d.paymentMethod == 'حوالة بنكية' ? 'بطاقة ائتمانية' : d.paymentMethod)
                                            : d.paymentMethod,
                                        "account_id": d.accountId ?? (widget.accounts.isNotEmpty ? widget.accounts.first['id'] : ""),
                                        "card_id": d.cardId ?? "",
                                        "description": d.description.trim(),
                                        "category_id": bypass ? "" : (!hasTempMap ? (d.categoryId ?? "") : ""),
                                        "temp_map_id": bypass ? "" : (d.tempMapId ?? ""),
                                        "temp_subcat_id": bypass ? "" : (hasTempMap ? (d.categoryId ?? "") : ""),
                                        "user": "${widget.currentUser} (تطبيق - دفعة)"
                                      });
                                    }

                                    await OfflineManager.enqueueAll(payloads);
                                    if (!mounted) return;
                                    Navigator.pop(ctx);
                                    await widget.onBatchQueued();

                                    if (!mounted) return;
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(
                                        backgroundColor: Colors.teal,
                                        content: Text(
                                          widget.rapidBatchMode
                                              ? 'تمت إضافة ${payloads.length} عمليات إلى قائمة التجميع بنجاح!'
                                              : 'تم اعتماد ${payloads.length} عمليات وجاري إرسالها دفعة واحدة...',
                                        ),
                                      ),
                                    );
                                  },
                          ),
                        ),
                      ),
                    ),
                  ],
                );
              },
            );
          },
        );
      },
    );
  }

  /// حفظ فوري بدون تجميد الشاشة (Optimistic Instant Queue)
  Future<void> _submitDataInstant() async {
    final amt = double.tryParse(_amountController.text);
    if (amt == null || amt <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('يرجى تحديد المبلغ أولاً')));
      return;
    }

    final bool bypassBudget = (_movementType == 'دين_على_الغير' || _movementType == 'استرداد_بطاقة');

    final payload = {
      "date": DateFormat('yyyy-MM-dd').format(_selectedDate),
      "amount": amt,
      "type": _movementType,
      "payment_method": _paymentMethod,
      "account_id": _selectedAccountId ?? (widget.accounts.isNotEmpty ? widget.accounts.first['id'] : ""),
      "card_id": _selectedCardId ?? "",
      "description": _notesController.text.trim(),
      "category_id": bypassBudget ? "" : (_selectedTempMapId == null ? (_selectedCategoryId ?? "") : ""),
      "temp_map_id": bypassBudget ? "" : (_selectedTempMapId ?? ""),
      "temp_subcat_id": bypassBudget ? "" : (_selectedTempMapId != null ? (_selectedCategoryId ?? "") : ""),
      "user": "${widget.currentUser} (تطبيق)"
    };

    await OfflineManager.enqueue(payload);

    setState(() {
      _amountController.clear();
      _notesController.clear();
    });

    widget.onQueued();

    if (!mounted) return;
    ScaffoldMessenger.of(context).clearSnackBars();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(milliseconds: 1400),
        backgroundColor: widget.rapidBatchMode ? const Color(0xFF0F4C81) : Colors.teal,
        content: Text(
          widget.rapidBatchMode
              ? '✓ أُضيفت للتجميع — الصق الرسالة التالية مباشرة!'
              : '✓ حُفظت وجاري إرسالها في الخلفية — جاهز للتالية!',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final currentCategories = _getFilteredCategories();
    final bool isDebt = (_movementType == 'دين_على_الغير');
    final bool isRefund = (_movementType == 'استرداد_بطاقة');

    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            decoration: BoxDecoration(
              color: widget.rapidBatchMode ? const Color(0xFF0F4C81).withOpacity(0.08) : Colors.white,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: widget.rapidBatchMode ? const Color(0xFF0F4C81) : const Color(0xFFCBD5E1),
              ),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.bolt,
                  color: widget.rapidBatchMode ? const Color(0xFF0F4C81) : Colors.amber.shade700,
                  size: 20,
                ),
                const SizedBox(width: 6),
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'وضع التجميع السريع (لصق متتالي)',
                        style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: Color(0xFF0F4C81)),
                      ),
                      Text(
                        'يجمّع الرسائل دون إرسال فوري لترسلها دفعة واحدة',
                        style: TextStyle(fontSize: 10.5, color: Colors.black54),
                      ),
                    ],
                  ),
                ),
                Switch(
                  value: widget.rapidBatchMode,
                  activeColor: const Color(0xFF0F4C81),
                  onChanged: widget.onToggleRapidMode,
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),

          Row(
            children: [
              Expanded(
                flex: 6,
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
                    side: const BorderSide(color: Color(0xFF0F4C81), width: 1.2),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  ),
                  icon: const Icon(Icons.paste, color: Color(0xFF0F4C81), size: 18),
                  label: const Text(
                    'لصق رسالة بنكية',
                    style: TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF0F4C81), fontSize: 12.5),
                  ),
                  onPressed: () async {
                    final data = await Clipboard.getData(Clipboard.kTextPlain);
                    if (data != null && data.text != null) {
                      _applyPastedSms(data.text!);
                    } else {
                      if (!mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('الحافظة فارغة، انسخ نص رسالة البنك أولاً')),
                      );
                    }
                  },
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 5,
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF007A78),
                    padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  ),
                  icon: const Icon(Icons.dynamic_feed, color: Colors.white, size: 18),
                  label: const Text(
                    'لصق دفعة رسائل',
                    style: TextStyle(fontWeight: FontWeight.bold, color: Colors.white, fontSize: 12),
                  ),
                  onPressed: () async {
                    final data = await Clipboard.getData(Clipboard.kTextPlain);
                    if (data == null || data.text == null || data.text!.trim().isEmpty) {
                      if (!mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('انسخ عدة رسائل بنكية معاً أولاً ثم اضغط هنا')),
                      );
                      return;
                    }
                    final results = BankSmsGovernanceParser.parseBatch(data.text!);
                    if (results.isEmpty) {
                      if (!mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('لم يتم العثور على مبالغ بنكية واضحة في النص المنسوخ')),
                      );
                      return;
                    }
                    _openBulkSmsModal(results, data.text!);
                  },
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),

          Row(
            children: [
              Expanded(
                flex: 5,
                child: InkWell(
                  onTap: () async {
                    final picked = await showDatePicker(
                      context: context,
                      initialDate: _selectedDate,
                      firstDate: DateTime(2020),
                      lastDate: DateTime(2035),
                    );
                    if (picked != null) setState(() => _selectedDate = picked);
                  },
                  child: InputDecorator(
                    decoration: _fieldStyle('التاريخ'),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Icon(Icons.calendar_month, size: 20, color: Color(0xFF0F4C81)),
                        Text(DateFormat('yyyy/MM/dd').format(_selectedDate), style: const TextStyle(fontSize: 14, color: Colors.black87, fontWeight: FontWeight.bold)),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                flex: 5,
                child: TextField(
                  controller: _amountController,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Colors.black87),
                  decoration: _fieldStyle('المبلغ (ر.س)'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),

          Row(
            children: [
              Expanded(
                child: DropdownButtonFormField<String>(
                  value: _movementType,
                  isExpanded: true,
                  dropdownColor: Colors.white,
                  style: const TextStyle(color: Colors.black87, fontSize: 13),
                  decoration: _fieldStyle('نوع الحركة'),
                  items: _movementTypes.map((t) {
                    final isDebtOption = (t['value'] == 'دين_على_الغير');
                    final isRefundOption = (t['value'] == 'استرداد_بطاقة');
                    return DropdownMenuItem(
                      value: t['value'],
                      child: Text(
                        t['label']!,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: isRefundOption
                              ? Colors.green.shade800
                              : (isDebtOption ? Colors.blue.shade800 : Colors.black87),
                          fontWeight: (isDebtOption || isRefundOption) ? FontWeight.bold : FontWeight.normal,
                        ),
                      ),
                    );
                  }).toList(),
                  onChanged: (val) {
                    if (val != null) {
                      setState(() {
                        _movementType = val;
                        if (val == 'دين_على_الغير' || val == 'استرداد_بطاقة') {
                          _selectedCategoryId = null;
                          _selectedTempMapId = null;
                          _paymentMethod = 'بطاقة ائتمانية';
                        }
                      });
                    }
                  },
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: DropdownButtonFormField<String>(
                  value: _paymentMethod,
                  isExpanded: true,
                  dropdownColor: Colors.white,
                  style: const TextStyle(color: Colors.black87, fontSize: 12),
                  decoration: _fieldStyle('طريقة الدفع'),
                  items: _paymentMethods.map((m) => DropdownMenuItem(
                    value: m,
                    child: Text(m, overflow: TextOverflow.ellipsis),
                  )).toList(),
                  onChanged: (val) => setState(() => _paymentMethod = val!),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),

          if (isDebt) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: Colors.blue.shade50,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.blue.shade200),
              ),
              child: Row(
                children: [
                  Icon(Icons.info_outline, color: Colors.blue.shade800, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'حركة دين/ذمة: تُسجل على البطاقة الائتمانية دون ربطها بأي بند صرف ودون أن تُحسب ضمن ميزانيتك الشخصية.',
                      style: TextStyle(fontSize: 11.5, color: Colors.blue.shade900, fontWeight: FontWeight.bold),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
          ] else if (isRefund) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: Colors.green.shade50,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.green.shade200),
              ),
              child: Row(
                children: [
                  Icon(Icons.savings_outlined, color: Colors.green.shade800, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'استرداد / كاش باك بطاقة: يُخصم تلقائياً من الرصيد المستحق للبطاقة الائتمانية دون التأثير على رصيد الحساب الجاري.',
                      style: TextStyle(fontSize: 11.5, color: Colors.green.shade900, fontWeight: FontWeight.bold),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
          ] else ...[
            DropdownButtonFormField<String?>(
              value: _selectedTempMapId,
              isExpanded: true,
              dropdownColor: Colors.white,
              style: const TextStyle(color: Colors.black87, fontSize: 13),
              decoration: _fieldStyle('جهة الصرف / الخريطة المؤقتة'),
              hint: const Text('(خريطة الصرف العامة)', style: TextStyle(color: Colors.black54, fontSize: 13)),
              items: [
                const DropdownMenuItem<String?>(
                  value: null,
                  child: Text('بدون جهة خاصة (خريطة الصرف العامة)', overflow: TextOverflow.ellipsis, style: TextStyle(color: Colors.teal, fontWeight: FontWeight.bold)),
                ),
                ...widget.tempMaps.map((map) {
                  return DropdownMenuItem<String?>(
                    value: map['id'],
                    child: Text(map['name'] ?? '', overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.black87)),
                  );
                }),
              ],
              onChanged: (val) {
                setState(() {
                  _selectedTempMapId = val;
                  _selectedCategoryId = null;
                });
              },
            ),
            const SizedBox(height: 12),

            DropdownButtonFormField<String>(
              value: _selectedCategoryId,
              isExpanded: true,
              dropdownColor: Colors.white,
              style: const TextStyle(color: Colors.black87, fontSize: 13),
              decoration: _fieldStyle(_selectedTempMapId != null ? 'البند التابع للخطة المؤقتة' : 'البند الرئيسي'),
              hint: Text(_selectedTempMapId != null ? 'اختر البند التابع للخطة...' : 'اختر البند الرئيسي...', style: const TextStyle(color: Colors.black54, fontSize: 12)),
              items: currentCategories.map((cat) {
                return DropdownMenuItem<String>(
                  value: cat['id'],
                  child: Text(cat['name'] ?? '', overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.black87)),
                );
              }).toList(),
              onChanged: (val) => setState(() => _selectedCategoryId = val),
            ),
            const SizedBox(height: 12),
          ],

          DropdownButtonFormField<String>(
            value: _selectedAccountId,
            isExpanded: true,
            dropdownColor: Colors.white,
            style: const TextStyle(color: Colors.black87, fontSize: 13),
            decoration: _fieldStyle('الحساب البنكي'),
            hint: const Text('اختر الحساب المصدر...', style: TextStyle(color: Colors.black54, fontSize: 12)),
            items: widget.accounts.map((acc) {
              return DropdownMenuItem<String>(
                value: acc['id'],
                child: Text(acc['name'] ?? '', overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.black87)),
              );
            }).toList(),
            onChanged: (val) => setState(() => _selectedAccountId = val),
          ),
          const SizedBox(height: 12),

          DropdownButtonFormField<String>(
            value: _selectedCardId,
            isExpanded: true,
            dropdownColor: Colors.white,
            style: const TextStyle(color: Colors.black87, fontSize: 13),
            decoration: _fieldStyle('البطاقة المستخدمة'),
            hint: const Text('بدون بطاقة...', style: TextStyle(color: Colors.black54, fontSize: 12)),
            items: [
              const DropdownMenuItem<String>(
                value: '',
                child: Text('بدون بطاقة', style: TextStyle(color: Colors.black54)),
              ),
              ...widget.cards.map((card) {
                return DropdownMenuItem<String>(
                  value: card['id'].toString(),
                  child: Text(
                    card['name'] ?? '',
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.black87, fontWeight: FontWeight.bold),
                  ),
                );
              }),
            ],
            onChanged: (val) => setState(() => _selectedCardId = val),
          ),
          const SizedBox(height: 12),

          TextField(
            controller: _notesController,
            style: const TextStyle(color: Colors.black87),
            decoration: _fieldStyle('البيان / سبب الحركة').copyWith(
              hintText: isRefund
                  ? 'مثال: استرجاع نقدي (كاش باك) / عكس عملية'
                  : (isDebt ? 'مثال: مشتريات صيدلية (دين على زوجتي)' : 'مثال: وقود، تموينات...'),
              hintStyle: const TextStyle(fontSize: 12, color: Colors.black38),
            ),
          ),
          const SizedBox(height: 18),

          ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
              backgroundColor: isRefund
                  ? Colors.green.shade700
                  : (isDebt ? Colors.blue.shade800 : const Color(0xFF0F4C81)),
              padding: const EdgeInsets.symmetric(vertical: 14),
              elevation: 2,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
            icon: Icon(widget.rapidBatchMode ? Icons.add_to_queue : Icons.check, color: Colors.white),
            label: Text(
              widget.rapidBatchMode
                  ? 'إضافة للتجميع والمتابعة فوراً'
                  : (isRefund
                      ? 'حفظ كـ (استرداد / كاش باك)'
                      : (isDebt ? 'حفظ الحركة كـ (دين / ذمة)' : 'حفظ الحركة المالية')),
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Colors.white),
            ),
            onPressed: _submitDataInstant,
          ),

          const SizedBox(height: 22),
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Image.asset('assets/logo.png', height: 60, fit: BoxFit.contain),
                const SizedBox(height: 4),
                const Text(
                  'المالك/ فضل بن عباس القديحي',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF0F4C81), letterSpacing: 0.2),
                ),
                const SizedBox(height: 14),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// -------------------------------------------------------------
// 5. شاشة التحويل بين الحسابات
// -------------------------------------------------------------
class BankTransferScreen extends StatefulWidget {
  final String currentUser;
  final List<Map<String, String>> accounts;
  final VoidCallback onSuccess;

  const BankTransferScreen({
    super.key,
    required this.currentUser,
    required this.accounts,
    required this.onSuccess,
  });

  @override
  State<BankTransferScreen> createState() => _BankTransferScreenState();
}

class _BankTransferScreenState extends State<BankTransferScreen> {
  final _amountController = TextEditingController();
  final _notesController = TextEditingController();
  String? _fromAccountId;
  String? _toAccountId;
  bool _isTransferring = false;

  Future<void> _submitTransfer() async {
    final amt = double.tryParse(_amountController.text);
    if (amt == null || amt <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('يرجى تحديد مبلغ التحويل')));
      return;
    }

    if (_fromAccountId == null || _toAccountId == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('يرجى اختيار الحساب المحول منه وإليه')));
      return;
    }

    if (_fromAccountId == _toAccountId) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('لا يمكن التحويل لنفس الحساب')));
      return;
    }

    setState(() => _isTransferring = true);

    try {
      final uri = Uri.parse(kBackendUrl).replace(queryParameters: {
        'action': 'transfer',
        'fromAccId': _fromAccountId,
        'toAccId': _toAccountId,
        'amount': amt.toString(),
        'notes': _notesController.text.trim(),
        'user': widget.currentUser,
      });

      final res = await http.get(uri).timeout(const Duration(seconds: 10));
      final data = json.decode(res.body);

      if (data['ok'] == true) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(backgroundColor: Colors.teal, content: Text('تم التحويل وتحديث الأرصدة بنجاح!')),
        );
        _amountController.clear();
        _notesController.clear();
        widget.onSuccess();
      } else {
        throw Exception(data['error'] ?? 'تعذر التحويل');
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(backgroundColor: Colors.redAccent, content: Text('خطأ أثناء التحويل: $e')),
      );
    } finally {
      if (mounted) setState(() => _isTransferring = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DropdownButtonFormField<String>(
            value: _fromAccountId,
            isExpanded: true,
            dropdownColor: Colors.white,
            style: const TextStyle(color: Colors.black87),
            decoration: const InputDecoration(
              labelText: 'من حساب',
              filled: true,
              fillColor: Colors.white,
              border: OutlineInputBorder(),
            ),
            hint: const Text('اختر حساب المصدر...', style: TextStyle(color: Colors.black54)),
            items: widget.accounts.map((acc) {
              return DropdownMenuItem<String>(
                value: acc['id'],
                child: Text(acc['name'] ?? '', overflow: TextOverflow.ellipsis),
              );
            }).toList(),
            onChanged: (val) => setState(() => _fromAccountId = val),
          ),
          const SizedBox(height: 12),
          const Center(child: Icon(Icons.arrow_downward, color: Color(0xFF0F4C81))),
          const SizedBox(height: 12),
          DropdownButtonFormField<String>(
            value: _toAccountId,
            isExpanded: true,
            dropdownColor: Colors.white,
            style: const TextStyle(color: Colors.black87),
            decoration: const InputDecoration(
              labelText: 'إلى حساب',
              filled: true,
              fillColor: Colors.white,
              border: OutlineInputBorder(),
            ),
            hint: const Text('اختر الحساب المحول إليه...', style: TextStyle(color: Colors.black54)),
            items: widget.accounts.map((acc) {
              return DropdownMenuItem<String>(
                value: acc['id'],
                child: Text(acc['name'] ?? '', overflow: TextOverflow.ellipsis),
              );
            }).toList(),
            onChanged: (val) => setState(() => _toAccountId = val),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _amountController,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            style: const TextStyle(color: Colors.black87, fontWeight: FontWeight.bold),
            decoration: const InputDecoration(
              labelText: 'المبلغ المحوّل (ر.س)',
              filled: true,
              fillColor: Colors.white,
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _notesController,
            style: const TextStyle(color: Colors.black87),
            decoration: const InputDecoration(
              labelText: 'البيان / سبب التحويل',
              filled: true,
              fillColor: Colors.white,
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 20),
          SizedBox(
            height: 48,
            child: ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF0F4C81),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
              ),
              icon: _isTransferring
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                  : const Icon(Icons.check, color: Colors.white),
              label: Text(
                _isTransferring ? 'جاري التحويل...' : 'تأكيد التحويل البنكي',
                style: const TextStyle(fontWeight: FontWeight.bold, color: Colors.white),
              ),
              onPressed: _isTransferring ? null : _submitTransfer,
            ),
          ),
        ],
      ),
    );
  }
}
