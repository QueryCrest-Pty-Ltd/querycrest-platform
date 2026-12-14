-- Reconcile under-18 users after schema apply (backfill ran before sync trigger existed)

INSERT INTO public.parental_consents (user_id, has_consented)
SELECT u.id, false
FROM public.users u
WHERE u.age IS NOT NULL AND u.age < 18
ON CONFLICT (user_id) DO NOTHING;

INSERT INTO public.system_modals (
  title, message, button_text, button_link,
  target_type, target_plan, is_active, show_on_login, target_user_id
)
SELECT
  'Parent/Guardian Consent Required',
  'You are under 18. Please ask your parent or legal guardian to complete the consent form before you submit an application.',
  'Complete Consent Form',
  '/account/parental-consent',
  'user',
  NULL,
  true,
  true,
  u.id
FROM public.users u
JOIN public.parental_consents pc ON pc.user_id = u.id
WHERE u.age IS NOT NULL
  AND u.age < 18
  AND pc.has_consented = false
  AND NOT EXISTS (
    SELECT 1 FROM public.system_modals sm
    WHERE sm.target_user_id = u.id
      AND sm.button_link = '/account/parental-consent'
  );

UPDATE public.system_modals sm
SET
  is_active = true,
  show_on_login = true,
  title = 'Parent/Guardian Consent Required',
  message = 'You are under 18. Please ask your parent or legal guardian to complete the consent form before you submit an application.',
  button_text = 'Complete Consent Form',
  target_type = 'user'
WHERE sm.button_link = '/account/parental-consent'
  AND sm.target_user_id IN (
    SELECT id FROM public.users WHERE age IS NOT NULL AND age < 18
  )
  AND EXISTS (
    SELECT 1 FROM public.parental_consents pc
    WHERE pc.user_id = sm.target_user_id
      AND pc.has_consented = false
  );
