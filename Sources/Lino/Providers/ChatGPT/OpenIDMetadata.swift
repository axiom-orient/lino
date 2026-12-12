import Foundation
import Security

struct OpenIDMetadata: Decodable {
  let issuer: String
  let keysURL: URL
  let revocationURL: URL

  enum CodingKeys: String, CodingKey {
    case issuer
    case keysURL = "jwks_uri"
    case revocationURL = "revocation_endpoint"
  }

  static func load(using session: URLSession) async throws -> Self {
    let url = ProviderHTTP.fixedURL("\(AuthProtocol.issuer)/.well-known/openid-configuration")
    let (data, response) = try await session.data(from: url)
    try ProviderHTTP.check(response, data: data)
    let metadata = try JSONDecoder().decode(Self.self, from: data)
    guard metadata.issuer == AuthProtocol.issuer,
      [metadata.keysURL, metadata.revocationURL].allSatisfy(Self.isAuthURL)
    else {
      throw MobileAIError.invalidIdentity
    }
    return metadata
  }

  func verify(
    idToken: String, audience: String, nonce: String, using session: URLSession
  ) async throws -> IdentityClaims {
    let (data, response) = try await session.data(from: keysURL)
    try ProviderHTTP.check(response, data: data)
    return try verify(idToken: idToken, audience: audience, nonce: nonce, jwks: data)
  }

  func verify(idToken: String, audience: String, nonce: String, jwks: Data) throws -> IdentityClaims
  {
    let pieces = idToken.split(separator: ".", omittingEmptySubsequences: false)
    guard idToken.utf8.count <= 32_768, pieces.count == 3,
      let headerData = Self.decodeSegment(pieces[0]),
      let payload = Self.decodeSegment(pieces[1]),
      let signature = Self.decodeSegment(pieces[2])
    else { throw MobileAIError.invalidIdentity }
    let decoder = JSONDecoder()
    let header = try decoder.decode(JWTHeader.self, from: headerData)
    let keys = try decoder.decode(SigningKeys.self, from: jwks).keys
    guard header.alg == "RS256", !header.kid.isEmpty,
      let key = keys.first(where: { $0.kid == header.kid }),
      let publicKey = key.secKey()
    else { throw MobileAIError.invalidIdentity }
    let message = Data("\(pieces[0]).\(pieces[1])".utf8)
    guard
      SecKeyVerifySignature(
        publicKey, .rsaSignatureMessagePKCS1v15SHA256, message as CFData, signature as CFData, nil
      )
    else { throw MobileAIError.invalidIdentity }

    let claims = try decoder.decode(IdentityClaims.self, from: payload)
    let audiences = claims.aud.values
    guard claims.iss == issuer, claims.nonce == nonce, !claims.sub.isEmpty,
      claims.exp > Date().timeIntervalSince1970, audiences.contains(audience),
      claims.azp == audience || (claims.azp == nil && audiences.count == 1)
    else {
      throw MobileAIError.invalidIdentity
    }
    return claims
  }

  private static func decodeSegment(_ value: Substring) -> Data? {
    guard !value.isEmpty,
      value.utf8.allSatisfy({
        (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
          || $0 == 95
      })
    else { return nil }
    var padded = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(
      of: "_", with: "/")
    padded += String(repeating: "=", count: (4 - padded.utf8.count % 4) % 4)
    return Data(base64Encoded: padded)
  }

  private static func isAuthURL(_ url: URL) -> Bool {
    url.scheme == "https" && url.host == "auth.openai.com" && (url.port == nil || url.port == 443)
      && url.user == nil && url.password == nil && url.query == nil && url.fragment == nil
  }

  private struct JWTHeader: Decodable {
    let alg: String
    let kid: String
  }

  private struct SigningKeys: Decodable {
    let keys: [RSAKey]
  }

  private struct RSAKey: Decodable {
    let kid: String
    let kty: String
    let alg: String?
    let use: String?
    let n: String?
    let e: String?

    func secKey() -> SecKey? {
      guard kty == "RSA", alg == nil || alg == "RS256", use == nil || use == "sig",
        let n, let e, let modulus = decodeSegment(n[...]), let exponent = decodeSegment(e[...]),
        (256...1_024).contains(modulus.count), (1...8).contains(exponent.count)
      else { return nil }
      let components = derInteger(modulus) + derInteger(exponent)
      let key = Data([0x30]) + derLength(components.count) + components
      return SecKeyCreateWithData(
        key as CFData,
        [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
          as CFDictionary,
        nil
      )
    }

    private func derInteger(_ bytes: Data) -> Data {
      var value = Data(bytes.drop(while: { $0 == 0 }))
      if value.isEmpty || ((value.first ?? 0) & 0x80) != 0 {
        value.insert(0, at: value.startIndex)
      }
      return Data([0x02]) + derLength(value.count) + value
    }

    private func derLength(_ length: Int) -> Data {
      if length < 128 { return Data([UInt8(length)]) }
      if length <= 255 { return Data([0x81, UInt8(length)]) }
      return Data([0x82, UInt8(length >> 8), UInt8(length & 255)])
    }
  }
}

struct IdentityClaims: Decodable {
  struct Audiences: Decodable {
    let values: [String]

    init(from decoder: any Decoder) throws {
      let value = try decoder.singleValueContainer()
      if let one = try? value.decode(String.self) {
        values = [one]
      } else {
        values = try value.decode([String].self)
      }
    }
  }

  let iss: String
  let aud: Audiences
  let azp: String?
  let exp: TimeInterval
  let sub: String
  let nonce: String
  let name: String?
  let email: String?
}
