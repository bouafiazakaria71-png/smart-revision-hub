import { writeFile, appendFile } from 'node:fs/promises';

const SITE_URL = (process.env.SITE_URL || 'https://ali-ibn-abi-talib-smart-revision-hub.pages.dev').replace(/\/$/, '');
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const checks = [];

async function request(url, options = {}) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 12000);
  try { return await fetch(url, { ...options, signal: controller.signal }); }
  finally { clearTimeout(timer); }
}

async function runCheck(id, name, test, severity = 'high') {
  let details = 'فشل التحقق';
  for (let attempt = 1; attempt <= 3; attempt += 1) {
    try {
      const result = await test();
      if (result.ok) {
        checks.push({ id, name, status: 'ok', severity, details: result.details || 'سليم', attempts: attempt });
        return true;
      }
      details = result.details || details;
    } catch (error) {
      details = error?.name === 'AbortError' ? 'انتهت مهلة الاتصال' : String(error?.message || error).slice(0, 220);
    }
    if (attempt < 3) await sleep(1500 * attempt);
  }
  checks.push({ id, name, status: 'failed', severity, details, attempts: 3 });
  return false;
}

async function checkPage(path, marker, label, id) {
  return runCheck(id, label, async () => {
    const response = await request(SITE_URL + path, { redirect: 'follow', headers: { accept: 'text/html' } });
    const html = await response.text();
    const ok = response.status === 200 && html.includes(marker);
    return { ok, details: ok ? 'HTTP 200 — الصفحة والمكوّن الأساسي موجودان' : 'HTTP ' + response.status + ' — لم يظهر المكوّن المتوقع' };
  });
}

