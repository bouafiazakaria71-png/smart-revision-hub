-- Academic-path isolation and least-privilege access for the study library.
-- This migration changes policies, function guards, and SELECT grants only.
-- It does not modify or delete student accounts, resources, questions, or progress.

-- 1) Approved students may read only resources in their saved year and stream.
-- Admins retain access to the complete library.
DROP POLICY IF EXISTS "resources authenticated read" ON public.study_resources;
CREATE POLICY "resources authenticated read"
ON public.study_resources
FOR SELECT TO authenticated
USING (
  (SELECT private.is_account_approved())
  AND (
    (SELECT private.is_admin())
    OR EXISTS (
      SELECT 1
      FROM public.profiles AS p
      WHERE p.id = (SELECT auth.uid())
        AND p.role = 'student'
        AND p.account_approved IS TRUE
        AND NULLIF(BTRIM(p.level), '') IS NOT NULL
        AND NULLIF(BTRIM(p.stream), '') IS NOT NULL
        AND p.level = study_resources.level
        AND (
          study_resources.stream IS NULL
          OR study_resources.stream = ''
          OR study_resources.stream = p.stream
        )
    )
  )
);

-- 2) Do not expose the legacy JSON question column through the Data API.
-- Application queries use only the explicitly granted columns below.
REVOKE SELECT ON TABLE public.study_resources FROM anon, authenticated;
GRANT SELECT (
  id, title, subject, level, stream, kind, description,
  file_url, video_url, created_by, created_at
) ON TABLE public.study_resources TO authenticated;

