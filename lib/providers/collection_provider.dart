import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:google_sign_in/google_sign_in.dart';
import '../utils/card_matcher.dart';
import '../utils/card_sort.dart';
import 'deck_provider.dart' show DeckRule;

/// 盤點對帳的一列：本次掃到 `scanned` 張、收藏現有 `db` 張。
class StocktakeRow {
  final String id; // "setCode-realKey"
  final String name;
  final String image;
  final int db;
  final int scanned;
  const StocktakeRow(this.id, this.name, this.image, this.db, this.scanned);
  bool get matches => db == scanned;
}


class CollectionProvider with ChangeNotifier {
  Map<String, dynamic> _database = {};
  Map<String, int> _userCollection = {};
  Map<String, int> _wishlist = {}; // "setCode-num" -> 想要張數

  // 盤點階段：掃描時只累積這裡的計數，不動 _userCollection。null = 沒在盤點。
  // 存本機（不上雲），可跨 App 重啟續掃。
  Map<String, int>? _stocktake;
  bool _isLoading = true;
  User? _user;
  int _sessionId = 0; // 每次登入狀態改變都 +1，用來作廢進行中的雲端載入

  // 稀有度順序、標準賽制 reg 清單、機制標籤順序（啟動時抓 main，離線用 bundled）
  List<String> _rarityOrder = [];
  Set<String> _standardRegs = {};
  Set<String> _baseStandardNames = {}; // formats.json 裡的原始卡名
  Set<String> _standardNames = {}; // reg 非 H/I/J 但官方仍列為標準合法的卡名
  Set<String> _bannedIds = {}; // 全面禁用卡「setCode-num」
  List<String> _tagOrder = [];
  List<DeckRule> _deckRules = []; // 追加組牌規則（光輝 / ACE SPEC / ◇ …）
  String? _feedbackUrl; // 「回報問題」入口網址（來自 formats.json，沒有就不顯示入口）
  bool _loadFailed = false; // 卡片資料庫最後一次載入是否整包失敗（空的）
  bool _isSyncingDatabase = false; // 是否正在從遠端同步最新卡表

  // --- GitHub Raw 網址配置 ---
  final String _remoteBaseUrl =
      "https://raw.githubusercontent.com/YukiHime-TW/poke_scan_tw/refs/heads/main/assets";

  bool get isLoading => _isLoading;
  bool get loadFailed => _loadFailed;
  bool get isSyncingDatabase => _isSyncingDatabase;
  bool get stocktakeActive => _stocktake != null;
  int get stocktakeScanned =>
      _stocktake?.values.fold<int>(0, (a, b) => a + b) ?? 0;
  String? get feedbackUrl => _feedbackUrl;
  Map<String, dynamic> get database => _database;
  Map<String, int> get userCollection => _userCollection;
  Map<String, int> get wishlist => _wishlist;
  User? get user => _user;

  List<String> get rarityOrder => _rarityOrder;
  Set<String> get standardRegs => _standardRegs;
  Set<String> get standardNames => _standardNames;
  Set<String> get bannedIds => _bannedIds;
  List<DeckRule> get deckRules => _deckRules;

  /// 資料庫裡實際出現過的稀有度，依 rarity_order.json 排序（表裡沒有的排最後）。
  List<String> get availableRarities {
    final set = <String>{};
    for (final sd in _database.values) {
      final cards = (sd is Map) ? sd['cards'] : null;
      if (cards is Map) {
        for (final c in cards.values) {
          set.add((c is Map ? c['rarity'] : null)?.toString() ?? '');
        }
      }
    }
    int rank(String r) {
      final i = _rarityOrder.indexOf(r);
      return i < 0 ? 9999 : i;
    }

    final list = set.toList()
      ..sort((a, b) {
        final d = rank(a).compareTo(rank(b));
        return d != 0 ? d : a.compareTo(b);
      });
    return list;
  }

