-- =============================================================================
-- Parental / Guardian Consent — schema
-- Project: icvegtgayxjqtwpyhqpm (QueryCrest student DB)
-- Owner: Sbongiseni
--
-- BEFORE APPLY: run the pre-check queries in docs/parental-consent/APPLY.md
-- system_modals: do NOT alter table definition — utilise for notifications only
-- =============================================================================

BEGIN;

-- -----------------------------------------------------------------------------
-- Helpers
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.qc_parental_consent_set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.qc_calculate_age(p_dob date)
RETURNS integer
LANGUAGE sql
IMMUTABLE
SET search_path = public
AS $$
  SELECT CASE
    WHEN p_dob IS NULL THEN NULL
    WHEN p_dob > CURRENT_DATE THEN NULL
    ELSE DATE_PART('year', age(CURRENT_DATE, p_dob))::integer
  END;
$$;

-- -----------------------------------------------------------------------------
-- Extend public.users
-- -----------------------------------------------------------------------------
ALTER TABLE public.users
  ADD COLUMN IF NOT EXISTS date_of_birth date,
  ADD COLUMN IF NOT EXISTS age integer;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'users_age_non_negative'
      AND conrelid = 'public.users'::regclass
  ) THEN
    ALTER TABLE public.users
      ADD CONSTRAINT users_age_non_negative CHECK (age IS NULL OR age >= 0);
  END IF;
END $$;

COMMENT ON COLUMN public.users.age IS
  'Server-maintained completed years. NULL = unknown (not adult).';
COMMENT ON COLUMN public.users.date_of_birth IS
  'Authoritative DOB when stored on users. Reject future dates.';

CREATE OR REPLACE FUNCTION public.qc_users_sync_age_from_dob()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF TG_OP = 'INSERT' OR NEW.date_of_birth IS DISTINCT FROM OLD.date_of_birth THEN
    IF NEW.date_of_birth IS NOT NULL AND NEW.date_of_birth > CURRENT_DATE THEN
      RAISE EXCEPTION 'date_of_birth cannot be in the future';
    END IF;
    NEW.age := public.qc_calculate_age(NEW.date_of_birth);
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_users_sync_age_from_dob ON public.users;
CREATE TRIGGER trg_users_sync_age_from_dob
  BEFORE INSERT OR UPDATE OF date_of_birth ON public.users
  FOR EACH ROW
  EXECUTE FUNCTION public.qc_users_sync_age_from_dob();

-- Backfill users.date_of_birth from student_personal_info (varchar DOB)
-- Supports ISO YYYY-MM-DD and SA UI format DD/MM/YYYY
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'public' AND table_name = 'student_personal_info'
  ) THEN
    UPDATE public.users u
    SET date_of_birth = CASE
      WHEN p.date_of_birth ~ '^\d{4}-\d{2}-\d{2}$' THEN p.date_of_birth::date
      WHEN p.date_of_birth ~ '^\d{2}/\d{2}/\d{4}$' THEN to_date(p.date_of_birth, 'DD/MM/YYYY')
      ELSE NULL
    END
    FROM public.student_personal_info p
    WHERE p.user_id = u.id
      AND p.date_of_birth IS NOT NULL
      AND btrim(p.date_of_birth) <> ''
      AND u.date_of_birth IS NULL;
  END IF;
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'Optional DOB backfill skipped: %', SQLERRM;
END $$;

-- -----------------------------------------------------------------------------
-- parental_consents
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.parental_consents (
  id                      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id                 uuid NOT NULL UNIQUE REFERENCES public.users (id) ON DELETE CASCADE,
  has_consented           boolean NOT NULL DEFAULT false,
  guardian_first_name     text,
  guardian_last_name      text,
  guardian_relationship   text,
  guardian_email          text,
  guardian_phone          text,
  signature_name          text,
  consent_version         text,
  declaration_snapshot    text,
  guardian_verified_at    timestamptz,
  consented_at            timestamptz,
  verification_reference  text,
  created_at              timestamptz NOT NULL DEFAULT now(),
  updated_at              timestamptz NOT NULL DEFAULT now(),
  revoked_at              timestamptz,
  CONSTRAINT parental_consents_relationship_chk CHECK (
    guardian_relationship IS NULL
    OR guardian_relationship IN ('parent', 'legal_guardian', 'other_authorised')
  )
);

DROP TRIGGER IF EXISTS trg_parental_consents_updated_at ON public.parental_consents;
CREATE TRIGGER trg_parental_consents_updated_at
  BEFORE UPDATE ON public.parental_consents
  FOR EACH ROW
  EXECUTE FUNCTION public.qc_parental_consent_set_updated_at();

-- -----------------------------------------------------------------------------
-- parental_consent_tokens
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.parental_consent_tokens (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id     uuid NOT NULL REFERENCES public.users (id) ON DELETE CASCADE,
  token_hash  text NOT NULL UNIQUE,
  created_at  timestamptz NOT NULL DEFAULT now(),
  expires_at  timestamptz NOT NULL,
  is_active   boolean NOT NULL DEFAULT true,
  used_at     timestamptz,
  revoked_at  timestamptz,
  CONSTRAINT parental_consent_tokens_hash_hex_chk CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  CONSTRAINT parental_consent_tokens_expiry_chk CHECK (expires_at > created_at)
);

