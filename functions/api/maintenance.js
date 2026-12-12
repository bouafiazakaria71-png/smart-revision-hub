const SUPABASE_URL = 'https://fxrfxilxbxrkxadgfkxw.supabase.co';
const SUPABASE_PUBLISHABLE_KEY = 'sb_publishable_4Sr8fY-026SumO5qSyc_8A_RbNa7TTo';

function json(data, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      'content-type': 'application/json; charset=utf-8',
      'cache-control': 'no-store',
      'x-content-type-options': 'nosniff',
      'x-robots-tag': 'noindex, nofollow'
    }
  });
}

async function timedFetch(url, options = {}) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 10000);
  try { return await fetch(url, { ...options, signal: controller.signal }); }
  finally { clearTimeout(timer); }
}

async function check(name, url, options, validate) {
  const started = Date.now();
  try {
    const response = await timedFetch(url, options);
    const body = await response.text();
    const result = validate(response, body);
    return { name, status: result.ok ? 'ok' : 'failed', details: result.details, httpStatus: response.status, durationMs: Date.now() - started };
  } catch (error) {
    return {
      name,
      status: 'failed',
      details: error?.name === 'AbortError' ? 'انتهت مهلة الاتصال' : String(error?.message || error).slice(0, 180),
      durationMs: Date.now() - started
    };
  }
}

