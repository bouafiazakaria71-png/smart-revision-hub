-- Secure student quiz delivery and server-side grading.
-- Apply after supabase-security-hardening.sql.
-- Students receive question text/options only; answer keys remain server-side.

BEGIN;

-- Remove legacy function execution grants that are only needed by triggers or old clients.
REVOKE ALL ON FUNCTION public.handle_new_user() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.rls_auto_enable() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.consume_ai_daily_limit() FROM PUBLIC, anon, authenticated;

-- Remove duplicate legacy profile policies from the initial schema.
DROP POLICY IF EXISTS "profiles read own" ON public.profiles;
DROP POLICY IF EXISTS "profiles update own" ON public.profiles;

-- Never expose answer keys or explanations through direct table reads.
DROP POLICY IF EXISTS "study questions public read" ON public.study_questions;
DROP POLICY IF EXISTS "study questions admin read" ON public.study_questions;
CREATE POLICY "study questions admin read"
  ON public.study_questions FOR SELECT TO authenticated
  USING ((SELECT private.is_admin()));

REVOKE ALL ON TABLE public.study_questions FROM anon;
REVOKE SELECT ON TABLE public.study_questions FROM authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.study_questions TO authenticated;

-- The deprecated JSON questions field on study_resources must not be readable by clients.
-- All current question-bank content is stored in study_questions.
REVOKE SELECT ON TABLE public.study_resources FROM anon, authenticated;
GRANT SELECT (id, title, subject, level, stream, kind, description, file_url, video_url, created_by, created_at)
  ON TABLE public.study_resources TO anon, authenticated;

-- Students may record that they reviewed a lesson, but may not write quiz scores.
-- The grading RPC below updates score columns under its tightly checked security-definer context.
REVOKE INSERT, UPDATE ON TABLE public.lesson_progress FROM authenticated;
GRANT INSERT (user_id, resource_id, reviewed_at) ON TABLE public.lesson_progress TO authenticated;
GRANT UPDATE (reviewed_at) ON TABLE public.lesson_progress TO authenticated;

CREATE OR REPLACE FUNCTION public.get_study_question_counts()
RETURNS TABLE (resource_id uuid, question_count integer)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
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

  RETURN QUERY
  SELECT q.resource_id, COUNT(*)::integer
    FROM public.study_questions AS q
    JOIN public.study_resources AS r ON r.id = q.resource_id
    WHERE r.kind <> 'حولية'
      AND (
        v_role = 'admin'
        OR (
          COALESCE(v_level, '') <> ''
          AND COALESCE(v_stream, '') <> ''
          AND r.level = v_level
          AND (r.stream IS NULL OR r.stream = '' OR r.stream = v_stream)
        )
      )
    GROUP BY q.resource_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_lesson_quiz_questions(p_resource_id uuid)
