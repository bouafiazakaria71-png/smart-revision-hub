-- Academic semester metadata, linked study summaries and lesson-specific exercises.
-- Apply once to the production project after backing up the database.
-- Safe to re-run: existing lesson rows and questions are preserved; one linked
-- summary and one linked exercise are created per lesson if they do not exist.

begin;

alter table public.study_resources
  add column if not exists term text,
  add column if not exists related_resource_id uuid;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid='public.study_resources'::regclass
      and conname='study_resources_related_resource_fk'
  ) then
    alter table public.study_resources
      add constraint study_resources_related_resource_fk
      foreign key (related_resource_id)
      references public.study_resources(id)
      on delete cascade;
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid='public.study_resources'::regclass
      and conname='study_resources_term_check'
  ) then
    alter table public.study_resources
      add constraint study_resources_term_check
      check (term in ('الفصل الأول','الفصل الثاني','الفصل الثالث'));
  end if;
end $$;

-- Recover semester from the existing lesson text, without changing its content.
update public.study_resources r
set term = coalesce(
  (regexp_match(r.description, 'الفصل\s*:\s*(الفصل (الأول|الثاني|الثالث))'))[1],
  case
    when r.title='مقاصد الشريعة الإسلامية' and r.level='الثالثة ثانوي' then 'الفصل الأول'
    when r.title like 'الربا وأحكامه%' and r.level='الثالثة ثانوي' then 'الفصل الثاني'
    else r.term
  end,
  'الفصل الأول'
)
where r.term is null;

-- The published Algerian semester lists consulted for this content place the
-- third-year lesson on riba in semester two. Keep its paired materials together.
update public.study_resources
set term='الفصل الثاني',
    description=regexp_replace(description,'الفصل\s*:\s*الفصل الثالث','الفصل: الفصل الثاني')
where title like 'الربا وأحكامه%'
  and level='الثالثة ثانوي'
  and kind='درس';

update public.study_resources child
set term='الفصل الثاني'
from public.study_resources parent
where child.related_resource_id=parent.id
  and parent.title like 'الربا وأحكامه%'
  and parent.level='الثالثة ثانوي'
  and child.kind in ('ملخص','تمرين');

do $$
begin
  if exists (select 1 from public.study_resources where term is null) then
    raise exception 'Some study resources still have no semester assignment';
  end if;
end $$;

alter table public.study_resources
  alter column term set default 'الفصل الأول',
  alter column term set not null;

create index if not exists study_resources_academic_term_idx
  on public.study_resources(level,stream,subject,term,kind);
create index if not exists study_resources_related_resource_idx
  on public.study_resources(related_resource_id);

-- Column access is granted only to authenticated accounts. Row access remains
-- subject to the existing resources RLS policies.
grant select (term,related_resource_id) on public.study_resources to authenticated;
grant insert (term,related_resource_id) on public.study_resources to authenticated;
grant update (term,related_resource_id) on public.study_resources to authenticated;