-- 3) Return quiz questions only for the signed-in user's approved study path.
-- The response intentionally excludes correct_answer and explanation.
CREATE OR REPLACE FUNCTION public.get_quiz_questions(p_resource_id uuid DEFAULT NULL::uuid)
RETURNS TABLE(
  id text,
  resource_id uuid,
  question text,
  options jsonb,
  sort_order integer,
  created_at timestamptz
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
  WITH allowed_resources AS (
    SELECT r.id
    FROM public.study_resources AS r
    WHERE (SELECT private.is_account_approved())
      AND (
        (SELECT private.is_admin())
        OR EXISTS (
          SELECT 1
          FROM public.profiles AS p
          WHERE p.id = (SELECT auth.uid())
            AND p.role = 'student'
            AND p.account_approved IS TRUE
            AND NULLIF(BTRIM(p.level), '') IS NOT NULL
            AND NULLIF(BTRIM(p.stream), '') IS NOT NULL
            AND p.level = r.level
            AND (r.stream IS NULL OR r.stream = '' OR r.stream = p.stream)
            AND r.kind <> 'حولية'
        )
      )
  ),
  legacy_raw AS (
    SELECT
      r.id AS resource_id,
      r.created_at,
      item.value AS q,
      (item.ordinality - 1)::integer AS pos
    FROM public.study_resources AS r
    JOIN allowed_resources AS allowed ON allowed.id = r.id
    CROSS JOIN LATERAL jsonb_array_elements(
      CASE
        WHEN jsonb_typeof(r.questions) = 'array' THEN r.questions
        ELSE '[]'::jsonb
      END
    ) WITH ORDINALITY AS item(value, ordinality)
  ),
  legacy AS (
    SELECT
      'legacy-' || lr.resource_id::text || '-' || lr.pos::text AS id,
      lr.resource_id,
      BTRIM(lr.q ->> 'question') AS question,
      lr.q -> 'options' AS options,
      lr.pos AS sort_order,
      lr.created_at,
      CASE
        WHEN COALESCE(lr.q ->> 'correct_answer', '') ~ '^[0-9]+$'
          THEN (lr.q ->> 'correct_answer')::integer
        ELSE NULL
      END AS correct_answer
    FROM legacy_raw AS lr
    WHERE jsonb_typeof(lr.q) = 'object'
      AND jsonb_typeof(lr.q -> 'options') = 'array'
      AND jsonb_array_length(
        CASE
          WHEN jsonb_typeof(lr.q -> 'options') = 'array' THEN lr.q -> 'options'
          ELSE '[]'::jsonb
        END
      ) BETWEEN 2 AND 10
      AND NULLIF(BTRIM(lr.q ->> 'question'), '') IS NOT NULL
  ),
  legacy_valid AS (
    SELECT l.*
    FROM legacy AS l
    WHERE l.correct_answer IS NOT NULL
      AND l.correct_answer >= 0
      AND l.correct_answer < jsonb_array_length(
        CASE
          WHEN jsonb_typeof(l.options) = 'array' THEN l.options
          ELSE '[]'::jsonb
        END
      )
  ),
  managed AS (
    SELECT
      q.id::text AS id,
      q.resource_id,
      q.question,
      q.options,
      (100000 + ROW_NUMBER() OVER (
        PARTITION BY q.resource_id
        ORDER BY q.sort_order, q.created_at, q.id
      ))::integer AS sort_order,
      q.created_at
    FROM public.study_questions AS q
    JOIN allowed_resources AS allowed ON allowed.id = q.resource_id
  )
  SELECT
    l.id, l.resource_id, l.question, l.options, l.sort_order, l.created_at
  FROM legacy_valid AS l
  WHERE p_resource_id IS NULL OR l.resource_id = p_resource_id
  UNION ALL
  SELECT
    m.id, m.resource_id, m.question, m.options, m.sort_order, m.created_at
  FROM managed AS m
  WHERE p_resource_id IS NULL OR m.resource_id = p_resource_id
  ORDER BY resource_id, sort_order;
$function$;

-- 4) Prevent progress writes against lessons outside the student's own route.
CREATE OR REPLACE FUNCTION public.mark_lesson_reviewed(p_resource_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_user_id uuid := (SELECT auth.uid());
  v_role text;
  v_level text;
  v_stream text;
  v_resource public.study_resources%rowtype;
  v_progress public.lesson_progress;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Sign-in required';
  END IF;

  IF NOT (SELECT private.is_account_approved()) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Account awaits administrator approval';
  END IF;

  SELECT p.role, p.level, p.stream
  INTO v_role, v_level, v_stream
  FROM public.profiles AS p
  WHERE p.id = v_user_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Student profile not found';
  END IF;

  IF p_resource_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Resource is required';
  END IF;

  SELECT r.* INTO v_resource
  FROM public.study_resources AS r
  WHERE r.id = p_resource_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Resource not found';
  END IF;

  IF COALESCE(v_role, 'student') <> 'admin' THEN
    IF v_resource.kind = 'حولية'
       OR NULLIF(BTRIM(v_level), '') IS NULL
       OR NULLIF(BTRIM(v_stream), '') IS NULL
       OR v_resource.level IS DISTINCT FROM v_level
       OR (COALESCE(v_resource.stream, '') <> '' AND v_resource.stream <> v_stream) THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'This resource does not match your study path';
    END IF;
  END IF;

  INSERT INTO public.lesson_progress AS lp (
    user_id, resource_id, reviewed_at, attempt_count, last_score, best_score, updated_at
  )
  VALUES (v_user_id, p_resource_id, now(), 0, NULL, NULL, now())
  ON CONFLICT (user_id, resource_id) DO UPDATE
    SET reviewed_at = COALESCE(lp.reviewed_at, EXCLUDED.reviewed_at),
        updated_at = now()
  RETURNING * INTO v_progress;

  RETURN jsonb_build_object(
    'reviewed_at', v_progress.reviewed_at,
    'attempt_count', v_progress.attempt_count,
    'last_score', v_progress.last_score,
    'best_score', v_progress.best_score,
    'updated_at', v_progress.updated_at
  );
END;
$function$;

-- 5) Keep server-side quiz grading aligned with the same route checks.
-- This also rejects attempts on past-paper resources, which are not lesson quizzes.
CREATE OR REPLACE FUNCTION public.submit_quiz_attempt(p_resource_id uuid, p_answers jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_user uuid := (SELECT auth.uid());
  v_profile_level text;
  v_profile_stream text;
  v_profile_role text;
  v_resource_level text;
  v_resource_stream text;
  v_resource_kind text;
  v_total integer := 0;
  v_answers_count integer := 0;
  v_correct integer := 0;
  v_score integer := 0;
  v_invalid boolean := true;
  v_details jsonb := '[]'::jsonb;
  v_progress public.lesson_progress;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Sign-in required';
  END IF;
  IF NOT (SELECT private.is_account_approved()) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Account awaits administrator approval';
  END IF;
  IF p_resource_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Resource is required';
  END IF;
  IF p_answers IS NULL OR jsonb_typeof(p_answers) <> 'array' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Answers must be an array';
  END IF;

  v_answers_count := jsonb_array_length(p_answers);
  IF v_answers_count > 200 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Too many answers';
  END IF;

  SELECT p.level, p.stream, p.role
  INTO v_profile_level, v_profile_stream, v_profile_role
  FROM public.profiles AS p
  WHERE p.id = v_user;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Student profile not found';
  END IF;

  SELECT r.level, r.stream, r.kind
  INTO v_resource_level, v_resource_stream, v_resource_kind
  FROM public.study_resources AS r
  WHERE r.id = p_resource_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Resource not found';
  END IF;

  IF COALESCE(v_profile_role, 'student') <> 'admin' THEN
    IF v_resource_kind = 'حولية'
       OR NULLIF(BTRIM(v_profile_level), '') IS NULL
       OR NULLIF(BTRIM(v_profile_stream), '') IS NULL
       OR v_profile_level IS DISTINCT FROM v_resource_level
       OR (COALESCE(v_resource_stream, '') <> '' AND v_resource_stream <> v_profile_stream) THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'This quiz does not match your study path';
    END IF;
  END IF;

  WITH legacy_raw AS (
    SELECT
      r.id AS resource_id,
      item.value AS q,
      (item.ordinality - 1)::integer AS pos
    FROM public.study_resources AS r
    CROSS JOIN LATERAL jsonb_array_elements(
      CASE
        WHEN jsonb_typeof(r.questions) = 'array' THEN r.questions
        ELSE '[]'::jsonb
      END
    ) WITH ORDINALITY AS item(value, ordinality)
    WHERE r.id = p_resource_id
  ),
  legacy AS (
    SELECT
      'legacy-' || lr.resource_id::text || '-' || lr.pos::text AS id,
      lr.q -> 'options' AS options,
      CASE
        WHEN COALESCE(lr.q ->> 'correct_answer', '') ~ '^[0-9]+$'
          THEN (lr.q ->> 'correct_answer')::integer
        ELSE NULL
      END AS correct_answer,
      COALESCE(lr.q ->> 'explanation', '') AS explanation,
      lr.pos AS sort_order
    FROM legacy_raw AS lr
    WHERE jsonb_typeof(lr.q) = 'object'
      AND jsonb_typeof(lr.q -> 'options') = 'array'
      AND jsonb_array_length(
        CASE
          WHEN jsonb_typeof(lr.q -> 'options') = 'array' THEN lr.q -> 'options'
          ELSE '[]'::jsonb
        END
      ) BETWEEN 2 AND 10
      AND NULLIF(BTRIM(lr.q ->> 'question'), '') IS NOT NULL
  ),
  legacy_valid AS (
    SELECT l.*
    FROM legacy AS l
    WHERE l.correct_answer IS NOT NULL
      AND l.correct_answer >= 0
      AND l.correct_answer < jsonb_array_length(
        CASE
          WHEN jsonb_typeof(l.options) = 'array' THEN l.options
          ELSE '[]'::jsonb
        END
      )
  ),
  managed AS (
    SELECT
      q.id::text AS id,
      q.options,
      q.correct_answer,
      q.explanation,
      (100000 + ROW_NUMBER() OVER (ORDER BY q.sort_order, q.created_at, q.id))::integer AS sort_order
    FROM public.study_questions AS q
    WHERE q.resource_id = p_resource_id
  ),
  ordered AS (
    SELECT l.id, l.options, l.correct_answer, l.explanation, l.sort_order
    FROM legacy_valid AS l
    UNION ALL
    SELECT m.id, m.options, m.correct_answer, m.explanation, m.sort_order
    FROM managed AS m
  ),
  numbered AS (
    SELECT
      o.*,
      (ROW_NUMBER() OVER (ORDER BY o.sort_order) - 1)::integer AS idx
    FROM ordered AS o
  ),
  graded AS (
    SELECT
      n.*,
      CASE
        WHEN jsonb_typeof(p_answers -> n.idx) = 'number'
          AND (p_answers ->> n.idx) ~ '^[0-9]+$'
          THEN (p_answers ->> n.idx)::integer
        ELSE NULL
      END AS selected
    FROM numbered AS n
  )
  SELECT
    count(*)::integer,
    (count(*) FILTER (WHERE g.selected = g.correct_answer))::integer,
    COALESCE(
      jsonb_agg(
        jsonb_build_object(
          'question_id', g.id,
          'selected', g.selected,
          'correct_answer', g.correct_answer,
          'is_correct', g.selected = g.correct_answer,
          'explanation', g.explanation
        ) ORDER BY g.idx
      ),
      '[]'::jsonb
    ),
    COALESCE(
      bool_or(
        g.selected IS NULL
        OR g.selected < 0
        OR g.selected >= jsonb_array_length(g.options)
      ),
      true
    )
  INTO v_total, v_correct, v_details, v_invalid
  FROM graded AS g;

  IF v_total = 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'This lesson has no questions';
  END IF;
  IF v_answers_count <> v_total OR v_invalid THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Answers do not match the quiz questions';
  END IF;

  v_score := round((v_correct::numeric / v_total::numeric) * 100)::integer;

  INSERT INTO public.lesson_progress AS lp (
    user_id, resource_id, reviewed_at, attempt_count, last_score, best_score, updated_at
  )
  VALUES (v_user, p_resource_id, now(), 1, v_score, v_score, now())
  ON CONFLICT (user_id, resource_id) DO UPDATE
    SET reviewed_at = COALESCE(lp.reviewed_at, EXCLUDED.reviewed_at),
        attempt_count = lp.attempt_count + 1,
        last_score = EXCLUDED.last_score,
        best_score = GREATEST(COALESCE(lp.best_score, 0), EXCLUDED.best_score),
        updated_at = now()
  RETURNING * INTO v_progress;

  RETURN jsonb_build_object(
    'score', v_score,
    'correct', v_correct,
    'total', v_total,
    'details', v_details,
    'progress', jsonb_build_object(
      'reviewed_at', v_progress.reviewed_at,
      'attempt_count', v_progress.attempt_count,
      'last_score', v_progress.last_score,
      'best_score', v_progress.best_score,
      'updated_at', v_progress.updated_at
    )
  );
END;
$function$;
