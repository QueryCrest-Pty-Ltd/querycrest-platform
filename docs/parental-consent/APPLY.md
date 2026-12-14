# Parental Consent — What you need to do

Backend **source is ready in the repo**. I could not push it to Supabase from this machine (CLI not logged in / project not linked). Do the steps below on project **`icvegtgayxjqtwpyhqpm`**.

---

## A. Apply SQL (Dashboard — ~5 min)

1. Open [Supabase Dashboard](https://supabase.com/dashboard) → project **`icvegtgayxjqtwpyhqpm`** → **SQL Editor**.

2. **Pre-checks** (run and note results):

```sql
-- users PK
SELECT column_name, data_type
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'users'
  AND column_name IN ('id', 'date_of_birth', 'age');

-- modal target_type values already in use
SELECT DISTINCT target_type FROM public.system_modals;

-- duplicates that would block the unique index
SELECT target_user_id, count(*)
FROM public.system_modals
WHERE button_link = '/account/parental-consent'
GROUP BY target_user_id
HAVING count(*) > 1;
```

3. If step 2 shows duplicates, deactivate extras first, then continue.

4. Run migration **1** in full:  
   `supabase/migrations/202612140001_parental_consent_schema.sql`

5. Run migration **2** in full:  
   `supabase/migrations/202612140002_parental_consent_rpcs.sql`

6. Smoke-check:

```sql
SELECT to_regclass('public.parental_consents');
SELECT to_regclass('public.parental_consent_tokens');
SELECT public.qc_calculate_age('2010-03-12'::date); -- expect 16 in 2026
```

---

## B. Deploy Edge Functions (CLI — preferred)

From the repo root in PowerShell:

```powershell
npx supabase login
npx supabase link --project-ref icvegtgayxjqtwpyhqpm

npx supabase functions deploy generateConsentToken --no-verify-jwt
npx supabase functions deploy validateConsentToken --no-verify-jwt
npx supabase functions deploy submitParentalConsent --no-verify-jwt
```

`SUPABASE_URL` and `SUPABASE_SERVICE_ROLE_KEY` are already available to Edge Functions in the project — no extra secrets required for basic deploy.

**Dashboard alternative:** Edge Functions → Create function → paste each `index.ts` (and ensure `_shared/parental-consent.ts` is included / inlined if the UI cannot upload shared folders). CLI is much easier for `_shared`.

---

## C. Create a test minor (SQL)

Pick a real test student UUID (`auth.users` / `public.users` id):

```sql
-- Replace :user_id
UPDATE public.users
SET date_of_birth = '2010-03-12'  -- under 18
WHERE id = ':user_id';

-- Confirm age + modal
SELECT id, date_of_birth, age FROM public.users WHERE id = ':user_id';

SELECT id, title, button_link, is_active, target_type, target_user_id
FROM public.system_modals
WHERE target_user_id = ':user_id'
  AND button_link = '/account/parental-consent';
```

---

## D. Dashboard button (frontend — needs your approval to edit)

`user-dashboard.html` currently does `location.href = md.button_link`.  
It must call `generateConsentToken` then open the returned URL.

**Proposed change** (tell me “approve dashboard edit” and I will apply it):

```js
async function openParentalConsentFromModal() {
  const res = await authFetch(`${API}/generateConsentToken`, { method: "POST" });
  const data = await res.json().catch(() => ({}));
  if (!res.ok || !data.url) {
    showToast(data.error || "Could not open consent form.", "error");
    return;
  }
  window.location.href = data.url;
}
```

Wire that when `button_link` is `/account/parental-consent` (or ends with `parental-consent`).

Also deploy/host `account/parental-consent.html` on `https://www.querycrest.com/account/parental-consent`.

---

## E. Application submit gate (later)

In the existing application submit Edge Function, reject when:

```sql
SELECT public.qc_student_may_submit_application(user_id);  -- must be true
```

Do not change that function until you approve editing existing Edge Functions.

---

## F. After Kgodisho security sign-off

- Replace **interim** soft verification in `submitParentalConsent` / `_shared/parental-consent.ts` with his approved guardian verification.
- Do **not** go live to students until then + legal declaration approval.

---

## Quick test journey (after A–D)

1. Log in as the test minor → System Modal should appear.  
2. Click **Complete Consent Form** → lands on consent page (token in fragment, then stripped).  
3. Read declaration, fill guardian form, tick all 3, submit.  
4. Success → Return to Dashboard → consent modal should be inactive.  
5. Check row: `SELECT * FROM parental_consents WHERE user_id = '...';`