-- A matching administrator account is used as the content creator for these
-- generated public learning resources. If no admin is found, creator may be null.
with lesson_parts as (
  select
    r.*,
    case
      when r.title='مقاصد الشريعة الإسلامية' and r.level='الثالثة ثانوي'
      then 'مقاصد الشريعة هي الغايات والحكم التي قصدها الشارع من تشريع الأحكام لتحقيق مصالح الناس في الدنيا والآخرة.'
      else nullif(split_part(split_part(r.description,'المفهوم الأساسي: ',2),E'\n\nأهم العناصر:',1),'')
    end as core_concept,
    case
      when r.title='مقاصد الشريعة الإسلامية' and r.level='الثالثة ثانوي'
      then 'الضروريات الخمس: حفظ الدين والنفس والعقل والنسل والمال؛ ثم المقاصد الحاجية التي ترفع الحرج؛ ثم التحسينيات التي تكمل مكارم الأخلاق.'
      else nullif(split_part(split_part(r.description,'أهم العناصر: ',2),E'\n\nتحليل موجز:',1),'')
    end as key_elements,
    nullif(split_part(split_part(r.description,'الفكرة العامة: ',2),E'\n\nالمفهوم الأساسي:',1),'') as main_idea,
    nullif(split_part(split_part(r.description,'تحليل موجز: ',2),E'\n\nتطبيق عملي:',1),'') as analysis_note,
    case
      when r.title='مقاصد الشريعة الإسلامية' and r.level='الثالثة ثانوي'
      then 'تُقدَّم الضروريات على الحاجيات والتحسينيات عند التعارض وفق الضوابط الشرعية، وتظهر المقاصد في الرخص وحفظ الحقوق ومنع الضرر.'
      else nullif(split_part(split_part(r.description,'خلاصة للحفظ: ',2),E'\n\nملاحظة منهجية:',1),'')
    end as take_away
  from public.study_resources r
  where r.kind='درس'
),
insert_summaries as (
  insert into public.study_resources
    (title,subject,level,stream,kind,description,file_url,video_url,created_by,term,related_resource_id)
  select
    l.title || ' — ملخص مركز',
    l.subject,l.level,l.stream,'ملخص',
    concat_ws(E'\n\n',
      'ملخص مركز للمراجعة: ' || l.title,
      case when l.main_idea is not null then 'الفكرة المحورية:\n' || l.main_idea end,
      case when l.core_concept is not null then 'المفهوم الأساسي:\n' || l.core_concept end,
      case when l.key_elements is not null then 'العناصر الأساسية:\n' || l.key_elements end,
      case when l.analysis_note is not null then 'الفهم والتحليل:\n' || l.analysis_note end,
      case when l.take_away is not null then 'خلاصة للحفظ:\n' || l.take_away end,
      'طريقة المراجعة: احفظ التعريفات الدقيقة، واربط كل عنصر بدليله أو مثاله، ثم أعد صياغة الفكرة بأسلوبك. راجع الكتاب المدرسي وتوجيهات الأستاذ عند اختلاف الصياغة.'
    ),
    null,null,(select id from public.profiles where role='admin' order by created_at limit 1),l.term,l.id
  from lesson_parts l
  where not exists (
    select 1 from public.study_resources x
    where x.kind='ملخص' and x.related_resource_id=l.id
  )
  returning id
)
select count(*) as inserted_summaries from insert_summaries;

