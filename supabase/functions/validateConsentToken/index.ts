/**
 * validateConsentToken — custom consent token only (no student JWT).
 * POST — Input: { token } — Output: { valid, expires_at, consent_version, declaration }
 * Gateway verify_jwt must be false; validation is enforced here.
 */
import {
  TOKEN_HEX_RE,
  clientIp,
  corsHeaders,
  genericError,
  json,
  originAllowed,
  rateLimit,
  sha256Hex,
  svc,
} from "../_shared/parental-consent.ts";

Deno.serve(async (req) => {
  const origin = req.headers.get("origin");

  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders(origin) });
  }
  if (req.method !== "POST") {
    return genericError(405, origin, "Method not allowed");
  }
  if (!originAllowed(origin)) {
    return genericError(403, origin, "Origin not allowed");
  }

  const ip = clientIp(req);
  if (!rateLimit(`validate-ip:${ip}`, 10, 60 * 1000)) {
    return genericError(429, origin, "Too many requests. Please wait before trying again.");
  }

  let body: { token?: string };
  try {
    body = await req.json();
  } catch {
    return json({ valid: false }, 401, origin);
  }

  const token = String(body?.token ?? "").trim().toLowerCase();
  if (!TOKEN_HEX_RE.test(token)) {
    return json({ valid: false }, 401, origin);
  }

  if (!rateLimit(`validate-tok:${token.slice(0, 16)}`, 20, 60 * 1000)) {
    return genericError(429, origin, "Too many requests. Please wait before trying again.");
  }

  try {
    const client = svc();
    const tokenHash = await sha256Hex(token);

    const { data: row, error } = await client
      .from("parental_consent_tokens")
      .select("user_id, expires_at, is_active, used_at, revoked_at")
      .eq("token_hash", tokenHash)
      .maybeSingle();

    if (
      error ||
      !row ||
      !row.is_active ||
      row.used_at ||
      row.revoked_at ||
      new Date(row.expires_at).getTime() <= Date.now()
    ) {
      return json({ valid: false }, 401, origin);
    }

    const { data: userRow } = await client
      .from("users")
      .select("age, date_of_birth")
      .eq("id", row.user_id)
      .maybeSingle();

    const age = userRow?.age as number | null | undefined;
    if (age == null || age >= 18) {
      return json({ valid: false }, 401, origin);
    }

    const { data: consentRow } = await client
      .from("parental_consents")
      .select("has_consented, revoked_at")
      .eq("user_id", row.user_id)
      .maybeSingle();

    if (consentRow?.has_consented && !consentRow?.revoked_at) {
      return json({ valid: false }, 401, origin);
    }

    const { data: declRows, error: declErr } = await client.rpc(
      "qc_parental_consent_declaration",
    );
    if (declErr || !declRows?.length) {
      return genericError(500, origin, "Request could not be completed.");
    }

    const decl = Array.isArray(declRows) ? declRows[0] : declRows;

    return json(
      {
        valid: true,
        expires_at: row.expires_at,
        consent_version: decl.consent_version,
        declaration: decl.declaration,
      },
      200,
      origin,
    );
  } catch {
    return genericError(500, origin, "Request could not be completed.");
  }
});
