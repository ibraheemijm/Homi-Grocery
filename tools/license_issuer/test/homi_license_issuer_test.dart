import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:homi_license_issuer/homi_license_issuer.dart';
import 'package:test/test.dart';

String _b64url(List<int> bytes) => base64UrlEncode(bytes).replaceAll('=', '');

Future<List<int>> _makeHreq({
  required SimpleKeyPair deviceKeyPair,
  String customerName = 'متجر الاختبار',
}) async {
  final publicKey = await deviceKeyPair.extractPublicKey();
  final publicRaw = publicKey.bytes;
  final fingerprint = crypto.sha256.convert(publicRaw).toString();
  final payload = utf8.encode(jsonEncode({
    'request_id': '123e4567-e89b-42d3-a456-426614174000',
    'created_at': DateTime.utc(2026, 12, 15, 12).toIso8601String(),
    'product_key': 'homi-grocery',
    'customer': {
      'display_name': customerName,
      'phone': '+249900000000',
      'requested_plan': 'annual',
      'notes': null,
    },
    'device': {
      'device_id': '123e4567-e89b-42d3-a456-426614174001',
      'platform': 'linux',
      'architecture': 'x64',
      'device_label': 'Homi Grocery - linux',
      'public_key': _b64url(publicRaw),
      'key_fingerprint': fingerprint,
    },
    'application': {'version': '1.0.0', 'build_number': '1'},
  }));
  final digest = crypto.sha256.convert(payload).toString();
  final signature = await Ed25519().sign(
    utf8.encode('HOMI_HREQ_V1\n$digest'),
    keyPair: deviceKeyPair,
  );
  return utf8.encode(jsonEncode({
    'format': 'HOMI_ACTIVATION_REQUEST',
    'format_version': 1,
    'payload': _b64url(payload),
    'signature': _b64url(signature.bytes),
  }));
}

