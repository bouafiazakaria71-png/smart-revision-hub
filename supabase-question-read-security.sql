-- Expose only safe quiz fields to eligible authenticated students.
-- Keep answer keys available through an administrator-only RPC and server grading.
BEGIN;

DROP POLICY IF EXISTS "study questions admin read" ON public.study_questions;
DROP POLICY IF EXISTS "study questions profile read" ON public.study_questions;

CREATE POLICY "study questions profile read"
  ON public.study_questions FOR SELECT TO authenticated
  USING (
    (SELECT private.is_admin())
    OR EXISTS (
      SELECT 1
        FROM public.study_resources AS r
        JOIN public.profiles AS p ON p.id = (SELECT auth.uid())
       WHERE r.id = study_questions.resource_id
         AND r.kind <> 'حولية'
         AND COALESCE(p.level, '') <> ''
         AND COALESCE(p.stream, '') <> ''
         AND r.level = p.level
         AND (r.stream IS NULL OR r.stream = '' OR r.stream = p.stream)
    )
  );

-- Column grants intentionally exclude correct_answer and explanation.
REVOKE ALL PRIVILEGES ON TABLE public.study_questions FROM anon, authenticated;
GRANT SELECT (id, resource_id, question, options, sort_order, created_at)
  ON TABLE public.study_questions TO authenticated;
GRANT INSERT, UPDATE, DELETE ON TABLE public.study_questions TO authenticated;

CREATE OR REPLACE FUNCTION public.get_study_question_counts()
RETURNS TABLE (resource_id uuid, question_count integer)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $function$
  SELECT q.resource_id, COUNT(*)::integer
    FROM public.study_questions AS q
    JOIN public.study_resources AS r ON r.id = q.resource_id
    WHERE r.kind <> 'حولية'
    GROUP BY q.resource_id;
$function$;

CREATE OR REPLACE FUNCTION public.get_lesson_quiz_questions(p_resource_id uuid)
RETURNS TABLE (id uuid, question text, options jsonb, sort_order integer)
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $function$
DECLARE
  v_user_id uuid := (SELECT auth.uid());
  v_role text;
  v_level text;
  v_stream text;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Sign-in required';
  END IF;

  SELECT p.role, p.level, p.stream
    INTO v_role, v_level, v_stream
    FROM public.profiles AS p
    WHERE p.id = v_user_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Student profile not found';
  END IF;

  IF v_role <> 'admin' AND (
    COALESCE(v_level, '') = ''
    OR COALESCE(v_stream, '') = ''
    OR NOT EXISTS (
      SELECT 1 FROM public.study_resources AS r
       WHERE r.id = p_resource_id
         AND r.kind <> 'حولية'
         AND r.level = v_level
         AND (r.stream IS NULL OR r.stream = '' OR r.stream = v_stream)
    )
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Resource is not available for this study profile';
  END IF;

  RETURN QUERY
  SELECT q.id, q.question, q.options, q.sort_order
    FROM public.study_questions AS q
    WHERE q.resource_id = p_resource_id
    ORDER BY q.sort_order, q.created_at, q.id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_admin_study_questions(p_resource_id uuid DEFAULT NULL)
RETURNS TABLE (
  id uuid,
  resource_id uuid,
  question text,
  options jsonb,
  correct_answer integer,
  explanation text,
  sort_order integer,
  created_at timestamptz
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF (SELECT auth.uid()) IS NULL OR NOT (SELECT private.is_admin()) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Administrator access required';
  END IF;

  RETURN QUERY
  SELECT q.id, q.resource_id, q.question, q.options,
         q.correct_answer, q.explanation, q.sort_order, q.created_at
    FROM public.study_questions AS q
   WHERE p_resource_id IS NULL OR q.resource_id = p_resource_id
   ORDER BY q.sort_order, q.created_at, q.id;
END;
$function$;

ALTER FUNCTION public.get_admin_study_questions(uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_admin_study_questions(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_admin_study_questions(uuid) TO authenticated;

COMMENT ON FUNCTION public.get_study_question_counts() IS
  'Invokes under caller RLS and returns only counts of questions visible to the signed-in profile.';
COMMENT ON FUNCTION public.get_lesson_quiz_questions(uuid) IS
  'Invokes under caller RLS and returns question text/options only; answer keys stay private.';
COMMENT ON FUNCTION public.get_admin_study_questions(uuid) IS
  'Returns answer keys and explanations only to a profile with the protected admin role.';

COMMIT;