  /// 資料庫裡實際出現過的機制標籤，依 tags_order.json 排序。
  List<String> get availableTags {
    final set = <String>{};
    for (final sd in _database.values) {
      final cards = (sd is Map) ? sd['cards'] : null;
      if (cards is Map) {
        for (final c in cards.values) {
          final t = (c is Map) ? c['tags'] : null;
          if (t is List) set.addAll(t.map((e) => e.toString()));
        }
      }
    }
    int rank(String x) {
      final i = _tagOrder.indexOf(x);
      return i < 0 ? 9999 : i;
    }

    return set.toList()
      ..sort((a, b) {
        final d = rank(a).compareTo(rank(b));
        return d != 0 ? d : a.compareTo(b);
      });
  }

  // 清空收藏前的快照，供一次性「復原」；只存在記憶體，下次開 App 就沒了
  Map<String, int>? _clearSnapshot;
  Map<String, int>? _clearWishSnapshot;
  bool get canUndoClear => _clearSnapshot != null;

  CollectionProvider() {
    _init();
  }

  /// 清空整個收藏與願望清單（牌組 / 收藏本不受影響）。
  /// 已登入時空資料也會同步到雲端（＝其他裝置一起清）。留一次復原快照。
  Future<void> clearCollection() async {
    _clearSnapshot = Map<String, int>.from(_userCollection);
    _clearWishSnapshot = Map<String, int>.from(_wishlist);
    _userCollection = {};
    _wishlist = {};
    notifyListeners();
    await _save();
  }

  /// 復原剛才的「清空收藏」（快照還在的話）。
  Future<void> undoClearCollection() async {
    if (_clearSnapshot == null) return;
    _userCollection = _clearSnapshot!;
    _wishlist = _clearWishSnapshot ?? {};
    _clearSnapshot = null;
    _clearWishSnapshot = null;
    notifyListeners();
    await _save();
  }

  // --- 盤點模式 ---

