-- حماية بنك الأسئلة وتصحيح الاختبارات على الخادم.
-- نفّذ هذا الملف بعد supabase-security-hardening.sql.
-- لا ينفّذ أي أمر على قاعدة الإنتاج من داخل المشروع؛ هذا ملف ترحيل فقط.

begin;

-- يجب أن تكون دالة الصلاحية الخاصة موجودة قبل تطبيق هذا الترحيل.
do $$
begin
  if to_regprocedure('private.is_admin()') is null then
    raise exception 'Run supabase-security-hardening.sql before supabase-quiz-security-upgrade.sql';
  end if;
end $$;

-- 1) منع القراءة العامة لجدول الأسئلة، وإبقاء القراءة للمسؤول فقط.
drop policy if exists "study questions public read" on public.study_questions;
drop policy if exists "study questions admin read" on public.study_questions;
create policy "study questions admin read"
  on public.study_questions for select to authenticated
  using ((select private.is_admin()));

revoke select on table public.study_questions from anon, authenticated;

-- 2) إخفاء عمود الأسئلة القديم عن واجهة API، مع إبقاء بقية أعمدة المورد متاحة.
-- الأسئلة القديمة تُقرأ الآن عبر دالة آمنة لا تعيد الإجابة الصحيحة.
revoke select on table public.study_resources from anon, authenticated;
grant select (id, title, subject, level, stream, kind, description, file_url, video_url, created_by, created_at)
  on public.study_resources to anon, authenticated;

-- 3) واجهة قراءة آمنة للطلاب: تعيد الأسئلة والخيارات دون الإجابة الصحيحة.
create or replace function public.get_quiz_questions(p_resource_id uuid default null)
returns table (
  id text,
  resource_id uuid,
  question text,
  options jsonb,
  explanation text,
  sort_order integer,
  created_at timestamptz
)
language sql
stable
security definer
set search_path = ''
as $$
  with legacy_raw as (
    select
      r.id as resource_id,
      r.created_at,
      item.value as q,
      (item.ordinality - 1)::integer as pos
    from public.study_resources as r
    cross join lateral jsonb_array_elements(
      case
        when jsonb_typeof(r.questions) = 'array' then r.questions
        else '[]'::jsonb
      end
    ) with ordinality as item(value, ordinality)
  ),
  legacy as (
    select
      'legacy-' || lr.resource_id::text || '-' || lr.pos::text as id,
      lr.resource_id,
      btrim(lr.q ->> 'question') as question,
      lr.q -> 'options' as options,
      coalesce(lr.q ->> 'explanation', '') as explanation,
      lr.pos as sort_order,
      lr.created_at,
      case
        when coalesce(lr.q ->> 'correct_answer', '') ~ '^[0-9]+$'
          then (lr.q ->> 'correct_answer')::integer
        else null
      end as correct_answer
    from legacy_raw as lr
    where jsonb_typeof(lr.q) = 'object'
      and jsonb_typeof(lr.q -> 'options') = 'array'
      and jsonb_array_length(
        case
          when jsonb_typeof(lr.q -> 'options') = 'array' then lr.q -> 'options'
          else '[]'::jsonb
        end
      ) between 2 and 10
      and nullif(btrim(lr.q ->> 'question'), '') is not null
  ),
  legacy_valid as (
    select l.*
    from legacy as l
    where l.correct_answer is not null
      and l.correct_answer >= 0
      and l.correct_answer < jsonb_array_length(
        case
          when jsonb_typeof(l.options) = 'array' then l.options
          else '[]'::jsonb
        end
      )
  ),
  managed as (
    select
      q.id::text as id,
      q.resource_id,
      q.question,
      q.options,
      q.explanation,
      (100000 + row_number() over (
        partition by q.resource_id
        order by q.sort_order, q.created_at, q.id
      ))::integer as sort_order,
      q.created_at
    from public.study_questions as q
  )
  select
    l.id, l.resource_id, l.question, l.options, l.explanation, l.sort_order, l.created_at
  from legacy_valid as l
  where p_resource_id is null or l.resource_id = p_resource_id
  union all
  select
    m.id, m.resource_id, m.question, m.options, m.explanation, m.sort_order, m.created_at
  from managed as m
  where p_resource_id is null or m.resource_id = p_resource_id
  order by resource_id, sort_order;