async function loadPublicConfig() {
  const response = await request(SITE_URL + '/config.js');
  if (!response.ok) throw new Error('تعذر تحميل config.js (HTTP ' + response.status + ')');
  const source = await response.text();
  const url = source.match(/SUPABASE_URL\s*=\s*["']([^"']+)["']/)?.[1];
  const key = source.match(/SUPABASE_(?:ANON|PUBLISHABLE)_KEY\s*=\s*["']([^"']+)["']/)?.[1];
  if (!url || !key || !/^https:\/\//.test(url)) throw new Error('إعدادات Supabase العامة غير مكتملة');
  return { url: url.replace(/\/$/, ''), key };
}

async function checkAnonTable(config, table) {
  return runCheck('rls-' + table, 'حماية الجدول ' + table + ' من القراءة العامة', async () => {
    const response = await request(config.url + '/rest/v1/' + table + '?select=*&limit=1', {
      headers: { apikey: config.key, Authorization: 'Bearer ' + config.key, accept: 'application/json' }
    });
    if (response.status === 401 || response.status === 403) return { ok: true, details: 'الوصول العام مرفوض (HTTP ' + response.status + ')' };
    if (!response.ok) return { ok: false, details: 'رد غير متوقع من Data API (HTTP ' + response.status + ')' };
    const rows = await response.json().catch(() => null);
    if (Array.isArray(rows) && rows.length === 0) return { ok: true, details: 'لا تظهر صفوف للزائر غير المسجل' };
    return { ok: false, details: 'تحذير: أعاد الطلب العام صفوفًا؛ يلزم فحص الصلاحيات فورًا' };
  }, 'critical');
}

async function performChecks() {
  await checkPage('/', 'id="studentWelcome"', 'تحويل الصفحة الرئيسية إلى بوابة الطلاب', 'root');
  await checkPage('/student/', 'id="studentWelcome"', 'بوابة الطلاب', 'student');
  await checkPage('/admin/', 'id="adminPanel"', 'بوابة المسؤول', 'admin');
  await checkPage('/admin/', 'id="maintenanceCenter"', 'مركز الصيانة الذكية داخل لوحة المسؤول', 'maintenance-center');
  await runCheck('maintenance-api', 'واجهة فحص الصيانة الخلفية', async () => {
    const response = await request(SITE_URL + '/api/maintenance', { method: 'GET', redirect: 'manual' });
    return { ok: response.status === 401, details: response.status === 401 ? 'الواجهة الخلفية منشورة ومحمية؛ ترفض الطلب غير الموثّق كما هو متوقع' : 'HTTP ' + response.status + ' — المتوقع 401 للطلب غير الموثّق' };
  });

  let config = null;
  await runCheck('config', 'إعدادات الاتصال العامة', async () => {
    config = await loadPublicConfig();
    return { ok: true, details: 'تم تحميل الإعدادات العامة دون كشف أي سر' };
  });

  if (config) {
    await runCheck('auth', 'خدمة تسجيل الدخول Supabase Auth', async () => {
      const response = await request(config.url + '/auth/v1/health', { headers: { apikey: config.key, accept: 'application/json' } });
      return { ok: response.ok, details: 'HTTP ' + response.status };
    });
    for (const table of ['profiles', 'study_resources', 'study_questions', 'lesson_progress']) {
      await checkAnonTable(config, table);
    }
  }

  await runCheck('assistant-route', 'مسار المساعد التعليمي الخلفي', async () => {
    const response = await request(SITE_URL + '/api/study-assistant', { method: 'GET', redirect: 'manual' });
    return { ok: response.status === 405, details: response.status === 405 ? 'الدالة الخلفية تستجيب وترفض GET كما هو متوقع' : 'HTTP ' + response.status + ' — المتوقع 405' };
  });
}

async function notifyGitHub(report) {
  const token = process.env.GITHUB_TOKEN;
  const repository = process.env.GITHUB_REPOSITORY;
  const failed = report.checks.filter((item) => item.status === 'failed');
  if (!failed.length || !token || !repository) return;

  const [owner, repo] = repository.split('/');
  const api = 'https://api.github.com/repos/' + owner + '/' + repo;
  const headers = {
    Authorization: 'Bearer ' + token,
    Accept: 'application/vnd.github+json',
    'X-GitHub-Api-Version': '2022-11-28',
    'Content-Type': 'application/json'
  };
  const title = '[الفحص التشخيصي الليلي] يوجد خلل يحتاج متابعة';
  const list = await request(api + '/issues?state=open&per_page=100', { headers });
  const openIssues = list.ok ? await list.json().catch(() => []) : [];
  const existing = Array.isArray(openIssues) ? openIssues.find((issue) => !issue.pull_request && issue.title === title) : null;
  const details = failed.map((item) => '- **' + item.name + '**: ' + item.details).join('\n');
  const body = [
    '## تقرير الفحص التشخيصي الليلي',
    '- الوقت: ' + report.generatedAt,
    '- التوقيت المعتمد: Africa/Algiers',
    '- الموقع: ' + SITE_URL,
    '',
    '### العناصر التي تحتاج متابعة',
    details,
    '',
    'هذا فحص تشخيصي فقط: لا ينفّذ إصلاحات، ولا يغيّر البيانات أو الصلاحيات أو إعدادات الموقع.'
  ].join('\n');
  if (existing) {
    await request(api + '/issues/' + existing.number + '/comments', { method: 'POST', headers, body: JSON.stringify({ body }) });
  } else {
    await request(api + '/issues', { method: 'POST', headers, body: JSON.stringify({ title, body }) });
  }
}

await performChecks();

const failedCount = checks.filter((item) => item.status === 'failed').length;
const report = {
  generatedAt: new Date().toISOString(),
  timezone: 'Africa/Algiers',
  site: SITE_URL,
  overall: failedCount ? 'needs_attention' : 'healthy',
  checks,
  mode: 'read-only diagnostic; no automatic repairs or rollback'
};

await writeFile('diagnostic-report.json', JSON.stringify(report, null, 2), 'utf8');
const summary = [
  '# تقرير الفحص التشخيصي الليلي',
  '- التوقيت: Africa/Algiers — 00:00 يوميًا',
  '- الوضع: فحص تشخيصي للقراءة فقط؛ لا إصلاحات أو تراجعات تلقائية.',
  '- وقت التقرير (UTC): ' + report.generatedAt,
  '- الحالة: **' + (report.overall === 'healthy' ? 'سليم' : 'يتطلب متابعة') + '**',
  '',
  '| الفحص | الحالة | التفاصيل | عدد المحاولات |',
  '|---|---|---|---:|',
  ...checks.map((item) => '| ' + item.name + ' | ' + (item.status === 'ok' ? 'سليم' : 'فشل') + ' | ' + item.details.replaceAll('|', '/') + ' | ' + item.attempts + ' |'),
  '',
  'لم تُجرَ تغييرات مباشرة على قاعدة البيانات أو محتوى الطلاب أثناء الفحص.'
].join('\n');
await writeFile('diagnostic-report.md', summary, 'utf8');
if (process.env.GITHUB_STEP_SUMMARY) await appendFile(process.env.GITHUB_STEP_SUMMARY, summary + '\n', 'utf8');
await notifyGitHub(report).catch((error) => console.error('GitHub alert failed:', error?.message || error));
console.log(JSON.stringify(report, null, 2));
if (failedCount) process.exitCode = 1;
