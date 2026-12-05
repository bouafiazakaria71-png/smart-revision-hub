-- Per-question interactive feedback for the student lesson quiz.
-- Keeps answer keys on the server and reveals feedback only after an answer is submitted.

begin;

create or replace function public.check_quiz_question_answer(
  p_resource_id uuid,
  p_question_id text,
  p_selected integer
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_user_id uuid := (select auth.uid());
  v_profile_role text;
  v_profile_level text;
  v_profile_stream text;
  v_resource public.study_resources%rowtype;
  v_question text;
  v_options jsonb;
  v_correct_answer integer;
  v_explanation text;
  v_legacy_question jsonb;
  v_prefix text;
  v_legacy_index_text text;
  v_legacy_index integer;
  v_option_count integer;
begin
  if v_user_id is null then
    raise exception using errcode = '42501', message = 'Sign-in required';
  end if;

  if p_resource_id is null or nullif(btrim(p_question_id), '') is null or p_selected is null then
    raise exception using errcode = '22023', message = 'Resource, question and selected answer are required';
  end if;

  select p.role, p.level, p.stream
    into v_profile_role, v_profile_level, v_profile_stream
    from public.profiles as p
   where p.id = v_user_id;

  if not found then
    raise exception using errcode = '42501', message = 'Student profile not found';
  end if;

  select r.*
    into v_resource
    from public.study_resources as r
   where r.id = p_resource_id;

  if not found then
    raise exception using errcode = '22023', message = 'Resource not found';
  end if;

  if coalesce(v_profile_role, 'student') <> 'admin' then
    if v_resource.kind = 'حولية'
       or coalesce(v_profile_level, '') = ''
       or coalesce(v_profile_stream, '') = ''
       or v_resource.level is distinct from v_profile_level
       or (coalesce(v_resource.stream, '') <> '' and v_resource.stream <> v_profile_stream) then
      raise exception using errcode = '42501', message = 'This quiz does not match your study path';
    end if;
  end if;

  -- Managed questions use their UUID as the question id.
  select q.question, q.options, q.correct_answer, q.explanation
    into v_question, v_options, v_correct_answer, v_explanation
    from public.study_questions as q
   where q.resource_id = p_resource_id
     and q.id::text = p_question_id;

  -- Older lesson-embedded questions use legacy-<resource UUID>-<zero-based index>.
  if not found then
    v_prefix := 'legacy-' || p_resource_id::text || '-';
    if left(p_question_id, char_length(v_prefix)) <> v_prefix then
      raise exception using errcode = '22023', message = 'Question does not belong to this resource';
    end if;

    v_legacy_index_text := substring(p_question_id from char_length(v_prefix) + 1);
    if v_legacy_index_text !~ '^[0-9]{1,6}$' then
      raise exception using errcode = '22023', message = 'Invalid legacy question id';
    end if;

    v_legacy_index := v_legacy_index_text::integer;
    v_legacy_question := v_resource.questions -> v_legacy_index;

    if jsonb_typeof(v_legacy_question) <> 'object' then
      raise exception using errcode = '22023', message = 'Question not found';
    end if;

    v_question := nullif(btrim(v_legacy_question ->> 'question'), '');
    v_options := v_legacy_question -> 'options';
    v_explanation := coalesce(v_legacy_question ->> 'explanation', '');
    if coalesce(v_legacy_question ->> 'correct_answer', '') ~ '^[0-9]+$' then
      v_correct_answer := (v_legacy_question ->> 'correct_answer')::integer;
    else
      v_correct_answer := null;
    end if;
  end if;

  if v_question is null or jsonb_typeof(v_options) <> 'array' then
    raise exception using errcode = '22023', message = 'Question content is invalid';
  end if;

  v_option_count := jsonb_array_length(v_options);
  if v_option_count < 2 or v_option_count > 10
     or v_correct_answer is null
     or v_correct_answer < 0
     or v_correct_answer >= v_option_count
     or p_selected < 0
     or p_selected >= v_option_count then
    raise exception using errcode = '22023', message = 'Question answer is invalid';
  end if;

  return jsonb_build_object(
    'question_id', p_question_id,
    'selected', p_selected,
    'selected_option', v_options ->> p_selected,
    'correct_answer', v_correct_answer,
    'correct_option', v_options ->> v_correct_answer,
    'is_correct', p_selected = v_correct_answer,
    'feedback', case
      when p_selected = v_correct_answer then 'اختيارك يطابق المطلوب في السؤال.'
      else 'الاختيار الذي حددته لا يطابق المطلوب في السؤال.'
    end,
    'explanation', coalesce(nullif(btrim(v_explanation), ''), 'راجع تعريف المفهوم والأمثلة الواردة في الدرس.')
  );
end;
$function$;

alter function public.check_quiz_question_answer(uuid, text, integer) owner to postgres;
revoke all on function public.check_quiz_question_answer(uuid, text, integer) from public, anon;
grant execute on function public.check_quiz_question_answer(uuid, text, integer) to authenticated;

comment on function public.check_quiz_question_answer(uuid, text, integer) is
  'Grades one selected lesson-quiz answer on the server and returns feedback only after the learner submits a choice.';

commit;