$$;

alter function public.get_quiz_questions(uuid) owner to postgres;
revoke all on function public.get_quiz_questions(uuid) from public, anon;
grant execute on function public.get_quiz_questions(uuid) to anon, authenticated;

-- 4) نسخة كاملة للمسؤول فقط، تُستخدم في بنك الأسئلة وتشمل الإجابات الصحيحة.
create or replace function public.admin_get_quiz_questions()
returns table (
  id text,
  resource_id uuid,
  question text,
  options jsonb,
  correct_answer integer,
  explanation text,
  sort_order integer,
  created_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not (select private.is_admin()) then
    raise exception using errcode = '42501', message = 'Admin access required';
  end if;

  return query
  with legacy_raw as (
    select
      r.id as resource_id,
      r.created_at,
      item.value as q,
      (item.ordinality - 1)::integer as pos
    from public.study_resources as r
    cross join lateral jsonb_array_elements(
      case
        when jsonb_typeof(r.questions) = 'array' then r.questions
        else '[]'::jsonb
      end
    ) with ordinality as item(value, ordinality)
  ),
  legacy as (
    select
      'legacy-' || lr.resource_id::text || '-' || lr.pos::text as id,
      lr.resource_id,
      btrim(lr.q ->> 'question') as question,
      lr.q -> 'options' as options,
      case
        when coalesce(lr.q ->> 'correct_answer', '') ~ '^[0-9]+$'
          then (lr.q ->> 'correct_answer')::integer
        else null
      end as correct_answer,
      coalesce(lr.q ->> 'explanation', '') as explanation,
      lr.pos as sort_order,
      lr.created_at
    from legacy_raw as lr
    where jsonb_typeof(lr.q) = 'object'
      and jsonb_typeof(lr.q -> 'options') = 'array'
      and jsonb_array_length(
        case
          when jsonb_typeof(lr.q -> 'options') = 'array' then lr.q -> 'options'
          else '[]'::jsonb
        end
      ) between 2 and 10
      and nullif(btrim(lr.q ->> 'question'), '') is not null
  ),
  legacy_valid as (
    select l.*
    from legacy as l
    where l.correct_answer is not null
      and l.correct_answer >= 0
      and l.correct_answer < jsonb_array_length(
        case
          when jsonb_typeof(l.options) = 'array' then l.options
          else '[]'::jsonb
        end
      )
  ),
  managed as (
    select
      q.id::text as id,
      q.resource_id,
      q.question,
      q.options,
      q.correct_answer,
      q.explanation,
      (100000 + row_number() over (
        partition by q.resource_id
        order by q.sort_order, q.created_at, q.id
      ))::integer as sort_order,
      q.created_at
    from public.study_questions as q
  )
  select
    l.id, l.resource_id, l.question, l.options, l.correct_answer,
    l.explanation, l.sort_order, l.created_at
  from legacy_valid as l
  union all
  select
    m.id, m.resource_id, m.question, m.options, m.correct_answer,
    m.explanation, m.sort_order, m.created_at
  from managed as m
  order by resource_id, sort_order;
end;
$$;

alter function public.admin_get_quiz_questions() owner to postgres;
revoke all on function public.admin_get_quiz_questions() from public, anon;
grant execute on function public.admin_get_quiz_questions() to authenticated;

-- 5) تسجيل إتمام المراجعة دون السماح بكتابة الدرجات من المتصفح.
create or replace function public.mark_lesson_reviewed(p_resource_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := (select auth.uid());
  v_progress public.lesson_progress;
begin
  if v_user is null then
    raise exception using errcode = '42501', message = 'Sign-in required';
  end if;
  if p_resource_id is null or not exists (
    select 1 from public.study_resources as r where r.id = p_resource_id
  ) then
    raise exception using errcode = '22023', message = 'Resource not found';
  end if;

  insert into public.lesson_progress as lp (
    user_id, resource_id, reviewed_at, attempt_count, last_score, best_score, updated_at
  )
  values (v_user, p_resource_id, now(), 0, null, null, now())
  on conflict (user_id, resource_id) do update
    set reviewed_at = coalesce(lp.reviewed_at, excluded.reviewed_at),
        updated_at = now()
  returning * into v_progress;

  return jsonb_build_object(
    'reviewed_at', v_progress.reviewed_at,
    'attempt_count', v_progress.attempt_count,
    'last_score', v_progress.last_score,
    'best_score', v_progress.best_score,
    'updated_at', v_progress.updated_at
  );
end;
$$;

alter function public.mark_lesson_reviewed(uuid) owner to postgres;
revoke all on function public.mark_lesson_reviewed(uuid) from public, anon;
grant execute on function public.mark_lesson_reviewed(uuid) to authenticated;

-- 6) تصحيح الاختبار وحساب النتيجة على الخادم.
create or replace function public.submit_quiz_attempt(p_resource_id uuid, p_answers jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := (select auth.uid());
  v_profile_level text;
  v_profile_stream text;
  v_profile_role text;
  v_resource_level text;
  v_resource_stream text;
  v_total integer := 0;
  v_correct integer := 0;
  v_score integer := 0;
  v_invalid boolean := true;
  v_details jsonb := '[]'::jsonb;
  v_progress public.lesson_progress;
begin
  if v_user is null then
    raise exception using errcode = '42501', message = 'Sign-in required';
  end if;
  if p_resource_id is null then
    raise exception using errcode = '22023', message = 'Resource is required';
  end if;
  if p_answers is null or jsonb_typeof(p_answers) <> 'array' then
    raise exception using errcode = '22023', message = 'Answers must be an array';
  end if;

  v_answers_count := jsonb_array_length(p_answers);
  if v_answers_count > 200 then
    raise exception using errcode = '22023', message = 'Too many answers';
  end if;
  if not exists (select 1 from public.study_resources as r where r.id = p_resource_id) then
    raise exception using errcode = '22023', message = 'Resource not found';
  end if;

  select p.level, p.stream, p.role
    into v_profile_level, v_profile_stream, v_profile_role
  from public.profiles as p
  where p.id = v_user;

  select r.level, r.stream
    into v_resource_level, v_resource_stream
  from public.study_resources as r
  where r.id = p_resource_id;

  if coalesce(v_profile_role, 'student') <> 'admin' then
    if v_profile_level is null or v_profile_level <> v_resource_level
       or (v_resource_stream is not null and v_resource_stream <> v_profile_stream) then
      raise exception using errcode = '42501', message = 'This quiz does not match your study path';
    end if;
  end if;

  with legacy_raw as (
    select
      r.id as resource_id,
      item.value as q,
      (item.ordinality - 1)::integer as pos
    from public.study_resources as r
    cross join lateral jsonb_array_elements(
      case
        when jsonb_typeof(r.questions) = 'array' then r.questions
        else '[]'::jsonb
      end
    ) with ordinality as item(value, ordinality)
    where r.id = p_resource_id
  ),
  legacy as (
    select
      'legacy-' || lr.resource_id::text || '-' || lr.pos::text as id,
      lr.q -> 'options' as options,
      case
        when coalesce(lr.q ->> 'correct_answer', '') ~ '^[0-9]+$'
          then (lr.q ->> 'correct_answer')::integer
        else null
      end as correct_answer,
      coalesce(lr.q ->> 'explanation', '') as explanation,
      lr.pos as sort_order
    from legacy_raw as lr
    where jsonb_typeof(lr.q) = 'object'
      and jsonb_typeof(lr.q -> 'options') = 'array'
      and jsonb_array_length(
        case
          when jsonb_typeof(lr.q -> 'options') = 'array' then lr.q -> 'options'
          else '[]'::jsonb
        end
      ) between 2 and 10
      and nullif(btrim(lr.q ->> 'question'), '') is not null
  ),
  legacy_valid as (
    select l.*
    from legacy as l
    where l.correct_answer is not null
      and l.correct_answer >= 0
      and l.correct_answer < jsonb_array_length(
        case
          when jsonb_typeof(l.options) = 'array' then l.options
          else '[]'::jsonb
        end
      )
  ),
  managed as (
    select
      q.id::text as id,
      q.options,
      q.correct_answer,
      q.explanation,
      (100000 + row_number() over (order by q.sort_order, q.created_at, q.id))::integer as sort_order
    from public.study_questions as q
    where q.resource_id = p_resource_id
  ),
  ordered as (
    select l.id, l.options, l.correct_answer, l.explanation, l.sort_order
    from legacy_valid as l
    union all
    select m.id, m.options, m.correct_answer, m.explanation, m.sort_order
    from managed as m
  ),
  numbered as (
    select
      o.*,
      (row_number() over (order by o.sort_order) - 1)::integer as idx
    from ordered as o
  ),
  graded as (
    select
      n.*,
      case
        when jsonb_typeof(p_answers -> n.idx) = 'number'
          and (p_answers ->> n.idx) ~ '^[0-9]+$'
          then (p_answers ->> n.idx)::integer
        else null
      end as selected
    from numbered as n
  )
  select
    count(*)::integer,
    (count(*) filter (where g.selected = g.correct_answer))::integer,
    coalesce(
      jsonb_agg(
        jsonb_build_object(
          'question_id', g.id,
          'selected', g.selected,
          'correct_answer', g.correct_answer,
          'is_correct', g.selected = g.correct_answer,
          'explanation', g.explanation
        ) order by g.idx
      ),
      '[]'::jsonb
    ),
    coalesce(
      bool_or(
        g.selected is null
        or g.selected < 0
        or g.selected >= jsonb_array_length(g.options)
      ),
      true
    )
  into v_total, v_correct, v_details, v_invalid
  from graded as g;

  if v_total = 0 then
    raise exception using errcode = '22023', message = 'This lesson has no questions';
  end if;
  if v_answers_count <> v_total or v_invalid then
    raise exception using errcode = '22023', message = 'Answers do not match the quiz questions';
  end if;

  v_score := round((v_correct::numeric / v_total::numeric) * 100)::integer;

  insert into public.lesson_progress as lp (
    user_id, resource_id, reviewed_at, attempt_count, last_score, best_score, updated_at
  )
  values (v_user, p_resource_id, now(), 1, v_score, v_score, now())
  on conflict (user_id, resource_id) do update
    set reviewed_at = coalesce(lp.reviewed_at, excluded.reviewed_at),
        attempt_count = lp.attempt_count + 1,
        last_score = excluded.last_score,
        best_score = greatest(coalesce(lp.best_score, 0), excluded.best_score),
        updated_at = now()
  returning * into v_progress;

  return jsonb_build_object(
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
end;
$$;

alter function public.submit_quiz_attempt(uuid, jsonb) owner to postgres;
revoke all on function public.submit_quiz_attempt(uuid, jsonb) from public, anon;
grant execute on function public.submit_quiz_attempt(uuid, jsonb) to authenticated;

-- 7) منع الكتابة المباشرة على سجل التقدم من المتصفح.
-- تُكتب الصفوف الآن عبر الدالتين الآمنتين أعلاه فقط.
drop policy if exists "lesson progress insert own" on public.lesson_progress;
drop policy if exists "lesson progress update own" on public.lesson_progress;
revoke insert, update, delete on table public.lesson_progress from anon, authenticated;
grant select on table public.lesson_progress to authenticated;

-- 8) توحيد قيم شعبة السنة الأولى مع أزرار اختيار المسار.
update public.profiles
set stream = 'جذع مشترك علوم وتكنولوجيا'
where level = 'الأولى ثانوي' and stream = 'علوم وتكنولوجيا';

update public.profiles
set stream = 'جذع مشترك آداب'
where level = 'الأولى ثانوي' and stream = 'آداب';

update public.study_resources
set stream = 'جذع مشترك علوم وتكنولوجيا'
where level = 'الأولى ثانوي' and stream = 'علوم وتكنولوجيا';

update public.study_resources
set stream = 'جذع مشترك آداب'
where level = 'الأولى ثانوي' and stream = 'آداب';

comment on column public.study_resources.questions is
  'Legacy questions kept for admin editing. Students must read quiz data through get_quiz_questions(); never expose correct answers in this JSON column.';

notify pgrst, 'reload schema';

commit;
