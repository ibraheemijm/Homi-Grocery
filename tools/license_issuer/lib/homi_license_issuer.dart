import 'dart:convert';
import 'dart:math';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';

const _hreqFormat = 'HOMI_ACTIVATION_REQUEST';
const _hlicFormat = 'HOMI_LICENSE_FILE';
const _spkiPrefix = <int>[
  0x30, 0x2a, 0x30, 0x05, 0x06, 0x03,
  0x2b, 0x65, 0x70, 0x03, 0x21, 0x00,
];

final _uuidPattern = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  caseSensitive: false,
);

/// طلب جهاز تم التحقق من توقيعه وبصمة مفتاحه العام.
class VerifiedActivationRequest {
  const VerifiedActivationRequest({
    required this.requestId,
    required this.deviceId,
    required this.platform,
    required this.architecture,
    required this.deviceLabel,
    required this.publicKeyRaw,
    required this.keyFingerprint,
    required this.customerName,
    required this.customerPhone,
    required this.requestedPlan,
    required this.createdAt,
    required this.payload,
  });

  final String requestId;
  final String deviceId;
  final String platform;
  final String architecture;
  final String deviceLabel;
  final List<int> publicKeyRaw;
  final String keyFingerprint;
  final String customerName;
  final String customerPhone;
  final String requestedPlan;
  final DateTime createdAt;
  final Map<String, dynamic> payload;

  /// يتحقق محليًا من توقيع HREQ دون أي اتصال شبكي.
  static Future<VerifiedActivationRequest> parse(
    List<int> fileBytes, {
    DateTime Function()? clock,
  }) async {
    if (fileBytes.isEmpty || fileBytes.length > 256 * 1024) {
      throw const FormatException('حجم ملف HREQ غير صالح.');
    }

    final decoded = _decodeJson(fileBytes, 'ملف HREQ ليس JSON صالحًا.');
    if (decoded['format'] != _hreqFormat ||
        decoded['format_version'] != 1 ||
        decoded['payload'] is! String ||
        decoded['signature'] is! String) {
      throw const FormatException('صيغة ملف HREQ أو إصداره غير مدعوم.');
    }

    final payloadBytes = _decodeBase64Url(decoded['payload'] as String);
    final signatureBytes = _decodeBase64Url(decoded['signature'] as String);
    if (payloadBytes.isEmpty ||
        payloadBytes.length > 128 * 1024 ||
        signatureBytes.length != 64) {
      throw const FormatException('محتوى HREQ أو توقيعه غير صالح.');
    }

    final payloadValue = _decodeJson(
      payloadBytes,
      'بيانات طلب التفعيل الداخلية غير صالحة.',
    );
    final deviceValue = payloadValue['device'];
    final customerValue = payloadValue['customer'];
    if (deviceValue is! Map<String, dynamic> ||
        customerValue is! Map<String, dynamic>) {
      throw const FormatException('بيانات الجهاز أو العميل غير مكتملة في HREQ.');
    }

    final requestId = payloadValue['request_id'];
    final productKey = payloadValue['product_key'];
    final deviceId = deviceValue['device_id'];
    final platform = deviceValue['platform'];
    final architecture = deviceValue['architecture'];
    final deviceLabel = deviceValue['device_label'];
    final publicKeyText = deviceValue['public_key'];
    final fingerprint = deviceValue['key_fingerprint'];
    final customerName = customerValue['display_name'];
    final customerPhone = customerValue['phone'];
    final requestedPlan = customerValue['requested_plan'];
    final createdAtText = payloadValue['created_at'];

    if (requestId is! String ||
        !_uuidPattern.hasMatch(requestId) ||
        productKey != 'homi-grocery' ||
        deviceId is! String ||
        !_uuidPattern.hasMatch(deviceId) ||
        platform is! String ||
        !const {'android', 'windows', 'linux'}.contains(platform) ||
        architecture is! String ||
        !RegExp(r'^[a-z0-9][a-z0-9._-]{1,31}$').hasMatch(architecture) ||
        deviceLabel is! String ||
        deviceLabel.trim().isEmpty ||
        publicKeyText is! String ||
        fingerprint is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(fingerprint) ||
        customerName is! String ||
        customerName.trim().length < 2 ||
        customerPhone is! String ||
        !RegExp(r'^\+[1-9][0-9]{7,14}$').hasMatch(customerPhone) ||
        requestedPlan is! String ||
        !const {'monthly', 'annual', 'lifetime'}.contains(requestedPlan) ||
        createdAtText is! String) {
      throw const FormatException('حقول طلب التفعيل لا تطابق صيغة HREQ المعتمدة.');
    }

    final publicKeyRaw = _decodeBase64Url(publicKeyText);
    if (publicKeyRaw.length != 32) {
      throw const FormatException('مفتاح الجهاز العام ليس Ed25519 بطول 32 بايت.');
    }
    final calculatedFingerprint = crypto.sha256.convert(publicKeyRaw).toString();
    if (calculatedFingerprint != fingerprint) {
      throw const FormatException('بصمة مفتاح الجهاز لا تطابق المفتاح العام في الطلب.');
    }

    final createdAt = DateTime.tryParse(createdAtText);
    if (createdAt == null || !createdAtText.endsWith('Z')) {
      throw const FormatException('تاريخ إنشاء HREQ يجب أن يكون UTC صالحًا.');
    }
    final now = (clock ?? DateTime.now)().toUtc();
    if (createdAt.toUtc().isAfter(now.add(const Duration(minutes: 5)))) {
      throw const FormatException('تاريخ طلب التفعيل يقع في المستقبل.');
    }

    final digest = crypto.sha256.convert(payloadBytes).toString();
    final publicKey = SimplePublicKey(
      publicKeyRaw,
      type: KeyPairType.ed25519,
    );
    final valid = await Ed25519().verify(
      utf8.encode('HOMI_HREQ_V1\n$digest'),
      signature: Signature(signatureBytes, publicKey: publicKey),
    );
    if (!valid) {
      throw const FormatException('توقيع HREQ غير صحيح؛ لا يمكن إثبات ملكية الجهاز.');
    }

    return VerifiedActivationRequest(
      requestId: requestId,
      deviceId: deviceId,
      platform: platform,
      architecture: architecture,
      deviceLabel: deviceLabel,
      publicKeyRaw: List<int>.unmodifiable(publicKeyRaw),
      keyFingerprint: fingerprint,
      customerName: customerName.trim(),
      customerPhone: customerPhone,
      requestedPlan: requestedPlan,
      createdAt: createdAt.toUtc(),
      payload: Map<String, dynamic>.unmodifiable(payloadValue),
    );
  }
}

