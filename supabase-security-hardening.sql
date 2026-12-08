-- Supabase security hardening for the existing Ali Bin Abi Talib learning platform.
-- Run after supabase-schema.sql, supabase-lesson-quiz-upgrade.sql,
-- and supabase-student-analytics-upgrade.sql.
-- Admin authorization relies on the protected profiles.role value.
-- The admin portal additionally verifies Cloudflare Turnstile server-side to deter automated access.

BEGIN;

CREATE SCHEMA IF NOT EXISTS private;
REVOKE ALL ON SCHEMA private FROM PUBLIC, anon;
GRANT USAGE ON SCHEMA private TO authenticated;

CREATE OR REPLACE FUNCTION private.is_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.profiles AS p
    WHERE p.id = (SELECT auth.uid())
      AND p.role = 'admin'
  );
$$;
ALTER FUNCTION private.is_admin() OWNER TO postgres;
REVOKE ALL ON FUNCTION private.is_admin() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.is_admin() TO authenticated;

-- New students remain pending until an administrator approves their profile.
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS account_approved boolean;
UPDATE public.profiles SET account_approved = true WHERE account_approved IS NULL;
ALTER TABLE public.profiles ALTER COLUMN account_approved SET DEFAULT false;
ALTER TABLE public.profiles ALTER COLUMN account_approved SET NOT NULL;

CREATE OR REPLACE FUNCTION private.is_account_approved()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.profiles AS p
    WHERE p.id = (SELECT auth.uid())
      AND (p.role = 'admin' OR p.account_approved IS TRUE)
  );
$$;
ALTER FUNCTION private.is_account_approved() OWNER TO postgres;
REVOKE ALL ON FUNCTION private.is_account_approved() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.is_account_approved() TO authenticated;

CREATE OR REPLACE FUNCTION public.protect_profile_role()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = 'pg_catalog'
AS $$
BEGIN
  IF NEW.role IS DISTINCT FROM OLD.role AND current_user <> 'postgres' THEN
    RAISE EXCEPTION 'Changing profile role is not allowed';
  END IF;
  IF NEW.email IS DISTINCT FROM OLD.email AND current_user <> 'postgres' THEN
    RAISE EXCEPTION 'Changing profile email is not allowed';
  END IF;
  IF NEW.account_approved IS DISTINCT FROM OLD.account_approved
     AND current_user <> 'postgres'
     AND NOT (SELECT private.is_admin()) THEN
    RAISE EXCEPTION 'Only an administrator can change account approval';
  END IF;
  NEW.updated_at = now();
  RETURN NEW;
END;
$$;

DROP POLICY IF EXISTS "profiles read own or admin" ON public.profiles;
CREATE POLICY "profiles read own or admin"
  ON public.profiles FOR SELECT TO authenticated
  USING ((SELECT auth.uid()) = id OR (SELECT private.is_admin()));

DROP POLICY IF EXISTS "profiles update own or admin" ON public.profiles;
CREATE POLICY "profiles update own or admin"
  ON public.profiles FOR UPDATE TO authenticated
  USING ((SELECT auth.uid()) = id OR (SELECT private.is_admin()))
  WITH CHECK ((SELECT auth.uid()) = id OR (SELECT private.is_admin()));

GRANT UPDATE ON TABLE public.profiles TO authenticated;

DROP POLICY IF EXISTS "resources admin insert" ON public.study_resources;
CREATE POLICY "resources admin insert"
  ON public.study_resources FOR INSERT TO authenticated
  WITH CHECK (created_by = (SELECT auth.uid()) AND (SELECT private.is_admin()));

DROP POLICY IF EXISTS "resources admin update" ON public.study_resources;
CREATE POLICY "resources admin update"
  ON public.study_resources FOR UPDATE TO authenticated
  USING ((SELECT private.is_admin()))
  WITH CHECK ((SELECT private.is_admin()));

DROP POLICY IF EXISTS "resources admin delete" ON public.study_resources;
CREATE POLICY "resources admin delete"
  ON public.study_resources FOR DELETE TO authenticated
  USING ((SELECT private.is_admin()));

DROP POLICY IF EXISTS "study questions admin insert" ON public.study_questions;
CREATE POLICY "study questions admin insert"
  ON public.study_questions FOR INSERT TO authenticated
  WITH CHECK (created_by = (SELECT auth.uid()) AND (SELECT private.is_admin()));

DROP POLICY IF EXISTS "study questions admin update" ON public.study_questions;
CREATE POLICY "study questions admin update"
  ON public.study_questions FOR UPDATE TO authenticated
  USING ((SELECT private.is_admin()))
  WITH CHECK ((SELECT private.is_admin()));

DROP POLICY IF EXISTS "study questions admin delete" ON public.study_questions;
CREATE POLICY "study questions admin delete"
  ON public.study_questions FOR DELETE TO authenticated
  USING ((SELECT private.is_admin()));

DROP POLICY IF EXISTS "lesson progress admin read all" ON public.lesson_progress;
DROP POLICY IF EXISTS "lesson progress read own" ON public.lesson_progress;
CREATE POLICY "lesson progress read own or admin"
  ON public.lesson_progress FOR SELECT TO authenticated
  USING ((SELECT auth.uid()) = user_id OR (SELECT private.is_admin()));

