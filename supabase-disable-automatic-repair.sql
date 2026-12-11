-- Permanently disable automatic repairs while preserving manual and nightly diagnostics.
-- The scans are read-only with respect to application data, table privileges, RLS,
-- storage settings, and published content. Reports are still recorded in history.

CREATE OR REPLACE FUNCTION private.collect_security_scan(p_source text, p_apply_safe_repairs boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_metrics jsonb;
  v_findings jsonb;
  v_repairs jsonb := '[]'::jsonb;
  v_overall text := 'healthy';
  v_report jsonb;
  v_count integer;
BEGIN
  IF p_source NOT IN ('manual','nightly') THEN
    RAISE EXCEPTION 'Invalid scan source' USING ERRCODE = '22023';
  END IF;

  -- Automatic database repairs are permanently disabled. This scan is read-only.
  SELECT jsonb_build_object(
    'profile_count', (SELECT count(*) FROM public.profiles),
    'admin_count', (SELECT count(*) FROM public.profiles WHERE role='admin'),
    'student_count', (SELECT count(*) FROM public.profiles WHERE role='student'),
    'unexpected_role_count', (SELECT count(*) FROM public.profiles WHERE role IS NULL OR role NOT IN ('admin','student')),
    'orphan_profile_count', (
      SELECT count(*) FROM public.profiles p
      LEFT JOIN auth.users u ON u.id=p.id
      WHERE u.id IS NULL
    ),
    'auth_user_missing_profile_count', (
      SELECT count(*) FROM auth.users u
      LEFT JOIN public.profiles p ON p.id=u.id
      WHERE p.id IS NULL AND u.deleted_at IS NULL
    ),
    'duplicate_profile_email_groups', (
      SELECT count(*) FROM (
        SELECT lower(trim(email)) FROM public.profiles
        WHERE nullif(trim(email),'') IS NOT NULL
        GROUP BY lower(trim(email)) HAVING count(*) > 1
      ) d
    ),
    'profile_auth_email_mismatch_count', (
      SELECT count(*) FROM public.profiles p
      JOIN auth.users u ON u.id=p.id
      WHERE lower(trim(coalesce(p.email,''))) <> lower(trim(coalesce(u.email,'')))
    ),
    'unconfirmed_admin_count', (
      SELECT count(*) FROM public.profiles p
      JOIN auth.users u ON u.id=p.id
      WHERE p.role='admin' AND u.email_confirmed_at IS NULL
    ),
    'currently_banned_count', (
      SELECT count(*) FROM auth.users
      WHERE deleted_at IS NULL AND banned_until IS NOT NULL AND banned_until > now()
    ),
    'anonymous_auth_user_count', (
      SELECT count(*) FROM auth.users
      WHERE deleted_at IS NULL AND is_anonymous = true
    ),
    'active_admin_sessions_24h', (
      SELECT count(*) FROM auth.sessions s
      JOIN public.profiles p ON p.id=s.user_id
      WHERE p.role='admin'
        AND (s.not_after IS NULL OR s.not_after > now())
        AND (s.created_at >= now()-interval '24 hours' OR s.updated_at >= now()-interval '24 hours')
    ),
    'admin_distinct_ip_count_24h', (
      SELECT count(DISTINCT s.ip) FROM auth.sessions s
      JOIN public.profiles p ON p.id=s.user_id
      WHERE p.role='admin' AND s.ip IS NOT NULL
        AND (s.not_after IS NULL OR s.not_after > now())
        AND (s.created_at >= now()-interval '24 hours' OR s.updated_at >= now()-interval '24 hours')
    ),
    'admin_distinct_user_agent_count_24h', (
      SELECT count(DISTINCT s.user_agent) FROM auth.sessions s
      JOIN public.profiles p ON p.id=s.user_id
      WHERE p.role='admin' AND nullif(s.user_agent,'') IS NOT NULL
        AND (s.not_after IS NULL OR s.not_after > now())
        AND (s.created_at >= now()-interval '24 hours' OR s.updated_at >= now()-interval '24 hours')
    ),
    'invalid_student_study_path_count', (
      SELECT count(*) FROM public.profiles p
      WHERE p.role='student' AND p.level IS NOT NULL AND p.stream IS NOT NULL
        AND NOT (
          (p.level='الأولى ثانوي' AND p.stream IN ('جذع مشترك علوم وتكنولوجيا','جذع مشترك آداب'))
          OR
          (p.level IN ('الثانية ثانوي','الثالثة ثانوي') AND p.stream IN ('علوم تجريبية','رياضيات','تقني رياضي','تسيير واقتصاد','آداب وفلسفة','لغات أجنبية'))
        )
    ),
    'rls_disabled_table_count', (
      SELECT count(*) FROM pg_class c
      JOIN pg_namespace n ON n.oid=c.relnamespace
      WHERE n.nspname='public' AND c.relkind='r'
        AND c.relname IN ('profiles','study_resources','study_questions','lesson_progress')
        AND NOT c.relrowsecurity
    ),
    'anon_select_privilege_count', (
      SELECT count(*) FROM pg_class c
      JOIN pg_namespace n ON n.oid=c.relnamespace
      WHERE n.nspname='public' AND c.relkind='r'
        AND c.relname IN ('profiles','study_resources','study_questions','lesson_progress')
        AND has_table_privilege('anon',c.oid,'SELECT')
    ),
    'public_pdf_bucket', COALESCE((
      SELECT public FROM storage.buckets WHERE id='study-pdfs'
    ), false),
    'db_timezone', current_setting('TimeZone')
  ) INTO v_metrics;

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object('severity', severity, 'code', code, 'title', title, 'details', details, 'count', amount)
      ORDER BY CASE severity WHEN 'critical' THEN 1 WHEN 'warning' THEN 2 ELSE 3 END, code
    ),
    '[]'::jsonb
  )
  INTO v_findings
  FROM (
    SELECT 'critical'::text AS severity, 'unexpected_roles'::text AS code,
      'أدوار حسابات غير معتمدة'::text AS title,
      'توجد حسابات بدور غير student أو admin أو بدور فارغ.'::text AS details,
      (v_metrics->>'unexpected_role_count')::integer AS amount
    WHERE (v_metrics->>'unexpected_role_count')::integer > 0
    UNION ALL
    SELECT 'critical','orphan_profiles','ملفات حسابات يتيمة',
      'يوجد ملف دراسي لا يرتبط بحساب Auth صالح.',
      (v_metrics->>'orphan_profile_count')::integer
    WHERE (v_metrics->>'orphan_profile_count')::integer > 0
    UNION ALL
    SELECT 'warning','missing_profiles','حسابات دون ملف دراسي',
      'يوجد حساب Auth نشط لا يملك صفًا في profiles؛ قد يكون تسجيلًا غير مكتمل.',
      (v_metrics->>'auth_user_missing_profile_count')::integer
    WHERE (v_metrics->>'auth_user_missing_profile_count')::integer > 0
    UNION ALL
    SELECT 'warning','duplicate_emails','بريد إلكتروني مكرر',
      'هناك مجموعات بريد مكرر في ملفات الحسابات.',
      (v_metrics->>'duplicate_profile_email_groups')::integer
    WHERE (v_metrics->>'duplicate_profile_email_groups')::integer > 0
    UNION ALL
    SELECT 'warning','email_mismatch','اختلاف بيانات البريد',
      'البريد في ملف المنصة لا يطابق بريد Auth.',
      (v_metrics->>'profile_auth_email_mismatch_count')::integer
    WHERE (v_metrics->>'profile_auth_email_mismatch_count')::integer > 0
    UNION ALL
    SELECT 'warning','unconfirmed_admin','مسؤول غير مؤكد البريد',
      'يوجد حساب مسؤول لم يؤكد بريده الإلكتروني.',
      (v_metrics->>'unconfirmed_admin_count')::integer
    WHERE (v_metrics->>'unconfirmed_admin_count')::integer > 0
    UNION ALL
    SELECT 'warning','admin_ip_variance','تنوع غير معتاد في جلسات المسؤول',
      'ظهرت جلسات مسؤول نشطة من أكثر من 3 عناوين IP خلال 24 ساعة. هذا مؤشر للمراجعة وليس إثبات اختراق.',
      (v_metrics->>'admin_distinct_ip_count_24h')::integer
    WHERE (v_metrics->>'admin_distinct_ip_count_24h')::integer > 3
    UNION ALL
    SELECT 'warning','invalid_study_path','مسار دراسي غير معروف',
      'يوجد طالب بمستوى وشعبة لا يتطابقان مع المسارات المعتمدة في الواجهة.',
      (v_metrics->>'invalid_student_study_path_count')::integer
    WHERE (v_metrics->>'invalid_student_study_path_count')::integer > 0
    UNION ALL
    SELECT 'critical','rls_disabled','تعطيل حماية RLS',
      'أحد جداول الحسابات أو الدروس أو الأسئلة أو التقدم لا يفرض RLS.',
      (v_metrics->>'rls_disabled_table_count')::integer
    WHERE (v_metrics->>'rls_disabled_table_count')::integer > 0
    UNION ALL
    SELECT 'critical','anonymous_select','صلاحية قراءة عامة',
      'دور anon يملك صلاحية SELECT على جدول خاص بالطلاب أو المحتوى.',
      (v_metrics->>'anon_select_privilege_count')::integer
    WHERE (v_metrics->>'anon_select_privilege_count')::integer > 0
    UNION ALL
    SELECT 'critical','public_pdf_bucket','مخزن PDF عام',
      'مخزن ملفات الدراسة يجب أن يكون خاصًا وتُمنح الملفات بروابط موقعة.',
      1
    WHERE (v_metrics->>'public_pdf_bucket')::boolean = true
  ) f;

  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_findings) e WHERE e->>'severity'='critical') THEN
    v_overall := 'critical';
  ELSIF jsonb_array_length(v_findings) > 0 THEN
    v_overall := 'review';
  END IF;

  v_report := jsonb_build_object(
    'generated_at', now(),
    'timezone', 'Africa/Algiers',
    'trigger', p_source,
    'overall', v_overall,
    'metrics', v_metrics,
    'findings', v_findings,
    'repairs', v_repairs,
    'scope_note', 'فحص قواعد البيانات والصلاحيات والجلسات والمؤشرات الحسابية فقط؛ لا يفحص أجهزة المستخدمين أو برمجياتها الخبيثة.'
  );

  INSERT INTO private.maintenance_reports(trigger_source,overall_status,metrics,findings,repairs)
  VALUES (p_source,v_overall,v_metrics,v_findings,v_repairs);

  RETURN v_report;