enum LicenseTerm {
  days30,
  days90,
  days180,
  year,
  custom,
  lifetime,
}

/// نتيجة إصدار HLIC مع المفتاح العام الذي يجب إضافته إلى إعداد بناء التطبيق.
class IssuedHomiLicense {
  const IssuedHomiLicense({
    required this.fileBytes,
    required this.licenseId,
    required this.keyId,
    required this.startsAt,
    required this.endsAt,
    required this.planKey,
    required this.publicKeyDer,
  });

  final List<int> fileBytes;
  final String licenseId;
  final String keyId;
  final DateTime startsAt;
  final DateTime? endsAt;
  final String planKey;
  final List<int> publicKeyDer;

  /// القيمة الجاهزة لتغذية HOMI_LICENSE_TRUSTED_PUBLIC_KEYS_B64.
  String get trustedPublicKeysEnvironmentValue => base64Encode(
        utf8.encode(jsonEncode({keyId: base64Encode(publicKeyDer)})),
      );
}

class IssuerKeyVault {
  IssuerKeyVault._(this.keyId, this.signingKeyPair, this.publicKeyDer);

  static const _iterations = 310000;
  static const _aadPrefix = 'HOMI_ISSUER_KEY_V1:';
  final String keyId;
  final SimpleKeyPair signingKeyPair;
  final List<int> publicKeyDer;

  static Future<IssuerKeyVault> create({
    required String path,
    required String keyId,
    required String passphrase,
  }) async {
    _validateVaultInput(path, keyId, passphrase);
    final file = File(path);
    if (await file.exists()) throw const FileSystemException('ملف الخزنة موجود بالفعل.');
    final pair = await Ed25519().newKeyPair();
    final seed = (await pair.extract()).bytes;
    final public = await pair.extractPublicKey();
    final publicDer = <int>[..._spkiPrefix, ...public.bytes];
    final salt = _randomBytes(16);
    final nonce = _randomBytes(12);
    final key = await _deriveVaultKey(passphrase, salt);
    final box = await AesGcm.with256bits().encrypt(
      seed,
      secretKey: key,
      nonce: nonce,
      aad: utf8.encode('$_aadPrefix$keyId'),
    );
    final record = {
      'format': 'HOMI_ISSUER_PRIVATE_KEY',
      'version': 1,
      'key_id': keyId,
      'kdf': 'PBKDF2-HMAC-SHA256',
      'kdf_iterations': _iterations,
      'cipher': 'AES-256-GCM',
      'salt': base64Encode(salt),
      'nonce': base64Encode(nonce),
      'ciphertext': base64Encode(box.cipherText),
      'mac': base64Encode(box.mac.bytes),
      'public_key_der': base64Encode(publicDer),
    };
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp-${base64UrlEncode(_randomBytes(8))}');
    try {
      await temp.writeAsString(jsonEncode(record), flush: true);
      await temp.rename(file.path);
    } on Object {
      if (await temp.exists()) await temp.delete();
      rethrow;
    }
    return IssuerKeyVault._(keyId, pair, List.unmodifiable(publicDer));
  }

