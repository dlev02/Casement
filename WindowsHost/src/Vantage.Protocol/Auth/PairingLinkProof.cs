using System.Security.Cryptography;
using System.Text;

namespace Vantage.Protocol.Auth;

/// <summary>
/// The pairing link's proof (the Mac host's <c>PairingLink.proof</c>):
/// <c>HMAC-SHA256(HKDF-SHA256(ikm: secret, salt: id, info: "casement-pair-link-v1", 32), "casement-pair-proof-v1" ‖ clientBytes)</c>.
/// This host doesn't show pairing links yet; the function is here so both sides agree on the bytes
/// (<c>GoldenVectorTests.PairingProofMatchesSwift</c>) when it does.
/// </summary>
public static class PairingLinkProof
{
    private static readonly byte[] KeyInfo = Encoding.UTF8.GetBytes("casement-pair-link-v1");
    private static readonly byte[] ProofDomain = Encoding.UTF8.GetBytes("casement-pair-proof-v1");

    public static byte[] Compute(byte[] secret, byte[] id, byte[] clientBytes)
    {
        var key = HKDF.DeriveKey(HashAlgorithmName.SHA256, secret, 32, salt: id, info: KeyInfo);
        byte[] message = [.. ProofDomain, .. clientBytes];
        return HMACSHA256.HashData(key, message);
    }
}