CREATE UNIQUE INDEX IF NOT EXISTS parental_consent_tokens_one_active_per_user
  ON public.parental_consent_tokens (user_id)
  WHERE is_active;

CREATE INDEX IF NOT EXISTS parental_consent_tokens_user_id_idx
  ON public.parental_consent_tokens (user_id);

-- -----------------------------------------------------------------------------
-- system_modals: partial unique index for reserved consent path
-- Fails if duplicates exist — clear them first (see APPLY.md)
-- -----------------------------------------------------------------------------
CREATE UNIQUE INDEX IF NOT EXISTS system_modals_parental_consent_one_per_user
  ON public.system_modals (target_user_id)
  WHERE button_link = '/account/parental-consent'
    AND target_user_id IS NOT NULL;

-- -----------------------------------------------------------------------------
-- Sync consent requirement + modal after DOB/age change
-- target_type: auto-detected from existing individual modals, else 'individual'
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sync_parental_consent_requirement()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_age integer;
  v_has_consent boolean;
  -- Confirmed on icvegtgayxjqtwpyhqpm: per-user modals use target_type = 'user'
  v_target_type text := 'user';
  v_title text := 'Parent/Guardian Consent Required';
  v_message text := 'You are under 18. Please ask your parent or legal guardian to complete the consent form before you submit an application.';
  v_button text := 'Complete Consent Form';
  v_link text := '/account/parental-consent';
BEGIN
  IF TG_OP = 'UPDATE'
     AND NEW.date_of_birth IS NOT DISTINCT FROM OLD.date_of_birth
     AND NEW.age IS NOT DISTINCT FROM OLD.age THEN
    RETURN NEW;
  END IF;

  v_age := COALESCE(NEW.age, public.qc_calculate_age(NEW.date_of_birth));

  IF v_age IS NULL THEN
    UPDATE public.system_modals
       SET is_active = false
     WHERE target_user_id = NEW.id
       AND button_link = v_link
       AND is_active = true;
    RETURN NEW;
  END IF;

  IF v_age >= 18 THEN
    UPDATE public.system_modals
       SET is_active = false
     WHERE target_user_id = NEW.id
       AND button_link = v_link
       AND is_active = true;
    RETURN NEW;
  END IF;

  INSERT INTO public.parental_consents (user_id, has_consented)
  VALUES (NEW.id, false)
  ON CONFLICT (user_id) DO NOTHING;

  SELECT (has_consented AND revoked_at IS NULL)
    INTO v_has_consent
  FROM public.parental_consents
  WHERE user_id = NEW.id;

  IF COALESCE(v_has_consent, false) THEN
    UPDATE public.system_modals
       SET is_active = false
     WHERE target_user_id = NEW.id
       AND button_link = v_link
       AND is_active = true;
    RETURN NEW;
  END IF;

  INSERT INTO public.system_modals (
    title, message, button_text, button_link,
    target_type, target_plan, is_active, show_on_login, target_user_id
  )
  VALUES (
    v_title, v_message, v_button, v_link,
    v_target_type, NULL, true, true, NEW.id
  )
  ON CONFLICT (target_user_id)
    WHERE button_link = '/account/parental-consent' AND target_user_id IS NOT NULL
  DO UPDATE SET
    title = EXCLUDED.title,
    message = EXCLUDED.message,
    button_text = EXCLUDED.button_text,
    button_link = EXCLUDED.button_link,
    target_type = EXCLUDED.target_type,
    target_plan = NULL,
    is_active = true,
    show_on_login = true;

  RETURN NEW;
EXCEPTION
  WHEN OTHERS THEN
    RAISE WARNING 'sync_parental_consent_requirement failed for %: %', NEW.id, SQLERRM;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_sync_parental_consent_requirement ON public.users;
CREATE TRIGGER trg_sync_parental_consent_requirement
  AFTER INSERT OR UPDATE OF date_of_birth, age ON public.users
  FOR EACH ROW
  EXECUTE FUNCTION public.sync_parental_consent_requirement();

-- -----------------------------------------------------------------------------
-- Deactivate modal only when has_consented: false → true
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.deactivate_parental_consent_modal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF OLD.has_consented = false AND NEW.has_consented = true THEN
    UPDATE public.system_modals
       SET is_active = false
     WHERE target_user_id = NEW.user_id
       AND button_link = '/account/parental-consent'
       AND is_active = true;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_deactivate_parental_consent_modal ON public.parental_consents;
CREATE TRIGGER trg_deactivate_parental_consent_modal
  AFTER UPDATE OF has_consented ON public.parental_consents
  FOR EACH ROW
  EXECUTE FUNCTION public.deactivate_parental_consent_modal();

-- -----------------------------------------------------------------------------
-- RLS — deny client access; service_role / SECURITY DEFINER only
-- -----------------------------------------------------------------------------
ALTER TABLE public.parental_consents ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.parental_consent_tokens ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.parental_consents FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.parental_consent_tokens FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.sync_parental_consent_requirement() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.deactivate_parental_consent_modal() FROM PUBLIC, anon, authenticated;

COMMIT;