  static Future<IssuerKeyVault> open({
    required String path,
    required String passphrase,
  }) async {
    if (passphrase.length < 12) throw const FormatException('عبارة المرور قصيرة جدًا.');
    final bytes = await File(path).readAsBytes();
    if (bytes.isEmpty || bytes.length > 64 * 1024) {
      throw const FormatException('حجم ملف الخزنة غير صالح.');
    }
    final record = _decodeJson(bytes, 'ملف الخزنة غير صالح.');
    final id = record['key_id'];
    if (record['format'] != 'HOMI_ISSUER_PRIVATE_KEY' ||
        record['version'] != 1 ||
        record['kdf'] != 'PBKDF2-HMAC-SHA256' ||
        record['kdf_iterations'] != _iterations ||
        record['cipher'] != 'AES-256-GCM' ||
        id is! String ||
        !RegExp(r'^[A-Za-z0-9._-]{1,64}$').hasMatch(id)) {
      throw const FormatException('إعدادات خزنة المفاتيح غير مدعومة.');
    }
    final salt = _decodeStored(record['salt']);
    final nonce = _decodeStored(record['nonce']);
    final cipher = _decodeStored(record['ciphertext']);
    final mac = _decodeStored(record['mac']);
    final expected = _decodeStored(record['public_key_der']);
    if (salt.length != 16 || nonce.length != 12 || cipher.length != 32 ||
        mac.length != 16 || expected.length != 44 ||
        !_sameBytes(expected.sublist(0, 12), _spkiPrefix)) {
      throw const FormatException('محتويات خزنة المفاتيح غير مكتملة.');
    }
    final key = await _deriveVaultKey(passphrase, salt);
    late final List<int> seed;
    try {
      seed = await AesGcm.with256bits().decrypt(
        SecretBox(cipher, nonce: nonce, mac: Mac(mac)),
        secretKey: key,
        aad: utf8.encode('$_aadPrefix$id'),
      );
    } on Object {
      throw const FormatException('عبارة المرور غير صحيحة أو الخزنة معدلة.');
    }
    if (seed.length != 32) throw const FormatException('بذرة المفتاح الخاص غير صالحة.');
    final pair = await Ed25519().newKeyPairFromSeed(seed);
    final public = await pair.extractPublicKey();
    final actual = <int>[..._spkiPrefix, ...public.bytes];
    if (!_sameBytes(actual, expected)) {
      throw const FormatException('المفتاح العام لا يطابق المفتاح الخاص.');
    }
    return IssuerKeyVault._(id, pair, List.unmodifiable(actual));
  }

  static Future<SecretKey> _deriveVaultKey(String passphrase, List<int> salt) =>
      Pbkdf2(macAlgorithm: Hmac.sha256(), iterations: _iterations, bits: 256)
          .deriveKey(secretKey: SecretKey(utf8.encode(passphrase)), nonce: salt);

  static void _validateVaultInput(String path, String id, String passphrase) {
    if (path.trim().isEmpty ||
        !RegExp(r'^[A-Za-z0-9._-]{1,64}$').hasMatch(id) ||
        passphrase.length < 12) {
      throw const FormatException('يلزم مسار صالح ومعرّف مفتاح وعبارة مرور لا تقل عن 12 محرفًا.');
    }
  }
}

class HomiLicenseIssuer {
  HomiLicenseIssuer({
    required String keyId,
    required SimpleKeyPair signingKeyPair,
    DateTime Function()? clock,
  })  : _keyId = keyId,
        _signingKeyPair = signingKeyPair,
        _clock = clock ?? DateTime.now {
    if (!RegExp(r'^[A-Za-z0-9._-]{1,64}$').hasMatch(keyId)) {
      throw const FormatException('معرّف مفتاح التوقيع غير صالح.');
    }
  }

  final String _keyId;
  final SimpleKeyPair _signingKeyPair;
  final DateTime Function() _clock;
  final Ed25519 _ed25519 = Ed25519();

