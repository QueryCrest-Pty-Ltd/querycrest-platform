-- =============================================================================
-- Parental consent RPCs (service_role / Edge Functions only)
-- =============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION public.qc_parental_consent_declaration()
RETURNS TABLE (consent_version text, declaration text)
LANGUAGE sql
IMMUTABLE
SET search_path = public
AS $$
  SELECT
    '2026-12-v1'::text AS consent_version,
    $decl$Parent / Legal Guardian Consent

I. About QueryCrest
QueryCrest helps students find education opportunities and prepare, submit and manage applications to universities, colleges and bursary providers. This form asks for your permission for the student to use these services.

II. Personal information
To help with applications, QueryCrest may need the student’s name, contact details, identity information, school results and supporting documents. I give permission for QueryCrest to use and keep the information needed for these services. Relevant information may be shared with the institutions or service providers needed to process the applications.

III. Permission to assist with applications
I allow the student to use QueryCrest and allow QueryCrest to help with applications. Some services may have a fee. This form does not give permission for unlimited payments or purchases.

IV. Application results and responsibilities
I understand that universities, colleges and bursary providers make their own decisions. QueryCrest cannot promise admission or funding. I will help ensure that the information and documents provided are correct and genuine.

V. Privacy and my choices
I may ask QueryCrest about the student’s personal information, request corrections or withdraw my permission, subject to the law. Withdrawing permission may mean that some services cannot continue.

VI. Declaration
I confirm that I am legally allowed to give permission for this student. I have read and understood this form and the policies below. I give my permission freely and confirm that the details I provide are correct.

Privacy Policy: https://www.querycrest.com/pages/privacy
Disclaimer: https://www.querycrest.com/pages/disclaimer
Terms of Service: https://www.querycrest.com/pages/termsOfService
$decl$::text AS declaration;
$$;

REVOKE ALL ON FUNCTION public.qc_parental_consent_declaration() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.qc_parental_consent_declaration() TO service_role;

-- Issue token atomically
CREATE OR REPLACE FUNCTION public.qc_issue_parental_consent_token(
  p_user_id uuid,
  p_token_hash text
)
RETURNS timestamptz
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_expires timestamptz;
  v_age integer;
  v_ok boolean;
BEGIN
  IF p_token_hash IS NULL OR p_token_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'invalid_token_hash';
  END IF;

  INSERT INTO public.parental_consents (user_id)
  VALUES (p_user_id)
  ON CONFLICT (user_id) DO NOTHING;

  PERFORM 1 FROM public.parental_consents WHERE user_id = p_user_id FOR UPDATE;

  SELECT COALESCE(u.age, public.qc_calculate_age(u.date_of_birth))
    INTO v_age
  FROM public.users u
  WHERE u.id = p_user_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'not_eligible';
  END IF;

  IF v_age IS NULL OR v_age >= 18 THEN
    RAISE EXCEPTION 'not_eligible';
  END IF;

  SELECT (has_consented AND revoked_at IS NULL)
    INTO v_ok
  FROM public.parental_consents
  WHERE user_id = p_user_id;

  IF COALESCE(v_ok, false) THEN
    RAISE EXCEPTION 'already_consented';
  END IF;

  UPDATE public.parental_consent_tokens
     SET is_active = false,
         revoked_at = COALESCE(revoked_at, now())
   WHERE user_id = p_user_id
     AND is_active = true;

  v_expires := now() + interval '30 minutes';

  INSERT INTO public.parental_consent_tokens (user_id, token_hash, expires_at, is_active)
  VALUES (p_user_id, p_token_hash, v_expires, true);

  RETURN v_expires;
END;
$$;

