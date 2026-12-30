import 'dart:convert';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'dart:async';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'core.dart';
import 'flutter_tracker.dart';

part 'adjust_attribution.dart';

/// A decoded API response that did not complete the requested operation.
class MpApiException extends StateError {
  MpApiException(super.message, {required this.statusCode, this.code});

  final int statusCode;
  final int? code;
}

/// The old operation was not replayed. A fresh guest is ready for subsequent requests.
class MpAccountDeletedRecovery implements Exception {
  MpAccountDeletedRecovery(this.configuration,this.epoch,this.sequence);
  final JsonMap configuration;
  final int epoch,sequence;
  int get code=>40108;
  bool get sessionRecovered=>true;
  @override String toString()=>'Account deleted; a new guest session is ready. Retry the operation explicitly.';
}

abstract interface class MpSessionStorage {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class SecureMpSessionStorage implements MpSessionStorage {
  const SecureMpSessionStorage([this.storage=const FlutterSecureStorage()]);
  final FlutterSecureStorage storage;
  @override Future<String?> read(String key)=>storage.read(key:key);
  @override Future<void> write(String key,String value)=>storage.write(key:key,value:value);
  @override Future<void> delete(String key)=>storage.delete(key:key);
}

/// Business facade sharing the tracker's actual client and installation identity.
class MpClient {
  MpClient({required this.tracker, required String apiBase, required String appCode,
    int? versionCode, bool monitoringConsent=true, this.guestRestoreMode, this.autoGuestLogin=true, this.webRecovery=false, this.onInitializationError, this.paymentEnvironment='production', String? paymentChannel, JsonMap contextFields=const {}, http.Client? transport, MpSessionStorage? sessionStorage})
    : _base=apiBase.replaceFirst(RegExp(r'/$'), ''), _http=transport??MpTracker.debugHttpClient??http.Client(), _ownsHttp=transport==null&&MpTracker.debugHttpClient==null,
      _sessionStorage=sessionStorage??const SecureMpSessionStorage(),
      _baseContext={'appCode':appCode,'platform':tracker.clientPlatform,'deviceId':tracker.deviceId,
        'versionCode':versionCode ?? tracker.versionCode,if(paymentChannel!=null)'paymentChannel':paymentChannel} {
    if (guestRestoreMode != null && guestRestoreMode != 'same_user_restricted') throw ArgumentError('Invalid guestRestoreMode');
    if (tracker.versionCode == null) throw StateError('Configure tracker appVersionCode before creating MpClient');
    final actualCode = versionCode ?? tracker.versionCode;
    if (tracker.versionCode != null && versionCode != null && tracker.versionCode != versionCode) throw ArgumentError('versionCode differs from tracker build code');
    if (actualCode == null || actualCode<0 || actualCode>2147483647 || appCode.isEmpty) throw ArgumentError('Invalid APP or versionCode');
    tracker.setEntryAds({});
    tracker.setRuleContext({for(final key in ['country','language','channel','adGroup','adCreative']) if(contextFields.containsKey(key)) key:contextFields[key]});
    _sessionKey='mp_client_session_v1:'+base64Url.encode(utf8.encode(jsonEncode([_base,appCode,tracker.clientPlatform,tracker.deviceId,if(tracker.sessionScope.isNotEmpty)tracker.sessionScope])));
    tracker.setRuntimeContext(null,{'user_id':'','ab_snapshot':'{}','config_version':''});
    tracker.setCollectionTokenProvider(tracker.collectionEndpoint == _base ? () => _closed ? null : _token : null);
    _ready=_restore();
    if (tracker.clientPlatform != 3 && autoGuestLogin) {
      _defaultRoutes = _DefaultAdjustRoutes(_acceptSystemLink);
      WidgetsBinding.instance.addObserver(_defaultRoutes!);
      // Reserve the direct cold-start URL before optional cached Adjust callbacks can run.
      _launchRoute = _acceptSystemLink(WidgetsBinding.instance.platformDispatcher.defaultRouteName);
    }
    if (monitoringConsent && tracker.clientPlatform != 3) {
      bindAdjustAdid(() => const MethodChannel('com.adjust.sdk/api').invokeMethod<String>('getAdid'));
      _attribution = _NativeAttribution(this)..start();
    }
    final startupEpoch=_epoch,startupSequence=_sequence;
    _startupReady=Future<void>(()async{
      await _ready;
      if(!autoGuestLogin||_closed||_autoStartupCancelled)return;
      if(_guestLogin!=null){await _guestLogin;return;}
      if(startupEpoch!=_epoch||startupSequence!=_sequence)return;
      await _launchRoute;
      await _claimInFlight?.future;
      if (_restoring != null) {
        try { await _restoring; } catch (_) { /* The caller receives the handoff error. */ }
      }
      if (_closed || _autoStartupCancelled || _epoch != startupEpoch || _sequence != startupSequence) return;
      await initializeSession();
    });
    _startupReady.then<void>((_) {},onError:(Object error,StackTrace stack){initializationError=error;try{onInitializationError?.call(error);}catch(_){}});
  }
  final String paymentEnvironment;
  final String? guestRestoreMode;
  final bool autoGuestLogin;
  final bool webRecovery;
  final void Function(Object error)? onInitializationError;
  Object? initializationError;
  bool _autoGuestEligible=false,_autoStartupCancelled=false;
  late final Future<void> _startupReady;
  Future<JsonMap>? _initialization,_guestLogin;
  final MpTracker tracker;
  final String _base;
  final http.Client _http;
  final bool _ownsHttp;
  final JsonMap _baseContext;
  JsonMap get _context => {..._baseContext, ...tracker.ruleContext};
  _NativeAttribution? _attribution;
  Map<String,String> _linkAds = const {};
  void _clearEntryAds() {
    _linkAds = const {};
    _attribution?.reset();
    tracker.setEntryAds({});
  }
  final MpSessionStorage _sessionStorage;
  late final String _sessionKey;
  late final Future<void> _ready;
  Future<void> _writes=Future<void>.value();
  String? sessionStorageError;
  Future<void> get ready=>_startupReady;
  Future<JsonMap> initializeSession()=>_initialization ??= Future<JsonMap>(()async{
    await _ready;
    if(_closed)throw StateError('Client closed');
    if(_guestLogin!=null)return _guestLogin!;
    if(_token!=null)return refresh();
    if(_autoStartupCancelled)throw StateError('Session initialization superseded by explicit login');
    if(sessionStorageError!=null)throw StateError('Token cache unavailable; retry storage or explicitly login');
    if(!_autoGuestEligible)throw StateError('Login required');
    return loginGuest();
  }).whenComplete((){_initialization=null;});
  bool get hasSession=>_token!=null;
  String? _token;
  Future<void> _restore() async {
    final generation=_epoch;
    try {
      final token=await tracker.measureOperation('client.session_restore', () => _sessionStorage.read(_sessionKey));
      if(!_closed&&generation==_epoch){_token=token==null||token.trim().isEmpty?null:token;_autoGuestEligible=_token==null;}
    } catch(_){sessionStorageError='Token cache unavailable';}
  }
  void Function()? onSessionChanged;
  Future<JsonMap>? _renewal;
  Future<JsonMap>? _deletedRecovery;
  String? _deletedRecoveryToken;
  Future<JsonMap> _recoverDeletedSession() {
    if(_deletedRecovery!=null)return _deletedRecovery!;
    final source=_token;_deletedRecoveryToken=source;
    return _deletedRecovery=Future<JsonMap>(() async {
      if(source==null||_closed||_token!=source)throw StateError('Session changed; discarded recovery');
      var generation=_epoch+1;await setSession(source);
      if(generation!=_epoch||_token!=source)throw StateError('Session changed; discarded recovery');
      final device=_accountBody();if(tracker.clientPlatform==3)device['webContext']=tracker.webIdentityContext;
      final login=await _post('/api/v1/client/accounts/recover-deleted',{'device':device,'deletedToken':source},authenticated:false);
      if(generation!=_epoch)throw StateError('Session changed; discarded recovery');
      _validateGuestRestoreMode(login);final token=login['accessToken'];
      if(token is! String||token.trim().isEmpty)throw StateError('Missing access token');
      generation=_epoch+1;await setSession(token);
      if(generation!=_epoch||_token!=token)throw StateError('Session changed; discarded recovery');
      final configuration=await refresh();
      return {'configuration':configuration,'epoch':_epoch,'sequence':_sequence};
    }).whenComplete((){_deletedRecovery=null;_deletedRecoveryToken=null;});
  }
  int _epoch=0, _sequence=0;
  bool _closed=false;
  Future<void> setSession(String? token) {
    if(_closed)throw StateError('Client closed');
    if(_token!=null) _clearEntryAds();
    if (token != null && token.trim().isNotEmpty) {
      _linksPaused = false;
    } else if (_token != null) {
      _linksPaused = true;
    }
    _epoch++;_sequence++;_token=token==null||token.trim().isEmpty?null:token;
    if (_adjustReader != null) _syncAdjust();
    try { onSessionChanged?.call(); } catch (_) {}
    final value=_token;
    tracker.setRuntimeContext(null,{'user_id':'','ab_snapshot':'{}','config_version':''});
    _writes=_writes.then((_) async {
      await _ready;
      try {
        if(value==null)await _sessionStorage.delete(_sessionKey);
        else await _sessionStorage.write(_sessionKey,value);
        sessionStorageError=null;
      } catch(_){sessionStorageError='Token cache unavailable';try{await _sessionStorage.delete(_sessionKey);}catch(_){} }
    });
    return _writes;
  }
  Future<void> clearLocalSession(){_linksPaused=true;_clearEntryAds();tracker.cancelStartupIdentity();return setSession(null);}
  Future<JsonMap> _post(String path, JsonMap body, {bool authenticated=true, bool allowEmptyData=false, bool includeBody=true}) async {
    if(_closed)throw StateError('Client closed');
    if(!['production','sandbox'].contains(paymentEnvironment))throw ArgumentError('Invalid paymentEnvironment');
    final generation=_epoch;
    await _ready;await _writes;
    if(_closed||generation!=_epoch)throw StateError('Session changed; discarded request');
    final credential=_token;
    if(authenticated && credential==null)throw StateError('Login required');
    final response=await tracker.measureOperation(path.endsWith('/runtime/config')?'client.runtime_config':path.endsWith('/login/guest')?'client.guest_login':'client.request', () => _http.post(Uri.parse('$_base$path'),headers:{if(includeBody)'Content-Type':'application/json','X-Payment-Environment':paymentEnvironment,if(authenticated)'Authorization':'Bearer $credential',if(authenticated&&tracker.recoveryId!=null)'X-Guest-Recovery-Id':tracker.recoveryId!},body:includeBody?jsonEncode(body):null).timeout(const Duration(seconds:15)));
    if(generation!=_epoch)throw StateError('Session changed; discarded response');
    // A claim can report an expired source link without invalidating this device's login.
    final manageSession=authenticated && path!='/api/v1/client/commerce/monitoring/native' && path!='/api/v1/client/accounts/attribution' && path!='/api/v1/client/handoff/claim';
    final Object? decoded;
    try{decoded=jsonDecode(response.body);}catch(_){if(manageSession&&response.statusCode==401){_autoGuestEligible=false;await clearLocalSession();}rethrow;}
    final statusCode = response.statusCode;
    final bodyMap = decoded is Map ? decoded : null;
    final rawCode = bodyMap?['code'];
    final code = rawCode is int ? rawCode : null;
    if(manageSession&&code==40108){
      if(_deletedRecovery!=null&&_deletedRecoveryToken!=_token)throw StateError('Replacement session unavailable');
      final recovered=await _recoverDeletedSession();if(_closed||recovered['epoch']!=_epoch)throw StateError('Session changed; discarded recovery');
      throw MpAccountDeletedRecovery(Map<String,Object?>.from(recovered['configuration'] as Map),_epoch,recovered['sequence'] as int);
    }
    if(manageSession&&(statusCode==401||code==40101||code==40302)){
      _autoGuestEligible=false;
      await clearLocalSession();
      final message = statusCode==401 ? 'Login expired' : bodyMap?['message']?.toString()??'Login expired';
      throw MpApiException(message,statusCode:statusCode,code:code);
    }
    final data = bodyMap?['data'];
    if(statusCode>=200 && statusCode<300 && code==0 && allowEmptyData && data==null){
      return <String,Object?>{};
    }
    if(statusCode<200 || statusCode>=300 || code!=0 || data is! Map){
      final message = bodyMap==null ? 'Invalid response' : bodyMap['message']?.toString()??'Request failed';
      throw MpApiException(message,statusCode:statusCode,code:code);
    }
    return Map<String,Object?>.from(data);
  }
  Future<JsonMap> loginGuest() {
    if(_guestLogin!=null)return _guestLogin!;
    final complete=Completer<JsonMap>();_guestLogin=complete.future;
    _loginGuestImpl().then((value){_guestLogin=null;complete.complete(value);},onError:(Object error,StackTrace stack){_guestLogin=null;complete.completeError(error,stack);});
    return complete.future;
  }
  Future<JsonMap> _loginGuestImpl() async {
    final clearing=guestRestoreMode==null?setSession(null):Future<void>.value(), generation=_epoch;
    await clearing;
    if(generation!=_epoch)throw StateError('Session changed; discarded request');
    final login=await _post('/api/v1/client/users/login/guest',{'channel':_context['channel']??'organic',if(tracker.clientPlatform==3)'webContext':{...tracker.webIdentityContext,if(webRecovery)'recoveryConfirmation':true},if(guestRestoreMode!=null)'guestRestoreMode':guestRestoreMode,'appCode':_context['appCode'],'deviceId':tracker.deviceId,if(tracker.recoveryId!=null)'recoveryId':tracker.recoveryId,'platform':{1:'ios',2:'android',3:'web'}[tracker.clientPlatform],if(_context['country']!=null)'country':_context['country']},authenticated:false);
    if(generation!=_epoch)throw StateError('Session changed; discarded response');
    _validateGuestRestoreMode(login);
    final token=login['accessToken'];if(token is! String||token.trim().isEmpty)throw StateError('Missing access token');
    _autoGuestEligible=false;
    await setSession(token);return refresh();
  }
  JsonMap _accountBody([JsonMap fields=const {}])=>{if(_context['country']!=null)'country':_context['country'],for(final entry in fields.entries) if(entry.key!='guestRestoreMode') entry.key:entry.value,if(guestRestoreMode!=null)'guestRestoreMode':guestRestoreMode,'appCode':_context['appCode'],'deviceId':tracker.deviceId,if(tracker.recoveryId!=null)'recoveryId':tracker.recoveryId,'platform':{1:'ios',2:'android',3:'web'}[tracker.clientPlatform],'channel':_context['channel']??'organic'};
  void _validateGuestRestoreMode(JsonMap login) {
    if(guestRestoreMode!=null && login['guestRestoreMode']!=guestRestoreMode)throw StateError('Unsupported guest restore mode: server did not confirm $guestRestoreMode');
  }
  Future<JsonMap> _changeAccount(String path,JsonMap proof,{bool authenticated=true}) async {
    if(!authenticated){_autoStartupCancelled=true;if(_guestLogin!=null)await setSession(_token);}
    final generation=_epoch;
    final login=await _post('/api/v1/client/accounts/$path',_accountBody(proof),authenticated:authenticated);
    if(generation!=_epoch)throw StateError('Session changed; discarded response');
    _validateGuestRestoreMode(login);
    final token=login['accessToken'];if(token is! String||token.isEmpty)throw StateError('Missing access token');
    await setSession(token);return refresh();
  }
  Future<JsonMap> getAccount()=>_post('/api/v1/client/accounts/current',{});
  Future<JsonMap> requestVerification(String provider,String identifier,String purpose)=>_post('/api/v1/client/accounts/verification',_accountBody({'provider':provider,'identifier':identifier,'purpose':purpose}),authenticated:purpose!='login'&&purpose!='reset');
  Future<JsonMap> loginMethods()=>_post('/api/v1/client/accounts/login-methods',_accountBody({}),authenticated:false);
  Future<JsonMap> oauthChallenge(String provider)=>_post('/api/v1/client/accounts/oauth/challenge',_accountBody({'provider':provider}),authenticated:false);
  Future<JsonMap> loginIdentity(JsonMap proof)=>_changeAccount('login',proof,authenticated:false);
  Future<JsonMap> loginPassword(String email,String password)=>_changeAccount('password/login',{'identifier':email,'password':password},authenticated:false);
  String _handoffHash(String value)=>sha256.convert(utf8.encode(value)).toString();
  Future<JsonMap> _handoff(String action, [JsonMap fields=const {},bool authenticated=false])=>_post('/api/v1/client/handoff/$action',_accountBody(fields),authenticated:authenticated);
  Future<JsonMap> getAppHandoffSource()=>_handoff('current',{},true);
  Future<JsonMap> handoffConfig()=>_handoff('config');
  Future<JsonMap> createAppHandoff({String routeKey='home',JsonMap source=const {}})=>_handoff('create',{'routeKey':routeKey,'source':source},true);
  Future<JsonMap> createWebRecovery() async {
    if(tracker.clientPlatform!=3)throw StateError('Web client required');
    return _handoff('web-recovery/create',{},true);
  }
  Future<List<dynamic>> pendingAppHandoffs() async {
    final value=await _handoff('pending',{},true);return value['claims'] as List<dynamic>? ?? [];
  }
  Future<JsonMap> confirmAppHandoff(String claimId,String pairCode,{required bool approve})=>_handoff('approve',{'claimId':claimId,'pairCode':pairCode,'approve':approve},true);
  Future<JsonMap?> _pendingHandoff() async {final value=await _sessionStorage.read('$_sessionKey:handoff');return value==null?null:Map<String,dynamic>.from(jsonDecode(value) as Map);}
  Future<void> _saveHandoff(JsonMap? value)=>value==null?_sessionStorage.delete('$_sessionKey:handoff'):_sessionStorage.write('$_sessionKey:handoff',jsonEncode(value));
  JsonMap _handoffBody(JsonMap pending)=>{'claimId':pending['claimId'],'verifier':pending['verifier']};
  String _handoffRandom(int length)=>List.generate(length,(_)=>Random.secure().nextInt(256).toRadixString(16).padLeft(2,'0')).join();
  Future<JsonMap> resolveAppHandoff({Uri? uri,String? provider,JsonMap payload=const {}}) async {
    final config=await handoffConfig();if(config['protocolVersion']!=1||config['enabled']!=true)throw StateError('Handoff unavailable');
    String? id;
    if(provider!=null){
      if(provider!=config['provider']||!['appsflyer','adjust'].contains(provider))throw StateError('Provider mismatch');
      final parameter=config['parameter'] as String;
      id=provider=='appsflyer'?(payload[parameter] as String?) : uri?.queryParameters[parameter];
    }else{
      final base=Uri.parse(config['baseUrl'] as String),scheme=config['scheme'] as String? ?? '';
      if(uri==null)throw ArgumentError('Missing URL');
      final custom=scheme.isNotEmpty&&uri.scheme==scheme&&uri.host=='handoff';
      if(custom?uri.queryParameters['appCode']!=_context['appCode']:uri.scheme!='https'||uri.host!=base.host||uri.port!=base.port||uri.path!='/api/v1/public/handoff/${_context['appCode']}')throw StateError('Untrusted handoff URL');
      id=uri.queryParameters['handoffId'];
    }
    if(id==null||!RegExp(r'^[A-Za-z0-9_-]{20,64}$').hasMatch(id))throw ArgumentError('Missing handoff context');
    return {...await _handoff('resolve',{'handoffId':id}),'handoffId':id};
  }
  /// Use autoGuestLogin:false. A late source future still performs the switch.
  Future<void> initializeWithHandoff(Future<String?> source, {void Function()? onRestored}) async {
    await ready;
    if(autoGuestLogin || tracker.clientPlatform==3)throw StateError('Native autoGuestLogin:false required');
    final first=Completer<void>();
    var timedOut=false;
    final timer=Timer(const Duration(seconds:2),(){
      timedOut=true;
      initializeSession().then<void>((_)=>first.complete(),onError:first.completeError);
    });
    Future<void> receive() async {
      try {
        final code=await source;
        timer.cancel();
        if(code!=null && code.isNotEmpty){
          await restoreByHandoffCode(code);
          onRestored?.call();
        }else if(!timedOut){
          await initializeSession();
        }
        if(!timedOut)first.complete();
      } catch(e,st) {
        timer.cancel();
        if(!timedOut){first.completeError(e,st);}else{
          lastHandoffError=e;
          try{onHandoffError?.call(e);}catch(_){}
        }
      }
    }
    unawaited(receive());
    return first.future;
  }
  Object? lastHandoffError;
  void Function(Object error)? onHandoffError;
  void Function(String? previous,String current)? onUserChanged;
  Future<JsonMap>? _restoring;
  String? _restoringCode;
  _AdjustRoutes? _routes;
  _DefaultAdjustRoutes? _defaultRoutes;
  Future<void>? _launchRoute;
  Completer<void>? _claimInFlight;
  String? _adjustTarget, _activeLink;
  bool _linksStopped = false, _linksPaused = false, _linkAccepted = false;
  Completer<String?>? _firstAdjust;
  Map<String,String> _firstAds = const {};
  /// Attach before Adjust.initSdk. Existing callbacks and normal routing are preserved.
  Future<void> initializeWithAdjust(Object config, {required String target,
      Set<String> trustedHosts = const {}}) async {
    if (_closed || _adjustLinks != null || _routes != null || autoGuestLogin ||
        tracker.clientPlatform == 3) throw StateError('Native manual startup required');
    final routes = _AdjustRoutes(config, target, trustedHosts, _attribution?.receive);
    _routes = routes;
    try {
      routes.attach();
      await initializeWithAdjustLinks(routes.links.stream, target: target);
    } catch (_) {
      await stopAdjustLinks();
      rethrow;
    }
  }
  StreamSubscription<String>? _adjustLinks;
  Future<void> initializeWithAdjustLinks(Stream<String> links, {required String target}) async {
    if (_closed || _adjustLinks != null || autoGuestLogin || tracker.clientPlatform == 3) {
      throw StateError('Native autoGuestLogin:false and a single link source required');
    }
    _linksStopped = false;
    _adjustTarget = target;
    final first = _firstAdjust = Completer<String?>();
    _adjustLinks = links.listen(_acceptSystemLink, onError: _reportLinkError);
    await initializeWithHandoff(first.future, onRestored: () {
      _applyEntryAds(_firstAds);
      _firstAds = const {};
    });
  }
  Future<void> stopAdjustLinks() async {
    _linksStopped = true;
    _firstAdjust = null;
    _adjustTarget = null;
    _firstAds = const {};
    if (_defaultRoutes != null) WidgetsBinding.instance.removeObserver(_defaultRoutes!);
    _defaultRoutes = null;
    _routes?.detach();
    _routes = null;
    await _adjustLinks?.cancel();
    _adjustLinks = null;
  }
  void _applyEntryAds(Map<String,String> ads) {
    if(_closed || ads.isEmpty) return;
    final old = (_context['channel'] ?? 'organic').toString().toLowerCase();
    if (!{'','organic','direct'}.contains(old) && _attribution?.channel != old) return;
    _linkAds = ads;
    tracker.setEntryAds(ads);
    _attribution?.publish();
  }
  void _reportLinkError(Object error) {
    if (_closed) return;
    lastHandoffError = error;
    try { onHandoffError?.call(error); } catch (_) {}
  }

