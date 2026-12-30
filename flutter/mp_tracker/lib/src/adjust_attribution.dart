part of 'client.dart';

// Adjust v5 exposes a Map through its method channel and an AdjustAttribution
// instance through its callback. Never serialize that object or its raw data.
Map _adjustData(dynamic value) {
  if (value == null) return const {};
  final Map fields = value is Map ? value : {
    'network': value.network,
    'campaign': value.campaign,
    'adgroup': value.adgroup,
    'creative': value.creative,
    'trackerToken': value.trackerToken,
    'trackerName': value.trackerName,
    'clickLabel': value.clickLabel,
  };
  final data = Map.of(fields);
  if (value is! Map) {
    try { data['costType'] = value.costType; } on NoSuchMethodError { /* optional */ }
    try { data['costAmount'] = value.costAmount; } on NoSuchMethodError { /* optional */ }
    try { data['costCurrency'] = value.costCurrency; } on NoSuchMethodError { /* optional */ }
    try { data['jsonResponse'] = value.jsonResponse; } on NoSuchMethodError { /* optional */ }
  }
  var raw = data['jsonResponse'];
  if (raw is String && raw.length <= 16384) {
    try { raw = jsonDecode(raw); } on FormatException { raw = null; }
  }
  if (raw is Map) {
    for (final key in ['campaign_id','adgroup_id','creative_id','campaignId','adgroupId','creativeId',..._adjustUrls]) {
      data[key] ??= raw[key];
    }
  }
  return data;
}

const _adjustUrls = ['deeplink','deepLink','deep_link','adj_deep_link','deferredDeepLink'];

Map<String,String> _adjustFields(Map data) {
  final result = <String,String>{};
  const keys = {
    'network': 'channel', 'campaign': 'campaign', 'adgroup': 'adgroup',
    'creative': 'creative', 'trackerToken': 'tracker_token',
    'trackerName': 'tracker_name', 'clickLabel': 'click_label',
    'campaign_id': 'campaign_id', 'adgroup_id': 'adgroup_id',
    'creative_id': 'creative_id',
  };
  for (final entry in keys.entries) {
    final item = data[entry.key] ?? (entry.key.endsWith('_id') ? data[entry.key.replaceFirst('_id','Id')] : null);
    if (item is int && entry.key.endsWith('_id') && item > 0) {
      result[entry.value] = item.toString();
      continue;
    }
    if (item is! String) continue;
    final text = item.trim();
    if (text.length > (entry.key == 'network' ? 64 : 200) ||
        {'','null','undefined','unknown'}.contains(text.toLowerCase()) ||
        RegExp(r'[{}\x00-\x1f]|mp_handoff|handoffid|access_token|purchasetoken|deep_link|://|%3a%2f%2f|^__.*__$', caseSensitive: false).hasMatch(text)) {
      continue;
    }
    result[entry.value] = text;
  }
  final channel = result['channel'];
  if (channel != null && !_paidChannel(channel)) return const {};
  if (channel == null && result['tracker_token'] == null &&
      result['tracker_name'] == null && result['click_label'] == null) {
    return const {};
  }
  for (final name in ['campaign','adgroup','creative']) {
    final match = RegExp(r'^(.+?)\s*[(（]([0-9]{5,32})[)）]$').firstMatch(result[name] ?? '');
    if (match == null) continue;
    final id = '${name}_id';
    if ((result[id] ?? match[2]) != match[2]) continue;
    result[name] = match[1]!.trim();
    result[id] = match[2]!;
  }
  final cost = data['costAmount']?.toString() ?? '';
  final currency = (data['costCurrency']?.toString() ?? '').toUpperCase();
  final type = data['costType']?.toString() ?? '';
  if (RegExp(r'^[0-9]{1,12}(\.[0-9]{1,8})?$').hasMatch(cost)) result['cost_amount'] = cost;
  if (RegExp(r'^[A-Z]{3}$').hasMatch(currency)) result['cost_currency'] = currency;
  if (RegExp(r'^[a-zA-Z0-9_-]{1,32}$').hasMatch(type)) result['cost_type'] = type;
  for (var url in _adjustUrls.map((key) => data[key]).whereType<String>()) {
    if (url.length > 8192) continue;
    for (var pass=0; pass<3; pass++) {
      for (final match in RegExp(r'[?&#]mp_handoff=([a-zA-Z0-9_-]{20,64})').allMatches(url)) {
        result.removeWhere((_,field) => field.contains(match[1]!));
      }
      if (!url.contains('%')) break;
      try { url = Uri.decodeComponent(url); } on FormatException { break; }
    }
  }
  return result;
}

bool _paidChannel(String? value) => !{
  '', 'organic', 'direct', 'unknown', 'undefined', 'null', 'web', 'ogannic', '自然量', '未知', '未上报',
}.contains(value?.trim().toLowerCase() ?? '');