DROP POLICY IF EXISTS "study pdf admin upload" ON storage.objects;
CREATE POLICY "study pdf admin upload"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'study-pdfs' AND (SELECT private.is_admin()));

DROP POLICY IF EXISTS "study pdf admin update" ON storage.objects;
CREATE POLICY "study pdf admin update"
  ON storage.objects FOR UPDATE TO authenticated
  USING (bucket_id = 'study-pdfs' AND (SELECT private.is_admin()))
  WITH CHECK (bucket_id = 'study-pdfs' AND (SELECT private.is_admin()));

DROP POLICY IF EXISTS "study pdf admin delete" ON storage.objects;
CREATE POLICY "study pdf admin delete"
  ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id = 'study-pdfs' AND (SELECT private.is_admin()));

DROP FUNCTION IF EXISTS public.is_admin();

ALTER TABLE public.ai_usage_daily ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.ai_usage_daily FROM PUBLIC, anon;
GRANT SELECT, INSERT, UPDATE ON TABLE public.ai_usage_daily TO authenticated;

DROP POLICY IF EXISTS "AI usage read own" ON public.ai_usage_daily;
CREATE POLICY "AI usage read own"
  ON public.ai_usage_daily FOR SELECT TO authenticated
  USING ((SELECT auth.uid()) = user_id);

DROP POLICY IF EXISTS "AI usage insert own" ON public.ai_usage_daily;
CREATE POLICY "AI usage insert own"
  ON public.ai_usage_daily FOR INSERT TO authenticated
  WITH CHECK (
    (SELECT auth.uid()) = user_id
    AND usage_date = CURRENT_DATE
    AND request_count = 1
  );

DROP POLICY IF EXISTS "AI usage update own" ON public.ai_usage_daily;
CREATE POLICY "AI usage update own"
  ON public.ai_usage_daily FOR UPDATE TO authenticated
  USING ((SELECT auth.uid()) = user_id AND usage_date = CURRENT_DATE)
  WITH CHECK ((SELECT auth.uid()) = user_id AND usage_date = CURRENT_DATE);

