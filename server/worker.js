// R2 proxy for the API-key auth mode.
//
// The client sends the exact same S3-shaped paths it would send to R2:
//   PUT    /<bucket>/<key>
//   GET    /<bucket>/<key>              (Range supported)
//   HEAD   /<bucket>/<key>
//   DELETE /<bucket>/<key>
//   GET    /<bucket>?list-type=2&prefix=...
//   POST   /<bucket>/<key>?uploads
//   PUT    /<bucket>/<key>?partNumber=N&uploadId=...
//   GET    /<bucket>/<key>?uploadId=...
//   POST   /<bucket>/<key>?uploadId=...
//   DELETE /<bucket>/<key>?uploadId=...
//
// This worker authenticates the caller with an API key, signs the request with
// the real R2 credentials, and streams the response back. The device never
// holds an S3 secret.
import { AwsClient } from "aws4fetch";

const FORWARD_REQUEST_HEADERS = [
  "range",
  "content-type",
  "content-length",
  "if-match",
  "if-none-match",
];

const FORWARD_RESPONSE_HEADERS = [
  "etag",
  "content-length",
  "content-range",
  "accept-ranges",
  "content-type",
  "last-modified",
  "cache-control",
];

export default {
  async fetch(request, env) {
    const url = new URL(request.url);

    if (request.method === "OPTIONS") {
      return new Response(null, { status: 204, headers: corsHeaders() });
    }

    const provided = extractAPIKey(request, env);
    if (!provided || provided !== env.API_KEY) {
      return json({ error: "unauthorized" }, 401);
    }

    const target = new URL(
      `https://${env.R2_ACCOUNT_ID}.r2.cloudflarestorage.com${url.pathname}`
    );
    target.search = url.search;

    const headers = new Headers();
    for (const name of FORWARD_REQUEST_HEADERS) {
      const value = request.headers.get(name);
      if (value) headers.set(name, value);
    }

    const aws = new AwsClient({
      accessKeyId: env.R2_ACCESS_KEY_ID,
      secretAccessKey: env.R2_SECRET_ACCESS_KEY,
      service: "s3",
      region: "auto",
    });

    const hasBody = !["GET", "HEAD", "DELETE"].includes(request.method);
    const signed = await aws.sign(target.toString(), {
      method: request.method,
      headers,
      body: hasBody ? request.body : undefined,
    });

    const upstream = await fetch(signed.url, {
      method: signed.method,
      headers: signed.headers,
      body: hasBody ? request.body : undefined,
    });

    const out = new Headers(corsHeaders());
    for (const name of FORWARD_RESPONSE_HEADERS) {
      const value = upstream.headers.get(name);
      if (value) out.set(name, value);
    }

    return new Response(upstream.body, {
      status: upstream.status,
      headers: out,
    });
  },
};

function extractAPIKey(request, env) {
  const authorization = request.headers.get("authorization");
  if (authorization && authorization.toLowerCase().startsWith("bearer ")) {
    return authorization.slice(7).trim();
  }
  const custom = env.API_KEY_HEADER;
  if (custom) {
    return request.headers.get(custom);
  }
  return request.headers.get("x-api-key") || request.headers.get("x-origin-api-key");
}

function corsHeaders() {
  return {
    "access-control-allow-origin": "*",
    "access-control-allow-methods": "GET,HEAD,PUT,POST,DELETE,OPTIONS",
    "access-control-allow-headers": "*",
    "access-control-expose-headers":
      "ETag,Content-Length,Content-Range,Accept-Ranges,Last-Modified",
  };
}

function json(value, status) {
  return new Response(JSON.stringify(value), {
    status,
    headers: { "content-type": "application/json", ...corsHeaders() },
  });
}
