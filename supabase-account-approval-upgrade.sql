-- Student account approval gate for Ali Ibn Abi Talib Smart Revision Hub.
-- Existing accounts remain active. Newly-created profiles default to pending.
BEGIN;

-- Existing Auth users keep their current access. New profile rows get false by default.
ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS account_approved boolean;

UPDATE public.profiles
SET account_approved = true
WHERE account_approved IS NULL;

ALTER TABLE public.profiles
  ALTER COLUMN account_approved SET DEFAULT false;
ALTER TABLE public.profiles
  ALTER COLUMN account_approved SET NOT NULL;

-- Needed for the self-profile and admin-only approval update policies.
GRANT UPDATE ON TABLE public.profiles TO authenticated;

-- Internal approval check. Admins are always allowed; students need explicit approval.
CREATE OR REPLACE FUNCTION private.is_account_approved()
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
      AND (p.role = 'admin' OR p.account_approved IS TRUE)
  );
$$;
ALTER FUNCTION private.is_account_approved() OWNER TO postgres;
REVOKE ALL ON FUNCTION private.is_account_approved() FROM PUBLIC, anon;
GRANT USAGE ON SCHEMA private TO authenticated;
GRANT EXECUTE ON FUNCTION private.is_account_approved() TO authenticated;

-- A student cannot approve their own account through the public profile update API.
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

-- Only approved students and admins may read the study library.
DROP POLICY IF EXISTS "resources public read" ON public.study_resources;
DROP POLICY IF EXISTS "resources authenticated read" ON public.study_resources;
CREATE POLICY "resources authenticated read"
  ON public.study_resources
  FOR SELECT
  TO authenticated
  USING ((SELECT private.is_account_approved()));

REVOKE ALL PRIVILEGES ON TABLE public.study_resources FROM PUBLIC, anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.study_resources TO authenticated;

-- The quiz question RPC is SECURITY DEFINER, so add the approval check inside it as well.
DO $approval_migration$
DECLARE
  v_definition text;
  v_original text;
BEGIN
  v_definition := pg_get_functiondef('public.get_quiz_questions(uuid)'::regprocedure);
  v_original := v_definition;
  IF position('private.is_account_approved()' in v_definition) = 0 THEN
    IF position('where p_resource_id is null or l.resource_id = p_resource_id' in v_definition) = 0
       OR position('where p_resource_id is null or m.resource_id = p_resource_id' in v_definition) = 0 THEN
      RAISE EXCEPTION 'Could not locate expected quiz reader filters; review get_quiz_questions before applying approval gate';
    END IF;
    v_definition := replace(
      v_definition,
      'where p_resource_id is null or l.resource_id = p_resource_id',
      'where (SELECT private.is_account_approved()) and (p_resource_id is null or l.resource_id = p_resource_id)'
    );
    v_definition := replace(
      v_definition,
      'where p_resource_id is null or m.resource_id = p_resource_id',
      'where (SELECT private.is_account_approved()) and (p_resource_id is null or m.resource_id = p_resource_id)'
    );
    IF v_definition = v_original THEN
      RAISE EXCEPTION 'Quiz reader approval check was not applied';
    END IF;
    EXECUTE v_definition;
  END IF;

  -- Block pending accounts from checking individual answers.
  v_definition := pg_get_functiondef('public.check_quiz_question_answer(uuid,text,integer)'::regprocedure);
  IF position('private.is_account_approved()' in v_definition) = 0 THEN
    v_original := v_definition;
    v_definition := replace(
      v_definition,
      $old$  if v_user_id is null then
    raise exception using errcode = '42501', message = 'Sign-in required';
  end if;$old$,
      $new$  if v_user_id is null then
    raise exception using errcode = '42501', message = 'Sign-in required';
  end if;
  if not (select private.is_account_approved()) then
    raise exception using errcode = '42501', message = 'Account awaits administrator approval';
  end if;$new$
    );
    IF v_definition = v_original THEN
      RAISE EXCEPTION 'Could not add approval check to check_quiz_question_answer';
    END IF;
    EXECUTE v_definition;
  END IF;

  -- Block pending accounts from submitting quiz attempts.
  v_definition := pg_get_functiondef('public.submit_quiz_attempt(uuid,jsonb)'::regprocedure);
  IF position('private.is_account_approved()' in v_definition) = 0 THEN
    v_original := v_definition;
    v_definition := replace(
      v_definition,
      $old$  if v_user is null then
    raise exception using errcode = '42501', message = 'Sign-in required';
  end if;$old$,
      $new$  if v_user is null then
    raise exception using errcode = '42501', message = 'Sign-in required';
  end if;
  if not (select private.is_account_approved()) then
    raise exception using errcode = '42501', message = 'Account awaits administrator approval';
  end if;$new$
    );
    IF v_definition = v_original THEN
      RAISE EXCEPTION 'Could not add approval check to submit_quiz_attempt';
    END IF;
    EXECUTE v_definition;
  END IF;

  -- Block pending accounts from recording lesson progress.
  v_definition := pg_get_functiondef('public.mark_lesson_reviewed(uuid)'::regprocedure);
  IF position('private.is_account_approved()' in v_definition) = 0 THEN
    v_original := v_definition;
    v_definition := replace(
      v_definition,
      $old$  if v_user is null then
    raise exception using errcode = '42501', message = 'Sign-in required';
  end if;$old$,
      $new$  if v_user is null then
    raise exception using errcode = '42501', message = 'Sign-in required';
  end if;
  if not (select private.is_account_approved()) then
    raise exception using errcode = '42501', message = 'Account awaits administrator approval';
  end if;$new$
    );
    IF v_definition = v_original THEN
      RAISE EXCEPTION 'Could not add approval check to mark_lesson_reviewed';
    END IF;
    EXECUTE v_definition;
  END IF;
END;
$approval_migration$;

REVOKE ALL ON FUNCTION public.get_quiz_questions(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_quiz_questions(uuid) TO authenticated;

NOTIFY pgrst, 'reload schema';
COMMIT;