END;
$function$
;

CREATE OR REPLACE FUNCTION private.admin_security_scan()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_report jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT private.is_admin() THEN
    RAISE EXCEPTION 'Admin access required' USING ERRCODE='42501';
  END IF;

  -- Diagnostic-only scan. No automatic repairs or database changes are allowed.
  v_report := private.collect_security_scan('manual', false);

  -- Return a compact, admin-only history for the maintenance panel.
  SELECT v_report || jsonb_build_object(
    'history',
    COALESCE((
      SELECT jsonb_agg(
        jsonb_build_object(
          'ran_at', h.ran_at,
          'trigger_source', h.trigger_source,
          'overall_status', h.overall_status,
          'findings_count', jsonb_array_length(h.findings),
          'repairs', h.repairs
        )
        ORDER BY h.ran_at DESC
      )
      FROM (
        SELECT ran_at, trigger_source, overall_status, findings, repairs
        FROM private.maintenance_reports
        ORDER BY ran_at DESC
        LIMIT 10
      ) h
    ), '[]'::jsonb)
  )
  INTO v_report;

  RETURN v_report;
END;
$function$
;

CREATE OR REPLACE FUNCTION private.nightly_security_maintenance()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  RETURN private.collect_security_scan('nightly',false);
END;
$function$
;

-- Keep exactly one nightly read-only diagnostic at 00:00 Algeria time.
-- Supabase database timezone is UTC, so 23:00 UTC is 00:00 Africa/Algiers.
DO $ensure_read_only_nightly_diagnostic$
DECLARE
  v_job_id bigint;
BEGIN
  SELECT jobid INTO v_job_id
  FROM cron.job
  WHERE command = 'SELECT private.nightly_security_maintenance();'
  ORDER BY jobid
  LIMIT 1;

  IF v_job_id IS NULL THEN
    PERFORM cron.schedule(
      'nightly-read-only-diagnostic',
      '0 23 * * *',
      'SELECT private.nightly_security_maintenance();'
    );
  ELSE
    UPDATE cron.job
    SET active = true, schedule = '0 23 * * *'
    WHERE jobid = v_job_id;

    DELETE FROM cron.job
    WHERE command = 'SELECT private.nightly_security_maintenance();'
      AND jobid <> v_job_id;
  END IF;
END;
$ensure_read_only_nightly_diagnostic$;
