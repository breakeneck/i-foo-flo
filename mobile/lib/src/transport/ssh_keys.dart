import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:pinenacl/ed25519.dart' as ed25519;

/// A freshly generated ed25519 key pair: OpenSSH private key PEM (stored
/// securely) and the one-line public key for `authorized_keys`.
class GeneratedKey {
  final String privatePem;
  final String publicLine;
  const GeneratedKey(this.privatePem, this.publicLine);
}

/// dartssh2 4.3.0 has no key generator, but `OpenSSHEd25519KeyPair` takes
/// raw bytes: public key (32) and the pinenacl signing key (64 = seed || pub).
GeneratedKey generateEd25519Key(String comment) {
  final sk = ed25519.SigningKey.generate();
  final pair = OpenSSHEd25519KeyPair(
      sk.verifyKey.asTypedList, sk.asTypedList, comment);
  return GeneratedKey(pair.toPem(), _publicLine(pair, comment));
}

/// `ssh-ed25519 AAAA… comment` for a private key PEM, or null when the PEM
/// cannot be parsed (encrypted keys are not supported).
String? publicLineFromPem(String pem, {String fallbackComment = 'foofloo'}) {
  try {
    final pairs = SSHKeyPair.fromPem(pem);
    if (pairs.isEmpty) return null;
    final c = pairs.first.comment;
    return _publicLine(pairs.first, (c == null || c.isEmpty) ? fallbackComment : c);
  } catch (_) {
    return null;
  }
}

String _publicLine(SSHKeyPair pair, String comment) {
  final blob = base64.encode(pair.toPublicKey().encode());
  return '${pair.type} $blob $comment';
}