  Future<IssuedHomiLicense> issue({
    required VerifiedActivationRequest request,
    required LicenseTerm term,
    required String organizationId,
    required String userId,
    required String productId,
    DateTime? customEndsAt,
    DateTime? startsAt,
  }) async {
    for (final value in [organizationId, userId, productId]) {
      if (value.trim().isEmpty || value.length > 128) {
        throw const FormatException('معرّفات الترخيص غير صالحة.');
      }
    }
    final issuedAt = _clock().toUtc();
    final start = (startsAt ?? issuedAt).toUtc();
    if (start.isAfter(issuedAt.add(const Duration(minutes: 5)))) {
      throw const FormatException('بداية الترخيص لا يجوز أن تكون في المستقبل.');
    }
    final days = switch (term) {
      LicenseTerm.days30 => 30,
      LicenseTerm.days90 => 90,
      LicenseTerm.days180 => 180,
      LicenseTerm.year => 365,
      LicenseTerm.custom || LicenseTerm.lifetime => null,
    };
    final DateTime? end;
    if (term == LicenseTerm.lifetime) {
      if (customEndsAt != null) throw const FormatException('الترخيص الدائم لا يقبل تاريخ انتهاء.');
      end = null;
    } else if (term == LicenseTerm.custom) {
      if (customEndsAt == null) throw const FormatException('حدد تاريخ انتهاء الترخيص.');
      end = customEndsAt.toUtc();
    } else {
      if (customEndsAt != null) throw const FormatException('لا تستخدم تاريخًا مخصصًا مع مدة جاهزة.');
      end = start.add(Duration(days: days!));
    }
    if (end != null && (!end.isAfter(start) || !end.isAfter(issuedAt))) {
      throw const FormatException('تاريخ الانتهاء يجب أن يلي تاريخ البداية والإصدار.');
    }

    final licenseId = _createUuid();
    final lifetime = term == LicenseTerm.lifetime;
    final plan = lifetime ? 'lifetime' : 'fixed_term';
    final claims = <String, Object?>{
      'schema_version': 1,
      'license_id': licenseId,
      'organization_id': organizationId,
      'user_id': userId,
      'product_id': productId,
      'product_key': 'homi-grocery',
      'origin_trial_id': null,
      'subscription_id': null,
      'trial_id': null,
      'plan_key': plan,
      'starts_at': start.toIso8601String(),
      'issued_at': issuedAt.toIso8601String(),
      'ends_at': end?.toIso8601String(),
      'trial_ends_at': null,
      'subscription_ends_at': null,
      'offline_expires_at': end?.toIso8601String(),
      'grace_ends_at': null,
      'access_policy': lifetime
          ? 'full_forever'
          : 'full_until_license_end_then_read_export',
      'max_devices': 2,
      'device_fingerprints': [request.keyFingerprint],
      'entitlement_version': 1,
      'key_id': _keyId,
    };
    final payload = utf8.encode(jsonEncode(claims));
    final signature = await _ed25519.sign(payload, keyPair: _signingKeyPair);
    final envelope = {
      'format': _hlicFormat,
      'format_version': 1,
      'status': 'active',
      'license_id': licenseId,
      'device_id': request.deviceId,
      'key_id': _keyId,
      'payload': base64Encode(payload),
      'signature': base64Encode(signature.bytes),
    };
    final public = await _signingKeyPair.extractPublicKey();
    final publicDer = <int>[..._spkiPrefix, ...public.bytes];
    return IssuedHomiLicense(
      fileBytes: utf8.encode(jsonEncode(envelope)),
      licenseId: licenseId,
      keyId: _keyId,
      startsAt: start,
      endsAt: end,
      planKey: plan,
      publicKeyDer: List.unmodifiable(publicDer),
    );
  }
}

Map<String, dynamic> _decodeJson(List<int> bytes, String message) {
  try {
    final value = jsonDecode(utf8.decode(bytes));
    if (value is Map<String, dynamic>) return value;
  } on Object {
    // توحيد رسالة الخطأ للملفات غير الصالحة.
  }
  throw FormatException(message);
}

List<int> _decodeBase64Url(String value) {
  try {
    final bytes = base64Url.decode(base64Url.normalize(value));
    if (base64UrlEncode(bytes).replaceAll('=', '') != value) {
      throw const FormatException();
    }
    return bytes;
  } on FormatException {
    throw const FormatException('ترميز Base64URL غير قياسي.');
  }
}

List<int> _decodeStored(Object? value) {
  if (value is! String) throw const FormatException('حقل الخزنة مفقود.');
  final bytes = base64Decode(value);
  if (base64Encode(bytes) != value) throw const FormatException('ترميز الخزنة غير صالح.');
  return bytes;
}

List<int> _randomBytes(int length) {
  final random = Random.secure();
  return List<int>.generate(length, (_) => random.nextInt(256));
}

bool _sameBytes(List<int> left, List<int> right) {
  if (left.length != right.length) return false;
  var diff = 0;
  for (var i = 0; i < left.length; i++) {
    diff |= left[i] ^ right[i];
  }
  return diff == 0;
}

String _createUuid() {
  final bytes = _randomBytes(16);
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = bytes.map((v) => v.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}