CREATE OR REPLACE FUNCTION public.guard_ai_usage_daily()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF current_user = 'postgres' THEN
    RETURN NEW;
  END IF;
  IF (SELECT auth.uid()) IS NULL OR NEW.user_id IS DISTINCT FROM (SELECT auth.uid()) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'AI usage rows belong to the signed-in user';
  END IF;
  IF NEW.usage_date IS DISTINCT FROM CURRENT_DATE THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'AI usage can only be recorded for the current day';
  END IF;
  IF TG_OP = 'INSERT' AND NEW.request_count <> 1 THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'AI usage counter must start at one';
  END IF;
  IF TG_OP = 'UPDATE' AND (
    NEW.user_id IS DISTINCT FROM OLD.user_id
    OR NEW.usage_date IS DISTINCT FROM OLD.usage_date
    OR NEW.request_count IS DISTINCT FROM OLD.request_count + 1
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'AI usage counter can only increase by one';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.guard_ai_usage_daily() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS guard_ai_usage_daily_trigger ON public.ai_usage_daily;
CREATE TRIGGER guard_ai_usage_daily_trigger
BEFORE INSERT OR UPDATE ON public.ai_usage_daily
FOR EACH ROW EXECUTE FUNCTION public.guard_ai_usage_daily();

CREATE OR REPLACE FUNCTION public.consume_ai_request()
RETURNS integer
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  consumed integer;
BEGIN
  IF (SELECT auth.uid()) IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Sign-in required';
  END IF;

  INSERT INTO public.ai_usage_daily (user_id, usage_date, request_count)
  VALUES ((SELECT auth.uid()), CURRENT_DATE, 1)
  ON CONFLICT (user_id, usage_date)
  DO UPDATE SET request_count = public.ai_usage_daily.request_count + 1
  WHERE public.ai_usage_daily.request_count < 25
  RETURNING request_count INTO consumed;

  RETURN COALESCE(consumed, 0);
END;
$$;
REVOKE ALL ON FUNCTION public.consume_ai_request() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.consume_ai_request() TO authenticated;


-- Least-privilege table grants. RLS determines which rows are available:
-- The study library and its quiz prompts are available only to signed-in users.
DROP POLICY IF EXISTS "resources public read" ON public.study_resources;
DROP POLICY IF EXISTS "resources authenticated read" ON public.study_resources;
CREATE POLICY "resources authenticated read"
  ON public.study_resources FOR SELECT TO authenticated
  USING ((SELECT private.is_account_approved()));

REVOKE ALL PRIVILEGES ON TABLE public.study_resources FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.study_resources TO authenticated;

-- Students receive quiz prompts/options through get_quiz_questions; the underlying
-- answer key table is only accessible to authenticated administrators via RLS/RPC.
REVOKE ALL PRIVILEGES ON TABLE public.study_questions FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.study_questions TO authenticated;

-- Student progress is read-only through the Data API. Validated RPCs perform writes.
REVOKE ALL PRIVILEGES ON TABLE public.lesson_progress FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.lesson_progress TO authenticated;

-- Keep the sanitized quiz reader behind Supabase Auth. SECURITY DEFINER
-- functions do not inherit table RLS, so EXECUTE must also be restricted.
REVOKE ALL PRIVILEGES ON FUNCTION public.get_quiz_questions(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_quiz_questions(uuid) TO authenticated;


-- A SECURITY DEFINER quiz reader must independently enforce account approval.
DO $approval_functions$
DECLARE
  v_definition text;
  v_original text;
BEGIN
  v_definition := pg_get_functiondef('public.get_quiz_questions(uuid)'::regprocedure);
  IF position('private.is_account_approved()' in v_definition) = 0 THEN
    v_original := v_definition;
    v_definition := replace(v_definition,
      'where p_resource_id is null or l.resource_id = p_resource_id',
      'where (SELECT private.is_account_approved()) and (p_resource_id is null or l.resource_id = p_resource_id)');
    v_definition := replace(v_definition,
      'where p_resource_id is null or m.resource_id = p_resource_id',
      'where (SELECT private.is_account_approved()) and (p_resource_id is null or m.resource_id = p_resource_id)');
    IF v_definition = v_original THEN RAISE EXCEPTION 'Could not gate get_quiz_questions'; END IF;
    EXECUTE v_definition;
  END IF;

  v_definition := pg_get_functiondef('public.check_quiz_question_answer(uuid,text,integer)'::regprocedure);
  IF position('private.is_account_approved()' in v_definition) = 0 THEN
    v_original := v_definition;
    v_definition := replace(v_definition,
      $old$  if v_user_id is null then
    raise exception using errcode = '42501', message = 'Sign-in required';
  end if;$old$,
      $new$  if v_user_id is null then
    raise exception using errcode = '42501', message = 'Sign-in required';
  end if;
  if not (select private.is_account_approved()) then
    raise exception using errcode = '42501', message = 'Account awaits administrator approval';
  end if;$new$);
    IF v_definition = v_original THEN RAISE EXCEPTION 'Could not gate check_quiz_question_answer'; END IF;
    EXECUTE v_definition;
  END IF;

  v_definition := pg_get_functiondef('public.submit_quiz_attempt(uuid,jsonb)'::regprocedure);
  IF position('private.is_account_approved()' in v_definition) = 0 THEN
    v_original := v_definition;
    v_definition := replace(v_definition,
      $old$  if v_user is null then
    raise exception using errcode = '42501', message = 'Sign-in required';
  end if;$old$,
      $new$  if v_user is null then
    raise exception using errcode = '42501', message = 'Sign-in required';
  end if;
  if not (select private.is_account_approved()) then
    raise exception using errcode = '42501', message = 'Account awaits administrator approval';
  end if;$new$);
    IF v_definition = v_original THEN RAISE EXCEPTION 'Could not gate submit_quiz_attempt'; END IF;
    EXECUTE v_definition;
  END IF;

  v_definition := pg_get_functiondef('public.mark_lesson_reviewed(uuid)'::regprocedure);
  IF position('private.is_account_approved()' in v_definition) = 0 THEN
    v_original := v_definition;
    v_definition := replace(v_definition,
      $old$  if v_user is null then
    raise exception using errcode = '42501', message = 'Sign-in required';
  end if;$old$,
      $new$  if v_user is null then
    raise exception using errcode = '42501', message = 'Sign-in required';
  end if;
  if not (select private.is_account_approved()) then
    raise exception using errcode = '42501', message = 'Account awaits administrator approval';
  end if;$new$);
    IF v_definition = v_original THEN RAISE EXCEPTION 'Could not gate mark_lesson_reviewed'; END IF;
    EXECUTE v_definition;
  END IF;
END;
$approval_functions$;

COMMIT;


-- 2026-12 production hardening follow-up:
-- The application reads study_resources through the authenticated Data API;
-- the grant below enables the request, while the row policy above remains the
-- authority for the exact resources visible to each account.
GRANT SELECT ON TABLE public.study_resources TO authenticated;

-- Uploaded PDFs are no longer publicly downloadable. The app resolves the
-- existing canonical object URLs into short-lived signed URLs after checking
-- this read policy. Administrators can access all PDFs; students can access
-- only PDFs referenced by a study resource visible under that student's RLS.
BEGIN;
UPDATE storage.buckets
SET public = false
WHERE id = 'study-pdfs';

DROP POLICY IF EXISTS "study pdf public read" ON storage.objects;
DROP POLICY IF EXISTS "study pdf authenticated visible resources" ON storage.objects;

CREATE POLICY "study pdf authenticated visible resources"
ON storage.objects
FOR SELECT
TO authenticated
USING (
  bucket_id = 'study-pdfs'
  AND (
    (SELECT private.is_admin())
    OR EXISTS (
      SELECT 1
      FROM public.study_resources AS r
      WHERE r.file_url =
        'https://fxrfxilxbxrkxadgfkxw.supabase.co/storage/v1/object/public/study-pdfs/'
        || storage.objects.name
    )
  )
);
COMMIT;