RETURNS TABLE (id uuid, question text, options jsonb, sort_order integer)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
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

  IF NOT EXISTS (
    SELECT 1
      FROM public.study_resources AS r
      WHERE r.id = p_resource_id
        AND r.kind <> 'حولية'
        AND (
          v_role = 'admin'
          OR (
            COALESCE(v_level, '') <> ''
            AND COALESCE(v_stream, '') <> ''
            AND r.level = v_level
            AND (r.stream IS NULL OR r.stream = '' OR r.stream = v_stream)
          )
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

CREATE OR REPLACE FUNCTION public.submit_study_quiz(
  p_resource_id uuid,
  p_answers jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_user_id uuid := (SELECT auth.uid());
  v_role text;
  v_level text;
  v_stream text;
  v_total integer;
  v_answer_count integer;
  v_unique_count integer;
  v_correct integer;
  v_score integer;
  v_results jsonb;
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

  IF NOT EXISTS (
    SELECT 1
      FROM public.study_resources AS r
      WHERE r.id = p_resource_id
        AND r.kind <> 'حولية'
        AND (
          v_role = 'admin'
          OR (
            COALESCE(v_level, '') <> ''
            AND COALESCE(v_stream, '') <> ''
            AND r.level = v_level
            AND (r.stream IS NULL OR r.stream = '' OR r.stream = v_stream)
          )
        )
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Resource is not available for this study profile';
  END IF;

  IF jsonb_typeof(p_answers) <> 'array'
     OR jsonb_array_length(p_answers) < 1
     OR jsonb_array_length(p_answers) > 100 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Invalid quiz answers';
  END IF;

  IF EXISTS (
    SELECT 1
      FROM jsonb_array_elements(p_answers) AS entry(value)
      WHERE jsonb_typeof(entry.value) <> 'object'
         OR NOT (entry.value ? 'question_id')
         OR NOT (entry.value ? 'selected_option')
         OR COALESCE(entry.value->>'question_id', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
         OR COALESCE(entry.value->>'selected_option', '') !~ '^[0-9]+$'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Invalid quiz answer format';
  END IF;

  SELECT COUNT(*)::integer
    INTO v_total
    FROM public.study_questions AS q
    WHERE q.resource_id = p_resource_id;

  SELECT COUNT(*)::integer, COUNT(DISTINCT entry.value->>'question_id')::integer
    INTO v_answer_count, v_unique_count
    FROM jsonb_array_elements(p_answers) AS entry(value);

  IF v_total < 1 OR v_total > 100
     OR v_answer_count <> v_total
     OR v_unique_count <> v_total THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'The submitted answers do not match this quiz';
  END IF;

  IF EXISTS (
    SELECT 1
      FROM jsonb_to_recordset(p_answers) AS a(question_id uuid, selected_option integer)
      LEFT JOIN public.study_questions AS q
        ON q.id = a.question_id
       AND q.resource_id = p_resource_id
      WHERE q.id IS NULL
         OR a.selected_option < 0
         OR a.selected_option >= jsonb_array_length(q.options)
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'An answer does not belong to this quiz';
  END IF;

  SELECT COUNT(*) FILTER (WHERE q.correct_answer = a.selected_option)::integer
    INTO v_correct
    FROM jsonb_to_recordset(p_answers) AS a(question_id uuid, selected_option integer)
    JOIN public.study_questions AS q
      ON q.id = a.question_id
     AND q.resource_id = p_resource_id;

  v_score := ROUND((100.0 * v_correct) / v_total)::integer;

  SELECT jsonb_agg(
    jsonb_build_object(
      'question_id', q.id,
      'question', q.question,
      'options', q.options,
      'selected_option', a.selected_option,
      'correct_answer', q.correct_answer,
      'is_correct', q.correct_answer = a.selected_option,
      'explanation', q.explanation
    )
    ORDER BY q.sort_order, q.created_at, q.id
  )
  INTO v_results
  FROM jsonb_to_recordset(p_answers) AS a(question_id uuid, selected_option integer)
  JOIN public.study_questions AS q
    ON q.id = a.question_id
   AND q.resource_id = p_resource_id;

  INSERT INTO public.lesson_progress (
    user_id, resource_id, reviewed_at, attempt_count, last_score, best_score, updated_at
  )
  VALUES (v_user_id, p_resource_id, now(), 1, v_score, v_score, now())
  ON CONFLICT (user_id, resource_id)
  DO UPDATE SET
    attempt_count = public.lesson_progress.attempt_count + 1,
    last_score = EXCLUDED.last_score,
    best_score = GREATEST(COALESCE(public.lesson_progress.best_score, 0), EXCLUDED.best_score),
    reviewed_at = COALESCE(public.lesson_progress.reviewed_at, EXCLUDED.reviewed_at),
    updated_at = now();

  RETURN jsonb_build_object(
    'total', v_total,
    'correct', v_correct,
    'score', v_score,
    'results', COALESCE(v_results, '[]'::jsonb)
  );
END;
$function$;

ALTER FUNCTION public.get_study_question_counts() OWNER TO postgres;
ALTER FUNCTION public.get_lesson_quiz_questions(uuid) OWNER TO postgres;
ALTER FUNCTION public.submit_study_quiz(uuid, jsonb) OWNER TO postgres;

REVOKE ALL ON FUNCTION public.get_study_question_counts() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_lesson_quiz_questions(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.submit_study_quiz(uuid, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_study_question_counts() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_lesson_quiz_questions(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.submit_study_quiz(uuid, jsonb) TO authenticated;

COMMENT ON FUNCTION public.get_study_question_counts() IS
  'Returns only question counts for resources available to the signed-in study profile.';
COMMENT ON FUNCTION public.get_lesson_quiz_questions(uuid) IS
  'Returns quiz questions and options only; answer keys stay in the database.';
COMMENT ON FUNCTION public.submit_study_quiz(uuid, jsonb) IS
  'Grades a lesson quiz on the server and updates that user lesson progress.';

COMMIT;
