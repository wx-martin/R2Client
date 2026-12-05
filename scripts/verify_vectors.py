"""
Independent reference implementation of the crypto used by R2Core.

Purpose: produce authoritative test vectors for the Swift implementation and
cross-check the SigV4 canonical-request pipeline. Uses only the Python stdlib,
so nothing here shares code with the Swift side.
"""

import hashlib
import hmac
import urllib.parse


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def hmac_hex(key: bytes, data: bytes) -> str:
    return hmac.new(key, data, hashlib.sha256).hexdigest()


def uri_encode(value: str, encode_slash: bool = True) -> str:
    safe = "-._~" if encode_slash else "-._~/"
    return urllib.parse.quote(value, safe=safe)


def canonical_query(pairs):
    encoded = [(uri_encode(k), uri_encode(v)) for k, v in pairs]
    encoded.sort(key=lambda kv: (kv[0], kv[1]))
    return "&".join(f"{k}={v}" for k, v in encoded)


def canonical_headers(headers):
    normalized = []
    for key, value in headers.items():
        collapsed = " ".join(value.split())
        normalized.append((key.lower(), collapsed))
    normalized.sort(key=lambda kv: kv[0])
    canonical = "".join(f"{k}:{v}\n" for k, v in normalized)
    signed = ";".join(k for k, _ in normalized)
    return canonical, signed


def signing_key(secret: str, date_stamp: str, region: str, service: str) -> bytes:
    k_date = hmac.new(("AWS4" + secret).encode(), date_stamp.encode(), hashlib.sha256).digest()
    k_region = hmac.new(k_date, region.encode(), hashlib.sha256).digest()
    k_service = hmac.new(k_region, service.encode(), hashlib.sha256).digest()
    return hmac.new(k_service, b"aws4_request", hashlib.sha256).digest()


def sign_v4(method, host, path, query, headers, payload_hash,
            access_key, secret_key, region, service, amz_date, date_stamp,
            session_token=None):
    all_headers = dict(headers)
    all_headers["host"] = host
    all_headers["x-amz-date"] = amz_date
    all_headers["x-amz-content-sha256"] = payload_hash
    if session_token:
        all_headers["x-amz-security-token"] = session_token

    canon_headers, signed_headers = canonical_headers(all_headers)
    canonical_request = "\n".join([
        method.upper(),
        path,
        canonical_query(query),
        canon_headers,
        signed_headers,
        payload_hash,
    ])

    scope = f"{date_stamp}/{region}/{service}/aws4_request"
    string_to_sign = "\n".join([
        "AWS4-HMAC-SHA256",
        amz_date,
        scope,
        sha256_hex(canonical_request.encode()),
    ])

    key = signing_key(secret_key, date_stamp, region, service)
    signature = hmac.new(key, string_to_sign.encode(), hashlib.sha256).hexdigest()
    authorization = (
        f"AWS4-HMAC-SHA256 Credential={access_key}/{scope}, "
        f"SignedHeaders={signed_headers}, Signature={signature}"
    )
    return {
        "canonical_request": canonical_request,
        "string_to_sign": string_to_sign,
        "signed_headers": signed_headers,
        "signature": signature,
        "authorization": authorization,
    }


def emit(title, value):
    print(f"{title} = {value}")


if __name__ == "__main__":
    print("=== SHA-256 vectors ===")
    emit('SHA256("")', sha256_hex(b""))
    emit('SHA256("abc")', sha256_hex(b"abc"))
    emit('SHA256("hello world")', sha256_hex(b"hello world"))
    emit('SHA256("a"*1000)', sha256_hex(b"a" * 1000))
    emit('SHA256("a"*55)', sha256_hex(b"a" * 55))
    emit('SHA256("a"*56)', sha256_hex(b"a" * 56))
    emit('SHA256("a"*64)', sha256_hex(b"a" * 64))
    emit('SHA256("a"*65)', sha256_hex(b"a" * 65))

    print()
    print("=== HMAC-SHA256 vectors ===")
    emit(
        'HMAC("key","The quick brown fox jumps over the lazy dog")',
        hmac_hex(b"key", b"The quick brown fox jumps over the lazy dog"),
    )
    emit('HMAC("", "")', hmac_hex(b"", b""))
    long_key = b"a" * 131
    emit('HMAC("a"*131,"msg")', hmac_hex(long_key, b"msg"))
    emit('HMAC("mykey","data")', hmac_hex(b"mykey", b"data"))

    print()
    print("=== AWS SigV4 official example: GET Object with Range ===")
    result = sign_v4(
        method="GET",
        host="examplebucket.s3.amazonaws.com",
        path="/test.txt",
        query=[],
        headers={"range": "bytes=0-9"},
        payload_hash="e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        access_key="AKIAIOSFODNN7EXAMPLE",
        secret_key="wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
        region="us-east-1",
        service="s3",
        amz_date="20130524T000000Z",
        date_stamp="20130524",
    )
    print(result["canonical_request"])
    print("---")
    print(result["string_to_sign"])
    print("---")
    emit("signed_headers", result["signed_headers"])
    emit("signature", result["signature"])

    print()
    print("=== AWS SigV4 official example: PUT Object ===")
    body_hash = sha256_hex(b"Welcome to Amazon S3.")  # not used by AWS example
    result2 = sign_v4(
        method="PUT",
        host="examplebucket.s3.amazonaws.com",
        path="/test%24file.text",
        query=[],
        headers={
            "date": "Fri, 24 May 2013 00:00:00 GMT",
            "x-amz-storage-class": "REDUCED_REDUNDANCY",
        },
        payload_hash="44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072",
        access_key="AKIAIOSFODNN7EXAMPLE",
        secret_key="wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
        region="us-east-1",
        service="s3",
        amz_date="20130524T000000Z",
        date_stamp="20130524",
    )
    emit("PUT signature", result2["signature"])
    emit("PUT signed_headers", result2["signed_headers"])

    print()
    print("=== URI encoding probes ===")
    for probe in ["/bucket/a b.txt", "uploads/中文 名.jpg", "a+b=c", "a/b/c.txt"]:
        emit(f"uriEncode({probe!r})", uri_encode(probe))
    emit(
        "canonicalPath('uploads/中文 名.jpg')",
        "/" + "/".join(uri_encode(seg) for seg in "uploads/中文 名.jpg".split("/")),
    )