/// Scoped to a single MpClient. Nothing is persisted across accounts. Polling
/// works even if Adjust was initialized before MpClient was constructed.
class _NativeAttribution with WidgetsBindingObserver {
  _NativeAttribution(this.client) : initialChannel = client.tracker.ruleContext['channel'];
  final MpClient client;
  final String? initialChannel;
  static const _channel = MethodChannel('com.adjust.sdk/api');
  static const _delays = [3,12,45,240];
  Timer? _poll, _retry;
  int _generation = 0, _read = 0;
  bool _closed = false, _sending = false, _paused = false;
  String? _user, _sent;
  Map<String, String> _fields = const {};
  Map _server = const {};
  String? get channel => _fields['channel']?.toLowerCase();

  void start() {
    WidgetsBinding.instance.addObserver(this);
    unawaited(_check());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_closed && !_paused) {
      unawaited(_check());
    }
  }

  Future<void> _check([int step = 0]) async {
    _poll?.cancel();
    final request = ++_read;
    unawaited(_lastLink(request));
    try {
      final data = await _channel.invokeMethod<Object?>('getAttribution')
          .timeout(const Duration(seconds: 5));
      if (request != _read) return;
      receive(data);
    } catch (_) {
      // Absent plugin, delayed Adjust initialization or no attribution yet.
    }
    if (request != _read || _closed || _paused || step == _delays.length) return;
    _poll = Timer(Duration(seconds: _delays[step]), () => _check(step + 1));
  }

  Future<void> _lastLink(int request) async {
    try {
      final raw = await _channel.invokeMethod<String>('getLastDeeplink').timeout(const Duration(seconds:5));
      if (request == _read && !_closed && !_paused && raw != null && raw.length <= 8192) {
        await client._acceptAdjustLink(raw);
      }
    } catch (_) {
      // Optional Adjust plugin. Never print a URL or credentials.
    }
  }

  void receive(Object? value) {
    if (_closed || _paused) return;
    try {
      final data = _adjustData(value);
      final links = _adjustUrls.map((key) => data[key]).whereType<String>().toSet();
      if (links.length == 1 && links.single.length <= 8192) {
        unawaited(client._acceptAdjustLink(links.single).catchError((Object _) {}));
      }
      final incoming = _adjustFields(data);
      if (incoming.isEmpty) return;
      final network = incoming['channel']?.toLowerCase();
      if (channel != null && network != null && network != channel) return;
      // First non-organic source wins. Only fill missing fields of that source.
      if (_fields.isNotEmpty) {
        if (_conflicts(_fields, incoming)) return;
        _fields = {...incoming, ..._fields};
      } else {
        _fields = incoming;
      }
      publish();
    } catch (_) {
      // An unexpected native type must never interrupt checkout or a host callback.
    }
  }

  bool _conflicts(Map known, Map incoming) {
    for (final key in ['channel','campaign','campaign_id','adgroup','adgroup_id',
        'creative','creative_id','tracker_token']) {
      final a = known[key], b = incoming[key];
      if (a is! String || a.trim().isEmpty || b is! String) continue;
      if (key == 'channel' && !_paidChannel(a)) continue;
      if (a.trim().toLowerCase() != b.toLowerCase()) return true;
    }
    return false;
  }

  void identify(String user, Object? server) {
    if (_closed || user.isEmpty || !client.hasSession) return;
    if (_user != null && _user != user) client._clearEntryAds();
    _paused = false;
    _user = user;
    _server = server is Map ? server : const {};
    publish();
    unawaited(_check());
  }

  void publish() {
    if (_closed || _paused) return;
    final link = client._linkAds;
    final host = {'channel':initialChannel};
    final validLink = !_conflicts(_server, link) && !_conflicts(host, link);
    final validFields = !_conflicts(_server, _fields) && !_conflicts(host, _fields)
        && (link.isEmpty || !_conflicts(link, _fields));
    final ads = <String,String>{
      if (validFields) ..._fields,
      if (validLink) ...link,
    };
    client.tracker.setEntryAds(ads);
    final user = _user;
    if (user == null || ads.isEmpty || _sending || !client.hasSession || client._restoring != null) return;
    final body = {'userId':user, ...ads};
    final signature = jsonEncode(Map.fromEntries(body.entries.toList()
        ..sort((a,b) => a.key.compareTo(b.key))));
    if (signature == _sent) return;
    _retry?.cancel();
    unawaited(_send(body, signature, 0));
  }

  Future<void> _send(Map<String,String> body, String signature, int step) async {
    final generation = _generation;
    _sending = true;
    try {
      await client._post('/api/v1/client/accounts/attribution', body, allowEmptyData:true);
      if (_generation != generation) return;
      _sent = signature;
      _sending = false;
      // A late callback may have enriched the payload while uploading.
      publish();
    } catch (_) {
      if (_generation != generation) return;
      _sending = false;
      if (step < _delays.length) {
        _retry = Timer(Duration(seconds:_delays[step]), () => _send(body, signature, step + 1));
      }
    }
  }

  void reset() {
    _generation++;
    _read++;
    _paused = true;
    _sending = false;
    _poll?.cancel();
    _retry?.cancel();
    _fields = const {};
    _server = const {};
    _user = null;
    _sent = null;
  }

  void dispose() {
    reset();
    _closed = true;
    WidgetsBinding.instance.removeObserver(this);
  }
}