void main() {
  test('يتحقق من توقيع HREQ وبصمة المفتاح محليًا', () async {
    final deviceKeyPair = await Ed25519().newKeyPair();
    final bytes = await _makeHreq(deviceKeyPair: deviceKeyPair);
    final request = await VerifiedActivationRequest.parse(
      bytes,
      clock: () => DateTime.utc(2026, 12, 15, 13),
    );
    expect(request.customerName, 'متجر الاختبار');
    expect(request.platform, 'linux');
    expect(request.architecture, 'x64');
    expect(request.publicKeyRaw, hasLength(32));
    expect(request.keyFingerprint, hasLength(64));
  });

  test('يرفض HREQ إذا عُدّل payload دون إعادة توقيعه', () async {
    final deviceKeyPair = await Ed25519().newKeyPair();
    final bytes = await _makeHreq(deviceKeyPair: deviceKeyPair);
    final envelope = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    final payload = base64Url.decode(
      base64Url.normalize(envelope['payload'] as String),
    );
    final altered = utf8.encode(utf8.decode(payload).replaceFirst('متجر الاختبار', 'متجر آخر'));
    envelope['payload'] = _b64url(altered);
    await expectLater(
      VerifiedActivationRequest.parse(
        utf8.encode(jsonEncode(envelope)),
        clock: () => DateTime.utc(2026, 12, 15, 13),
      ),
      throwsA(isA<FormatException>()),
    );
  });

  test('يصدر HLIC محدد المدة متوافقًا مع غلاف التطبيق وتوقيعه', () async {
    final deviceKeyPair = await Ed25519().newKeyPair();
    final request = await VerifiedActivationRequest.parse(
      await _makeHreq(deviceKeyPair: deviceKeyPair),
      clock: () => DateTime.utc(2026, 12, 15, 13),
    );
    final signingKeyPair = await Ed25519().newKeyPair();
    final issuer = HomiLicenseIssuer(
      keyId: 'homi-license-test',
      signingKeyPair: signingKeyPair,
      clock: () => DateTime.utc(2026, 12, 15, 13),
    );
    final issued = await issuer.issue(
      request: request,
      term: LicenseTerm.days90,
      organizationId: 'org-test',
      userId: 'user-test',
      productId: 'product-test',
    );
    final envelope = jsonDecode(utf8.decode(issued.fileBytes)) as Map<String, dynamic>;
    expect(envelope['format'], 'HOMI_LICENSE_FILE');
    expect(envelope['format_version'], 1);
    expect(envelope['status'], 'active');
    expect(envelope['device_id'], request.deviceId);
    final payload = base64Decode(envelope['payload'] as String);
    final signature = base64Decode(envelope['signature'] as String);
    final publicKey = await signingKeyPair.extractPublicKey();
    expect(
      await Ed25519().verify(
        payload,
        signature: Signature(signature, publicKey: publicKey),
      ),
      isTrue,
    );
    final claims = jsonDecode(utf8.decode(payload)) as Map<String, dynamic>;
    expect(claims['plan_key'], 'fixed_term');
    expect(claims['ends_at'], isNotNull);
    expect(claims['offline_expires_at'], claims['ends_at']);
    expect(claims['subscription_ends_at'], isNull);
    expect(claims['access_policy'], 'full_until_license_end_then_read_export');
    expect(issued.endsAt!.difference(issued.startsAt), const Duration(days: 90));
    expect(issued.publicKeyDer, hasLength(44));
    expect(issued.trustedPublicKeysEnvironmentValue, isNotEmpty);
  });

  test('يصدر ترخيصًا دائمًا بلا أي تاريخ انتهاء', () async {
    final deviceKeyPair = await Ed25519().newKeyPair();
    final request = await VerifiedActivationRequest.parse(
      await _makeHreq(deviceKeyPair: deviceKeyPair),
      clock: () => DateTime.utc(2026, 12, 15, 13),
    );
    final signingKeyPair = await Ed25519().newKeyPair();
    final issuer = HomiLicenseIssuer(
      keyId: 'homi-license-test',
      signingKeyPair: signingKeyPair,
      clock: () => DateTime.utc(2026, 12, 15, 13),
    );
    final issued = await issuer.issue(
      request: request,
      term: LicenseTerm.lifetime,
      organizationId: 'org-test',
      userId: 'user-test',
      productId: 'product-test',
    );
    final envelope = jsonDecode(utf8.decode(issued.fileBytes)) as Map<String, dynamic>;
    final claims = jsonDecode(
      utf8.decode(base64Decode(envelope['payload'] as String)),
    ) as Map<String, dynamic>;
    expect(claims['plan_key'], 'lifetime');
    expect(claims['ends_at'], isNull);
    expect(claims['offline_expires_at'], isNull);
    expect(claims['access_policy'], 'full_forever');
  });
  test('ينشئ خزنة مشفرة ويفتحها دون كشف المفتاح الخاص', () async {
    final directory = await Directory.systemTemp.createTemp('homi-issuer-test-');
    final path = '${directory.path}/issuer-key.hkey';
    const passphrase = 'Correct Horse Battery 42!';
    try {
      final created = await IssuerKeyVault.create(
        path: path,
        keyId: 'homi-license-test',
        passphrase: passphrase,
      );
      expect(await File(path).exists(), isTrue);
      expect(created.publicKeyDer, hasLength(44));
      final rawFile = await File(path).readAsString();
      expect(rawFile, contains('AES-256-GCM'));
      expect(rawFile, isNot(contains(passphrase)));

      final reopened = await IssuerKeyVault.open(
        path: path,
        passphrase: passphrase,
      );
      expect(reopened.keyId, created.keyId);
      expect(reopened.publicKeyDer, created.publicKeyDer);
      final signed = await Ed25519().sign(
        utf8.encode('vault-roundtrip'),
        keyPair: reopened.signingKeyPair,
      );
      final publicKey = SimplePublicKey(
        reopened.publicKeyDer.sublist(12),
        type: KeyPairType.ed25519,
      );
      expect(
        await Ed25519().verify(
          utf8.encode('vault-roundtrip'),
          signature: Signature(signed.bytes, publicKey: publicKey),
        ),
        isTrue,
      );
    } finally {
      await directory.delete(recursive: true);
    }
  });

  test('يرفض فتح خزنة المفاتيح بعبارة مرور خاطئة', () async {
    final directory = await Directory.systemTemp.createTemp('homi-issuer-test-');
    final path = '${directory.path}/issuer-key.hkey';
    try {
      await IssuerKeyVault.create(
        path: path,
        keyId: 'homi-license-test',
        passphrase: 'Correct Horse Battery 42!',
      );
      await expectLater(
        IssuerKeyVault.open(
          path: path,
          passphrase: 'Incorrect Battery Password!',
        ),
        throwsA(isA<FormatException>()),
      );
    } finally {
      await directory.delete(recursive: true);
    }
  });

}
