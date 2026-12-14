/**
 * generateConsentToken — dashboard auth only.
 * POST — Input: none — Output: { url, expires_at }
 */
import {
  CONSENT_DESTINATION_BASE,
  clientIp,
  corsHeaders,
  generateOpaqueToken,
  genericError,
  json,
  originAllowed,
  rateLimit,
  requireDashboardUser,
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

  const client = svc();
  const auth = await requireDashboardUser(req, client);
  if (auth instanceof Response) return auth;

  const ip = clientIp(req);
  if (!rateLimit(`issue:${auth.userId}`, 5, 15 * 60 * 1000)) {
    return genericError(429, origin, "Too many requests. Please wait before trying again.");
  }
  if (!rateLimit(`issue-ip:${ip}`, 30, 15 * 60 * 1000)) {
    return genericError(429, origin, "Too many requests. Please wait before trying again.");
  }

  try {
    const { data: userRow, error: userErr } = await client
      .from("users")
      .select("id, age, date_of_birth")
      .eq("id", auth.userId)
      .maybeSingle();

    if (userErr || !userRow) {
      return genericError(403, origin, "Unable to issue consent token.");
    }

    const age = userRow.age as number | null;
    if (age == null || age >= 18) {
      return genericError(403, origin, "Unable to issue consent token.");
    }

    const { data: consentRow } = await client
      .from("parental_consents")
      .select("has_consented, revoked_at")
      .eq("user_id", auth.userId)
      .maybeSingle();

    if (consentRow?.has_consented && !consentRow?.revoked_at) {
      return genericError(403, origin, "Unable to issue consent token.");
    }

    const token = generateOpaqueToken();
    const tokenHash = await sha256Hex(token);

    const { data: expiresAt, error: rpcErr } = await client.rpc(
      "qc_issue_parental_consent_token",
      { p_user_id: auth.userId, p_token_hash: tokenHash },
    );

    if (rpcErr || !expiresAt) {
      return genericError(400, origin, "Unable to issue consent token.");
    }

    const url = `${CONSENT_DESTINATION_BASE}#token=${token}`;
    return json({ url, expires_at: expiresAt }, 200, origin);
  } catch {
    return genericError(500, origin, "Unable to issue consent token.");
  }
});