  Future<void> _loadStocktake() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('stocktake_session');
      _stocktake = (raw == null || raw.isEmpty) ? null : _decodeCounts(raw);
    } catch (e) {
      print("盤點階段讀取失敗，忽略: $e");
      _stocktake = null;
    }
  }

  Future<void> _saveStocktake() async {
    final prefs = await SharedPreferences.getInstance();
    if (_stocktake == null) {
      await prefs.remove('stocktake_session');
    } else {
      await prefs.setString('stocktake_session', json.encode(_stocktake));
    }
  }

  Future<void> startStocktake() async {
    _stocktake ??= {};
    notifyListeners();
    await _saveStocktake();
  }

  /// 放棄整個盤點階段，不動收藏。
  Future<void> cancelStocktake() async {
    _stocktake = null;
    notifyListeners();
    await _saveStocktake();
  }

  /// 盤點模式掃到一張：本次計數 +1（不動收藏）。回傳這張的本次累計，找不到卡回 null。
  Future<int?> stocktakeHit(String setCode, String rawCardNum) async {
    if (_stocktake == null) return null;
    final realKey = _findRealKeyInDatabase(setCode, rawCardNum);
    if (realKey == null) return null;
    final id = "$setCode-$realKey";
    final n = (_stocktake![id] ?? 0) + 1;
    _stocktake![id] = n;
    notifyListeners();
    await _saveStocktake();
    return n;
  }

  /// "setCode-realKey" → (setCode, realKey, 卡資料)；找不到卡回 (setCode, key, null)。
  (String, String, Map<String, dynamic>?) _splitFullId(String id) {
    for (var i = id.indexOf('-'); i != -1; i = id.indexOf('-', i + 1)) {
      final sc = id.substring(0, i), num = id.substring(i + 1);
      final c = _database[sc]?['cards']?[num];
      if (c is Map) return (sc, num, c.cast<String, dynamic>());
    }
    final dash = id.indexOf('-');
    return dash < 0 ? (id, "", null) : (id.substring(0, dash),
        id.substring(dash + 1), null);
  }

  /// 對帳清單：本次掃到的每一張（含與收藏一致的），
  /// 依「發售日新→舊 → 系列碼 → 卡號」排序（與牌組匯出一致）。
  List<StocktakeRow> stocktakeRows() {
    final t = _stocktake ?? const <String, int>{};
    final entries = t.entries.map((e) {
      final (sc, num, card) = _splitFullId(e.key);
      final row = StocktakeRow(
        e.key,
        (card?['name'] ?? e.key).toString(),
        (card?['image'] ?? "").toString(),
        _userCollection[e.key] ?? 0,
        e.value,
      );
      final date = (_database[sc]?['releaseDate'] ?? "").toString();
      return (row, date, sc, num);
    }).toList()
      ..sort((a, b) => compareCardEntry(
            dateA: a.$2, setA: a.$3, numA: a.$4,
            dateB: b.$2, setB: b.$3, numB: b.$4,
          ));
    return [for (final e in entries) e.$1];
  }

  /// 套用盤點：`finalCounts` 是每張卡的最終數量（沒指定的用 max(收藏, 本次)）。
  /// `zeroUnscanned` = 把這次沒掃到的收藏卡全部歸零。完成後結束盤點階段。
  Future<void> commitStocktake(Map<String, int> finalCounts,
      {bool zeroUnscanned = false}) async {
    if (_stocktake == null) return; // 階段已被取消 → 不動收藏（避免誤清）
    final t = _stocktake!;
    t.forEach((id, scanned) {
      final db = _userCollection[id] ?? 0;
      final v = finalCounts[id] ?? (scanned > db ? scanned : db);
      if (v <= 0) {
        _userCollection.remove(id);
      } else {
        _userCollection[id] = v;
      }
    });
    if (zeroUnscanned) {
      _userCollection.removeWhere((id, _) => !t.containsKey(id));
    }
    _pruneWishlist();
    _stocktake = null;
    notifyListeners();
    await _saveStocktake();
    await _save();
  }

  Future<void> _init() async {
    _isLoading = true;
    notifyListeners();

    await _loadDatabase();
    await _loadStocktake();

    // 4. 監聽 Firebase 登入狀態
    FirebaseAuth.instance.authStateChanges().listen((User? firebaseUser) async {
      _user = firebaseUser;
      final session = ++_sessionId;
      if (firebaseUser != null) {
        await _loadFromCloud(firebaseUser.uid, session);
      } else {
        await _loadFromLocal();
      }
      if (session != _sessionId) return; // 已被後續的登入事件取代
      _isLoading = false;
      notifyListeners();
    });
  }

  /// 使用者在「載入失敗」畫面按重試：重新抓卡片資料庫與設定檔。
  Future<void> retry() async {
    _isLoading = true;
    _loadFailed = false;
    notifyListeners();
    await _loadDatabase();
    _isLoading = false;
    notifyListeners();
  }

  Future<void> _loadDatabase() async {
    List<String> setCodes = [];
    try {
      // 1. 取得索引 (優先找網路，失敗則找內建)
      final setList = await _fetchIndex();
      setCodes = setList.map((e) => e.toString()).toList();
      _database = {};

      if (kIsWeb) {
        // 網頁版：無本機硬碟快取，改以限流併發直接從遠端載入（避免一次 134 條連線塞爆）
        await _runWithConcurrency<String>(setCodes, 8, (code, client) async {
          try {
            final res = await client
                .get(Uri.parse('$_remoteBaseUrl/sets/$code.json'))
                .timeout(const Duration(seconds: 20));
            if (res.statusCode == 200 && res.body.isNotEmpty) {
              final decoded = json.decode(res.body) as Map<String, dynamic>;
              _database.addAll(decoded);
            }
          } catch (e) {
            print("❌ 網頁載入卡包失敗 ($code): $e");
          }
        });
      } else {
        // 手機 / 桌面版：先秒讀本機快取或內建 APK 資源，讓畫面立刻可看
        final directory = await getApplicationDocumentsDirectory();
        final missingLocally = <String>[];

        final results = await Future.wait(setCodes.map((code) async {
          final jsonString = await _loadLocalSetJson(code, directory);
          if (jsonString != null && jsonString.isNotEmpty) {
            try {
              return json.decode(jsonString) as Map<String, dynamic>;
            } catch (e) {
              print("❌ 解析本機 JSON 失敗 ($code): $e");
            }
          }
          missingLocally.add(code);
          return null;
        }));

        for (final data in results) {
          if (data != null) _database.addAll(data);
        }

        // 若遠端 index 有本機與 APK 都還沒有的新卡包，啟動時先抓下來
        if (missingLocally.isNotEmpty) {
          await _syncSetsFromRemote(missingLocally, directory: directory);
        }
      }

      print("✅ 資料庫初始化完成，共載入 ${_database.length} 個擴充包");

      await _loadConfigs();
    } catch (e) {
      print("⚠️ 初始化資料庫發生嚴重錯誤: $e");
    }

    // 一張卡都沒載到 = 這次載入整包失敗（網路 + 內建都拿不到），讓 UI 顯示重試
    _loadFailed = _database.isEmpty;

    // 手機 / 桌面版：在背景依「發售日新→舊」限流同步最新卡表，不阻塞啟動
    if (!kIsWeb && setCodes.isNotEmpty) {
      _syncRemoteDatabase(setCodes);
    }
  }

  /// 設定檔（稀有度順序、賽制清單、標籤順序、組牌規則）。
  Future<void> _loadConfigs({bool bypassCache = false}) async {
    final ro =
        await _loadJsonConfig('rarity_order.json', bypassCache: bypassCache);
    if (ro is List) _rarityOrder = ro.map((e) => e.toString()).toList();

    final fmt =
        await _loadJsonConfig('formats.json', bypassCache: bypassCache);
    if (fmt is Map && fmt['standard'] is List) {
      _standardRegs = (fmt['standard'] as List)
          .map((e) => e.toString().toUpperCase())
          .toSet();
    }
    if (fmt is Map && fmt['standardNames'] is List) {
      _baseStandardNames =
          (fmt['standardNames'] as List).map((e) => e.toString()).toSet();
      _rebuildStandardNames();
    }
    if (fmt is Map && fmt['banned'] is List) {
      _bannedIds = (fmt['banned'] as List).map((e) => e.toString()).toSet();
    }
    if (fmt is Map && (fmt['feedbackUrl']?.toString().isNotEmpty ?? false)) {
      _feedbackUrl = fmt['feedbackUrl'].toString();
    }

    final to =
        await _loadJsonConfig('tags_order.json', bypassCache: bypassCache);
    if (to is List) _tagOrder = to.map((e) => e.toString()).toList();

    final dr =
        await _loadJsonConfig('deck_rules.json', bypassCache: bypassCache);
    if (dr is Map && dr['cardLimits'] is List) {
      _deckRules = (dr['cardLimits'] as List)
          .whereType<Map>()
          .map((e) => DeckRule.fromJson(e.cast<String, dynamic>()))
          .toList();
    }
  }

  /// 官方「過往可用卡清單」是以卡名列出，但同一張卡有帶角色副標的異圖
  /// （例：「老大的指令 赤日」「老大的指令 魁奇思」都是「老大的指令」），
  /// 這些也算標準合法。展開成完整卡名集合，讓比對維持精確相等即可。
  void _rebuildStandardNames() {
    if (_baseStandardNames.isEmpty) return;
    final expanded = <String>{..._baseStandardNames};
    for (final sd in _database.values) {
      final cards = (sd is Map) ? sd['cards'] : null;
      if (cards is! Map) continue;
      for (final c in cards.values) {
        final n = (c is Map ? c['name'] : null)?.toString() ?? '';
        if (n.isEmpty || expanded.contains(n)) continue;
        for (final b in _baseStandardNames) {
          if (n.startsWith('$b ') ||
              n.startsWith('$b（') ||
              n.startsWith('$b(')) {
            expanded.add(n);
            break;
          }
        }
      }
    }
    _standardNames = expanded;
  }

  /// 手動檢查並更新最新卡表與設定檔（設定頁按鈕使用）。
  /// 回傳給使用者看的一句結果摘要。
  Future<String> refreshDatabase() async {
    if (_isSyncingDatabase) return "正在檢查更新中，請稍候…";
    final setList = await _fetchIndex(bypassCache: true);
    final setCodes = setList.map((e) => e.toString()).toList();
    await _loadConfigs(bypassCache: true);
    final (updated, failed) =
        await _syncRemoteDatabase(setCodes, bypassCache: true);
    _loadFailed = _database.isEmpty;
    if (updated > 0) {
      return failed > 0
          ? "已更新 $updated 個卡包（另有 $failed 個連線失敗）"
          : "已更新 $updated 個卡包";
    }
    if (failed > 0) return "檢查更新失敗，請確認網路連線後再試";
    return "目前已是最新卡表";
  }

  // --- 資料讀取與更新邏輯 ---

  String _remoteUrl(String relativePath, {bool bypassCache = false}) {
    final base = '$_remoteBaseUrl/$relativePath';
    return bypassCache
        ? '$base?t=${DateTime.now().millisecondsSinceEpoch}'
        : base;
  }

  /// 抓 main 上的設定檔，失敗則用 APK 內建的離線版本。
  Future<dynamic> _loadJsonConfig(String filename,
      {bool bypassCache = false}) async {
    try {
      final res = await http
          .get(Uri.parse(_remoteUrl(filename, bypassCache: bypassCache)))
          .timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) return json.decode(res.body);
    } catch (_) {}
    try {
      return json.decode(await rootBundle.loadString('assets/$filename'));
    } catch (_) {
      return null;
    }
  }

  Future<List<dynamic>> _fetchIndex({bool bypassCache = false}) async {
    try {
      final res = await http
          .get(Uri.parse(_remoteUrl('index.json', bypassCache: bypassCache)))
          .timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) {
        return json.decode(res.body);
      }
    } catch (e) {
      print("⚠️ 無法獲取遠端索引: $e");
    }
    final String localIndex = await rootBundle.loadString('assets/index.json');
    return json.decode(localIndex);
  }

  /// 僅讀取本機硬碟快取或 APK 內建資源（不發網路請求）。
  Future<String?> _loadLocalSetJson(String code, Directory directory) async {
    try {
      final file = File('${directory.path}/$code.json');
      if (await file.exists()) {
        return await file.readAsString();
      }
    } catch (e) {
      print("❌ 手機快取讀取失敗 ($code): $e");
    }
    try {
      return await rootBundle.loadString('assets/sets/$code.json');
    } catch (_) {
      return null;
    }
  }

  /// 限流併發執行器（共用同一個 http.Client 保持連線復用，避免一次開 134 條連線逾時）。
  Future<void> _runWithConcurrency<T>(
    List<T> items,
    int maxConcurrent,
    Future<void> Function(T item, http.Client client) task,
  ) async {
    if (items.isEmpty) return;
    final client = http.Client();
    var cursor = 0;
    try {
      final workerCount =
          items.length < maxConcurrent ? items.length : maxConcurrent;
      await Future.wait(List.generate(workerCount, (_) async {
        while (cursor < items.length) {
          final item = items[cursor++];
          await task(item, client);
        }
      }));
    } finally {
      client.close();
    }
  }

  /// 依發售日「新→舊」排序，讓最新擴充包（如 M7）優先完成背景更新。
  List<String> _sortNewestFirst(List<String> codes) {
    final sorted = List<String>.from(codes);
    sorted.sort((a, b) {
      final dateA = (_database[a]?['releaseDate'] ?? '').toString();
      final dateB = (_database[b]?['releaseDate'] ?? '').toString();
      // 尚未載入過的新卡包排最前面
      if (dateA.isEmpty && dateB.isNotEmpty) return -1;
      if (dateB.isEmpty && dateA.isNotEmpty) return 1;
      final d = dateB.compareTo(dateA);
      return d != 0 ? d : b.compareTo(a);
    });
    return sorted;
  }

  /// 限流從遠端檢查並更新指定卡包，回傳 (updatedCount, failedCount)。
  Future<(int, int)> _syncRemoteDatabase(List<String> setCodes,
      {bool bypassCache = false}) async {
    if (_isSyncingDatabase) return (0, 0);
    _isSyncingDatabase = true;
    if (!_isLoading) notifyListeners();
    try {
      final ordered = _sortNewestFirst(setCodes);
      final directory = kIsWeb ? null : await getApplicationDocumentsDirectory();
      return await _syncSetsFromRemote(
        ordered,
        directory: directory,
        bypassCache: bypassCache,
      );
    } finally {
      _isSyncingDatabase = false;
      if (!_isLoading) notifyListeners();
    }
  }

  Future<(int, int)> _syncSetsFromRemote(
    List<String> setCodes, {
    Directory? directory,
    bool bypassCache = false,
  }) async {
    int updated = 0;
    int failed = 0;

    await _runWithConcurrency<String>(setCodes, 6, (code, client) async {
      final url = _remoteUrl('sets/$code.json', bypassCache: bypassCache);
      try {
        final res = await client
            .get(Uri.parse(url))
            .timeout(const Duration(seconds: 20));
        if (res.statusCode != 200 || res.body.isEmpty) {
          failed++;
          return;
        }

        if (directory != null) {
          final file = File('${directory.path}/$code.json');
          String? oldBody;
          if (await file.exists()) {
            oldBody = await file.readAsString();
          } else {
            try {
              oldBody = await rootBundle.loadString('assets/sets/$code.json');
            } catch (_) {}
          }
          if (res.body == oldBody) return;
          if (_applyFreshSet(code, res.body)) {
            await file.writeAsString(res.body);
            updated++;
            print("🔄 卡包 $code 背景更新完成");
          }
        } else {
          // 網頁版：比對記憶體內是否真的有變動
          final oldJson = _database.containsKey(code)
              ? json.encode({code: _database[code]})
              : null;
          final decoded = json.decode(res.body) as Map<String, dynamic>;
          if (decoded.isEmpty) return;
          if (oldJson != json.encode(decoded)) {
            _database.addAll(decoded);
            _rebuildStandardNames();
            updated++;
            if (!_isLoading) notifyListeners();
          }
        }
      } catch (e) {
        failed++;
      }
    });

    return (updated, failed);
  }

  /// 抓到某個卡包的新版時，直接併進記憶體中的資料庫；
  /// 即使初次載入（_isLoading）尚未結束也要寫入，避免新版被略過。
  bool _applyFreshSet(String code, String body) {
    try {
      final decoded = json.decode(body) as Map<String, dynamic>;
      if (decoded.isEmpty) return false;
      _database.addAll(decoded);
      _rebuildStandardNames();
      if (!_isLoading) notifyListeners();
      return true;
    } catch (e) {
      print("❌ 背景更新併入失敗 ($code): $e");
      return false;
    }
  }

  // --- 收藏同步邏輯 ---

  Map<String, int> _decodeCounts(String? raw) {
    if (raw == null) return {};
    final Map<String, dynamic> decoded = json.decode(raw);
    return decoded.map((k, v) => MapEntry(k, (v as num).toInt()));
  }

  Future<void> _loadFromLocal() async {
    final prefs = await SharedPreferences.getInstance();
    _userCollection = _decodeCounts(prefs.getString('my_collection'));
    _wishlist = _decodeCounts(prefs.getString('my_wishlist'));
  }

  Future<void> _loadFromCloud(String uid, int session) async {
    try {
      DocumentSnapshot doc =
          await FirebaseFirestore.instance.collection('users').doc(uid).get();
      if (session != _sessionId) return; // 中途登出 / 切換帳號 → 丟棄
      if (doc.exists && doc.data() != null) {
        final data = doc.data() as Map<String, dynamic>;
        _userCollection = (data['data'] as Map<String, dynamic>? ?? {})
            .map((k, v) => MapEntry(k, (v as num).toInt()));
        _wishlist = (data['wishlist'] as Map<String, dynamic>? ?? {})
            .map((k, v) => MapEntry(k, (v as num).toInt()));
        _pruneWishlist();
        final prefs = await SharedPreferences.getInstance();
        if (session != _sessionId) return;
        prefs.setString('my_collection', json.encode(_userCollection));
        prefs.setString('my_wishlist', json.encode(_wishlist));
      } else if (_userCollection.isNotEmpty || _wishlist.isNotEmpty) {
        await _saveToCloud();
      }
    } catch (e) {
      if (session != _sessionId) return;
      print("雲端讀取失敗: $e");
      await _loadFromLocal();
    }
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    prefs.setString('my_collection', json.encode(_userCollection));
    prefs.setString('my_wishlist', json.encode(_wishlist));
    if (_user != null) await _saveToCloud();
  }

  Future<bool> _saveToCloud() async {
    if (_user == null) return false;
    try {
      await FirebaseFirestore.instance.collection('users').doc(_user!.uid).set({
        'data': _userCollection,
        'wishlist': _wishlist,
        'last_updated': FieldValue.serverTimestamp(),
        'email': _user!.email,
        'name': _user!.displayName,
      }, SetOptions(merge: true));
      return true;
    } catch (e) {
      print("雲端同步失敗: $e");
      return false;
    }
  }

  /// 已擁有張數 >= 想要張數的卡，從願望清單移除。
  void _pruneWishlist() {
    _wishlist.removeWhere(
        (id, want) => (_userCollection[id] ?? 0) >= want || want <= 0);
  }

  // --- 查詢與修改邏輯 ---

  String? _findRealKeyInDatabase(String setCode, String inputNumber) {
    if (!_database.containsKey(setCode)) return null;
    Map<String, dynamic> cards = _database[setCode]['cards'];
    String cleanNum = inputNumber.split('/')[0].trim().padLeft(3, '0');
    if (cards.containsKey(cleanNum)) return cleanNum;
    for (String dbKey in cards.keys) {
      if (dbKey == cleanNum || dbKey.startsWith("$cleanNum/")) return dbKey;
    }
    return null;
  }

  Map<String, dynamic>? getCardInfo(String setCode, String rawCardNum) {
    String searchSet = setCode.toUpperCase();
    String? realSetKey = _database.keys
        .firstWhere((k) => k.toUpperCase() == searchSet, orElse: () => setCode);
    String? realKey = _findRealKeyInDatabase(realSetKey, rawCardNum);
    if (realKey != null) return _database[realSetKey]['cards'][realKey];
    return null;
  }

  Future<void> addCard(String setCode, String rawCardNum) async {
    String? realKey = _findRealKeyInDatabase(setCode, rawCardNum);
    if (realKey != null) {
      String storageKey = "$setCode-$realKey";
      _userCollection[storageKey] = (_userCollection[storageKey] ?? 0) + 1;
      final want = _wishlist[storageKey];
      if (want != null && _userCollection[storageKey]! >= want) {
        _wishlist.remove(storageKey); // 收齊了就從願望清單移除
      }
      notifyListeners();
      _save();
    }
  }

  // --- 願望清單 ---

  int wishOf(String fullId) => _wishlist[fullId] ?? 0;

  Future<void> setWish(String fullId, int n) async {
    if (n <= 0) {
      _wishlist.remove(fullId);
    } else {
      _wishlist[fullId] = n;
    }
    notifyListeners();
    await _save();
  }

  Future<void> addWish(String fullId) => setWish(fullId, wishOf(fullId) + 1);
  Future<void> removeWish(String fullId) => setWish(fullId, wishOf(fullId) - 1);

  String generateWishlistText() {
    final buffer = StringBuffer("【願望清單】\n");
    final rows = <List<String>>[];
    _wishlist.forEach((id, want) {
      final dash = id.indexOf('-');
      if (dash < 0) return;
      final sCode = id.substring(0, dash);
      final num = id.substring(dash + 1);
      final card = _database[sCode]?['cards']?[num];
      if (card == null) return;
      final have = _userCollection[id] ?? 0;
      final need = want - have;
      if (need <= 0) return; // 收齊的不列
      rows.add([sCode, num, card['name'].toString(), '$need']);
    });
    rows.sort((a, b) {
      final s = a[0].compareTo(b[0]);
      return s != 0 ? s : a[1].compareTo(b[1]);
    });
    for (final r in rows) {
      buffer.writeln("• [${r[0]}] ${r[2]}　還缺 ${r[3]}");
    }
    buffer.writeln("\n共 ${rows.length} 種");
    return buffer.toString();
  }

  Future<void> removeCard(String setCode, String rawCardNum) async {
    String? realKey = _findRealKeyInDatabase(setCode, rawCardNum);
    if (realKey != null) {
      String key = "$setCode-$realKey";
      if (_userCollection.containsKey(key)) {
        if (_userCollection[key]! > 1) {
          _userCollection[key] = _userCollection[key]! - 1;
        } else {
          _userCollection.remove(key);
        }
        notifyListeners();
        _save();
      }
    }
  }

  // --- 登入/登出 ---

  /// 登入失敗時回傳給使用者看的訊息；成功或取消回傳 null。
  Future<String?> signInWithGoogle() async {
    try {
      final GoogleSignInAccount? googleUser = await GoogleSignIn().signIn();
      if (googleUser == null) return null; // 使用者自己取消
      final GoogleSignInAuthentication googleAuth =
          await googleUser.authentication;
      final AuthCredential credential = GoogleAuthProvider.credential(
        accessToken: googleAuth.accessToken,
        idToken: googleAuth.idToken,
      );
      await FirebaseAuth.instance.signInWithCredential(credential);
      return null;
    } catch (e) {
      print("登入錯誤: $e");
      return "登入失敗，請稍後再試";
    }
  }

  Future<void> signOut() async {
    _sessionId++; // 作廢任何進行中的 _loadFromCloud

    // 1. 最後同步一次。同步失敗（離線 / 出錯）就「不」清本機 ——
    //    寧可訪客暫時看到舊資料，也不要弄丟還沒上雲的變更。
    final synced = _user == null ? true : await _saveToCloud();

    // 2. 同步成功才清本機，回到乾淨的訪客狀態
    //    （避免同機換帳號時資料髒掉、或被推進別人的雲端）
    if (synced) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('my_collection');
      await prefs.remove('my_wishlist');
      await prefs.remove('user_decks'); // deck_provider 的 auth listener 會讀空
      await prefs.remove('stocktake_session'); // 盤點階段屬於原本的登入狀態
      _userCollection = {};
      _wishlist = {};
      _stocktake = null;
      notifyListeners();
    }

    // 3. 一定要登出 Firebase：Google 登出失敗不能擋（不然帳號還在，
    //    本機卻空了，之後編輯會把空資料覆蓋回雲端）
    try {
      await GoogleSignIn().signOut();
    } catch (e) {
      print("Google 登出錯誤: $e");
    }
    await FirebaseAuth.instance.signOut();
  }

  // --- 掃描：解析 (純函式，不改資料) + 送出 (真的加卡) ---

  /// lines：OCR 讀到的文字行，由畫面「下方往上」排。回傳最佳候選或 null。
  ScanCandidate? analyzeScan(List<String> bottomFirstLines) {
    if (_database.isEmpty) return null;
    final matcher = CardMatcher(_database);
    final r = matcher.match(bottomFirstLines);
    if (r != null) {
      print("🎯 掃描候選: ${r.setCode}-${r.cardKey} "
          "score=${r.score.toStringAsFixed(0)} total=${r.totalMatched} "
          "high=${r.isHighConfidence}");
    } else {
      print("🤔 掃描：無法配對 → $bottomFirstLines");
    }
    return r;
  }

  /// 確認後真的加進「收藏」或「當前牌組」。回傳給使用者看的字串。
  Future<String?> commitScan(ScanCandidate c, {dynamic deckProvider}) async {
    final name = c.cardData['name'] ?? '未知';
    final fullName = "$name (${c.setCode}-${c.cardKey})";
    if (deckProvider != null && deckProvider.currentDeck != null) {
      final err = deckProvider.addCardToDeck(
          "${c.setCode}-${c.cardKey}", name, _database,
          deckRules: _deckRules, bannedIds: _bannedIds);
      if (err != null) return "⚠️ $err";
      return "【牌組】$fullName";
    }
    await addCard(c.setCode, c.rawNum);
    return "【收藏】$fullName";
  }
}