  /// Called by both Adjust readers and the Flutter lifecycle. A full link is never persisted.
  Future<void> _acceptAdjustLink(String raw) async {
    if (_linkAccepted || _activeLink != null) return;
    await _acceptSystemLink(raw);
  }

  Future<void> _acceptSystemLink(String raw) async {
    if (_closed || _linksPaused || _linksStopped || tracker.clientPlatform == 3) return;
    if (!autoGuestLogin && _adjustTarget == null && !hasSession) return;
    try {
      await _consumeAdjustLink(raw, _adjustTarget, automatic: true);
    } catch (error) {
      _reportLinkError(error);
    }
  }

  /// Accept a direct OS link or an Adjust wrapper. Never log the input URI.
  Future<bool> handleAdjustLink(String input, {required String target}) =>
      _consumeAdjustLink(input, target, automatic: false);

  Future<bool> _consumeAdjustLink(String input, String? target, {required bool automatic}) async {
    if (_closed || tracker.clientPlatform == 3 || (_adjustTarget != null && target != _adjustTarget)) return false;
    final link = _parseAdjustLink(input, target);
    if (link == null) return false;
    final code = link.code;
    if (code == null) {
      if (_restoring == null && _activeLink == null) _applyEntryAds(link.ads);
      return false;
    }
    final digest = _handoffHash('$_sessionKey:$code');
    if (_activeLink != null || _restoring != null) return digest == _activeLink || code == _restoringCode;
    final generation = _epoch;
    _activeLink = digest;
    final claim = _claimInFlight = Completer<void>();
    try {
      final key = '$_sessionKey:adjust_links';
      final saved = (await _sessionStorage.read(key) ?? '').split(',').where((v) => v.isNotEmpty);
      if (saved.contains(digest)) return true;
      if (_closed || (automatic && (_linksStopped || _linksPaused))) return false;
      await _sessionStorage.write(key, [digest, ...saved.take(63)].join(','));
      if (_closed || (automatic && (_linksStopped || _linksPaused)) ||
          (_epoch != generation && _guestLogin == null && _initialization == null)) return false;
      _linkAccepted = true;
      final first = _firstAdjust;
      if (automatic && first != null && !first.isCompleted) {
        _firstAdjust = null;
        _firstAds = link.ads;
        first.complete(code);
      } else {
        await restoreByHandoffCode(code);
        _applyEntryAds(link.ads);
      }
      return true;
    } finally {
      _activeLink = null;
      _claimInFlight = null;
      claim.complete();
    }
  }