with lesson_parts as (
  select
    r.*,
    case
      when r.title='مقاصد الشريعة الإسلامية' and r.level='الثالثة ثانوي'
      then 'مقاصد الشريعة هي الغايات والحكم التي قصدها الشارع من تشريع الأحكام لتحقيق مصالح الناس في الدنيا والآخرة.'
      else nullif(split_part(split_part(r.description,'المفهوم الأساسي: ',2),E'\n\nأهم العناصر:',1),'')
    end as core_concept,
    case
      when r.title='مقاصد الشريعة الإسلامية' and r.level='الثالثة ثانوي'
      then 'الضروريات الخمس: حفظ الدين والنفس والعقل والنسل والمال؛ ثم المقاصد الحاجية التي ترفع الحرج؛ ثم التحسينيات التي تكمل مكارم الأخلاق.'
      else nullif(split_part(split_part(r.description,'أهم العناصر: ',2),E'\n\nتحليل موجز:',1),'')
    end as key_elements,
    nullif(split_part(split_part(r.description,'تحليل موجز: ',2),E'\n\nتطبيق عملي:',1),'') as analysis_note,
    nullif(split_part(split_part(r.description,'تطبيق عملي: ',2),E'\n\nخلاصة للحفظ:',1),'') as practical_application,
    nullif(split_part(split_part(r.description,'خلاصة للحفظ: ',2),E'\n\nملاحظة منهجية:',1),'') as take_away
  from public.study_resources r
  where r.kind='درس'
),
insert_exercises as (
  insert into public.study_resources
    (title,subject,level,stream,kind,description,file_url,video_url,created_by,term,related_resource_id)
  select
    l.title || ' — تمارين تطبيقية',
    l.subject,l.level,l.stream,'تمرين',
    case
      when l.title='مقاصد الشريعة الإسلامية' and l.level='الثالثة ثانوي' then
        concat_ws(E'\n\n',
          'ورقة تمارين تطبيقية: ' || l.title,
          'السؤال الأول: عرّف مقاصد الشريعة الإسلامية اصطلاحاً، وبيّن الغاية العامة للتشريع.',
          'عناصر التصحيح: هي الغايات والحكم التي قصدها الشارع من تشريع الأحكام لتحقيق مصالح العباد. والغاية العامة جلب المصالح ودرء المفاسد.',
          'السؤال الثاني: اذكر الكليات الخمس، ثم اربط كل واحدة بمثال من الدرس.',
          'عناصر التصحيح: حفظ الدين، والنفس، والعقل، والنسل والعرض، والمال. تقبل الأمثلة الصحيحة مثل الصلاة، وتحريم الاعتداء، وطلب العلم، والزواج، وتحريم السرقة.',
          'السؤال الثالث: ميّز بين المقاصد الضرورية والحاجية والتحسينية، واذكر مثالاً لكل قسم.',
          'عناصر التصحيح: الضروريات تتوقف عليها استقامة الحياة؛ الحاجيات ترفع المشقة؛ التحسينيات تكمل مكارم العادات. من أمثلتها حفظ النفس، وقصر الصلاة للمسافر، وآداب الطعام.',
          'السؤال الرابع: وضعية إدماجية: بيّن كيف تحقق رخصة الإفطار للمريض أو التيمم مقصد رفع الحرج مع المحافظة على العبادة.',
          'عناصر الإجابة: مراعاة حال المكلف، ورفع المشقة، وعدم إسقاط أصل العبادة بلا سبب، مع الالتزام بضوابط الرخصة.',
          'سلم التصحيح المقترح: سلامة التعريفات (4 نقاط)، صحة التصنيف والأمثلة (6 نقاط)، التحليل والربط (6 نقاط)، تنظيم الإجابة واستعمال المصطلحات (4 نقاط).'
        )
      else
        concat_ws(E'\n\n',
          'ورقة تمارين تطبيقية مرتبطة حصراً بدرس: ' || l.title,
          'السؤال الأول — ضبط المفاهيم: عرّف المفهوم الأساسي الوارد في الدرس، واذكر فكرته المحورية.',
          case when l.core_concept is not null then 'عناصر الإجابة: ' || l.core_concept end,
          'السؤال الثاني — استخراج وتنظيم: استخرج أهم العناصر التي يقوم عليها الدرس، ثم اشرح دور كل عنصر في بناء الفكرة.',
          case when l.key_elements is not null then 'عناصر التصحيح: ' || l.key_elements end,
          'السؤال الثالث — التحليل والتعليل: حلّل القضية الأساسية في الدرس، وبيّن أثرها أو حكمتها، مع الاستدلال بما ورد في الدرس.',
          case when l.analysis_note is not null then 'عناصر التصحيح: ' || l.analysis_note end,
          'السؤال الرابع — وضعية تطبيقية: اقترح معالجة مناسبة لموقف من الحياة اليومية مرتبط بموضوع الدرس، مع تبرير اختيارك.',
          case when l.practical_application is not null then 'نموذج توجيه للإجابة: ' || l.practical_application end,
          case when l.take_away is not null then 'ما ينبغي تثبيته في نهاية المراجعة: ' || l.take_away end,
          'سلم تصحيح مقترح: دقة المفهوم والمصطلحات (4 نقاط)، استخراج العناصر وشرحها (6 نقاط)، التحليل والتعليل (6 نقاط)، التطبيق وسلامة التعبير (4 نقاط). الإجابات النموذجية توجيهية، ويُقبل كل جواب صحيح يلتزم بمضمون الدرس.'
        )
    end,
    null,null,(select id from public.profiles where role='admin' order by created_at limit 1),l.term,l.id
  from lesson_parts l
  where not exists (
    select 1 from public.study_resources x
    where x.kind='تمرين' and x.related_resource_id=l.id
  )
  returning id
)
select count(*) as inserted_exercises from insert_exercises;

notify pgrst, 'reload schema';
commit;