export async function onRequest({ request }) {
  if (!['GET', 'POST'].includes(request.method)) return json({ error: 'طريقة الطلب غير مدعومة.' }, 405);
  const origin = request.headers.get('Origin');
  const ownOrigin = new URL(request.url).origin;
  if ((origin && origin !== ownOrigin) || (request.method === 'POST' && !origin)) {
    return json({ error: 'مصدر الطلب غير مسموح.' }, 403);
  }

  const authorization = request.headers.get('Authorization') || '';
  if (!/^Bearer\s+\S+/i.test(authorization)) return json({ error: 'سجّل الدخول بحساب المسؤول أولاً.' }, 401);

  // Verify the JWT with Supabase Auth; never trust a role value sent by the browser.
  const authResponse = await timedFetch(SUPABASE_URL + '/auth/v1/user', {
    headers: { apikey: SUPABASE_PUBLISHABLE_KEY, Authorization: authorization, Accept: 'application/json' }
  }).catch(() => null);
  if (!authResponse?.ok) return json({ error: 'تعذر التحقق من جلسة الدخول. سجّل الدخول مجددًا.' }, 401);
  const user = await authResponse.json().catch(() => null);
  if (!user?.id) return json({ error: 'جلسة الدخول غير صالحة.' }, 401);

  const profileResponse = await timedFetch(
    SUPABASE_URL + '/rest/v1/profiles?select=id,role&id=eq.' + encodeURIComponent(user.id) + '&limit=1',
    { headers: { apikey: SUPABASE_PUBLISHABLE_KEY, Authorization: authorization, Accept: 'application/json' } }
  ).catch(() => null);
  if (!profileResponse?.ok) return json({ error: 'تعذر التحقق من صلاحية حسابك.' }, 503);
  const profiles = await profileResponse.json().catch(() => []);
  if (!Array.isArray(profiles) || profiles[0]?.role !== 'admin') return json({ error: 'هذه الأداة متاحة للمسؤول المعتمد فقط.' }, 403);

  if (request.method === 'GET') {
    const historyResponse = await timedFetch(SUPABASE_URL + '/rest/v1/rpc/admin_maintenance_history', {
      method: 'POST',
      headers: {
        apikey: SUPABASE_PUBLISHABLE_KEY,
        Authorization: authorization,
        'Content-Type': 'application/json',
        Accept: 'application/json'
      },
      body: '{}'
    }).catch(() => null);
    const historyResult = await historyResponse?.json().catch(() => null);
    if (!historyResponse?.ok || !Array.isArray(historyResult?.history)) {
      return json({ error: 'تعذر تحميل سجل الصيانة.' }, 503);
    }
    return json({ history: historyResult.history });
  }

  const base = new URL(request.url).origin;
  const checks = [];
  checks.push(await check('بوابة الطلاب', base + '/student/', { headers: { Accept: 'text/html' } }, (res, body) => ({
    ok: res.status === 200 && body.includes('id="studentWelcome"'),
    details: res.status === 200 && body.includes('id="studentWelcome"') ? 'تفتح الصفحة وتحتوي على واجهة الطالب' : 'تعذر تأكيد الصفحة (HTTP ' + res.status + ')'
  })));
  checks.push(await check('بوابة المسؤول', base + '/admin/', { headers: { Accept: 'text/html' } }, (res, body) => ({
    ok: res.status === 200 && body.includes('id="adminPanel"'),
    details: res.status === 200 && body.includes('id="adminPanel"') ? 'واجهة المسؤول موجودة' : 'تعذر تأكيد الصفحة (HTTP ' + res.status + ')'
  })));
  checks.push(await check('خدمة المصادقة', SUPABASE_URL + '/auth/v1/health', {
    headers: { apikey: SUPABASE_PUBLISHABLE_KEY, Accept: 'application/json' }
  }, (res) => ({ ok: res.ok, details: 'HTTP ' + res.status })));

  // Probe an actual column on each table. lesson_progress uses a composite
  // primary key (user_id, resource_id) and deliberately has no synthetic id.
  for (const [table, label, probeColumn] of [
    ['profiles', 'ملفات الحسابات', 'id'],
    ['study_resources', 'المكتبة والدروس', 'id'],
    ['study_questions', 'بنك الأسئلة', 'id'],
    ['lesson_progress', 'تقدم الطلاب', 'user_id']
  ]) {
    checks.push(await check(label, SUPABASE_URL + '/rest/v1/' + table + '?select=' + encodeURIComponent(probeColumn) + '&limit=1', {
      headers: { apikey: SUPABASE_PUBLISHABLE_KEY, Authorization: authorization, Accept: 'application/json', Prefer: 'count=exact' }
    }, (res) => ({
      ok: res.ok,
      details: res.ok ? 'قاعدة البيانات تسمح للمسؤول بالقراءة وفق الصلاحيات الحالية' : 'تعذر الوصول (HTTP ' + res.status + ')'
    })));
  }

  // Deep account/security scan is performed inside Postgres.
  // The RPC independently verifies the caller's admin role; never trust browser-supplied roles.
  let securityReport = null;
  try {
    const securityResponse = await timedFetch(SUPABASE_URL + '/rest/v1/rpc/admin_security_scan', {
      method: 'POST',
      headers: {
        apikey: SUPABASE_PUBLISHABLE_KEY,
        Authorization: authorization,
        'Content-Type': 'application/json',
        Accept: 'application/json'
      },
      body: '{}'
    });
    securityReport = await securityResponse.json().catch(() => null);
    if (!securityResponse.ok || !securityReport?.metrics) {
      checks.push({
        name: 'الفحص الأمني للحسابات والجلسات',
        status: 'failed',
        details: 'تعذر إكمال الفحص العميق (HTTP ' + securityResponse.status + ').'
      });
      securityReport = null;
    } else {
      const metrics = securityReport.metrics;
      const findings = Array.isArray(securityReport.findings) ? securityReport.findings : [];
      const adminSessions = Number(metrics.active_admin_sessions_24h || 0);
      const adminIps = Number(metrics.admin_distinct_ip_count_24h || 0);
      checks.push({
        name: 'سلامة حسابات المسؤول والطلاب',
        status: securityReport.overall === 'healthy' ? 'ok' : 'failed',
        details: [
          'إجمالي الحسابات: ' + Number(metrics.profile_count || 0),
          'المسؤولون: ' + Number(metrics.admin_count || 0),
          'الطلاب: ' + Number(metrics.student_count || 0),
          'جلسات المسؤول النشطة خلال 24 ساعة: ' + adminSessions,
          'عناوين الشبكة المختلفة لجلسات المسؤول: ' + adminIps,
          'الأدوار غير المعتمدة: ' + Number(metrics.unexpected_role_count || 0),
          'الحسابات اليتيمة: ' + Number(metrics.orphan_profile_count || 0)
        ].join(' — ') + (findings.length ? ' — مؤشرات تحتاج مراجعة: ' + findings.length : ' — لا توجد مؤشرات خطر ضمن نطاق الفحص')
      });
      if (!findings.length) {
        checks.push({
          name: 'المؤشرات الأمنية للحسابات',
          status: 'ok',
          details: 'لم تظهر أدوار غير معتمدة أو ملفات يتيمة أو بريد مكرر أو جلسات إدارية متعددة الشبكات فوق حد التنبيه.'
        });
      } else {
        findings.forEach((finding) => {
          checks.push({
            name: String(finding.title || finding.code || 'مؤشر أمني'),
            status: 'failed',
            details: String(finding.details || 'مؤشر يحتاج مراجعة') + ' — العدد: ' + Number(finding.count || 0)
          });
        });
      }
    }
  } catch {
    checks.push({
      name: 'الفحص الأمني للحسابات والجلسات',
      status: 'failed',
      details: 'تعذر الاتصال بخدمة الفحص الأمني في قاعدة البيانات.'
    });
  }

  checks.push({
    name: 'حماية جداول البيانات وRLS',
    status: Number(securityReport?.metrics?.rls_disabled_table_count || 0) === 0 && Number(securityReport?.metrics?.anon_select_privilege_count || 0) === 0 ? 'ok' : 'failed',
    details: 'جداول بلا RLS: ' + Number(securityReport?.metrics?.rls_disabled_table_count || 0) + ' — صلاحيات قراءة anon: ' + Number(securityReport?.metrics?.anon_select_privilege_count || 0)
  });
  checks.push({
    name: 'خصوصية ملفات PDF',
    status: securityReport?.metrics?.public_pdf_bucket === true ? 'failed' : 'ok',
    details: securityReport?.metrics?.public_pdf_bucket === true ? 'مخزن ملفات الدراسة ظاهر للعامة ويحتاج تأمينًا.' : 'مخزن ملفات الدراسة غير عام.'
  });
  checks.push(await check('إعداد خدمة المساعد الذكي', base + '/api/study-assistant', {
    method: 'POST',
    headers: { Origin: base, 'Content-Type': 'application/json' },
    body: '{}'
  }, (res) => ({
    // The endpoint checks its Workers AI binding before asking for an auth token.
    // A 401 therefore confirms the route and binding without using a student's quota.
    ok: res.status === 401,
    details: res.status === 401 ? 'مسار المساعد وربط Workers AI موجودان؛ أُوقف اختبار الصحة قبل استهلاك أي حصة.' :
      res.status === 503 ? 'لم يتم تأكيد ربط Workers AI باسم AI.' : 'استجابة غير متوقعة (HTTP ' + res.status + ')'
  })));

  const failed = checks.filter((item) => item.status === 'failed').length;
  return json({
    generatedAt: new Date().toISOString(),
    timezone: 'Africa/Algiers',
    overall: failed ? 'needs_attention' : 'healthy',
    checks,
    securitySummary: securityReport ? {
      overall: securityReport.overall,
      metrics: securityReport.metrics,
      findings: securityReport.findings,
      history: Array.isArray(securityReport.history) ? securityReport.history : [],
      scope_note: securityReport.scope_note
    } : null,
    note: 'فحص تشخيصي للبوابتين وقاعدة البيانات والحسابات والصلاحيات والجلسات فقط. لا ينفّذ إصلاحات، ولا يغيّر بيانات أو إعدادات أو صلاحيات تلقائيًا.'
  }, failed ? 503 : 200);
}