  ({String? code, Map<String,String> ads})? _parseAdjustLink(String input, String? target) {
    if (input.isEmpty || input.length > 8192) return null;
    try {
      String unpack(String raw) => raw.contains('://') ? raw : Uri.decodeComponent(raw);
      bool matchesApp(Map<String,List<String>> params) => !params.containsKey('appCode') ||
          params['appCode']!.length == 1 && params['appCode']!.single == _baseContext['appCode'];
      final outer = Uri.parse(unpack(input));
      final query = outer.queryParametersAll;
      final links = [...?query['deep_link'], ...?query['adj_deep_link']];
      if (outer.userInfo.isNotEmpty || !matchesApp(query) || links.length > 1) return null;
      if (links.isNotEmpty) {
        final trusted = _routes?.trusted.contains(outer.host) ??
            RegExp(r'^(app\.adjust\.com|[a-z0-9-]+\.(go\.link|adj\.st))$').hasMatch(outer.host);
        if (outer.scheme != 'https' || outer.port != 443 || !trusted ||
            outer.hasFragment || query.containsKey('mp_handoff')) return null;
      }
      final raw = unpack(links.isEmpty ? input : links.single);
      final uri = Uri.parse(raw);
      final fields = uri.queryParametersAll;
      if (uri.host.isEmpty || uri.userInfo.isNotEmpty || !uri.hasScheme || !matchesApp(fields) ||
          const {'http','file','javascript','data','intent','content','about'}.contains(uri.scheme) ||
          fields.containsKey('deep_link') || fields.containsKey('adj_deep_link')) return null;
      if (target == null) {
        final path = raw.split('#').first.split('?').first;
        if (uri.scheme == 'https' || uri.authority != 'handoff' ||
            !{'${uri.scheme}://handoff','${uri.scheme}://handoff/'}.contains(path) || !fields.containsKey('appCode')) return null;
      } else if (raw.split('#').first.split('?').first != target) {
        return null;
      }
      if (uri.hasFragment && !uri.fragment.startsWith('mp_handoff=')) return null;
      final codes = [...?fields['mp_handoff'],
        if (uri.fragment.startsWith('mp_handoff=')) uri.fragment.substring('mp_handoff='.length)];
      if (codes.length > 1 || codes.isNotEmpty && !RegExp(r'^[A-Za-z0-9_-]{20,64}$').hasMatch(codes.single)) return null;
      final ads = Map<String,String>.of(readAdjustAds(query, fields));
      if (codes.isNotEmpty) ads.removeWhere((_, value) => value.contains(codes.single));
      return (code: codes.isEmpty ? null : codes.single, ads: ads);
    } on FormatException { return null; } on ArgumentError { return null; }
  }
  Future<JsonMap> restoreByHandoffCode(String code,{bool confirmPaidSwitch=false}){
    if(_restoring!=null){
      if(code==_restoringCode)return _restoring!;
      return Future.error(StateError('Another handoff is running'));
    }
    lastHandoffError=null;
    _restoringCode=code;
    return _restoring=_restoreCode(code,confirmPaidSwitch).whenComplete((){
      _restoring=null;_restoringCode=null;
      _attribution?.publish();
    });
  }
  Future<JsonMap> _restoreCode(String code,bool confirm) async {
    if(!RegExp(r'^[A-Za-z0-9_-]{20,64}$').hasMatch(code))throw ArgumentError('Invalid handoff code');
    await _ready;
    final starting=_initialization;
    if(starting!=null)await starting;
    final guest=_guestLogin;
    if(guest!=null)await guest;
    if(_closed||sessionStorageError!=null)throw StateError('Session unavailable');
    final claim=await beginAppHandoff(code);
    if(claim['delayedHandoff']!=true)throw StateError('Server upgrade required');
    if(claim['currentAccountType']=='same'){
      await cancelAppHandoff();
      return getAccount();
    }
    if (claim['currentAccountType'] != null && claim['currentAccountType'] != (hasSession ? 'guest' : 'none')) {
      await cancelAppHandoff();
      throw StateError('Account switch unavailable');
    }
    if(!['approved','delivered','acknowledged','recovery_expired'].contains(claim['status'])){
      throw StateError('Handoff unavailable');
    }
    final login=await completeAppHandoff(switchConfirmed:true,confirmPaidSwitch:confirm);
    final uid=login['userId'] as String;
    try{onUserChanged?.call(claim['previousUserId'] as String?,uid);}catch(_){}
    return login;
  }
  Future<JsonMap> beginAppHandoff(String handoffId) async {
    if(tracker.clientPlatform==3)throw StateError('Native client required');
    return _beginHandoff(handoffId);
  }
  Future<JsonMap> beginWebRecovery(String handoffId) async {
    if(tracker.clientPlatform!=3)throw StateError('Web client required');
    if(!RegExp(r'^[A-Za-z0-9_-]{20,64}$').hasMatch(handoffId))throw ArgumentError('Invalid recovery identifier');
    _autoStartupCancelled=true;
    final startupGuest=_guestLogin;
    if(startupGuest!=null){try{await startupGuest;}catch(_){}}
    return _beginHandoff(handoffId);
  }
  Future<JsonMap> _beginHandoff(String handoffId) async {
    await _ready;await _writes;
    final generation=_epoch;
    var p=await _pendingHandoff();
    final created = p == null;
    if(p==null){final raw=_handoffRandom(16);p={'claimId':'${raw.substring(0,8)}-${raw.substring(8,12)}-${raw.substring(12,16)}-${raw.substring(16,20)}-${raw.substring(20)}','handoffId':handoffId,'verifier':_handoffRandom(32),'oldTokenHash':_handoffHash(_token??'')};}
    if(generation!=_epoch)throw StateError('Session changed');
    if(p['handoffId']!=handoffId)throw StateError('Cancel existing handoff first');
    await _saveHandoff(p);
    if(generation!=_epoch||p['oldTokenHash']!=_handoffHash(_token??''))throw StateError('Session changed');
    try {
      return await _handoff('claim',{'claimId':p['claimId'],'handoffId':handoffId,'challenge':_handoffHash(p['verifier'] as String)},hasSession);
    } catch (_) {
      if (created && generation == _epoch && (await _pendingHandoff())?['claimId'] == p['claimId']) await _saveHandoff(null);
      rethrow;
    }
  }
  void _applyHandoff(JsonMap account){
    _clearEntryAds();
    final uid=account['userId'] as String;
    final attrs=account['acquisition'];
    tracker.setRuntimeContext(uid,{if(attrs is Map)...Map<String,dynamic>.from(attrs),'user_id':uid,'ab_snapshot':'{}','config_version':''});
    _attribution?.identify(uid,attrs);
  }
  Future<JsonMap> appHandoffStatus() async {final p=await _pendingHandoff();if(p==null)throw StateError('No pending handoff');return _handoff('status',_handoffBody(p));}
  Future<void> cancelAppHandoff() async {final p=await _pendingHandoff();if(p==null)return;await _handoff('cancel',_handoffBody(p));await _saveHandoff(null);}
  Future<JsonMap> completeAppHandoff({required bool switchConfirmed,bool confirmPaidSwitch=false}) async {
    await _ready;await _writes;if(!switchConfirmed)throw StateError('Explicit switch confirmation required');
    final p=await _pendingHandoff();if(p==null)throw StateError('No pending handoff');
    final current=_handoffHash(_token??''),generation=_epoch;
    if(current!=p['oldTokenHash']&&current!=p['newTokenHash'])throw StateError('Session changed; start a new handoff');
    final body={..._handoffBody(p),'switchConfirmed':true,if(confirmPaidSwitch)'confirmPaidSwitch':true};
    final state=await _handoff('status',body);
    if(['acknowledged','delivered','recovery_expired'].contains(state['status'])&&current==p['newTokenHash']){final account=await getAccount();if(account['userId']!=p['newUserId'])throw StateError('Handoff account mismatch');_applyHandoff(account);if(state['status']!='acknowledged')await _handoff('ack',body,true);await _saveHandoff(null);return account;}
    final login=await _handoff('redeem',body);final credential=login['accessToken'];
    if(credential is! String||credential.isEmpty||login['userId'] is! String)throw StateError('Invalid handoff session');
    p['newTokenHash']=_handoffHash(credential);p['newUserId']=login['userId'];await _saveHandoff(p);
    if(generation!=_epoch)throw StateError('Session changed');
    final persist=_writes.then((_) async {
      if(generation!=_epoch)throw StateError('Session changed before persistence');
      await _sessionStorage.write(_sessionKey,credential);
    });
    _writes=persist.then<void>((_) {},onError:(Object _,StackTrace __) {});
    await persist;
    if(generation!=_epoch)throw StateError('Session changed during persistence');
    _clearEntryAds();
    _token=credential;_epoch++;_sequence++;sessionStorageError=null;
    if (_adjustReader != null) _syncAdjust();
    tracker.setRuntimeContext(null,{'user_id':'','ab_snapshot':'{}','config_version':''});try{onSessionChanged?.call();}catch(_){}
    final account=await getAccount();if(account['userId']!=login['userId'])throw StateError('Handoff account mismatch');
    _applyHandoff(account);
    await _handoff('ack',body,true);await _saveHandoff(null);return login;
  }
  Future<JsonMap> reportAppHandoff(String eventType,{String? handoffId,String? eventId}) {
    final raw=_handoffRandom(16);final id=eventId??'${raw.substring(0,8)}-${raw.substring(8,12)}-${raw.substring(12,16)}-${raw.substring(16,20)}-${raw.substring(20)}';
    return _handoff('event',{'eventType':eventType,'handoffId':handoffId??'','eventId':id});
  }
  Future<JsonMap> loginOrBindIdentity(JsonMap proof) async {
    final requestEpoch=_epoch;
    final login=await _post('/api/v1/client/accounts/login-or-bind',_accountBody(proof));
    if(requestEpoch!=_epoch)throw StateError('Session changed; discarded response');
    _validateGuestRestoreMode(login);
    final token=login['accessToken'],user=login['userId'],action=login['action'];
    if(token is! String || token.trim().isEmpty || user is! String || user.isEmpty || !['guest_upgraded','existing_account_login',if(guestRestoreMode!=null)'account_reauthenticated'].contains(action) || login['accountSwitched'] != (action=='existing_account_login'))throw StateError('Invalid identity resolution');
    final generation=_epoch+1;await setSession(token);
    if(_closed || generation!=_epoch || _token!=token)throw StateError('Session changed; discarded response');
    tracker.setRuntimeContext(user,{'user_id':user,'ab_snapshot':'{}','config_version':''});
    JsonMap? configuration;
    try {configuration=await refresh();}
    catch (_) {if(_closed || generation!=_epoch || _token==null)rethrow;}
    if(_closed || generation!=_epoch)throw StateError('Session changed; discarded response');
    return {...login,'configuration':configuration,'configurationRefreshRequired':configuration==null};
  }
  Future<JsonMap> bindIdentity(JsonMap proof)=>_changeAccount('bind',proof);
  Future<JsonMap> replaceIdentity(JsonMap previous,JsonMap replacement)=>_changeAccount('replace',{'previous':_accountBody(previous),'replacement':_accountBody(replacement)});
  Future<JsonMap> unbindIdentity(JsonMap proof)=>_changeAccount('unbind',proof);
  Future<JsonMap> renewSession()=>_renewal ??= _changeAccount('session/refresh',{}).catchError((Object error){if(error is MpAccountDeletedRecovery&&!_closed&&error.epoch==_epoch)return error.configuration;throw error;}).whenComplete(() { _renewal=null; });
  Future<JsonMap> renewSessionForBusiness(String connectionId) async {
    await renewSession();return businessTicket(connectionId);
  }
  Future<JsonMap> loginBusiness(String connectionId,Future<JsonMap> Function(String ticket) exchangeTicket) async {
    final generation=_epoch;
    final payload=await businessTicket(connectionId);
    if(_closed||generation!=_epoch)throw StateError('Session changed; discarded business ticket');
    final ticket=payload['ticket'];if(ticket is! String || ticket.trim().isEmpty)throw StateError('Missing ticket');
    final result=await exchangeTicket(ticket);
    if(_closed||generation!=_epoch)throw StateError('Session changed; discarded business response');
    return result;
  }
  Future<JsonMap> logout({bool allDevices=false})=>_changeAccount('logout${allDevices?'?allDevices=true':''}',{});
  Future<JsonMap> getSessions()=>_post('/api/v1/client/accounts/sessions',{});
  Future<JsonMap> revokeSession(String id)=>_post('/api/v1/client/accounts/sessions/revoke',{'sessionId':id});
  Future<JsonMap> businessTicket(String id)=>_post('/api/v1/client/accounts/business-ticket',{'connectionId':id});
  Future<JsonMap> resetPassword(JsonMap proof)=>_post('/api/v1/client/accounts/password/reset',_accountBody(proof),authenticated:false);
  Future<JsonMap> deletionPrecheck()=>_post('/api/v1/client/accounts/deletion/precheck',{});
  Future<JsonMap> deleteAccount(JsonMap proof) async {
    final generation=_epoch;final result=await _post('/api/v1/client/accounts/deletion',_accountBody(proof));if(generation!=_epoch)throw StateError('Session changed; discarded response');await clearLocalSession();return result;
  }
  Future<JsonMap> deletionStatus(JsonMap receipt)=>_post('/api/v1/client/accounts/deletion/status',receipt,authenticated:false);
  Future<String?> Function()? _adjustReader;
  int _adjustRun = 0;
  void bindAdjustAdid(Future<String?> Function()? reader) {
    if (reader == null && _attribution != null) {
      _attribution?.dispose();
      _attribution = null;
      tracker.setEntryAds(_linkAds);
    }
    _adjustReader = reader;
    _syncAdjust();
  }
  Future<void> _syncAdjust() async {
    final run = ++_adjustRun;
    final reader = _adjustReader;
    await _ready;
    final session = _token;
    if (session == null || tracker.clientPlatform == 3) return;
    bool valid() => !_closed && run == _adjustRun && _token == session;
    for (final delay in [0,3,12,45,240]) {
      if (delay > 0) await Future<void>.delayed(Duration(seconds: delay));
      if (!valid()) return;
      try {
        final id = reader == null ? null : await reader().timeout(const Duration(seconds: 5));
        if (!valid()) return;
        if (reader != null && (id == null || !RegExp(r'^[0-9a-fA-F]{32}$').hasMatch(id))) continue;
        final data = await _post('/api/v1/client/commerce/monitoring/native', {
          'appCode': _baseContext['appCode'], 'platform': tracker.clientPlatform,
          'consent': reader != null, if (id != null) 'adjustAdid': id,
        });
        if (reader == null || data['registered'] == true) return;
      } catch (_) { /* Retry independently of checkout. */ }
    }
  }
  Future<JsonMap> getUserInfo() async {await _ready;if(autoGuestLogin&&!_autoStartupCancelled&&_token==null&&(_guestLogin!=null||_autoGuestEligible))return Map<String,Object?>.from((await loginGuest())['user'] as Map);try{return await _post('/api/v1/client/runtime/user',_context);}on MpAccountDeletedRecovery catch(e){if(_closed||e.epoch!=_epoch)rethrow;return Map<String,Object?>.from(e.configuration['user'] as Map);}}
  Future<JsonMap> refresh() async {
    await _ready;if(autoGuestLogin&&!_autoStartupCancelled&&_token==null&&(_guestLogin!=null||_autoGuestEligible))return loginGuest();
    if (_adjustReader != null) _syncAdjust();
    final request=++_sequence;
    final JsonMap value;
    try{value=await _post('/api/v1/client/runtime/config',_context);}on MpAccountDeletedRecovery catch(e){if(_closed||e.epoch!=_epoch||e.sequence!=_sequence)rethrow;return e.configuration;}
    if(request!=_sequence)throw StateError('Superseded response');
    final user=value['user'] as Map;
    final account=user['account'];
    final acquisition=account is Map?account['acquisition']:null;
    tracker.setRuntimeContext(user['userId'] as String,{if(acquisition is Map)...Map<String,dynamic>.from(acquisition),'user_id':user['userId'],'ab_snapshot':jsonEncode(value['experiments']??{}),'config_version':value['configVersion']});
    _attribution?.identify(user['userId'] as String,acquisition);
    return value;
  }
  void close(){if(_closed)return;_attribution?.dispose();_clearEntryAds();unawaited(stopAdjustLinks());tracker.cancelStartupIdentity();try { onSessionChanged?.call(); } catch (_) {}_closed=true;_epoch++;_sequence++;_token=null;tracker.setRuntimeContext(null,{'user_id':'','ab_snapshot':'{}','config_version':''});if(_ownsHttp)_http.close();}
  Future<JsonMap> post(String path, JsonMap body, {bool allowEmptyData=false, bool includeBody=true}) => _post(path, body, allowEmptyData:allowEmptyData, includeBody:includeBody);
}

class _DefaultAdjustRoutes with WidgetsBindingObserver {
  _DefaultAdjustRoutes(this.receive);
  final Future<void> Function(String) receive;
  @override
  Future<bool> didPushRouteInformation(RouteInformation routeInformation) async {
    unawaited(receive(routeInformation.uri.toString()));
    return false;
  }
  @override
  Future<bool> didPushRoute(String route) async {
    unawaited(receive(route));
    return false;
  }
}

class _AdjustRoutes with WidgetsBindingObserver {
  _AdjustRoutes(this.config, this.target, Set<String> hosts, this.attribution) : trusted = Set.of(hosts);
  void Function(Object?)? attribution;
  dynamic previousAttribution;
  late final void Function(Object?) attributionCallback = (value) {
    try { attribution?.call(value); } finally { previousAttribution?.call(value); }
  };
  final dynamic config;
  final String target;
  final Set<String> trusted;
  final links = StreamController<String>();
  void Function(String?)? previous;
  late final void Function(String?) callback = (value) {
    if(!links.isClosed) receive(value);
    previous?.call(value);
  };
  void receive(String? raw) {
    if (raw == null || raw.length > 8192 || links.isClosed) return;
    final uri = Uri.tryParse(raw);
    if (uri == null || uri.userInfo.isNotEmpty) return;
    if (raw.split('#').first.split('?').first == target ||
        (uri.scheme == 'https' && uri.port == 443 && trusted.contains(uri.host))) {
      links.add(raw);
    }
  }
  bool installed = false;
  void attach() {
    previous = config.deferredDeeplinkCallback as void Function(String?)?;
    config.deferredDeeplinkCallback = callback;
    installed = true;
    if (attribution != null) {
      try {
        previousAttribution = config.attributionCallback;
        config.attributionCallback = attributionCallback;
      } on NoSuchMethodError {
        // Older wrappers only expose the deferred deeplink hook.
        attribution = null;
      }
    }
    WidgetsBinding.instance.addObserver(this);
    receive(WidgetsBinding.instance.platformDispatcher.defaultRouteName);
  }
  @override
  Future<bool> didPushRouteInformation(RouteInformation routeInformation) async {
    receive(routeInformation.uri.toString());
    return false;
  }
  @override
  Future<bool> didPushRoute(String route) async {
    receive(route);
    return false;
  }
  void detach() {
    if (installed) {
      WidgetsBinding.instance.removeObserver(this);
      if (attribution != null) {
        attribution = null;
        if (identical(config.attributionCallback, attributionCallback)) {
          config.attributionCallback = previousAttribution;
        }
      }
      if (identical(config.deferredDeeplinkCallback, callback)) {
        config.deferredDeeplinkCallback = previous;
      }
    }
    unawaited(links.close());
  }
}

Map<String,String> readAdjustAds(Map<String,List<String>> outer, Map<String,List<String>> inner) {
  const keys = {
    'channel':['channel','utm_source','network','adj_network','source'],
    'campaign':['campaign','utm_campaign','adj_campaign'],
    'adgroup':['adgroup','adj_adgroup','adset','utm_term'],
    'creative':['creative','adj_creative','utm_content'],
    'campaign_id':['campaign_id','adj_campaign_id'],
    'adgroup_id':['adgroup_id','adset_id'],
    'creative_id':['creative_id','ad_id'],
  };
  for (final source in [outer,inner]) {
    final result=<String,String>{};
    for (final entry in keys.entries) {
      for (final key in entry.value) {
        final values=source[key];
        if (values==null || values.length!=1) continue;
        final v=values.single.trim();
        if(v.isEmpty || v.length>(entry.key=='channel' ? 64 : 200) ||
            RegExp(r'[{}\x00-\x1f]|mp_handoff|handoffid|access_token|purchasetoken|deep_link|://|%3a%2f%2f|^__.*__$',
                caseSensitive:false).hasMatch(v)) continue;
        result[entry.key]=v;
        break;
      }
    }
    if(_paidChannel(result['channel'])) return result;
  }
  return {};
}