REVOKE ALL ON FUNCTION public.qc_issue_parental_consent_token(uuid, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.qc_issue_parental_consent_token(uuid, text) TO service_role;

-- Submit consent atomically
CREATE OR REPLACE FUNCTION public.qc_submit_parental_consent(
  p_token_hash text,
  p_guardian_first_name text,
  p_guardian_last_name text,
  p_relationship text,
  p_email text,
  p_phone text,
  p_signature_name text,
  p_consent_version text,
  p_declaration_snapshot text,
  p_verification_reference text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_token public.parental_consent_tokens%ROWTYPE;
  v_age integer;
  v_already boolean;
  v_expected_version text;
BEGIN
  IF p_token_hash IS NULL OR p_token_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'invalid_token';
  END IF;

  IF p_verification_reference IS NULL OR length(trim(p_verification_reference)) = 0 THEN
    RAISE EXCEPTION 'verification_required';
  END IF;

  SELECT consent_version INTO v_expected_version
  FROM public.qc_parental_consent_declaration();

  IF p_consent_version IS DISTINCT FROM v_expected_version THEN
    RAISE EXCEPTION 'invalid_consent_version';
  END IF;

  IF p_relationship NOT IN ('parent', 'legal_guardian', 'other_authorised') THEN
    RAISE EXCEPTION 'invalid_relationship';
  END IF;

  IF coalesce(trim(p_guardian_first_name), '') = ''
     OR coalesce(trim(p_guardian_last_name), '') = ''
     OR coalesce(trim(p_email), '') = ''
     OR coalesce(trim(p_phone), '') = ''
     OR coalesce(trim(p_signature_name), '') = '' THEN
    RAISE EXCEPTION 'invalid_fields';
  END IF;

  SELECT * INTO v_token
  FROM public.parental_consent_tokens
  WHERE token_hash = p_token_hash
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'invalid_token';
  END IF;

  PERFORM 1 FROM public.parental_consents
   WHERE user_id = v_token.user_id
   FOR UPDATE;

  IF NOT v_token.is_active
     OR v_token.used_at IS NOT NULL
     OR v_token.revoked_at IS NOT NULL
     OR v_token.expires_at <= now() THEN
    RAISE EXCEPTION 'invalid_token';
  END IF;

  SELECT COALESCE(u.age, public.qc_calculate_age(u.date_of_birth))
    INTO v_age
  FROM public.users u
  WHERE u.id = v_token.user_id
  FOR UPDATE;

  IF v_age IS NULL OR v_age >= 18 THEN
    RAISE EXCEPTION 'not_eligible';
  END IF;

  SELECT (has_consented AND revoked_at IS NULL)
    INTO v_already
  FROM public.parental_consents
  WHERE user_id = v_token.user_id;

  IF COALESCE(v_already, false) THEN
    UPDATE public.parental_consent_tokens
       SET is_active = false, used_at = COALESCE(used_at, now())
     WHERE id = v_token.id;
    RETURN true;
  END IF;

  UPDATE public.parental_consents SET
    has_consented = true,
    guardian_first_name = trim(p_guardian_first_name),
    guardian_last_name = trim(p_guardian_last_name),
    guardian_relationship = p_relationship,
    guardian_email = lower(trim(p_email)),
    guardian_phone = trim(p_phone),
    signature_name = trim(p_signature_name),
    consent_version = p_consent_version,
    declaration_snapshot = p_declaration_snapshot,
    verification_reference = trim(p_verification_reference),
    guardian_verified_at = COALESCE(guardian_verified_at, now()),
    consented_at = now(),
    revoked_at = NULL
  WHERE user_id = v_token.user_id;

  UPDATE public.parental_consent_tokens
     SET is_active = false,
         used_at = now()
   WHERE id = v_token.id;

  RETURN true;
END;
$$;

REVOKE ALL ON FUNCTION public.qc_submit_parental_consent(
  text, text, text, text, text, text, text, text, text, text
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.qc_submit_parental_consent(
  text, text, text, text, text, text, text, text, text, text
) TO service_role;

-- Application gate
CREATE OR REPLACE FUNCTION public.qc_student_may_submit_application(p_user_id uuid)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_age integer;
  v_ok boolean;
BEGIN
  SELECT COALESCE(u.age, public.qc_calculate_age(u.date_of_birth))
    INTO v_age
  FROM public.users u
  WHERE u.id = p_user_id;

  IF NOT FOUND THEN
    RETURN false;
  END IF;

  IF v_age IS NULL THEN
    RETURN false;
  END IF;

  IF v_age >= 18 THEN
    RETURN true;
  END IF;

  SELECT (has_consented AND revoked_at IS NULL AND consented_at IS NOT NULL)
    INTO v_ok
  FROM public.parental_consents
  WHERE user_id = p_user_id;

  RETURN COALESCE(v_ok, false);
END;
$$;

REVOKE ALL ON FUNCTION public.qc_student_may_submit_application(uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.qc_student_may_submit_application(uuid) TO service_role;

COMMIT;
