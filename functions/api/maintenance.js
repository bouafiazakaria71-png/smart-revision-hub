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
  if (request.method !== 'POST') return json({ error: 'طريقة الطلب غير مدعومة.' }, 405);
  const origin = request.headers.get('Origin');
  const ownOrigin = new URL(request.url).origin;
  if (!origin || origin !== ownOrigin) return json({ error: 'مصدر الطلب غير مسموح.' }, 403);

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

  for (const [table, label] of [
    ['profiles', 'ملفات الحسابات'],
    ['study_resources', 'المكتبة والدروس'],
    ['study_questions', 'بنك الأسئلة'],
    ['lesson_progress', 'تقدم الطلاب']
  ]) {
    checks.push(await check(label, SUPABASE_URL + '/rest/v1/' + table + '?select=id&limit=1', {
      headers: { apikey: SUPABASE_PUBLISHABLE_KEY, Authorization: authorization, Accept: 'application/json', Prefer: 'count=exact' }
    }, (res) => ({
      ok: res.ok,
      details: res.ok ? 'قاعدة البيانات تسمح للمسؤول بالقراءة وفق الصلاحيات الحالية' : 'تعذر الوصول (HTTP ' + res.status + ')'
    })));
  }

  checks.push(await check('وظيفة المساعد الذكي', base + '/api/study-assistant', {
    method: 'GET', redirect: 'manual'
  }, (res) => ({
    ok: res.status === 405,
    details: res.status === 405 ? 'الوظيفة الخلفية تستجيب كما هو متوقع' : 'استجابة غير متوقعة (HTTP ' + res.status + ')'
  })));

  const failed = checks.filter((item) => item.status === 'failed').length;
  return json({
    generatedAt: new Date().toISOString(),
    timezone: 'Africa/Algiers',
    overall: failed ? 'needs_attention' : 'healthy',
    checks,
    note: 'فحص تشخيصي فقط: لا يغيّر بيانات الطلاب أو الدروس أو صلاحيات الحسابات.'
  }, failed ? 503 : 200);
}
